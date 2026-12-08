#!/bin/bash
# Keep Pi account and models, but not global persona or memory hooks.
set -euo pipefail
args=(--system-prompt "${TERN_BOT_PROMPT_FILE:?}" --append-system-prompt '' --no-context-files --no-extensions)
if [[ -n ${TERN_BOT_SESSION_DIR-} ]]; then
  args+=(--session-dir "$TERN_BOT_SESSION_DIR")
fi
if [[ -n ${TERN_BOT_SESSION_ID-} ]]; then
  args+=(--session-id "$TERN_BOT_SESSION_ID")
fi
if [[ -n ${TERN_BOT_SKILL_DIR-} ]]; then
  args+=(--skill "$TERN_BOT_SKILL_DIR")
fi
if [[ -n ${TERN_BOT_REPLY_FILE-} ]]; then
  args+=(--extension "$(dirname "$0")/pi-dispatch.ts")
fi
exec pi "${args[@]}" "$@"
