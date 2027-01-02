#!/bin/bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  botctl.sh list
  botctl.sh peers [--all]
  botctl.sh say <bot|pane> <message|-> [--interrupt] [--thread ID] [--cross-tab] [--cc-parent]
  botctl.sh ask <bot|pane> <message|-> [--timeout SEC] [--thread ID] [--cross-tab] [--cc-parent]
  botctl.sh log [--thread ID] [--parent PANE] [--limit N]
  botctl.sh close <pane...> [--force]
  botctl.sh gc [--idle-sec N] [--bot 名字]
  botctl.sh profile list | use <id|none> | save <id> <name> [--note "..."] [--no-activate] | delete <id>
  botctl.sh matter create|show|list|link|unlink|archive|restore|criterion|dep ...
  botctl.sh health
  botctl.sh check < tasks.json
  botctl.sh dispatch [--async] < tasks.json
  botctl.sh status <job_id> [--compact|--full]
  botctl.sh wait <job_id> [timeout_sec] [--compact|--full]

peers / say / ask / log / close / gc:
  peers 列出当前标签页与同父派单家族（--all 为当前窗口全部）活着的 Bot 分块；
  say   异步喊话给对方热会话，不新开也不关分块，不改变停靠状态（--interrupt 可中断运行中的当前 turn 并实时纠偏）；
  ask   喊话并等待本轮回复返回（默认 120s，支持 10-600s）；
  log   查看 ~/bots/.intercom/log.jsonl 统一对讲流水（零开销，不唤醒 Bot）；
  close 主动关闭指定 dispatch 分块（保护手动会话；非空闲需 --force）；
  gc    清理空闲达到 N 秒（默认 0）的后台停靠 dispatch 分块；
  profile 管理 ~/bots/profiles.json 预设（叠加层，不覆盖各 bot.json；仅对新会话生效）；
  matter  管理 ~/bots/.jobs/matters/ 事项记录（只关联 (job_id, index)，不改写任务 JSON）；
  health  只读预览全部预设的岗位、模型、冲突、只读降级、缺备、网关与旧会话（不写配置）；
  check   只读预检派单请求并返回原因、条件、下一步与合格一次性路线（不启动分块）。
  说明：交付结论仅由可信宿主终态回执或人工确认界面写入，不保留 CLI 自证写入入口。

tasks.json:
  {"timeout":秒(10-3600，默认115),"async":false,"route_profile":"可选一次性预设ID","tasks":[{"bot":"名字","cwd":"/绝对目录","prompt":"…","pane":可选复用分块ID,"resume_of":{"job_id":"…","index":1},"keep_pane":false,"model":"可选","fallback_model":"可选","thinking":"可选","task_type":"chat|implement|review|verify","version":"可选版本","require_hard_readonly":false,"review_of":{"job_id":"…","index":1,"version":"…"},"rework_of":{"job_id":"…","index":1,"version":"…"},"verify_of":{"job_id":"…","index":1,"version":"…","attempt":1}}]}
  传 pane 可显式复用同 Bot/同目录/同策略的空闲热分块（保留上下文）；传 resume_of 可显式按已保存 sid 原地续聊已关闭的历史任务（须 --async，不能与 pane 同传，不兼容/缺 sid/无会话文件时 fail-closed 报错拒绝）。
  省略 pane 与 resume_of 时，rework_of/verify_of 优先热复用关联或同策略空闲分块；热复用未命中时自动二级兜底尝试原地续聊同角色历史会话（reopened=true），不满足策略或会话文件不存在则安全回退新开并记录 reuse_fallback_reason / reopen_fallback_reason。
  review_of 首轮严格保持独立干净上下文，不自动复用也不自动 reopen（复审第 2/3 轮可显式传 resume_of 续聊上一轮同角色复审会话，且严禁续聊实现者会话）。
  返回结果与任务记录含 reused/reopened (boolean)、可选 reopened_from ({job_id,index,sid}) 与 reuse_fallback_reason/reopen_fallback_reason；热复用时精简固定样板，原地续聊（reopened=true）与冷启动保持逐字一致的安全边界、只读契约与回执 schema。
  派单成功且结果已保存后，自动关闭仍在后台停靠的分块（重载不失忆）；keep_pane:true 保留分块。
  status 读取成功返回 0（不代表任务成功）；wait 返回 0 成功、3 批次已结束但有非成功项、124 本次等待超时。
  父 Bot 回收大结果时推荐优先传 --compact（须存在安全可读 output_file 才会摘要，保留结论/阻塞/commit/tern-delivery 回执并附 output_file 句柄；不满足则 fail-open 原样透传）；--full 或省略参数始终返回完整原文。
  无效、缺失或无法读取的记录返回 1；等待超时不重派，以 JSON 的 state/done 为准。
EOF
  exit 2
}

[[ $# -ge 1 ]] || usage
op=$1
shift

async_flag=false
all_flag=false
cross_tab_flag=false
cc_parent_flag=false
interrupt_flag=false
job_id_arg=""
wait_timeout=600
compact_mode=""
ic_target=""
ic_message=""
ic_thread=""
ic_timeout=120
log_thread=""
log_parent=""
log_limit=20
force_flag=false
close_panes=()
gc_idle_sec=0
gc_bot=""
profile_sub=""
profile_id=""
profile_name=""
profile_note=""
profile_activate=true

matter_args=()
case $op in
  matter)
    [[ $# -ge 1 ]] || usage
    matter_args=("$@")
    ;;
  list)
    [[ $# == 0 ]] || usage
    ;;
  peers)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --all) all_flag=true; shift ;;
        *) usage ;;
      esac
    done
    ;;
  log)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --thread) [[ $# -ge 2 ]] || usage; log_thread=$2; shift 2 ;;
        --parent) [[ $# -ge 2 ]] || usage; log_parent=$2; shift 2 ;;
        --limit) [[ $# -ge 2 ]] || usage; log_limit=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    exec python3 - "$HOME/bots/.intercom/log.jsonl" "$log_thread" "$log_parent" "$log_limit" <<'PY'
import datetime, json, os, sys
path, thread, parent, limit_s = sys.argv[1:5]
if not limit_s.isdigit() or int(limit_s) < 1:
    print("limit 须为正整数", file=sys.stderr)
    raise SystemExit(2)
limit = int(limit_s)
if not os.path.exists(path):
    print("暂无对讲流水。")
    raise SystemExit(0)
rows = []
with open(path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            row = json.loads(line)
        except Exception:
            continue
        if thread and row.get("thread") != thread:
            continue
        if parent and str(row.get("parent")) != parent:
            continue
        rows.append(row)
for r in rows[-limit:]:
    ts = datetime.datetime.fromtimestamp(r.get("ts", 0)).strftime("%H:%M:%S")
    ev = r.get("event", "?")
    tid = r.get("thread") or "-"
    hop = f"{r.get('hop')}/{r.get('max_hops', 8)}" if r.get("hop") else "-"
    flag = (" [cc]" if r.get("cc_parent") else "") + (" [interrupt]" if r.get("interrupted") else "")
    extra = f" | ERR: {r['error']}" if r.get("error") else ""
    print(f"[{ts}] {ev:<7} #{tid} ({hop}){flag} {r.get('from','?')} → {r.get('to','?')}: {r.get('text','')}{extra}")
PY
    ;;
  say|ask)
    [[ $# -ge 2 ]] || usage
    ic_target=$1
    ic_message=$2
    shift 2
    while [[ $# -gt 0 ]]; do
      case $1 in
        --thread)
          [[ $# -ge 2 ]] || usage
          ic_thread=$2; shift 2 ;;
        --cross-tab)
          cross_tab_flag=true; shift ;;
        --cc-parent)
          cc_parent_flag=true; shift ;;
        --interrupt)
          if [[ $op == ask ]]; then
            printf '{"error":"ask 不支持 --interrupt；实时纠偏请用 say --interrupt"}\n'
            exit 2
          fi
          interrupt_flag=true; shift ;;
        --timeout)
          [[ $op == ask && $# -ge 2 ]] || usage
          ic_timeout=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    if [[ $ic_message == "-" ]]; then
      ic_message=$(cat)
    fi
    ;;
  close)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --force) force_flag=true; shift ;;
        *)
          if [[ $1 =~ ^[0-9]+$ ]]; then
            close_panes+=("$1"); shift
          else
            usage
          fi
          ;;
      esac
    done
    [[ ${#close_panes[@]} -gt 0 ]] || usage
    ;;
  gc)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --idle-sec)
          [[ $# -ge 2 && $2 =~ ^[0-9]+$ ]] || usage
          gc_idle_sec=$((10#$2)); shift 2 ;;
        --bot)
          [[ $# -ge 2 ]] || usage
          gc_bot=$2; shift 2 ;;
        *) usage ;;
      esac
    done
    ;;
  profile)
    [[ $# -ge 1 ]] || usage
    profile_sub=$1
    shift
    case $profile_sub in
      list)
        [[ $# == 0 ]] || usage
        ;;
      use|delete)
        [[ $# == 1 ]] || usage
        profile_id=$1
        ;;
      save)
        [[ $# -ge 2 ]] || usage
        profile_id=$1
        profile_name=$2
        shift 2
        while [[ $# -gt 0 ]]; do
          case $1 in
            --note) [[ $# -ge 2 ]] || usage; profile_note=$2; shift 2 ;;
            --no-activate) profile_activate=false; shift ;;
            *) usage ;;
          esac
        done
        ;;
      *) usage ;;
    esac
    ;;
  health)
    [[ $# == 0 ]] || usage
    ;;
  check)
    [[ $# == 0 ]] || usage
    if [[ -t 0 ]]; then
      printf 'check 需要从 stdin 读入任务 JSON\n' >&2; usage
    fi
    ;;
  dispatch)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --async) async_flag=true; shift ;;
        *) usage ;;
      esac
    done
    if [[ -t 0 ]]; then
      printf 'dispatch 需要从 stdin 读入任务 JSON\n' >&2; usage
    fi
    ;;
  status)
    while [[ $# -gt 0 ]]; do
      case $1 in
        --compact)
          [[ -z $compact_mode ]] || usage
          compact_mode="--compact"; shift ;;
        --full)
          [[ -z $compact_mode ]] || usage
          compact_mode="--full"; shift ;;
        -*) usage ;;
        *)
          [[ -z $job_id_arg ]] || usage
          job_id_arg=$1; shift ;;
      esac
    done
    [[ -n $job_id_arg ]] || usage
    ;;
  wait)
    wait_timeout_set=false
    while [[ $# -gt 0 ]]; do
      case $1 in
        --compact)
          [[ -z $compact_mode ]] || usage
          compact_mode="--compact"; shift ;;
        --full)
          [[ -z $compact_mode ]] || usage
          compact_mode="--full"; shift ;;
        -*) usage ;;
        *)
          if [[ -z $job_id_arg ]]; then
            job_id_arg=$1
          elif [[ $wait_timeout_set == false ]]; then
            wait_timeout=$1
            wait_timeout_set=true
          else
            usage
          fi
          shift ;;
      esac
    done
    [[ -n $job_id_arg ]] || usage
    ;;
  *)
    usage
    ;;
esac

job_store="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/job_store.py"
matter_store="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/matter_store.py"
case $op in
  status)
    if [[ -n $compact_mode ]]; then
      exec python3 -B "$job_store" status "$job_id_arg" "$compact_mode"
    else
      exec python3 -B "$job_store" status "$job_id_arg"
    fi ;;
  wait)
    if [[ -n $compact_mode ]]; then
      exec python3 -B "$job_store" wait "$job_id_arg" "$wait_timeout" "$compact_mode"
    else
      exec python3 -B "$job_store" wait "$job_id_arg" "$wait_timeout"
    fi ;;
  matter) exec python3 -B "$matter_store" "${matter_args[@]}" ;;
esac

umask 077
use_ic_queue=false
if [[ $op == peers || $op == say || $op == ask || $op == close || $op == gc || $op == profile || $op == health || $op == check ]]; then
  use_ic_queue=true
  mkdir -p "$HOME/bots/.ic-queue"
  chmod 700 "$HOME/bots/.ic-queue"
  request_dir=$(mktemp -d "$HOME/bots/.ic-queue/ic-XXXXXXXX")
else
  request_dir=$(mktemp -d "$HOME/bots/.dispatch-XXXXXXXX")
fi
trap 'rm -rf "$request_dir"' EXIT
timeout=115
is_async=false

if [[ $op == list ]]; then
  printf '{"op":"list"}\n' > "$request_dir/request.json"
elif [[ $op == peers ]]; then
  jq -nc --arg pane "${TERN_PANE-}" --argjson all "$all_flag" \
    '{op:"peers",all:$all,anchor:(if $pane == "" then null else ($pane | tonumber) end)} | del(.anchor | select(. == null))' \
    > "$request_dir/request.json"
elif [[ $op == say || $op == ask ]]; then
  if [[ $op == ask ]]; then
    if ! [[ $ic_timeout =~ ^[0-9]+$ ]]; then
      printf '{"error":"timeout 须为 10–600 秒"}\n'; exit 1
    fi
    ic_timeout=$((10#$ic_timeout))
    if (( ic_timeout < 10 || ic_timeout > 600 )); then
      printf '{"error":"timeout 须为 10–600 秒"}\n'; exit 1
    fi
    timeout=$ic_timeout
  else
    timeout=30
  fi
  jq -nc \
    --arg op "$op" \
    --arg target "$ic_target" \
    --arg prompt "$ic_message" \
    --arg thread "$ic_thread" \
    --arg pane "${TERN_PANE-}" \
    --argjson cross_tab "$cross_tab_flag" \
    --argjson cc_parent "$cc_parent_flag" \
    --argjson interrupt "$interrupt_flag" \
    --argjson to "$ic_timeout" \
    '{op:$op,target:$target,prompt:$prompt,cross_tab:$cross_tab,cc_parent:$cc_parent,interrupt:(if $op == "say" and $interrupt then true else null end),thread:(if $thread == "" then null else $thread end),anchor:(if $pane == "" then null else ($pane | tonumber) end),timeout:(if $op == "ask" then $to else null end)} | del(.interrupt | select(. == null)) | del(.thread | select(. == null)) | del(.anchor | select(. == null)) | del(.timeout | select(. == null))' \
    > "$request_dir/request.json"
elif [[ $op == close ]]; then
  timeout=30
  panes_json=$(printf '%s\n' "${close_panes[@]}" | jq -s 'map(tonumber)')
  jq -nc --argjson panes "$panes_json" --argjson force "$force_flag" \
    --arg pane "${TERN_PANE-}" \
    '{op:"close",panes:$panes,force:$force,anchor:(if $pane == "" then null else ($pane | tonumber) end)} | del(.anchor | select(. == null))' \
    > "$request_dir/request.json"
elif [[ $op == gc ]]; then
  timeout=30
  jq -nc --argjson idle_sec "$gc_idle_sec" --arg bot "$gc_bot" \
    --arg pane "${TERN_PANE-}" \
    '{op:"gc",idle_sec:$idle_sec,bot:(if $bot == "" then null else $bot end),anchor:(if $pane == "" then null else ($pane | tonumber) end)} | del(.bot | select(. == null)) | del(.anchor | select(. == null))' \
    > "$request_dir/request.json"
elif [[ $op == health ]]; then
  timeout=30
  jq -nc --arg pane "${TERN_PANE-}" \
    '{op:"health",anchor:(if $pane == "" then null else ($pane | tonumber) end)} | del(.anchor | select(. == null))' \
    > "$request_dir/request.json"
elif [[ $op == check ]]; then
  timeout=30
  if ! jq -sce --arg pane "${TERN_PANE-}" '
      if length == 1 and (.[0] | type) == "object" then .[0] else error("bad") end
      | .op = "check_dispatch"
      | .anchor = (if $pane == "" then null else ($pane | tonumber) end)
      | del(.anchor | select(. == null))' > "$request_dir/request.json" 2>/dev/null; then
    printf '{"error":"stdin 须为单个 JSON 对象"}\n'; exit 1
  fi
elif [[ $op == profile ]]; then
  timeout=30
  jq -nc --arg sub "$profile_sub" --arg id "$profile_id" --arg name "$profile_name" \
    --arg note "$profile_note" --argjson activate "$profile_activate" \
    --arg pane "${TERN_PANE-}" \
    '{op:"profile",sub:$sub,id:(if $id == "" then null else $id end),name:(if $name == "" then null else $name end),note:(if $note == "" then null else $note end),activate:$activate,anchor:(if $pane == "" then null else ($pane | tonumber) end)} | del(.id | select(. == null)) | del(.name | select(. == null)) | del(.note | select(. == null)) | del(.anchor | select(. == null))' \
    > "$request_dir/request.json"
else
  gen_job_id=$(python3 -B "$job_store" uuid)
  # Exactly one JSON object; missing/null timeout means the default.
  if ! jq -sce --arg pane "${TERN_PANE-}" --argjson async_cli "$async_flag" --argjson jid "$gen_job_id" '
      if length == 1 and (.[0] | type) == "object" and ((.[0].timeout | type) != "number" or (.[0].timeout | isnan | not)) then .[0] else error("bad") end
      | .op = "dispatch"
      | .async = ($async_cli or (.async == true))
      | (if .async then .job_id = (.job_id // $jid) else . end)
      | .anchor = (if $pane == "" then null else ($pane | tonumber) end)
      | del(.anchor | select(. == null))' > "$request_dir/request.json" 2>/dev/null; then
    printf '{"error":"stdin 须为单个 JSON 对象"}\n'; exit 1
  fi
  # Validate before `tern open`: once opened, tasks may start and the cleanup trap would drop their result.
  if ! timeout=$(jq -er 'if .timeout == null then 115 else .timeout end | select(type == "number" and . >= 10 and . <= 3600) | ceil' "$request_dir/request.json"); then
    printf '{"error":"timeout 须为 10–3600 秒"}\n'; exit 1
  fi
  is_async=$(jq -r '.async // false' "$request_dir/request.json")
fi

if [[ $use_ic_queue == false ]]; then
  tern open "$request_dir/request.json"
fi
if [[ $is_async == true ]]; then
  limit=120
else
  # Allow the plugin's own deadline to fire first and report per-task timeouts.
  limit=$(( (timeout + 10) * 4 ))
fi
for ((i=0; i<limit; i++)); do
  if [[ -s $request_dir/result.json ]] && reply=$(jq -ce . "$request_dir/result.json" 2>/dev/null); then
    printf '%s\n' "$reply"
    # Non-zero when the request or any task failed.
    jq -e 'has("error") | not' <<< "$reply" >/dev/null || exit 1
    jq -e '(.ok == null) or (.ok == true)' <<< "$reply" >/dev/null || exit 3
    jq -e '[.results[]? | has("error") and .error != null] | any | not' <<< "$reply" >/dev/null || exit 3
    exit 0
  fi
  sleep 0.25
done
printf 'Tern did not return a dispatch result. Check existing panes before retrying.\n' >&2
exit 124
