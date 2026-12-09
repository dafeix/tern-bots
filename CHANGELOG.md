# Changelog

## 0.3.0 - 2026-12-09

### Fixed
- `list_bots` Carly export missing local `out` table declaration.
- `--add-dir` only passed to agents that support it (`omp`, `claude`, `codex`).
- Stop sending persona prompt as `--prompt` when `claude`/`codex` has no user message.
- `anchor_pane` / `bot_split` fall back to `new_tab` instead of splitting the Bots sidebar when no other pane exists.
- `resume-session` / `del-session` carry bot name in action payload instead of relying on `s.sel`.
- Increase `load_session_heads` line scan from 8 to 25 lines so long Pi headers still show titles.
- Wrap `ask_bot` `cx.agents:ask` in `pcall` and make botctl dispatch claims atomic via `mkdir`.

### Added
- Engineering toolchain check script (`scripts/check.sh`: `luau-compile`, `luau-analyze`, `selene`, `stylua`, `shellcheck`, `lune`).
- Lune unit tests (`tests/bots_test.luau`) covering `build_command` and `list_sessions`.
- Shared session state helper module (`lib/session_state.luau`).
- Performance & state isolation improvements (KV write cache/debounce, panel poll signature & caching, per-launch prompt files, atomic Pi reply read/write, sidebar open ratio/focus).
