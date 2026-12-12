"""Tern's stdio ACP adapter and sidebar helper for Feishu user chat."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import errno
from functools import cache
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import uuid
from contextlib import closing, contextmanager
from datetime import datetime, timezone


WINDOWS = os.name == "nt"
if WINDOWS:
    import msvcrt
else:
    import fcntl

PROCESS_OPTIONS = ({"creationflags": subprocess.CREATE_NO_WINDOW} if WINDOWS else {"start_new_session": True})

ID = re.compile(r"[a-f0-9]{32}")
CLI_TIMEOUT = 6
POLL_SECONDS = 180
POLL_INTERVAL = 2
POLL_SLOW_AFTER = 30
POLL_SLOW_INTERVAL = 5
HISTORY_SIZE = 30


class Failure(Exception):
    def __init__(self, message, status="cli_error"):
        super().__init__(message)
        self.status = status


class Cancelled(Exception):
    pass


class DeliveryFailure(Failure):
    def __init__(self, message, delivery):
        super().__init__(message)
        self.delivery = delivery


def nonempty(value):
    return value if isinstance(value, str) and value else None


def read_object(raw):
    try:
        result = json.loads(raw)
    except (TypeError, ValueError):
        return {}
    return result if isinstance(result, dict) else {}


def windows_path(name):
    for directory in os.get_exec_path():
        path = Path(directory.strip('"'))
        candidate = path / name
        if path.is_absolute() and candidate.is_file():
            return str(candidate)
    return None


def cli_command():
    override = os.environ.get("TERN_FEISHU_CLI")
    if override is not None:
        path = Path(override)
        if path.is_absolute() and path.is_file():
            if (WINDOWS and path.suffix.lower() == ".exe") or (not WINDOWS and os.access(path, os.X_OK)):
                return [str(path)]
            if path.suffix.lower() == ".py":
                return [sys.executable, "-X", "utf8", "-I", str(path)]
        raise Failure("飞书 CLI 路径无效。")
    if WINDOWS:
        native = windows_path("lark-cli.exe")
        if native:
            return [native]
        # npm's .cmd wrapper passes user text through cmd.exe and can install
        # binaries on demand. Invoke the already-installed native binary instead.
        shim = windows_path("lark-cli.cmd")
        prefixes = [Path(shim).parent] if shim else []
        appdata = os.environ.get("APPDATA")
        if appdata:
            prefixes.append(Path(appdata) / "npm")
        for prefix in prefixes:
            native = prefix / "node_modules/@larksuite/cli/bin/lark-cli.exe"
            if native.is_file():
                return [str(native)]
        raise Failure("找不到 lark-cli.exe。请安装 Windows 版 lark-cli 后重试。")
    launcher = Path.home() / ".npm-global/bin/lark-cli"
    npm = launcher.parent.parent / "lib/node_modules/@larksuite/cli"
    # The npm entry uses env node and can auto-install. Use its already installed
    # binary when the Dock's environment has no Node (or the wrapper would install).
    binary = npm / "bin/lark-cli"
    if launcher.resolve() == npm / "scripts/run.js" and os.access(binary, os.X_OK):
        return [str(binary)]
    if launcher.is_file() and os.access(launcher, os.X_OK):
        return [str(launcher)]
    path = shutil.which("lark-cli")
    if not path:
        raise Failure("找不到 lark-cli。请安装后重试。")
    return [str(Path(path).absolute())]


def lock_file(handle):
    if not WINDOWS:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return
    # Windows byte-range locks may extend past EOF. All callers lock byte zero,
    # including on an empty file, and closing the handle releases the lock.
    handle.seek(0)
    try:
        msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
    except OSError as error:
        if error.errno not in (errno.EACCES, errno.EAGAIN):
            raise
        raise BlockingIOError(error.errno, error.strerror) from None


@cache
def job_api():
    import ctypes
    from ctypes import wintypes

    class Limits(ctypes.Structure):
        _fields_ = [("process_time", ctypes.c_longlong), ("job_time", ctypes.c_longlong),
                    ("flags", wintypes.DWORD), ("min_working_set", ctypes.c_size_t),
                    ("max_working_set", ctypes.c_size_t), ("active_processes", wintypes.DWORD),
                    ("affinity", ctypes.c_size_t), ("priority", wintypes.DWORD),
                    ("scheduling_class", wintypes.DWORD)]

    class ExtendedLimits(ctypes.Structure):
        _fields_ = [("basic", Limits), ("io", ctypes.c_ulonglong * 6),
                    ("process_memory", ctypes.c_size_t), ("job_memory", ctypes.c_size_t),
                    ("peak_process_memory", ctypes.c_size_t), ("peak_job_memory", ctypes.c_size_t)]

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)

    def bind(name, result, *args):
        function = getattr(kernel, name)
        function.restype, function.argtypes = result, args
        return function

    create = bind("CreateJobObjectW", wintypes.HANDLE, ctypes.c_void_p, wintypes.LPCWSTR)
    set_limits = bind("SetInformationJobObject", wintypes.BOOL, wintypes.HANDLE,
                      ctypes.c_int, ctypes.c_void_p, wintypes.DWORD)
    open_process = bind("OpenProcess", wintypes.HANDLE, wintypes.DWORD, wintypes.BOOL, wintypes.DWORD)
    assign = bind("AssignProcessToJobObject", wintypes.BOOL, wintypes.HANDLE, wintypes.HANDLE)
    close = bind("CloseHandle", wintypes.BOOL, wintypes.HANDLE)
    limits = ExtendedLimits()
    limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    return create, set_limits, open_process, assign, close, limits


@contextmanager
def windows_job(pid):
    """Keep the launcher and every descendant in one kill-on-close job."""
    import ctypes

    create, set_limits, open_process, assign, close, limits = job_api()
    job = create(None, None)
    if not job:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        if not set_limits(job, 9, ctypes.byref(limits), ctypes.sizeof(limits)):
            raise ctypes.WinError(ctypes.get_last_error())
        process = open_process(0x0101, False, pid)  # PROCESS_SET_QUOTA | PROCESS_TERMINATE
        if not process:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            if not assign(job, process):
                raise ctypes.WinError(ctypes.get_last_error())
        finally:
            close(process)
        yield
    finally:
        close(job)


@contextmanager
def cli_process(argv, env):
    options = dict(cwd=Path.home(), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **PROCESS_OPTIONS)
    if WINDOWS:
        # Start with a pipe gate: no CLI code can run until the child has
        # joined the job. Args are passed as data, not interpolated into code.
        launcher = ("import subprocess,sys\n"
                    "if sys.stdin.buffer.read(1) != b'\\n': sys.exit(1)\n"
                    "sys.exit(subprocess.call(sys.argv[1:], stdin=subprocess.DEVNULL, "
                    "creationflags=subprocess.CREATE_NO_WINDOW))")
        with subprocess.Popen([sys.executable, "-I", "-c", launcher, *argv], stdin=subprocess.PIPE, **options) as proc:
            try:
                with windows_job(proc.pid):
                    with proc.stdin as control:
                        control.write(b"\n")
                    proc.stdin = None
                    yield proc
            finally:
                if proc.poll() is None:
                    proc.kill()
        return

    with subprocess.Popen(argv, stdin=subprocess.DEVNULL, **options) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


class Lark:
    def __init__(self):
        self.command = cli_command()
        self.env = dict(os.environ, LARKSUITE_CLI_NO_UPDATE_NOTIFIER="1", LARKSUITE_CLI_NO_SKILLS_NOTIFIER="1")

    def call(self, *args, profile=None, cancel=None, deadline=None):
        argv = self.command.copy()
        if profile:
            argv.extend(("--profile", profile))
        argv.extend((*args, "--as", "user"))
        deadline = min(deadline or float("inf"), time.monotonic() + CLI_TIMEOUT)
        if cancel and cancel.is_set():
            raise Cancelled()
        if time.monotonic() >= deadline:
            raise Failure("飞书 CLI 请求超时。")
        try:
            with cli_process(argv, self.env) as proc:
                while True:
                    if cancel and cancel.is_set():
                        raise Cancelled()
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise Failure("飞书 CLI 请求超时。")
                    try:
                        stdout, stderr = proc.communicate(timeout=min(remaining, 0.15) if cancel else remaining)
                        break
                    except subprocess.TimeoutExpired:
                        continue
        except OSError:
            raise Failure("无法启动飞书 CLI。") from None
        if cancel and cancel.is_set():
            raise Cancelled()
        result = read_object(stdout)
        if args == ("whoami",) and proc.returncode == 0 and result.get("identity") == "user":
            return result
        if proc.returncode == 0 and result.get("ok") is True and result.get("identity") == "user":
            data = result.get("data")
            if isinstance(data, dict):
                return data
        error = read_object(stderr).get("error")
        error = error if isinstance(error, dict) else {}
        if error.get("subtype") in {"not_logged_in", "token_expired", "reauth_required", "no_user_token"}:
            raise Failure("请先用 lark-cli 登录飞书用户账号。", "signed_out")
        if proc.returncode == 10:
            raise Failure("飞书 CLI 拒绝直接执行该操作。", "rejected")
        if error.get("type") == "authorization":
            raise Failure("当前飞书用户缺少该操作的权限。", "rejected")
        raise Failure("飞书 CLI 请求失败。请检查账号、权限或网络后重试。")

    def account(self, expected=None, profile=None, **options):
        current = self.call("whoami", profile=profile, **options)
        if profile is not None and current.get("profile") != profile:
            raise Failure("飞书 CLI 返回了其他配置，已拒绝回退。", "account_changed")
        profile = nonempty(current.get("profile"))
        app = nonempty(current.get("appId"))
        brand = nonempty(current.get("brand"))
        owner = current.get("onBehalfOf")
        open_id = nonempty(owner.get("openId")) if isinstance(owner, dict) else None
        if current.get("available") is not True or not open_id:
            raise Failure("请先用 lark-cli 登录飞书用户账号。", "signed_out")
        if not (profile and app and brand):
            raise Failure("飞书 CLI 未返回完整的用户配置。")
        data = self.call("api", "GET", "/open-apis/authen/v1/user_info", profile=profile, **options)
        tenant = nonempty(data.get("tenant_key"))
        if not tenant or data.get("open_id") != open_id:
            raise Failure("飞书账号身份变化或缺少租户标识。请刷新后重试。")
        key = hashlib.sha256(json.dumps([brand, app, tenant, open_id]).encode()).hexdigest()
        if expected is not None and expected != key:
            raise Failure("飞书账号已切换。请重新选择智能体。", "account_changed")
        name = nonempty(data.get("name"))
        self.identity = " · ".join(part for part in (name, open_id, tenant) if part)
        self.display_name = name or ""
        return key, profile, open_id

    def history_page(self, chat, profile, size=HISTORY_SIZE, start=None, cursor=None, **options):
        args = ["im", "+chat-messages-list", "--chat-id", chat, "--order", "desc",
                "--page-size", str(size), "--no-reactions"]
        if start is not None:
            args.extend(("--start", datetime.fromtimestamp(start // 1000, timezone.utc).isoformat()))
        if cursor:
            args.extend(("--page-token", cursor))
        data = self.call(*args, profile=profile, **options)
        messages = data.get("messages")
        if messages is None and data.get("total") == 0:
            messages = []
        if not isinstance(messages, list):
            raise Failure("飞书 CLI 未返回有效的聊天记录。")
        cursor = nonempty(data.get("page_token")) if data.get("has_more") is True else None
        return (sorted((m for m in reversed(messages)
                        if isinstance(m, dict) and m.get("chat_id") in (None, chat)), key=created_at), cursor)

    def history(self, chat, profile, **options):
        return self.history_page(chat, profile, **options)[0]


class Store:
    def __init__(self, state_dir):
        if not state_dir or not Path(state_dir).is_absolute():
            raise Failure("飞书 adapter 缺少有效的插件数据目录。")
        self.root = Path(state_dir) / "feishu"
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.path = self.root / "state.sqlite3"

    @contextmanager
    def connect(self):
        with closing(sqlite3.connect(self.path, timeout=3)) as db, db:
            db.execute("""CREATE TABLE IF NOT EXISTS favorites (
                account TEXT NOT NULL, bot TEXT NOT NULL, entry TEXT NOT NULL,
                PRIMARY KEY (account, bot))""")
            db.execute("""CREATE TABLE IF NOT EXISTS sessions (
                id TEXT PRIMARY KEY, account TEXT NOT NULL, chat TEXT NOT NULL,
                bot TEXT NOT NULL, UNIQUE (account, chat))""")
            db.execute("""CREATE TABLE IF NOT EXISTS member_details (
                account TEXT NOT NULL, bot TEXT NOT NULL, position INTEGER, profile TEXT,
                PRIMARY KEY (account, bot))""")
            yield db

    def favorites(self, account):
        with self.connect() as db:
            return [json.loads(row[0]) for row in db.execute(
                "SELECT entry FROM favorites WHERE account = ? ORDER BY rowid", (account,))]

    def favorite(self, account, agent, add, target=None):
        bot = agent["open_id"]
        old_avatar = None
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            if add:
                old = self.member(account, bot, db=db)
                if old and old["chat_id"] and not agent["chat_id"]:
                    agent = dict(agent, chat_id=old["chat_id"])
                db.execute("""INSERT INTO favorites VALUES (?, ?, ?)
                    ON CONFLICT (account, bot) DO UPDATE SET entry = excluded.entry""",
                           (account, bot, json.dumps(agent, ensure_ascii=False)))
            else:
                old = self.target(account, target, db=db) if target else self.member(account, bot, db=db)
                if old:
                    old_avatar = old.get("avatar_file")
                db.execute("DELETE FROM favorites WHERE account = ? AND bot = ?", (account, bot))
                db.execute("DELETE FROM member_details WHERE account = ? AND bot = ?", (account, bot))
        self.delete_avatar(old_avatar)

    def members(self, account, db=None, bot=None):
        if db is None:
            with self.connect() as connection:
                return self.members(account, db=connection, bot=bot)
        rows = db.execute("""SELECT f.entry, d.profile FROM favorites f
            LEFT JOIN member_details d ON d.account = f.account AND d.bot = f.bot
            WHERE f.account = ? AND (? IS NULL OR f.bot = ?)
            ORDER BY d.position IS NULL, d.position, f.rowid""", (account, bot, bot))
        members = []
        for encoded, local in rows:
            item = agent_entry(read_object(encoded))
            if not item:
                continue
            bindings = db.execute("""SELECT id, chat FROM sessions WHERE account = ? AND bot = ?
                AND (? = '' OR chat = ?) LIMIT 2""",
                                  (account, item["open_id"], item["chat_id"], item["chat_id"])).fetchall()
            if len(bindings) == 1:
                sid, chat = bindings[0]
                item.update(session=sid, chat_id=chat)
            profile = read_object(local)
            item.update({field: profile.get(field, "") for field in ("alias", "role", "note", "icon")})
            avatar, mime = profile.get("avatar"), profile.get("avatar_mime")
            if isinstance(avatar, str) and re.fullmatch(r"[a-f0-9]{32}\.(png|jpg|gif|webp)", avatar):
                item.update(avatar_file=str(self.root / avatar), avatar_mime=mime)
            members.append(item)
        return members

    def member(self, account, bot, db=None):
        return next(iter(self.members(account, db=db, bot=bot)), None)

    def target(self, account, target, db=None):
        bot = target.get("bot") if isinstance(target, dict) else None
        if not isinstance(bot, str) or not re.fullmatch(r"ou_[A-Za-z0-9_-]+", bot):
            raise Failure("飞书成员标识无效。")
        item = self.member(account, bot, db=db)
        if not item or item["chat_id"] != target.get("chat"):
            raise Failure("飞书成员或单聊绑定已变化。请刷新名册后重新选择。")
        return item

    def reorder(self, account, order):
        with self.connect() as db:
            db.execute("BEGIN IMMEDIATE")
            current = {row[0] for row in db.execute("SELECT bot FROM favorites WHERE account = ?", (account,))}
            if (not isinstance(order, list) or not all(isinstance(bot, str) for bot in order)
                    or len(order) != len(current) or set(order) != current):
                raise Failure("飞书名册已变化。请刷新后重新排序。")
            db.executemany("""INSERT INTO member_details (account, bot, position) VALUES (?, ?, ?)
                ON CONFLICT (account, bot) DO UPDATE SET position = excluded.position""",
                           ((account, bot, position) for position, bot in enumerate(order)))

    def delete_avatar(self, path):
        if path:
            try:
                Path(path).unlink(missing_ok=True)
            except OSError:
                pass

    def edit(self, account, target, request):
        profile, new_avatar, old_avatar = {}, None, None
        for key, limit in (("alias", 100), ("role", 50), ("note", 500), ("icon", 40)):
            value = request.get(key, "")
            if not isinstance(value, str) or len(value) > limit or "\x00" in value:
                raise Failure("飞书资料超出允许长度。")
            profile[key] = value.strip()
        if profile["icon"] and not re.fullmatch(r"[a-z-]+", profile["icon"]):
            raise Failure("头像图标无效。")
        try:
            with self.connect() as db:
                db.execute("BEGIN IMMEDIATE")
                item = self.target(account, target, db=db)
                old_avatar = item.get("avatar_file")
                source = request.get("image")
                if source:
                    data, ext, mime = local_image(source)
                    new_avatar = self.root / (uuid.uuid4().hex + "." + ext)
                    with new_avatar.open("xb") as handle:
                        handle.write(data)
                    profile.update(avatar=new_avatar.name, avatar_mime=mime, icon="")
                elif old_avatar and request.get("reset_avatar") is not True:
                    profile.update(avatar=Path(old_avatar).name, avatar_mime=item["avatar_mime"])
                    old_avatar = None
                db.execute("""INSERT INTO member_details (account, bot, profile) VALUES (?, ?, ?)
                    ON CONFLICT (account, bot) DO UPDATE SET profile = excluded.profile""",
                           (account, item["open_id"], json.dumps(profile, ensure_ascii=False)))
        except (OSError, sqlite3.Error, Failure):
            self.delete_avatar(new_avatar)
            raise
        self.delete_avatar(old_avatar)

    def bind(self, account, agent):
        with self.connect() as db:
            db.execute("INSERT INTO sessions VALUES (?, ?, ?, ?) ON CONFLICT (account, chat) DO NOTHING",
                       (uuid.uuid4().hex, account, agent["chat_id"], agent["open_id"]))
            return self.check_binding(db, account, agent)

    @staticmethod
    def check_binding(db, account, agent):
        row = db.execute("SELECT id, bot FROM sessions WHERE account = ? AND chat = ?",
                         (account, agent["chat_id"])).fetchone()
        if row and row[1] != agent["open_id"]:
            raise Failure("会话与已保存的智能体身份不一致。")
        return row[0] if row else None

    def session(self, sid):
        if not isinstance(sid, str) or not ID.fullmatch(sid):
            return None
        with self.connect() as db:
            return db.execute("SELECT account, chat, bot FROM sessions WHERE id = ?", (sid,)).fetchone()

    @contextmanager
    def turn(self, sid):
        with (self.root / (sid + ".lock")).open("ab") as lock:
            try:
                lock_file(lock)
            except BlockingIOError:
                raise Failure("这个飞书会话已有一轮在等待回复。") from None
            yield


def agent_entry(item):
    if not isinstance(item, dict) or item.get("is_agent") is not True:
        return None
    bot, chat = item.get("open_id"), item.get("chat_id")
    if not isinstance(bot, str) or not re.fullmatch(r"ou_[A-Za-z0-9_-]+", bot):
        return None
    return {
        "is_agent": True, "open_id": bot,
        "chat_id": chat if isinstance(chat, str) and re.fullmatch(r"oc_[A-Za-z0-9_-]+", chat) else "",
        "name": (nonempty(item.get("name")) or "未命名智能体")[:200],
        "description": (nonempty(item.get("description")) or "")[:500],
    }


def open_image(source):
    if not WINDOWS:
        return os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    # Open the leaf itself: checking a path and then following it leaves a
    # symlink race. Reject remote and device namespaces before opening.
    if Path(source).drive.startswith("\\\\"):
        raise Failure("请从本机文件选择头像。")
    import ctypes
    from ctypes import wintypes

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = (wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p,
                       wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE)
    create.restype = wintypes.HANDLE
    get_type = kernel.GetFileType
    get_type.argtypes = (wintypes.HANDLE,)
    get_type.restype = wintypes.DWORD
    get_info = kernel.GetFileInformationByHandleEx
    get_info.argtypes = (wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD)
    get_info.restype = wintypes.BOOL
    close = kernel.CloseHandle
    close.argtypes = (wintypes.HANDLE,)
    close.restype = wintypes.BOOL
    # GENERIC_READ, share read/write/delete, OPEN_EXISTING, OPEN_REPARSE_POINT.
    handle = create(source, 0x80000000, 7, None, 3, 0x00200000, None)
    if handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        # FILE_TYPE_DISK and FileAttributeTagInfo (attributes, reparse tag).
        info = (wintypes.DWORD * 2)()
        if get_type(handle) != 1 or not get_info(handle, 9, info, ctypes.sizeof(info)):
            raise Failure("请选择本机普通图片文件。")
        if info[0] & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise Failure("头像不能使用链接文件。")
        fd = msvcrt.open_osfhandle(handle, os.O_RDONLY | os.O_BINARY)
    except BaseException:
        close(handle)
        raise
    return fd


def local_image(source):
    if not isinstance(source, str) or not Path(source).is_absolute():
        raise Failure("请从本机文件选择头像。")
    limit = 2 * 1024 * 1024
    with os.fdopen(open_image(source), "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise Failure("头像必须是 2 MB 以内的本地图片。")
        data = handle.read(limit + 1)
    if len(data) <= limit:
        for ext, signature, mime in (("png", b"\x89PNG\r\n\x1a\n", "image/png"),
                                     ("jpg", b"\xff\xd8\xff", "image/jpeg"),
                                     ("gif", b"GIF8", "image/gif")):
            if data.startswith(signature):
                return data, ext, mime
        if data.startswith(b"RIFF") and data[8:12] == b"WEBP":
            return data, "webp", "image/webp"
    raise Failure("请选择 2 MB 以内的 PNG、JPEG、GIF 或 WebP 图片。")


def panel(store, cli, request):
    op = request.get("op")
    if op not in {"status", "search", "favorite", "open", "remove", "edit", "reorder", "history", "preview", "dispatch"}:
        raise Failure("飞书智能体操作无效。")
    expected = request.get("account")
    if op not in {"status", "search"} and not nonempty(expected):
        raise Failure("飞书账号尚未确认。请刷新后重试。")
    account, profile, owner = cli.account(expected=expected)
    result = {"status": "ready", "account": account, "identity": cli.identity}
    target = request.get("target")
    if op == "search":
        query = nonempty(request.get("query"))
        if not query or len(query) > 50:
            raise Failure("请输入 1–50 个字符的飞书搜索词。")
        raw = cli.call("contact", "+search-bot", "--query", query, "--page-size", "30", profile=profile)
        if not isinstance(raw.get("bots"), list) and raw.get("bots") is not None:
            raise Failure("飞书 CLI 未返回有效的智能体列表。")
        results = {}
        for item in raw.get("bots") or []:
            entry = agent_entry(item)
            if entry:
                key = entry["open_id"]
                if key not in results or entry["chat_id"]:
                    results[key] = entry
        cli.account(expected=account)
        result["agents"] = list(results.values())
        result["has_more"] = raw.get("has_more") is True
    elif op in {"favorite", "open"}:
        # Existing ACP IDs and the v1 panel protocol remain readable during the upgrade.
        entry = store.target(account, target) if target is not None else agent_entry(request.get("agent"))
        if not entry:
            raise Failure("飞书智能体不可用。请刷新后重试。")
        if op == "open":
            if not entry["chat_id"]:
                raise Failure("该成员尚未绑定单聊。可在飞书建立单聊后，从添加菜单更新绑定。")
            result["session"] = store.bind(account, entry)
        else:
            store.favorite(account, entry, add=request.get("add") is True)
    elif op == "remove":
        store.favorite(account, store.target(account, target), add=False, target=target)
    elif op == "edit":
        store.edit(account, target, request)
    elif op == "reorder":
        store.reorder(account, request.get("order"))
    elif op == "history":
        entry = store.target(account, target)
        if not entry["chat_id"]:
            raise Failure("该成员尚未绑定单聊。")
        store.bind(account, entry)
        cursor = request.get("cursor")
        if cursor is not None and (not isinstance(cursor, str) or not 0 < len(cursor) <= 2048 or "\x00" in cursor):
            raise Failure("飞书历史分页游标无效。")
        messages, next_cursor = cli.history_page(entry["chat_id"], profile, cursor=cursor)
        cli.account(account)
        result.update(history=list(history_entries(messages, owner, entry["open_id"])), cursor=next_cursor or "")
        return result
    elif op in {"preview", "dispatch"}:
        targets = request.get("targets")
        if not isinstance(targets, list) or not targets:
            raise Failure("请先选择飞书成员。")
        known_chats, known_bots = set(), set()
        with store.connect() as db:
            for item in targets:
                entry = store.target(account, item, db=db)
                if entry["open_id"] in known_bots or (entry["chat_id"] and entry["chat_id"] in known_chats):
                    raise Failure("所选成员或飞书单聊绑定重复。请刷新名册后重新选择。")
                known_bots.add(entry["open_id"])
                if entry["chat_id"]:
                    known_chats.add(entry["chat_id"])
                    store.check_binding(db, account, entry)
        if op == "dispatch":
            text = validate_text(request.get("text"))
            with ThreadPoolExecutor(max_workers=4) as pool:
                result["deliveries"] = list(pool.map(lambda item: dispatch_target(store, account, item, text), targets))
        return result
    result["favorites"] = store.favorites(account)
    if op != "search":
        result["members"] = store.members(account)
    return result


def dispatch_target(store, account, target, text):
    try:
        entry = store.target(account, target)
        if not entry["chat_id"]:
            raise Failure("该成员尚未绑定单聊。")
        sid = store.bind(account, entry)
        reply = deliver(store, sid, store.session(sid), text, threading.Event(),
                        validate=lambda: store.target(account, target))
        return {"delivery": "replied", "reply": reply}
    except DeliveryFailure as error:
        return {"delivery": error.delivery, "message": str(error)}
    except Failure as error:
        return {"delivery": "unsent", "status": error.status, "message": str(error)}
    except (OSError, sqlite3.Error, ValueError):
        return {"delivery": "unknown", "message": "无法确认本轮发送结果。Tern 未自动重试。"}


def precise_time(message):
    value = message.get("create_time")
    if isinstance(value, int) or (isinstance(value, str) and value.isdecimal()):
        stamp = int(value)
        return stamp if stamp > 0 else None
    if isinstance(value, str):
        try:
            stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
            if stamp.tzinfo is not None:
                return int(stamp.timestamp() * 1000)
        except (ValueError, OverflowError):
            pass
    return None


def created_at(message):
    exact = precise_time(message)
    if exact is not None:
        return exact
    # Installed lark-cli renders history timestamps without a timezone and to the
    # minute. Use that value for order within a list, never to prove causality.
    value = message.get("create_time")
    if isinstance(value, str):
        try:
            return int(datetime.strptime(value, "%Y-%m-%d %H:%M").timestamp() * 1000)
        except (ValueError, OverflowError):
            pass
    return 0


def authored_by(message, identity):
    sender = message.get("sender")
    return isinstance(sender, dict) and identity in (sender.get("id"), sender.get("open_bot_id"))


def card_text(value):
    parts = []

    def visit(node):
        if isinstance(node, list):
            for child in node:
                visit(child)
        elif isinstance(node, dict):
            if node.get("tag") in ("button", "action", "select_static", "select_person", "input", "form"):
                return
            for key in ("header", "title", "subtitle", "text", "content", "body", "elements", "columns", "fields"):
                visit(node.get(key))
        elif isinstance(node, str) and node.strip():
            parts.append(node.strip())

    visit(value)
    return "\n\n".join(parts)


def message_text(message):
    kind = message.get("msg_type")
    content = message.get("content")
    if kind == "text":
        if isinstance(content, str):
            return content if content.strip() else ""
        return (nonempty(content.get("text")) or "") if isinstance(content, dict) else ""
    if kind not in ("post", "interactive"):
        return ""
    if isinstance(content, str):
        decoded = read_object(content)
        if not decoded:
            # lark-cli's JSON output generally carries already rendered content.
            # An opaque JSON card has no readable content to show.
            return "" if content.lstrip().startswith(("{", "[")) else content.strip()
        content = decoded
    if not isinstance(content, dict):
        return ""
    if kind == "post":
        localized = next((content[k] for k in ("zh_cn", "en_us", "ja_jp") if k in content), content)
        return card_text(localized)
    return card_text(content.get("card", content))


def history_entries(messages, owner, bot):
    seen = set()
    for message in messages:
        mid = nonempty(message.get("message_id"))
        if not mid or mid in seen or message.get("deleted") is True:
            continue
        seen.add(mid)
        role = "user" if authored_by(message, owner) else "agent" if authored_by(message, bot) else None
        text = message_text(message)
        if role and text:
            yield {"id": mid, "role": role, "text": text, "time": created_at(message)}


def validate_text(text):
    if not isinstance(text, str) or not text.strip() or "\x00" in text:
        raise Failure("请输入有效的飞书文本消息。")
    return text


def deliver(store, sid, binding, text, cancel, validate=None):
    account, chat, bot = binding
    with store.turn(sid):
        cli = Lark()
        _, profile, _ = cli.account(account, cancel=cancel)
        if validate:
            validate()
        try:
            sent = cli.call("im", "+messages-send", "--chat-id", chat, "--text", text,
                            "--idempotency-key", str(uuid.uuid4()), profile=profile, cancel=cancel)
        except Failure as error:
            if error.status in {"rejected", "signed_out"}:
                raise DeliveryFailure(str(error), "unsent") from None
            raise DeliveryFailure(f"{error} 发送结果待确认，Tern 未自动重试。", "unknown") from None
        mid, start = nonempty(sent.get("message_id")), precise_time(sent)
        if not mid or sent.get("chat_id") != chat:
            raise DeliveryFailure("飞书未返回完整的发送凭据，无法匹配回复。", "unknown")
        try:
            started = time.monotonic()
            deadline = started + POLL_SECONDS
            seen = set()
            while time.monotonic() < deadline:
                now = time.monotonic()
                interval = POLL_INTERVAL if now - started < POLL_SLOW_AFTER else POLL_SLOW_INTERVAL
                if cancel.wait(min(interval, max(0, deadline - now))):
                    raise Cancelled()
                if time.monotonic() >= deadline:
                    break
                _, profile, _ = cli.account(account, cancel=cancel, deadline=deadline)
                messages = cli.history(chat, profile, size=50, start=start, cancel=cancel, deadline=deadline)
                replies = []
                for message in messages:
                    reply_id = nonempty(message.get("message_id"))
                    stamp = precise_time(message)
                    if (reply_id is None or reply_id == mid or reply_id in seen
                            or message.get("deleted") is True
                            or (stamp is not None and start is not None and stamp < start)
                            or not authored_by(message, bot)
                            or mid not in (message.get("reply_to"), message.get("parent_id"), message.get("root_id"))):
                        continue
                    reply = message_text(message)
                    if reply:
                        seen.add(reply_id)
                        replies.append(reply)
                if replies:
                    cli.account(account, cancel=cancel, deadline=deadline)
                    return "\n\n".join(replies)
        except Failure as error:
            raise DeliveryFailure(str(error), "no_reply") from None
    raise DeliveryFailure("等待飞书回复超时。Tern 未收到可与本轮消息关联的回复。", "no_reply")


class Agent:
    def __init__(self, store):
        self.store = store
        self.initialized = False
        self.sid = None
        self.binding = None
        self.active = None
        self.state_lock = threading.Lock()
        self.output_lock = threading.Lock()

    def write(self, **frame):
        with self.output_lock:
            print(json.dumps({"jsonrpc": "2.0", **frame}, ensure_ascii=False), flush=True)

    def update(self, role, text):
        self.write(method="session/update", params={
            "sessionId": self.sid,
            "update": {"sessionUpdate": role + "_message_chunk", "content": {"type": "text", "text": text}},
        })

    def load(self, sid):
        binding = self.store.session(sid)
        if not binding:
            raise Failure("找不到此飞书会话。请从 Bots 的飞书智能体页打开。")
        account, chat, bot = binding
        cli = Lark()
        _, profile, owner = cli.account(account)
        history = cli.history(chat, profile)
        cli.account(account)
        self.sid, self.binding = sid, binding
        for item in history_entries(history, owner, bot):
            self.update(item["role"], item["text"])

    def prompt(self, text, cancel):
        return deliver(self.store, self.sid, self.binding, text, cancel)

    def run_prompt(self, request_id, text, cancel):
        reply, error = None, None
        try:
            reply = self.prompt(text, cancel)
        except Cancelled:
            cancel.set()
        except Failure as failure:
            error = str(failure)
        except (OSError, sqlite3.Error, ValueError):
            error = "飞书会话本地处理失败。"
        with self.state_lock:
            self.active = None
            if cancel.is_set():
                self.write(id=request_id, result={"stopReason": "cancelled"})
            elif error:
                self.write(id=request_id, error={"code": -32603, "message": error})
            else:
                self.update("agent", reply)
                self.write(id=request_id, result={"stopReason": "end_turn"})

    def request(self, frame):
        method, request_id = frame.get("method"), frame.get("id")
        params = frame.get("params")
        params = params if isinstance(params, dict) else {}
        sid = params.get("sessionId")
        with self.state_lock:
            active = self.active
            if method == "session/cancel" and active and self.sid == sid:
                active[0].set()
        if method == "session/cancel":
            if "id" in frame:
                self.write(id=request_id, result={})
            return
        if "id" not in frame:
            return
        try:
            if method == "initialize":
                if active or self.initialized:
                    raise Failure("ACP 已初始化。")
                self.initialized = True
                result = {
                    "protocolVersion": 1,
                    "agentInfo": {"name": "tern-feishu", "title": "飞书智能体"},
                    "agentCapabilities": {"loadSession": True},
                }
            elif not self.initialized:
                raise Failure("请先初始化 ACP。")
            elif method in {"session/new", "session/load", "session/prompt"}:
                if active:
                    raise Failure("此飞书会话正在等待回复。")
                if method == "session/new":
                    # There is no target in the ACP new-session request. The sidebar
                    # binds a target explicitly and opens it through session/load.
                    self.sid, self.binding = uuid.uuid4().hex, None
                    result = {"sessionId": self.sid}
                elif method == "session/load":
                    self.sid, self.binding = None, None
                    self.load(sid)
                    result = {}
                else:
                    if sid != self.sid or not self.binding:
                        raise Failure("请从 Bots 的飞书智能体页打开已选会话。")
                    blocks = params.get("prompt")
                    if not isinstance(blocks, list) or not blocks or any(
                        not isinstance(b, dict) or b.get("type") != "text" or not isinstance(b.get("text"), str)
                        for b in blocks
                    ):
                        raise Failure("飞书智能体仅支持纯文本。")
                    text = validate_text("\n".join(b["text"] for b in blocks))
                    cancel = threading.Event()
                    worker = threading.Thread(target=self.run_prompt, args=(request_id, text, cancel))
                    with self.state_lock:
                        self.active = (cancel, worker)
                    worker.start()
                    return
            else:
                self.write(id=request_id, error={"code": -32601, "message": "Method not found"})
                return
            self.write(id=request_id, result=result)
        except Failure as error:
            self.write(id=request_id, error={"code": -32603, "message": str(error)})
        except (OSError, sqlite3.Error, ValueError):
            self.write(id=request_id, error={"code": -32603, "message": "飞书会话本地处理失败。"})

    def serve(self):
        for line in sys.stdin:
            frame = read_object(line)
            if not frame or frame.get("jsonrpc") != "2.0" or not isinstance(frame.get("method"), str):
                self.write(id=frame.get("id"), error={"code": -32600, "message": "Invalid request"})
                continue
            self.request(frame)
        with self.state_lock:
            active = self.active
            if active:
                active[0].set()
        if active:
            active[1].join()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("panel", "acp", "config"))
    parser.add_argument("--state-dir", default=os.environ.get("TERN_PLUGIN_DATA"))
    args = parser.parse_args()
    os.umask(0o077)
    if args.mode == "config":
        if not args.state_dir or not Path(args.state_dir).is_absolute():
            parser.error("config requires an absolute --state-dir")
        print(json.dumps({
            "id": "tern-feishu", "name": "飞书智能体", "command": sys.executable,
            "args": ["-X", "utf8", "-I", str(Path(__file__).resolve()), "acp", "--state-dir", args.state_dir],
        }, ensure_ascii=False, indent=2))
        return 0
    try:
        store = Store(args.state_dir)
        if args.mode == "acp":
            Agent(store).serve()
        else:
            result = panel(store, Lark(), read_object(sys.stdin.read()))
            print(json.dumps(result, ensure_ascii=False))
    except (Failure, OSError, sqlite3.Error, ValueError) as error:
        message = str(error) if isinstance(error, Failure) else "飞书智能体本地处理失败。"
        if args.mode == "panel":
            status = error.status if isinstance(error, Failure) else "cli_error"
            print(json.dumps({"status": status, "message": message}, ensure_ascii=False))
        else:
            print(message, file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
