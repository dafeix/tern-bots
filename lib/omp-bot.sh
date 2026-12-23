#!/bin/bash
# Inherit OMP credentials unless a legacy deployment explicitly supplies an env file.
set -euo pipefail
args=()
overlay=${TERN_BOT_HINDSIGHT_CONFIG-}
env_file=${TERN_BOT_HINDSIGHT_ENV-}
if [[ -n $overlay ]]; then
  token=
  if [[ -r $env_file ]]; then
    token=$(sed -n 's/^HINDSIGHT_API_TENANT_API_KEY=//p' "$env_file" | head -n 1)
    token=${token#[\"\']}
    token=${token%[\"\']}
  fi
  if [[ -n $token ]]; then
    export HINDSIGHT_API_TOKEN=$token
  elif [[ -n $env_file ]]; then
    printf 'tern-bots: no tenant key in %s; using OMP credentials\n' "$env_file" >&2
  fi
  args+=(--config "$overlay")
fi
unset TERN_BOT_HINDSIGHT_CONFIG TERN_BOT_HINDSIGHT_ENV
exec omp ${args[@]+"${args[@]}"} "$@"
