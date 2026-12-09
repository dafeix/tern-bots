# tern-bots

Tern sidebar and manager for persona bots stored under `~/bots/<name>/` (`SOUL.md`, `MEMORY.md`, `bot.json`, `skills/`, `sessions/`).

## Features
- Left sidebar block (`blocks/panel.luau`) with bot status, live panes, session history, avatar customization, SOUL/MEMORY editing, and multi-bot broadcast.
- Supports `omp`, `pi`, `claude`, and `codex` agents via `lib/bots.luau`.
- CLI dispatch bridge (`botctl.sh list` / `botctl.sh dispatch`) and Carly exports (`list_bots`, `ask_bot`, `broadcast_bots`, `tidy_auto_bots`).

## Development & Checks
Requires `luau`, `lune`, `stylua`, `selene`, and `shellcheck`:

```sh
./scripts/check.sh
```
