#!/bin/bash
set -euo pipefail

usage() { printf 'Usage: botctl.sh list | botctl.sh dispatch < tasks.json\n  tasks.json: {"timeout":秒(10-3600，默认115),"tasks":[{"bot":"名字","cwd":"/绝对目录","prompt":"…"}]}\n' >&2; exit 2; }
[[ $# == 1 ]] || usage
case $1 in
  list|dispatch) op=$1 ;;
  *) usage ;;
esac
if [[ $op == dispatch && -t 0 ]]; then
  printf 'dispatch 需要从 stdin 读入任务 JSON\n' >&2; usage
fi

umask 077
request_dir=$(mktemp -d "$HOME/bots/.dispatch-XXXXXXXX")
trap 'rm -rf "$request_dir"' EXIT
timeout=115
if [[ $op == list ]]; then
  printf '{"op":"list"}\n' > "$request_dir/request.json"
else
  # Exactly one JSON object; missing/null timeout means the default.
  if ! jq -sce --arg pane "${TERN_PANE-}" 'if length == 1 and (.[0] | type) == "object" and ((.[0].timeout | type) != "number" or (.[0].timeout | isnan | not)) then .[0] else error("bad") end
      | .op = "dispatch" | .anchor = (if $pane == "" then null else ($pane | tonumber) end) | del(.anchor | select(. == null))' > "$request_dir/request.json" 2>/dev/null; then
    printf '{"error":"stdin 须为单个 JSON 对象"}\n'; exit 1
  fi
  # Validate before `tern open`: once opened, tasks may start and the cleanup trap would drop their result.
  if ! timeout=$(jq -er 'if .timeout == null then 115 else .timeout end | select(type == "number" and . >= 10 and . <= 3600) | ceil' "$request_dir/request.json"); then
    printf '{"error":"timeout 须为 10–3600 秒"}\n'; exit 1
  fi
fi
tern open "$request_dir/request.json"
# Allow the plugin's own deadline to fire first and report per-task timeouts.
limit=$(( (timeout + 10) * 4 ))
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
