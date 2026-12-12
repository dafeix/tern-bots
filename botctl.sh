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
  {"timeout":秒(10-3600，默认115),"async":false,"tasks":[{"bot":"名字","cwd":"/绝对目录","prompt":"…"}]}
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
    if [[ $# == 2 ]]; then
      [[ $2 =~ ^[0-9]+$ && $2 -ge 1 && $2 -le 3600 ]] || { printf '{"error":"timeout 须为 1–3600 秒"}\n'; exit 1; }
      wait_timeout=$2
    fi
    ;;
  *)
    usage
    ;;
esac

bot_home=$HOME
tern_cli=tern
if [[ ${OS-} == Windows_NT ]]; then
  bot_home=${USERPROFILE:-$HOME}
  bot_home=${bot_home//\\//}
  tern_cli=tern.com
  if ! jq_bin=$(command -v jq); then
    jq_bin="$(dirname -- "${BASH_SOURCE[0]}")/lib/jq.exe"
    if [[ ! -x $jq_bin ]]; then
      printf 'botctl: install jq for Windows and add it to PATH.\n' >&2
      exit 1
    fi
  fi
  jq() { MSYS2_ARG_CONV_EXCL='*' "$jq_bin" -b "$@"; }
fi
jobs_dir="$bot_home/bots/.jobs"

read_job_status() {
  local jid=$1
  [[ $jid =~ ^[A-Za-z0-9_-]+$ ]] || { printf '{"error":"无效的 job_id"}\n'; return 1; }
  local jfile="$jobs_dir/$jid.json"
  if [[ ! -s $jfile ]]; then
    jq -cn --arg id "$jid" '{error: ("找不到任务：" + $id)}'
    return 1
  fi
  local out
  out=$(cat "$jfile")
  local count i ofile
  count=$(jq -r '.tasks | length' <<< "$out")
  for ((i=0; i<count; i++)); do
    ofile=$(jq -r --argjson idx "$i" '.tasks[$idx].output_file // empty' <<< "$out")
    if [[ -n $ofile && -s $ofile ]]; then
      if [[ ${OS-} == Windows_NT ]]; then
        # Some Windows jq builds cannot open Unicode paths. Bash opens the file.
        out=$({ printf '%s\n' "$out"; jq -Rs . < "$ofile"; } |
          jq -s --argjson idx "$i" '.[1] as $art | .[0] | .tasks[$idx] += {artifact: $art, artifact_exists: true}')
      else
        out=$(jq --argjson idx "$i" --rawfile art "$ofile" '.tasks[$idx].artifact = $art | .tasks[$idx].artifact_exists = true' <<< "$out")
      fi
    fi
  done
  printf '%s\n' "$out"
}

if [[ $op == status ]]; then
  read_job_status "$job_id_arg"
  exit $?
fi

if [[ $op == wait ]]; then
  [[ $job_id_arg =~ ^[A-Za-z0-9_-]+$ ]] || { printf '{"error":"无效的 job_id"}\n'; exit 1; }
  done_file="$jobs_dir/${job_id_arg}.done"
  limit=$(( wait_timeout * 2 ))
  for ((i=0; i<limit; i++)); do
    if [[ -f $done_file ]]; then
      reply=$(read_job_status "$job_id_arg") || exit 1
      printf '%s\n' "$reply"
      jq -e '[.tasks[]? | has("error") and .error != null] | any | not' <<< "$reply" >/dev/null || exit 3
      exit 0
    fi
    sleep 0.5
  done
  reply=$(read_job_status "$job_id_arg" 2>/dev/null || true)
  if [[ -n $reply ]]; then printf '%s\n' "$reply"; fi
  exit 124
fi

umask 077
request_dir=$(mktemp -d "$bot_home/bots/.dispatch-XXXXXXXX")
trap 'rm -rf "$request_dir"' EXIT
timeout=115
is_async=false

if [[ $op == list ]]; then
  printf '{"op":"list"}\n' > "$request_dir/request.json"
else
  gen_job_id="job-$(date +%Y%m%d%H%M%S)-${RANDOM}"
  # Exactly one JSON object; missing/null timeout means the default.
  if ! jq -sce --arg pane "${TERN_PANE-}" --argjson async_cli "$async_flag" --arg jid "$gen_job_id" '
      if length == 1 and (.[0] | type) == "object" and ((.[0].timeout | type) != "number" or (.[0].timeout | isnan | not)) then .[0] else error("bad") end
      | .op = "dispatch"
      | .async = ($async_cli or (.async == true))
      | (if .async then .job_id = (.job_id // $jid) else . end)
      | .anchor = (if $pane == "" then null else ($pane | tonumber) end)
      | del(.anchor | select(. == null))' > "$request_dir/request.json" 2>/dev/null; then
    printf '{"error":"stdin 须为单个 JSON 对象"}\n'; exit 1
  fi
  # Validate before `tern open`: once opened, tasks may start and the cleanup trap would drop their result.
  if ! timeout=$(jq -er 'if .timeout == null then 115 else .timeout end | select(type == "number" and . >= 10 and . <= 3600) | ceil' < "$request_dir/request.json"); then
    printf '{"error":"timeout 须为 10–3600 秒"}\n'; exit 1
  fi
  is_async=$(jq -r '.async // false' < "$request_dir/request.json")
fi

request_file="$request_dir/request.json"
if [[ ${OS-} == Windows_NT ]]; then
  request_file=$(cygpath -aw -- "$request_file")
  MSYS2_ARG_CONV_EXCL='*' "$tern_cli" open "$request_file"
else
  "$tern_cli" open "$request_file"
fi
if [[ $is_async == true ]]; then
  limit=120
else
  # Allow the plugin's own deadline to fire first and report per-task timeouts.
  limit=$(( (timeout + 10) * 4 ))
fi
for ((i=0; i<limit; i++)); do
  if [[ -s $request_dir/result.json ]] && reply=$(jq -ce . 2>/dev/null < "$request_dir/result.json"); then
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
