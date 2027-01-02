# tern-bots

Tern sidebar and manager for local persona Bots in `~/bots/<name>/` and Feishu agents in the current user's roster.

## Features
- Left sidebar block (`blocks/panel.luau`) with bot status, live panes, session history, avatar customization, SOUL/MEMORY editing, and multi-bot broadcast.
- Supports `omp`, `pi`, `claude`, `codex`, and `agy` (Antigravity) agents via `lib/bots.luau`.
- CLI dispatch bridge (`botctl.sh list` / `botctl.sh dispatch`) and Carly exports (`list_bots`, `ask_bot`, `broadcast_bots`, `tidy_auto_bots`).

## 56px Bot 活动栏（macOS 实验）

在命令面板运行「Bots: 切换 56px 活动栏（实验）」后，默认仍显示 Bots 主栏。点击主栏顶部「收起」（窄面板显示 `«`），或运行「Toggle Bots Sidebar」，当前标签才显示 56px 头像栏。头像栏顶部箭头恢复该标签上次的页面；底部入口直接打开团队、飞书或任务。展开主栏立即移除头像栏、归还 56px。切换标签时各自保留状态；未打开过主栏的标签不会出现头像栏。

窄栏按团队顺序排列；点击定位当前工作区的 Bot，右键可选其他会话。存在本机头像缓存时，36px 按钮显示头像；缺图时显示名称缩写，状态点与会话数不变。

实验默认关闭，在 Tern 1.0.5 (`84aa050`) 验证。升级 Tern 后先验证再启用；同一命令可关闭实验并恢复当前标签已收起的主栏。

### 生成及热更新本机头像

从干净插件源码运行（macOS、Python 3.10+ 和 Xcode Command Line Tools）：

```sh
python3 -I -B scripts/prepare-activity-avatars.py
```

生成器只读 `~/bots`，把最多 32 张 PNG、JPEG、GIF 或 WebP 的首帧转成 42×42 像素（缩放进 30×30 显示框，兼容旧 30×30 缓存；最多 256 张表情帧，渲染侧受 34,000 canvas item 全局预算护栏保护，超预算自动降级为单帧或缩写），原子替换 `~/Library/Application Support/Tern Bots Local/activity-pixels-v1.json`（上限 6 MiB，目录 `0700`、文件 `0600`）。SVG、链接、超出 2 MiB 或 4096 像素边长限制、解码失败等均回退名称缩写。不改头像源文件。**不要把缓存放入插件目录、提交、同步或分享。** 这份缓存只读进 macOS 原生窗口中的活动栏，不注册资源，不进入 daemon catalog 或块状态；此设置不改变原 Bots 面板的头像行为。

首次集成只安装干净源码（常用配置是目录安装时，可用 `tern plugin install "$src" --force --json`；若用 `.path`，更新链接指向干净源码，再运行 `tern plugin reload tern-bots --json`）。安装会触发插件重载。只更新头像时，再运行生成器并执行：

```sh
tern plugin reload tern-bots --json
```

不用重开窗口。插件重载会重建插件块，先保存未提交的插件草稿。只想刷新当前窗口时，也可以在命令面板把活动栏关、开各一次，但这会切换原 Bots 栏。保留活动栏但隐藏头像：将缓存文件移出固定路径，再重载；要退出实验则关闭活动栏。旧的独立头像包不应再使用，也不能作为常用插件安装源。

## 本地团队与任务

- 快捷提问、带队、群发和 Carly 仅复用同项目、同窗口会话下可确认归属的空闲分块。发送失败保留输入；回执超时先核对原会话。会话菜单可固定、停靠或恢复。批量中断、清理成功的后台派单、保留所选 Bot 关闭其他空闲 Bot 应先核对名单；历史分块归属不明时跳过。
- 「任务」读取 `~/bots/.jobs`，按完整项目路径、派单人、Bot、时间、状态筛选。默认只显示未归档项，已完成超过 30 天隐藏，归档设置填 0 关闭；不删除记录或交付物。可查看回复、交付物及项目当前 Git Diff（不是任务独占差异）。原窗口可跳转、中断；OMP/Pi 有本地历史时可恢复。仅明确失败且可重试的项可确认后输入新指令，生成关联的新 ID。失联和超时先核对分块，不自动重派。
- 「归档已完成」处理当前筛选结果的所有页，仅归档成功、失败的任务。已结束但结果不明的超时、失联记录可手动选择。点「多选」逐条勾选或「跨页全选」，再确认「归档所选」。切换筛选条件会清空勾选。恢复时选「记录 → 已归档 → 多选 → 取消归档」。手动选择优先于自动归档，恢复的记录会保持可见，直至再次手动归档；不关闭分块，不改写派单记录和交付物。
- 「设置」按 Agent 显示能力和派单名单。OMP/Pi 的只读是工具限制，不是系统沙箱。Claude/Codex/AGY 不提供相同限制。AGY Bot 固定以 `--dangerously-skip-permissions`（YOLO）启动，模型列表来自 `agy models`，每次启动把人设、MEMORY 和技能写成隐藏自定义 Agent `~/.gemini/config/agents/tern-bot-<名字>.md` 并用 `--agent` 选中（空白新会话和恢复会话也生效），开启只读的 Bot 不能切到 AGY。设置里可配备用模型（`bot.json` 的 `fallbackModel`，须与默认模型不同）：OMP 会话出错时自动在主备之间互切；其他 Agent 在会话菜单「切到备用模型继续」，用另一个模型恢复同一会话并关闭原分块。备用模型也可以用另一个 Agent（`fallbackAgent`，例如 OMP 主、AGY 备）：这时不自动切换，会话菜单的切换会新开另一 Agent 的会话，首条消息带原会话最近 6 轮摘录，原分块保留。Bot 树的「新会话」是分体按钮，▾ 可选主模型、备用模型、该 Bot 最近用过的 3 个 Agent/模型，或「其他 Agent 与模型…」弹窗任选 Agent 和模型；单次选择不改 `bot.json`，只读等限制照常校验。Bot 菜单「用备用模型新建会话」让备用模型成为该会话的主模型，出错时切回原默认模型。Pi 的 MCP 空列表表示全禁用，区别于继承。手动刷新诊断只读本地 Hindsight 健康端点和 OMP 默认库的积压统计，不使用凭据，不探测自定义库或付费服务。库可读不代表当前会话已连接。

```sh
bash botctl.sh dispatch --async <<'JSON'
{"tasks":[{"bot":"铁柱","cwd":"/绝对项目路径","prompt":"任务说明","keep_pane":true}]}
JSON
bash botctl.sh status <job_id>
bash botctl.sh wait <job_id> 600
```

任务项可选 `model` 仅本次使用；异步的 `fallback_model` 只在手动重试时可选，不改默认值，不填时取 Bot 的备用模型。`status` 返回 0 表示读到记录；`wait` 返回 0 全成功、3 已结束但含非成功项、124 本次等待超时，1 表示记录不存在或不可读。异步不填 `timeout` 不设执行截止时间，显式指定为 10–3600 秒；等待超时不终止任务。成功且结果保存后才尝试关闭停靠的后台分块；`keep_pane`、手动恢复、固定、待确认或无法核实结果时保留。不要在任务或回复中提供密钥。

### 预设健康检查、独立送审与交付结论（P0）

- 团队 tab 下方常驻轻量状态行（盾牌、审查可用/受限、待验收数、阻塞数、折叠箭头），展开可直达任务详情或完整诊断弹窗；汇总不受任务页筛选和分页影响，按缓存刷新不每帧全扫。
- 「健康检查…」弹窗只读预览所有预设（`预设诊断` / `派单检查` / `交付记录`），列出岗位（`实现`/`代码审查`/`QA 验收`/`统筹`）、模型、只读降级（仅 OMP/Pi 排除写入工具并禁用 MCP 才是工具限制，非系统沙箱；含 `lsp` 或未禁用 MCP 时降级为软只读）、无备用、网关同源/未知与沿用旧路由的活动会话，不写配置、不探测付费接口。
- 独立送审须显式关联已完成的实现任务与相同变更版本（`review_of` + `version`）；同模型（忽略供应商前缀）、自动回退撞模、模型未知、回退证据不完整或要求工具只读但仅软只读时拒绝启动且不创建执行分块。可通过 `route_profile` 显式选合格一次性路线并重新检查，不修改全局默认预设或自动跨账号。只读派单禁止写入指令并使用明确禁止写入的直接回复契约。
- 任务执行状态（`succeeded` 显示为「执行已返回」）与交付结论（`审查阻塞` / `待实测` / `待确认` / `待复核` / `待核实` / `通过` / `未判定` / `无需验收`）分开记录与展示。普通问答默认 `task_type="chat"`（`无需验收`）；旧记录或损坏回执保留原文并标「未判定」。交付结论仅由可信宿主终态回执或人工确认界面写入（不保留 CLI 自证写入）。

```sh
bash botctl.sh health
bash botctl.sh check < tasks.json
```

### Bot 长期记忆

AGY 使用 Tern 的内置 ACP 聊天，请在设置中开启「以 ACP 聊天打开 Agent 命令」。关闭后运行的是原生终端界面，无法通过 ACP 接入记忆。Bot 启动 AGY 时默认经 `lib/agy-bin/agy` 串联 `~/.local/share/tern-bots/agy-omp/dist/agy-omp-darwin-arm64 --acp-proxy` 与 `lib/agy-bin/agy-upstream` 再进入 `lib/agy-bot.mjs` 与原生 `agy acp`：入口会创建一次性私有 `0700` 临时 `XDG_CONFIG_HOME`（退出自动清理，不修改外部目录）并注入 `AGY_OMP_BOT_ISOLATED=1`，由代理侧根治跳过自动覆盖显式 `--model` / `defaultMode` 并禁止修改全局 `~/.gemini/antigravity-cli/settings.json`（含 `persistActiveModelName` 与 `/orch` / `orchestrator_*` 写盘）。

新机器首次部署不能只装上游原版 `agy-omp`（启动前 5s 自检探针 `--bot-isolated-check` 若未检测到 `AGY_OMP_BOT_ISOLATED=1` 隔离补丁，会告警并自动回退直连原 `agy-bot.mjs` 链路）。按以下 4 步固定上游 `4214746a618ccb7a1976142d3edafd7838e75587`、应用本仓库补丁并编译：

```sh
brew install bun
git clone https://github.com/LinhDangDev/agy-acp-tern.git "$HOME/.local/share/tern-bots/agy-omp"
git -C "$HOME/.local/share/tern-bots/agy-omp" checkout 4214746a618ccb7a1976142d3edafd7838e75587
git -C "$HOME/.local/share/tern-bots/agy-omp" apply /path/to/tern-bots/patches/agy-omp-bot-isolated.patch
cd "$HOME/.local/share/tern-bots/agy-omp" && bun install --ignore-scripts --frozen-lockfile && bun run typecheck && bun test && bun run build && bun run smoke:release
```

非 Apple Silicon 机器（Intel Mac / Linux）产物文件名不同，可用 `TERN_BOT_AGY_OMP_BIN` 覆盖二进制路径；用 `TERN_BOT_AGY_RAW=1` 应急直连原 `agy-bot.mjs` 链路。若二进制缺失、不可执行、超时或未打隔离补丁，会在 stderr 告警并自动回退直连。新机器仍需具备原生 `agy`（已登录）、Node 22+ 与 Tern「以 ACP 聊天打开 Agent 命令」。

OMP、Pi、AGY 从 Bots 启动或恢复时使用同一个 Bot 的 `feige-<名字>` 库（`bot.json` 的 `hindsightBank` 可覆盖）。Pi 1.8 和 AGY 经 Node 22+ 访问本机 Hindsight `127.0.0.1:8888`。需要认证时给启动环境设置 `TERN_BOT_HINDSIGHT_ENV`，指向含 `HINDSIGHT_API_TENANT_API_KEY` 的私有文件。不要把密钥填进 `bot.json`。召回内容会随请求交给所选模型；正常完成的问答按轮异步提交，不回填旧历史。服务不可用时继续聊天，本轮记忆可能缺失。

Pi 需要单独注册支持 `PI_ACP_PI_COMMAND` 的 RPC 适配器。执行 `npm install --prefix "$HOME/.local/share/tern-bots/pi-acp" --ignore-scripts --save-exact pi-acp@0.0.36`，在 Tern 的自定义 Agent 新增 ID `tern-bot-pi`，命令填插件目录下 `lib/pi-acp-bot.sh` 的绝对路径，不加参数。该入口按 Bot 和工作区隔离会话索引，Pi 仍用本人的账号和模型。普通 `pi` 的设置不变；内嵌 SDK 的 `openma-pi-acp` 不会执行 Bot 的启动脚本。

## Development & Checks
Requires `luau`, `lune`, `stylua`, `selene`, `shellcheck`, Python 3.10+, and Node 22+:

```sh
./scripts/check.sh  # includes agy_entry_test, agy_memory_test, hindsight_opt_test
python3 -B tests/pi_memory_test.py  # Pi 1.8.0
```

## 飞书智能体

「团队 N」「飞书 N」切换名册来源。工具栏搜索只筛选当前名册，团队的「＋」新建本地 Bot，飞书的「＋」打开智能体搜索。飞书搜索接受 CLI 返回的 `is_agent`，由「添加」写入名册。无单聊的智能体可以添加，打开时会显示绑定提示。若飞书已经建立单聊，可再次搜索该智能体并选「更新单聊」。

飞书成员可以拖动排序。右键可以编辑 Tern 本地资料（图标或本地头像图片、别名、角色标签、备注），也可以在确认当前账号后移除。移除保留飞书单聊、消息和原有 ACP 会话映射。头像支持 2 MB 内的本地 PNG、JPEG、GIF、WebP。

展开成员可操作同一个单聊。聚焦和分屏复用活动 ACP 分块，停靠和恢复只移动 Tern 分块，关闭会结束该 Tern 分块。输入框按原生 ACP 提交，Stop 结束 Tern 本地等待。历史可读范围由飞书用户权限决定。原生 ACP 首次加载时回放近期可读消息，侧栏历史以独立窗口按游标翻页，跨页按消息 ID 去重。

多选可跨来源。仅选团队成员时沿用直接群发与带队。选择了飞书成员时，预览会列出来源、目标、当前飞书用户和完整文本，确认后逐成员直接派发。飞书只接收用户输入的文本。发送时会复核账号和目标。同一单聊的原生输入和批量派单使用相同的发送、回复关联和单聊锁。结果区显示已收到回复、未发送、已发送但未收到回复或发送结果待确认。失败项需要用户重新选择并发起。

### 注册 Tern 自定义 agent

需要本机 Tern、Python 3.10+ 和已授权用户身份的 lark-cli。适配器支持 macOS 和其他具备 `fcntl` 的 POSIX 环境，实测 Tern 版本为 0.9.51。CLI 优先使用 `~/.npm-global/bin/lark-cli`（已安装的 npm 包可直接调用内置二进制），其次查找 `PATH`。所需权限包括 `search:bot`、`im:chat:read`、`im:message:readonly`、`im:message.send_as_user` 和 `im:message`。生成一条 Tern 自定义 agent 的 JSON。

```sh
# 用 Tern 实际加载的 tern-bots 插件目录替换此路径。
plugin_dir="/absolute/path/to/tern-bots"
tern_state="${TERN_CONFIG_DIR:-$HOME/Library/Application Support/Tern}"
python3 -I "$plugin_dir/lib/feishu_bridge.py" config \
  --state-dir "$tern_state/plugin-data/tern-bots"
```

将生成的对象追加到 Tern `settings.json` 的 `agents.custom` 数组。保留现有项，确保 `id` 是 `tern-feishu`，然后让目标 Tern 实例重新读取设置。在 Linux 上分别按安装目录和 Tern 的数据目录填写路径，或用同一个 `TERN_CONFIG_DIR` 明确指定。命令和参数分字段录入，包含空格的路径各占一个参数。插件自身无需写入设置。

```json
{
  "agents": {
    "custom": [
      {
        "id": "tern-feishu",
        "name": "飞书智能体",
        "command": "/absolute/path/to/python3",
        "args": [
          "-I",
          "/absolute/path/to/tern-bots/lib/feishu_bridge.py",
          "acp",
          "--state-dir",
          "/absolute/tern-state/plugin-data/tern-bots"
        ]
      }
    ]
  }
}
```

侧栏以 `tern acp tern-feishu --resume <opaque-session-id>` 打开会话。Tern 重开形式是 `tern acp --resume tern-feishu:<opaque-session-id>`，两者都把裸会话 ID 交给 ACP `session/load`。直接用 Tern 选择通用自定义 agent 会得到没有目标的 `session/new`，需从侧栏选择成员完成绑定。插件数据目录中的 `feishu/state.sqlite3` 继续使用原有 `favorites` 和 `sessions`。v1 的显式收藏直接读取为名册，首轮按旧收藏顺序显示；资料与顺序保存到新增的 `member_details` 表。各账号按应用、租户和用户标识隔离。

要让 Tern 飞书栏和原生单聊使用独立的 lark-cli 配置档，可在该插件数据目录的 `feishu/profile` 写入一行配置档名称。先授权此配置档；设定只影响 Tern 飞书栏和原生单聊，不改变 lark-cli 默认配置。切换应用不会迁移旧收藏或会话绑定；移除该文件会恢复使用 lark-cli 当前默认配置。

每轮串行读取当前单聊的最新消息，默认最多等待 180 秒。前 30 秒每次查询间隔 2 秒，之后间隔 5 秒。命中要求发送者为所选智能体，且 CLI 的 `reply_to` 或兼容的父、根消息字段指向本轮发送 ID。仅发送无关联消息的智能体会显示等待超时。正文支持文本、富文本及卡片中的可读文本。首次加载回放最多 30 条历史中的可识别文本消息。

### 隔离验证

```sh
python3 -B tests/feishu_test.py
python3 -B tests/feishu_tern_smoke.py --tern "$(command -v tern)"
python3 -B tests/feishu_tern_smoke.py --offscreen --tern "$(command -v tern)"
```

第一条验证侧栏数据协议和 ACP stdio，第二条用真实 Tern 隔离 daemon 验证自定义参数、初次打开、重开和 fixture 发送。第三条使用 `tern serve` 在可用的离屏 GPU 上验证真实侧栏、旧收藏、拖拽、资料、ACP 布局、历史和跨栏确认。macOS 若从终端进程取不到 GPU，可以为第三条追加 `--launch-services`，用独立的 Tern.app 实例运行。两种 Tern smoke 都使用临时 HOME、插件配置、显式套接字和通过 `TERN_FEISHU_CLI` 指定的合成 CLI；发送只进入临时 fixture 日志。
