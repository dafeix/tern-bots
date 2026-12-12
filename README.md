# tern-bots

Tern sidebar and manager for local persona Bots in `~/bots/<name>/` and Feishu agents in the current user's roster.

## Features
- Left sidebar block (`blocks/panel.luau`) with bot status, live panes, session history, avatar customization, SOUL/MEMORY editing, and multi-bot broadcast.
- Supports `omp`, `pi`, `claude`, and `codex` agents via `lib/bots.luau`.
- CLI dispatch bridge (`botctl.sh list` / `botctl.sh dispatch`) and Carly exports (`list_bots`, `ask_bot`, `broadcast_bots`, `tidy_auto_bots`).

## Windows（`win` 分支）

本地 Bot 支持 OMP；已有 Pi 会话仍可在历史列表查看，但 Pi、Claude、Codex 的 Bot 启动和恢复不受此分支支持。安装 Git for Windows，并使 `omp.exe` 对 Tern 可见。用 Git Bash 运行 `botctl.sh` 时，还需要在 `PATH` 上安装 `jq`；插件不附带可执行文件。

## Development & Checks
Requires `luau`, `lune`, `stylua`, `selene`, `shellcheck`, and Python 3.10+:

```sh
./scripts/check.sh
```

## 飞书智能体

「团队 N」「飞书 N」切换名册来源。工具栏搜索只筛选当前名册，团队的「＋」新建本地 Bot，飞书的「＋」打开智能体搜索。飞书搜索接受 CLI 返回的 `is_agent`，由「添加」写入名册。无单聊的智能体可以添加，打开时会显示绑定提示。若飞书已经建立单聊，可再次搜索该智能体并选「更新单聊」。

飞书成员可以拖动排序。右键可以编辑 Tern 本地资料（图标或本地头像图片、别名、角色标签、备注），也可以在确认当前账号后移除。移除保留飞书单聊、消息和原有 ACP 会话映射。头像支持 2 MB 内的本地 PNG、JPEG、GIF、WebP。

展开成员可操作同一个单聊。聚焦和分屏复用活动 ACP 分块，停靠和恢复只移动 Tern 分块，关闭会结束该 Tern 分块。输入框按原生 ACP 提交，Stop 结束 Tern 本地等待。历史可读范围由飞书用户权限决定。原生 ACP 首次加载时回放近期可读消息，侧栏历史以独立窗口按游标翻页，跨页按消息 ID 去重。

多选可跨来源。仅选团队成员时沿用直接群发与带队。选择了飞书成员时，预览会列出来源、目标、当前飞书用户和完整文本，确认后逐成员直接派发。飞书只接收用户输入的文本。发送时会复核账号和目标。同一单聊的原生输入和批量派单使用相同的发送、回复关联和单聊锁。结果区显示已收到回复、未发送、已发送但未收到回复或发送结果待确认。失败项需要用户重新选择并发起。

### 注册 Tern 自定义 agent

需要本机 Tern、Python 3.10+ 和已授权用户身份的 lark-cli。所需权限包括 `search:bot`、`im:chat:read`、`im:message:readonly`、`im:message.send_as_user` 和 `im:message`。

**Windows（`win` 分支）**：安装原生 Python 和 lark-cli（例如 `npm install -g @larksuite/cli`），用 lark-cli 完成用户授权后重启 Tern。插件直接运行已安装的 `python.exe` 和 `lark-cli.exe`，不会启动商店、自动安装或经 `.cmd` 转发。自定义安装可在启动 Tern 前设置指向原生可执行文件的绝对路径 `TERN_FEISHU_CLI` 和 `TERN_FEISHU_PYTHON`。把 Tern 的数据目录留在当前用户的私有目录下；Windows 依赖该目录的访问控制权限。

如果用 Python Install Manager 安装，且 `PATH` 里只有 WindowsApps 的别名，在 Tern 启动环境中设置 `TERN_FEISHU_PYTHON` 为真实解释器路径，可用 `pymanager list --format=exe` 查看已安装解释器。仅配置 ACP 不会替侧栏和分身指定解释器。

在 PowerShell 中生成 Tern 自定义 agent 的 JSON：

```powershell
$ternConfig = if ($env:TERN_CONFIG_DIR) { $env:TERN_CONFIG_DIR } else { Join-Path $env:APPDATA 'Tern' }
$pluginDir = Join-Path $ternConfig 'plugins\tern-bots'
$ternState = if ($env:TERN_CONFIG_DIR) { $env:TERN_CONFIG_DIR } else { Join-Path $env:LOCALAPPDATA 'Tern' }
$stateDir = Join-Path $ternState 'plugin-data\tern-bots'
py -3 -X utf8 -I "$pluginDir\lib\feishu_bridge.py" config --state-dir $stateDir
```

**macOS / Linux**：CLI 优先使用 `~/.npm-global/bin/lark-cli`，其次查找 `PATH`。生成配置：

```sh
# 用 Tern 实际加载的 tern-bots 插件目录替换此路径。
plugin_dir="/absolute/path/to/tern-bots"
tern_state="${TERN_CONFIG_DIR:-$HOME/Library/Application Support/Tern}"
python3 -I "$plugin_dir/lib/feishu_bridge.py" config \
  --state-dir "$tern_state/plugin-data/tern-bots"
```

将生成的对象追加到 Tern `settings.json` 的 `agents.custom` 数组。保留现有项，确保 `id` 是 `tern-feishu`，然后让目标 Tern 实例重新读取设置。在 Linux 上分别按安装目录和 Tern 的数据目录填写路径，或用同一个 `TERN_CONFIG_DIR` 明确指定。命令和参数分字段录入，包含空格的路径各占一个参数。插件自身无需写入设置。「大飞分身」的真实访问门禁默认关闭，平台调整不会替你启用监听或自动回复。

```json
{
  "agents": {
    "custom": [
      {
        "id": "tern-feishu",
        "name": "飞书智能体",
        "command": "/absolute/path/to/python3",
        "args": [
          "-X",
          "utf8",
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

每轮串行读取当前单聊的最新消息，默认最多等待 180 秒。前 30 秒每次查询间隔 2 秒，之后间隔 5 秒。命中要求发送者为所选智能体，且 CLI 的 `reply_to` 或兼容的父、根消息字段指向本轮发送 ID。仅发送无关联消息的智能体会显示等待超时。正文支持文本、富文本及卡片中的可读文本。首次加载回放最多 30 条历史中的可识别文本消息。

### 隔离验证

Windows（PowerShell）：

```powershell
py -3 -B tests/feishu_test.py
py -3 -B tests/feishu_delegate_test.py
py -3 -B tests/feishu_tern_smoke.py --tern (Get-Command tern).Source
py -3 -B tests/feishu_tern_smoke.py --window --tern (Get-Command tern).Source
```

macOS / Linux：

```sh
python3 -B tests/feishu_test.py
python3 -B tests/feishu_tern_smoke.py --tern "$(command -v tern)"
python3 -B tests/feishu_tern_smoke.py --offscreen --tern "$(command -v tern)"
```

Python 测试验证数据协议、ACP stdio 和分身收件逻辑。Tern daemon 测试验证 ACP 初次打开、重开和模拟发送；Windows 的 `--window` 打开一个隔离窗口，验证飞书侧栏、历史和分身收件箱。macOS / Linux 的 `--offscreen` 使用 `tern serve`；macOS 若从终端取不到 GPU，可追加 `--launch-services`，改用独立 Tern.app。Tern 测试都使用临时配置、独立端点和合成 CLI，不连接真实飞书。
