#!/bin/bash
# Start omp with the Bot's own Hindsight bank. The tenant key is read from hindsight.env at launch,
# so it never lands in bot.json, the launch command or the process arguments.
set -euo pipefail
args=()
overlay=${TERN_BOT_HINDSIGHT_CONFIG-}
bot_home=$HOME
if [[ ${OS-} == Windows_NT && -n ${USERPROFILE-} ]]; then
  bot_home=${USERPROFILE//\\//}
fi
env_file=${TERN_BOT_HINDSIGHT_ENV:-$bot_home/hindsight/hindsight.env}
if [[ -n $overlay ]]; then
  token=
  if [[ -r $env_file ]]; then
    token=$(sed -n 's/^HINDSIGHT_API_TENANT_API_KEY=//p' "$env_file" | head -n 1)
    token=${token%$'\r'}
    token=${token#[\"\']}
    token=${token%[\"\']}
  fi
  if [[ -n $token ]]; then
    export HINDSIGHT_API_TOKEN=$token
    args+=(--config "$overlay")
  else
    printf 'tern-bots: no HINDSIGHT_API_TENANT_API_KEY in %s; starting without Hindsight\n' "$env_file" >&2
  fi
fi
unset TERN_BOT_HINDSIGHT_CONFIG TERN_BOT_HINDSIGHT_ENV
exec omp ${args[@]+"${args[@]}"} "$@"
