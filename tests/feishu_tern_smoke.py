"""Opt-in smoke tests using a real Tern binary and the synthetic Feishu CLI."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

from feishu_test import BRIDGE, REPO, Fixture


AGENT = "tern-feishu"


def until(probe, label, seconds=6):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        result = probe()
        if result:
            return result
        time.sleep(0.06)
    raise RuntimeError(label)


class Tern:
    def __init__(self, binary, fixture, launch_services=False):
        self.binary = binary
        self.launch_services = launch_services
        self.fixture = fixture
        self.root = fixture.root
        self.config = self.root / "config"
        self.socket = (rf"\\.\pipe\{self.root.name}-daemon" if os.name == "nt" else self.root / "d.sock")
        if os.name == "nt":
            with socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                self.control = str(listener.getsockname()[1])
        else:
            self.control = self.root / "c.sock"
        self.state = self.config / "plugin-data" / "tern-bots"
        fixture.state = self.state
        self.config.mkdir()
        self.fixture_root = self.root / "crates" / "tern"
        (self.fixture_root / "goldens" / "fixtures").mkdir(parents=True)
        plugin_fixtures = self.fixture_root.parent / "plugins" / "fixtures"
        plugin_fixtures.mkdir(parents=True)
        if os.name != "nt":
            (plugin_fixtures / "tern-bots").symlink_to(REPO, target_is_directory=True)
        plugins = self.config / "plugins"
        plugins.mkdir()
        (plugins / "tern-bots.path").write_text(str(REPO) + "\n", encoding="utf-8")
        entry = json.loads(subprocess.check_output(
            [sys.executable, "-X", "utf8", "-I", BRIDGE, "config", "--state-dir", self.state], encoding="utf-8"))
        self.env = {k: v for k, v in fixture.env.items() if not (
            k.startswith("TERN_") and k not in ("TERN_FEISHU_CLI", "TERN_FEISHU_FIXTURE_DIR")
            or k in {"TMUX", "STY", "ZELLIJ", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"}
        )}
        bindir = self.root / "bin"
        bindir.mkdir()
        if os.name != "nt":
            (bindir / "python3").symlink_to(sys.executable)
            (bindir / "tern").symlink_to(self.binary)
        self.env.update(TERN_CONFIG_DIR=str(self.config), TERN_DAEMON_SOCKET=str(self.socket),
                        STENCIL_LOG_DIR=str(self.root / "logs"), ZDOTDIR=str(self.root),
                        STENCIL_FIXTURE_ROOT=str(self.fixture_root),
                        PATH=f"{bindir}:/usr/bin:/bin:/usr/sbin:/sbin")
        if os.name == "nt":
            self.env.update(PATH=os.pathsep.join((str(Path(self.binary).parent), str(Path(sys.executable).parent),
                                                  os.environ["PATH"])), USERPROFILE=str(self.root))
        entry["env"] = {k: self.env[k] for k in ("TERN_FEISHU_CLI", "TERN_FEISHU_FIXTURE_DIR")}
        (self.config / "settings.json").write_text(json.dumps({"agents": {"custom": [entry]}}))
        (self.config / "welcomed").touch()

    def run(self, *args, check=True, timeout=5):
        proc = subprocess.run([self.binary, *args], env=self.env, cwd=self.root,
                              capture_output=True, encoding="utf-8", timeout=timeout)
        if check and proc.returncode != 0:
            raise RuntimeError(f"Tern {args[0]} failed: {(proc.stderr or proc.stdout).strip()[-1200:]}")
        return proc.stdout.strip()

    def ctl(self, *args, timeout=5):
        output = self.run("ctl", "--control", self.control, *args, timeout=timeout)
        try:
            value = json.loads(output)
        except ValueError:
            return output
        if isinstance(value, dict) and value.get("ok") is False:
            raise RuntimeError(f"Tern control {args[0]}: {value.get('error')}")
        return output

    @staticmethod
    def listening(endpoint):
        if isinstance(endpoint, Path):
            return endpoint.exists()
        if endpoint.isdecimal():
            try:
                with socket.create_connection(("127.0.0.1", int(endpoint)), timeout=0.05):
                    return True
            except OSError:
                return False
        import ctypes

        return bool(ctypes.windll.kernel32.WaitNamedPipeW(ctypes.c_wchar_p(endpoint), 1))

    @contextmanager
    def start(self, socket, *args):
        path = self.root / ("tern-window-smoke.log" if socket == self.control else "tern-daemon-smoke.log")
        argv = [self.binary, *args]
        if self.launch_services and socket == self.control:
            app = Path(self.binary).parents[2]
            if sys.platform != "darwin" or app.suffix != ".app":
                raise RuntimeError("--launch-services needs a macOS Tern.app binary")
            argv = ["/usr/bin/open", "-n", "-g", "-j", "-W", "-a", app,
                    "--stdout", path, "--stderr", self.root / "tern-smoke.stderr"]
            for name in ("HOME", "PATH", "ZDOTDIR", "TERN_CONFIG_DIR", "TERN_DAEMON_SOCKET", "STENCIL_LOG_DIR",
                         "STENCIL_FIXTURE_ROOT", "TERN_FEISHU_CLI", "TERN_FEISHU_FIXTURE_DIR"):
                argv.extend(("--env", f"{name}={self.env[name]}"))
            argv.extend(("--args", *args))
        with path.open("w") as log:
            proc = subprocess.Popen(argv, env=self.env, cwd=self.root,
                                    stdout=log, stderr=log, start_new_session=True)
            def ready():
                if proc.poll() is not None:
                    return True
                if not self.listening(socket):
                    return False
                if socket != self.control:
                    return True
                try:
                    return bool(self.ctl("state", timeout=1))
                except (RuntimeError, subprocess.TimeoutExpired):
                    return False

            try:
                try:
                    until(ready, "Tern control was not ready", 25 if os.name == "nt" and socket == self.control else 6)
                except RuntimeError as error:
                    system_log = self.root / "logs" / ("tern.log" if socket == self.control else "tern-daemon.log")
                    text = path.read_text(encoding="utf-8", errors="replace")
                    if not text.strip() and system_log.exists():
                        text = system_log.read_text(encoding="utf-8", errors="replace")
                    raise RuntimeError(f"{error}: {text.strip()[-1600:]}") from None
                if proc.poll() is not None:
                    raise RuntimeError(path.read_text().strip()[-1200:])
                yield
            finally:
                if proc.poll() is None:
                    try:
                        if socket == self.control and self.listening(socket):
                            self.run("ctl", "--control", socket, "quit", check=False, timeout=2)
                        elif socket == self.socket and self.listening(socket):
                            for name in ("fixture-first", "fixture-reopen"):
                                self.run("kill", "session", name, check=False, timeout=2)
                    except (OSError, subprocess.TimeoutExpired):
                        pass
                    finally:
                        if proc.poll() is None:
                            proc.terminate()
                        try:
                            proc.wait(timeout=2)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait(timeout=2)

    def daemon_smoke(self):
        f = self.fixture
        result = f.call("search", query="合成")
        sid = f.call("open", account=result["account"], agent=result["agents"][0])["session"]
        with self.start(self.socket, "daemon", "--socket", self.socket):
            first = self.run("new", "session", "fixture-first", "--cwd", self.root, "--",
                             self.binary, "acp", AGENT, "--resume", sid)
            until(lambda: f.commands("+chat-messages-list"), "Tern did not load fixture history")
            until(lambda: "飞书智能体" in self.run("capture", first, "--surfaces"),
                  "Tern did not expose a native ACP surface")
            assert f.commands("+messages-send") == []
            reopened = self.run("new", "session", "fixture-reopen", "--cwd", self.root, "--",
                                self.binary, "acp", "--resume", f"{AGENT}:{sid}", "--prompt", "仅发送给 fixture")
            until(lambda: any("--start" in call for call in f.commands("+chat-messages-list")),
                  "Tern did not load, prompt and poll the fixture after reopen")
            until(lambda: "飞书智能体" in self.run("capture", reopened, "--surfaces"),
                  "Tern did not reopen a native ACP surface")
            assert len(f.commands("+messages-send")) == 1
        print("Tern daemon: native surface, first load, prefixed reopen and fixture prompt passed.")

    def elements(self, selector):
        def descend(nodes):
            for node in nodes:
                yield node
                yield from descend(node.get("children", []))
        output = json.loads(self.ctl("tree", selector))
        return list(descend(output["nodes"]))

    def click_node(self, node, *options):
        x, y, w, h = node["rect"]
        self.ctl("click", str(round(x + w / 2)), str(round(y + h / 2)), *options)

    def text_click(self, selector, content, *options):
        node = until(lambda: next((item for item in self.elements(selector) if item.get("text") == content), None),
                     f"missing {content!r} in {selector}")
        return self.click_node(node, *options)

    def panel_probe(self, **request):
        output = self.root / "probe-result.json"
        output.unlink(missing_ok=True)
        (self.root / "probe.json").write_text(json.dumps(request))
        self.ctl("plugins", "run", "plugin.tern-bots.fixture-probe")
        return json.loads(until(lambda: output.read_text() if output.exists() else None, "probe did not run"))

    def prepare_offscreen(self):
        account, sid, target = self.fixture.seed_legacy()
        for name, role in (("合成智能体", "验收"), ("合成统筹", "统筹")):
            local = self.root / "bots" / name
            local.mkdir(parents=True)
            (local / "SOUL.md").write_text("本地成员说明 " + name)
            (local / "MEMORY.md").write_text("合成记忆")
            (local / "bot.json").write_text(json.dumps({"role": role}, ensure_ascii=False))
        fixture = self.fixture_root.parent / "plugins" / "fixtures" / "tern-bots"
        fixture.unlink()
        shutil.copytree(REPO, fixture, ignore=shutil.ignore_patterns(".git", "__pycache__"))
        worker = self.root / "team-fixture.py"
        worker.write_text("""
import json
from pathlib import Path
import sys
reply_path, text, calls = sys.argv[1:]
Path(calls).write_text(text)
Path(reply_path).write_text(json.dumps({"reply": "合成本地回复"}, ensure_ascii=False))
""")
        # Exercise the team's real window route, substituting only the model process.
        with (fixture / "window.luau").open("a") as handle:
            handle.write(f"""
local fixture_root = {json.dumps(str(self.root))}
local real_build = bots.build_command
bots.build_command = function(name, sid, prompt, reply_file, tsid, agent, cwd)
    if name == "合成智能体" and reply_file and prompt then
        return table.concat({{ {json.dumps(sys.executable)}, bots.shq(fixture_root .. "/team-fixture.py"),
            bots.shq(reply_file), bots.shq(prompt), bots.shq(fixture_root .. "/team-sent") }}, " "), "fixture", "pi"
    end
    return real_build(name, sid, prompt, reply_file, tsid, agent, cwd)
end
tern.command({{
    id = "fixture-probe", title = "Synthetic Feishu regression probe",
    run = function(cx)
        local req = tern.json.decode(tern.fs.read(fixture_root .. "/probe.json"))
        if req.forget then
            tern.kv.set(keys.FEISHU_PANES, nil)
            sync_live_snapshot(cx)
        end
        if req.stale then
            tern.kv.set(keys.FEISHU_PANES, {{ [req.stale.sid] = req.stale.pane }})
        end
        local out = {{ panes = cx.session:panes(), agents = cx.agents:list(), tracked = tracked_feishu_panes() }}
        if req.pane then
            local ok, problem = pcall(function() cx.agents:ask(req.pane, "仅限 fixture 编程投递") end)
            out.ask_ok, out.ask_error = ok, if ok then nil else tostring(problem)
            if ok then
                cx.agents:wait(req.pane, {{ timeout = 2500 }}):next(function(reply, err)
                    tern.fs.write(fixture_root .. "/probe-wait.json", tern.json.encode({{ reply = reply, error = err }}))
                end)
            end
        end
        tern.fs.write(fixture_root .. "/probe-result.json", tern.json.encode(out))
    end,
}})
""")
        return account, sid, target

    def windows_panel_smoke(self):
        from feishu_delegate import Store

        account, _, _ = self.fixture.seed_legacy(name="大飞分身")
        suggestion = "隔离分身建议验收"
        with Store(str(self.state)).connect() as db:
            db.execute("UPDATE settings SET bound = ?", (account,))
            db.execute("""INSERT INTO items (id, account, message_id, chat, source, thread, created, label, context)
                          VALUES ('fixture-item', ?, 'om_fixture', 'oc_fixture', 'direct', '', ?, ?, '[]')""",
                       (account, int(time.time()), suggestion))
        # The first executable is not a Python interpreter. The plugin must
        # probe without running any Feishu request and continue to the next one.
        non_python = self.root / "不支持的 Python"
        non_python.mkdir()
        shutil.copyfile(Path(self.env["SYSTEMROOT"]) / "System32/where.exe", non_python / "python.exe")
        self.env["PATH"] = str(non_python) + os.pathsep + self.env["PATH"]

        name, title = "合成本地 Bot", "Windows 本地历史验收"
        bot = self.root / "bots" / name
        bot.mkdir(parents=True)
        (bot / "SOUL.md").write_text("合成说明", encoding="utf-8")
        (bot / "bot.json").write_text('{"agent":"pi"}', encoding="utf-8")  # Never launch a live agent on failure.
        alias = self.root / "Bot 别名"
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", alias, bot],
                       capture_output=True, check=True, timeout=5)

        launch_bot = self.root / "bots" / "启动验收 Bot"
        launch_bot.mkdir()
        (launch_bot / "SOUL.md").write_text("验证 Windows OMP 启动", encoding="utf-8")
        preview = self.root / "launch.json"
        work = self.root / "项目 [中文]"
        work.mkdir()
        prompt = "中文 /literal 'quote' \"double\"\nsecond $line"
        plugin = self.root / "隔离插件 🚀"
        shutil.copytree(REPO, plugin, ignore=shutil.ignore_patterns(".git", "__pycache__"))
        (self.config / "plugins/tern-bots.path").write_text(str(plugin) + "\n", encoding="utf-8")
        with (plugin / "window.luau").open("a", encoding="utf-8") as source:
            source.write(f"""
tern.command({{
    id = "windows-launch-probe", title = "Windows launch probe",
    run = function(cx)
        local cmd, sid = bots.build_command(
            {json.dumps(launch_bot.name, ensure_ascii=False)}, nil,
            {json.dumps(prompt, ensure_ascii=False)}, nil, current_session_id(cx), nil,
            {json.dumps(work.as_posix(), ensure_ascii=False)}
        )
        tern.fs.write({json.dumps(preview.as_posix(), ensure_ascii=False)}, tern.json.encode({{cmd = cmd, sid = sid}}))
    end,
}})
""")

        with (self.start(self.socket, "daemon", "--socket", self.socket),
              self.start(self.control, "--control", self.control, "--dir", self.root)):
            session, = json.loads(self.run("ls", "--json"))["sessions"]
            # A shell can report the uncanonicalized spelling after startup.
            emitter = self.root / "report-cwd.py"
            emitter.write_text("import sys\nprint('\\x1b]7;' + sys.argv[1] + '\\x07', flush=True)\nsys.stdin.read(1)\n",
                               encoding="utf-8")
            self.run("new", "tab", "--cwd", self.root, "--keep-open", "--", sys.executable, emitter, alias.as_uri())

            def reported_alias():
                current, = json.loads(self.run("ls", "--json"))["sessions"]
                return next((block for tab in current["tabs"] for block in tab["blocks"]
                             if block.get("cwd") and Path(block["cwd"]) == alias), None)

            anchor = until(reported_alias, "Tern terminal did not report the junction spelling")
            request = self.root / "bots/.dispatch-selfcheck/request.json"
            request.parent.mkdir()
            request.write_text(json.dumps({"op": "dispatch", "async": True, "anchor": anchor["id"],
                                           "tasks": [{"bot": name, "prompt": "不应派给自己"}]}), encoding="utf-8")
            self.run("open", request)
            result_file = request.with_name("result.json")
            result = until(lambda: result_file.read_text(encoding="utf-8") if result_file.is_file() else "",
                           "Tern did not consume the aliased dispatch request")
            assert "不能把任务派给发起派单的 Bot 自己" in json.loads(result).get("error", ""), result

            self.ctl("plugins", "run", "plugin.tern-bots.windows-launch-probe")
            launch = json.loads(until(lambda: preview.read_text(encoding="utf-8") if preview.is_file() else "",
                                      "Tern did not build the Windows OMP command"))
            stub = self.root / "stub"
            stub.mkdir()
            capture = self.root / "capture.py"
            capture.write_text("import json, os, sys; print(json.dumps([os.getcwd(), sys.argv[1:]]))\n",
                               encoding="utf-8")
            (stub / "omp").write_text(f'#!/bin/bash\nexec "{Path(sys.executable).as_posix()}" "{capture.as_posix()}" "$@"\n',
                                      encoding="utf-8", newline="\n")
            env = dict(self.env, PATH=str(stub) + os.pathsep + self.env["PATH"])
            bash = Path(self.env["PROGRAMFILES"]) / "Git/bin/bash.exe"
            for shell in ([bash, "-c"], ["powershell.exe", "-NoProfile", "-Command"]):
                proc = subprocess.run([*shell, launch["cmd"]], env=env, cwd=work, check=True,
                                      capture_output=True, timeout=8)
                cwd, argv = json.loads(proc.stdout)
                assert Path(cwd) == work and argv[-2:] == ["--", prompt] and launch["sid"] in argv, (shell, cwd, argv)
            folder = bot / "sessions" / f"s-{session['id']}"
            folder.mkdir(parents=True)
            history = folder / "2025-01-01T09-00-00_hist.jsonl"
            lines = ({"title": title}, {"cwd": str(self.root)}, {"type": "message"})
            history.write_bytes("\r\n".join(json.dumps(row, ensure_ascii=False) for row in lines).encode("utf-8"))
            self.ctl("plugins", "run", "plugin.tern-bots.sidebar")
            self.text_click(".tb-bot .tb-row-name", name)
            self.text_click(".tb-hist .tb-row-name", title, "right")
            self.text_click('[role="menuitem"]', "删除历史会话")
            until(lambda: "删除历史会话？" in self.ctl("tree"), "history deletion confirmation did not open")
            self.ctl("click", '.sf-overlay button[title="删除"]')
            until(lambda: not history.exists(), "confirmed local history was not deleted")
            self.ctl("click", ".tb-page-tabs>button:nth-child(2)")
            until(lambda: "合成用户 A" in self.ctl("tree"), "Windows panel did not load the Feishu identity")
            self.text_click(".tb-bot .tb-row .tb-row-name", "大飞分身", "right")
            self.text_click('[role="menuitem"]', "查看飞书历史…")
            until(lambda: "合成历史" in self.ctl("tree"), "Windows panel did not display Feishu history")
            self.ctl("key", "Escape")
            self.text_click(".tb-bot .tb-row .tb-row-name", "大飞分身")
            self.text_click(".tb-personal-entry .tb-btn-label", "回复建议")
            until(lambda: suggestion in self.ctl("tree"), "Windows delegate inbox did not load the fixture suggestion")
            assert self.fixture.commands("+messages-send") == []
        print("Tern Windows window: history, deletion, aliased dispatch guard, OMP shells and Feishu inbox passed.")

    def offscreen_smoke(self):
        f = self.fixture
        account, sid, target = self.prepare_offscreen()
        team, cloud = ".tb-page-tabs>button:nth-child(1)", ".tb-page-tabs>button:nth-child(2)"
        row_names = ".tb-bot .tb-row-name"
        button = lambda label: f'.sf-overlay button[title="{label}"]'

        def tree():
            return self.ctl("tree")

        def has(label):
            return label in tree()

        def expect(label, seconds=6):
            return until(lambda: has(label), f"missing UI text: {label}", seconds)

        def names():
            return [item["text"] for item in self.elements(row_names) if item.get("text") not in (None, "飞书单聊")]

        def expect_names(ordered):
            until(lambda: names() == ordered, f"expected roster {ordered}, observed {names()}")

        def type_text(selector, message):
            until(lambda: self.elements(selector), f"input did not mount: {selector}")
            self.ctl("click", selector)
            self.ctl("type", json.dumps(message, ensure_ascii=False))
            self.ctl("wait", "100")

        def row_menu(name, item):
            self.text_click(".tb-bot .tb-row .tb-row-name", name, "right")
            self.text_click('[role="menuitem"]', item)

        def state():
            return json.loads(self.ctl("state"))

        with self.start(self.control, "serve", "--control", self.control, "--out", self.root, "--dir", self.root):
            self.ctl("plugins", "fixtures")
            self.ctl("plugins", "run", "plugin.tern-bots.sidebar")
            expect("团队 2")
            expect_names(["合成统筹", "合成智能体"])
            self.ctl("click", '.tb-nav [title="新建 Bot"]')
            expect("角色模板")
            self.ctl("key", "Escape")
            self.ctl("click", '.tb-nav [title="搜索 Bot (/)"]')
            type_text(".sf-main .sf-input", "本地成员说明 合成统筹")
            expect_names(["合成统筹"])
            self.ctl("click", cloud)
            expect("飞书 1")
            expect("合成用户 A")
            expect_names(["合成智能体"])
            assert not has("本地成员说明")
            assert not f.commands("+search-bot")
            self.ctl("click", team)
            expect_names(["合成统筹"])
            self.ctl("click", '.tb-nav [title="搜索 Bot (/)"]')
            expect_names(["合成统筹", "合成智能体"])

            self.ctl("click", cloud)
            self.ctl("click", '.tb-nav [title="筛选飞书成员 (/)"]')
            type_text(".sf-main .sf-input", "不存在")
            expect("没有匹配的飞书成员")
            assert not f.commands("+search-bot")
            self.ctl("click", '.tb-nav [title="筛选飞书成员 (/)"]')
            self.ctl("click", '.tb-nav [title="添加飞书成员"]')
            type_text(".sf-overlay .sf-input", "合成")
            self.ctl("click", button("搜索"))
            expect("仅可收藏智能体")
            assert not has("普通机器人")
            expect_names(["合成智能体"])
            self.ctl("click", '.tb-add-result button[title="添加"]')
            until(lambda: len(f.call("status")["members"]) == 2, "unbound member was not saved")
            self.ctl("key", "Escape")
            expect("飞书 2")
            row_menu("仅可收藏智能体", "打开单聊")
            expect("尚未绑定单聊")
            assert not f.commands("+chat-messages-list") and not f.commands("+messages-send")

            row_menu("合成智能体", "编辑 Tern 资料…")
            expect("编辑 Tern 资料")
            for index, value in enumerate(("合成云别名", "云角色", "飞书本地备注")):
                inputs = [node for node in self.elements(".sf-overlay .sf-input") if node["class"].startswith("sf sf-input")]
                self.click_node(inputs[index])
                self.ctl("type", json.dumps(value, ensure_ascii=False))
                self.ctl("wait", "100")
            self.ctl("click", button("star"))
            self.ctl("click", button("保存"))
            until(lambda: "合成云别名" in names(), "profile did not return to the updated roster")
            saved = next(member for member in f.call("status")["members"] if member["open_id"] == target["bot"])
            assert (saved["alias"], saved["role"], saved["note"], saved["icon"]) == (
                "合成云别名", "云角色", "飞书本地备注", "star")
            self.ctl("click", team)
            expect_names(["合成统筹", "合成智能体"])
            assert not has("飞书本地备注")
            self.ctl("click", cloud)
            expect_names(["合成云别名", "仅可收藏智能体"])

            # A real Tern drag, using the rendered row rectangles.
            a, b = [node for node in self.elements(".tb-bot > .tb-row") if "tb-row" in node["class"].split()]
            x, y, _, h = a["rect"]
            bx, by, _, bh = b["rect"]
            self.ctl("down", str(round(x + 8)), str(round(y + h / 2)))
            self.ctl("move", str(round(x + 8)), str(round(y + h)))
            self.ctl("move", str(round(bx + 8)), str(round(by + bh - 2)))
            self.ctl("up", str(round(bx + 8)), str(round(by + bh - 2)))
            until(lambda: names()[0] == "仅可收藏智能体", "Feishu drag order did not render")
            self.ctl("click", '.tb-nav [title="刷新"]')
            until(lambda: f.call("status")["members"][0]["open_id"] == "ou_fixture_unavailable", "drag order did not persist")

            row_menu("合成云别名", "查看飞书历史…")
            expect("合成历史提示")
            self.ctl("click", button("加载更早"))
            expect("更早的合成消息")
            assert [item["text"] for item in self.elements(".tb-feishu-message .tb-wrap") if item.get("text")].count("合成历史") == 1
            self.ctl("key", "Escape")
            older_loads = len(f.commands("+chat-messages-list"))
            before_reopen = f.commands("+messages-send")
            self.panel_probe(stale={"sid": sid, "pane": 1})
            row_menu("合成云别名", "打开单聊")
            expect("合成历史")
            first = state()
            pane = first["focused"]["id"]
            assert pane != 1
            assert len(f.commands("+chat-messages-list")) == older_loads + 1
            assert f.commands("+messages-send") == before_reopen
            assert f.call("open", account=account, target=target)["session"] == sid
            loaded = len(f.commands("+chat-messages-list"))
            assert not self.panel_probe(forget=True)["tracked"]
            self.ctl("tab", "prev")
            self.ctl("wait", "200")
            row_menu("合成云别名", "聚焦单聊")
            until(lambda: state().get("focused", {}).get("id") == pane, "existing ACP pane was not focused")
            assert len(state()["tabs"]) == len(first["tabs"])
            assert len(f.commands("+chat-messages-list")) == loaded

            before = len(f.commands("+messages-send"))
            self.ctl("type", json.dumps("原生 fixture 提示", ensure_ascii=False))
            self.ctl("key", "Enter")
            until(lambda: len(f.commands("+messages-send")) == before + 1, "native composer did not send")
            expect("可读正文", 10)
            own = f.commands("+messages-send")[-1]
            assert own[own.index("--text") + 1] == "原生 fixture 提示"

            # Probe the exact native pane contract. A host can accept ask() while
            # it merely places text in the composer and leaves it unsent.
            readback = self.panel_probe(pane=pane)
            self.ctl("wait", "3000")
            programmatic = len(f.commands("+messages-send")) > before + 1
            print(f"ACP programmatic ask: submitted={programmatic}, API accepted={readback['ask_ok']}, "
                  f"draft visible={has('仅限 fixture 编程投递')}", flush=True)
            probe_wait = self.root / "probe-wait.json"
            if probe_wait.exists():
                print(f"ACP programmatic wait: {probe_wait.read_text()}", flush=True)
            assert readback["tracked"][sid] == pane
            if programmatic:
                expect("可读正文", 10)
            self.ctl("tab", "prev")
            row_menu("合成云别名", "分屏对话")
            until(lambda: state()["focused"]["id"] == pane and len(state()["panes"]) >= 3, "ACP was not moved into split")
            row_menu("合成云别名", "停靠单聊")
            expect("已停靠")
            assert all(block["id"] != pane for block in state()["panes"])
            row_menu("合成云别名", "恢复单聊")
            until(lambda: state()["focused"]["id"] == pane, "parked ACP pane was not restored")
            row_menu("合成云别名", "关闭 Tern 会话")
            until(lambda: all(block["id"] != pane for block in state()["panes"]), "ACP pane did not close")
            assert f.call("open", account=account, target=target)["session"] == sid
            native_sends = f.commands("+messages-send")
            assert 1 <= len(native_sends) - before <= 2
            assert all(call[call.index("--text") + 1] in ("原生 fixture 提示", "仅限 fixture 编程投递")
                       for call in native_sends[before:]), native_sends[before:]
            print("Offscreen: shared roster, local details, legacy migration, history paging, native focus/split/park/restore/close.", flush=True)

            self.ctl("click", '.tb-nav [title="添加飞书成员"]')
            type_text(".sf-overlay .sf-input", "异常")
            self.ctl("click", button("搜索"))
            expect("合成接收失败")
            self.ctl("click", '.tb-add-result button[title="添加"]')
            until(lambda: len(f.call("status")["members"]) == 3, "failed-receive fixture was not added")
            self.ctl("key", "Escape")
            (f.root / "user").write_text("b")
            self.ctl("click", '.tb-nav [title="刷新"]')
            expect("合成用户 B")
            expect_names([])
            (f.root / "user").write_text("a")
            self.ctl("click", '.tb-nav [title="刷新"]')
            expect("合成用户 A")
            expect("合成云别名")

            self.ctl("click", '.tb-nav [title="多选群发模式"]')
            self.text_click(".tb-bot .tb-row .tb-row-name", "合成云别名")
            self.text_click(".tb-bot .tb-row .tb-row-name", "合成接收失败")
            self.text_click(".tb-bot .tb-row .tb-row-name", "仅可收藏智能体")
            self.ctl("click", team)
            self.text_click(".tb-bot .tb-row .tb-row-name", "合成智能体")
            text = "仅向合成成员派单"
            type_text(".tb-dock .sf-input", text)
            self.ctl("click", '.tb-dock [title="发送 (Enter)"]')
            expect("确认直接派单")
            assert all(has(value) for value in ("飞书发送身份", "团队 · 合成智能体", "飞书 · 合成云别名", text))
            cancel_calls = f.calls()
            self.ctl("click", button("取消"))
            self.ctl("wait", "250")
            until(lambda: not has("确认直接派单"), "cancel did not close the confirmation")
            assert f.calls() == cancel_calls and not (self.root / "team-sent").exists()

            self.ctl("click", '.tb-dock [title="发送 (Enter)"]')
            expect("确认直接派单")
            (f.root / "tenant").write_text("changed_tenant")
            self.ctl("click", button("确认发送"))
            expect("直接派单结果")
            expect("飞书账号已切换")
            expect("未发送")
            assert not (self.root / "team-sent").exists()
            assert f.commands("+messages-send") == native_sends
            (f.root / "tenant").unlink()
            self.ctl("key", "Escape")
            self.ctl("click", cloud)
            expect("合成云别名")
            self.text_click(".tb-squad-presets button .tb-btn-label", "清空")
            for name in ("合成云别名", "合成接收失败", "仅可收藏智能体"):
                self.text_click(".tb-bot .tb-row .tb-row-name", name)
            self.ctl("click", '.tb-dock [title="发送 (Enter)"]')
            expect("确认直接派单")
            assert has("团队 · 合成智能体") is False
            self.ctl("click", button("取消"))
            self.ctl("wait", "250")
            until(lambda: not has("确认直接派单"), "cloud-only confirmation did not close")
            self.ctl("click", team)
            self.text_click(".tb-bot .tb-row .tb-row-name", "合成智能体")
            self.ctl("click", '.tb-dock [title="发送 (Enter)"]')
            expect("确认直接派单")
            self.ctl("click", button("确认发送"))
            def local_reply():
                self.ctl("wait", "400")
                return has("合成本地回复")
            try:
                until(local_reply, "local fixture reply did not reach the batch view", 12)
            except RuntimeError:
                print("Team fixture executed:", (self.root / "team-sent").exists(), flush=True)
                print("Batch rows:", [node.get("text") for node in self.elements(".tb-feishu-message .tb-wrap")], flush=True)
                print("Tern tabs:", state()["tabs"], flush=True)
                print("Pending local reply files:", list((self.state / "replies").glob("*.json")), flush=True)
                error_log = self.root / "tern-smoke.stderr"
                if error_log.exists():
                    print("Tern stderr:", error_log.read_text()[-1600:], flush=True)
                raise
            expect("已发送 · 未收到回复", 12)
            expect("未发送")
            expect("可读正文")
            sends = f.commands("+messages-send")
            assert sends[:-2] == native_sends
            assert all(call[call.index("--text") + 1] == text for call in sends[-2:])
            assert {call[call.index("--chat-id") + 1] for call in sends[-2:]} == {"oc_fixture", "oc_fixture_fail"}
            assert (self.root / "team-sent").read_text() == text
            self.ctl("key", "Escape")
            self.ctl("click", cloud)
            row_menu("合成接收失败", "从 Bots 移除…")
            expect("当前飞书账号")
            self.ctl("click", button("取消"))
            assert "合成接收失败" in names()
            row_menu("合成接收失败", "从 Bots 移除…")
            self.ctl("click", button("移除"))
            until(lambda: len(f.call("status")["members"]) == 2, "member removal did not persist")
            assert len(f.commands("+messages-send")) == len(sends)
        print("Offscreen: cross-source dispatch, zero calls on cancel, tenant switch, per-member results and removal passed.")

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tern", default=shutil.which("tern"))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--offscreen", action="store_true")
    mode.add_argument("--window", action="store_true", help="open an isolated Windows window for sidebar checks")
    parser.add_argument("--launch-services", action="store_true", help="launch isolated macOS offscreen app through LaunchServices")
    args = parser.parse_args()
    if not args.tern:
        parser.error("Tern executable is required")
    if args.offscreen and os.name == "nt":
        parser.error("use --window for Windows sidebar verification")
    if args.window and os.name != "nt":
        parser.error("use --offscreen for POSIX sidebar verification")
    binary = Path(args.tern).resolve()
    # The console stub can detach from the GUI process before the endpoint is ready.
    if os.name == "nt" and binary.suffix.lower() == ".com":
        executable = binary.with_suffix(".exe")
        if executable.is_file():
            binary = executable
    with TemporaryDirectory(prefix="tern-feishu-", dir=None if os.name == "nt" else "/tmp") as directory:
        tern = Tern(str(binary), Fixture(Path(directory)), args.launch_services)
        if args.window:
            tern.windows_panel_smoke()
        elif args.offscreen:
            tern.offscreen_smoke()
        else:
            tern.daemon_smoke()


if __name__ == "__main__":
    main()
