"""Run with python3 -B tests/pi_memory_test.py and Pi 1.8.0 on PATH."""
import json
import os
from pathlib import Path
from queue import Queue
import shutil
import subprocess
import tempfile
from threading import Thread
import time
from contextlib import contextmanager
from datetime import datetime

ROOT = Path(__file__).resolve().parents[1]
SID = "12345678-1234-4234-8234-123456789abc"

MEMORY = '''
import { appendFileSync, existsSync } from 'node:fs';
import { setTimeout } from 'node:timers/promises';
const log = (row) => appendFileSync(process.env.TEST_LOG, JSON.stringify(row) + '\\n');
export function createMemory() {
  if (process.env.TERN_BOT_HINDSIGHT_BANK === 'not-configured') return null;
  return {
    async recall(query) {
      log({ query });
      return query === 'empty recall' ? '' : `RECALL(${query})`;
    },
    async retain(record) {
      await setTimeout(80);
      log({ record, replyAlreadyPublished: !!process.env.TERN_BOT_REPLY_FILE && existsSync(process.env.TERN_BOT_REPLY_FILE) });
    },
  };
}
'''

PROVIDER = '''
import { appendFileSync, existsSync } from 'node:fs';
import { setTimeout } from 'node:timers/promises';
import { contentText, fauxAssistantMessage, fauxProvider, fauxText, fauxThinking, fauxToolCall,
  getCurrentSystemPrompt, getCurrentTools } from '@earendil-works/pi-ai';
export default function (pi) {
  const faux = fauxProvider({ provider: 'offline-fixture', models: [{ id: 'fixture' }] });
  let retried = false;
  const respond = async ({ messages }, options) => {
    const user = contentText(messages.findLast(m => m.role === 'user').content);
    appendFileSync(process.env.TEST_LOG, JSON.stringify({ provider: user,
      system: getCurrentSystemPrompt(messages), tools: getCurrentTools(messages).map(t => t.name) }) + '\\n');
    if (user === 'cancel me' || user === 'first queued') {
      while (!options.signal.aborted && !existsSync(process.env.TEST_RELEASE)) await setTimeout(10);
      if (options.signal.aborted) return fauxAssistantMessage('cancelled text', { stopReason: 'aborted' });
    }
    if (user === 'provider failure') return fauxAssistantMessage('failed text', { stopReason: 'error', errorMessage: 'fixture failure' });
    if (user === 'retry me' && !retried) {
      retried = true;
      return fauxAssistantMessage('failed first attempt', { stopReason: 'error', errorMessage: '503 overloaded' });
    }
    if (user === 'truncated') return fauxAssistantMessage('partial text', { stopReason: 'length' });
    if (user === 'thinking only') return fauxAssistantMessage(fauxThinking('exclude me'));
    if (user === 'read a fixture' && messages.at(-1).role !== 'toolResult') {
      return fauxAssistantMessage([fauxText('tool preamble'), fauxToolCall('read', { path: 'fixture.txt' })], { stopReason: 'toolUse' });
    }
    return fauxAssistantMessage([fauxThinking('private thinking'), fauxText('hello'), fauxText('finished')]);
  };
  faux.setResponses(Array(24).fill(respond));
  pi.registerProvider(faux.provider);
  pi.registerCommand('synthetic', { handler: async () => pi.sendUserMessage('not user input') });
}
'''


class Rpc:
    def __init__(self, proc):
        self.proc = proc
        self.lines = Queue()
        self.counter = 0
        self.pending = []

        def reader():
            for line in proc.stdout:
                self.lines.put(json.loads(line))
            self.lines.put(None)

        Thread(target=reader, daemon=True).start()

    def take(self, match):
        for n, item in enumerate(self.pending):
            if match(item):
                return self.pending.pop(n)
        deadline = time.monotonic() + 6
        while True:
            item = self.lines.get(timeout=max(0, deadline - time.monotonic()))
            assert item is not None, self.proc.stderr.read()
            assert item["type"] != "extension_error", item
            if match(item):
                return item
            self.pending.append(item)

    def call(self, kind, **args):
        self.counter += 1
        token = str(self.counter)
        self.proc.stdin.write(json.dumps({"id": token, "type": kind, **args}) + "\n")
        self.proc.stdin.flush()
        response = self.take(lambda row: row.get("id") == token)
        assert response["success"], response
        return response.get("data")

    def settled(self, aborted=False):
        event = self.take(lambda row: row["type"] == "agent_settled")
        assert event["aborted"] == aborted, event

    def prompt(self, message):
        self.call("prompt", message=message)
        self.settled()


def main(root):
    lib = root / "lib"
    lib.mkdir()
    for name in ("pi-memory.ts", "pi-dispatch.ts", "pi-bot.sh"):
        shutil.copy2(ROOT / "lib" / name, lib)
    shared = lib / "hindsight.mjs"
    shared.write_text(MEMORY)
    provider = root / "offline.ts"
    provider.write_text(PROVIDER)
    prompt = root / "system.md"
    prompt.write_text("Fixture system instructions")
    (root / "fixture.txt").write_text("tool result must not be retained")
    reply = root / "reply.json"
    log = root / "events.jsonl"
    release = root / "release"
    home = root / "home"
    home.mkdir()
    agent = root / "agent"
    discover = agent / "extensions"
    discover.mkdir(parents=True)
    (discover / "unwanted.ts").write_text("export default pi => pi.registerCommand('unwanted', {handler() {}});")
    (agent / "settings.json").write_text(json.dumps({
        "cacheWarming": "off", "retry": {"enabled": False, "baseDelayMs": 1},
    }))
    skill = root / "SKILL.md"
    skill.write_text("---\nname: fixture-skill\ndescription: Offline fixture skill\n---\nSynthetic skill body\n")
    base = {
        "PATH": os.environ["PATH"], "HOME": str(home), "XDG_CONFIG_HOME": str(home),
        "PI_CODING_AGENT_DIR": str(agent), "PI_SKIP_VERSION_CHECK": "1", "NO_COLOR": "1",
        "TERN_BOT_PROMPT_FILE": str(prompt), "TERN_BOT_SESSION_DIR": str(root / "sessions"),
        "TERN_BOT_NO_MCP": "1", "TERN_BOT_NO_SKILLS": "1", "TERN_BOT_READ_ONLY": "1",
        "TEST_LOG": str(log), "TEST_RELEASE": str(release),
    }
    version = subprocess.check_output(["pi", "--version"], cwd=root, env=base, text=True).strip()
    assert version == "1.8.0", version

    @contextmanager
    def rpc(bank, *args, **extra):
        env = {**base, "TERN_BOT_HINDSIGHT_BANK": bank, **extra}
        command = [str(lib / "pi-bot.sh"), "--mode", "rpc", "--provider", "offline-fixture",
                   "--model", "fixture", "--extension", str(provider), *args]
        with subprocess.Popen(command, cwd=root, env=env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
            try:
                yield Rpc(proc)
                proc.stdin.close()
                assert proc.wait(timeout=5) == 0, proc.stderr.read()
            finally:
                if proc.poll() is None:
                    proc.kill()

    def events(key):
        return [row for line in log.read_text().splitlines() if key in (row := json.loads(line))]

    def wait_for_request(user):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if any(row["provider"] == user for row in events("provider")):
                return
            time.sleep(0.01)
        raise AssertionError(f"offline provider did not receive {user!r}")

    with rpc("fixture-bank", TERN_BOT_SESSION_ID=SID, TERN_BOT_REPLY_FILE=str(reply)) as pi:
        assert "unwanted" not in {cmd["name"] for cmd in pi.call("get_commands")["commands"]}
        pi.prompt("read a fixture")
        assert json.loads(reply.read_text()) == {"reply": "hello\nfinished"}
        assert [row["query"] for row in events("query")] == ["read a fixture"]
        requests = events("provider")
        assert len(requests) == 2 and all("RECALL(read a fixture)" in row["system"] for row in requests), requests
        assert all(set(row["tools"]) == {"read", "grep", "find", "ls"} for row in requests), requests
        [write] = events("record")
        assert not write["replyAlreadyPublished"], write
        first = write["record"]
        assert {key: first[key] for key in ("agent", "sessionId", "user", "assistant")} == {
            "agent": "pi", "sessionId": SID, "user": "read a fixture", "assistant": "hello\nfinished",
        }
        datetime.fromisoformat(first["timestamp"].replace("Z", "+00:00"))
        file = Path(pi.call("get_state")["sessionFile"])
        transcript = file.read_text()
        rows = [json.loads(line) for line in transcript.splitlines()]
        assert any(row.get("id") == first["turnId"] and row.get("message", {}).get("role") == "user" for row in rows)
        assert "RECALL(" not in transcript and "tool result must not be retained" in transcript

    with rpc("fixture-bank", "--session", SID, "--skill", str(skill)) as pi:
        assert pi.call("get_state")["sessionId"] == SID
        assert len(events("record")) == 1
        pi.prompt("empty recall")
        assert "RECALL(" not in events("provider")[-1]["system"]
        pi.prompt("/synthetic")
        assert "RECALL(" not in events("provider")[-1]["system"]
        for text in ("provider failure", "truncated", "thinking only"):
            pi.prompt(text)
        pi.call("prompt", message="cancel me")
        wait_for_request("cancel me")
        pi.call("abort")
        pi.settled(aborted=True)
        assert [row["record"]["user"] for row in events("record")] == ["read a fixture", "empty recall"]
        pi.call("prompt", message="first queued")
        wait_for_request("first queued")
        pi.call("follow_up", message="second queued")
        release.touch()
        pi.settled()
        assert [(row["provider"], "RECALL(" + row["provider"] + ")" in row["system"])
                for row in events("provider")[-2:]] == [("first queued", True), ("second queued", True)]
        assert [row["record"]["user"] for row in events("record")] == [
            "read a fixture", "empty recall", "first queued", "second queued",
        ]
        assert "RECALL(first queued)" not in events("provider")[-1]["system"]
        assert "not user input" not in [row["query"] for row in events("query")]
        pi.prompt("/skill:fixture-skill prompt arguments")
        assert "Synthetic skill body" in events("provider")[-1]["provider"]
        assert events("query")[-1]["query"] == "/skill:fixture-skill prompt arguments"
        assert events("record")[-1]["record"]["user"] == "/skill:fixture-skill prompt arguments"
        pi.call("set_auto_retry", enabled=True)
        pi.prompt("retry me")
        assert [row["provider"] for row in events("provider")[-2:]] == ["retry me"] * 2
        assert sum(row["query"] == "retry me" for row in events("query")) == 1
        retry_writes = [row["record"] for row in events("record") if row["record"]["user"] == "retry me"]
        assert [row["assistant"] for row in retry_writes] == ["hello\nfinished"]
        assert "RECALL(" not in file.read_text()

    reply.unlink()
    with rpc("fixture-bank", TERN_BOT_REPLY_FILE=str(reply)) as pi:
        before = len(events("record"))
        pi.prompt("provider failure")
        assert json.loads(reply.read_text()) == {"error": "fixture failure"}
        assert len(events("record")) == before

    with rpc("not-configured") as pi:
        pi.prompt("factory returned null")
    shared.unlink()  # A disabled launch must not try to import the shared dependency.
    with rpc("") as pi:
        pi.prompt("blank bank")
    assert [row["provider"] for row in events("provider")[-2:]] == ["factory returned null", "blank bank"]
    assert all("RECALL(" not in row["system"] for row in events("provider")[-2:])
    print(f"Pi {version}: offline RPC memory, dispatch, cancel, retry, queue, skill, and resume passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="pi-memory-") as directory:
        main(Path(directory))
