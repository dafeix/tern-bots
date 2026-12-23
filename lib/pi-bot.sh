#!/bin/bash
# Keep Pi account and models, but not global persona or memory hooks.
set -euo pipefail
prompt_file=${TERN_BOT_PROMPT_FILE:?}
if [[ ! -f $prompt_file || ! -r $prompt_file ]]; then
  printf 'tern-bots: cannot read Pi system prompt: %s\n' "$prompt_file" >&2
  exit 1
fi
args=(--system-prompt "$prompt_file" --append-system-prompt '' --no-context-files --no-extensions)
if [[ -n ${TERN_BOT_SESSION_DIR-} ]]; then
  args+=(--session-dir "$TERN_BOT_SESSION_DIR")
fi
if [[ -n ${TERN_BOT_SESSION_ID-} ]]; then
  args+=(--session-id "$TERN_BOT_SESSION_ID")
fi
if [[ ${TERN_BOT_NO_SKILLS-} == 1 ]]; then
  args+=(--no-skills)
fi
if [[ -n ${TERN_BOT_SKILL_LIST_FILE-} ]]; then
  if [[ ! -f $TERN_BOT_SKILL_LIST_FILE || ! -r $TERN_BOT_SKILL_LIST_FILE ]]; then
    printf 'tern-bots: cannot read Pi skill list: %s\n' "$TERN_BOT_SKILL_LIST_FILE" >&2
    exit 1
  fi
  while IFS= read -r skill_path || [[ -n $skill_path ]]; do
    if [[ -n $skill_path ]]; then
      args+=(--skill "$skill_path")
    fi
  done < "$TERN_BOT_SKILL_LIST_FILE"
elif [[ -n ${TERN_BOT_SKILL_DIR-} ]]; then
  args+=(--skill "$TERN_BOT_SKILL_DIR")
fi
if [[ ${TERN_BOT_READ_ONLY-} == 1 ]]; then
  args+=(--tools "read,grep,find,ls")
fi
if [[ ${TERN_BOT_NO_MCP-} == 1 ]]; then
  args+=(--no-mcp)
fi
if [[ -n ${TERN_BOT_REPLY_FILE-} ]]; then
  args+=(--extension "$(dirname "$0")/pi-dispatch.ts")
fi
exec pi "${args[@]}" "$@"
