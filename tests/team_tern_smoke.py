#!/usr/bin/env python3
"""Isolated, opt-in Tern team smoke. No real bots, models, or user sockets.

Run after integration: python3 tests/team_tern_smoke.py [--tern /path/to/tern]
--offscreen runs botctl through a fixture command that forwards the file to the real
open handler. Tern serve has no daemon to transport `tern open` from another process.
--host-only checks the offscreen host park/close boundary only; it is NOT CLI E2E.
--agent-only checks the synthetic ACP agent with the isolated daemon, without a window.
The full run needs a functioning desktop window connected to the isolated daemon.
All output and screenshots are under the printed temporary evidence directory.
The copied plugin overrides only bots.build_command to run a local synthetic ACP agent;
all dispatch, lifecycle, routing, UI and persistence code is the checked-out plugin.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]

# This program is run by Tern's real ACP client, not by a real model.
AGENT = r'''import json, sys, time
from pathlib import Path

def send(**frame):
    print(json.dumps({"jsonrpc": "2.0", **frame}, ensure_ascii=False), flush=True)

for line in sys.stdin:
    req = json.loads(line)
    method, ident = req.get("method"), req.get("id")
    p = req.get("params") or {}
    if ident is None:
        continue
    if method == "initialize":
        send(id=ident, result={"protocolVersion": 1, "agentInfo": {"name": "team-qa", "title": "Synthetic Team QA"}, "agentCapabilities": {"loadSession": True}})
    elif method == "session/new":
        send(id=ident, result={"sessionId": "team-qa"})
    elif method == "session/load":
        send(id=ident, result={})
    elif method == "session/prompt":
        text = "\n".join(x.get("text", "") for x in p.get("prompt", []) if x.get("type") == "text")
        with open(sys.argv[1], "a", encoding="utf-8") as log:
            log.write(json.dumps({"prompt": text}, ensure_ascii=False) + "\n")
        if "qa:slow" in text:
            time.sleep(12)
        elif "qa:manual" in text:
            time.sleep(4)
        if "qa:fail" in text:
            send(id=ident, error={"code": -32603, "message": "synthetic agent failure"})
        else:
            send(method="session/update", params={"sessionId": p["sessionId"], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "synthetic reply: " + text.split("\n")[0]}}})
            send(id=ident, result={"stopReason": "end_turn"})
    else:
        send(id=ident, error={"code": -32601, "message": "method not found"})
'''


def until(probe, label, seconds=8):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        result = probe()
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError(label)


class Smoke:
    def __init__(self, binary, root, evidence):
        self.binary = str(Path(binary).resolve())
        self.root, self.evidence = root, evidence
        self.config = root / "config"
        self.daemon_socket, self.control = root / "daemon.sock", root / "control.sock"
        self.plugin = root / "plugin"
        self.log_path = root / "process.log"
        self.log = self.log_path.open("w")
        self.config.mkdir()
        (self.config / "plugins").mkdir()
        (self.config / "welcomed").touch()
        self.fixtures = root / "crates" / "tern"
        (self.fixtures / "goldens" / "fixtures").mkdir(parents=True)
        fixtures_plugins = self.fixtures.parent / "plugins" / "fixtures"
        fixtures_plugins.mkdir(parents=True)
        shutil.copytree(REPO, self.plugin, ignore=shutil.ignore_patterns(".git", "__pycache__", ".venv", "node_modules"))
        (fixtures_plugins / "tern-bots").symlink_to(self.plugin, target_is_directory=True)
        (self.config / "plugins" / "tern-bots.path").write_text(str(self.plugin) + "\n")
        bin_dir = root / "bin"
        bin_dir.mkdir()
        (bin_dir / "tern").symlink_to(self.binary)
        (bin_dir / "python3").symlink_to(sys.executable)
        self.env = {k: os.environ[k] for k in ("USER", "LOGNAME", "LANG", "LC_ALL", "TERM") if k in os.environ}
        self.env.update(HOME=str(root), ZDOTDIR=str(root), TMPDIR=str(root), PATH=f"{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
                        XDG_CONFIG_HOME=str(root / "xdg-config"), XDG_DATA_HOME=str(root / "xdg-data"),
                        XDG_STATE_HOME=str(root / "xdg-state"), TERN_CONFIG_DIR=str(self.config),
                        TERN_DAEMON_SOCKET=str(self.daemon_socket), STENCIL_FIXTURE_ROOT=str(self.fixtures),
                        STENCIL_LOG_DIR=str(root / "logs"))
        (root / "agent.py").write_text(AGENT)
        entry = {"id": "team-qa", "name": "Synthetic Team QA", "command": sys.executable,
                 "args": ["-I", str(root / "agent.py"), str(root / "agent-calls.jsonl")]}
        (self.config / "settings.json").write_text(json.dumps({"agents": {"custom": [entry]}}))
        for name in ("QA Alpha", "QA Beta"):
            bot = root / "bots" / name
            bot.mkdir(parents=True)
            (bot / "SOUL.md").write_text("Synthetic local bot, never access external services.\n")
            (bot / "MEMORY.md").write_text("Synthetic test data.\n")
            allowed = ["QA Alpha"] if name == "QA Beta" else []
            (bot / "bot.json").write_text(json.dumps({"agent": "claude", "dispatchAllow": allowed}))
        # Same explicit fixture substitution used by feishu_tern_smoke.py; no real model launches.
        with (self.plugin / "window.luau").open("a") as f:
            f.write('''\nlocal qa_root = ''' + json.dumps(str(root)) + '''
local qa_register = register_live_pane
register_live_pane = function(pane, name)
    qa_register(pane, name)
    if tern.fs.exists(qa_root .. "/fail-registration") then error("synthetic registration fault") end
end
bots.build_command = function(name, sid, prompt, reply_file, tsid, agent, cwd)
    if name == "QA Alpha" or name == "QA Beta" then
        return "tern acp team-qa --prompt " .. bots.shq(prompt or ""), nil, "claude"
    end
    error("team smoke forbids non-fixture agents")
end
tern.command({
    id = "team-qa-probe", title = "Team QA host boundary probe",
    run = function(cx)
        local req = tern.json.decode(tern.fs.read(qa_root .. "/probe-in.json"))
        local pane = req.pane or cx.session:focused()
        local ok, result = true, nil
        if req.op == "lineage" then
            local meta = owner(pane)
            result = {depth = meta.depth, ancestors = meta.ancestors}
        end
        if req.op == "park" then ok, result = pcall(function() return cx.layout:park(pane) end) end
        if req.op == "close" then ok, result = pcall(function() return cx.layout:close(pane) end) end
        if req.op == "focus" then ok, result = pcall(function() return focus_bot_pane(cx,pane) end) end
        local pending = {}
        for id, entry in dispatch_close do
            pending[tostring(id)] = {saved=entry.saved, finished=entry.finished, queued=entry.queued,
                remaining=entry.deadline and entry.deadline-tern.now(), live=live_entry(cx, id)}
        end
        tern.fs.write(qa_root .. "/probe-out.json", tern.json.encode({ok = ok, result = result, panes = cx.session:panes(), agents = cx.agents:list(), pending=pending}))
    end,
})
''')
        self.processes = []

    def run(self, *args, input=None, timeout=8, check=True):
        p = subprocess.run([self.binary, *map(str, args)], env=self.env, cwd=self.root, input=input,
                           capture_output=True, text=True, timeout=timeout)
        if check and p.returncode:
            raise AssertionError(f"tern {args}: exit {p.returncode}: {p.stderr[-1500:]} {p.stdout[-1500:]}")
        return p

    def ctl(self, *args, timeout=8):
        p = self.run("ctl", "--control", self.control, *args, timeout=timeout)
        try:
            value = json.loads(p.stdout)
        except ValueError:
            return p.stdout
        if isinstance(value, dict) and value.get("ok") is False:
            raise AssertionError(f"control {args}: {value}")
        return value

    def start(self, *args, socket):
        p = subprocess.Popen([self.binary, *map(str, args)], env=self.env, cwd=self.root,
                             stdout=self.log, stderr=self.log, start_new_session=True)
        self.processes.append(p)
        until(lambda: socket.exists() or p.poll() is not None, f"socket not started: {socket}")
        if p.poll() is not None:
            raise AssertionError(f"Tern exited {p.returncode}; see process.log")
        return p

    def daemon(self):
        self.start("daemon", "--socket", self.daemon_socket, socket=self.daemon_socket)

    def probe(self, op="snapshot", pane=None):
        out = self.root / "probe-out.json"
        out.unlink(missing_ok=True)
        (self.root / "probe-in.json").write_text(json.dumps({"op": op, "pane": pane}))
        self.ctl("plugins", "run", "plugin.tern-bots.team-qa-probe")
        return json.loads(until(lambda: out.read_text() if out.exists() else None, "probe did not run"))

    def evidence_json(self, name, data):
        (self.evidence / (name + ".json")).write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")

    def host_only(self):
        self.start("serve", "--control", self.control, "--out", self.evidence, "--dir", self.root,
                   socket=self.control)
        self.ctl("plugins", "fixtures")
        self.ctl("split", "right")
        pane = self.ctl("state")["focused"]["id"]
        before = self.probe()
        parked = self.probe("park", pane)
        self.ctl("wait", "500")
        parked_state, parked_probe = self.ctl("state"), self.probe()
        assert parked["ok"] and parked.get("result") is True, parked
        assert any(p["pane"] == pane and p.get("parked") for p in parked_probe["panes"]), parked_probe
        assert any(c.get("pane") == pane for c in parked_state["park"]["cards"]), parked_state["park"]
        closed = self.probe("close", pane)
        assert closed["ok"], closed  # pcall alone is not proof: compare both views below.
        self.ctl("wait", "800")
        after_state, after_probe = self.ctl("state"), self.probe()
        self.evidence_json("host-boundary", {"pane": pane, "before": before, "park_call": parked,
                           "park_state": parked_state, "park_registry": parked_probe,
                           "close_call": closed, "after_state": after_state, "after_registry": after_probe})
        assert not any(p["pane"] == pane for p in after_probe["panes"]), after_probe
        assert not any(c.get("pane") == pane for c in after_state["park"]["cards"]), after_state["park"]
        self.ctl("shot", "host-after-close")
        print(f"PASS host-only: pane {pane} parked in card+registry, absent from both after close")
        print("NOT TESTED: daemon/window identity, CLI route, plugin reload, dispatch and real user sessions")

    def agent_only(self):
        self.daemon()
        pane = self.run("new", "session", "team-qa-agent", "--cwd", self.root, "--", self.binary,
                        "acp", "team-qa", "--prompt", "qa:success").stdout.strip()
        def captured():
            return self.run("capture", pane, "--surfaces", check=False).stdout
        until(lambda: "synthetic reply" in captured(), "synthetic ACP reply absent", 15)
        capture = captured()
        (self.evidence / "agent-capture.txt").write_text(capture)
        assert (self.root / "agent-calls.jsonl").exists()
        print("PASS agent-only: isolated daemon launched local ACP fixture and captured reply")
        print("NOT TESTED: window route, dispatch and host lifecycle")

    def botctl(self, *args, payload=None, timeout=20, expected=0, env_overrides=None):
        env = {**self.env, **(env_overrides or {})}
        p = subprocess.run(["/bin/bash", str(self.plugin / "botctl.sh"), *args], cwd=self.root, env=env,
                           input=json.dumps(payload) if payload is not None else None,
                           capture_output=True, text=True, timeout=timeout)
        expected_codes = expected if isinstance(expected, tuple) else (expected,)
        if p.returncode not in expected_codes:
            raise AssertionError(f"botctl {args}: expected {expected_codes}, got {p.returncode}: {p.stdout} {p.stderr}")
        try:
            return json.loads(p.stdout)
        except ValueError:
            raise AssertionError(f"botctl {args} returned non-JSON: {p.stdout} {p.stderr}") from None

    def calls(self):
        path = self.root / "agent-calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def present(self, pane):
        return any(p["pane"] == pane for p in self.probe()["panes"])

    def offscreen(self):
        # Instrument only this private plugin copy. The CLI, handler, subprocesses,
        # local ACP messages, layout and render loop are the real implementations.
        window = self.plugin / 'window.luau'
        source = window.read_text()
        marker = 'tern.route.open(function(req, cx)'
        assert source.count(marker) == 1
        window.write_text(source.replace(marker, '''local function test_route(handler)
    tern.route.open(handler)
    tern.command({id='qa-route',title='QA CLI',run=function(cx)
        handler({origin='cli',path=tern.fs.read(bots.ROOT..'/qa-path')},cx)
    end})
end
test_route(function(req,cx)'''))
        bridge = self.root / 'bin/tern'
        bridge.rename(self.root / 'bin/native-tern')
        bridge.write_text('''#!/bin/bash
set -eu
if [[ $1 != open ]]; then exec "$HOME/bin/native-tern" "$@"; fi
printf %s "$2" > "$HOME/bots/qa-path"
ctl() { "$HOME/bin/native-tern" ctl --control "$HOME/control.sock" "$@" >/dev/null; }
ctl plugins run plugin.tern-bots.qa-route
for ((i=0;i<80;i++)); do
    [[ -s ${2%/*}/result.json ]] && exit 0
    ctl wait 100
done
''')
        bridge.chmod(0o700)
        self.start('serve','--control',self.control,'--out',self.evidence,'--dir',self.root,socket=self.control)
        self.ctl('plugins','fixtures')
        self.scenarios(True)

    def full(self):
        self.daemon()
        # Start a live session before opening the window; a socket alone does not imply one exists.
        self.run("new", "session", "team-qa-window", "--cwd", self.root)
        self.start("--control", self.control, "--dir", self.root, socket=self.control)
        # Don't mistake the control socket/placeholder focused id for a ready daemon-backed window.
        def ready():
            state = self.ctl("state")
            inspect = json.loads(self.run("inspect", "--json").stdout)
            return any(b['id']==state.get('focused',{}).get('id') and b.get('live')
                       for s in inspect['sessions'] for t in s['tabs'] for b in t['blocks'])
        try:
            until(ready, "desktop window never connected a live session to the isolated daemon", 8)
        except AssertionError:
            self.evidence_json("window-not-ready", {"state": self.ctl("state"),
                               "inspect": json.loads(self.run("inspect", "--json").stdout)})
            raise
        reload_result = self.run("plugin", "reload", "tern-bots", "--json")
        (self.evidence / "reload.json").write_text(reload_result.stdout)
        self.scenarios(False)

    def scenarios(self, offscreen):
        self.probe()
        listed = self.botctl("list")
        assert {x["bot"] for x in listed["bots"]} == {"QA Alpha", "QA Beta"}, listed
        before = len(self.calls())
        rejected = self.botctl("dispatch", payload={"tasks": [{"bot": "not-a-fixture", "prompt": "qa:denied"}]}, expected=1)
        assert rejected.get("error") and len(self.calls()) == before, rejected

        def dispatch(tag, **extra):
            payload = {"tasks": [{"bot": "QA Alpha", "prompt": tag, **extra}], "timeout": 10}
            return self.botctl("dispatch", "--async", payload=payload)

        def finished(job):
            def get():
                if offscreen: self.ctl('wait','200')
                value = self.botctl("status", job)
                return value if value.get("done") else None
            return until(get, f"job {job} never reached done", 18)

        def closed(pane):
            # serve needs a render tick for the deferred idle/ownership recheck.
            if offscreen: self.ctl('wait', '400')
            return not self.present(pane)

        success = dispatch("qa:success")
        jid, pane = success["job_id"], success["results"][0]["pane"]
        done = finished(jid)
        assert not done["tasks"][0].get("error") and done["tasks"][0].get("reply"), done
        until(lambda: closed(pane), "successful parked pane not closed", 8)
        assert not any(c.get("pane") == pane for c in self.ctl("state")["park"]["cards"])
        self.evidence_json("success", done)

        kept = dispatch("qa:keep", keep_pane=True)
        kpane = kept["results"][0]["pane"]
        finished(kept["job_id"])
        self.ctl("wait", "1000")
        assert self.present(kpane), "explicitly retained pane disappeared"

        manual = dispatch("qa:manual")
        mpane = manual["results"][0]["pane"]
        focus = self.probe("focus", mpane)
        assert focus["ok"], focus
        until(lambda: any(p["pane"] == mpane and not p.get("parked") for p in self.probe()["panes"]),
              "manual focus did not restore the parked pane")
        finished(manual["job_id"])
        self.ctl("wait", "1000")
        assert self.present(mpane), "manually restored pane disappeared"
        assert self.probe('park', mpane)['result']

        slow = dispatch("qa:slow")
        spane = slow["results"][0]["pane"]
        # The running Alpha bot has an empty allowlist; it cannot dispatch Beta.
        denied = self.botctl("dispatch", payload={"tasks": [{"bot": "QA Beta", "prompt": "qa:denied-role"}]},
                             expected=(1, 3), env_overrides={"TERN_PANE": str(spane)})
        assert denied.get("error") or any(t.get("error") for t in denied.get("results", [])), denied
        # Reuse may be rejected or return the existing job; neither may launch or overwrite it.
        duplicate = self.botctl("dispatch", "--async", payload={"job_id": slow["job_id"],
                                "tasks": [{"bot": "QA Beta", "prompt": "qa:duplicate"}]}, expected=(0, 1, 3))
        assert (duplicate.get("job_id") == slow["job_id"] or duplicate.get("error")
                or any(t.get("error") for t in duplicate.get("results", []))), duplicate
        timed = self.botctl("wait", slow["job_id"], "1", timeout=5, expected=124)
        assert self.present(spane), "timed-out pane disappeared"
        slow_done = finished(slow["job_id"])
        assert slow_done["tasks"][0].get("bot") == "QA Alpha", "duplicate job id overwrote the original"
        self.ctl("wait", "1000")
        assert self.present(spane), "late completion closed timed-out pane"
        assert sum("qa:slow" in c["prompt"] for c in self.calls()) == 1, "waiting retriggered dispatch"
        assert not any("qa:duplicate" in c["prompt"] or "qa:denied-role" in c["prompt"] for c in self.calls())
        self.evidence_json("timeout", timed)

        failure = dispatch("qa:fail",fallback_model="sonnet")
        failed = finished(failure["job_id"])
        fpane = failure["results"][0]["pane"]
        assert failed["tasks"][0].get("error") and self.present(fpane), failed
        self.evidence_json("failure", failed)
        if offscreen: self.ctl('plugins','fixtures')
        self.ctl("plugins", "run", "plugin.tern-bots.sidebar")
        self.ctl('wait','500')
        tree = self.ctl("tree", ".tb-page-tabs>button")
        nodes = []
        def walk(v):
            if isinstance(v, dict):
                if isinstance(v.get("text"), str) and v["text"].strip().startswith("任务") and v.get("rect"):
                    nodes.append(v)
                for child in v.values(): walk(child)
            elif isinstance(v, list):
                for child in v: walk(child)
        walk(tree)
        assert nodes, "missing task tab (expected action open-tasks-tab)"
        x, y, w, h = nodes[0]["rect"]
        self.ctl("click", str(round(x + w / 2)), str(round(y + h / 2)))
        until(lambda: jid in str(self.ctl("tree", ".tb-task-card")), "task tab did not show the completed job")
        self.ctl("shot", "tasks-tab")
        def press(label):
            item = next(n for n in self.ctl('tree','button')['nodes'] if n.get('title','').startswith(label))
            x,y,w,h = item['rect']
            self.ctl('click',str(round(x+w/2)),str(round(y+h/2)))
            self.ctl('wait','150')
        for field, option in [('项目', str(self.root / 'bots/QA Alpha')), ('派单人', '本机用户'),
                              ('Bot', 'QA Alpha'), ('时间', '近一天'), ('状态', '失败'), ('记录', '已归档')]:
            press('按' + field + '筛选')
            if field == '状态': self.ctl('shot', 'filter-options')
            press(option)
            rows = self.ctl('tree', '.tb-task-card')['nodes']
            if field == '记录':
                assert not rows, 'archived filter included current jobs'
            else:
                assert any(failure['job_id'] in c['title'] for c in rows), field
                if field == '状态': assert len(rows) == 1, rows
        press('恢复默认')
        assert jid in str(self.ctl('tree','.tb-task-card')), 'clear did not restore successful job'
        print('PASS left click: project, dispatcher, bot, time, state, archive and clear')
        def select_card(job_id):
            item = next(c for c in self.ctl('tree','.tb-task-card')['nodes'] if job_id in c['title'])
            x,y,w,h = item['rect']
            self.ctl('click',str(round(x+w/2)),str(round(y+h/2)))
            self.ctl('wait','150')
        press('多选')
        select_card(failure['job_id'])
        assert '已选 1 /' in str(self.ctl('tree'))
        self.ctl('shot','task-selection')
        press('归档所选')
        assert '归档 1 条任务' in str(self.ctl('tree'))
        self.ctl('shot','archive-confirm')
        press('确认归档')
        press('刷新任务记录')
        active = str(self.ctl('tree','.tb-task-card'))
        assert failure['job_id'] not in active and jid in active, active
        press('按记录筛选')
        press('已归档')
        archived = self.ctl('tree','.tb-task-card')['nodes']
        assert len(archived) == 1 and failure['job_id'] in archived[0]['title']
        press('多选')
        press('全选当前筛选')
        press('取消归档')
        press('确认取消归档')
        assert not self.ctl('tree','.tb-task-card')['nodes']
        press('恢复默认')
        press('归档已完成')
        assert '当前筛选结果' in str(self.ctl('tree'))
        press('取消')
        assert jid in str(self.ctl('tree','.tb-task-card'))
        press('归档已完成')
        press('确认归档')
        remaining = str(self.ctl('tree','.tb-task-card'))
        assert slow['job_id'] in remaining and jid not in remaining and failure['job_id'] not in remaining
        press('按记录筛选')
        press('已归档')
        press('多选')
        press('全选当前筛选')
        press('取消归档')
        press('确认取消归档')
        press('恢复默认')
        assert jid in str(self.ctl('tree','.tb-task-card'))
        assert len(self.calls()) == 5, 'archive triggered agent activity'
        print('PASS manual archive, refresh, cancel, one-click archive excluding timeout, batch restore')
        cards=self.ctl('tree','.tb-task-card')['nodes']
        card=next(c for c in cards if failure['job_id'] in c['title'])
        x,y,w,h=card['rect']
        self.ctl('click',str(round(x+w/2)),str(round(y+h/2)))
        self.ctl('wait','200')
        self.ctl('shot','task-detail')
        press('仅失败')
        press('填写新指令')
        self.ctl('wait','200')
        self.ctl('shot','task-retry')
        assert '改用备用' in str(self.ctl('tree'))
        assert len(self.calls()) == 5, 'confirming retry before entering new instructions resent a task'
        press('改用备用')
        assert '已选备用' in str(self.ctl('tree'))
        press('确认并提交')
        assert len(self.calls()) == 5, 'empty retry resent a task'
        self.ctl('click', '.tb-tasks .sf-editor')
        self.ctl('type', json.dumps('qa:recovery'))
        self.ctl('wait','200')
        assert 'qa:recovery' in str(self.ctl('tree')), 'retry editor did not accept new instructions'
        press('确认并提交')
        def retry_record():
            self.ctl('wait','200')
            for path in (self.root / 'bots/.jobs').glob('*.json'):
                record = json.loads(path.read_text())
                if record.get('retry_of') == {'job_id': failure['job_id'], 'index': 1}:
                    return record
        recovery = until(retry_record, 'retry did not create linked job')
        assert recovery['job_id'] != failure['job_id'] and recovery['tasks'][0]['model'] == 'sonnet'
        recovered = finished(recovery['job_id'])
        assert len(self.calls()) == 6 and self.calls()[-1]['prompt'].startswith('qa:recovery'), self.calls()
        assert recovered['tasks'][0].get('reply') and not recovered['tasks'][0].get('error'), recovered
        assert sum('qa:fail' in c['prompt'] for c in self.calls()) == 1, 'failure repeated the original task'
        print('PASS', 'offscreen (fixture open transport)' if offscreen else 'desktop', 'reload, list, permissions, success, failure, keep, restore, duplicate ID, timeout, tasks and linked manual retry with fallback')

        parent = self.botctl('dispatch', '--async', payload={'tasks': [
            {'bot': 'QA Beta', 'prompt': 'qa:parent', 'keep_pane': True}]})
        anchor = parent['results'][0]['pane']
        assert finished(parent['job_id'])['state'] == 'succeeded'
        assert self.probe('focus', anchor)['ok']
        until(lambda: any(p['pane'] == anchor and not p.get('parked') for p in self.probe()['panes']),
              'parent did not enter the foreground')

        def delegate(tag, expected=0):
            return self.botctl('dispatch', '--async', expected=expected, env_overrides={'TERN_PANE': str(anchor)},
                               payload={'tasks': [{'bot': 'QA Alpha', 'prompt': tag}]})

        child = delegate('qa:manual-child')
        item = child['results'][0]
        assert item.get('pane') and item['state'] == 'working', item
        cpane = item['pane']
        live = self.probe('lineage', cpane)
        assert live['result'] == {'depth': 1, 'ancestors': ['QA Beta']}, live
        assert any(p['pane'] == cpane and p.get('parked') for p in live['panes']), live
        layout = self.ctl('state')
        assert layout['focused']['id'] == anchor and any(c.get('pane') == cpane for c in layout['park']['cards']), layout
        self.ctl('shot', 'delegated-park')
        saved = finished(child['job_id'])
        assert saved['dispatcher'] == 'QA Beta' and saved['state'] == 'succeeded' and saved['tasks'][0]['reply'], saved
        until(lambda: closed(cpane), 'delegated pane not closed after saving reply')
        assert not any(c.get('pane') == cpane for c in self.ctl('state')['park']['cards'])
        self.evidence_json('delegated', saved)

        (self.root / 'fail-registration').touch()
        fault = delegate('qa:registration-fault', expected=3)
        assert fault['results'][0]['state'] == 'lost' and not fault['results'][0]['can_retry'], fault
        failed_item = finished(fault['job_id'])['tasks'][0]
        assert 'synthetic registration fault' in failed_item['error'], failed_item
        assert failed_item['state'] == 'lost' and not failed_item.get('can_retry'), failed_item
        assert self.present(failed_item['pane']) and self.present(anchor)
        until(lambda: any('qa:registration-fault' in c['prompt'] for c in self.calls()), 'agent did not launch')
        self.evidence_json('post-launch-fault', failed_item)
        print('PASS delegated dispatch: lineage, focus, parked registry + card, saved reply, auto-close, nonretryable post-launch fault')

    def close(self):
        # Only addresses the two sockets created inside this TemporaryDirectory.
        if self.control.exists():
            try: self.run("ctl", "--control", self.control, "quit", timeout=3, check=False)
            except (subprocess.TimeoutExpired, OSError): pass
        if self.daemon_socket.exists():
            try: self.run("daemon", "stop", "--socket", self.daemon_socket, timeout=3, check=False)
            except (subprocess.TimeoutExpired, OSError): pass
        for p in reversed(self.processes):
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.terminate()
                try:
                    p.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait(timeout=3)
        self.log.close()
        shutil.copy2(self.log_path, self.evidence / "process.log")
        for file in self.root.rglob("*.png"):
            shutil.copy2(file, self.evidence / file.name)
        for file in ("agent-calls.jsonl",):
            if (self.root / file).exists(): shutil.copy2(self.root / file, self.evidence / file)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tern", default=shutil.which("tern"), help="Tern binary")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--host-only", action="store_true")
    modes.add_argument("--agent-only", action="store_true")
    modes.add_argument('--offscreen', action='store_true')
    args = parser.parse_args()
    if not args.tern: parser.error("Tern executable is required")
    evidence = Path(tempfile.mkdtemp(prefix="team-tern-evidence-", dir="/tmp"))
    print(f"Evidence: {evidence}", flush=True)
    with tempfile.TemporaryDirectory(prefix="team-tern-", dir="/tmp") as tmp:
        smoke = Smoke(args.tern, Path(tmp).resolve(), evidence)
        try:
            (smoke.host_only if args.host_only else smoke.agent_only if args.agent_only else smoke.offscreen if args.offscreen else smoke.full)()
        except Exception:
            if smoke.control.exists():
                smoke.evidence_json('last-state',smoke.ctl('state'))
                smoke.evidence_json('tree',smoke.ctl('tree'))
                if args.offscreen: smoke.evidence_json('probe',smoke.probe())
            for file in (smoke.root / 'bots').glob('.jobs/*.json'):
                shutil.copy2(file,evidence/file.name)
            raise
        finally:
            smoke.close()


if __name__ == "__main__":
    main()
