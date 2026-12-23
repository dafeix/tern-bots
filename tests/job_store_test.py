#!/usr/bin/env python3
"""Focused store + CLI checks. All job data and the only `tern` are fixtures."""

import concurrent.futures
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "lib" / "job_store.py"
CLI = ROOT / "botctl.sh"
sys.dont_write_bytecode = True
sys.path.insert(0, str(HELPER.parent))
import job_store


class JobStoreTest(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name).resolve()
        self.directory = self.home / "bots" / ".jobs"
        self.directory.mkdir(parents=True)
        bin_path = self.home / "bin"
        bin_path.mkdir()
        self.tern_log = self.home / "fake-tern.log"
        fake = bin_path / "tern"
        fake.write_text('''#!/bin/bash
set -eu
[[ $1 == open ]]
cat "$2" >> "$TEST_TERN_LOG"
cp "$2" "${2%/*}/result.json"
''')
        fake.chmod(0o700)
        self.env = dict(os.environ, HOME=str(self.home), TEST_TERN_LOG=str(self.tern_log),
                        PATH=str(bin_path) + os.pathsep + os.environ["PATH"])
        self.env.pop("TERN_PANE", None)

    def call(self, args, value=None, *, text=None):
        result = subprocess.run(args, input=json.dumps(value) if text is None else text, text=True,
                                capture_output=True, env=self.env, timeout=10)
        self.assertEqual(result.stderr, "")
        return result.returncode, json.loads(result.stdout)

    def helper(self, action, value=None, **kwargs):
        return self.call([sys.executable, "-B", str(HELPER), action], value, **kwargs)

    def cli(self, *args, **kwargs):
        return self.call([str(CLI), *args], **kwargs)

    def expect(self, result, code=0):
        rc, value = result
        self.assertEqual(rc, code, value)
        if code == 1:
            self.assertEqual(set(value), {"error"})
        return value

    def job(self, jid="fixture", count=1, **kwargs):
        return dict(job_id=jid, token="fixture-write-token", window="first", session=17, dispatcher="caller",
                    created_at=100, tasks=[dict(bot=f"样例 {i}", agent="pi", cwd=str(self.home),
                                               output_file=str(self.directory / f"{jid}-{i}-样例 {i}.md"),
                                               done=False, state="queued") for i in range(1, count + 1)], **kwargs)

    def path(self, jid, suffix=".json"):
        return self.directory / (jid + suffix)

    def create(self, jid="fixture", count=1):
        job = self.job(jid, count)
        return self.expect(self.helper("create", job))

    def change(self, op, job, index=1, **patch):
        return self.helper(op, dict(job_id=job["job_id"], token=job["token"], index=index, patch=patch))

    def test_create_validation_and_leftovers(self):
        job = self.job()
        for invalid in ("[]", "{} {}", '{"x":1,"x":2}', '{"x":1e1000}', '{"x":NaN}', ""):
            with self.subTest(invalid=invalid):
                self.expect(self.helper("create", text=invalid), 1)
        for name in ("fixture.done", "FiXtUrE.keep-panes", "fixture.json.tmp",
                     "fixture-9-old.md", "fixture-pi-3.json", "fixture.json"):
            with self.subTest(name=name):
                path = self.directory / name
                path.symlink_to(self.home / "absent")
                self.expect(self.helper("create", job), 1)
                self.assertTrue(path.is_symlink())
                path.unlink()
        self.expect(self.helper("create", self.job("../escape")), 1)
        self.expect(self.helper("create", self.job("fixture-pi-3")), 1)
        job["tasks"][0]["output_file"] = str(self.home / "lookalike.md")
        self.expect(self.helper("create", job), 1)
        job = self.job()
        job["tasks"][0].update(model="m", fallback_model="f", metadata={"option": True})
        saved = self.expect(self.helper("create", job))
        self.assertFalse(saved["done"])
        self.assertGreater(saved["updated_at"], 100)
        self.assertEqual(saved["tasks"][0]["metadata"], {"option": True})
        self.assertEqual(saved["tasks"][0]["fallback_model"], "f")
        record = self.path("fixture")
        before = record.read_bytes()
        self.assertEqual(stat.S_IMODE(record.stat().st_mode), 0o600)
        self.expect(self.helper("create", job), 1)
        self.assertEqual(before, record.read_bytes())
        self.assertFalse(self.path("fixture", ".done").exists())

    def test_pane_token_terminal_and_marker_repair(self):
        job = self.create()
        self.expect(self.change("update", job, pane=32, state="working"), 1)
        self.expect(self.change("launch", job, 0, pane=32), 1)
        self.expect(self.change("launch", job, True, pane=32), 1)
        self.expect(self.change("launch", dict(job, token="not-the-token"), pane=32), 1)
        self.expect(self.change("launch", job, pane=32, output_file="/etc/passwd"), 1)
        self.expect(self.change("launch", job, pane=32, reply_file="/etc/passwd"), 1)
        launched = self.expect(self.change("launch", job, 1.0, pane=32.0, actual_model="chosen"))
        self.assertEqual(launched["tasks"][0]["state"], "working")
        self.assertEqual(self.expect(self.change("launch", job, pane=32)), launched)
        self.expect(self.change("launch", job, pane=33), 1)
        for patch in ({"state": "succeeded"}, {"pane": 21}, {"pane": 32, "state": "queued"}):
            self.expect(self.change("update", job, **patch), 1)
        waiting = self.expect(self.change("update", job, pane=32, state="waiting_input", done=True, can_retry=True))
        self.assertFalse(waiting["tasks"][0]["done"])
        self.assertFalse(waiting["tasks"][0]["can_retry"])
        self.assertEqual(self.expect(self.cli("status", "fixture"))["state"], "waiting_input")
        self.expect(self.change("update", job, pane=32, state="working"))
        terminal = self.expect(self.change("update", job, pane=32, state="succeeded", reply="result"))
        marker = self.path("fixture", ".done")
        self.assertEqual(marker.read_text(), str(terminal["updated_at"]))
        marker.unlink()
        self.assertEqual(self.expect(self.cli("wait", "fixture", "1"))["state"], "succeeded")
        self.assertFalse(marker.exists())  # CLI reads do not need a marker and don't repair it.
        unchanged = self.expect(self.change("update", job, pane=32, state="failed", can_retry=True, reply="late"))
        self.assertEqual(unchanged, terminal)
        self.assertTrue(marker.exists())
        self.expect(self.change("update", job, pane=33, reply="wrong pane"), 1)

    def test_parallel_create_and_finish(self):
        job = self.job(count=8)
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            contenders = list(pool.map(lambda _: self.helper("create", job), range(8)))
            self.assertEqual(sorted(code for code, _ in contenders), [0] + [1] * 7)
            for i in range(1, 9):
                self.expect(self.change("launch", job, i, pane=100 + i))
            self.assertFalse(self.path("fixture", ".done").exists())
            results = pool.map(lambda i: self.change("update", job, i, pane=100 + i, state="succeeded", reply=str(i)),
                               range(1, 9))
            for result in results:
                self.expect(result)
        persisted = json.loads(self.path("fixture").read_text())
        self.assertEqual([task["reply"] for task in persisted["tasks"]], list(map(str, range(1, 9))))
        self.assertTrue(persisted["done"])
        self.assertTrue(self.path("fixture", ".done").exists())
        self.assertFalse(list(self.directory.glob(".job-write-*")))

    def test_replace_failure_and_marker_failure(self):
        job = self.create()
        self.expect(self.change("launch", job, pane=91))
        record = self.path("fixture")
        before = record.read_bytes()
        request = dict(job_id="fixture", token=job["token"], index=1, patch={"pane": 91, "state": "succeeded"})
        with mock.patch.dict(os.environ, {"HOME": str(self.home)}):
            with mock.patch.object(job_store.os, "replace", side_effect=OSError("synthetic disk failure")):
                with self.assertRaises(OSError):
                    job_store.Store().mutate("update", request)
        self.assertEqual(record.read_bytes(), before)
        self.assertFalse(list(self.directory.glob(".job-write-*")))
        marker = self.path("fixture", ".done")
        marker.mkdir()
        failed_marker = self.expect(self.helper("update", request), 1)
        self.assertIn("终态已保存", failed_marker["error"])
        self.assertEqual(self.expect(self.cli("wait", "fixture", "1"))["state"], "succeeded")
        marker.rmdir()
        self.expect(self.helper("update", request))
        self.assertTrue(marker.is_file())

    def test_unconfirmed_launch_is_not_retryable_even_in_old_records(self):
        job = self.create()
        saved = self.expect(self.change("launch", job, state="failed", can_retry=True, error="registration failed"))
        self.assertEqual(saved["tasks"][0]["state"], "lost")
        self.assertFalse(saved["tasks"][0]["can_retry"])
        saved["tasks"][0].update(state="failed", can_retry=True)
        raw = json.dumps(saved)
        self.path("fixture").write_text(raw)
        view = self.expect(self.cli("status", "fixture"))
        self.assertEqual(view["state"], "lost")
        self.assertFalse(view["tasks"][0].get("can_retry"))
        self.expect(self.helper("create", self.job("retry", retry_of={"job_id": "fixture", "index": 1})), 1)
        self.assertEqual(self.path("fixture").read_text(), raw)

    def test_retry_one_per_failed_item(self):
        original = self.create(count=4)
        self.expect(self.change("launch", original, 1, state="failed", not_started=True, can_retry=True, error="start failed"))
        self.expect(self.change("launch", original, 2, state="failed", can_retry=1))
        self.expect(self.change("launch", original, 3, state="timeout", can_retry=True))
        self.expect(self.change("launch", original, 4, pane=44, state="succeeded", can_retry=True))
        for i in (0, 2, 3, 4, 5):
            candidate = self.job(f"retry-{i}", retry_of={"job_id": "fixture", "index": i})
            self.expect(self.helper("create", candidate), 1)
        candidate = self.job("retry-invalid", retry_of={"job_id": "fixture", "index": 1})
        for key, value in (("cwd", "/another"), ("bot", "another"), ("dispatcher", "another"), ("batch", True)):
            bad = json.loads(json.dumps(candidate))
            if key == "batch":
                bad["tasks"].append(bad["tasks"][0].copy())
            else:
                (bad if key == "dispatcher" else bad["tasks"][0])[key] = value
            self.expect(self.helper("create", bad), 1)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda n: self.helper("create", self.job(f"retry-race-{n}",
                                    retry_of={"job_id": "fixture", "index": 1})), range(2)))
        self.assertEqual(sorted(code for code, _ in results), [0, 1])
        self.assertEqual(len(list(self.directory.glob("retry-race-*.json"))), 1)

    def test_window_recovery_is_nonmutating(self):
        working = self.create("working", count=2)
        self.expect(self.change("launch", working, 1, pane=25, state="waiting_input"))
        completed = self.create("completed")
        self.expect(self.change("launch", completed, pane=26, state="succeeded"))
        self.expect(self.helper("create", dict(self.job("other"), window="second")))
        self.expect(self.helper("create", dict(self.job("default"), window="")))
        default = self.expect(self.helper("recover", {"window": ""}))
        self.assertEqual([j["job_id"] for j in default["jobs"]], ["default"])
        self.expect(self.helper("recover", {}), 1)
        self.path("legacy").write_text(json.dumps({"job_id": "legacy", "tasks": [{"state": "working"}]}))
        self.path("torn").write_text('{"window":"first"')
        self.path("working-pi-1").write_text('{"reply":"not a job"}')
        snapshot = {p.name: p.read_bytes() for p in self.directory.iterdir()}
        view = self.expect(self.helper("recover", {"window": "first"}))
        self.assertEqual([j["job_id"] for j in view["jobs"]], ["working"])
        self.assertEqual(view["jobs"][0]["token"], working["token"])
        self.assertEqual([t["state"] for t in view["jobs"][0]["tasks"]], ["waiting_input", "queued"])
        self.assertEqual({p.name: p.read_bytes() for p in self.directory.iterdir()}, snapshot)
        self.assertEqual(len(self.expect(self.helper("recover", {"window": "second"}))["jobs"]), 1)

    def test_legacy_status_wait_and_stale_markers(self):
        for task, expected, code in (
            ({"state": "idle", "done": True}, "succeeded", 0),
            ({"done": True, "error": "startup"}, "failed", 3),
            ({"state": "timeout", "done": True}, "timeout", 3),
            ({"state": "closed", "done": True}, "lost", 3),
        ):
            with self.subTest(task=task):
                self.path("old").write_text(json.dumps(dict(job_id="old", tasks=[task])))
                self.assertEqual(self.expect(self.cli("status", "old"))["state"], expected)
                self.assertEqual(self.expect(self.cli("wait", "old", "0001"), code)["state"], expected)
        self.path("old").write_text(json.dumps(dict(job_id="old", done=True, tasks=[{"state": "working", "done": False}])))
        self.path("old", ".done").write_text("old marker")
        before = self.path("old").read_bytes()
        view = self.expect(self.cli("wait", "old", "1"), 124)
        self.assertEqual(view["state"], "working")
        self.assertFalse(view["done"])
        self.assertTrue(view["wait_timed_out"])
        self.assertTrue(view["keep_panes_requested"])
        self.assertEqual(before, self.path("old").read_bytes())
        self.assertTrue(self.path("old", ".keep-panes").exists())
        self.assertFalse(self.tern_log.exists())

    def test_wait_observes_late_completion_without_dispatch(self):
        job = self.create()
        self.expect(self.change("launch", job, pane=12))
        with subprocess.Popen([str(CLI), "wait", "fixture", "5"], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, env=self.env) as caller:
            self.expect(self.change("update", job, pane=12, state="timeout", error="task deadline"))
            self.expect(self.change("update", job, pane=12, state="succeeded", reply="late reply"))
            stdout, stderr = caller.communicate(timeout=8)
        self.assertEqual(stderr, "")
        view = self.expect((caller.returncode, json.loads(stdout)), 3)
        self.assertEqual(view["state"], "timeout")
        self.assertNotIn("wait_timed_out", view)
        self.assertNotIn("reply", view["tasks"][0])
        self.assertFalse(self.path("fixture", ".keep-panes").exists())
        self.assertFalse(self.tern_log.exists())

    def test_cli_errors_and_symlinked_keep_marker(self):
        self.assertEqual(self.expect(self.cli("wait", "missing", "3600"), 1)["error"], "找不到任务")
        self.path("broken").write_text("{")
        self.assertNotEqual(self.expect(self.cli("status", "broken"), 1)["error"], "找不到任务")
        self.expect(self.cli("status", "../escape"), 1)
        for timeout in ("0", "3601", "08x", "9" * 100):
            self.expect(self.cli("wait", "missing", timeout), 1)
        self.create()
        outside = self.home / "untouched"
        outside.write_text("unmodified")
        self.path("fixture", ".keep-panes").symlink_to(outside)
        self.path("symlink").symlink_to(outside)
        self.expect(self.cli("status", "symlink"), 1)
        self.assertFalse(self.expect(self.cli("wait", "fixture", "1"), 124)["keep_panes_requested"])
        self.assertEqual(outside.read_text(), "unmodified")

    def test_missing_and_symlinked_store_roots(self):
        self.directory.rmdir()
        self.assertEqual(self.expect(self.helper("recover", {"window": "first"})), {"jobs": []})
        self.expect(self.cli("status", "missing"), 1)
        self.assertFalse(self.directory.exists())
        target = self.home / "outside"
        target.mkdir()
        self.directory.symlink_to(target, target_is_directory=True)
        self.expect(self.helper("create", self.job()), 1)
        self.expect(self.helper("recover", {"window": "first"}), 1)
        self.assertFalse(list(target.iterdir()))
        self.directory.unlink()
        self.create()
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o700)

    def test_sensitive_reply_is_redacted_before_persistence(self):
        job = self.job(prompt="private instructions", password="unsafe")
        self.expect(self.helper("create", job))
        self.expect(self.change("launch", job, pane=5))
        self.expect(self.change("update", job, pane=5, state="succeeded", reply=(
            'summary\nAuthorization: Bearer fake-secret-123456\n{"api_key": "example-value"}\n'
            '-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\nend of summary')))
        raw = self.path('fixture').read_text()
        for word in ('fake-secret', 'example-value', 'PRIVATE KEY', 'private instructions', 'unsafe'):
            self.assertNotIn(word, raw)
        self.assertIn('end of summary', json.loads(raw)['tasks'][0]['reply'])

    def test_artifact_paths_and_public_redaction(self):
        job = self.job(count=6, password="never-print", prompt="do-not-echo")
        tasks = job["tasks"]
        tasks[0].update(prompt="nested-prompt", credentials={"private": "metadata-secret"},
                        reply="a " + job["token"], reply_file=str(self.path("fixture-pi-1")))
        tasks[1]["read_only"] = True
        self.expect(self.helper("create", job))
        paths = [Path(t["output_file"]) for t in tasks]
        outside = self.home / "private"
        outside.write_text("outside-file-contents")
        paths[0].write_text("public artifact with " + job["token"])
        paths[1].write_text("read-only-should-not-read")
        paths[2].symlink_to(outside)
        os.link(outside, paths[3])
        os.mkfifo(paths[4])
        with paths[5].open("wb") as file:
            file.truncate(job_store.MAX_ARTIFACT + 1)
        view = self.expect(self.cli("status", "fixture"))
        exported = json.dumps(view)
        for secret in (job["token"], "token\"", "never-print", "do-not-echo", "nested-prompt", "metadata-secret",
                       "outside-file-contents", "read-only-should-not-read", "fixture-pi-1"):
            self.assertNotIn(secret, exported)
        self.assertEqual(view["tasks"][0]["artifact"], "public artifact with [已脱敏]")
        self.assertEqual(view["tasks"][0]["reply"], "a [已脱敏]")
        self.assertEqual([task["artifact_exists"] for task in view["tasks"]], [True] + [False] * 5)
        self.path("legacy").write_text(json.dumps(dict(job_id="legacy", tasks=[
            dict(bot="bot", done=True, output_file=str(outside), artifact="cached-private-content")])))
        self.assertNotIn("output_file", self.expect(self.cli("status", "legacy"))["tasks"][0])
        self.assertEqual(outside.read_text(), "outside-file-contents")

    def test_cli_dispatch_uuid_and_model_passthrough(self):
        data = {"tasks": [{"bot": "fake", "prompt": "fixture prompt", "model": "primary", "fallback_model": "secondary"}]}
        first = self.expect(self.cli("dispatch", "--async", value=data))
        second = self.expect(self.cli("dispatch", "--async", value=data))
        self.assertEqual(first["tasks"], data["tasks"])
        self.assertTrue(first["async"])
        self.assertEqual(uuid.UUID(first["job_id"][4:]).version, 4)
        self.assertNotEqual(first["job_id"], second["job_id"])
        explicit = self.expect(self.cli("dispatch", "--async", value=dict(data, job_id="compat-id")))
        self.assertEqual(explicit["job_id"], "compat-id")
        self.expect(self.cli("dispatch", value=dict(data, timeout=3)), 1)
        self.assertEqual(len(self.tern_log.read_text().splitlines()), 3)


if __name__ == "__main__":
    unittest.main()
