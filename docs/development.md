# SkyNet 开发文档

面向人类开发者的：架构速览、未来计划与开发注意事项。

**文档分工**：

| 文档 | 面向 | 内容 |
|---|---|---|
| [README](../README.md) | 用户 | 入口、免责声明、已知限制 |
| [docs/user-guide.md](user-guide.md) | 用户 | 配置与指令手册 |
| [AGENTS.md](../AGENTS.md) | AI 代理 / 自动化 | 构建测试流程、mock、**契约详情** |
| [docs/zigtui-pr-plan.md](zigtui-pr-plan.md) | 维护者 | zigtui 上游 PR 专项计划 |
| 本文 | 开发者 | 架构、路线图、踩坑与设计决策 |

---

## 1. 架构速览

> **模块职责表、`main.zig` 分区地图、关键数据流（含函数名锚点）见
> [`docs/architecture.md`](architecture.md)**——本节只保留该文档未覆盖的
> 并发/渲染/持久化细节。

### 1.1 两套数据的边界（重要）

显示层 `AppState.messages`（含思考块/工具块等渲染态）与模型历史
`AppState.history`（API 消息格式）是**独立两套**，只在 finalize、排队注入、
落库/恢复处汇合。改任一路径时先想清楚另一路是否需要同步。改代码前先读
[`docs/architecture.md`](architecture.md) 的“改动连带影响”表。

### 1.2 线程与并发

- **主线程**：`draw → 排空终端事件` 循环，每轮顺带 `pumpStream / pumpCompaction /
  pollExternalUpdates`；渲染与输入不阻塞。
- **worker 线程**（每回合一个）：SSE 请求 + 工具执行；与主线程通过 `stream_buf`
  （互斥缓冲）和 `stream_events`（有序事件队列）通信；`waitDrained` 保证"正文渲染完
  再进工具阶段"的次序。
- **压缩线程**（`/compact` 或自动）：摘要流式产出，主线程渲染；`compact_status`
  0/1/2 状态机收尾。
- **数据库**：主线程与 worker 各持一条连接（WAL + `busy_timeout`）；其他进程的外部
  写入靠 `last_seen_msg_id` 增量轮询（约 500ms）。

### 1.3 渲染管线

```
drawFrame → Buffer（双缓冲，逐格 diff）
Terminal.flush → 仅输出变化单元格（SGR 合并）→ 同步输出块（DEC 2026）
             → 帧尾光标定位（pending_cursor，IME 定位用）
```

每帧终端只渲染一次；长会话的行数统计走 `messageRowCountCached`（见 3.2 契约）。

### 1.4 持久化

- `message` 表存**全部原文**（含 reasoning）；工具输出折叠**仅面向 AI**——
  DB 的 `content` 始终是全文（供导出/UI），`folded` 列记录该行已折，发给模型前换成
  stub（见 `applyLoadedMessagesWithCheckpoint` 与 `maybeFoldOldToolOutputs`）。
- `compaction` 表存 checkpoint（`summary_message_id` + `tail_start_id`）；恢复时按
  checkpoint 重建历史。
- **schema 迁移**（`schema_version = 8`）：旧库打开时**自动迁移**——
  `db.migrateIfNeeded` 先整库备份（`<db>.v{old}.bak.db` + 侧车，copyFile 只读源）
  再逐级升级（`migrations` 表里每步一个函数，**每步与 user_version 同事务**）；
  迁移后 VACUUM 回收空闲页。版本过旧（`< migration_min_version`，当前 7）
  或库比程序新则拒绝打开，由启动闸门处理：可迁移 → 提示确认后自动迁移；
  过旧 → 重命名为备份（`skynet.old.db`）后新建空库；过新 → 提示升级后退出。
  v7→v8 具体动作：加 `folded` 列 + 把存量 stub 的 content 还原为全文 + **DROP `tool_full`**。

---

## 2. 未来计划（路线图）

### 2.1 渲染性能（续）

**已落地**：① 行数缓存（`messageRowCountCached` + 绘制整条跳过）；
② **锚点滚动模型**（`anchor_msg` / `anchor_row` / `follow_tail`）——视口首行位置
  取代“距底部行数”；视口上方/下方内容变化不影响锚点指向的内容，
  “滚动不跳变”成为**结构性保证**（所有偏移补偿逻辑已删除）；
③ **加载期懒显示构建**（schema v9 + `loadSessionLazy` / `buildDisplayFromMeta`）——
  启动只读骨架元数据（覆盖索引 `idx_message_meta`）+ 尾部物化，其余建壳；
④ **窗口裁剪 + 双向回拉**（`trimWindow` / `pullHistoryAbove` / `pullHistoryBelow`）——
  锚点为中心的窗口（上下各 4 屏 + 500 条）之外的历史消息**整个丢弃**
  （连 Message 结构体），滚到边界时按 `db_id` 双向回拉一批；
⑤ **加载常数化**（`loadDisplayMetaTail` / `trimmed_above`）——启动只读**尾部 600 条**
  元数据（不再全量读+建壳再裁）；上方条数用 `COUNT(*)` 记入 `trimmed_above`，
  滚动回拉时按需补。回拉到压缩摘要行时重建黄色标题（查 compaction 记录）。

实测（真实 15.8k 行会话，ReleaseFast）：
- 加载 ~200ms（其中保留区行 ~117ms + 历史重建 ~74ms，**均受压缩保留窗口约束**
  、不随会话总规模增长；显示构建 ~23ms 已常数化）；首帧 ~1ms；启动内存 13.8MB
- 持续 PgUp 5 分钟 / 9367 次：内存 16.5 → 18.4MB（**有界，不增长**）
- 上滚到顶（4539 帧）：数组始终 ~500 条（显示层内存 ~80KB，常数）

以下为可按需启用的**后续**方案：

- **保留区行加载优化**（可选）——目前加载会读保留区全部行（~2800 条/14.7MB，
  受 `keep_recent_tokens` 约束、不随会话总规模增长）。若要再压：可改为“只读尾部
  N 行 + 其余按需”，但会改变发给模型的上下文语义（需谨慎）。
- **单条超长消息增量计行**（理论缺口）——流式追加时对整条重扫；单条几万行时才会
  有感。思路：维护"末行已用列数"的增量状态。**触发时机**：长输出流式变卡。

### 2.2 zigtui 上游协作

计划与工作流见 [docs/zigtui-pr-plan.md](zigtui-pr-plan.md)。当前状态：

- **已合并上游**：PR #38（非法 UTF-8 容错）、#39（Windows 终端还原钩子）、
  #42（宽字符支持：代理对输入 + 组件按显示宽度布局）；
- **本地已有、待移植推送**（fork 的两个独立 commit，属通用光标能力）：
  **pending cursor 帧尾定位**（修 IME 候选窗闪烁）与 **DECSCUSR 光标形状**；
- **后续候选**：bracketed paste（POSIX 接线）、Windows VT 输入（先 issue 探路）、
  模糊宽度（先 issue 探路）。skip：`width_overrides` 名单等应用层 curation 留 fork。

### 2.3 思考回传（interleaved reasoning）

**已落地（2026-10）**：部分网关在 thinking 模式下要求历史里每个 assistant 消息
都回传思考字段（DeepSeek 系为典型；缺失会 400 "reasoning_content must be passed back"）。
处理方式与 pi / opencode 一致：

- 能力表带 `interleaved` 字段（`reasoning` / `reasoning_content` / `reasoning_text`），
  生成时从 models.dev 的 `interleaved.field` 提取（只认三个已知字段名）；
- 发送时 assistant 消息带该字段：有思考发内容，没有也发空串兑底
  （opencode 注释：“Always set the field even when empty”）；未标记的模型不回传（省 token）；
- 历史两路都带 reasoning：DB 加载（`row.reasoning` → history）与 worker 实时
  （`appendAssistantTurn` 把 `job.reasoning` 带入 `job.history`）。
- **估算与发送同口径（P1）**：`messageRequestBytes` 接受 `count_reasoning` 参数，仅当当前
  模型 interleaved 非空时把 assistant 的 reasoning 计入请求量（压缩触发/保留区选择/
  记录 `tokens_before` 全部同源）。不低估、非回传模型不过估。
- **估算取大（2026-10-12）**：发请求前先估"这趟有多大"，取两种算法的较大值：账本口径
  （上次真实 usage + 增量；锚点带模型标签 `usage_anchor_key` = provider+模型哈希，模型切换
  即弃用，但"同模型换构建/换口径"拦不住）与全量字节口径（永远按"当前要发什么"算）。取大
  是因为两边各有盲区：账本过期偏低时，字节口径能照出真实大小、防漏压；字节估算偏低（英文/
  代码内容）时账本更准。修掉的问题：v15 时代会话升级后锚点"模型相符"但口径过期（66.7 万
  vs 实际 590 万）→ 不触发压缩 → 22.97MB 请求被网关掐流 → 4 连败。状态栏同口径（估算
  胜出时加 `~` 前缀）。
- **压缩（摘要）请求的思考策略（2026-10-12，对齐 pi/opencode 但带降级）**：总结时默认把
  模型的思考一起喂进去（`[thinking]` 文本段；决策依据都在里面），太大就一层层削：**剥思考
  → 工具加狠截断（2000→500 / 500→200）→ 从最老端丢消息**（上一轮摘要始终保留、至少保留
  最后一条）。预算 = 窗口按"1 token ≥ 3 字节"保守换算（如 100 万窗口 ≈ 2.95MB），给摘要
  输出留余量；摘要请求仍失败（重试耗尽）→ 剥思考重试一次。提示词：查证 pi/opencode 均无
  "思考怎么处理"指引 → 本仓库也不加；但 2026-10-13 事故复盘发现两家都有"禁止继续对话 /
  只输出摘要"指令而本仓库缺失（Sawdust 事故根因之一）→ 已补齐，并去掉 "continue working"
  字样；另加"工具禁用"指令（告知 AI 工具不可用，调用只会产生裸文本）。
  实测（卡死会话自愈）：带思考 20.8MB 超预算 → 剥思考 1.48MB（455k tokens）→ 摘要成功
  → 重建 → 58 条消息小请求 → 回复落库 ✅。
- **摘要垃圾校验（2026-10-13 事故复盘）**：模型偶尔把"写摘要"变成"继续干活"——输出假的
  工具调用/结果/思考痕迹，这里负责认出这种垃圾并拒收。规则：只查正文（思考不查，思考里
  引用这些词是常态）；反引号成对视为代码（简化 CommonMark，` 与 ``` 都由成对反引号覆盖），
  代码外统计转录痕迹（`[tool call]` / `[tool result` / DSML 标记 `<｜｜DSML｜｜` / `[thinking]`）：
  **裸出现 ≥3 次、或行首裸出现 ≥1 次**（行首 = 转录形态的强信号）→ 判续写垃圾；另加
  **长度下限**（2026-10-13 二次事故：1903 条消息的摘要只有 114 字符、仅 1 个行首标记，
  从 ≥3 规则缝里漏过）：被总结 ≥100 条时摘要 <200 字符同样判垃圾。命中 → 重试一次
  （三管齐下：定向提示 + 降思考档 + **剥思考载荷**，见下条）→ 仍垃圾则**放弃压缩（不落库）**；
  **自动路径同时中断本回合止损**（连续两次失败≈模型问题，系统通知提示用户：手动 /compact /
  换模型 / 提醒 AI 写摘要）；中途路径置 latch（本回合不再自动重试），手动/救援 force
  不受限、不中断。
- **流式早停（2026-10-13）**：不等它写完——正文边流边数，一发现是垃圾立刻掐断，别让它在
  错误方向上烧 token。用的就是上面那个扫描器的增量版（命中 ≥3 即掐流；专用信号，不按
  用户取消处理）；最终裁决仍走落库前校验，两处同一套规则。
- **无进度观察日志（2026-10-13，仅提示不中断）**：看门狗保持"任意字节=活着"的语义不变
  （保活字节会重置它——这正是 711 秒未触发的原因）；另加观察项：请求持续 **180s 没有真实
  进度**（只有保活/成本块字节）→ 记 WARN；恢复或请求终止时补一条"无进度结束（共 Xs）"。
  用途：积累"连接活着但零进度"的真实频率，再决定要不要做"无进度就切"。
- **摘要输出上限与截断处理（2026-10-13）**：给回复加"最多生成多少"的硬上限（思考也算），
  防复读机；`max_output_tokens`（config.json，**默认 0 = 不发送**，交给模型/网关自身默认
  ——网关 anthropic 路径缺省 32k、上游各有区间，实测 deepseek-v4.1-flash [1,393216]）；
  设值才发、含思考，应用值 = min(用户值, 模型表 max_out)，表标记 no_max_tokens 则不发送。
  **统一应用于对话/压缩/救援**。撞上限（finish_reason="length"）时：对话纯文本 → 保留 +
  系统通知提示；**有工具调用 → 全部判失败、不执行**（pi 同款：参数可能被截断）；压缩 →
  与垃圾同路（重试一次 → 放弃）。对"原生默认截断"同样生效。实测（网关探针）：max_tokens
  含思考（64 上限时 reasoning_tokens=64、正文 0 字）。
- **重试定向修复（2026-10-13）**：判坏后重试时多做三件事——塞一句"别再犯"的提醒、把思考档
  降到最低（更冷静）、**载荷剥思考**（第一人称思考是漂移燃料）；都只对这次重试生效、
  不持久化。① 按失败类型追加定向提示到载荷**末尾**（标记型：不要续写/工具调用裸文本，
  引用进代码块；截断型：以正文为主、避免过度思考）——放末尾是为了载荷前缀不变、提示缓存仍命中；
  ② 降思考档到模型**最低非 off 档**（未知模型不降——它支持哪些档位没数据，乱降可能踩到
  模型不认的档；已在该档/off/不在表内不降）；③ 载荷重建为不带思考版（复用降级阶梯的
  "剥思考"档位）。
- **手动压缩思考档统一（2026-10-13）**：修了个历史遗漏——手动 /compact 以前不带思考档，
  现在和对话/中途压缩一致了。两条 plan 路径（同步/异步 /compact）此前未设置
  `reasoning_effort`，现统一走 sessionThinkingEffort()（显式优先、否则全局档钳制），
  off_none / interleaved 一并同步。
- **中途压缩后显示即时刷新（2026-10-13 二次事故调查）**：状态栏占用 = max(真实用量, 估算)，
  而主线程历史要回合结束才按 checkpoint 重建——压缩后显示会卡在压缩前的 90%+（实际请求
  已缩到 28k）。修复：worker 每轮把当轮估算随 usage_update 事件带给主线程（worker_est），
  回合中显示/对话框优先用它；回合结束/切换会话清空，回退主线程口径。
- **失败救援（P2 泛化，2026-10-12；2026-10-20 收窄）**：请求怎么都失败时，先强制压缩一次再重发
  ——只救一次，防死循环（`overflow_recovery_attempted`）。**收窄后仅救“重试治不好、但压缩能
  治好”的失败**：① 错误体可识别为上下文超限（`isContextOverflowText`）；② 掐流
  （`StreamTruncated`：网关超限不给错误体、HTTP 200 后直接断流的典型症状）；③ 估算用量
  ≥ 窗口 70%（未知症状的安全网）。纯 `NetworkError`/`ServerError` 且用量不高 → **不压**、
  直接失败（2026-10-20 实测：58% 用量网络错误被旧逻辑误压，会话被白白收缩）。
  提示文案：超限 = “上下文超限：已自动压缩并重发”；掐流/高用量 = “疑似超限：…” 。
- **cmdAsk 答案兜底（2026-10-12）**：`ask` 的最终回答原本只扫本轮新增的 history 切片；
  发起前压缩会重建历史（基线失效）→ 增加按 DB 行 id 兜底（`loadMessagesAfter`）。
- **发起前自动压缩改在 worker 内异步执行（2026-10-12）**：此前 `askAI` 在主线程同步
  压缩（大会话冻结界面 30~100 秒、消息滞留输入框）→ 移除该调用，交给 worker 首轮前
  检查（界面显示"正在压缩…"气泡、输入保持可用）。

**设置页设计**（各压缩/输出开关的语义、决策与接线，2026-10-13 定稿）见
[docs/settings-design.md](settings-design.md)。

**待办（未解决）**：

- **openrouter 的 `reasoning_details` 协议**：openrouter 用结构化数组（type/text/signature）
  而非字符串字段（全库 12 个模型标 `reasoning_details`，另有 7 个 `reasoning_content`）。
  opencode 在通用 interleaved 路径里**明确排除 openrouter**（交给 AI SDK 适配层）；
  我们目前对 `reasoning_details` 类模型不回传（保持现状），`reasoning_content` 类正常回传。
  将来若直连 openrouter 遇到同类 400，需要：SSE 解析器保存结构化 reasoning（含 signature）、
  请求序列化时按 `reasoning_details` 数组回传，并做**来源感知**（签名必须同源才能回传）。
- **`interleaved: true`（boolean）**：107 个模型（bedrock/vercel 等）标记为 true，无字段名。
  opencode 同样不处理（只认 object.field）；这些走各自 SDK 适配层。
- **其他系是否该回传**：目前以 models.dev 的 `interleaved` 标记为准（约 1100+ 模型自动覆盖，
  openai/groq/mistral/xai/google 为 0——本来也不需要）。若实测发现漏标（有网关实际要求
  但 models.dev 未标），写进 `tools/model_corrections.json` 的 `interleaved` 字段即可。

### 2.4 搁置的实验（存档）

- **断流"续思交接"**：重试时不重发原请求，而是把已产出的部分思考注入为提示，让模型
  从中断处继续。**搁置原因**：无先例；模型可能无视"继续"指示而重头思考（反而更贵）。
  **重启条件**：长思考断流频繁且重试成本成痛点时，先做手动版（如 `/retry continue`）
  对照实测。注：协议层思考回传已支持（见 2.3）；但真正的"续传"仍不可能，
  整请求重发是唯一正解。

（断连重试的当前参数：2 次、2s/4s ±25%，代码常量 `stream_retry_max` /
`stream_retry_delayMs`；网关长时间抖动时调大即可。）

### 2.5 设计讨论（存档）：会话跨目录、/cd 与提示词系统

> 状态：**讨论稿，未实现；当前决策：不做**。若将来（顶不住压力/需求出现）要引入
> 目录级提示词、`/cd` 或"会话记忆 cwd"，从本节重启讨论。

**决策记录（重要，先读这个）**：

- **不做提示词系统**：不加载目录/项目级提示词文件、不做 system/项目/会话提示词的
  开与关、不做"覆盖还是追加"、不做预设模板菜单。
- **理由（作者立场，供未来被质疑时回看）**：① 配置项膨胀——这些开关"又臭又长"，
  维护与文档成本远超收益；② 现代 AI 足够聪明，不需要靠堆提示词来"教"它工作；
  ③ 提示词每轮随请求发送，白占上下文、浪费 token（还可能挤掉有用的历史）；
  ④ **工具自取胜过每轮复读**：AI 会自己用工具去读 AGENTS.md / README.md，读一遍就
  在上下文里记住了——不需要系统提示词每轮把同样的内容当复读机再念一遍。
  （推论：文档类内容的正确形态是"存在且可被发现"，不是"被注入"；若担心 AI 不知道
  去读，一条一次性的轻提示足矣，也不必每轮重发全文。）
- **提示词策略（2026-09 定案）：政策A"提示词属于程序"**——曾经启动"零提示词实验"，
  当时**搁置**（非因实验本身不佳）：彼时"提示词是否/如何落库"尚未定案，而
  **"给服务端传空串 `''` 还是什么都不传"无法在库中记录与区分**（对模型两者等价——
  空串 tokenize 为 0 token；但对"每轮提示词审计"的语义不同），先退回原状待定案。
  政策A 定案"不落库"后此阻塞已消失，**实验可随时重做**（做法：`src/main.zig` 顶部
  const 置空即可；发送侧传空串与不传等价，无需在协议层区分）。最终语义：
  ① 发送永远是源码中的最新值（随版本升级，全局一套；不做每会话/每项目配置）；
  ② **DB 不含 system 行**（写入侧从不产生，读取侧无兼容分支——旧库数据 2026-09 已全部
  清除；打开会话是纯读操作，`updateMessageContent` 这类"静默改写历史"的 API 已删除）；
  ③ 加载/重建时统一前置当前值一次（`applyLoadedMessagesWithCheckpoint` 的
  `prepend_system` 参数；增量轮询传 false，勿重复前置）；
  ④ 改提示词只影响之后的请求（老会话同样用新文；代价是该会话前缀一次性重算，之后
  重新命中——低频操作，可接受）；
  ⑤ 审计（"每轮到底发了哪版"）为将来可选项：届时以 append-only 的"变更点记录"实现
  （变更时插入一条，不复制全文）。
- **服务端机制佐证（2026-09 网络调研）**：① 协议无状态——提示词确实每轮随请求完整发送
  （OpenAI 文档：缓存的是"整个渲染后的前缀"，含 developer messages / tool definitions）；
  ② 计算侧被前缀缓存缓解——KV 状态在整个前缀逐字节匹配时按约 0.1× 计费复用（GPT-5.6+
  写入 1.25×、读取 0.1×；前缀中改一个字节则断点之后全部 miss；最小缓存门槛 1024 tokens）；
  ③ 但即使命中，提示词仍**占上下文窗口**，且 decode 阶段每个生成 token 都要对全部历史
  KV 做注意力（内存带宽成本）。故"能省则省"的立场在窗口与解码维度成立；字节层"复读"在
  缓存命中时已近乎免费（跨会话共享同一 system 时甚至全局共享命中）。
- **业界实现对照（2026-09 源码调研：pi / opencode 仓库）**：两者均**不把人设提示词落库**——
  pi 运行时把"当前 systemPrompt"补为首条消息（甚至可按轮动态求值），opencode 在请求组装时
  拼入（提示词模板按模型选择）；续聊/恢复一律取当前值。唯一落库的 system 内容是**环境类
  上下文**：opencode 的 SystemContext（cwd/日期/技能清单）以 `baseline`+快照+"世代"存库、
  压缩时换代；pi 每轮重发、不落库。即"程序拥有的是人设提示词，环境属于会话数据"这条边界
  与业界主流一致；opencode 的 epoch 机制可作下方"会话记忆环境"（方案 C）的参考实现。
- 本节其余内容 = "如果哪天要做"的完整设计存档（含争议点与备选方案），避免将来
  从零头脑风暴。

**`/cd` 指令设计（若做）**：切换当前工作目录，切换后需同时完成三件事：
1. **告知 AI 新位置**（system 或注入一条简短环境说明）；
2. **加载新目录的提示词文件**（若同时也做了提示词系统）；
3. **工具的工作目录切过去**（`job.cwd` 用新目录，工具/搜索/命令全部生效）。

争议点与备选解决方案（**作者已表态否决"配置项"路线，此处仅存档**）：
- *要不要记录上次 cd 到的目录？*（会话重开时恢复到哪）——备选：`session` 表存
  `last_cwd`，或只在内存中有效（重开回到进程 cwd）；
- *恢复会话时要不要自动 cd 过去？*——备选：自动 / 提示确认 / 不自动；
- 被否决的统一解法：**加配置项让用户自选**（如 `cd_policy: remember|current|ask`）。
  否决理由见上"决策记录"：这不值得为它新增配置面。

**问题背景**：SkyNet 的会话可在**任意目录**打开（设计动机：随手开终端 → 选会话 → 开聊，
零门槛）。但若将来支持"从工作目录向上加载项目提示词"，同一会话在不同目录打开会
得到不同的 system → 环境描述与历史事实矛盾，模型可能困惑。对照：pi/opencode 均
"会话自带 cwd"（pi 存会话文件头部 `cwd`；opencode 存 `session.location.directory`），
恢复时以会话的 cwd 为工作目录——**不是目录限制，而是"会话随身携带环境"**。

**方案对比**：

| 方案 | 内容 | 优点 | 代价 |
|---|---|---|---|
| A 动态 system | 打开会话时重建 system：当前基础提示（源码 const）+ `<environment>当前工作目录：X</environment>` + X 向上找到的项目提示词 + "历史可能发生在其他目录"说明 | 简单；复用政策A 的"加载/重建前置当前值"机制（`prepend_system`），无需新增存储 | 历史中旧目录的操作无显式标注（靠说明缓解）；system 变化时前缀缓存一次性失效（低频可接受） |
| B A + 目录切换标记 | 检测到会话在新目录打开时，往历史插一条 `[工作目录切换：A → B]` | 历史自解释 | 污染历史/显示；缓存断点变两处 |
| C 会话记 cwd（学 pi/opencode） | `session` 表加 `cwd` 列，记录创建/上次使用的目录；打开会话时以它为准（`job.cwd` 用它） | 无歧义、业界一致 | 与"任意目录打开"的初衷有张力（但见下：目录被删可优雅回退） |

**目录被删的处理（方案 C 的核心顾虑，实为一行检查）**：
pi 已实现该场景（`session-cwd.ts`）——会话 cwd 不存在时：交互模式提示
"continue in current cwd?"，非交互报错。SkyNet 推荐更轻的策略：

| 策略 | 行为 | 适合 |
|---|---|---|
| **静默回退 + toast（推荐）** | 用当前目录跑，toast "会话目录 X 不存在，已改用当前目录"；**不覆盖原记录**（网络盘/移动硬盘可能只是暂时不可用） | 懒人场景（零交互） |
| 交互确认（pi 式） | 弹选择"继续用当前目录 / 取消" | 严谨场景，但多一步 |
| 报错 | 拒绝打开该会话 | CLI 脚本 |

**SkyNet 最小落地形态（若做方案 C+A）**：
1. `session` 表加 `cwd TEXT` 列（`ALTER TABLE` 增量升级，将来由专门的迁移模块处理）；
2. 新建会话记录当前目录；打开会话时生效 cwd = 记录的目录（存在时）；
3. `job.cwd` 改为用"生效 cwd"（当前是 `main.zig` 里 `currentPathAlloc` 取进程 cwd）；工具
   与 AGENTS.md 查找都以生效 cwd 为准（查找规则建议"首个胜出"：`AGENTS.md` >
   `CLAUDE.md`，向上直到用户主目录）；
4. 目录不存在 → 回退当前目录 + toast（不覆盖记录）；`/cd` 指令改为**带全套效果**的
   手动切换（见上文 `/cd` 设计："告知 AI + 加载提示词 + 切工具目录"），此时"会话记
   cwd"只是它的持久化延伸；
5. 动态 system 的措辞补充（防历史混淆）：
   > This session may be used across multiple working directories. Operations in the
   > conversation history may have happened in other directories; always verify
   > absolute paths via tool results before assuming context.

**推荐路径（若哪天决定做）**：先 A（含措辞）；B 仅在实测发现 AI 确实混淆跨目录历史时
再加；C 与 A 互补（C 决定"在哪工作"，A 决定"知道自己在哪"），两者都做则跨目录困惑
基本消除。`/cd` 可独立于提示词系统先做（第 1、3 点不依赖提示词）。

### 2.6 工具集演进（待观察与设想）

**背景**：2026-09 对工具集做了一轮"低成本高收益"改进（`edit` 匹配失败给诊断线索、
`ls` 新增 `depth` 递归参数），并对照调研了 pi / opencode 的工具设计（详见
`docs/tool-experience-report.md`，含两家源码取证；2026-11 已按当前实现全面复核）。

**待观察：`ls depth` 的实际使用频率**

- 该参数是 SkyNet 原创——**pi 的 `ls` 只有 path/limit（非递归）、opencode 干脆没有
  `ls`**（用 `glob` 代替）；两家的"看目录树"路径是 `find`/`glob` 模式。
- 保留理由：跨平台一致性（Windows 的 `tree.com` 不支持深度限制，靠外部命令则
  Windows 用户开箱不可用——内置工具的意义正是消化平台差异）；开销极小
  （工具定义净增 ~50 token ≈ 工具定义总量的 4%、1M 上下文的 0.005%）。
- **观察点**：若长期（数月）使用中几乎不出现 `depth>=2` 调用，则考虑移除
  （同时移除描述/schema 的对应段落）。判断依据不应是直觉，而是下述统计。

**设想：工具调用的数据统计与分析**

目的：用真实数据支撑"某工具/参数该留该改"的决策，而不是拍脑袋。落点建议：

1. **日志先行（最省事）**：`tools.executeWithEnv` 入口天然拿到工具名与参数字符串
   （当前尚无任何工具调用日志）——加一行 `Log.debug` 记录"工具名 + 关键参数形状
   （如 `ls` 的 depth、`edit` 的 replace_all、`read` 的 offset/limit 是否使用）+
   结果字节数 + 是否失败"，即可零成本积累原始数据（日志已按会话分文件，见
   `src/log.zig`）。
2. **汇总视图**：将来做一个 CLI 子命令（如 `skynet stats-tools`）扫描日志/数据库，
   输出：各工具调用次数与占比、失败率、参数分布（depth 分布、grep 的 glob/literal
   使用率）、平均输出字节数——直接回答"哪些工具/参数值得保留、哪些从没人用"。
3. **与缓存统计合并**：与 `cmdStats` 的既有思路一致（数据驱动），可共用输出格式。
4. **隐私注意**：统计只记"工具名 + 参数形状"（如布尔/枚举/数值区间），**不记参数
   内容与文件路径**，避免日志变成敏感信息堆积。

**其他已知但暂缓的工具改进**（来自上述调研，按需再启）：

| 项 | 来源 | 说明 |
|---|---|---|
| `todo` 工具（跨压缩保留的任务清单） | opencode 有实现 | 需持久化（DB 表 + UI 展示），成本较高，宜单独设计 |
| `websearch` | 两家都有 | 未实现（`webfetch` 已有原生实现：系统 curl 优先 + HTML→Markdown，见 `docs/user-guide.md` 3.15） |

> **工具使用体验问题**（bug / 提示信息 / 诊断不完善 / 绕行记录）另见
> [`docs/tool-issues.md`](tool-issues.md)——由 AI 在使用中随手记录，人类按需评估改进。

**未来可讨论的点：跨 agent 工具字段兼容**

背景：各 AI 编码 agent 的 edit 工具字段命名不同——pi 用驼峰 `oldText`/`newText`，
Claude Code / Cursor / Aider 用 `old_string`/`old_str`，我们用蛇形 `old_text`/`new_text`。

**设想**：容错解析层（`prepareEditArgs`）额外接受其他命名的字段（如 pi 的驼峰），
让"从其他 agent 迁移的对话历史"或"被其他工具 prompt 过的模型"也能直接调用成功。

**为什么是"可讨论"而非"待办"**：
- 实用性有争议：模型主要按**当前**工具描述生成参数（描述里写的是 `old_text`），
  跨 agent 兼容只在"历史上下文里残留了其他工具用法"时才有价值——这种场景少见；
- 成本与风险：每多一种命名就多一份解析分支与测试；命名歧义（同时给了两种）需要额外
  裁决规则；
- 反例：pi 与 opencode **互不兼容**对方字段（两家都没做跨 agent 兼容），说明主流选择
  是"各用各的、不做兼容"。

**结论**：暂不做；若将来出现真实需求（如用户抱怨"换了 agent 后旧习惯失效"）再评估。
当前容错层只保留一种：`edits` 传成单个对象（纯格式差异，无命名歧义）。

### 2.7 生成中手动压缩（排队）——已实现（2026-09-22）

生成中按 `/compact` 不再被拒：**排队到下一个工具轮间隙执行**，与自动压缩
**同位置同函数**（`streamWorker` 循环的 `injectPendingSends` 之后）。用户可见行为：

- 排队提示 `压缩已排队，将在下一个工具轮执行`；重复触发不重复入队（`/compact N`
  的最新保留窗口生效）；间隙压缩正在执行时提示 `压缩正在进行中` 且不入队；
- 本轮未碰间隙（单轮纯回答/被取消）→ `flushPendingSends` 空闲时补执行；
- 无可压内容时不发请求（toast `上次压缩后暂无新增内容，无需压缩`）；
- 不单独加"最小 token 阈值"（`selectCompactionRange` 的 null 判据已足够）。

实现要点：`compact_queued` / `compact_queued_keep` 原子标志；`compactJobHistory`
新增 `force` 与 `keep_override` 参数；worker 用新事件 `.toast` 回传提示。
交互细节与用户说明见 `docs/user-guide.md` 3.8。

**参考：自动压缩**（未变）：工具轮间隙触发；压缩后重建 `job.history`，**AI 继续干
未完成的活**（与 pi 一致）。备选（未采纳）：对齐 pi 的"中止当前响应立刻压缩"——
立即生效但丢失 AI 正在做的活；现可用 `Ctrl+Q` 中止后再 `/compact`。

---

### 2.8 终端命令的超时与中断（bash）——已实现（2026-10-17）

shell 工具默认 **5 分钟超时**（模型可传 `timeout_ms` 调大，**不设上限**）；`Ctrl+Q`
可中断**执行中的终端命令**（不只是 AI 生成）。实现方式：

- **看门狗线程**（`bashWatchdog`，25ms 轮询）：到点或取消标志置位（worker 在工具
  执行入口把 `stream_cancel` 接给 `bash_cancel_flag`）→ 杀进程；
- **杀法两层**：① `taskkill /T /F`（System32 全路径，尽力杀整棵进程树）；
  ② 无条件 `TerminateProcess(进程句柄)` 直杀兜底（零外部依赖，"杀必达"）；
- 子进程一死 → 管道关闭 → 阻塞读立即返回 → 工具秒收尾；文案区分
  "超时（引导调大 timeout_ms）/ 被用户取消"；
- 错杀压制三件套：句柄保活（进程对象不回收 → pid 不复用）+ 杀进程持锁（worker
  清槽先于关句柄）+ taskkill 全路径。仅直系子进程保证被杀（pwsh 内联命令即覆盖
  死循环场景）；孙进程仅在 taskkill 可用的环境被清。

**两个实测坑**（详见 3.1 第 10/11 条）：std 的 timeout 对阻塞管道读无效；
受限环境里 taskkill 可能加载失败——故 TerminateProcess 兜底是必需的。

---

## 3. 开发注意事项

### 3.1 工具链陷阱（实战积累）

1. **全角/弯引号等 lookalike 字符**：中文文本里"显示相同、字节不同"的引号/标点会让
   `edit` 的精确匹配失败（已踩坑）。编辑中文文档时：先从 `read` 复制原文作为匹配串，
   或写临时脚本做替换 + 字节级校验。
2. **Zig 0.16 格式化坑**：`{d:0>3}` 对**有符号**整数会产出 `+498` 式结果——先转无符号；
   没有 `std.time.Timer`，用 `std.Io.Timestamp.now(io, .awake)`。
3. **本版 Zig 测试运行器不支持 `--test-filter`**（会 panic）：跑全量 + 输出过滤。
4. **连接被拒的 std 诊断噪音**：见 AGENTS"其他约定"——是噪音不是崩溃，勿追查；
   真正要防的是 mock 被强杀后 `test/mock_*.running` 标记残留。
5. **PowerShell 传参脆弱**：多行 Python/嵌套引号经 `-Command` 极易损坏——写
   `.py`/`.ps1` 临时文件执行，用完即删（别留在仓库）。
6. **清理进程要排除自身**：`Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match "mock_" }`，
   命令文本本身含关键字会误杀当前 shell。
7. **联网查证用 firecrawl**（本机已认证）：`firecrawl search "..." --limit 5`。
   不确定的 API/平台行为优先查官方文档或 issue，而非猜测。
8. **git 小知识**：Windows 下 `LF will be replaced by CRLF` 警告正常（仓库存 LF）；
   提交前 `zig fmt`。
9. **ConPTY 输入记录携带的是 UTF-16 码元，不是原始字节**（误判曾导致两个真实 bug，
   2026-09 修复）：conhost 的 `VtInputThread` 会先把伪控制台收到的 VT 流按 UTF-8
   解码为 UTF-16 再写入输入记录（上游源码核实）。因此 `ReadConsoleInputW` 拿到的
   `UnicodeChar` 应按码点语义处理：ASCII 码元值与字节相同可直接透传；**其余一律
   走 UTF-8 编码**（U+0080–U+00FF 也**不能**当原始字节透传，否则单字节不成序列会被
   静默丢弃）；**非 BMP 字符（emoji 等）以"前导+后继"两条记录到达**，需缓存前导
   再合并（与微软 `terminalInput.cpp` 的 `_leadingSurrogate` 同逻辑）。修复与测试见
   `libs/zigtui/src/backend/windows.zig` 的 `codeUnitToUtf8`。
10. **`std.process.run` 的 `timeout` 在 Threaded 后端对阻塞的管道读无效**
    （2026-10-16 实测：`Start-Sleep 20` + 1s 超时 → 20s 后读到 EOF 才报
    `error.Timeout`；`FileReadStreaming` 的参数结构根本没有 deadline 字段）。
    要做"真正的执行超时/中断"，只能杀进程（见 2.8），不能指望 io 超时。
11. **受限环境（`zig run` / 测试运行器）里子进程环境被裁剪**：`System32\taskkill.exe`
    会因模块解析失败（"找不到指定的模块"），`cmd /c taskkill` 还会报
    `'DOSKEY' 不是内部或外部命令`（PATH 缺 System32）——所以**不要依赖外部 exe
    完成关键动作**；有句柄就用 Win32 API 直调（如 `TerminateProcess`）。

### 3.2 必须遵守的契约（摘要，详情在 AGENTS.md）

| 契约 | 一句话 | 违反后果 |
|---|---|---|
| 消息行数缓存 | 改正文走 `msg.setContent`；新增可变字段并入缓存键 | 长会话卡顿/滚动错位 |
| 输入法光标（5 条） | 真光标 + 帧尾定位 + 主输入框禁用方块光标 + DECSCUSR | IME 组合串漂移/闪烁 |
| 日志 | 排查问题先看 `logs/` 最新文件 | 无从定位线上问题 |
| submodule | 先提交/推送 zigtui，再提交主库指针 | 指针指向不存在的提交 |
| 测试聚合 | 新模块测试要在 `main.zig` 末尾 `_ = @import` | 测试不被收集 |

### 3.3 设计决策速记（为什么这么做）

| 决策 | 理由 |
|---|---|
| worker 线程 + 事件队列 | UI 不阻塞于网络/工具；队列保序（正文先于工具） |
| 实时落库 + finalize 快路径 | 崩溃安全；finalize 只补未落库条目（`worker_persisted_max` 同步游标） |
| 折叠只改 history | DB 的 `content` 始终是全文（`folded` 列标记已折）→ 重启 UI/导出完整；请求前缀变小 |
| usage 锚点（真实 + 增量） | bytes/4 对中文低估约 35%；压缩/清史/重建立即失效防误配 |
| 双缓冲 + 同步输出 + 帧尾光标 | 每帧一次渲染（防闪烁）；IME 定位与帧同字节流（防跳变） |
| 显示/历史两套数据 | 渲染态（思考块/工具块/展开）与 API 格式解耦 |

### 3.4 内存行为说明（排查时先读这里）

长会话的内存治理见 2.1（窗口化懒加载）与以下实现（`updateMessageWindow` / `unloadMessage` /
`reloadMessage`，以及 `src/db_query.zig` 绕开 fridge session arena）。

**滚动时内存为什么会小幅波动（正常行为）**：

- **缓涨**：滚动触发消息重载（分配 `content`/`reasoning`/`md`）。Zig 的 DebugAllocator
  （`std.process.Init.gpa`）**小分配释放后留在进程内的空闲桶里复用**（桶页整页释放才归还
  OS）——这是性能优化（避免频繁系统调用），不是泄漏；
- **断崖跌**：窗口滑出视口的消息被 `unloadMessage` 卸载，释放的 `reasoning`/`content`
  常是几十 KB 的**大块**；GPA 对 `large_allocations`（≥ 页大小）走 `freeLarge` →
  `rawFree` → **真正 munmap 归还 OS** → RSS 骤降。
- **判定标准**：长时间连续滚动后 RSS **有界且收敛**（不单调增长）。

**分配器对照（实测）**：同一会话 3000 次 PgUp——Debug+GPA 稳定 ~25MB、
Debug+smp 稳定 ~25MB、**ReleaseSafe 最省（~17MB，链接 libc → `c_allocator`，
归还更激进）**。修复后三者都平稳，分配器差异不再关键。

**验证方法**：临时把入口的 `init.gpa` 换成 `std.heap.smp_allocator`（生产级，
分配/释放更接近直接向 OS 要/还）再测——GPA 的空闲桶复用会掩盖小分配的泄漏。
代价：失去 GPA 的泄漏检测（debug 构建下的双释放/越界检查），**仅用于一次性验证，不要提交**。
另一个更精确的办法：测试里包一层计数分配器（统计 live 字节），直接看"逻辑内存"是否收敛
（参考 `tmp/scripts/hold_rss.py` 的真实滚动注入脚本）。

**历史教训**（已修，勿回退）：
- `fridge` 的查询构造全部分配在 session arena（仅 `deinit` 释放），长驻进程频繁小查询
  会持续泄漏（实测 2892B/次）。所有**高频**查询必须走 `src/db_query.zig`（临时 arena）；
  新增查询时若走 `sess.raw(...).fetchAll(...)`，请评估调用频率；
- **`unloadMessage` 必须释放消息上的一切堆内存**——包括看似"小到无所谓"的
  `tool_header`（单行标题）。曾经保留它（注释称"重载时取不到"，已过时：现在
  `reloadMessage` 按 db_id 反查 assistant 行参数重算）。后果：**滚过的每条工具行
  永久驻留一份标题，RSS 随滚动线性增长**（实测 300s 连续 PgUp：24.7MB → 77MB，
  不归还；修复后稳定 25.7MB）。新增 `Message` 堆字段时同步检查卸载路径；
- 窗口化的 `updateMessageWindow` **不能**加 `isStreaming` 早退（会退化成"只重载不卸载"，
  生成中滚动内存暴涨）；
- 实时生成的消息必须回填 `db_id`（否则永不满足卸载条件，长会话只增不减）；
- **锚点模型取代了偏移补偿**（2026-10-03）：旧实现用“距底部行数 + 各处补偿”
  （流式追加/工具块重建/物化行数变化都要改 scroll_offset）。现已改为锚点
  （`anchor_msg`/`anchor_row`）+ `follow_tail`：视口上方/下方内容怎么变都不动锚点，
  **不要再引入任何“按行数差补偿”的新代码**——那说明回到了旧模型；
- **窗口裁剪的拉/裁必须不打架**：`trimWindow` 的保留条数（keep_entries=500）
  必须**大于**回拉批量（200），否则“拉进来→下一帧又被裁掉”形成死循环
  （实测：trimmed_above 卡住不增长）。回拉触发用“锚点距数组边界的**行数**”
  （`trim_pull_trigger_rows=60`），不是下标；
- **回拉时必须保存/恢复锚定态**：`materializeRowAt` 内部走 `addLoadedAssistantMessage`
  / `addUserMessageDb`，它们会置 `follow_tail = true`（“加载会话”路径的语义）。
  回拉是向头部/尾部插历史，必须保存 `follow_tail`/`anchor_msg`/`anchor_row` 再恢复，
  否则锚点被重置到尾端，与回拉互相抵消（实测表现：拉/裁死循环）；
- **裁剪边界用“保护区间”而非 db_id**：数组头部/尾部可能有 db_id == 0 的派生行
  （压缩摘要黄标题、提示行），不能以 db_id == 0 判“实时”；本轮消息区间由
  `streaming_msg_idx`/`compact_*_idx` 最小值划定；
- **懒加载壳的行高是估算值**：物化后行数可能变化。锚点模型下**无需任何补偿**
  （唯一例外：锚点所在条目自身、且变化在其锚点行之前——见 `setThoughtExpanded`）；
- **显示元数据与显示条目必须一一对应**：`buildDisplayFromMeta` 遇到批次外/缺失行时
  回退建壳（可后续物化），**不得静默跳过**——否则滚动定位与元数据错位；
- `insertMessage` 内部统一计算显示元数据（`computeDisplayMeta`）；新增写入路径时
  不要手工填 `disp_*`（会与物化形态漂移）；改“显示正文”定义时两处同改。
- **HTTP 客户端必须跨请求复用**（2026-10-03）：早期实现每次请求新建
  `std.http.Client` 并 `deinit`，且 `keep_alive = false`——每请求一次 TCP+TLS
  握手 + 重读系统 CA 证书。现由 `AI.getClient()` 懒初始化并跨请求复用
  （自带 LRU 连接池，默认 32 条）。实测对照（3 轮工具循环）：旧行为 3 条连接，
  修复后 1 条。新增 HTTP 调用点时用 `self.getClient()`，不要在请求里新建客户端；
  AI 生命周期结束时记得 `deinitClient()`（否则连接池泄漏）。

---

*维护提示：本文的路线图部分应随实现推进更新（完成的移入相应章节或删除）；踩坑经验
请直接追加到 3.1，注明触发场景。*

### 3.15 网页抓取（webfetch 工具）

AI 可以抓取 http(s) 网页阅读内容（无需任何 API key）：

- **输出**：默认把 HTML 转成紧凑 markdown（标题/链接/列表/代码块/表格），也可用
  `format=text`（纯文本）或 `format=html`（原始 HTML）；无视口脚本/样式/留言板等噪音。
- **限制**：响应体 ≤5MB；输出截断为 2000 行 / 50KB（与其它工具一致）；超时默认 30 秒、
  上限 120 秒（`timeout` 参数，单位秒）。只读。
- **兼容**：仅 http/https；自动跟随重定向（≤5 跳）；gzip/deflate/zstd 解压；伪造浏览器
  UA 以通过常见反爬检查，遇 Cloudflare 挑战（`cf-mitigated`）自动换诚实 UA 重试一次；
  非文本内容（图片/二进制）会拒绝并提示。
- 排查：日志 `[api]`/工具结果即可见抓取状态；转换器单测在 `src/html.zig`。


**代理设置（2026-10-26 简化定稿）**：设置页"网络代理"组只有四项——代理地址 + 三个开关
（AI 请求经代理 / 允许 AI 使用代理 / 允许抓取证书无效站点）。地址空 = 跟随
`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY` 环境变量；`src/proxy.zig` 的 `resolveAny` 负责解析
（地址优先、自动补 `http://`），localhost 恒直连。已移除早期设计的「代理来源」循环
（跟随环境变量/不使用/跟随系统/自定义）与 Windows 注册表读取——系统代理开关属于第二个
隐式状态，心智负担大且跨平台不可移植。main 在启动/设置变更时重建注入环境：
`tool_env`（基础环境，剔除一切代理变量，保证开关语义真实）、`tool_proxy_env`
（use_proxy=true 时）与 `ai_env`（for_ai 时）；webfetch 的所有抓取优先走系统 curl
（连接阶段超时 + CONNECT 代理都只有它可靠），std.http 仅作无 curl 时的兜底；
AI 请求仍是 std.http——https+代理直接拒绝（避免 std 的明文降级）。默认值集中在 `Config.applyProxyDefaults`，
字段默认值必须保持空串（`Config.deinit`/setter 会 `free` 旧值，非空字面量会被误 free）。
