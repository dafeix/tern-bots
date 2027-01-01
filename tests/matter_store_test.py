#!/usr/bin/env python3
"""Tests for lib/matter_store.py and botctl.sh matter CLI in an isolated temp HOME."""

import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FIXTURE = ROOT / "tests" / "fixtures" / "matters_fixture.json"
MATTER_STORE_PY = ROOT / "lib" / "matter_store.py"
JOB_STORE_PY = ROOT / "lib" / "job_store.py"
BOTCTL = ROOT / "botctl.sh"


def _load_mod(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ms = _load_mod("matter_store_under_test", MATTER_STORE_PY)
js = _load_mod("job_store_under_test", JOB_STORE_PY)


def _setup_isolated_home(tmp_path: Path, fixture: dict):
    home = tmp_path / "home"
    jobs_dir = home / "bots" / ".jobs"
    matters_dir = jobs_dir / "matters"
    matters_dir.mkdir(parents=True, mode=0o700)
    os.chmod(home, 0o700)
    os.chmod(home / "bots", 0o700)
    os.chmod(jobs_dir, 0o700)
    os.chmod(matters_dir, 0o700)
    for job in fixture["jobs"]:
        jpath = jobs_dir / f"{job['job_id']}.json"
        jpath.write_text(json.dumps(job, ensure_ascii=False), encoding="utf-8")
        os.chmod(jpath, 0o600)
    for matter in fixture["matters"]:
        mpath = matters_dir / f"{matter['id']}.json"
        mpath.write_text(json.dumps(matter, ensure_ascii=False), encoding="utf-8")
        os.chmod(mpath, 0o600)
    return home, jobs_dir, matters_dir


def _run_cli(home: Path, *args, stdin_text=None):
    env = dict(os.environ, HOME=str(home))
    proc = subprocess.run(
        ["bash", str(BOTCTL), "matter", *args],
        input=stdin_text,
        text=True,
        capture_output=True,
        env=env,
        timeout=15,
    )
    return proc.returncode, json.loads(proc.stdout) if proc.stdout.strip() else None, proc.stderr


class MatterStoreTest(unittest.TestCase):
    def setUp(self):
        self.fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))

    def test_isolated_mode_import(self):
        # Verify python3 -I can run matter_store.py (mirrors window.luau invocation).
        with tempfile.TemporaryDirectory() as td:
            home, _, _ = _setup_isolated_home(Path(td), {"jobs": [], "matters": []})
            env = dict(os.environ, HOME=str(home))
            proc = subprocess.run(
                ["python3", "-I", str(MATTER_STORE_PY), "list"],
                capture_output=True,
                text=True,
                env=env,
                timeout=15,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            data = json.loads(proc.stdout)
            self.assertTrue(data["ok"])
            self.assertEqual(data["matters"], [])

    def test_job_store_ignores_matters_subdir(self):
        with tempfile.TemporaryDirectory() as td:
            home, jobs_dir, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            (matters_dir / "extra.json").write_text("{broken", encoding="utf-8")
            store = js.Store()
            store.root = jobs_dir
            with store.locked() as directory:
                ids = list(store.record_ids(directory))
            self.assertNotIn("matters", ids)
            self.assertIn("job-legacy", ids)
            self.assertIn("job-impl-v1", ids)

    def test_fixture_shared_semantics(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, _ = _setup_isolated_home(Path(td), self.fixture)
            store = ms.MatterStore(home=home)
            res = store.list(include_archived=True)
            by_id = {m["id"]: m for m in res["matters"]}

            # Same-named different-path projects do not mix.
            alpha = by_id["m-alpha"]
            beta = by_id["m-beta"]
            self.assertEqual(alpha["project"], "/synth/alpha/webapp")
            self.assertEqual(beta["project"], "/synth/beta/webapp")
            self.assertNotEqual(alpha["project"], beta["project"])

            # Alpha: v1 blocked -> rework -> v2 pending_verification (2 rounds).
            self.assertEqual(alpha["current_round"], 2)
            self.assertEqual(alpha["current_version"], "v2")
            self.assertEqual(alpha["next_owner"], "飞哥")
            self.assertEqual(alpha["status"], "undetermined")  # ac-2 unauthorized bot signoff downgraded
            self.assertEqual(len(alpha["rounds"]), 2)
            r1_steps = {s["key"]: s for s in alpha["rounds"][0]["steps"]}
            r2_steps = {s["key"]: s for s in alpha["rounds"][1]["steps"]}
            self.assertTrue(r1_steps["job-rev-v1:1"]["superseded"])
            self.assertEqual(r1_steps["job-rev-v1:1"]["superseded_by"], "job-rev-v2:1")
            self.assertEqual(alpha["rounds"][1]["rework_from"], [1])
            self.assertEqual(r1_steps["job-impl-v1:1"]["diff"]["label"], "本次 Diff")
            self.assertEqual(r1_steps["job-impl-v1:1"]["diff"]["ref"], "commit:aaa1111")
            self.assertEqual(r2_steps["job-impl-v2:1"]["diff"]["label"], "项目当前 Diff")

            alpha_crit = {c["id"]: c for c in alpha["criteria_eval"]}
            self.assertEqual(alpha_crit["ac-1"]["status"], "pending_verification")
            self.assertEqual(alpha_crit["ac-1"]["source_kind"], "derived")
            self.assertEqual(alpha_crit["ac-2"]["status"], "undetermined")
            self.assertTrue(alpha_crit["ac-2"]["unauthorized"])
            self.assertEqual(alpha_crit["ac-3"]["status"], "undetermined")
            self.assertTrue(alpha_crit["ac-3"]["unauthorized"])
            self.assertEqual(alpha_crit["ac-4"]["status"], "passed")
            self.assertFalse(alpha_crit["ac-4"]["unauthorized"])

            # Beta: retry replaces ONLY the explicitly failed step, NOT succeeded sibling.
            b_steps = {s["key"]: s for s in beta["rounds"][0]["steps"]}
            self.assertFalse(b_steps["job-beta-batch:1"]["is_replaced_retry"])
            self.assertTrue(b_steps["job-beta-batch:2"]["is_replaced_retry"])
            self.assertEqual(b_steps["job-beta-batch:2"]["replaced_by_retry"], "job-beta-retry:1")
            self.assertEqual(b_steps["job-beta-retry:1"]["replaces_retry"], "job-beta-batch:2")
            self.assertIsNotNone(b_steps["job-beta-bad-retry:1"]["invalid_retry"])
            self.assertIsNone(b_steps["job-beta-bad-retry:1"]["replaces_retry"])
            beta_crit = {c["id"]: c for c in beta["criteria_eval"]}
            self.assertEqual(beta_crit["ac-1"]["status"], "pending_verification")
            self.assertEqual(beta_crit["ac-2"]["status"], "passed")
            self.assertFalse(beta_crit["ac-2"]["unauthorized"])

            # Dependency on m-alpha blocks m-dep-child.
            child = by_id["m-dep-child"]
            self.assertEqual(child["status"], "blocked")
            self.assertTrue(child["dependencies_eval"][0]["blocking"])

            # Duplicate ownership conflict detected deterministically.
            self.assertIn("job-conflict:1", res["conflicts"])
            self.assertEqual(res["conflicts"]["job-conflict:1"], ["m-conflict-a", "m-conflict-b"])
            self.assertTrue(by_id["m-conflict-a"]["has_conflict"])
            self.assertEqual(by_id["m-conflict-a"]["status"], "undetermined")
            self.assertTrue(by_id["m-conflict-b"]["has_conflict"])
            self.assertEqual(by_id["m-conflict-b"]["status"], "undetermined")

            # Read-side fallback: manual criterion ignores persisted task_ref and evaluates by manual_status only.
            manual_ref = by_id["m-manual-ref"]
            mr_crit = {c["id"]: c for c in manual_ref["criteria_eval"]}
            self.assertEqual(mr_crit["ac-control"]["status"], "passed")
            self.assertEqual(mr_crit["ac-control"]["source_kind"], "derived")
            self.assertEqual(mr_crit["ac-manual-no-status"]["status"], "pending")
            self.assertEqual(mr_crit["ac-manual-no-status"]["source_kind"], "none")
            self.assertFalse(mr_crit["ac-manual-no-status"]["unauthorized"])
            self.assertEqual(mr_crit["ac-manual-owner"]["status"], "passed")
            self.assertEqual(mr_crit["ac-manual-owner"]["source_kind"], "manual")
            self.assertFalse(mr_crit["ac-manual-owner"]["unauthorized"])
            self.assertEqual(mr_crit["ac-manual-bot"]["status"], "undetermined")
            self.assertEqual(mr_crit["ac-manual-bot"]["source_kind"], "manual")
            self.assertTrue(mr_crit["ac-manual-bot"]["unauthorized"])
            self.assertEqual(mr_crit["ac-manual-blocked"]["status"], "blocked")
            self.assertEqual(mr_crit["ac-manual-blocked"]["source_kind"], "manual")
            self.assertFalse(mr_crit["ac-manual-blocked"]["unauthorized"])

    def test_same_name_projects_filter_and_cross_project_link_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, _ = _setup_isolated_home(Path(td), self.fixture)
            rc, alpha_list, _ = _run_cli(home, "list", "--project", "/synth/alpha/webapp")
            self.assertEqual(rc, 0)
            alpha_ids = {m["id"] for m in alpha_list["matters"]}
            self.assertIn("m-alpha", alpha_ids)
            self.assertNotIn("m-beta", alpha_ids)
            self.assertNotIn("m-archived", alpha_ids)  # hidden by default

            rc, beta_list, _ = _run_cli(home, "list", "--project", "/synth/beta/webapp")
            self.assertEqual(rc, 0)
            self.assertEqual({m["id"] for m in beta_list["matters"]}, {"m-beta"})

            # Cross-project link rejected.
            rc, err, _ = _run_cli(home, "link", "m-beta", "job-legacy", "1")
            self.assertEqual(rc, 1)
            self.assertIn("跨项目", err["error"])

    def test_duplicate_task_link_rejected_and_job_file_untouched(self):
        with tempfile.TemporaryDirectory() as td:
            home, jobs_dir, _ = _setup_isolated_home(Path(td), self.fixture)
            job_path = jobs_dir / "job-impl-v1.json"
            before_bytes = job_path.read_bytes()

            rc, err, _ = _run_cli(home, "link", "m-dep-child", "job-impl-v1", "1")
            self.assertEqual(rc, 1)
            self.assertIn("m-alpha", err["error"])
            self.assertIn("不能重复加入", err["error"])

            # Original job file must be byte-for-byte untouched.
            self.assertEqual(job_path.read_bytes(), before_bytes)

    def test_corrupt_matter_file_does_not_affect_others_or_jobs(self):
        with tempfile.TemporaryDirectory() as td:
            home, jobs_dir, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            (matters_dir / "bad-matter.json").write_text("{not-json", encoding="utf-8")
            (matters_dir / "bad-ver.json").write_text(
                json.dumps({"version": 99, "id": "bad-ver", "title": "x", "project": "/a", "created_at": 1, "updated_at": 1}),
                encoding="utf-8",
            )
            rc, data, _ = _run_cli(home, "list")
            self.assertEqual(rc, 0)
            by_id = {m["id"]: m for m in data["matters"]}
            self.assertEqual(data["corrupt_count"], 2)
            self.assertTrue(by_id["bad-matter"]["corrupt"])
            self.assertEqual(by_id["bad-matter"]["status"], "undetermined")
            self.assertTrue(by_id["bad-ver"]["corrupt"])
            self.assertEqual(by_id["m-alpha"]["current_round"], 2)
            # Original job status CLI still works.
            env = dict(os.environ, HOME=str(home))
            proc = subprocess.run(
                ["bash", str(BOTCTL), "status", "job-legacy"],
                capture_output=True, text=True, env=env, timeout=15,
            )
            self.assertEqual(proc.returncode, 0)
            self.assertEqual(json.loads(proc.stdout)["job_id"], "job-legacy")

    def test_create_link_unlink_archive_restore_and_limits(self):
        with tempfile.TemporaryDirectory() as td:
            home, jobs_dir, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            rc, created, _ = _run_cli(
                home, "create",
                "--id", "m-new",
                "--title", "新事项",
                "--project", "/synth/alpha/webapp",
                "--owner", "铁柱",
                "--goal", "完成 P1 验收",
                "--non-goal", "不做模板",
                "--criterion", "通过测试:verify",
                "--task", "job-legacy:1",
            )
            self.assertEqual(rc, 0, created)
            self.assertEqual(created["matter"]["version"], 1)
            self.assertEqual((matters_dir / "m-new.json").stat().st_mode & 0o777, 0o600)
            # Confirm no reply body copied into matter file.
            raw_text = (matters_dir / "m-new.json").read_text(encoding="utf-8")
            self.assertNotIn("旧任务纯文本回复", raw_text)

            # Archive hides from default list, keeps file, restore brings it back.
            rc, arch, _ = _run_cli(home, "archive", "m-new")
            self.assertEqual(rc, 0)
            self.assertTrue(arch["matter"]["archived"])
            self.assertTrue((matters_dir / "m-new.json").is_file())
            rc, def_list, _ = _run_cli(home, "list")
            self.assertNotIn("m-new", {m["id"] for m in def_list["matters"]})
            rc, all_list, _ = _run_cli(home, "list", "--include-archived")
            self.assertIn("m-new", {m["id"] for m in all_list["matters"]})
            # Linking a task owned by an archived matter is still rejected!
            rc, dup_err, _ = _run_cli(home, "link", "m-dep-child", "job-legacy", "1")
            self.assertEqual(rc, 1)
            self.assertIn("m-new", dup_err["error"])

            rc, rest, _ = _run_cli(home, "restore", "m-new")
            self.assertEqual(rc, 0)
            self.assertFalse(rest["matter"]["archived"])

            # Unlink releases task so another matter can link it.
            rc, unl, _ = _run_cli(home, "unlink", "m-new", "job-legacy", "1")
            self.assertEqual(rc, 0)
            self.assertTrue(unl["removed"])
            rc, relink, _ = _run_cli(home, "link", "m-dep-child", "job-legacy", "1")
            self.assertEqual(rc, 0, relink)

            # Unauthorized bot role cannot sign off manual business acceptance.
            rc, auth_err, _ = _run_cli(
                home, "criterion", "m-new", "ac-manual",
                "--text", "业务验收", "--kind", "manual",
                "--status", "passed", "--by", "铁柱", "--role", "implement",
            )
            self.assertEqual(rc, 1)
            self.assertIn("未授权角色", auth_err["error"])

            # Owner annotation succeeds with explicit source.
            rc, ok_c, _ = _run_cli(
                home, "criterion", "m-new", "ac-manual",
                "--text", "业务验收", "--kind", "manual",
                "--status", "passed", "--by", "飞哥", "--role", "owner", "--note", "已确认",
            )
            self.assertEqual(rc, 0, ok_c)

    def test_total_matter_limit_enforced(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, matters_dir = _setup_isolated_home(Path(td), {"jobs": [], "matters": []})
            orig = ms.MAX_MATTERS
            try:
                ms.MAX_MATTERS = 2
                store = ms.MatterStore(home=home)
                store.create({"id": "m1", "title": "1", "project": "/p"})
                store.create({"id": "m2", "title": "2", "project": "/p"})
                with self.assertRaises(ms.MatterError):
                    store.create({"id": "m3", "title": "3", "project": "/p"})
            finally:
                ms.MAX_MATTERS = orig

    def test_update_criterion_rejects_kind_change_and_bot_bypass(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            mpath = matters_dir / "m-alpha.json"
            before_bytes = mpath.read_bytes()

            # Repro B1: changing existing manual criterion's kind to review via CLI must fail.
            rc, err, _ = _run_cli(
                home, "criterion", "m-alpha", "ac-2",
                "--kind", "review", "--status", "passed", "--by", "铁柱", "--role", "implement",
            )
            self.assertEqual(rc, 1, err)
            self.assertIn("kind", err["error"])
            self.assertEqual(mpath.read_bytes(), before_bytes)

            store = ms.MatterStore(home=home)
            # Changing kind in either direction or clearing it must fail.
            for patch in (
                {"id": "ac-2", "kind": "review"},
                {"id": "ac-2", "kind": None},
                {"id": "ac-1", "kind": "manual"},
            ):
                with self.assertRaisesRegex(ms.MatterError, "kind"):
                    store.update_criterion("m-alpha", patch)
            self.assertEqual(mpath.read_bytes(), before_bytes)

            # Same kind ("manual") with bot role is still rejected.
            with self.assertRaisesRegex(ms.MatterError, "未授权角色"):
                store.update_criterion(
                    "m-alpha",
                    {
                        "id": "ac-2",
                        "kind": "manual",
                        "manual_status": "passed",
                        "source": {"kind": "manual", "by": "铁柱", "role": "implement"},
                    },
                )
            self.assertEqual(mpath.read_bytes(), before_bytes)

            # Defense-in-depth: even if caller passes a rewritten kind="review" with existing_kind="manual",
            # auth check must still reject bot roles.
            bot_rewritten = {
                "id": "ac-2",
                "text": "业务验收",
                "kind": "review",
                "manual_status": "passed",
                "source": {"kind": "manual", "by": "铁柱", "role": "implement"},
            }
            ok, auth_err = ms._check_criterion_auth(bot_rewritten, enforce_write=False, existing_kind="manual")
            self.assertFalse(ok)
            self.assertIn("未授权角色", auth_err)
            with self.assertRaisesRegex(ms.MatterError, "未授权角色"):
                ms._validate_criterion(bot_rewritten, 1, enforce_auth=True, existing_kind="manual")

            # Same kind ("manual") with owner role still succeeds.
            res = store.update_criterion(
                "m-alpha",
                {
                    "id": "ac-2",
                    "kind": "manual",
                    "manual_status": "passed",
                    "source": {"kind": "manual", "by": "飞哥", "role": "owner"},
                },
            )
            self.assertTrue(res["ok"])
            ac2 = next(c for c in res["matter"]["criteria"] if c["id"] == "ac-2")
            self.assertEqual(ac2["kind"], "manual")
            self.assertEqual(ac2["manual_status"], "passed")

    def test_create_case_insensitive_collision_rejected_and_preserves_old(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            mpath = matters_dir / "m-alpha.json"
            before_bytes = mpath.read_bytes()
            before_entries = sorted(os.listdir(matters_dir))

            # Repro B2: creating M-Alpha when m-alpha.json exists must fail without touching old file.
            rc, err, _ = _run_cli(
                home, "create",
                "--id", "M-Alpha",
                "--title", "大小写冲突",
                "--project", "/synth/alpha/webapp",
            )
            self.assertEqual(rc, 1, err)
            self.assertIn("事项已存在", err["error"])
            self.assertEqual(mpath.read_bytes(), before_bytes)
            self.assertEqual(sorted(os.listdir(matters_dir)), before_entries)

            store = ms.MatterStore(home=home)
            with self.assertRaisesRegex(ms.MatterError, "事项已存在"):
                store.create({"id": "M-ALPHA", "title": "冲突2", "project": "/synth/alpha/webapp"})
            self.assertEqual(mpath.read_bytes(), before_bytes)
            self.assertEqual(sorted(os.listdir(matters_dir)), before_entries)

            # Corrupt existing file must also block case-variant create.
            bad_path = matters_dir / "bad-case.json"
            bad_bytes = b"{broken"
            bad_path.write_bytes(bad_bytes)
            with self.assertRaisesRegex(ms.MatterError, "事项已存在"):
                store.create({"id": "Bad-Case", "title": "冲突损坏文件", "project": "/synth/alpha/webapp"})
            self.assertEqual(bad_path.read_bytes(), bad_bytes)

            # Other write entries require exact id match and must not overwrite m-alpha.json.
            for action in (
                lambda: store.link("M-Alpha", "job-legacy", 1),
                lambda: store.unlink("M-Alpha", "job-impl-v1", 1),
                lambda: store.set_archived("M-Alpha", True),
                lambda: store.update_criterion("M-Alpha", {"id": "ac-new", "text": "x"}),
                lambda: store.update_dependency("M-Alpha", {"id": "d-new", "kind": "external"}),
            ):
                with self.assertRaisesRegex(ms.MatterError, "找不到事项"):
                    action()
            self.assertEqual(mpath.read_bytes(), before_bytes)

    def test_manual_criterion_rejects_task_ref_on_create_and_update(self):
        with tempfile.TemporaryDirectory() as td:
            home, _, matters_dir = _setup_isolated_home(Path(td), self.fixture)
            store = ms.MatterStore(home=home)
            tref = {"job_id": "job-manual-pass", "index": 1, "version": "v1"}

            # Direct validator rejects kind=manual (or existing_kind=manual) with task_ref on write.
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                ms._validate_criterion(
                    {"id": "ac-bad", "text": "人工验收", "kind": "manual", "task_ref": tref},
                    1,
                    enforce_auth=True,
                )
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                ms._validate_criterion(
                    {"id": "ac-bad", "text": "人工验收", "kind": "review", "task_ref": tref},
                    1,
                    enforce_auth=True,
                    existing_kind="manual",
                )

            # Create path rejects kind=manual with task_ref (store and CLI stdin).
            bad_create = {
                "id": "m-manual-bad",
                "title": "拒绝 manual 绑定 task_ref",
                "project": "/synth/gamma/webapp",
                "criteria": [
                    {"id": "ac-1", "text": "业务验收", "kind": "manual", "task_ref": tref},
                ],
            }
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                store.create(bad_create)
            self.assertFalse((matters_dir / "m-manual-bad.json").exists())

            rc, err, _ = _run_cli(home, "create", "--json", "-", stdin_text=json.dumps(bad_create, ensure_ascii=False))
            self.assertEqual(rc, 1, err)
            self.assertIn("task_ref", err["error"])
            self.assertFalse((matters_dir / "m-manual-bad.json").exists())

            # Update path rejects adding a new kind=manual criterion with task_ref.
            mpath = matters_dir / "m-alpha.json"
            before_bytes = mpath.read_bytes()
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                store.update_criterion(
                    "m-alpha",
                    {"id": "ac-new-manual", "text": "新增人工验收", "kind": "manual", "task_ref": tref},
                )
            self.assertEqual(mpath.read_bytes(), before_bytes)

            # Update path rejects patching task_ref onto an existing kind=manual criterion (store and CLI).
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                store.update_criterion(
                    "m-alpha",
                    {"id": "ac-2", "task_ref": {"job_id": "job-rev-v2", "index": 1, "version": "v2"}},
                )
            self.assertEqual(mpath.read_bytes(), before_bytes)

            rc, err, _ = _run_cli(home, "criterion", "m-alpha", "ac-2", "--task", "job-rev-v2:1")
            self.assertEqual(rc, 1, err)
            self.assertIn("task_ref", err["error"])
            self.assertEqual(mpath.read_bytes(), before_bytes)

            # Clearing a stray persisted task_ref from a manual criterion is allowed.
            mr_path = matters_dir / "m-manual-ref.json"
            mr_before = mr_path.read_bytes()
            with self.assertRaisesRegex(ms.MatterError, "task_ref"):
                store.update_criterion("m-manual-ref", {"id": "ac-manual-owner", "text": "未清 task_ref"})
            self.assertEqual(mr_path.read_bytes(), mr_before)
            cleared = store.update_criterion("m-manual-ref", {"id": "ac-manual-no-status", "task_ref": None})
            self.assertTrue(cleared["ok"])
            ac_ns = next(c for c in cleared["matter"]["criteria"] if c["id"] == "ac-manual-no-status")
            self.assertNotIn("task_ref", ac_ns)


if __name__ == "__main__":
    unittest.main()
