#!/bin/bash
# Inherit OMP credentials unless a legacy deployment explicitly supplies an env file.
# OMP may read overlays more than once, so keep any injected credential in a private file for this launch only.
set -euo pipefail
args=()
auth_overlay=
overlay=${TERN_BOT_HINDSIGHT_CONFIG-}
# Default to the local Hindsight env so a launch that skips ~/.zprofile still authenticates; an explicit empty value opts out.
env_file=${TERN_BOT_HINDSIGHT_ENV-$HOME/hindsight/hindsight.env}
if [[ -n $overlay ]]; then
  token=
  if [[ -n $env_file && -r $env_file ]]; then
    token=$(sed -n 's/^HINDSIGHT_API_TENANT_API_KEY=//p' "$env_file" | head -n 1)
    token=${token#[\"\']}
    token=${token%[\"\']}
  fi
  if [[ -n $token ]]; then
    token=${token//\\/\\\\}
    token=${token//\"/\\\"}
    auth_overlay=$(mktemp "${TMPDIR:-/tmp}/tern-bot-hindsight.XXXXXXXX")
    trap 'rm -f -- "$auth_overlay"' EXIT
    printf 'hindsight:\n  apiToken: "%s"\n' "$token" > "$auth_overlay"
    unset token HINDSIGHT_API_TOKEN
  elif [[ -n $env_file ]]; then
    printf 'tern-bots: no tenant key in %s; using OMP credentials\n' "$env_file" >&2
  fi
  args+=(--config "$overlay")
fi
unset TERN_BOT_HINDSIGHT_CONFIG TERN_BOT_HINDSIGHT_ENV
if [[ -n $auth_overlay ]]; then
  args+=(--config "$auth_overlay")
  omp ${args[@]+"${args[@]}"} "$@" <&0 &
  child=$!
  trap 'kill -s HUP "$child" 2>/dev/null || :; exit 129' HUP
  trap 'kill -s TERM "$child" 2>/dev/null || :; exit 143' TERM
  wait "$child"
else
  exec omp ${args[@]+"${args[@]}"} "$@"
fi
