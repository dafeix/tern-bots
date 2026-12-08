#!/bin/bash
set -euo pipefail

case ${1-} in
  list|dispatch) op=$1 ;;
  *) printf 'Usage: botctl.sh list | botctl.sh dispatch < tasks.json\n' >&2; exit 2 ;;
esac
if [[ $# != 1 ]]; then exit 2; fi

umask 077
request_dir=$(mktemp -d "$HOME/bots/.dispatch-XXXXXXXX")
trap 'rm -f "$request_dir/request.json" "$request_dir/result.json" "$request_dir"/pi-*.json "$request_dir"/pi-*.json.tmp; rmdir "$request_dir"' EXIT
if [[ $op == list ]]; then
  printf '{"op":"list"}\n' > "$request_dir/request.json"
else
  jq -ce --arg pane "${TERN_PANE-}" '.op = "dispatch" | .anchor = (if $pane == "" then null else ($pane | tonumber) end) | del(.anchor | select(. == null))' > "$request_dir/request.json"
fi
tern open "$request_dir/request.json"
for ((i=0; i<480; i++)); do
  if [[ -s $request_dir/result.json ]] && reply=$(jq -ce . "$request_dir/result.json" 2>/dev/null); then
    printf '%s\n' "$reply"
    jq -e 'has("error") | not' <<< "$reply" >/dev/null
    exit
  fi
  sleep 0.25
done
printf 'Tern did not return a dispatch result. Check existing panes before retrying.\n' >&2
exit 124
