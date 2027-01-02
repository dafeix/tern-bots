# Changelog

## Unreleased

- 同一 Bot 在 OMP、Pi 和 AGY 之间切换时共用独立的 Hindsight 长期记忆。Pi 需注册专用的 `tern-bot-pi` 适配器；普通终端会话不变。

- 本地团队：保护配置与跨 Agent 权限，隔离项目和忙碌会话，新增固定、停靠与按项目确认清理。
- 异步派单：唯一任务编号、原子记录、重载恢复、可区分的等待结果及按批通知。
- 新增任务页、逻辑归档、失败项确认重试、单次模型选择和脱敏运行诊断。
- 新增主备模型：OMP 会话出错自动主备互切，其他 Agent 可手动切换并恢复同一会话；可用备用模型新建会话，异步派单默认带 Bot 备用模型。
- 备用模型可跨 Agent（`fallbackAgent`）：手动切换时新开会话并带最近对话摘录；Bot 树「新会话」改为分体按钮，可选主或备用模型。▾ 另有每个 Bot 最近 3 次单次选择，以及任选 Agent 与模型的弹窗。
- 新增 AGY（Antigravity）Agent：YOLO 启动、`agy models` 模型列表、`--conversation` 恢复与额外工作区；人设和技能通过生成的隐藏自定义 Agent 加载，空白新会话也带人设。
- AGY Bot 内部入口串联 `agy-acp-omp` 透明 ACP 代理（保留外层 `tern acp` 与底层 `lib/agy-bot.mjs`），以 `patches/agy-omp-bot-isolated.patch` 的 `AGY_OMP_BOT_ISOLATED=1` 根治隔离显式 `--model`、`defaultMode` 与全局 `~/.gemini/antigravity-cli/settings.json`，改用一次性 `0700` 临时 `XDG_CONFIG_HOME` 并退出清理，瘦身 `lib/agy-bot.mjs`（单帧隔离坏 JSON、确认 stdin EOF 后才在 `SIGTERM` 报 0），将 AGY/Hindsight Node 测试接入 `scripts/check.sh`，并支持 `TERN_BOT_AGY_OMP_BIN` 覆盖与 `TERN_BOT_AGY_RAW=1` 回退。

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
