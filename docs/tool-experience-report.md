# SkyNet 工具库体验报告（初版 2026-09-21，复核 2026-11-10）

> 来源：agent（SkyNet 自身）日常使用中的主观体验 + 对 pi / opencode 的源码调研。
> **读法**：每条都标注了"当时结论 → 现状"。✅ = 已解决；⏳ = 待定；❌ = 决定不做。
> 仍在开放的摩擦记录见 `docs/tool-issues.md`（AI 维护、只留未解决项）。

## 现有工具（2026-11-10）

9 个：`read` / `write` / `edit` / `shell` / `grep` / `glob` / `ls` / `cd` / `webfetch`
（`src/tools.zig` ≈ 4.6k 行含测试）。

- **旧名别名**：`bash` → `shell`、`find` → `glob` 仍可调用（仅为历史会话/模型习惯兼容；schema 只宣传新名）
- 初版时的 7 个（read/write/edit/bash/grep/find/ls）已随 2026-10/11 的 `cd`、`webfetch` 落地和改名变化

## 做得好的（复核后仍成立）

1. **定向 edit 的精确匹配 + 唯一性断言**——严格是对的；`replace_all` 之外仍要求唯一
2. **`edits[]` 事务性多编辑**——一次调用多处替换、对**原始文件**匹配、全有或全无（初版的"设计观察"已落地）
3. **`replace_all`（2026-11）**——布尔参数（对齐 opencode），但**多一层边界安全**：嵌入更长标识符的匹配跳过并报告（opencode 会把 `foobar` 直接改成 `barbar`）
4. **`read` 的 `N: text` 行号前缀 + offset/limit + `ranges` 多窗口（2026-11）**——行号可直接喂给后续 edit
5. **`grep` 的 literal / glob / context / 正则交替**——描述已写明"多关键词用 `foo|bar`"，不再需要 shell 多模式搜索；上下文支持**非对称 `before`/`after`**（2026-11，仿 Select-String `-Context` / rg `-A -B`，`context=N` 作为对称别名保留）
6. **工具输出自动折叠**（`已折叠 N 条旧工具输出`）——长会话救命设计
7. **`shell` 超时与中断**——默认 5 分钟、`timeout_ms` 可调；Ctrl+Q 在 Linux 上杀整个进程组（含管道持有者），超时/取消不再挂死
8. **`webfetch` 原生实现（2026-10）**——系统 curl 优先（连接超时/代理隧道/证书可控）、证书策略按设置、Cloudflare 挑战自动换 UA 重试、正文 >32KB 落盘并给大纲；网络类失败按代理配置状态给出下一步提示（2026-11：已允许且已配置→重试 `use_proxy=true`；未允许/未配置→告知用户；走代理仍失败→改直连）
9. **大输出统一落盘** `data/tmp/`（`skynet-*.txt`，7 天按 mtime 清理）

## 初版"别扭的地方"——现状

### 1. `edit` 报错信息太简（当时最痛）→ ✅ 已解决（2026-09/10）

现在的失败诊断包含：最接近匹配的行号、首个差异字符的居中窗口、空白/反斜杠数量差异提示、
宽松匹配级别标记、`old_text` 首行在文件中的出现位置；`edits[]` 报错带条目索引。

### 2. `grep` 缺 `files_only`（只看文件名）→ ❌ 决定不做

pi / opencode 也都没有；需要"哪些文件提到 X"时用 `glob` + `grep` 组合已够，单参数价值低。

### 3. `read` 截断提示不完整 → ✅ 已解决（2026-09，2026-11 补齐 ranges）

已对齐 pi 的三种文案：`[Showing lines X-Y of Z. Use offset=N to continue.]`（行数/字节上限）、
单行超 50KB 单独文案；2026-11 起 `ranges` 的每个被 `limit` 截断的窗口也会附同类续读提示。

### 4. `ls` 无递归/深度选项 → ✅ 已解决（2026-09）

`depth` 参数已加；保留理由（跨平台一致性）与"观察 depth≥2 使用率"见
`docs/development.md` §2.6。

### 5. `bash` 在 Windows 的 PowerShell 引号陷阱 → ⏳ 部分缓解

- 工具已改名 `shell`（Windows 实际跑 `pwsh`、Linux 跑 `sh`，旧名"bash"名不副实）
- 描述明确告知平台差异；复杂逻辑建议写临时脚本（`tmp/`）再执行
- 2026-11 起系统提示词**禁止用 shell/脚本读写文件内容**（脚本替换失败静默是主要事故源），
  这条同时降低了踩引号坑的频率

## 初版"想要的新工具"——现状

| 工具 | 现状 |
|---|---|
| `todo` / 任务清单 | ⏳ 仍缺。**更正**：opencode 有 `todowrite`（全量替换、持久化到会话），**pi 没有**——初版写"pi/opencode 都有"是错的。成本在持久化（DB 表 + UI），宜单独设计 |
| `webfetch` | ✅ 已有原生实现（2026-10） |
| `websearch` | ⏳ 仍缺；pi 也没有，opencode 有 |
| `git` 专用工具 | ⏳ 未做；用 shell 拼 git 命令仍是引号风险点，但优先级不高 |
| `apply_patch` / 多文件补丁 | ⏳ 低优先。**更正**：opencode 的 `patch` 是**自定义 patch 文本**（add/update/delete 多文件），不是 unified diff。我们的 `edits[]` + `replace_all` 已覆盖多数单文件场景 |

## 设计观察（2026-11 复核）

初版结论：**特大批量替换（20+ 处）时 edit 需要多次调用且中途失败会留半成品，于是模型滑向
Python 脚本**；修法是"一次传多个 old/new、全有或全无"。

现状：该修法已全部落地——
1. `edits[]` 事务性（本次改动内任一失败 → 整次不写文件）；
2. `replace_all` 解决"同一文本多处出现"的重复劳动（初版只能靠脚本）；
3. 边界保护保留：`replace_all` 只替换**独立出现**的整 token，嵌入更长标识符的匹配会被跳过并在
   结果里显式报告（含行号示例，≤3 个），"扩到完整 token"的建议只在**零个可替换**时给出；
4. 由此，2026-11 的工具纪律可以把"禁止脚本改文件"写成硬规则（详见系统提示词）。

## 调研补正：pi / opencode（2026-11 复核）

### 1. edit

- **pi**：`edits[]` + 模糊匹配兜底（`normalizeForFuzzyMatch` / `usedFuzzyMatch`）仍成立；
  **没有 replace-all**（`oldText` 必须全文件唯一）
- **opencode**：初版说"报错文案与 SkyNet 一样简"已过时——现在有
  `Found N matches for oldString, but expected exactly one. Add more surrounding context..., or set replaceAll to true`；
  另有 CRLF/Unicode/行尾空白归一化兜底；"Port V1 fuzzy" TODO 已被 watcher/snapshot/LSP TODO 取代

### 2. grep

- **pi**：pattern / path / glob / ignoreCase / literal / **context** / limit（初版写"只有
  pattern/path/limit"是错的）；context 为对称参数、无上限
- **opencode**：pattern / path / include / literal / caseSensitive / limit（**无 context**）；
  输出按文件分组（`path:` + `  Line N: text`）——SkyNet 已采用同款格式
- **SkyNet（2026-11）**：`before` / `after` 非对称上下文（见上节），`context=N` 作为对称别名；
  均不钳制，受 2000 行 / 50KB 总输出上限约束；两家都没有 `files_only`

### 3. read 截断提示

pi 的三种文案与我们现状一致（已对齐）；单行超限时 pi 建议 `bash: sed -n '12p' file | head -c ...`，
我们**不推荐**用 shell 读文件（提示词硬规则），改为"显示前 50KB、无更多行"的文案。

### 4. 其他工具清单校正（2026-11）

- **opencode v2（13 个）**：edit / glob / grep / patch / question / read / shell / skill /
  subagent / todowrite / webfetch / websearch / write —— 初版列的 `lsp` / `task` 已不在
  （子代理叫 `subagent`）
- **pi（8 个）**：bash / powershell（两个按平台并存的 shell）/ edit / find / grep / ls /
  read / write —— 无 todo、无 webfetch
- **Gemini CLI（旁证）**：run_shell_command / read_file / write_file / replace(allow_multiple) /
  glob / grep_search / list_directory —— 长动词命名风格；`shell`、`grep` 的命名在生态里有先例

## 优先级与决定（2026-11-10）

| 改进 | 来源 | 状态 |
|---|---|---|
| read 截断提示（三种文案） | pi | ✅ 2026-09 |
| edit 报错诊断 | pi | ✅ 2026-09/10 |
| CRLF 容错 | opencode + pi | ✅ 2026-09 |
| edit `edits[]` 事务性 | pi | ✅ 2026-10 |
| `replace_all`（跳过嵌入匹配） | opencode 形态 + 自研边界安全 | ✅ 2026-11-10 |
| `read` ranges 多窗口 | 自研（参照 edits[] 形态） | ✅ 2026-11-10 |
| grep 输出按文件分组 | opencode | ✅ 已采用 |
| 工具改名 `shell` / `glob`（保留旧名别名） | opencode / Claude Code / Gemini | ✅ 2026-11-10 |
| `files_only` | 无人做 | ❌ 跳过 |
| `todo` 工具 | opencode | ⏳ 待定（持久化设计成本高） |
| `websearch` | opencode | ⏳ 待定 |
| `git` 专用工具 | 自研设想 | ⏳ 未计划 |
| `apply_patch` / 多文件补丁 | opencode | ⏳ 低优先 |

## 备注

- 本文已入库（`docs/tool-experience-report.md`）；`docs/development.md` §2.6 已指向本文件。
- 使用中发现的**未解决**摩擦请继续记到 `docs/tool-issues.md`（该文件只保留未解决项，
  已修条目直接删除、理由写进 commit message）。
