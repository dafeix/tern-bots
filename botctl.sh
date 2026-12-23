#!/bin/bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  botctl.sh list
  botctl.sh dispatch [--async] < tasks.json
  botctl.sh status <job_id>
  botctl.sh wait <job_id> [timeout_sec]

tasks.json:
  {"timeout":秒(10-3600，默认115),"async":false,"tasks":[{"bot":"名字","cwd":"/绝对目录","prompt":"…","keep_pane":false,"model":"可选","fallback_model":"可选"}]}
  派单成功且结果已保存后，自动关闭仍在后台停靠的分块；keep_pane:true 保留分块。
  status 读取成功返回 0（不代表任务成功）；wait 返回 0 成功、3 批次已结束但有非成功项、124 本次等待超时。
  无效、缺失或无法读取的记录返回 1；等待超时不重派，以 JSON 的 state/done 为准。
EOF
  exit 2
}

[[ $# -ge 1 ]] || usage
op=$1
shift

async_flag=false
job_id_arg=""
wait_timeout=600

case $op in
  list)
    [[ $# == 0 ]] || usage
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
    [[ $# == 1 ]] || usage
    job_id_arg=$1
    ;;
  wait)
    [[ $# -ge 1 && $# -le 2 ]] || usage
    job_id_arg=$1
    if [[ $# == 2 ]]; then wait_timeout=$2; fi
    ;;
  *)
    usage
    ;;
esac

job_store="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/job_store.py"
case $op in
  status) exec python3 -B "$job_store" status "$job_id_arg" ;;
  wait) exec python3 -B "$job_store" wait "$job_id_arg" "$wait_timeout" ;;
esac

umask 077
request_dir=$(mktemp -d "$HOME/bots/.dispatch-XXXXXXXX")
trap 'rm -rf "$request_dir"' EXIT
timeout=115
is_async=false

if [[ $op == list ]]; then
  printf '{"op":"list"}\n' > "$request_dir/request.json"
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

tern open "$request_dir/request.json"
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
    jq -e '[.results[]? | has("error") and .error != null] | any | not' <<< "$reply" >/dev/null || exit 3
    exit 0
  fi
  sleep 0.25
done
printf 'Tern did not return a dispatch result. Check existing panes before retrying.\n' >&2
exit 124
