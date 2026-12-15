# 可配置 Bot 专属 Skill 集实现计划

- 日期：2026-12-15
- 目标仓库：`tern-bots`（功能实现）+ `~/bots`（各 Bot 配置落地）
- 状态：已完成（Phase 1–3 已全部落地并验收通过）

---

## 1. 背景与目标

当前 `tern-bots` 仅将 `~/bots/<name>/skills/` 作为附加 `--skill` 传入 `omp` / `pi`，没有关闭全局 Skill 自动发现。由此带来三个问题：

1. **上下文污染与误触发**：所有 10 个 Bot 每次启动都会加载全局全部 Skill（如 `herdr`、`orca-computer-use` 等），文档/需求/财务类 Bot 白白消耗上下文且可能误触发无关技能。
2. **共享技能难复用**：跨 Bot 共享的技能（如 `ego-browser`、`overseer-subworktree`）若拷贝进多个 `~/bots/<name>/skills/` 目录会产生同步漂移。
3. **缺少声明式可见性**：无法从 `bot.json` 或侧栏直观看到每个 Bot 实际启用了哪些技能，也无法及时发现 `SOUL.md` 中引用的缺失技能。

**目标**：建立「共享技能池 + Bot 私有技能 + 项目级技能 + `bot.json` 声明式装配」体系，支持按 Bot 开启严格白名单隔离，同时为后续平行扩展 `mcps`（`omp --only-mcp`）和 `readOnly` 预留统一的能力配置模型。

---

## 2. 三层技能来源与覆盖优先级

一份技能只维护一次，运行时按 Bot 动态装配，不做文件拷贝：

| 优先级 | 来源层 | 路径 | 用途 |
| --- | --- | --- | --- |
| 1（最高） | **Bot 私有技能** | `~/bots/<name>/skills/` | 角色独有 SOP（如翠花 `pr-review-checklist`、嘎子 `bot-dispatch`），默认始终加载 |
| 2 | **项目仓库技能** | `<cwd>/.agents/skills/` | 仓库自带的构建/测试/发布规范，由 `includeWorkspace` 开关控制 |
| 3（最低） | **共享技能池** | `~/bots/.skills/` → `~/.agents/skills/` | 跨 Bot 复用的公共技能（如 `ego-browser`、`overseer-subworktree`、`ux-designer`） |

- 同名技能按上述优先级**确定性去重**，只挂载最高优先级那一份。
- 支持两种技能形态（沿用现有逻辑）：目录型 `<skill>/SKILL.md` 与单文件型 `<skill>.md`。

---

## 3. 配置协议设计（向后兼容）

### 3.1 `bot.json` 新增 `skills` 字段

字段缺省时完全等价于现状（`"mode": "inherit"`），不破坏已有 Bot 配置：

```json
{
  "name": "栓子",
  "skills": {
    "mode": "allowlist",
    "include": ["ego-browser", "@qa"],
    "exclude": [],
    "includeWorkspace": true
  }
}
```

| 字段 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `mode` | `"inherit" \| "allowlist" \| "denylist"` | `"inherit"` | `inherit`：全局发现 + 私有；`allowlist`：禁用全局发现，仅加载声明项 + 私有；`denylist`：全集解析后排除 `exclude` |
| `include` | `string[]` | `[]` | `allowlist` 下生效；支持技能名、`@pack` 技能包名或绝对路径 |
| `exclude` | `string[]` | `[]` | `denylist`（或对 `@pack`/项目技能做精细剔除）下生效 |
| `includeWorkspace` | `boolean` | `true` | 是否在有 `cwd` 时附加 `<cwd>/.agents/skills/`（同名仍受 `exclude` 约束、优先级低于私有） |

### 3.2 共享角色技能包 `~/bots/skill-packs.json`（二期可选）

避免多份 `bot.json` 重复抄写相同技能列表：

```json
{
  "common": ["find-skills"],
  "engineering": ["overseer-subworktree"],
  "qa": ["ego-browser"]
}
```

- 在 `include` 中通过 `"@engineering"` 引用。
- 解析器需对嵌套 `@pack` 做 `visited` 防环，避免循环引用死循环。

---

## 4. 技术方案（精确到文件与接口）

### 4.1 `lib/bots.luau`

1. **共享池扫描**：新增 `bots.list_skill_entries(dir)` 与 `bots.discover_shared_skills()`，按固定顺序扫描 `~/bots/.skills` 和 `~/.agents/skills`（可扩展配置源目录），返回 `name -> { path, source }` 索引。
2. **核心纯函数**：新增 `bots.resolve_skills(name: string, cwd: string?, json_opt: { [string]: any }?)`，返回：
   ```luau
   export type ResolvedSkills = {
       mode: string,
       no_skills: boolean,
       paths: { string },    -- 已按优先级去重、有序的绝对路径列表
       names: { string },    -- 对应技能名，便于 UI/list 展示
       missing: { string },  -- include 中声明但未找到的技能/包名（非阻断，供告警）
   }
   ```
3. **`bots.build_command(...)` 适配**：
   - 增加可选 `cwd: string?` 参数用于解析 `includeWorkspace`。
   - **`omp`**：
     - `no_skills == true` 时追加 `--no-skills`，再对 `paths` 逐项追加 `--skill <path>`（已核对 `omp --help`：`--skill` 可重复且在 `--no-skills` 下生效）。
     - `inherit` 模式保持现有行为（仅在有私有技能时传 `--skill <bot_skills_dir>`）。
   - **`pi`**：
     - 通过环境变量 `TERN_BOT_NO_SKILLS=1` 与技能路径列表文件（写入 `launch-prompts/<ts>-<uuid>.skills`，每行一个绝对路径，避免空格/特殊字符分词问题）传给 `lib/pi-bot.sh`。
   - **`claude` / `codex`**：
     - 在注入的 prompt 上下文中显式列出允许使用的技能名及绝对路径清单。

### 4.2 `lib/pi-bot.sh`

- 若 `TERN_BOT_NO_SKILLS=1`，追加 `--no-skills`。
- 兼容旧变量 `TERN_BOT_SKILL_DIR`；新增 `TERN_BOT_SKILL_LIST_FILE`，按行 `while IFS= read -r p` 追加 `--skill "$p"`。
- **实施前前置验证**：实测一次 `pi --no-skills --skill <path>` 确认显式 `--skill` 在 `--no-skills` 下确实生效（若 Pi 行为与 OMP 不同，改为临时聚合软链目录或走 Pi 对应参数）。

### 4.3 `window.luau`

- `start_bot` 调用 `bots.build_command` 时传入实际工作目录 `cwd`。
- `botctl.sh list` 返回体中补充 `skills` 摘要（`mode`、`names`、`missing`），方便嘎子统筹或排障时一目了然。

### 4.4 `blocks/panel.luau`（二期 UI）

- Bot 详情页 Skills 区域升级为：
  - 顶部模式切换：`继承全局` / `专属白名单` / `全局排除` + `包含项目技能` 开关；
  - 「私有技能」列表（保留现有新建/编辑/删除 + `skill-check.sh` 校验）；
  - 「共享技能池」勾选列表（显示技能名、来源目录、是否启用）；
  - 「缺失告警」标签（`missing` 非空时标红提示）。

---

## 5. 分期落地步骤

### Phase 1：核心配置、装配与验证（优先做，收益最大）
1. 实测验证 `pi --no-skills --skill <dir>` 行为。
2. 在 `lib/bots.luau` 实现 `discover_shared_skills`、`resolve_skills` 并接入 `build_command`。
3. 更新 `lib/pi-bot.sh` 支持 `TERN_BOT_NO_SKILLS` 与 `TERN_BOT_SKILL_LIST_FILE`。
4. 更新 `window.luau` 透传 `cwd` 并在 `list` 中暴露技能摘要与 `missing`。
5. 在 `tests/bots_test.luau` 补全 Lune 单测：
   - `inherit` 向后兼容；
   - `allowlist` 生成 `--no-skills` + 多个 `--skill`；
   - `denylist` 过滤行为；
   - 私有 > 项目 > 共享池同名覆盖去重；
   - `missing` 技能告警与含空格路径转义；
   - `@pack` 展开与循环引用防护。
6. 运行 `./scripts/check.sh` 全部通过。

### Phase 2：`~/bots` 10 个 Bot 初版装配 + 嘎子 `SOUL.md` 瘦身
1. 将 [嘎子/SOUL.md](../../../bots/嘎子/SOUL.md) 中 `botctl.sh` 协议细节、异步回收与端到端交付 SOP 拆成嘎子私有技能 `~/bots/嘎子/skills/bot-dispatch/SKILL.md`，让常驻 `SOUL.md` 瘦身到 2KB 以内。
2. 给 10 个 Bot 配初版 `skills` 白名单（按需微调）：
   - **嘎子**：`allowlist`（私有 `bot-dispatch` + `overseer-subworktree` + `find-skills`，`includeWorkspace: true`）或 `denylist`
   - **铁柱**：`allowlist`（`overseer-subworktree`，`includeWorkspace: true`）
   - **翠花**：`allowlist`（私有 `pr-review-checklist`，`includeWorkspace: true`）
   - **小满**：`allowlist`（`ux-designer`，`includeWorkspace: true`）
   - **栓子**：`allowlist`（`ego-browser`，`includeWorkspace: true`）
   - **老蔫 / 二丫 / 大拿 / 秀兰 / 顺子**：`allowlist`（各自挂本行 1–3 个高价值技能，`includeWorkspace: false` 或按需开启）
3. 用 `omp render-system` 抽查各 Bot 启动命令最终注入的 System Prompt，确认无无关技能泄漏。

### Phase 3：侧栏 UI 与能力模型平行扩展
1. 在 `blocks/panel.luau` 实现可视化勾选面板与缺失告警。
2. 沿用同一 `{ mode, include, exclude }` 协议，平行扩展：
   - `mcps`：对接 `omp --only-mcp=<names>`；
   - `readOnly: true`：为翠花、老蔫、大拿落工具层物理只读。

---

## 6. 验收标准

- `./scripts/check.sh` 全绿（`luau-compile` / `luau-analyze` / `selene` / `stylua` / `shellcheck` / `lune` / `feishu_test.py`）。
- 实测 `omp render-system`（模拟 `allowlist` 启动参数）输出中**只出现**该 Bot 允许的技能与私有技能，全局无关技能完全消失。
- 实测 `pi` 启动带 `allowlist` 仅加载声明技能且能正常执行 `botctl.sh dispatch`。
- `bot.json` 未配置 `skills` 字段的旧 Bot 行为 100% 与改动前一致。
- `include` 写入不存在的技能名时，启动不崩溃，`botctl.sh list` / 侧栏明确报告 `missing`。
