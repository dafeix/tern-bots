#!/usr/bin/env python3
"""A lark-cli stand-in that reads and writes only its test directory."""

import json
import os
from pathlib import Path
from datetime import datetime
import sys
import subprocess
import time


root = Path(os.environ["TERN_FEISHU_FIXTURE_DIR"])
assert root.is_absolute() and (root / ".fixture").is_file()
mode = (root / "mode").read_text().strip() if (root / "mode").exists() else "ready"
user = (root / "user").read_text().strip() if (root / "user").exists() else "a"
assert user in {"a", "b"}
profile = "fixture"
argv = sys.argv[1:]
explicit_profile = argv[:1] == ["--profile"]
if explicit_profile:
    assert argv[1] == profile
    argv = argv[2:]
assert argv[-2:] == ["--as", "user"]
argv = argv[:-2]
chat = "oc_fixture"
bot = "ou_fixture_bot"


def message(mid, sender, stamp, text, **extra):
    return {"message_id": mid, "create_time": str(stamp), "sender": {"id": sender},
            "msg_type": "text", "content": text, "deleted": False, **extra}


def ok(**data):
    print(json.dumps({"ok": True, "identity": "user", "data": data}, ensure_ascii=False))


def arg(flag):
    return argv[argv.index(flag) + 1]


with (root / "calls.jsonl").open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(argv, ensure_ascii=False) + "\n")

if argv == ["whoami"]:
    if mode == "error":
        print(json.dumps({"ok": False, "error": {"type": "internal", "message": "private fixture error"}}),
              file=sys.stderr)
        sys.exit(5)
    print(json.dumps({"identity": "user", "available": mode != "signed_out", "profile": profile,
                      "appId": "fixture_app", "brand": "feishu", "onBehalfOf": {"openId": "ou_user_" + user}}))
elif argv == ["api", "GET", "/open-apis/authen/v1/user_info"]:
    assert explicit_profile
    tenant = (root / "tenant").read_text().strip() if (root / "tenant").exists() else "tenant_" + user
    ok(open_id="ou_user_" + user, tenant_key=tenant, name="合成用户 " + user.upper())
elif argv[:2] == ["contact", "+search-bot"]:
    assert explicit_profile
    query = arg("--query")
    rows = [
        {"is_agent": True, "open_id": bot, "chat_id": chat, "name": "合成智能体", "description": "有会话"},
        {"is_agent": True, "open_id": "ou_fixture_unavailable", "chat_id": "", "name": "仅可收藏智能体"},
        {"is_agent": False, "open_id": "ou_fixture_normal", "chat_id": "oc_fixture_normal", "name": "普通机器人"},
    ]
    if query == "异常":
        rows = [{"is_agent": True, "open_id": "ou_fixture_fail", "chat_id": "oc_fixture_fail",
                 "name": "合成接收失败"}]
        ok(bots=rows)
        sys.exit(0)
    ok(bots=rows if query in {"合成", "--合成"} else [], has_more=False)
elif argv[:2] == ["im", "+messages-send"]:
    if mode == "send_wait_child":
        child = """
import os, sys, time
from pathlib import Path
root = Path(sys.argv[1])
(root / "send-child.pid").write_text(str(os.getpid()))
time.sleep(30)
(root / "late-send").touch()
"""
        subprocess.run([sys.executable, "-I", "-c", child, str(root)], check=True)
    destination = arg("--chat-id")
    assert explicit_profile and destination in {chat, "oc_fixture_fail"}
    key = arg("--idempotency-key")
    assert 1 <= len(key) <= 50
    stamp = int(time.time() * 1000)
    mid = "om_sent_" + key
    (root / f"sent-{destination}.json").write_text(json.dumps({"id": mid, "stamp": stamp, "text": arg("--text")}))
    ok(message_id=mid, chat_id=destination, create_time=str(stamp))
elif argv[:2] == ["im", "+chat-messages-list"]:
    destination = arg("--chat-id")
    assert explicit_profile and destination in {chat, "oc_fixture_fail"} and "--no-reactions" in argv
    if "--start" in argv and (destination == "oc_fixture_fail" or mode == "deny_history"):
        print(json.dumps({"ok": False, "error": {"type": "authorization"}}), file=sys.stderr)
        sys.exit(5)
    if "--page-token" in argv:
        assert destination == chat and arg("--page-token") == "fixture-older"
        ok(messages=[message("om_history", bot, 1000, "合成历史"),
                     message("om_older", bot, 998, "更早的合成消息")], has_more=False)
    elif "--start" not in argv:
        row = message("om_history", bot, 1000, "合成历史")
        ok(messages=[message("om_other_history", "ou_other", 1001, "无关历史"), row, row,
                     message("om_user_history", "ou_user_" + user, 999, "合成历史提示")],
           has_more=True, page_token="fixture-older")
    else:
        sent = json.loads((root / f"sent-{destination}.json").read_text())
        mid, stamp = sent["id"], sent["stamp"]
        card = message("om_card", "app_fixture", stamp + 2,
                       {"header": {"title": {"content": "合成卡片"}},
                        "body": {"elements": [{"tag": "markdown", "content": "可读正文"},
                                              {"tag": "button", "text": {"content": "禁止模拟的按钮"}}]}},
                       reply_to=mid)
        card.update(msg_type="interactive", sender={"id": "app_fixture", "open_bot_id": bot},
                    create_time=datetime.fromtimestamp(stamp / 1000).strftime("%Y-%m-%d %H:%M"))
        rows = [
            message("om_old", bot, stamp - 1, "早于发送", parent_id=mid),
            message("om_unrelated", bot, stamp + 3, "新但无关联"),
            message("om_previous", bot, stamp + 4, "旧轮次迟到", root_id="om_previous_prompt"),
            message("om_other", "ou_other", stamp + 6, "其他发件人", parent_id=mid),
        ]
        if mode != "wait":
            rows = [card, *rows, card]
        ok(messages=rows)
else:
    sys.exit("Unexpected fixture command")
