#!/bin/bash
# pi-acp checks ~/.pi/pi-acp/session-map.json before its configured sessionDir.
# Scope both indexes to the Bot; pi-bot.sh restores the user's home for Pi itself.
set -euo pipefail
: "${TERN_BOT_SESSION_DIR:?}" "${PI_ACP_PI_COMMAND:?}" "${PI_CODING_AGENT_DIR:?}"
export TERN_BOT_PI_HOME=$HOME
export HOME=$PI_CODING_AGENT_DIR
exec "$TERN_BOT_PI_HOME/.local/share/tern-bots/pi-acp/node_modules/.bin/pi-acp" "$@"
