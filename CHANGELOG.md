# Changelog

## Unreleased

- 本地团队：保护配置与跨 Agent 权限，隔离项目和忙碌会话，新增固定、停靠与按项目确认清理。
- 异步派单：唯一任务编号、原子记录、重载恢复、可区分的等待结果及按批通知。
- 新增任务页、逻辑归档、失败项确认重试、单次模型选择和脱敏运行诊断。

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
