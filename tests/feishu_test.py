"""Focused, no-network tests for the Feishu sidebar and ACP stdio adapter."""

import hashlib
import json
import os
from pathlib import Path
from queue import Queue
import subprocess
import sqlite3
import sys
from tempfile import TemporaryDirectory
from threading import Thread
import time
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
BRIDGE = REPO / "lib/feishu_bridge.py"
CLI_FIXTURE = REPO / "tests/feishu_cli_fixture.py"
sys.path.insert(0, str(BRIDGE.parent))
import feishu_bridge


class Fixture:
    def __init__(self, root):
        self.root = root
        self.state = root / "plugin-data"
        (root / ".fixture").touch()
        self.env = dict(os.environ, HOME=str(root), TERN_FEISHU_CLI=str(CLI_FIXTURE),
                        TERN_FEISHU_FIXTURE_DIR=str(root))

    def call(self, op, **args):
        return json.loads(subprocess.run(
            [sys.executable, "-I", BRIDGE, "panel", "--state-dir", self.state],
            input=json.dumps({"op": op, **args}), check=True, capture_output=True,
            text=True, env=self.env, timeout=5).stdout)

    def commands(self, shortcut):
        return [row for row in self.calls() if shortcut in row[:2]]

    def calls(self):
        path = self.root / "calls.jsonl"
        return list(map(json.loads, path.read_text().splitlines())) if path.exists() else []

    def seed_legacy(self):
        account = hashlib.sha256(json.dumps(["feishu", "fixture_app", "tenant_a", "ou_user_a"]).encode()).hexdigest()
        sid = "b" * 32
        entry = {"is_agent": True, "open_id": "ou_fixture_bot", "chat_id": "oc_fixture",
                 "name": "合成智能体", "description": "有会话"}
        path = self.state / "feishu" / "state.sqlite3"
        path.parent.mkdir(parents=True)
        with sqlite3.connect(path) as db:
            db.execute("""CREATE TABLE favorites (account TEXT NOT NULL, bot TEXT NOT NULL, entry TEXT NOT NULL,
                PRIMARY KEY (account, bot))""")
            db.execute("""CREATE TABLE sessions (id TEXT PRIMARY KEY, account TEXT NOT NULL, chat TEXT NOT NULL,
                bot TEXT NOT NULL, UNIQUE (account, chat))""")
            db.execute("INSERT INTO favorites VALUES (?, ?, ?)", (account, entry["open_id"], json.dumps(entry)))
            db.execute("INSERT INTO sessions VALUES (?, ?, ?, ?)", (sid, account, entry["chat_id"], entry["open_id"]))
        return account, sid, {"bot": entry["open_id"], "chat": entry["chat_id"]}


class ACP:
    def __init__(self, fixture):
        self.proc = subprocess.Popen(
            [sys.executable, "-I", BRIDGE, "acp", "--state-dir", fixture.state],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=fixture.env)
        self.frames = Queue()
        Thread(target=self.read, daemon=True).start()
        self.send("initialize", 0, protocolVersion=1)
        assert self.until(0)[0]["result"]["agentCapabilities"] == {"loadSession": True}

    def read(self):
        for line in self.proc.stdout:
            self.frames.put(json.loads(line))

    def send(self, method, request_id=None, **params):
        frame = {"jsonrpc": "2.0", "method": method, "params": params}
        if request_id is not None:
            frame["id"] = request_id
        print(json.dumps(frame), file=self.proc.stdin, flush=True)

    def until(self, request_id):
        frames = []
        while True:
            frame = self.frames.get(timeout=5)
            frames.append(frame)
            if frame.get("id") == request_id:
                return frame, frames[:-1]

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=5)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=2)
            self.proc.stdout.close()
            self.proc.stderr.close()


class FeishuTest(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory(prefix="tern-feishu-test-")
        self.addCleanup(temp.cleanup)
        self.fixture = Fixture(Path(temp.name))

    def test_favorites_are_explicit_and_account_scoped(self):
        f = self.fixture
        self.assertEqual(f.call("status")["favorites"], [])
        result = f.call("search", query="--合成")
        self.assertEqual([r["name"] for r in result["agents"]], ["合成智能体", "仅可收藏智能体"])
        self.assertEqual(result["favorites"], [])
        account, unavailable = result["account"], result["agents"][1]
        added = f.call("favorite", account=account, agent=unavailable, add=True)
        self.assertEqual(added["favorites"], [unavailable])
        self.assertNotIn("session", f.call("open", account=account, agent=unavailable))
        (f.root / "user").write_text("b")
        self.assertEqual(f.call("status")["favorites"], [])
        self.assertEqual(f.call("favorite", account=account, agent=unavailable, add=False)["status"], "account_changed")
        (f.root / "user").write_text("a")
        (f.root / "tenant").write_text("another_tenant")
        self.assertEqual(f.call("status")["favorites"], [])
        (f.root / "tenant").unlink()
        self.assertEqual(f.call("status")["favorites"], [unavailable])
        self.assertEqual(f.call("favorite", account=account, agent=unavailable, add=False)["favorites"], [])
        for mode, state in [("signed_out", "signed_out"), ("error", "cli_error")]:
            (f.root / "mode").write_text(mode)
            output = f.call("status")
            self.assertEqual(output["status"], state)
            self.assertNotIn("private fixture error", str(output))
        self.assertEqual(f.commands("+messages-send"), [])

    def test_tern_profile_pins_roster_and_acp_without_migrating_bindings(self):
        f = self.fixture
        original, old_sid, _ = f.seed_legacy()
        native = ACP(f)
        self.addCleanup(native.close)
        native.send("session/load", 1, sessionId=old_sid)
        self.assertIn("result", native.until(1)[0])

        profile = f.state / "feishu" / "profile"
        profile.write_text("fixture-alt\n")
        result = f.call("search", query="合成")
        self.assertNotEqual(result["account"], original)
        self.assertEqual(f.call("status")["members"], [])
        target = {"account": result["account"], "agent": result["agents"][0]}
        f.call("favorite", **target, add=True)
        sid = f.call("open", **target)["session"]
        self.assertNotEqual(sid, old_sid)
        self.assertEqual(f.call("status")["members"][0]["session"], sid)

        native.send("session/prompt", 2, sessionId=old_sid, prompt=[{"type": "text", "text": "合成提示"}])
        self.assertIn("账号已切换", native.until(2)[0]["error"]["message"])
        native.send("session/load", 3, sessionId=sid)
        frame, replay = native.until(3)
        self.assertIn("result", frame)
        self.assertIn("合成历史", [r["params"]["update"]["content"]["text"] for r in replay])
        self.assertEqual(f.commands("+messages-send"), [])

        mode = f.root / "mode"
        mode.write_text("profile_fallback")
        self.assertEqual(f.call("status")["status"], "account_changed")
        mode.unlink()
        calls = f.calls()
        profile.write_text("\n")
        self.assertEqual(f.call("status")["status"], "cli_error")
        self.assertEqual(f.calls(), calls)
        profile.unlink()
        self.assertEqual(f.call("status")["members"][0]["session"], old_sid)

    def test_legacy_roster_profile_history_and_reorder(self):
        f = self.fixture
        account, sid, target = f.seed_legacy()
        member, = f.call("status")["members"]
        self.assertEqual(member["session"], sid)
        self.assertEqual(f.call("open", account=account, target=target)["session"], sid)
        other = f.call("search", query="合成")["agents"][1]
        f.call("favorite", account=account, agent=other, add=True)
        image = f.root / "avatar.png"
        image.write_bytes(b"\x89PNG\r\n\x1a\nfixture")
        edited = f.call("edit", account=account, target=target, alias="合成别名", role="校验",
                        note="本地备注", image=str(image))["members"][0]
        self.assertEqual(edited["alias"], "合成别名")
        avatar = Path(edited["avatar_file"])
        self.assertEqual(avatar.read_bytes(), image.read_bytes())
        order = [other["open_id"], target["bot"]]
        f.call("reorder", account=account, order=order)
        persisted = f.call("status")["members"]
        self.assertEqual([m["open_id"] for m in persisted], order)
        self.assertEqual(persisted[1]["note"], "本地备注")
        for image_path in ("https://example.invalid/avatar.png", str(f.root / "symlink.png")):
            if image_path.endswith("symlink.png"):
                Path(image_path).symlink_to(image)
            self.assertNotEqual(f.call("edit", account=account, target=target, image=image_path)["status"], "ready")
        page = f.call("history", account=account, target=target)
        self.assertEqual([row["id"] for row in page["history"]], ["om_user_history", "om_history"])
        older = f.call("history", account=account, target=target, cursor=page["cursor"])
        self.assertEqual(older["history"][0]["text"], "更早的合成消息")
        (f.root / "user").write_text("b")
        self.assertFalse(f.call("status")["members"])
        self.assertEqual(f.call("remove", account=account, target=target)["status"], "account_changed")
        (f.root / "user").write_text("a")
        self.assertEqual(f.call("remove", account=account, target=target)["status"], "ready")
        self.assertFalse(avatar.exists())
        self.assertEqual(feishu_bridge.Store(str(f.state)).session(sid)[1:], (target["chat"], target["bot"]))
        self.assertFalse(f.commands("+messages-send"))

    def test_confirmed_dispatch_validates_account_binding_and_reports_results(self):
        f = self.fixture
        account, sid, target = f.seed_legacy()
        unbound = f.call("search", query="合成")["agents"][1]
        failed, = f.call("search", query="异常")["agents"]
        for agent in (unbound, failed):
            f.call("favorite", account=account, agent=agent, add=True)
        targets = [dict(bot=agent["open_id"], chat=agent["chat_id"]) for agent in (unbound, failed)] + [target]
        checked = f.call("preview", account=account, targets=targets)
        self.assertIn("合成用户 A", checked["identity"])
        self.assertFalse(f.commands("+messages-send"))
        (f.root / "tenant").write_text("switched_tenant")
        self.assertEqual(f.call("dispatch", account=account, targets=targets, text="未送出")["status"], "account_changed")
        self.assertFalse(f.commands("+messages-send"))
        (f.root / "tenant").unlink()
        self.assertNotEqual(f.call("dispatch", account=account, targets=[dict(target, chat="oc_wrong")],
                                   text="错误绑定")["status"], "ready")
        self.assertFalse(f.commands("+messages-send"))
        store = feishu_bridge.Store(str(f.state))
        proc = ACP(f)
        self.addCleanup(proc.close)
        proc.send("session/load", 1, sessionId=sid)
        self.assertIn("result", proc.until(1)[0])
        with store.turn(sid):
            blocked, = f.call("dispatch", account=account, targets=[target], text="忙碌")["deliveries"]
            self.assertEqual(blocked["delivery"], "unsent")
            self.assertIn("已有一轮", blocked["message"])
            proc.send("session/prompt", 2, sessionId=sid, prompt=[{"type": "text", "text": "并行"}])
            self.assertIn("已有一轮", proc.until(2)[0]["error"]["message"])
        text = "--literal\n合成派单"
        delivered = f.call("dispatch", account=account, targets=targets, text=text)["deliveries"]
        self.assertEqual([row["delivery"] for row in delivered], ["unsent", "no_reply", "replied"])
        self.assertIn("可读正文", delivered[2]["reply"])
        calls = f.commands("+messages-send")
        self.assertEqual(len(calls), 2)
        self.assertEqual({call[call.index("--chat-id") + 1] for call in calls}, {"oc_fixture", "oc_fixture_fail"})
        self.assertTrue(all(call[call.index("--text") + 1] == text for call in calls))

    def test_delayed_linked_reply(self):
        store = feishu_bridge.Store(str(self.fixture.state))
        sid = store.bind("fixture_account", {"chat_id": "oc_fixture", "open_id": "ou_fixture_bot"})
        agent = feishu_bridge.Agent(store)
        agent.sid, agent.binding = sid, store.session(sid)
        elapsed = 0
        pauses = []

        class Clock:
            def wait(self, delay):
                nonlocal elapsed
                elapsed += delay
                pauses.append(delay)
                return False

        class DelayedReply:
            def account(self, *_args, **_opts):
                return "fixture_account", "fixture", "ou_user_a"

            def call(self, *_args, **_opts):
                return {"message_id": "om_fixture_prompt", "chat_id": "oc_fixture", "create_time": "1000"}

            def history(self, *_args, **_opts):
                if elapsed < 65.807:
                    return []
                return [{"message_id": "om_fixture_delayed", "msg_type": "text", "content": "合成迟到回复",
                         "sender": {"open_bot_id": "ou_fixture_bot"}, "reply_to": "om_fixture_prompt",
                         "create_time": "66807"}]

        self.assertGreaterEqual(feishu_bridge.POLL_SECONDS, 180)
        with patch.object(feishu_bridge, "Lark", DelayedReply), patch.object(
            feishu_bridge.time, "monotonic", side_effect=lambda: elapsed
        ):
            self.assertEqual(agent.prompt("合成提示", Clock()), "合成迟到回复")
        self.assertGreaterEqual(elapsed, 65.807)
        self.assertEqual(set(pauses), {2, 5})

    def test_acp_resume_reply_and_stop(self):
        f = self.fixture
        result = f.call("search", query="合成")
        args = {"account": result["account"], "agent": result["agents"][0]}
        sid = f.call("open", **args)["session"]
        self.assertEqual(f.call("open", **args)["session"], sid)
        (f.root / "user").write_text("b")
        other = f.call("search", query="合成")
        self.assertNotEqual(f.call("open", account=other["account"], agent=args["agent"])["session"], sid)
        (f.root / "user").write_text("a")
        proc = ACP(f)
        self.addCleanup(proc.close)
        proc.send("session/new", 1)
        unbound = proc.until(1)[0]["result"]["sessionId"]
        text = "--synthetic $HOME ; $(false)\n合成提示"
        prompt = [{"type": "text", "text": text}]
        proc.send("session/prompt", 2, sessionId=unbound, prompt=prompt)
        self.assertIn("error", proc.until(2)[0])
        proc.send("session/load", 3, sessionId=sid)
        frame, replay = proc.until(3)
        self.assertIn("result", frame)
        self.assertEqual([p["params"]["update"]["content"]["text"] for p in replay], ["合成历史提示", "合成历史"])
        self.assertEqual(f.commands("+messages-send"), [])
        proc.send("session/prompt", 4, sessionId=sid, prompt=[{"type": "image", "data": ""}])
        self.assertIn("error", proc.until(4)[0])
        proc.send("session/prompt", 5, sessionId=sid, prompt=prompt)
        response, replies = proc.until(5)
        self.assertEqual(response["result"], {"stopReason": "end_turn"})
        self.assertEqual([p["params"]["update"]["content"]["text"] for p in replies], ["合成卡片\n\n可读正文"])
        sent = f.commands("+messages-send")
        self.assertEqual(len(sent), 1)
        self.assertEqual(sent[0][sent[0].index("--text") + 1], text)
        first_key = sent[0][sent[0].index("--idempotency-key") + 1]
        (f.root / "mode").write_text("wait")
        proc.send("session/prompt", 6, sessionId=sid, prompt=prompt)
        deadline = time.monotonic() + 2
        while len(f.commands("+messages-send")) < 2 and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertEqual(len(f.commands("+messages-send")), 2)
        proc.send("session/prompt", 7, sessionId=sid, prompt=prompt)
        self.assertIn("error", proc.until(7)[0])
        other_proc = ACP(f)
        self.addCleanup(other_proc.close)
        other_proc.send("session/load", 9, sessionId=sid)
        self.assertIn("result", other_proc.until(9)[0])
        other_proc.send("session/prompt", 10, sessionId=sid, prompt=prompt)
        self.assertIn("error", other_proc.until(10)[0])
        proc.send("session/cancel", sessionId=sid)
        frame, replies = proc.until(6)
        self.assertEqual(frame["result"], {"stopReason": "cancelled"})
        self.assertEqual(replies, [])
        sent = f.commands("+messages-send")
        self.assertEqual(len(sent), 2)
        self.assertNotEqual(sent[1][sent[1].index("--idempotency-key") + 1], first_key)
        (f.root / "user").write_text("b")
        proc.send("session/prompt", 8, sessionId=sid, prompt=prompt)
        self.assertIn("error", proc.until(8)[0])
        self.assertEqual(len(f.commands("+messages-send")), 2)


if __name__ == "__main__":
    unittest.main()
