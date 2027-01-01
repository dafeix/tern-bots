#!/usr/bin/env python3
"""Local matter store under ~/bots/.jobs/matters/.

Matters group (job_id, index) task references without rewriting job-*.json files
and without copying reply/evidence bodies. Task-to-matter ownership is defined
solely by matter files. Writes use directory-inode locking and atomic replace.

Security boundary note: same-UID file permissions (0600/0700) are hygiene guards,
not OS isolation against other processes under the same UID. Manual business
acceptance annotations record their declared source and reject bot roles, but
cannot cryptographically prove a human UI click without host capability support.
"""

import fcntl
import importlib.util
import json
import math
import os
import re
import sys
import time
import uuid
from contextlib import contextmanager
from pathlib import Path

_SCRIPT_DIR = Path(__file__).resolve().parent


def _load_job_store():
    spec = importlib.util.spec_from_file_location("tern_bots_job_store", _SCRIPT_DIR / "job_store.py")
    if spec is None or spec.loader is None:
        raise RuntimeError("无法加载 lib/job_store.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


js = _load_job_store()

MATTER_SCHEMA_VERSION = 1
MAX_MATTER_BYTES = 256 * 1024
MAX_MATTERS = 500
MAX_MATTER_TASKS = 128
MAX_CRITERIA = 64
MAX_DEPS = 64
MAX_LIST_ITEMS = 32
MAX_TEXT_LEN = 2000
MAX_TITLE_LEN = 160
MAX_ID_LEN = 96

MATTER_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,96}$")
CONTROL_CHARS = re.compile(r"[\x00-\x1f\x7f]")
DEP_KINDS = {"matter", "external"}
DEP_STATUSES = {"open", "resolved"}
CRITERION_KINDS = {"implement", "review", "verify", "manual"}
CRITERION_STATUSES = {"pending", "passed", "blocked", "unverified", "undetermined"}
BOT_ROLES = {"implement", "review", "verify", "coordinate"}

STATUS_LABELS = {
    "open": "进行中",
    "in_progress": "执行中",
    "pending": "待复核/实测",
    "blocked": "阻塞",
    "unverified": "待核实",
    "passed": "通过",
    "undetermined": "未判定",
}

PHASE_ORDER = {
    "implement": 1,
    "review": 2,
    "verify": 3,
    "chat": 4,
}


class MatterError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise MatterError(message)


def nonempty(value):
    return isinstance(value, str) and bool(value.strip()) and "\0" not in value


def clean_text(value, label, limit=MAX_TEXT_LEN, allow_newlines=False):
    require(nonempty(value), f"{label} 须为非空字符串")
    s = value.strip()
    if allow_newlines:
        require(not any(ord(c) < 32 and c not in "\n\t" or ord(c) == 127 for c in s), f"{label} 含非法控制字符")
    else:
        require(CONTROL_CHARS.search(s) is None, f"{label} 含非法控制字符")
    require(len(s) <= limit, f"{label} 超出长度上限（{limit}）")
    return s


def valid_matter_id(value):
    return isinstance(value, str) and MATTER_ID_RE.fullmatch(value) is not None and value not in {".", ".."}


def norm_project(path):
    """Normalize an absolute project path without collapsing basename or resolving symlinks."""
    require(nonempty(path), "project 须为绝对路径")
    s = path.strip()
    require(CONTROL_CHARS.search(s) is None, "project 含非法控制字符")
    require(s.startswith("/"), "project 须为绝对路径")
    parts = s.replace("\\", "/").split("/")
    require(".." not in parts, "project 不能包含 .. 路径段")
    while len(s) > 1 and s.endswith("/"):
        s = s[:-1]
    return s


def task_key(job_id, index):
    return f"{job_id}:{int(index)}"


def _is_clean_ref(val):
    if not nonempty(val):
        return False
    s = val.strip()
    if CONTROL_CHARS.search(s):
        return False
    if s.startswith("[") or "[已脱敏" in s or "[已拦截" in s or "[无效" in s:
        return False
    parts = [p for p in s.replace("\\", "/").split("/") if p]
    if ".." in parts:
        return False
    return True


def diff_attribution(task):
    """Only claim '本次 Diff' when exclusive task-level change version and ref are confirmed."""
    if not isinstance(task, dict) or not nonempty(task.get("cwd")):
        return {
            "scope": "project_current",
            "label": "项目当前 Diff",
            "ref": None,
            "reason": "缺少项目路径",
        }
    ver = task.get("version").strip() if nonempty(task.get("version")) else None
    diff_scope = task.get("diff_scope")
    diff_ref = task.get("diff_ref") if nonempty(task.get("diff_ref")) else task.get("commit")
    if diff_scope == "exclusive" and ver and _is_clean_ref(diff_ref):
        return {
            "scope": "exclusive",
            "label": "本次 Diff",
            "ref": diff_ref.strip()[:240],
            "version": ver,
            "reason": None,
        }
    return {
        "scope": "project_current",
        "label": "项目当前 Diff",
        "ref": None,
        "version": ver,
        "reason": "未绑定任务独占变更版本",
    }


def _validate_task_ref_item(ref, label):
    require(isinstance(ref, dict), f"{label} 须为对象")
    jid = ref.get("job_id")
    idx = ref.get("index")
    require(js.valid_id(jid), f"{label}.job_id 无效")
    require(js.integer(idx, 1), f"{label}.index 须为正整数")
    out = {"job_id": jid, "index": int(idx)}
    ver = ref.get("version")
    if ver is not None:
        out["version"] = clean_text(ver, f"{label}.version", 128)
    return out


def _validate_dependency(dep, idx):
    require(isinstance(dep, dict), f"dependencies[{idx}] 须为对象")
    dep_id = dep.get("id")
    require(isinstance(dep_id, str) and bool(re.fullmatch(r"[A-Za-z0-9_.:-]{1,96}", dep_id)), f"dependencies[{idx}].id 无效")
    kind = dep.get("kind", "matter")
    require(kind in DEP_KINDS, f"dependencies[{idx}].kind 无效")
    status = dep.get("status", "open")
    require(status in DEP_STATUSES, f"dependencies[{idx}].status 无效")
    out = {"id": dep_id, "kind": kind, "status": status}
    if dep.get("label") is not None:
        out["label"] = clean_text(dep["label"], f"dependencies[{idx}].label", 160)
    return out


def _validate_source(src, label):
    require(isinstance(src, dict), f"{label} 须为对象")
    kind = src.get("kind")
    require(kind in {"derived", "manual", "bot"}, f"{label}.kind 无效")
    by = clean_text(src.get("by"), f"{label}.by", 128)
    role = clean_text(src.get("role"), f"{label}.role", 64)
    out = {"kind": kind, "by": by, "role": role}
    if src.get("note") is not None:
        out["note"] = clean_text(src["note"], f"{label}.note", 320, allow_newlines=True)
    at = src.get("at")
    if at is not None:
        require(type(at) in (int, float) and math.isfinite(at) and at > 0, f"{label}.at 无效")
        out["at"] = int(at)
    else:
        out["at"] = int(time.time())
    return out


def _check_criterion_auth(criterion, enforce_write=False, existing_kind=None):
    kind = criterion.get("kind")
    if enforce_write and (kind == "manual" or existing_kind == "manual") and criterion.get("task_ref") is not None:
        raise MatterError("人工验收条目（kind=manual）不能绑定 task_ref，须由人工签字")
    ms = criterion.get("manual_status")
    if ms is None:
        return True, None
    src = criterion.get("source")
    if not isinstance(src, dict) or not nonempty(src.get("by")) or not nonempty(src.get("role")):
        msg = "人工标注缺少来源（by/role）"
        if enforce_write:
            raise MatterError(msg)
        return False, msg
    role_low = src["role"].strip().lower()
    is_bot_role = src.get("kind") == "bot" or role_low in BOT_ROLES
    if (kind == "manual" or existing_kind == "manual") and is_bot_role:
        msg = f"未授权角色不能代签业务验收（{src['by']}/{src['role']}）"
        if enforce_write:
            raise MatterError(msg)
        return False, msg
    return True, None


def _validate_criterion(item, idx, enforce_auth=True, existing_kind=None):
    require(isinstance(item, dict), f"criteria[{idx}] 须为对象")
    cid = item.get("id")
    require(isinstance(cid, str) and bool(re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", cid)), f"criteria[{idx}].id 无效")
    text = clean_text(item.get("text"), f"criteria[{idx}].text", 320)
    kind = item.get("kind", "review")
    require(kind in CRITERION_KINDS, f"criteria[{idx}].kind 无效")
    out = {"id": cid, "text": text, "kind": kind}
    if item.get("version") is not None:
        out["version"] = clean_text(item["version"], f"criteria[{idx}].version", 128)
    if item.get("task_ref") is not None:
        out["task_ref"] = _validate_task_ref_item(item["task_ref"], f"criteria[{idx}].task_ref")
    if item.get("manual_status") is not None:
        ms = item["manual_status"]
        require(ms in CRITERION_STATUSES, f"criteria[{idx}].manual_status 无效")
        out["manual_status"] = ms
    if item.get("source") is not None:
        out["source"] = _validate_source(item["source"], f"criteria[{idx}].source")
    if enforce_auth:
        _check_criterion_auth(out, enforce_write=True, existing_kind=existing_kind)
    return out


def validate_matter_record(raw, expected_id=None):
    """Validate a matter JSON object (read-side). Raises MatterError on corruption."""
    require(isinstance(raw, dict), "事项记录须为 JSON 对象")
    ver = raw.get("version")
    require(type(ver) is int and ver == MATTER_SCHEMA_VERSION, f"不支持的事项 schema version：{ver}")
    mid = raw.get("id")
    require(valid_matter_id(mid), "事项 id 无效")
    if expected_id is not None:
        require(mid == expected_id, f"事项 id（{mid}）与文件名（{expected_id}）不一致")
    title = clean_text(raw.get("title"), "title", MAX_TITLE_LEN)
    project = norm_project(raw.get("project"))
    owner = clean_text(raw["owner"], "owner", 128) if raw.get("owner") is not None else None

    goals = []
    raw_goals = raw.get("goals")
    if raw_goals is not None:
        require(isinstance(raw_goals, list) and len(raw_goals) <= MAX_LIST_ITEMS, "goals 须为数组（最多 32 项）")
        for i, g in enumerate(raw_goals, 1):
            goals.append(clean_text(g, f"goals[{i}]", 320, allow_newlines=True))

    non_goals = []
    raw_ng = raw.get("non_goals")
    if raw_ng is not None:
        require(isinstance(raw_ng, list) and len(raw_ng) <= MAX_LIST_ITEMS, "non_goals 须为数组（最多 32 项）")
        for i, g in enumerate(raw_ng, 1):
            non_goals.append(clean_text(g, f"non_goals[{i}]", 320, allow_newlines=True))

    deps = []
    raw_deps = raw.get("dependencies")
    if raw_deps is not None:
        require(isinstance(raw_deps, list) and len(raw_deps) <= MAX_DEPS, f"dependencies 须为数组（最多 {MAX_DEPS} 项）")
        seen_dep_ids = set()
        for i, d in enumerate(raw_deps, 1):
            clean_d = _validate_dependency(d, i)
            require(clean_d["id"] not in seen_dep_ids, f"dependencies 重复：{clean_d['id']}")
            seen_dep_ids.add(clean_d["id"])
            deps.append(clean_d)

    criteria = []
    raw_crit = raw.get("criteria")
    if raw_crit is not None:
        require(isinstance(raw_crit, list) and len(raw_crit) <= MAX_CRITERIA, f"criteria 须为数组（最多 {MAX_CRITERIA} 项）")
        seen_cids = set()
        for i, c in enumerate(raw_crit, 1):
            clean_c = _validate_criterion(c, i, enforce_auth=False)
            require(clean_c["id"] not in seen_cids, f"criteria 重复：{clean_c['id']}")
            seen_cids.add(clean_c["id"])
            criteria.append(clean_c)

    tasks = []
    raw_tasks = raw.get("tasks")
    if raw_tasks is not None:
        require(isinstance(raw_tasks, list) and len(raw_tasks) <= MAX_MATTER_TASKS, f"tasks 须为数组（最多 {MAX_MATTER_TASKS} 项）")
        seen_tkeys = set()
        for i, t in enumerate(raw_tasks, 1):
            clean_t = _validate_task_ref_item(t, f"tasks[{i}]")
            k = task_key(clean_t["job_id"], clean_t["index"])
            require(k not in seen_tkeys, f"tasks 重复引用：{k}")
            seen_tkeys.add(k)
            tasks.append(clean_t)

    archived = raw.get("archived", False)
    require(isinstance(archived, bool), "archived 须为布尔值")
    archived_at = raw.get("archived_at")
    if archived_at is not None:
        require(type(archived_at) in (int, float) and math.isfinite(archived_at) and archived_at > 0, "archived_at 无效")
        archived_at = int(archived_at)
    created_at = raw.get("created_at")
    updated_at = raw.get("updated_at")
    require(type(created_at) in (int, float) and math.isfinite(created_at) and created_at > 0, "created_at 无效")
    require(type(updated_at) in (int, float) and math.isfinite(updated_at) and updated_at > 0, "updated_at 无效")

    out = {
        "version": MATTER_SCHEMA_VERSION,
        "id": mid,
        "title": title,
        "project": project,
        "goals": goals,
        "non_goals": non_goals,
        "dependencies": deps,
        "criteria": criteria,
        "tasks": tasks,
        "archived": archived,
        "created_at": int(created_at),
        "updated_at": int(updated_at),
    }
    if owner is not None:
        out["owner"] = owner
    if archived_at is not None:
        out["archived_at"] = archived_at
    return out


def _as_int_ts(value):
    if value is None:
        return 0
    try:
        n = int(value)
    except (TypeError, ValueError):
        return 0
    if n > 100000000000:
        n = n // 1000
    return n if n > 0 else 0


def _retry_ref_of(row):
    rref = row.get("retry_of")
    if isinstance(rref, dict) and js.valid_id(rref.get("job_id")) and js.integer(rref.get("index"), 1):
        return {"job_id": rref["job_id"], "index": int(rref["index"])}
    return None


def _extract_safe_evidence(row):
    rcpt = row.get("delivery") if isinstance(row.get("delivery"), dict) else None
    if not rcpt:
        return []
    raw_ev = rcpt.get("evidence")
    if not isinstance(raw_ev, list):
        return []
    out = []
    for item in raw_ev:
        if not isinstance(item, dict):
            continue
        label = item.get("label") if nonempty(item.get("label")) else None
        ref = item.get("ref") if nonempty(item.get("ref")) else None
        path = item.get("path") if nonempty(item.get("path")) else None
        if label or ref or path:
            entry = {"label": (label or ref or path)[:160]}
            if ref:
                entry["ref"] = ref[:240]
            if path:
                entry["path"] = path[:320]
            out.append(entry)
    return out


def _open_blockers_of(row):
    rcpt = row.get("delivery") if isinstance(row.get("delivery"), dict) else None
    if not rcpt or row.get("delivery_error"):
        return []
    blockers = rcpt.get("blockers")
    if not isinstance(blockers, list):
        return []
    out = []
    for b in blockers:
        if not isinstance(b, dict) or not nonempty(b.get("summary")):
            continue
        if b.get("status", "open") != "resolved":
            out.append({
                "id": b.get("id") or "b",
                "severity": b.get("severity") or "medium",
                "summary": b["summary"],
                "file": b.get("file") if nonempty(b.get("file")) else None,
            })
    return out


def _criterion_status_from_delivery(d_status, stale=False):
    if d_status == "review_blocked":
        return "blocked"
    if d_status == "passed":
        return "pending" if stale else "passed"
    if d_status == "pending_verification":
        return "pending_verification"
    if d_status in {"pending_review", "pending_confirm"}:
        return "pending"
    if d_status == "unverified":
        return "unverified"
    if d_status == "not_required":
        return "not_required"
    return "undetermined"


def _compute_conflicts(valid_matters):
    owners = {}
    for m in sorted(valid_matters, key=lambda x: x["id"]):
        for t in m["tasks"]:
            k = task_key(t["job_id"], t["index"])
            owners.setdefault(k, []).append(m["id"])
    conflicts = {k: ids for k, ids in owners.items() if len(ids) > 1}
    task_to_matter = {k: ids[0] for k, ids in owners.items() if len(ids) == 1}
    return task_to_matter, conflicts


def _evaluate_rounds(matter, by_key):
    """Derive rounds and retry replacements from P0 relations inside this matter only."""
    proj = matter["project"]
    resolved_by_key = {}
    ref_ver_by_key = {}
    missing_tasks = []
    mismatch_tasks = []

    for ref in matter["tasks"]:
        k = task_key(ref["job_id"], ref["index"])
        row = by_key.get(k)
        if row is None:
            missing_tasks.append({"key": k, "job_id": ref["job_id"], "index": ref["index"], "version": ref.get("version")})
            continue
        row_cwd = row.get("cwd")
        try:
            row_proj = norm_project(row_cwd) if nonempty(row_cwd) else None
        except MatterError:
            row_proj = None
        if row_proj != proj:
            mismatch_tasks.append({
                "key": k,
                "job_id": ref["job_id"],
                "index": ref["index"],
                "cwd": row_cwd,
                "expected_project": proj,
            })
            continue
        resolved_by_key[k] = row
        if ref.get("version"):
            ref_ver_by_key[k] = ref["version"]

    # Step 1: retry replaces ONLY explicitly failed step inside the same matter.
    replaced_by_retry = {}
    replaces_retry = {}
    invalid_retry = {}
    retry_candidates = {}

    for k, row in resolved_by_key.items():
        rref = _retry_ref_of(row)
        if not rref:
            continue
        pk = task_key(rref["job_id"], rref["index"])
        parent = resolved_by_key.get(pk)
        if parent is None:
            continue
        if parent.get("state") != "failed":
            invalid_retry[k] = f"原任务 {pk} 状态为 {parent.get('state')}，重试只能替代明确失败（failed）的步骤"
            continue
        sort_t = (_as_int_ts(row.get("updated_at") or row.get("started_at")), row["job_id"], int(row["index"]))
        prev = retry_candidates.get(pk)
        if prev is None or sort_t > prev[0]:
            retry_candidates[pk] = (sort_t, k)

    for pk, (_, ck) in retry_candidates.items():
        replaced_by_retry[pk] = ck
        replaces_retry[ck] = pk

    # Step 2: cycle-safe round assignment from P0 rework_of / review_of / verify_of / valid retry_of.
    round_num = {k: 1 for k in resolved_by_key}
    max_iters = len(resolved_by_key) + 1
    for _ in range(max_iters):
        changed = False
        for k, row in resolved_by_key.items():
            cur = round_num[k]
            nxt = cur
            pk = replaces_retry.get(k)
            if pk and pk in round_num and round_num[pk] > nxt:
                nxt = round_num[pk]
            rwk = row.get("rework_of")
            if isinstance(rwk, dict) and row.get("task_type") == "implement":
                sk = task_key(rwk["job_id"], rwk["index"])
                if sk in round_num and round_num[sk] + 1 > nxt:
                    nxt = round_num[sk] + 1
            rev_ref = row.get("review_of")
            if isinstance(rev_ref, dict):
                ik = task_key(rev_ref["job_id"], rev_ref["index"])
                if ik in round_num and round_num[ik] > nxt:
                    nxt = round_num[ik]
            ver_ref = row.get("verify_of")
            if isinstance(ver_ref, dict):
                vk = task_key(ver_ref["job_id"], ver_ref["index"])
                if vk in round_num and round_num[vk] > nxt:
                    nxt = round_num[vk]
            if nxt != cur:
                round_num[k] = nxt
                changed = True
        if not changed:
            break

    # Build normalized steps grouped by round.
    steps_by_key = {}
    grouped = {}
    for k, row in resolved_by_key.items():
        rnum = round_num[k]
        d_status = row.get("delivery_status") or "undetermined"
        is_replaced = k in replaced_by_retry
        is_superseded = row.get("superseded") is True
        rcpt = row.get("delivery") if isinstance(row.get("delivery"), dict) else None
        ver = row.get("version") if nonempty(row.get("version")) else ref_ver_by_key.get(k)
        step = {
            "key": k,
            "job_id": row["job_id"],
            "index": int(row["index"]),
            "round": rnum,
            "bot": row.get("bot") or "未知",
            "task_type": row.get("task_type"),
            "state": row.get("state") or "unknown",
            "delivery_status": d_status,
            "delivery_label": row.get("delivery_label") or d_status,
            "delivery_error": row.get("delivery_error"),
            "version": ver,
            "superseded": is_superseded,
            "superseded_by": row.get("superseded_by"),
            "is_replaced_retry": is_replaced,
            "replaced_by_retry": replaced_by_retry.get(k),
            "replaces_retry": replaces_retry.get(k),
            "invalid_retry": invalid_retry.get(k),
            "active": (not is_replaced) and (not is_superseded),
            "review_of": row.get("review_of"),
            "rework_of": row.get("rework_of"),
            "verify_of": row.get("verify_of"),
            "retry_of": _retry_ref_of(row),
            "output_file": row.get("output_file"),
            "artifact_exists": row.get("artifact_exists") is True,
            "evidence": _extract_safe_evidence(row),
            "open_blockers": _open_blockers_of(row),
            "next_owner": rcpt.get("next_owner") if rcpt and nonempty(rcpt.get("next_owner")) else None,
            "diff": diff_attribution(row),
            "sort_at": _as_int_ts(row.get("updated_at") or row.get("started_at")),
        }
        steps_by_key[k] = step
        grouped.setdefault(rnum, []).append(step)

    rounds = []
    for rnum in sorted(grouped.keys()):
        steps = sorted(
            grouped[rnum],
            key=lambda s: (PHASE_ORDER.get(s.get("task_type"), 5), s["sort_at"], s["job_id"], s["index"]),
        )
        versions = sorted({s["version"] for s in steps if nonempty(s.get("version"))})
        rework_from = set()
        for s in steps:
            rwk = s.get("rework_of")
            if isinstance(rwk, dict):
                sk = task_key(rwk["job_id"], rwk["index"])
                if sk in round_num and round_num[sk] < rnum:
                    rework_from.add(round_num[sk])
        active_nc = [s for s in steps if s["active"] and s.get("task_type") != "chat"]
        if any(s["delivery_status"] == "review_blocked" for s in active_nc):
            r_status = "blocked"
        elif any(s["state"] in {"failed", "timeout", "lost"} for s in active_nc):
            r_status = "failed"
        elif any(s["delivery_error"] or (s["delivery_status"] == "undetermined" and s["state"] in js.TERMINAL) for s in active_nc):
            r_status = "undetermined"
        elif any(s["delivery_status"] == "unverified" for s in active_nc):
            r_status = "unverified"
        elif any(s["delivery_status"] in {"pending_verification", "pending_review", "pending_confirm"} for s in active_nc):
            r_status = "pending"
        elif any(s["state"] in {"queued", "working", "waiting_input"} for s in active_nc):
            r_status = "in_progress"
        elif active_nc and all(s["delivery_status"] == "passed" for s in active_nc):
            r_status = "passed"
        else:
            r_status = "open"
        rounds.append({
            "round": rnum,
            "versions": versions,
            "rework_from": sorted(rework_from),
            "status": r_status,
            "steps": steps,
        })

    return rounds, steps_by_key, replaced_by_retry, missing_tasks, mismatch_tasks


def _follow_retry_chain(key, replaced_by_retry):
    cur = key
    seen = {cur}
    while cur in replaced_by_retry:
        nxt = replaced_by_retry[cur]
        if nxt in seen:
            break
        seen.add(nxt)
        cur = nxt
    return cur


def _evaluate_criteria(matter, steps_by_key, replaced_by_retry):
    out = []
    for c in matter["criteria"]:
        tref = None if c["kind"] == "manual" else c.get("task_ref")
        if tref is not None:
            k = task_key(tref["job_id"], tref["index"])
            k_eff = _follow_retry_chain(k, replaced_by_retry)
            step = steps_by_key.get(k_eff)
            if step is None:
                out.append({
                    "id": c["id"],
                    "text": c["text"],
                    "kind": c["kind"],
                    "status": "undetermined",
                    "source_kind": "derived",
                    "source_label": f"关联任务缺失或跨项目（{tref['job_id']}#{tref['index']}）",
                    "bound_version": c.get("version") or tref.get("version"),
                    "artifact_path": None,
                    "artifact_exists": False,
                    "evidence": [],
                    "stale": False,
                    "unauthorized": False,
                })
                continue
            expected_ver = c.get("version") or tref.get("version")
            ver_mismatch = bool(expected_ver and step.get("version") and step["version"] != expected_ver)
            stale = bool(step["superseded"] or ver_mismatch)
            st = _criterion_status_from_delivery(step["delivery_status"], stale=stale)
            slabel = f"P0 推导（{step['job_id']}#{step['index']}"
            if step.get("version"):
                slabel += f" · {step['version']}"
            if k_eff != k:
                slabel += " · 经重试替代"
            if step["superseded"]:
                slabel += " · 已被新版替代"
            elif ver_mismatch:
                slabel += " · 版本不一致"
            slabel += "）"
            out.append({
                "id": c["id"],
                "text": c["text"],
                "kind": c["kind"],
                "status": st,
                "source_kind": "derived",
                "source_label": slabel,
                "task_key": step["key"],
                "bound_version": step.get("version") or expected_ver,
                "artifact_path": step.get("output_file"),
                "artifact_exists": step.get("artifact_exists") is True,
                "evidence": step.get("evidence") or [],
                "stale": stale,
                "unauthorized": False,
            })
        elif c.get("manual_status") is not None:
            ok, auth_err = _check_criterion_auth(c, enforce_write=False)
            src = c.get("source") if isinstance(c.get("source"), dict) else {}
            if not ok:
                out.append({
                    "id": c["id"],
                    "text": c["text"],
                    "kind": c["kind"],
                    "status": "undetermined",
                    "source_kind": "manual",
                    "source_label": auth_err,
                    "source": src,
                    "bound_version": c.get("version"),
                    "artifact_path": None,
                    "artifact_exists": False,
                    "evidence": [],
                    "stale": False,
                    "unauthorized": True,
                })
            else:
                slabel = f"人工标注：{src['by']}（{src['role']}）"
                if c["kind"] == "manual" and c["manual_status"] == "passed":
                    slabel += " · 未经宿主密码学证明"
                out.append({
                    "id": c["id"],
                    "text": c["text"],
                    "kind": c["kind"],
                    "status": c["manual_status"],
                    "source_kind": "manual",
                    "source_label": slabel,
                    "source": src,
                    "bound_version": c.get("version"),
                    "artifact_path": None,
                    "artifact_exists": False,
                    "evidence": [],
                    "stale": False,
                    "unauthorized": False,
                })
        else:
            out.append({
                "id": c["id"],
                "text": c["text"],
                "kind": c["kind"],
                "status": "pending",
                "source_kind": "none",
                "source_label": "待关联任务或人工标注",
                "bound_version": c.get("version"),
                "artifact_path": None,
                "artifact_exists": False,
                "evidence": [],
                "stale": False,
                "unauthorized": False,
            })
    return out


def _base_status(has_conflict, active_steps, criteria_eval):
    if has_conflict:
        return "undetermined"
    active_nc = [s for s in active_steps if s.get("task_type") != "chat"]
    if any(s["delivery_status"] == "review_blocked" for s in active_nc) or any(c["status"] == "blocked" for c in criteria_eval):
        return "blocked"
    if any(s["state"] == "failed" for s in active_nc):
        return "blocked"
    if any(s["delivery_error"] or (s["delivery_status"] == "undetermined" and s["state"] in js.TERMINAL) for s in active_nc) or any(
        c["status"] == "undetermined" for c in criteria_eval
    ):
        return "undetermined"
    if any(s["delivery_status"] == "unverified" for s in active_nc) or any(c["status"] == "unverified" for c in criteria_eval):
        return "unverified"
    if any(s["delivery_status"] in {"pending_verification", "pending_review", "pending_confirm"} for s in active_nc) or any(
        c["status"] in {"pending", "pending_verification"} for c in criteria_eval
    ):
        return "pending"
    if any(s["state"] in {"queued", "working", "waiting_input"} for s in active_nc):
        return "in_progress"
    if active_nc and all(s["delivery_status"] == "passed" for s in active_nc) and all(
        c["status"] in {"passed", "not_required"} for c in criteria_eval
    ):
        return "passed"
    return "open"


def evaluate_matters(valid_matters, corrupt_entries, by_key):
    """Canonical evaluator shared with lib/matters.luau (same inputs -> same results)."""
    task_to_matter, conflicts = _compute_conflicts(valid_matters)
    evals = {}
    dep_graph = {}

    for m in valid_matters:
        mid = m["id"]
        rounds, steps_by_key, replaced_by_retry, missing_tasks, mismatch_tasks = _evaluate_rounds(m, by_key)
        criteria_eval = _evaluate_criteria(m, steps_by_key, replaced_by_retry)
        conflict_keys = []
        for t in m["tasks"]:
            k = task_key(t["job_id"], t["index"])
            if k in conflicts:
                conflict_keys.append({"key": k, "matters": conflicts[k]})
        has_conflict = len(conflict_keys) > 0
        active_steps = [s for r in rounds for s in r["steps"] if s["active"]]
        b_status = _base_status(has_conflict, active_steps, criteria_eval)
        current_round = rounds[-1]["round"] if rounds else 0
        current_version = None
        if rounds:
            latest_vers = rounds[-1]["versions"]
            if len(latest_vers) == 1:
                current_version = latest_vers[0]
            elif len(latest_vers) > 1:
                current_version = latest_vers[-1]
        dep_graph[mid] = [d["id"] for d in m["dependencies"] if d["kind"] == "matter"]
        evals[mid] = {
            **m,
            "corrupt": False,
            "error": None,
            "has_conflict": has_conflict,
            "conflict_tasks": conflict_keys,
            "missing_tasks": missing_tasks,
            "project_mismatch_tasks": mismatch_tasks,
            "rounds": rounds,
            "current_round": current_round,
            "current_version": current_version,
            "criteria_eval": criteria_eval,
            "base_status": b_status,
            "dependencies_eval": [],
            "blockers": [],
            "next_owner": m.get("owner"),
            "status": b_status,
            "status_label": STATUS_LABELS.get(b_status, "未知"),
            "active_steps": active_steps,
        }

    def _can_reach(start, goal):
        stack = [start]
        visited = set()
        while stack:
            node = stack.pop()
            if node == goal:
                return True
            if node in visited:
                continue
            visited.add(node)
            stack.extend(dep_graph.get(node, []))
        return False

    # Resolve dependencies, blockers, next_owner, and final status.
    for mid, ev in evals.items():
        deps_eval = []
        blockers = []
        for cinfo in ev["conflict_tasks"]:
            blockers.append({
                "kind": "conflict",
                "id": cinfo["key"],
                "severity": "high",
                "summary": f"任务归属冲突：{cinfo['key']} 同时属于 {', '.join(cinfo['matters'])}",
                "source": "matter_store",
            })
        for mm in ev["project_mismatch_tasks"]:
            blockers.append({
                "kind": "project_mismatch",
                "id": mm["key"],
                "severity": "high",
                "summary": f"跨项目关联警告：{mm['key']} 目录为 {mm.get('cwd')}，与事项项目 {mm['expected_project']} 不一致",
                "source": "matter_store",
            })
        for mt in ev["missing_tasks"]:
            blockers.append({
                "kind": "missing_task",
                "id": mt["key"],
                "severity": "medium",
                "summary": f"关联任务记录缺失：{mt['key']}",
                "source": "matter_store",
                "version": mt.get("version"),
            })
        for dep in ev["dependencies"]:
            if dep["kind"] == "matter":
                target = evals.get(dep["id"])
                if dep["id"] in dep_graph and _can_reach(dep["id"], mid):
                    dep_row = {
                        **dep,
                        "resolved_status": "blocked_cycle",
                        "blocking": True,
                        "note": "存在循环事项依赖",
                    }
                elif target is None:
                    dep_row = {
                        **dep,
                        "resolved_status": "missing",
                        "blocking": True,
                        "note": "依赖事项不存在或已损坏",
                    }
                elif target["has_conflict"]:
                    dep_row = {
                        **dep,
                        "resolved_status": "undetermined",
                        "blocking": True,
                        "note": f"依赖事项 {dep['id']} 存在冲突/未判定",
                        "target_project": target["project"],
                    }
                elif target["base_status"] == "passed":
                    dep_row = {
                        **dep,
                        "resolved_status": "resolved",
                        "blocking": False,
                        "note": f"依赖事项已通过（{target['title']}）",
                        "target_project": target["project"],
                    }
                else:
                    dep_row = {
                        **dep,
                        "resolved_status": "open",
                        "blocking": True,
                        "note": f"依赖事项状态：{STATUS_LABELS.get(target['base_status'], target['base_status'])}（{target['title']}）",
                        "target_project": target["project"],
                    }
            else:
                blocking = dep["status"] != "resolved"
                dep_row = {
                    **dep,
                    "resolved_status": dep["status"],
                    "blocking": blocking,
                    "note": dep.get("label") or dep["id"],
                }
            deps_eval.append(dep_row)
            if dep_row["blocking"]:
                blockers.append({
                    "kind": "dependency",
                    "id": dep["id"],
                    "severity": "medium",
                    "summary": f"依赖未完成：{dep_row['note']}",
                    "source": dep["kind"],
                })

        active_steps = ev.pop("active_steps")
        for s in active_steps:
            if s.get("task_type") == "chat":
                continue
            for b in s.get("open_blockers") or []:
                if b.get("severity", "medium") in {"high", "medium"}:
                    blockers.append({
                        "kind": "review_blocker",
                        "id": b["id"],
                        "severity": b["severity"],
                        "summary": b["summary"],
                        "source": s["key"],
                        "version": s.get("version"),
                    })
            if s["state"] == "failed":
                blockers.append({
                    "kind": "task_failed",
                    "id": s["key"],
                    "severity": "high",
                    "summary": f"步骤执行失败（尚无重试替代）：{s['bot']} {s['key']}",
                    "source": s["key"],
                    "version": s.get("version"),
                })

        final_status = ev["base_status"]
        if any(d["blocking"] for d in deps_eval) and final_status not in {"undetermined"}:
            final_status = "blocked"

        next_owner = ev.get("owner")
        # Latest round first, reverse chronological order.
        for s in sorted(active_steps, key=lambda x: (x["round"], x["sort_at"], x["job_id"], x["index"]), reverse=True):
            if s.get("next_owner") and (
                s["delivery_status"] in {"review_blocked", "pending_verification", "pending_review", "pending_confirm", "unverified"}
                or s["state"] == "failed"
            ):
                next_owner = s["next_owner"]
                break

        ev["dependencies_eval"] = deps_eval
        ev["blockers"] = blockers
        ev["next_owner"] = next_owner
        ev["status"] = final_status
        ev["status_label"] = STATUS_LABELS.get(final_status, "未知")

    results = list(evals.values())
    for ce in corrupt_entries:
        results.append(ce)
    results.sort(key=lambda x: (0 if not x["corrupt"] else 1, -_as_int_ts(x.get("updated_at")), x["id"]))
    return {
        "matters": results,
        "task_to_matter": task_to_matter,
        "conflicts": conflicts,
    }


def _describe_jobs_map(job_store):
    """Build key -> described task dict from .jobs (read-only, skips corrupt job files)."""
    by_key = {}
    with job_store.locked() as directory:
        if directory is None:
            return by_key
        for jid in job_store.record_ids(directory):
            try:
                job = job_store.load(directory, jid)
                desc = job_store.describe(directory, job)
            except (js.JobError, OSError):
                continue
            retry_of = desc.get("retry_of")
            for idx, t in enumerate(desc.get("tasks") or [], 1):
                entry = dict(t)
                entry["job_id"] = jid
                entry["index"] = idx
                if retry_of is not None:
                    entry["retry_of"] = retry_of
                # Copy optional diff attribution fields if present on raw task.
                raw_task = job["tasks"][idx - 1]
                for extra in ("diff_scope", "diff_ref", "commit"):
                    if extra in raw_task and extra not in entry:
                        entry[extra] = raw_task[extra]
                by_key[task_key(jid, idx)] = entry
    return by_key


class MatterStore:
    def __init__(self, home=None):
        base_home = Path(home) if home is not None else Path.home()
        self.jobs_root = base_home / "bots" / ".jobs"
        self.root = self.jobs_root / "matters"
        self.job_store = js.Store()
        self.job_store.root = self.jobs_root

    @contextmanager
    def locked(self, *, create=False, exclusive=False):
        flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
        try:
            if create:
                self.jobs_root.parent.mkdir(mode=0o700, exist_ok=True)
                parent_home = os.open(self.jobs_root.parent, flags)
                try:
                    info = os.fstat(parent_home)
                    require(info.st_uid == os.geteuid() and not info.st_mode & 0o022, "bots 目录权限不安全")
                    try:
                        os.mkdir(self.jobs_root.name, mode=0o700, dir_fd=parent_home)
                        os.fsync(parent_home)
                    except FileExistsError:
                        pass
                finally:
                    os.close(parent_home)
            jobs_fd = os.open(self.jobs_root, flags)
            try:
                info = os.fstat(jobs_fd)
                require(info.st_uid == os.geteuid() and not info.st_mode & 0o022, "任务目录权限不安全")
                if create:
                    try:
                        os.mkdir(self.root.name, mode=0o700, dir_fd=jobs_fd)
                        os.fsync(jobs_fd)
                    except FileExistsError:
                        pass
                directory = os.open(self.root.name, flags, dir_fd=jobs_fd)
            finally:
                os.close(jobs_fd)
        except FileNotFoundError:
            yield None
            return
        try:
            info = os.fstat(directory)
            require(info.st_uid == os.geteuid() and not info.st_mode & 0o022, "事项目录权限不安全")
            fcntl.flock(directory, fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
            yield directory
        finally:
            os.close(directory)

    @staticmethod
    def _replace(directory, name, data):
        temp = ".matter-write-" + uuid.uuid4().hex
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

    def _write_matter(self, directory, matter):
        data = js.encode(matter)
        require(len(data) <= MAX_MATTER_BYTES, f"事项文件超出写入上限（{MAX_MATTER_BYTES} 字节）")
        self._replace(directory, matter["id"] + ".json", data)

    def _matter_files(self, directory):
        if directory is None:
            return []
        return sorted(name for name in os.listdir(directory) if name.endswith(".json") and not name.startswith("."))

    def _load_one(self, directory, name):
        mid = name[:-5]
        if not valid_matter_id(mid):
            return None, self._corrupt_entry(mid, name, f"事项文件名无效：{name}")
        try:
            raw_bytes = self.job_store.read(directory, name, MAX_MATTER_BYTES)
        except (js.JobError, OSError) as exc:
            return None, self._corrupt_entry(mid, name, f"读取事项失败：{exc}")
        try:
            decoded = js.decode(raw_bytes)
        except (ValueError, RecursionError, js.JobError) as exc:
            return None, self._corrupt_entry(mid, name, f"事项 JSON 损坏：{exc}")
        try:
            clean = validate_matter_record(decoded, expected_id=mid)
        except MatterError as exc:
            return None, self._corrupt_entry(mid, name, f"事项记录校验失败：{exc}")
        return clean, None

    @staticmethod
    def _corrupt_entry(mid, source, error_msg):
        return {
            "version": None,
            "id": mid,
            "title": mid,
            "project": None,
            "goals": [],
            "non_goals": [],
            "dependencies": [],
            "dependencies_eval": [],
            "criteria": [],
            "criteria_eval": [],
            "tasks": [],
            "rounds": [],
            "current_round": 0,
            "current_version": None,
            "blockers": [
                {
                    "kind": "corrupt",
                    "id": mid,
                    "severity": "high",
                    "summary": error_msg,
                    "source": source,
                }
            ],
            "next_owner": None,
            "archived": False,
            "corrupt": True,
            "has_conflict": False,
            "conflict_tasks": [],
            "missing_tasks": [],
            "project_mismatch_tasks": [],
            "error": error_msg,
            "source": source,
            "status": "undetermined",
            "status_label": STATUS_LABELS["undetermined"],
            "created_at": 0,
            "updated_at": 0,
        }

    def _load_all_unlocked(self, directory):
        valid = []
        corrupt = []
        if directory is None:
            return valid, corrupt
        for name in self._matter_files(directory):
            rec, err = self._load_one(directory, name)
            if rec is not None:
                valid.append(rec)
            elif err is not None:
                corrupt.append(err)
        return valid, corrupt

    def _find_owner(self, valid_matters, jid, idx, exclude_id=None):
        target_k = task_key(jid, idx)
        for m in valid_matters:
            if exclude_id and m["id"] == exclude_id:
                continue
            for t in m["tasks"]:
                if task_key(t["job_id"], t["index"]) == target_k:
                    return m
        return None

    def _verify_task_for_matter(self, jid, idx, project):
        with self.job_store.locked() as jdir:
            job = self.job_store.load(jdir, jid)
        require(idx <= len(job["tasks"]), f"任务索引越界：{jid}#{idx}")
        task = job["tasks"][idx - 1]
        cwd = task.get("cwd")
        require(nonempty(cwd), f"任务 {jid}#{idx} 缺少项目目录")
        require(norm_project(cwd) == project, f"跨项目拒绝关联：任务 {jid}#{idx} 目录为 {cwd}，与事项项目 {project} 不一致")
        return task

    def create(self, payload):
        require(isinstance(payload, dict), "请求须为 JSON 对象")
        title = clean_text(payload.get("title"), "title", MAX_TITLE_LEN)
        project = norm_project(payload.get("project"))
        mid = payload.get("id")
        if mid is None:
            mid = "m-" + uuid.uuid4().hex[:12]
        else:
            require(valid_matter_id(mid), "事项 id 仅允许 1–96 位字母、数字、_ 或 -")
        owner = clean_text(payload["owner"], "owner", 128) if payload.get("owner") is not None else None
        goals = [clean_text(g, f"goals[{i}]", 320, allow_newlines=True) for i, g in enumerate(payload.get("goals") or [], 1)]
        require(len(goals) <= MAX_LIST_ITEMS, f"goals 最多 {MAX_LIST_ITEMS} 项")
        non_goals = [clean_text(g, f"non_goals[{i}]", 320, allow_newlines=True) for i, g in enumerate(payload.get("non_goals") or [], 1)]
        require(len(non_goals) <= MAX_LIST_ITEMS, f"non_goals 最多 {MAX_LIST_ITEMS} 项")

        deps = []
        seen_deps = set()
        for i, d in enumerate(payload.get("dependencies") or [], 1):
            cd = _validate_dependency(d, i)
            require(cd["id"] not in seen_deps, f"dependencies 重复：{cd['id']}")
            seen_deps.add(cd["id"])
            deps.append(cd)
        require(len(deps) <= MAX_DEPS, f"dependencies 最多 {MAX_DEPS} 项")

        criteria = []
        seen_cids = set()
        for i, c in enumerate(payload.get("criteria") or [], 1):
            cc = _validate_criterion(c, i, enforce_auth=True)
            require(cc["id"] not in seen_cids, f"criteria 重复：{cc['id']}")
            seen_cids.add(cc["id"])
            criteria.append(cc)
        require(len(criteria) <= MAX_CRITERIA, f"criteria 最多 {MAX_CRITERIA} 项")

        tasks = []
        seen_t = set()
        for i, t in enumerate(payload.get("tasks") or [], 1):
            ct = _validate_task_ref_item(t, f"tasks[{i}]")
            k = task_key(ct["job_id"], ct["index"])
            require(k not in seen_t, f"tasks 重复引用：{k}")
            seen_t.add(k)
            tasks.append(ct)
        require(len(tasks) <= MAX_MATTER_TASKS, f"tasks 最多 {MAX_MATTER_TASKS} 项")

        for ct in tasks:
            try:
                raw_task = self._verify_task_for_matter(ct["job_id"], ct["index"], project)
            except js.JobError as exc:
                raise MatterError(f"关联任务无效：{ct['job_id']}#{ct['index']}（{exc}）") from None
            if ct.get("version") is None and nonempty(raw_task.get("version")):
                ct["version"] = raw_task["version"].strip()

        now = int(time.time())
        record = {
            "version": MATTER_SCHEMA_VERSION,
            "id": mid,
            "title": title,
            "project": project,
            "goals": goals,
            "non_goals": non_goals,
            "dependencies": deps,
            "criteria": criteria,
            "tasks": tasks,
            "archived": False,
            "created_at": now,
            "updated_at": now,
        }
        if owner is not None:
            record["owner"] = owner

        warnings = []
        with self.locked(create=True, exclusive=True) as directory:
            require(directory is not None, "无法创建事项目录")
            files = self._matter_files(directory)
            require(len(files) < MAX_MATTERS, f"事项总数已达上限（{MAX_MATTERS}）")
            # On macOS APFS filenames may compare equal ignoring case; check both
            # case-folded entries and OS-level existence before replacing.
            folded_name = f"{mid}.json".casefold()
            existing_folded = {name.casefold() for name in os.listdir(directory)}
            require(folded_name not in existing_folded, f"事项已存在：{mid}")
            try:
                os.stat(f"{mid}.json", dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                raise MatterError(f"事项已存在：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            if corrupt and tasks:
                warnings.extend(f"存在损坏事项文件，未判定其归属：{c['source']}" for c in corrupt)
            for ct in tasks:
                other = self._find_owner(valid, ct["job_id"], ct["index"])
                if other is not None:
                    raise MatterError(
                        f"任务 {ct['job_id']}#{ct['index']} 已属于事项 {other['id']}（{other['title']}），不能重复加入"
                    )
            self._write_matter(directory, record)

        out = {"ok": True, "matter": record}
        if warnings:
            out["warnings"] = warnings
        return out

    def list(self, project=None, include_archived=False):
        norm_p = norm_project(project) if project is not None else None
        with self.locked() as directory:
            valid, corrupt = self._load_all_unlocked(directory)
        by_key = _describe_jobs_map(self.job_store)
        evaluated = evaluate_matters(valid, corrupt, by_key)
        items = []
        for m in evaluated["matters"]:
            if not include_archived and m.get("archived") is True:
                continue
            if norm_p is not None and not m["corrupt"] and m.get("project") != norm_p:
                continue
            items.append(m)
        return {
            "ok": True,
            "matters": items,
            "conflicts": evaluated["conflicts"],
            "corrupt_count": len(corrupt),
        }

    def show(self, mid):
        require(valid_matter_id(mid), "事项 id 无效")
        with self.locked() as directory:
            valid, corrupt = self._load_all_unlocked(directory)
        by_key = _describe_jobs_map(self.job_store)
        evaluated = evaluate_matters(valid, corrupt, by_key)
        for m in evaluated["matters"]:
            if m["id"] == mid:
                return {"ok": True, "matter": m}
        raise MatterError(f"找不到事项：{mid}")

    def link(self, mid, jid, idx, version=None):
        require(valid_matter_id(mid), "事项 id 无效")
        ref = _validate_task_ref_item({"job_id": jid, "index": idx, "version": version}, "task_ref")
        warnings = []
        with self.locked(exclusive=True) as directory:
            require(directory is not None, f"找不到事项：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            target = next((m for m in valid if m["id"] == mid), None)
            if target is None:
                c_hit = next((c for c in corrupt if c["id"] == mid), None)
                if c_hit is not None:
                    raise MatterError(f"事项 {mid} 文件损坏，无法修改：{c_hit['error']}")
                raise MatterError(f"找不到事项：{mid}")
            try:
                raw_task = self._verify_task_for_matter(ref["job_id"], ref["index"], target["project"])
            except js.JobError as exc:
                raise MatterError(f"关联任务无效：{ref['job_id']}#{ref['index']}（{exc}）") from None
            if ref.get("version") is None and nonempty(raw_task.get("version")):
                ref["version"] = raw_task["version"].strip()
            if corrupt:
                warnings.extend(f"存在损坏事项文件，未判定其归属：{c['source']}" for c in corrupt)
            tk = task_key(ref["job_id"], ref["index"])
            if any(task_key(t["job_id"], t["index"]) == tk for t in target["tasks"]):
                return {"ok": True, "matter": target, "already_linked": True, **({"warnings": warnings} if warnings else {})}
            other = self._find_owner(valid, ref["job_id"], ref["index"], exclude_id=mid)
            if other is not None:
                raise MatterError(
                    f"任务 {tk} 已属于事项 {other['id']}（{other['title']}），不能重复加入"
                )
            require(len(target["tasks"]) < MAX_MATTER_TASKS, f"单个事项最多关联 {MAX_MATTER_TASKS} 个任务")
            target["tasks"].append(ref)
            target["updated_at"] = int(time.time())
            self._write_matter(directory, target)
        out = {"ok": True, "matter": target}
        if warnings:
            out["warnings"] = warnings
        return out

    def unlink(self, mid, jid, idx):
        require(valid_matter_id(mid), "事项 id 无效")
        require(js.valid_id(jid) and js.integer(idx, 1), "job_id 或 index 无效")
        tk = task_key(jid, idx)
        with self.locked(exclusive=True) as directory:
            require(directory is not None, f"找不到事项：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            target = next((m for m in valid if m["id"] == mid), None)
            if target is None:
                c_hit = next((c for c in corrupt if c["id"] == mid), None)
                if c_hit is not None:
                    raise MatterError(f"事项 {mid} 文件损坏，无法修改：{c_hit['error']}")
                raise MatterError(f"找不到事项：{mid}")
            new_tasks = [t for t in target["tasks"] if task_key(t["job_id"], t["index"]) != tk]
            removed = len(new_tasks) != len(target["tasks"])
            if removed:
                target["tasks"] = new_tasks
                target["updated_at"] = int(time.time())
                self._write_matter(directory, target)
        return {"ok": True, "matter": target, "removed": removed}

    def set_archived(self, mid, archived):
        require(valid_matter_id(mid), "事项 id 无效")
        require(isinstance(archived, bool), "archived 须为布尔值")
        with self.locked(exclusive=True) as directory:
            require(directory is not None, f"找不到事项：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            target = next((m for m in valid if m["id"] == mid), None)
            if target is None:
                c_hit = next((c for c in corrupt if c["id"] == mid), None)
                if c_hit is not None:
                    raise MatterError(f"事项 {mid} 文件损坏，无法修改：{c_hit['error']}")
                raise MatterError(f"找不到事项：{mid}")
            now = int(time.time())
            target["archived"] = archived
            if archived:
                target["archived_at"] = now
            else:
                target.pop("archived_at", None)
            target["updated_at"] = now
            self._write_matter(directory, target)
        return {"ok": True, "matter": target}

    def update_criterion(self, mid, payload):
        require(valid_matter_id(mid), "事项 id 无效")
        require(isinstance(payload, dict), "criterion 更新须为对象")
        cid = payload.get("id")
        require(isinstance(cid, str) and bool(re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", cid)), "criterion id 无效")
        with self.locked(exclusive=True) as directory:
            require(directory is not None, f"找不到事项：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            target = next((m for m in valid if m["id"] == mid), None)
            if target is None:
                c_hit = next((c for c in corrupt if c["id"] == mid), None)
                if c_hit is not None:
                    raise MatterError(f"事项 {mid} 文件损坏，无法修改：{c_hit['error']}")
                raise MatterError(f"找不到事项：{mid}")
            existing = next((c for c in target["criteria"] if c["id"] == cid), None)
            if existing is None:
                cand = _validate_criterion(payload, 1, enforce_auth=True)
                require(len(target["criteria"]) < MAX_CRITERIA, f"criteria 最多 {MAX_CRITERIA} 项")
                target["criteria"].append(cand)
            else:
                existing_kind = existing.get("kind")
                if "kind" in payload and (payload["kind"] is None or payload["kind"] != existing_kind):
                    raise MatterError(f"不能修改已有验收条目的 kind（{existing_kind} -> {payload['kind']}）")
                merged = dict(existing)
                for field in ("text", "version", "task_ref", "manual_status", "source"):
                    if field in payload:
                        if payload[field] is None:
                            merged.pop(field, None)
                        else:
                            merged[field] = payload[field]
                cand = _validate_criterion(merged, 1, enforce_auth=True, existing_kind=existing_kind)
                target["criteria"] = [cand if c["id"] == cid else c for c in target["criteria"]]
            target["updated_at"] = int(time.time())
            self._write_matter(directory, target)
        return {"ok": True, "matter": target}

    def update_dependency(self, mid, payload):
        require(valid_matter_id(mid), "事项 id 无效")
        require(isinstance(payload, dict), "dependency 更新须为对象")
        dep_id = payload.get("id")
        require(isinstance(dep_id, str) and bool(re.fullmatch(r"[A-Za-z0-9_.:-]{1,96}", dep_id)), "dependency id 无效")
        remove = payload.get("remove") is True
        with self.locked(exclusive=True) as directory:
            require(directory is not None, f"找不到事项：{mid}")
            valid, corrupt = self._load_all_unlocked(directory)
            target = next((m for m in valid if m["id"] == mid), None)
            if target is None:
                c_hit = next((c for c in corrupt if c["id"] == mid), None)
                if c_hit is not None:
                    raise MatterError(f"事项 {mid} 文件损坏，无法修改：{c_hit['error']}")
                raise MatterError(f"找不到事项：{mid}")
            if remove:
                target["dependencies"] = [d for d in target["dependencies"] if d["id"] != dep_id]
            else:
                cand = _validate_dependency(payload, 1)
                if cand["kind"] == "matter" and cand["id"] == mid:
                    raise MatterError("事项不能依赖自身")
                found = False
                new_deps = []
                for d in target["dependencies"]:
                    if d["id"] == dep_id:
                        new_deps.append(cand)
                        found = True
                    else:
                        new_deps.append(d)
                if not found:
                    require(len(new_deps) < MAX_DEPS, f"dependencies 最多 {MAX_DEPS} 项")
                    new_deps.append(cand)
                target["dependencies"] = new_deps
            target["updated_at"] = int(time.time())
            self._write_matter(directory, target)
        return {"ok": True, "matter": target}


def _parse_stdin_json():
    raw = sys.stdin.buffer.read(MAX_MATTER_BYTES + 1)
    require(len(raw) <= MAX_MATTER_BYTES, "stdin JSON 超出读取上限")
    try:
        data = js.decode(raw)
    except (ValueError, RecursionError, js.JobError):
        raise MatterError("stdin 须为单个有效 JSON 对象") from None
    require(isinstance(data, dict), "stdin 须为单个有效 JSON 对象")
    return data


def _parse_task_arg(spec):
    parts = spec.split(":")
    require(len(parts) in (2, 3), f"--task 格式须为 JOB_ID:INDEX[:VERSION]：{spec}")
    jid, idx_s = parts[0], parts[1]
    require(idx_s.isascii() and idx_s.isdigit() and int(idx_s) >= 1, f"--task index 无效：{spec}")
    item = {"job_id": jid, "index": int(idx_s)}
    if len(parts) == 3 and parts[2]:
        item["version"] = parts[2]
    return item


def _parse_dep_arg(spec):
    if spec.startswith("matter:"):
        did = spec[len("matter:"):]
        return {"id": did, "kind": "matter", "status": "open"}
    if spec.startswith("ext:"):
        rest = spec[len("ext:"):]
        if ":" in rest:
            did, label = rest.split(":", 1)
            return {"id": did, "kind": "external", "label": label, "status": "open"}
        return {"id": rest, "kind": "external", "status": "open"}
    raise MatterError(f"--dep 格式须为 matter:ID 或 ext:ID[:LABEL]：{spec}")


def _parse_criterion_arg(spec, idx):
    kind = "review"
    text = spec
    if ":" in spec:
        head, tail = spec.rsplit(":", 1)
        if tail in CRITERION_KINDS and head.strip():
            text, kind = head.strip(), tail
    return {"id": f"ac-{idx}", "text": text, "kind": kind}


def _take_flag_val(args, i, flag):
    if i + 1 >= len(args):
        raise MatterError(f"{flag} 缺少参数")
    return args[i + 1], i + 2


def main(argv):
    try:
        if not argv:
            raise MatterError("缺少子命令（create/show/list/link/unlink/archive/restore/criterion/dep）")
        sub = argv[0]
        rest = argv[1:]
        store = MatterStore()

        if sub == "json" and len(rest) == 1:
            # Structured IPC entry used by window.luau (single op branch).
            op = rest[0]
            payload = _parse_stdin_json()
            if op == "create":
                res = store.create(payload)
            elif op == "list":
                res = store.list(project=payload.get("project"), include_archived=payload.get("include_archived") is True)
            elif op == "show":
                res = store.show(payload.get("id"))
            elif op == "link":
                res = store.link(payload.get("id"), payload.get("job_id"), payload.get("index"), payload.get("version"))
            elif op == "unlink":
                res = store.unlink(payload.get("id"), payload.get("job_id"), payload.get("index"))
            elif op == "archive":
                res = store.set_archived(payload.get("id"), True)
            elif op == "restore":
                res = store.set_archived(payload.get("id"), False)
            elif op == "criterion":
                res = store.update_criterion(payload.get("matter_id"), payload.get("criterion"))
            elif op == "dep":
                res = store.update_dependency(payload.get("matter_id"), payload.get("dependency"))
            else:
                raise MatterError(f"未知 matter 操作：{op}")
        elif sub == "create":
            if rest == ["--json", "-"]:
                res = store.create(_parse_stdin_json())
            else:
                payload = {"goals": [], "non_goals": [], "dependencies": [], "criteria": [], "tasks": []}
                i = 0
                c_idx = 1
                while i < len(rest):
                    tok = rest[i]
                    if tok == "--title":
                        payload["title"], i = _take_flag_val(rest, i, tok)
                    elif tok == "--project":
                        payload["project"], i = _take_flag_val(rest, i, tok)
                    elif tok == "--id":
                        payload["id"], i = _take_flag_val(rest, i, tok)
                    elif tok == "--owner":
                        payload["owner"], i = _take_flag_val(rest, i, tok)
                    elif tok == "--goal":
                        val, i = _take_flag_val(rest, i, tok)
                        payload["goals"].append(val)
                    elif tok == "--non-goal":
                        val, i = _take_flag_val(rest, i, tok)
                        payload["non_goals"].append(val)
                    elif tok == "--dep":
                        val, i = _take_flag_val(rest, i, tok)
                        payload["dependencies"].append(_parse_dep_arg(val))
                    elif tok == "--criterion":
                        val, i = _take_flag_val(rest, i, tok)
                        payload["criteria"].append(_parse_criterion_arg(val, c_idx))
                        c_idx += 1
                    elif tok == "--task":
                        val, i = _take_flag_val(rest, i, tok)
                        payload["tasks"].append(_parse_task_arg(val))
                    else:
                        raise MatterError(f"未知参数：{tok}")
                res = store.create(payload)
        elif sub == "show":
            require(len(rest) == 1, "用法：matter show <matter_id>")
            res = store.show(rest[0])
        elif sub == "list":
            project = None
            include_archived = False
            i = 0
            while i < len(rest):
                tok = rest[i]
                if tok == "--project":
                    project, i = _take_flag_val(rest, i, tok)
                elif tok == "--include-archived":
                    include_archived = True
                    i += 1
                else:
                    raise MatterError(f"未知参数：{tok}")
            res = store.list(project=project, include_archived=include_archived)
        elif sub == "link":
            require(len(rest) >= 3, "用法：matter link <matter_id> <job_id> <index> [--version VER]")
            mid, jid, idx_s = rest[0], rest[1], rest[2]
            require(idx_s.isascii() and idx_s.isdigit() and int(idx_s) >= 1, "index 须为正整数")
            version = None
            i = 3
            while i < len(rest):
                if rest[i] == "--version":
                    version, i = _take_flag_val(rest, i, "--version")
                else:
                    raise MatterError(f"未知参数：{rest[i]}")
            res = store.link(mid, jid, int(idx_s), version)
        elif sub == "unlink":
            require(len(rest) == 3, "用法：matter unlink <matter_id> <job_id> <index>")
            mid, jid, idx_s = rest[0], rest[1], rest[2]
            require(idx_s.isascii() and idx_s.isdigit() and int(idx_s) >= 1, "index 须为正整数")
            res = store.unlink(mid, jid, int(idx_s))
        elif sub == "archive":
            require(len(rest) == 1, "用法：matter archive <matter_id>")
            res = store.set_archived(rest[0], True)
        elif sub == "restore":
            require(len(rest) == 1, "用法：matter restore <matter_id>")
            res = store.set_archived(rest[0], False)
        elif sub == "criterion":
            require(len(rest) >= 2, "用法：matter criterion <matter_id> <criterion_id> --status STATUS --by NAME --role ROLE [--note TEXT] [--text TEXT] [--kind KIND]")
            mid, cid = rest[0], rest[1]
            c_patch = {"id": cid}
            src = {"kind": "manual"}
            i = 2
            while i < len(rest):
                tok = rest[i]
                if tok == "--status":
                    c_patch["manual_status"], i = _take_flag_val(rest, i, tok)
                elif tok == "--by":
                    src["by"], i = _take_flag_val(rest, i, tok)
                elif tok == "--role":
                    src["role"], i = _take_flag_val(rest, i, tok)
                elif tok == "--note":
                    src["note"], i = _take_flag_val(rest, i, tok)
                elif tok == "--text":
                    c_patch["text"], i = _take_flag_val(rest, i, tok)
                elif tok == "--kind":
                    c_patch["kind"], i = _take_flag_val(rest, i, tok)
                elif tok == "--version":
                    c_patch["version"], i = _take_flag_val(rest, i, tok)
                elif tok == "--task":
                    c_patch["task_ref"], i = _take_flag_val(rest, i, tok)
                    c_patch["task_ref"] = _parse_task_arg(c_patch["task_ref"])
                else:
                    raise MatterError(f"未知参数：{tok}")
            if "by" in src or "role" in src or "note" in src:
                c_patch["source"] = src
            res = store.update_criterion(mid, c_patch)
        elif sub == "dep":
            require(len(rest) >= 2, "用法：matter dep <matter_id> <dep_id> [--kind matter|external] [--label TEXT] [--status open|resolved] [--remove]")
            mid, dep_id = rest[0], rest[1]
            d_patch = {"id": dep_id}
            i = 2
            while i < len(rest):
                tok = rest[i]
                if tok == "--kind":
                    d_patch["kind"], i = _take_flag_val(rest, i, tok)
                elif tok == "--label":
                    d_patch["label"], i = _take_flag_val(rest, i, tok)
                elif tok == "--status":
                    d_patch["status"], i = _take_flag_val(rest, i, tok)
                elif tok == "--remove":
                    d_patch["remove"] = True
                    i += 1
                else:
                    raise MatterError(f"未知参数：{tok}")
            res = store.update_dependency(mid, d_patch)
        else:
            raise MatterError(f"未知 matter 子命令：{sub}")

        sys.stdout.buffer.write(js.encode(res))
        return 0
    except (MatterError, js.JobError, OSError) as exc:
        sys.stdout.buffer.write(js.encode({"error": str(exc)}))
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
