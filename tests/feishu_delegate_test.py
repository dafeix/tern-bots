"""Tests for lib/feishu_delegate.py with a fake Feishu CLI and fake model. No network."""

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "lib"))
import feishu_delegate as d  # noqa: E402

APP, ME, TENANT = "cli_test_app", "ou_me", "tenant_t"
DM, GROUP, TOPIC, OTHER = "oc_dm1", "oc_grp1", "om_root", "oc_other"
os.environ["TERN_FEISHU_DELEGATE_APP_ID"] = APP


class FakeLark(d.Lark):
    """Records every call; serves canned raw messages."""

    def __init__(self, world):
        self.world = world
        self.identity = ""

    def call(self, *args, profile=None, cancel=None, deadline=None):
        w = self.world
        w["calls"].append((args, profile))
        if args[:3] == ("api", "GET", "/open-apis/im/v1/messages") and w.get("hook"):
            hook, w["hook"] = w["hook"], None
            hook()
        if args == ("whoami",):
            return {"identity": "user", "available": True, "profile": w.get("profile", "cli_ab9152c634789d0b"), "appId": w.get("app", APP),
                    "brand": "feishu", "onBehalfOf": {"openId": w.get("me", ME)}}
        if args[:3] == ("api", "GET", "/open-apis/authen/v1/user_info"):
            return {"open_id": w.get("me", ME), "tenant_key": TENANT, "name": "我"}
        if args[:3] == ("api", "GET", "/open-apis/im/v1/chats"):
            return {"items": w.get("p2p", [{"chat_id": DM, "chat_mode": "p2p", "p2p_target_type": "user"}]),
                    "has_more": False}
        if args[:3] == ("api", "GET", "/open-apis/im/v1/messages"):
            params = json.loads(args[4])
            rows = [m for m in w["messages"].get(params["container_id"], [])
                    if int(m["create_time"]) // 1000 >= int(params["start_time"])]
            page = int(params.get("page_token") or 0)
            size = w.get("page_size", 50)
            chunk = rows[page * size:(page + 1) * size]
            more = (page + 1) * size < len(rows)
            return {"items": chunk, "has_more": more, "page_token": str(page + 1) if more else None}
        if args[:3] == ("api", "GET", "/open-apis/im/v1/chats/" + args[2].rsplit("/", 1)[-1]) and \
                args[2].startswith("/open-apis/im/v1/chats/"):
            return {"name": w.get("names", {}).get(args[2].rsplit("/", 1)[-1], "")}
        if args[:2] == ("im", "+messages-reply"):
            if w.get("send_error"):
                raise d.Failure("x", "cli_error")
            w["sent"].append(args)
            return w.get("reply_receipt", {"message_id": "om_reply"})
        raise AssertionError(args)


def raw(mid, sender, ms, text, chat=DM, mentions=(), **extra):
    return {"message_id": mid, "msg_type": "text", "create_time": str(ms), "chat_id": chat,
            "sender": {"id": sender, "id_type": "open_id", "sender_type": "user"},
            "body": {"content": json.dumps({"text": text})}, "mentions": list(mentions), **extra}


def at(key, open_id, name="x"):
    return {"key": key, "id": open_id, "name": name}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.store = d.Store(self.dir)
        self.t0 = d.now()
        self.world = {"messages": {DM: [], GROUP: []}, "calls": [], "sent": []}
        self.drafts = []
        self.fail_model = False

    def tearDown(self):
        self.tmp.cleanup()

    def op(self, **request):
        return d.handle(self.store, request, lambda: FakeLark(self.world))

    def model(self, model, label, context):
        self.drafts.append((model, context))
        if self.fail_model:
            raise d.Failure("m")
        return "草稿:" + context[-1]["text"]

    def scan(self, **options):
        return d.run_scan(self.store, lambda: FakeLark(self.world), budget=30, **options)

    def draft(self):
        return d.run_drafts(self.store, lambda: FakeLark(self.world), self.model)

    def worker(self):
        result = self.scan(interval_ms=0)
        if result.get("health") in d.COLLECTED_HEALTH:
            self.draft()
        return result

    def enable(self, **cfg):
        self.op(op="configure", **cfg)
        self.op(op="toggle", enabled=True)

    def ms(self, offset):
        return self.t0 + offset * 1000 + 10000

    def rows(self):
        return self.op(op="list")["rows"]


class Settings(Base):
    def test_defaults_off_and_empty(self):
        s = self.op(op="status")
        self.assertFalse(s["enabled"])
        self.assertEqual(s["settings"], {"direct": False, "group_at": False, "direct_chats": [],
                                         "group_chats": [], "model": ""})
        self.assertEqual(self.scan(), {"skipped": "off"})
        self.assertEqual(self.draft(), {"skipped": "idle"})
        self.assertEqual(self.world["calls"], [])

    def test_validation(self):
        for bad in ({"direct_chats": ["x"]}, {"model": "gpt"}, {"direct": "yes"}, {"group_chats": "oc_a"}):
            with self.assertRaises(d.Failure):
                self.op(op="configure", **bad)
        self.assertEqual(self.op(op="configure", model="a/b-1")["settings"]["model"], "a/b-1")

    def test_file_permissions(self):
        self.op(op="status")
        self.assertEqual(stat.S_IMODE(self.store.path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.store.root.stat().st_mode), 0o700)

    def test_entry_json_contract(self):
        env = dict(os.environ)
        done = subprocess.run([sys.executable, "-I", str(ROOT / "lib/feishu_delegate.py"), "panel",
                               "--state-dir", self.dir], input='{"op":"status"}', capture_output=True,
                              text=True, env=env)
        out = json.loads(done.stdout)
        self.assertTrue(out["ok"])
        done = subprocess.run([sys.executable, "-I", str(ROOT / "lib/feishu_delegate.py"), "panel",
                               "--state-dir", self.dir], input='{"op":"nope"}', capture_output=True, text=True)
        self.assertFalse(json.loads(done.stdout)["ok"])


class Collect(Base):
    def test_enable_does_not_scan_past_and_dedups(self):
        self.world["messages"][DM] = [raw("om_old", "ou_a", self.t0 - 60000, "旧")]
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.worker()
        self.assertEqual(self.rows(), [])
        self.world["messages"][DM].append(raw("om_new", "ou_a", self.ms(1), "新问题"))
        self.worker()
        self.worker()
        rows = self.rows()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["draft"], "草稿:新问题")
        self.assertEqual(rows[0]["source"], "direct")
        self.assertEqual(len(self.drafts), 1)

    def test_unlisted_groups_not_scanned(self):
        self.enable(group_at=True, model="p/m")
        self.worker()
        self.assertEqual([a for a, _ in self.world["calls"] if a[:3] == ("api", "GET", "/open-apis/im/v1/messages")], [])

    def test_group_filters_and_thread_followup(self):
        self.enable(group_at=True, group_chats=[GROUP], model="p/m")
        msgs = [
            raw("g1", "ou_a", self.ms(1), "@_all 通知", GROUP, [at("@_all", "all")]),
            raw("g2", "ou_a", self.ms(2), "@bot 你好", GROUP, [at("@_user_1", "ou_botx")]),
            raw("g3", "ou_a", self.ms(3), "unrelated", GROUP),
            raw("g4", "ou_a", self.ms(4), "@_user_1 帮忙", GROUP, [at("@_user_1", ME, "我")], root_id=TOPIC),
            raw("g5", "ou_c", self.ms(5), "无关话题", GROUP, root_id="om_other"),
            raw("g6", "ou_b", self.ms(6), "同线程追问", GROUP, root_id=TOPIC),
            raw("g7", "ou_b", self.ms(7), "引用追问", GROUP, parent_id="g4"),
            raw("g8", "app", self.ms(8), "@_user_1 bot", GROUP, [at("@_user_1", ME)], root_id=TOPIC),
        ]
        msgs[-1]["sender"] = {"id": "cli_x", "id_type": "app_id", "sender_type": "app"}
        self.world["messages"][GROUP] = msgs
        self.worker()
        rows = self.rows()
        self.assertEqual(len(rows), 1)  # same thread + quoted follow-up merge into one round
        self.assertEqual([c["id"] for c in rows[0]["context"]], ["g4", "g6", "g7"])
        self.assertNotIn("无关话题", json.dumps(self.drafts, ensure_ascii=False))
        self.assertNotIn("unrelated", json.dumps(self.drafts))

    def test_pagination_incomplete_does_not_skip(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["page_size"] = 1
        self.world["messages"][DM] = [raw(f"m{i}", "ou_a", self.ms(i), f"q{i}") for i in range(1, 6)]
        self.worker()
        self.assertEqual(self.rows()[0]["context"][-1]["id"], f"m{d.MAX_PAGES}")
        self.worker()
        self.assertEqual(len(self.rows()), 1)
        self.assertEqual(self.rows()[0]["context"][-1]["id"], "m5")
        with self.store.connect() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM seen").fetchone()[0], 5)

    def test_account_isolation_and_profile_pin(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.worker()
        self.world["me"] = "ou_other"
        self.assertEqual(self.worker()["health"], "identity_mismatch")
        self.world["me"] = ME
        self.world["app"] = "cli_other"
        self.assertEqual(self.worker()["health"], "identity_mismatch")
        self.world["app"] = APP
        self.world["profile"] = "default"
        self.assertEqual(self.worker()["health"], "identity_mismatch")
        self.assertTrue(all(p == "cli_ab9152c634789d0b" for _, p in self.world["calls"] if p))

    def test_default_app_is_pinned(self):
        old = os.environ.pop("TERN_FEISHU_DELEGATE_APP_ID")
        try:
            self.assertEqual(d.required_app(), "cli_ab9152c634789d0b")
            self.enable(direct=True, direct_chats=[DM])
            self.assertEqual(self.worker()["health"], "identity_mismatch")  # fake app != default
            self.world["app"] = d.DEFAULT_APP
            self.assertEqual(self.worker()["health"], "ok")
        finally:
            os.environ["TERN_FEISHU_DELEGATE_APP_ID"] = old

    def test_live_gate_default_closed(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.assertEqual(d.run_scan(self.store)["health"], "gated")
        with self.assertRaises(d.Failure):
            d.handle(self.store, {"op": "send", "id": "x", "rev": 1, "text": "a", "confirmed": True})
        self.assertEqual(self.world["calls"], [])
        (self.store.root / "live").touch()
        self.assertTrue(d.live_gate(self.store))

    def test_no_model_means_no_model_context(self):
        self.enable(direct=True, direct_chats=[DM])
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), "秘密")]
        self.worker()
        self.assertEqual(self.drafts, [])
        self.assertEqual(self.rows()[0]["draft"], "")

    def test_worker_never_sends_and_single_instance(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), "q")]
        self.worker()
        self.assertEqual(self.world["sent"], [])
        self.assertFalse(any(a[:2] == ("im", "+messages-reply") for a, _ in self.world["calls"]))
        held = d.locked(self.store.root / "worker.lock")
        self.assertEqual(self.worker(), {"skipped": "busy"})
        held.close()


class Scheduling(Base):
    def test_windows_share_cooldown_and_back_off_after_failure(self):
        self.enable(direct=True, direct_chats=[DM])
        with patch.object(d, "now", return_value=self.ms(1)) as clock:
            self.assertEqual(self.scan()["health"], "ok")
            calls = len(self.world["calls"])
            clock.return_value += d.SCAN_EVERY_MS - 1
            self.assertEqual(self.scan(), {"skipped": "cooldown", "wait_ms": 1})
            self.assertEqual(len(self.world["calls"]), calls)
            clock.return_value += 1
            self.world["profile"] = "other"
            self.assertEqual(self.scan()["health"], "identity_mismatch")
            clock.return_value += d.SCAN_EVERY_MS
            self.assertEqual(self.scan()["wait_ms"], d.SCAN_BACKOFF_MS - d.SCAN_EVERY_MS)

    def test_new_messages_and_notice_do_not_wait_for_model(self):
        self.enable(direct=True, direct_chats=[DM, OTHER], model="p/m")
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), "old")]
        self.scan(interval_ms=0)
        first = self.op(op="notify")
        self.assertTrue(first["needs_draft"])
        self.assertEqual(self.rows()[0]["draft"], "")

        def slow_model(_model, _label, _context):
            self.assertEqual(self.draft(), {"skipped": "busy"})
            self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "updated"))
            self.world["messages"][OTHER] = [raw("m3", "ou_b", self.ms(3), "new", chat=OTHER)]
            self.assertEqual(self.scan(interval_ms=0)["collected"], 1)
            notice = self.op(op="notify")
            self.assertEqual(notice["count"], 1)
            self.assertNotEqual(notice["id"], first["id"])
            return "旧草稿"

        model, self.model = self.model, slow_model
        self.assertEqual(self.draft()["drafted"], 0)
        self.assertTrue(all(not row["draft"] for row in self.rows()))
        self.model = model
        self.assertEqual(self.draft()["drafted"], 2)
        self.assertFalse(self.op(op="notify")["needs_draft"])
        self.assertEqual([row["draft"] for row in self.rows()], ["草稿:updated", "草稿:new"])


class Lifecycle(Base):
    def setup_item(self, text="问题"):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), text)]
        self.worker()
        return self.rows()[0]

    def test_disable_stops_and_keeps_rows_and_mute_separate(self):
        row = self.setup_item()
        self.op(op="toggle", enabled=False)
        self.world["messages"][DM].append(raw("m2", "ou_a", self.t0 + 1, "关后"))
        self.assertEqual(self.worker(), {"skipped": "off"})
        self.assertEqual([r["id"] for r in self.rows()], [row["id"]])
        self.assertEqual(self.op(op="notify")["count"], 0)
        self.op(op="toggle", enabled=True)
        self.worker()
        self.assertEqual(len(self.rows()), 1)  # 关闭期间的消息不补收
        self.op(op="configure", muted=True)
        self.assertEqual(self.op(op="notify")["count"], 0)
        self.assertEqual(self.op(op="status")["muted"], True)

    def test_notify_claims_once_and_aggregates(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "1"), raw("b", "ou_a", self.ms(2), "2")]
        self.worker()
        first = self.op(op="notify")
        self.assertEqual(first["count"], 1)  # consecutive unanswered messages are one round
        self.assertEqual(first["pending"], 1)
        self.assertEqual(self.op(op="notify")["count"], 0)
        row = self.rows()[0]
        self.op(op="ignore", id=row["id"], rev=row["rev"])
        self.world["messages"][DM].append(raw("c", "ou_a", self.ms(3), "3"))
        self.worker()
        self.assertEqual(self.op(op="notify")["count"], 1)

    def test_read_preserves_pending_and_cannot_clear_a_new_message(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m", muted=True)
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "一"), raw("b", "ou_a", self.ms(2), "二")]
        self.scan(interval_ms=0)
        status = self.op(op="status")
        self.assertEqual((status["unread"], status["count"]), (1, 1))
        self.assertEqual(self.op(op="notify")["count"], 0)
        row = self.rows()[0]
        self.assertEqual(row["draft"], "")
        self.assertEqual(row["unread_message"], "b")
        self.draft()
        self.op(op="mark_read", id=row["id"], message="b")
        status = self.op(op="status")
        self.assertEqual((status["unread"], status["count"]), (0, 1))
        self.assertEqual(self.rows()[0]["state"], "pending")
        self.world["messages"][DM].append(raw("c", "ou_a", self.ms(2), "同毫秒收到新回复"))
        self.scan(interval_ms=0)
        self.op(op="mark_read", id=row["id"], message="b")
        unread = self.rows()[0]
        self.assertEqual((unread["id"], unread["unread_message"]), (row["id"], "c"))
        self.assertEqual(self.op(op="status")["unread"], 1)
        self.op(op="ignore", id=unread["id"], rev=unread["rev"])
        self.assertEqual(self.op(op="status")["unread"], 0)

    def test_can_open_oldest_unread_outside_recent_page_and_keep_it_selected(self):
        row = self.setup_item()
        with self.store.connect() as db:
            account = self.store.settings(db)["bound"]
            db.executemany("""INSERT INTO items (id, account, message_id, chat, source, thread, created,
                label, context, unread) VALUES (?, ?, ?, ?, 'group', '', ?, '群', '[]', 1)""",
                           [(f"g{i}", account, f"m{i + 2}", GROUP, self.ms(i + 2)) for i in range(101)])
        self.assertEqual(self.op(op="status")["unread"], 102)
        self.assertEqual(self.rows()[0]["id"], row["id"])
        self.op(op="mark_read", id=row["id"], message=row["unread_message"])
        self.assertNotIn(row["id"], {r["id"] for r in self.rows()})
        selected = self.op(op="list", id=row["id"])["rows"][0]
        self.assertEqual((selected["id"], selected["unread_message"]), (row["id"], None))

    def test_manual_edit_persists_and_regenerate(self):
        row = self.setup_item()
        edited = self.op(op="edit", id=row["id"], rev=row["rev"], text="我改的")["rows"][0]
        self.assertTrue(edited["edited"])
        with self.assertRaises(d.Failure):  # old rev rejected
            self.op(op="edit", id=row["id"], rev=row["rev"], text="旧")
        self.worker()
        self.assertEqual(self.rows()[0]["draft"], "我改的")
        row = self.rows()[0]
        self.op(op="regenerate", id=row["id"], rev=row["rev"])
        self.worker()
        self.assertEqual(self.rows()[0]["draft"], "草稿:问题")
        self.assertFalse(self.rows()[0]["edited"])

    def test_late_model_result_cannot_overwrite(self):
        row = self.setup_item()
        self.op(op="regenerate", id=row["id"], rev=row["rev"])
        with self.store.connect() as db:
            db.row_factory = __import__("sqlite3").Row
            snap = db.execute("SELECT * FROM items").fetchone()
        run = d.Run(self.store, None, None, time.monotonic() + 5)
        run.account = snap["account"]
        # user edits while the (slow) model is "running"
        self.op(op="edit", id=snap["id"], rev=snap["rev"], text="手改")
        self.assertEqual(run.finish(snap, "迟到的模型稿", "done", "p/m"), 0)
        self.assertEqual(self.rows()[0]["draft"], "手改")
        # disabled meanwhile also blocks
        self.op(op="regenerate", id=snap["id"], rev=self.rows()[0]["rev"])
        with self.store.connect() as db:
            db.row_factory = __import__("sqlite3").Row
            snap = db.execute("SELECT * FROM items").fetchone()
        self.op(op="toggle", enabled=False)
        self.assertEqual(run.finish(snap, "x", "done", "p/m"), 0)

    def test_newer_message_marks_old_stale_and_manual_reply(self):
        row = self.setup_item("旧")
        self.world["messages"][DM].append(raw("m2", ME, self.ms(2), "我已手动回复"))
        self.worker()
        self.assertEqual(self.rows()[0]["state"], "done")  # my real reply ends the round
        with self.assertRaises(d.Failure):
            self.op(op="send", id=row["id"], rev=self.rows()[0]["rev"], text=row["draft"], confirmed=True)
        self.assertEqual(self.world["sent"], [])

    def test_feige_default_and_steady_fallback_on_partial_response(self):
        tone_variants = [{"tone": "积极", "text": "好"}, {"tone": "稳妥", "text": "我看下"},
                         {"tone": "婉拒", "text": "抱歉"}, {"tone": "飞哥风", "text": "我先确认一下"}]
        self.model = lambda m, label, ctx: tone_variants
        row = self.setup_item()
        self.assertEqual(row["draft"], "我先确认一下")
        self.assertEqual(row["options"], tone_variants)
        self.op(op="regenerate", id=row["id"], rev=row["rev"])
        self.assertEqual(self.rows()[0]["options"], [])
        self.model = lambda m, label, ctx: tone_variants[:-1]
        self.draft()
        self.assertEqual(self.rows()[0]["draft"], "我看下")

    def triage(self, reply, priority="normal", text="好的收到"):
        self.model = lambda m, label, ctx: d.parse_options(json.dumps(
            {"reply": reply, "priority": priority, "options": [{"tone": "飞哥风", "text": "行"}]}))
        return self.setup_item(text)

    def test_model_archives_short_acknowledgement_and_restore_brings_it_back(self):
        row = self.triage(False)
        self.assertEqual((row["state"], row["draft"], row["context"] != []), ("auto", "", True))
        self.assertEqual(self.op(op="status")["count"], 0)
        self.assertEqual(self.op(op="notify")["pending"], 0)
        restored = self.op(op="restore", id=row["id"], rev=row["rev"])["rows"][0]
        self.assertEqual(restored["state"], "pending")

    def test_code_refuses_to_archive_questions_or_long_messages(self):
        for text in ("明天能给我结果吗？", "好的" * 20):
            self.tearDown()
            self.setUp()
            row = self.triage(False, text=text)
            self.assertEqual(row["state"], "pending")
            self.assertEqual(row["draft"], "行")

    def test_priority_is_stored_and_resets_on_new_message(self):
        row = self.triage(True, "high", "麻烦今天下班前给我")
        self.assertEqual((row["state"], row["priority"]), ("pending", 2))
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "再补一句"))
        self.scan(interval_ms=0)
        self.assertEqual(self.rows()[0]["priority"], 1)
        self.worker()
        self.assertEqual(self.rows()[0]["priority"], 2)

    def test_urgent_alert_claims_once_rearms_on_new_message_and_respects_mute(self):
        self.triage(True, "high", "麻烦今天下班前给我")
        first = self.op(op="notify")
        self.assertEqual((first["urgent"], first["high"]), (1, 1))
        self.assertEqual(self.op(op="status")["high"], 1)
        self.assertEqual(self.op(op="notify")["urgent"], 0)
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "再补一句"))
        self.scan(interval_ms=0)
        self.assertEqual(self.op(op="notify")["urgent"], 0)  # draft pending, priority reset to normal
        self.draft()
        self.op(op="configure", muted=True)
        self.assertEqual(self.op(op="notify")["urgent"], 0)  # muted never claims
        self.op(op="configure", muted=False)
        self.assertEqual(self.op(op="notify")["urgent"], 1)

    def test_ignore_low_keeps_normal_edited_and_sending_rounds(self):
        low = self.triage(True, "low", "随便聊聊")
        self.assertEqual(low["priority"], 0)
        self.op(op="edit", id=low["id"], rev=low["rev"], text="我自己写的")
        self.assertEqual(self.op(op="ignore_low")["ignored"], 0)  # a hand-edited draft survives
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "又一条"))
        self.scan(interval_ms=0)
        self.assertEqual(self.op(op="ignore_low")["ignored"], 0)  # unreviewed new text keeps the edit
        self.assertEqual(self.rows()[0]["state"], "pending")

    def test_ignore_low_ignores_only_low_priority(self):
        low = self.triage(True, "low", "随便聊聊")
        self.assertEqual(self.rows()[0]["priority"], 0)
        out = self.op(op="ignore_low")
        self.assertEqual(out["ignored"], 1)
        self.assertEqual(out["rows"][0]["state"], "ignored")
        self.assertEqual(out["rows"][0]["id"], low["id"])
        self.assertEqual(self.op(op="status")["count"], 0)

    def test_restore_blocked_when_chat_has_newer_pending_round(self):
        row = self.triage(False)
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "这个怎么办？"))
        self.scan(interval_ms=0)
        with self.assertRaises(d.Failure):
            self.op(op="restore", id=row["id"], rev=row["rev"])

    def test_parse_options_reads_triage_object(self):
        out = d.parse_options('{"reply":false,"priority":"low","options":[{"tone":"稳妥","text":"好"}]}')
        self.assertEqual(out, {"reply": False, "priority": 0, "options": [{"tone": "稳妥", "text": "好"}]})
        self.assertEqual(d.parse_options('{"options":[]}')["reply"], True)

    def test_model_failure_leaves_empty_draft(self):
        self.fail_model = True
        row = self.setup_item()
        self.assertEqual(row["draft"], "")


class Sending(Lifecycle):
    def send(self, row, **kw):
        req = {"op": "send", "id": row["id"], "rev": row["rev"], "text": row["draft"], "confirmed": True}
        req.update(kw)
        return self.op(**req)

    def test_requires_confirmation_and_matching_text(self):
        row = self.setup_item()
        for kw in ({"confirmed": False}, {"confirmed": "true"}, {"text": " "}):
            with self.assertRaises(d.Failure):
                self.send(row, **kw)
        self.assertEqual(self.world["sent"], [])

    def test_sends_quote_reply_once(self):
        row = self.setup_item()
        out = self.send(row)
        self.assertEqual(len(self.world["sent"]), 1)
        args = self.world["sent"][0]
        self.assertEqual(args[:4], ("im", "+messages-reply", "--message-id", "m1"))
        self.assertIn("--idempotency-key", args)
        self.assertEqual(out["rows"][0]["state"], "done")
        with self.assertRaises(d.Failure):
            self.send(row)
        self.assertEqual(len(self.world["sent"]), 1)

    def test_blocks_on_newer_message_or_recall_or_identity(self):
        row = self.setup_item()
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(2), "补充"))
        with self.assertRaises(d.Failure):
            self.send(row)
        self.world["messages"][DM].pop()
        self.world["messages"][DM][0]["deleted"] = True
        with self.assertRaises(d.Failure):
            self.send(row)
        self.world["messages"][DM][0]["deleted"] = False
        self.world["me"] = "ou_other"
        with self.assertRaises(d.Failure):
            self.send(row)
        self.assertEqual(self.world["sent"], [])

    def test_only_latest_in_conversation_sendable(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "1")]
        self.worker()
        old = self.rows()[0]
        # newer arrives but is not yet scanned: re-read blocks
        self.world["messages"][DM].append(raw("b", "ou_a", self.ms(2), "2"))
        with self.assertRaises(d.Failure):
            self.send(old)

    def test_unknown_outcome_never_resends(self):
        row = self.setup_item()
        self.world["send_error"] = True
        with self.assertRaises(d.Failure) as ctx:
            self.send(row)
        self.assertIn("未知", str(ctx.exception))
        self.world["send_error"] = False
        with self.assertRaises(d.Failure):
            self.send(row)
        self.assertEqual(self.world["sent"], [])

    def test_missing_reply_receipt_is_unknown_and_never_resends(self):
        row = self.setup_item()
        self.world["reply_receipt"] = {}
        with self.assertRaisesRegex(d.Failure, "发送结果未知"):
            self.send(row)
        current = self.rows()[0]
        self.assertEqual((current["state"], current["send_state"]), ("pending", "unknown"))
        with self.assertRaises(d.Failure):
            self.send(current)
        self.assertEqual(len(self.world["sent"]), 1)

    def test_disabled_blocks_send(self):
        row = self.setup_item()
        self.op(op="toggle", enabled=False)
        with self.assertRaises(d.Failure):
            self.send(row)


class Rounds(Sending):
    def test_merge_keeps_stable_id_and_resets_draft(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "一")]
        self.worker()
        first = self.rows()[0]
        self.world["messages"][DM].append(raw("b", "ou_a", self.ms(2), "二"))
        self.worker()
        rows = self.rows()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["id"], first["id"])
        self.assertGreater(rows[0]["rev"], first["rev"])
        self.assertEqual([c["id"] for c in rows[0]["context"]], ["a", "b"])
        self.assertEqual(rows[0]["draft"], "草稿:二")
        self.assertEqual(len(self.drafts[-1][1]), 2)

    def test_edited_draft_survives_merge_and_goes_stale_until_reviewed(self):
        row = self.setup_item("一")
        self.op(op="edit", id=row["id"], rev=row["rev"], text="手写")
        self.world["messages"][DM].append(raw("b", "ou_a", self.ms(2), "二"))
        self.worker()
        merged = self.rows()[0]
        self.assertEqual((merged["draft"], merged["edited"], merged["stale"]), ("手写", True, True))
        with self.assertRaises(d.Failure):  # old rev
            self.send(row)
        self.assertEqual(len(self.send(merged)["rows"]), 1)
        self.assertEqual(self.world["sent"][0][3], "b")  # quotes the latest message

    def test_prefix_switch_marks_sent_reply_as_ai_and_stays_off_by_default(self):
        row = self.setup_item()
        self.assertFalse(self.op(op="status")["prefix"])
        ver = self.store.settings()["ver"]
        self.assertTrue(self.op(op="configure", prefix=True)["prefix"])
        self.assertEqual(self.store.settings()["ver"], ver)  # presentation only: scans and drafts stay valid
        self.send(row, text="好的")
        sent = self.world["sent"][0]
        self.assertEqual(sent[sent.index("--text") + 1], d.AI_PREFIX + "\n好的")

    def auto_world(self, minutes=30):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.scan(interval_ms=0)  # first scan binds the account
        self.op(op="auto", minutes=minutes)

    def test_auto_window_sends_new_message_reply_labelled_and_marks_done(self):
        self.auto_world()
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), "问题")]
        self.worker()
        sent = self.world["sent"]
        self.assertEqual(len(sent), 1)
        self.assertEqual(sent[0][sent[0].index("--text") + 1], d.AI_PREFIX + "\n草稿:问题")  # label even with prefix off
        self.assertEqual(self.rows()[0]["state"], "done")

    def test_auto_window_never_sends_backlog_or_after_expiry_or_when_off(self):
        self.setup_item("旧")  # drafted before any window
        self.op(op="auto", minutes=30)
        with self.store.connect() as db:  # fixture timestamps are in the future; pin the window start after them
            db.execute("UPDATE settings SET auto_since = ?", (self.ms(5),))
        self.worker()
        self.assertEqual(self.world["sent"], [])
        with self.store.connect() as db:  # window expired
            db.execute("UPDATE settings SET auto_until = ?", (d.now() - 1,))
        self.world["messages"][DM].append(raw("m2", "ou_a", self.ms(6), "新"))
        self.worker()
        self.assertEqual(self.world["sent"], [])
        self.assertEqual(self.op(op="status")["auto_until"], 0)
        self.assertEqual(len([r for r in self.rows() if r["state"] == "pending"]), 1)

    def test_auto_window_leaves_important_replies_for_the_human(self):
        self.auto_world()
        self.world["messages"][DM] = [raw("m1", "ou_a", self.ms(1), "急事")]
        self.scan(interval_ms=0)
        urgent = lambda m, label, ctx: {"priority": 2, "reply": True, "options": [{"tone": "稳妥", "text": "x"}]}
        d.run_drafts(self.store, lambda: FakeLark(self.world), urgent)
        self.assertEqual(self.world["sent"], [])
        self.assertEqual(self.rows()[0]["state"], "pending")

    def test_auto_requires_ready_setup_and_valid_minutes(self):
        with self.assertRaises(d.Failure):
            self.op(op="auto", minutes=30)  # monitoring off
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.scan(interval_ms=0)
        for bad in (-1, d.AUTO_MAX_MINUTES + 1, True, "30"):
            with self.assertRaises(d.Failure):
                self.op(op="auto", minutes=bad)

    def test_no_prefix_when_switch_off(self):
        row = self.setup_item()
        self.send(row, text="好的")
        sent = self.world["sent"][0]
        self.assertEqual(sent[sent.index("--text") + 1], "好的")

    def test_confirmed_edited_text_is_sent(self):
        row = self.setup_item()
        self.send(row, text="确认时改过的正文")
        self.assertEqual(self.world["sent"][0][self.world["sent"][0].index("--text") + 1], "确认时改过的正文")

    def test_other_thread_self_reply_does_not_end_round(self):
        self.enable(group_at=True, group_chats=[GROUP], model="p/m")
        self.world["messages"][GROUP] = [
            raw("g1", "ou_a", self.ms(1), "@_user_1 问", GROUP, [at("@_user_1", ME)], root_id="t1"),
            raw("g2", ME, self.ms(2), "我在别处说话", GROUP, root_id="t2"),
        ]
        self.worker()
        self.assertEqual(self.rows()[0]["state"], "pending")
        self.world["messages"][GROUP].append(raw("g3", ME, self.ms(3), "我回了", GROUP, root_id="t1"))
        self.worker()
        self.assertEqual(self.rows()[0]["state"], "done")

    def test_ignore_ends_round_new_message_new_item(self):
        row = self.setup_item("一")
        self.op(op="ignore", id=row["id"], rev=row["rev"])
        self.world["messages"][DM].append(raw("b", "ou_a", self.ms(2), "二"))
        self.worker()
        rows = self.rows()
        self.assertEqual(len(rows), 2)
        self.assertEqual(sorted(r["state"] for r in rows), ["ignored", "pending"])

    def test_scope_removed_mid_scan_fails_closed(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "一")]
        self.world["hook"] = lambda: self.op(op="configure", direct_chats=[OTHER])
        self.worker()
        self.assertEqual(self.rows(), [])
        self.assertEqual(self.drafts, [])

    def test_send_races_with_configure_fail_closed(self):
        row = self.setup_item()
        self.world["hook"] = lambda: self.op(op="configure", direct_chats=[OTHER])
        with self.assertRaises(d.Failure):
            self.send(row)
        self.assertEqual(self.world["sent"], [])

    def test_model_changed_before_finish_discards_old_result(self):
        row = self.setup_item()
        self.op(op="regenerate", id=row["id"], rev=row["rev"])
        with self.store.connect() as db:
            db.row_factory = __import__("sqlite3").Row
            snap = db.execute("SELECT * FROM items").fetchone()
        self.op(op="configure", model="other/model")
        run = d.Run(self.store, None, None, time.monotonic() + 5)
        self.assertEqual(run.finish(snap, "旧模型稿", "done", "p/m"), 0)

    def test_health_never_carries_raw_text(self):
        self.enable(direct=True, direct_chats=[DM])
        self.world["profile"] = "default"
        self.worker()
        self.assertIn(self.op(op="status")["health"], d.HEALTH)


class Review(Base):
    def test_targets_distinguish_conversations(self):
        g2 = "oc_grp2zz"
        self.world["messages"][g2] = []
        self.enable(group_at=True, group_chats=[GROUP, g2], model="p/m")
        for chat in (GROUP, g2):
            self.world["messages"][chat] = [raw("x" + chat, "ou_sender1", self.ms(1), "@_user_1 问", chat,
                                                [at("@_user_1", ME)])]
        self.worker()
        targets = [r["target"] for r in self.rows()]
        self.assertEqual(len(set(targets)), 2)
        self.assertTrue(any(GROUP[-6:] in t for t in targets) and any(g2[-6:] in t for t in targets))
        self.assertNotIn("ou_sender1", json.dumps(self.rows()))
        self.assertNotIn("…der1", json.dumps(self.rows(), ensure_ascii=False))  # no sender id tail

    def test_group_name_shown_and_falls_back_to_id_tail(self):
        g2 = "oc_grp2zz"
        self.world["names"] = {GROUP: "合同需求群"}  # g2 lookup returns "" -> id tail
        self.enable(group_at=True, group_chats=[GROUP, g2], model="p/m")
        for chat in (GROUP, g2):
            self.world["messages"][chat] = [raw("x" + chat, "ou_sender1", self.ms(1), "@_user_1 问", chat,
                                                [at("@_user_1", ME)])]
        self.worker()
        by = {r["label"]: r for r in self.rows()}
        self.assertIn("群 合同需求群", by)
        self.assertIn("合同需求群", by["群 合同需求群"]["target"])
        self.assertIn("群 …" + g2[-6:], by)

    def test_list_is_oldest_first_and_carries_times(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "早"), raw("b", "ou_b", self.ms(2), "晚", DM)]
        self.worker()
        rows = self.rows()
        self.assertEqual([r["created"] for r in rows], sorted(r["created"] for r in rows))
        self.assertTrue(all(c["at"] for r in rows for c in r["context"]))

    def test_empty_direct_list_scans_recent_private_chats_only(self):
        self.world["p2p"] = [{"chat_id": DM, "p2p_target_type": "user"}, {"chat_id": OTHER, "p2p_target_type": "bot"}]
        self.world["messages"][OTHER] = [raw("b", "ou_b", self.ms(1), "机器人会话", chat=OTHER)]
        self.enable(direct=True, direct_chats=[], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(2), "私聊")]
        self.worker()
        self.assertEqual([r["context"][-1]["id"] for r in self.rows()], ["a"])

    def test_direct_peer_name_from_chat_list_replaces_id_tail(self):
        self.world["p2p"] = [{"chat_id": DM, "p2p_target_type": "user", "name": "陈旭"}]
        self.enable(direct=True, direct_chats=[], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(2), "私聊")]
        self.worker()
        row = self.rows()[0]
        self.assertEqual(row["label"], "单聊 陈旭")
        self.assertEqual(row["context"][-1]["author"], "陈旭")
        self.assertNotIn("…", json.dumps(row, ensure_ascii=False))

    def test_added_chat_does_not_backfill(self):
        self.enable(direct=True, direct_chats=[OTHER], model="p/m")
        time.sleep(0.01)
        self.world["messages"][DM] = [raw("old", "ou_a", d.now(), "加会话前")]
        time.sleep(0.01)
        self.op(op="configure", direct_chats=[DM])
        self.worker()
        self.assertEqual(self.rows(), [])
        self.world["messages"][DM].append(raw("new", "ou_a", d.now() + 5000, "之后"))
        self.worker()
        self.assertEqual([r["context"][-1]["id"] for r in self.rows()], ["new"])

    def test_reenabled_flag_and_removed_chat_floor(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.op(op="configure", direct=False)
        time.sleep(0.01)
        self.world["messages"][DM] = [raw("mid", "ou_a", d.now(), "关闭期间")]
        time.sleep(0.01)
        self.op(op="configure", direct=True)
        self.worker()
        self.assertEqual(self.rows(), [])
        self.op(op="configure", direct_chats=[])
        time.sleep(0.01)
        self.world["messages"][DM].append(raw("mid2", "ou_a", d.now(), "移出期间"))
        time.sleep(0.01)
        self.op(op="configure", direct_chats=[DM])
        self.worker()
        self.assertEqual(self.rows(), [])

    def test_plain_group_message_not_in_thread_but_threaded_is(self):
        self.enable(group_at=True, group_chats=[GROUP], model="p/m")
        self.world["messages"][GROUP] = [raw("p1", "ou_a", self.ms(1), "@_user_1 普通", GROUP,
                                             [at("@_user_1", ME)])]
        self.worker()
        row = self.rows()[0]
        self.world["messages"][GROUP].extend([
            raw("picture", ME, self.ms(2), "", GROUP, msg_type="image"),
            raw("unrelated", "ou_b", self.ms(3), "另一个话题", GROUP),
        ])
        self.assertNotIn("话题内", row["target"])
        result = self.op(op="send", id=row["id"], rev=row["rev"], text=row["draft"], confirmed=True)
        self.assertEqual(result["rows"][0]["send_state"], "sent")
        self.assertNotIn("--reply-in-thread", self.world["sent"][0])
        self.world["messages"][GROUP] = [raw("t1", "ou_a", self.ms(5), "@_user_1 话题", GROUP,
                                             [at("@_user_1", ME)], thread_id="omt_9", root_id="r9")]
        self.worker()
        row = [r for r in self.rows() if r["state"] == "pending"][0]
        self.assertIn("话题内", row["target"])
        self.world["messages"][GROUP].append(raw("other_topic", ME, self.ms(6), "另一话题的回复", GROUP,
                                                thread_id="omt_other", root_id="r_other"))
        self.op(op="send", id=row["id"], rev=row["rev"], text=row["draft"], confirmed=True)
        self.assertIn("--reply-in-thread", self.world["sent"][1])

    def test_same_group_round_blocks_send_before_scan_catches_up(self):
        self.enable(group_at=True, group_chats=[GROUP], model="p/m")
        self.world["messages"][GROUP] = [
            raw("g1", "ou_a", self.ms(1), "@_user_1 原消息", GROUP, [at("@_user_1", ME)],
                thread_id="omt_9", root_id="r9"),
            raw("g2", "ou_a", self.ms(2), "补充", GROUP, thread_id="omt_9", root_id="r9"),
        ]
        self.worker()
        row = self.rows()[0]
        for fields, sender, error in (
            ({"thread_id": "omt_9"}, "ou_a", "本轮已有新消息"),
            ({"parent_id": "g2"}, ME, "你已回复本轮"),
            ({"reply_to": "g1"}, ME, "你已回复本轮"),
        ):
            with self.subTest(fields=fields):
                self.world["messages"][GROUP].append(raw("g3", sender, self.ms(3), "回复", GROUP, **fields))
                with self.assertRaisesRegex(d.Failure, error):
                    self.op(op="send", id=row["id"], rev=row["rev"], text=row["draft"], confirmed=True)
                self.world["messages"][GROUP].pop()
        self.assertEqual(self.world["sent"], [])

    def test_reply_chain_without_thread_id_is_not_threaded(self):
        self.enable(group_at=True, group_chats=[GROUP], model="p/m")
        self.world["messages"][GROUP] = [raw("c1", "ou_a", self.ms(1), "@_user_1 链", GROUP,
                                             [at("@_user_1", ME)], root_id="r9", parent_id="r9")]
        self.worker()
        row = self.rows()[0]
        self.assertNotIn("话题内", row["target"])
        self.op(op="send", id=row["id"], rev=row["rev"], text=row["draft"], confirmed=True)
        self.assertNotIn("--reply-in-thread", self.world["sent"][0])

    def test_sending_item_does_not_mark_seen(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "一")]
        self.worker()
        with self.store.connect() as db:
            db.execute("UPDATE items SET send_state = 'sending'")
        self.world["messages"][DM].append(raw("b", "ou_a", self.ms(2), "二"))
        self.worker()
        with self.store.connect() as db:
            self.assertIsNone(db.execute("SELECT 1 FROM seen WHERE message_id = 'b'").fetchone())

    def test_finished_items_drop_content(self):
        self.enable(direct=True, direct_chats=[DM], model="p/m")
        self.world["messages"][DM] = [raw("a", "ou_a", self.ms(1), "私密")]
        self.worker()
        row = self.rows()[0]
        self.op(op="ignore", id=row["id"], rev=row["rev"])
        done = self.rows()[0]
        self.assertEqual((done["context"], done["draft"]), ([], ""))

    def test_omp_offline(self):
        script = Path(self.dir) / "omp2"
        out = Path(self.dir) / "o2.json"
        script.write_text("#!/usr/bin/env python3\nimport json,sys\n"
                          f"open({str(out)!r},'w').write(json.dumps(sys.argv[1:]))\nprint('x')\n")
        script.chmod(0o755)
        os.environ["TERN_FEISHU_DELEGATE_OMP"] = str(script)
        try:
            d.omp_drafter("p/m", "x", [{"id": "1", "text": "t", "author": "A"}])
        finally:
            del os.environ["TERN_FEISHU_DELEGATE_OMP"]
        self.assertIn("--offline", json.loads(out.read_text()))


class Model(Base):
    def test_parse_options_orders_tones_and_degrades_to_plain_text(self):
        raw = ('```json\n[{"tone":"婉拒","text":"抱歉没空"},{"tone":"积极","text":"好的"},'
               '{"tone":"稳妥","text":"我看下"},{"tone":"稳妥","text":"重复"},'
               '{"tone":"飞哥风","text":"我先确认一下\n有结果回你"},{"tone":"x","text":"?"}]\n```')
        options = d.parse_options(raw)
        self.assertEqual([o["tone"] for o in options], ["飞哥风", "积极", "稳妥", "婉拒"])
        self.assertEqual(options[0]["text"], "我先确认一下\n有结果回你")
        self.assertEqual(options[2]["text"], "我看下")
        self.assertEqual(d.parse_options("好的，收到"), "好的，收到")

    def test_omp_invocation_isolated_stdin_only(self):
        script = Path(self.dir) / "omp"
        out = Path(self.dir) / "out.json"
        script.write_text("#!/usr/bin/env python3\nimport json,os,sys\n"
                          f"open({str(out)!r},'w').write(json.dumps({{'argv':sys.argv[1:],'stdin':sys.stdin.read(),"
                          "'cwd':os.getcwd(),'env':sorted(os.environ)}))\nprint('回复')\n")
        script.chmod(0o755)
        os.environ["TERN_FEISHU_DELEGATE_OMP"] = str(script)
        os.environ["LARKSUITE_CLI_TOKEN"] = "x" * 8
        try:
            text = d.omp_drafter("p/m", "x", [{"id": "1", "text": "私密正文", "author": "A"}])
        finally:
            del os.environ["TERN_FEISHU_DELEGATE_OMP"]
            del os.environ["LARKSUITE_CLI_TOKEN"]
        got = json.loads(out.read_text())
        self.assertEqual(text, "回复")
        for flag in ("--no-tools", "--no-session", "--no-skills", "--no-extensions", "--no-context-files",
                     "--no-judge", "--no-spotlight"):
            self.assertIn(flag, got["argv"])
        self.assertEqual(got["argv"][got["argv"].index("--model") + 1], "p/m")
        self.assertIn("私密正文", got["stdin"])
        self.assertNotIn("私密正文", " ".join(got["argv"]))
        self.assertFalse(any("LARK" in k or "FEISHU" in k for k in got["env"]))
        self.assertNotEqual(got["cwd"], str(Path.home()))


if __name__ == "__main__":
    unittest.main()
