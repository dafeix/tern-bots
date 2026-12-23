#!/usr/bin/env python3
"""Local async job ledger. The job JSON is authoritative; .done is a compatibility marker."""

import fcntl
import hmac
import json
import math
import os
import re
import stat
import sys
import time
import uuid
from contextlib import contextmanager
from pathlib import Path


ACTIVE = {"queued", "working", "waiting_input"}
TERMINAL = {"failed", "timeout", "lost", "succeeded"}
JOB_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
PI_SUFFIX = re.compile(r"-pi-[0-9]+$", re.IGNORECASE)
MAX_JOB = 16 * 1024 * 1024
MAX_ARTIFACT = 2 * 1024 * 1024
MAX_TASKS = 8

# Prompts aren't needed for recovery. Redact common credential forms in agent
# output before persistence as well as when exporting an old result via CLI.
PRIVATE_BLOCK = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\Z)", re.S)
CREDENTIAL = re.compile(
    r'''(?ix)\b(?:bearer|basic)\s+[a-z0-9._~+/=-]{8,}|'''
    r'''\b(?:sk-[a-z0-9_-]{16,}|gh[pousr]_[a-z0-9]{20,}|github_pat_[a-z0-9_]{20,})|'''
    r'''\b(?:[a-z0-9]+_)*(?:token|password|passwd|secret|api[_-]?key|authorization|accessToken|clientSecret)["']?\s*[:=]\s*'''
    r'''(?:"[^"\n]*"|'[^'\n]*'|(?:bearer\s+|basic\s+)?[^\s,;]+)'''
)


def safe_output(text, token):
    text = PRIVATE_BLOCK.sub("[已脱敏]", text)
    text = CREDENTIAL.sub("[已脱敏]", text)
    return text.replace(token, "[已脱敏]") if nonempty(token) else text


def sanitize(record, token):
    for key in ("prompt", "password", "credentials", "secret", "api_key", "authorization"):
        record.pop(key, None)
    for key in ("reply", "error", "actual_model"):
        if isinstance(record.get(key), str):
            record[key] = safe_output(record[key], token)


class JobError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise JobError(message)


def valid_id(value):
    return isinstance(value, str) and JOB_ID.fullmatch(value) is not None


def nonempty(value):
    return isinstance(value, str) and bool(value.strip()) and "\0" not in value


def integer(value, minimum=1):
    # Luau numbers may arrive as integral JSON floats.
    return (type(value) is int or (type(value) is float and value.is_integer())) and value >= minimum


def unique_object(pairs):
    value = dict(pairs)
    require(len(value) == len(pairs), "JSON 含重复字段")
    return value


def json_float(value):
    result = float(value)
    require(math.isfinite(result), "JSON 数字无效")
    return result


def decode(raw):
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object,
                      parse_float=json_float, parse_constant=json_float)


def encode(value):
    return (json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")) + "\n").encode("utf-8")


def safe_regular(info):
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()


class Store:
    def __init__(self):
        self.root = Path.home() / "bots" / ".jobs"

    @contextmanager
    def locked(self, *, create=False, exclusive=False):
        """Lock the directory inode so readers don't need to create a lock file."""
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        try:
            if create:
                self.root.parent.mkdir(mode=0o700, exist_ok=True)
            parent = os.open(self.root.parent, flags)
            try:
                info = os.fstat(parent)
                require(info.st_uid == os.geteuid() and not info.st_mode & 0o022, "任务目录的父目录权限不安全")
                if create:
                    try:
                        os.mkdir(self.root.name, mode=0o700, dir_fd=parent)
                        os.fsync(parent)
                    except FileExistsError:
                        pass
                directory = os.open(self.root.name, flags, dir_fd=parent)
            finally:
                os.close(parent)
        except FileNotFoundError:
            yield None
            return
        try:
            info = os.fstat(directory)
            require(info.st_uid == os.geteuid() and not info.st_mode & 0o022, "任务目录权限不安全")
            fcntl.flock(directory, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
            yield directory
        finally:
            os.close(directory)

    @staticmethod
    def read(directory, name, limit):
        before = os.stat(name, dir_fd=directory, follow_symlinks=False)
        require(safe_regular(before), "不是安全的任务文件")
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(name, flags, dir_fd=directory)
        with os.fdopen(fd, "rb") as file:
            after = os.fstat(file.fileno())
            require(safe_regular(after) and os.path.samestat(before, after), "读取时任务文件已变化")
            require(after.st_size <= limit, "任务文件超出读取上限")
            data = file.read(limit + 1)
            require(len(data) <= limit, "任务文件超出读取上限")
            return data

    @staticmethod
    def replace(directory, name, data):
        temp = ".job-write-" + uuid.uuid4().hex
        fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
        try:
            with os.fdopen(fd, "wb") as file:
                file.write(data)
                file.flush()
                os.fsync(file.fileno())
            os.replace(temp, name, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            try:
                os.unlink(temp, dir_fd=directory)
            except FileNotFoundError:
                pass

    def write_job(self, directory, job):
        data = encode(job)
        require(len(data) <= MAX_JOB, "任务记录超出写入上限")
        self.replace(directory, job["job_id"] + ".json", data)

    def load(self, directory, jid):
        require(valid_id(jid), "无效的 job_id")
        try:
            if directory is None:
                raise FileNotFoundError
            raw = self.read(directory, jid + ".json", MAX_JOB)
        except FileNotFoundError:
            raise JobError("找不到任务") from None
        try:
            job = decode(raw)
        except (ValueError, RecursionError, JobError):
            raise JobError("任务记录 JSON 损坏") from None
        require(isinstance(job, dict) and job.get("job_id") == jid, "任务记录 ID 不匹配")
        tasks = job.get("tasks")
        require(isinstance(tasks, list) and 1 <= len(tasks) <= MAX_TASKS and all(isinstance(t, dict) for t in tasks),
                "任务清单无效")
        return job

    @staticmethod
    def record_ids(directory):
        for name in sorted(os.listdir(directory)):
            if name.endswith(".json"):
                jid = name[:-5]
                if valid_id(jid) and not PI_SUFFIX.search(jid):
                    yield jid

    def artifact_name(self, jid, index, task):
        bot = task.get("bot")
        if not nonempty(bot) or any(c in bot for c in "/\\:\r\n"):
            return None
        name = f"{jid}-{index}-{bot}.md"
        return name if task.get("output_file") == str(self.root / name) else None

    def check_task_paths(self, jid, index, task):
        require(task.get("output_file") is None or self.artifact_name(jid, index, task), "output_file 不属于该任务")
        require(task.get("reply_file") in (None, str(self.root / f"{jid}-pi-{index}.json")), "reply_file 不属于该任务")

    def create(self, job):
        jid = job.get("job_id")
        require(valid_id(jid) and not PI_SUFFIX.search(jid), "无效的 job_id 或占用 Pi 回复文件命名空间")
        require(nonempty(job.get("token")), "缺少有效 token")
        # Tern uses the empty string for its first window, not for missing metadata.
        require(isinstance(job.get("window"), str), "缺少有效 window")
        session = job.get("session")
        require(session is None or integer(session, 0) or nonempty(session), "session 无效")
        require(job.get("dispatcher") is None or nonempty(job["dispatcher"]), "dispatcher 无效")
        require(type(job.get("created_at")) in (int, float) and job["created_at"] > 0, "created_at 无效")
        sanitize(job, job["token"])
        tasks = job.get("tasks")
        require(isinstance(tasks, list) and 1 <= len(tasks) <= MAX_TASKS, "每批必须提供 1–8 项任务")
        now = int(time.time())
        for index, task in enumerate(tasks, 1):
            require(isinstance(task, dict), "任务项必须是对象")
            require(nonempty(task.get("bot")) and nonempty(task.get("agent")), "任务缺少 bot 或 agent")
            require(nonempty(task.get("cwd")) and os.path.isabs(task["cwd"]), "cwd 须为绝对路径")
            for key in ("model", "fallback_model"):
                require(task.get(key) is None or nonempty(task[key]), f"{key} 须为非空字符串")
            require(task.get("state") == "queued" and task.get("done") is False and task.get("pane") is None,
                    "新任务须为未绑定分块的 queued 状态")
            self.check_task_paths(jid, index, task)
            sanitize(task, job["token"])
            task.update(updated_at=now, done=False, can_retry=False)
        job.update(updated_at=now, done=False)

        with self.locked(create=True, exclusive=True) as directory:
            require(directory is not None, "无法创建任务目录")
            # On macOS aliases may compare equal on disk; check both case-folded
            # leftovers and exact entries. Never reuse an old namespace.
            prefix = re.escape(jid.casefold())
            stale = re.compile(prefix + r"(?:\.(?:json(?:\.tmp)?|done|keep-panes)|-[0-9]+-.*\.md|-pi-[0-9]+\.json)$", re.DOTALL)
            require(not any(stale.fullmatch(name.casefold()) for name in os.listdir(directory)),
                    "job_id 已存在或有残旧标记/产物")
            for name in (jid + ".json", jid + ".done", jid + ".keep-panes",
                         *(f"{jid}-pi-{i}.json" for i in range(1, len(tasks) + 1)),
                         *(self.artifact_name(jid, i, t) for i, t in enumerate(tasks, 1))):
                if name is None:
                    continue
                try:
                    os.stat(name, dir_fd=directory, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                raise JobError("job_id 已存在或有残旧标记/产物")
            if job.get("retry_of") is not None:
                self.check_retry(directory, job)
            self.write_job(directory, job)
        return job

    def check_retry(self, directory, job):
        ref = job["retry_of"]
        require(isinstance(ref, dict) and valid_id(ref.get("job_id")) and integer(ref.get("index")), "retry_of 无效")
        require(len(job["tasks"]) == 1, "重试单只能包含一项")
        source = self.load(directory, ref["job_id"])
        index = int(ref["index"])
        require(index <= len(source["tasks"]), "retry_of index 越界")
        original, new = source["tasks"][index - 1], job["tasks"][0]
        require(task_state(source, original) == "failed" and original.get("can_retry") is True,
                "原任务未显式允许重试")
        require(all(original.get(k) == new[k] for k in ("bot", "cwd")) and source.get("dispatcher") == job.get("dispatcher"),
                "重试单的 bot、cwd 或 dispatcher 不匹配")
        # The child record itself is the reservation: there is no two-file commit.
        # Fail closed if a candidate record cannot be read to check its lineage.
        for jid in self.record_ids(directory):
            other = self.load(directory, jid).get("retry_of")
            require(not (isinstance(other, dict) and other.get("job_id") == ref["job_id"]
                         and other.get("index") == index), "该原任务已创建过重试单")

    def reconcile_done(self, directory, job):
        """Run only after JSON commit. A repeated terminal callback repairs a missing marker."""
        if job["done"]:
            name = job["job_id"] + ".done"
            data = str(job["updated_at"]).encode("ascii")
            try:
                if self.read(directory, name, 128) == data:
                    return
            except (JobError, OSError):
                pass
            try:
                self.replace(directory, name, data)
            except OSError:
                raise JobError("任务终态已保存，但无法同步 .done；可重送相同回调") from None

    def mutate(self, op, request):
        jid, token, index, patch = (request.get(k) for k in ("job_id", "token", "index", "patch"))
        require(nonempty(token) and integer(index) and isinstance(patch, dict), "token、index 或 patch 无效")
        index = int(index)
        with self.locked(exclusive=True) as directory:
            job = self.load(directory, jid)
            saved_token = job.get("token")
            require(nonempty(saved_token) and hmac.compare_digest(saved_token.encode(), token.encode()), "token 不匹配")
            require(index <= len(job["tasks"]), "index 越界")
            task = job["tasks"][index - 1]
            state = task.get("state")
            require(isinstance(state, str) and state in ACTIVE | TERMINAL, "任务状态无效")
            pane = patch.get("pane")
            require(pane is None or integer(pane, 0), "pane 无效")
            if op == "update":
                require(integer(pane, 0) and pane == task.get("pane"), "pane 不匹配")
            elif state != "queued":
                require(pane == task.get("pane"), "pane 不匹配")
            if state in TERMINAL or (op == "launch" and state != "queued"):
                self.reconcile_done(directory, job)
                return job

            target = patch.get("state", "working" if op == "launch" else state)
            require(isinstance(target, str) and target in (ACTIVE | TERMINAL) - {"queued"}, "patch.state 无效")
            if op == "launch":
                require(integer(pane, 0) or target in {"failed", "timeout", "lost"}, "launch 须绑定 pane 或报告未启动失败")
            for key in ("bot", "cwd", "output_file"):
                require(key not in patch or patch[key] == task.get(key), f"不能变更任务的 {key}")
            if target == "failed" and pane is None and patch.get("not_started") is not True:
                target = "lost"
            sanitize(patch, saved_token)
            task.update(patch)
            self.check_task_paths(jid, index, task)
            now = int(time.time())
            task.update(state=target, done=target in TERMINAL, updated_at=now,
                        can_retry=target == "failed" and patch.get("can_retry") is True)
            job.update(updated_at=now, done=all(t["state"] in TERMINAL for t in job["tasks"]))
            self.write_job(directory, job)
            self.reconcile_done(directory, job)
            return job

    def recover(self, request):
        window = request.get("window")
        require(isinstance(window, str), "window 无效")
        jobs = []
        with self.locked() as directory:
            if directory is not None:
                for jid in self.record_ids(directory):
                    try:
                        job = self.load(directory, jid)
                    except (JobError, OSError):
                        continue
                    if job.get("window") == window and not all(task_state(job, t) in TERMINAL for t in job["tasks"]):
                        jobs.append(job)
        return {"jobs": jobs}

    def describe(self, directory, job):
        """Export result fields, not the write token, prompts, or arbitrary metadata."""
        token = job.get("token")

        def scrub(text):
            return safe_output(text, token)

        def select(source, keys):
            return {key: scrub(source[key]) if isinstance(source[key], str) else source[key]
                    for key in keys if key in source and type(source[key]) in (str, int, float, bool, type(None))}

        jid = job["job_id"]
        view = select(job, ("job_id", "window", "session", "dispatcher", "created_at", "updated_at"))
        ref = job.get("retry_of")
        if isinstance(ref, dict) and valid_id(ref.get("job_id")) and integer(ref.get("index")):
            view["retry_of"] = select(ref, ("job_id", "index"))
        tasks = []
        for index, task in enumerate(job["tasks"], 1):
            state = task_state(job, task)
            visible = select(task, ("bot", "agent", "model", "fallback_model", "actual_model", "cwd", "pane",
                                    "created_at", "updated_at", "started_at", "finished_at", "keep_pane",
                                    "read_only", "readOnly", "reply", "error"))
            visible.update(state=state, done=state in TERMINAL, artifact_exists=False)
            if state == "failed" and task.get("can_retry") is True:
                visible["can_retry"] = True
            # A recorded path is not authority to read an arbitrary file.
            if task.get("read_only") is not True and task.get("readOnly") is not True:
                name = self.artifact_name(jid, index, task)
                if name is not None:
                    visible["output_file"] = scrub(str(self.root / name))
                    try:
                        artifact = self.read(directory, name, MAX_ARTIFACT).decode("utf-8")
                        if artifact:
                            visible.update(artifact=scrub(artifact), artifact_exists=True)
                    except FileNotFoundError:
                        pass
                    except (JobError, OSError, UnicodeError):
                        # Keep unsafe/unreadable paths out of the output as well.
                        del visible["output_file"]
                        visible["artifact_unavailable"] = True
            tasks.append(visible)
        state = batch_state(tasks)
        view.update(tasks=tasks, state=state, done=state in TERMINAL)
        return view

    def status(self, jid, timeout=None):
        if timeout is None:
            with self.locked() as directory:
                return self.describe(directory, self.load(directory, jid)), 0

        deadline = time.monotonic() + timeout
        while True:
            with self.locked() as directory:
                job = self.load(directory, jid)
                if all(task_state(job, t) in TERMINAL for t in job["tasks"]):
                    view = self.describe(directory, job)
                    return view, 0 if view["state"] == "succeeded" else 3
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(0.5, remaining))

        # Linearize the last read and keep marker with helper writes. No job state
        # changes, no redispatch, and never truncate an existing path.
        with self.locked(exclusive=True) as directory:
            view = self.describe(directory, self.load(directory, jid))
            if view["done"]:
                return view, 0 if view["state"] == "succeeded" else 3
            name = jid + ".keep-panes"
            try:
                fd = os.open(name, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600, dir_fd=directory)
                os.close(fd)
                saved = True
            except FileExistsError:
                try:
                    saved = safe_regular(os.stat(name, dir_fd=directory, follow_symlinks=False))
                except OSError:
                    saved = False
            except OSError:
                saved = False
            view.update(wait_timed_out=True, keep_panes_requested=saved)
            return view, 124


def task_state(job, task):
    state = task.get("state")
    if not isinstance(state, str):
        state = ""
    # Older launch errors could leave a running pane without recording its ID.
    if (state == "failed" and task.get("can_retry") is True and task.get("pane") is None
            and task.get("not_started") is not True):
        return "lost"
    if state in TERMINAL:
        return state
    # The old writer used idle/done for success, exited/closed for lost, and
    # sometimes only done+error (notably when start_bot failed).
    if state in {"exited", "closed"}:
        return "lost"
    if task.get("done", job.get("done")) is True:
        if task.get("error") is not None:
            return "failed"
        if state in {"", "idle", "done"}:
            return "succeeded"
    return state if state in ACTIVE else "unknown"


def batch_state(tasks):
    states = {t["state"] for t in tasks}
    order = ("failed", "timeout", "lost", "succeeded") if states <= TERMINAL else (
        "waiting_input", "working", "queued", "unknown")
    return next(state for state in order if state in states)


def main(args):
    try:
        store = Store()
        op = args[0] if args else None
        if op in {"create", "launch", "update", "recover"} and len(args) == 1:
            raw = sys.stdin.buffer.read(MAX_JOB + 1)
            require(len(raw) <= MAX_JOB, "请求超出读取上限")
            try:
                request = decode(raw)
            except (ValueError, RecursionError, JobError):
                raise JobError("stdin 须为单个有效 JSON 对象") from None
            require(isinstance(request, dict), "stdin 须为单个有效 JSON 对象")
            result = store.create(request) if op == "create" else (
                store.recover(request) if op == "recover" else store.mutate(op, request))
            code = 0
        elif op == "status" and len(args) == 2:
            result, code = store.status(args[1])
        elif op == "wait" and len(args) == 3:
            timeout = args[2]
            require(timeout.isascii() and timeout.isdecimal(), "timeout 须为 1–3600 秒")
            timeout = timeout.lstrip("0")
            require(1 <= len(timeout) <= 4 and 1 <= int(timeout) <= 3600, "timeout 须为 1–3600 秒")
            result, code = store.status(args[1], int(timeout))
        elif op == "uuid" and len(args) == 1:
            result, code = "job-" + str(uuid.uuid4()), 0
        else:
            raise JobError("无效的 job_store 操作或参数")
        output = encode(result)
    except JobError as error:
        output, code = encode({"error": str(error)}), 1
    except (OSError, ValueError, RecursionError, OverflowError, TypeError):
        output, code = encode({"error": "无法安全处理任务记录"}), 1
    sys.stdout.buffer.write(output)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
