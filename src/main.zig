const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tui = @import("zigtui");
const ai = @import("ai.zig");
const config_mod = @import("config.zig");
const db_mod = @import("db.zig");
const md_mod = @import("markdown.zig");
const textarea_mod = @import("textarea.zig");
const clipboard = @import("clipboard.zig");
const tools_mod = @import("tools.zig");
const context_mod = @import("context.zig");
const cli = @import("cli_args.zig");
const Log = @import("log.zig");
const paths = @import("paths.zig");
const proxy = @import("proxy.zig");
const display_mod = @import("display.zig");
const model_table = @import("model_table.zig");

/// 设置页编辑态底栏提示：Linux 终端的粘贴快捷键惯例是 Ctrl+Shift+V
/// （Ctrl+V 是 Windows 终端行为，由终端自己接管为粘贴，不会到达应用）。
const settings_edit_hint: []const u8 = if (builtin.os.tag == .windows)
    "Enter 提交 · Esc 取消 · Ctrl+A 全选 · Ctrl+V 粘贴 · ←→/Home/End 移动光标"
else
    "Enter 提交 · Esc 取消 · Ctrl+A 全选 · Ctrl+Shift+V 粘贴 · ←→/Home/End 移动光标";

// 显示文本纯函数（display.zig）——保留短名，避免大范围改调用点
const toolBlockKind = display_mod.toolBlockKind;
const extractJsonString = display_mod.extractJsonString;
const extractJsonInt = display_mod.extractJsonInt;
const extractJsonBool = display_mod.extractJsonBool;
const formatBytes = display_mod.formatBytes;
const formatToolCallLine = display_mod.formatToolCallLine;
const toolHeaderText = display_mod.toolHeaderText;
const toolRowHeader = display_mod.toolRowHeader;
const summarizeToolArgs = display_mod.summarizeToolArgs;
const capBlockBody = display_mod.capBlockBody;
const toolResultSummary = display_mod.toolResultSummary;
const toolDisplayBody = display_mod.toolDisplayBody;

// 上下文管理纯计算（context.zig）——保留短名，避免大范围改调用点
const estimateTokens = context_mod.estimateTokens;
const toolsSchemaBytes = context_mod.toolsSchemaBytes;
const messageRequestBytes = context_mod.messageRequestBytes;
const historyRequestBytesSlice = context_mod.historyRequestBytesSlice;
const isCheckpointMessage = context_mod.isCheckpointMessage;
const checkpointBody = context_mod.checkpointBody;
const wrapCheckpoint = context_mod.wrapCheckpoint;
const CompactionRange = context_mod.CompactionRange;
const selectCompactionRange = context_mod.selectCompactionRange;
const isContextOverflowText = context_mod.isContextOverflowText;
const compaction_system_prompt = context_mod.compaction_system_prompt;
const buildCompactionPayload = context_mod.buildCompactionPayload;
const buildBudgetedCompactionPayload = context_mod.buildBudgetedCompactionPayload;
const compactionPayloadBudgetBytes = context_mod.compactionPayloadBudgetBytes;
const cliTruncate = context_mod.truncateChars;
const fold_protect_bytes = context_mod.fold_protect_bytes;
const fold_min_bytes = context_mod.fold_min_bytes;
const fold_marker = context_mod.fold_marker;
const FoldScanner = context_mod.FoldScanner;

/// 系统提示词（政策A：属于程序的一部分）：每轮请求由加载/新建路径前置发送；
/// DB 不含 system 行——历史前缀只此一处定义
const system_prompt =
    "You are SkyNet, a helpful AI coding assistant with access to tools for file operations and shell commands.\n" ++
    "Guidelines:\n" ++
    "- File operations must use the built-in tools (read/write/edit/grep/glob/ls), never shell commands\n" ++
    "  or scripts: scripted replacement can work, but a non-matching pattern fails SILENTLY (no error,\n" ++
    "  no diff) and you may believe a change landed when nothing happened; encoding/quoting traps are\n" ++
    "  easy to miss. Tools give structured failures and a diff in the UI. Shell is for deleting, moving\n" ++
    "  or renaming files (no dedicated tool) and for running commands.\n" ++
    "- Edit workflow: grep to locate (prints the path, then \"Line N: text\" per hit; glob matches\n" ++
    "  read a window around those lines (ranges=[{offset,limit}]) -> edit with exact old_text. Strip\n" ++
    "  the \"N: \" prefix that read adds before using text as old_text; one edit call edits exactly\n" ++
    "  ONE file but may carry several edits[] entries. Use write for new files or full rewrites, edit\n" ++
    "  for targeted changes.\n" ++
    "- Prefer non-interactive shell commands; avoid commands that wait for input.\n" ++
    "- Context is managed automatically by the runtime: when it approaches the limit the history is\n" ++
    "  summarized and compressed, and usage drops back down. Do not estimate or announce your own\n" ++
    "  token/context budget, and never stop early or deliver half-finished work out of concern about context.\n" ++
    "- Finish the whole requested change before reporting back; do not pause for confirmation after every\n" ++
    "  small step (only when a semantic decision truly needs the user's call).\n" ++
    "- Be concise in your responses; show file paths clearly when working with files.";

/// TUI 程序：禁止标准库向终端输出日志/调试信息（否则会破坏全屏界面）
fn silentLogFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = message_level;
    _ = scope;
    _ = format;
    _ = args;
}

pub const std_options: std.Options = .{
    // error.Unexpected 会打印堆栈到 stderr（例如连接被拒绝），TUI 下必须关闭
    .unexpected_error_tracing = false,
    .logFn = silentLogFn,
};

// 崩溃时先恢复终端再打印堆栈
pub const panic = tui.panic;

const Terminal = tui.terminal.Terminal;
const Buffer = tui.render.Buffer;
const Rect = tui.render.Rect;
const Style = tui.style.Style;
const Block = tui.widgets.Block;
const Borders = tui.widgets.Borders;
const BorderSymbols = tui.widgets.BorderSymbols;
const TextInput = tui.widgets.TextInput;

const Mode = enum {
    normal,
    model_select,
    provider_models,
    provider_add,
    provider_confirm,
    compact_confirm,
    thinking_select,
    /// 设置页（/settings 或帮助菜单进入；↑↓ 选择、←→/Enter 调整、Esc 返回）
    settings,
    /// 恢复默认设置确认框（设置页内两关确认）
    settings_reset_confirm,
    preset_select,
    session_select,
    session_confirm,
    /// 会话重命名（Ctrl+R 从会话选择进入；输入框 + Enter 保存）
    session_rename,
    /// 工作目录编辑（/cwd 无参 或 帮助菜单选 cwd 进入；输入框 + Enter 切换）
    cwd_edit,
    help_select,
};

const HelpCommand = struct {
    name: []const u8,
    desc: []const u8,
};

const help_commands = [_]HelpCommand{
    .{ .name = "sessions", .desc = "打开会话选择菜单" },
    .{ .name = "models", .desc = "打开模型/提供商选择菜单" },
    .{ .name = "compact", .desc = "压缩当前会话（/compact [保留token]，默认 20000）" },
    .{ .name = "thinking", .desc = "切换思考强度（/thinking off|low|high|max）" },
    .{ .name = "settings", .desc = "设置页（输出上限 / 压缩行为开关）" },
    .{ .name = "cwd", .desc = "查看/切换会话工作目录（/cwd [路径]，无参显示当前）" },
    .{ .name = "exit", .desc = "退出程序" },
};

/// 设置页条目 id
const SettingId = enum {
    max_output_tokens,
    interleaved_mode,
    auto_compact,
    auto_compact_pct,
    keep_recent_tokens,
    compaction_thinking,
    summary_garbage_check,
    compaction_retry,
    compaction_strip_thinking,
    fold_old_tool_outputs,
    proxy_url,
    proxy_ai,
    proxy_allow_tools,
    proxy_allow_insecure,
    restore_defaults,
};

/// 设置页布局（group 非空 = 组标题行，不可选中）
const SettingsRow = struct {
    group: []const u8 = "",
    id: ?SettingId = null,
};

const settings_layout = [_]SettingsRow{
    .{ .group = "模型与输出" },
    .{ .id = .max_output_tokens },
    .{ .id = .interleaved_mode },
    .{ .group = "压缩" },
    .{ .id = .auto_compact },
    .{ .id = .auto_compact_pct },
    .{ .id = .keep_recent_tokens },
    .{ .id = .compaction_thinking },
    .{ .id = .summary_garbage_check },
    .{ .id = .compaction_retry },
    .{ .id = .compaction_strip_thinking },
    .{ .group = "上下文" },
    .{ .id = .fold_old_tool_outputs },
    .{ .group = "网络代理" },
    .{ .id = .proxy_url },
    .{ .id = .proxy_ai },
    .{ .id = .proxy_allow_tools },
    .{ .id = .proxy_allow_insecure },
    .{ .group = "操作" },
    .{ .id = .restore_defaults },
};

fn settingLabel(id: SettingId) []const u8 {
    return switch (id) {
        .max_output_tokens => "输出上限（token）",
        .interleaved_mode => "回传思考",
        .auto_compact => "自动压缩",
        .auto_compact_pct => "自动压缩阈值",
        .keep_recent_tokens => "保留窗口（token）",
        .compaction_thinking => "压缩时思考档",
        .summary_garbage_check => "摘要垃圾审核",
        .compaction_retry => "压缩失败重试",
        .compaction_strip_thinking => "压缩时剥离思考",
        .fold_old_tool_outputs => "旧工具输出折叠",
        .proxy_url => "代理地址",
        .proxy_ai => "AI 请求经代理",
        .proxy_allow_tools => "允许 AI 使用代理",
        .proxy_allow_insecure => "允许抓取证书无效站点",
        .restore_defaults => "恢复默认设置",
    };
}

/// 设置页“代理地址”标签的状态文本（探测结果，不做网络请求）
fn proxyStatusText(state: *const AppState, buf: []u8) []const u8 {
    return switch (state.proxy_probe_state) {
        .unset => "未设",
        .invalid => "无效",
        .checking => "检测中",
        .ok => std.fmt.bufPrint(buf, "{d}ms", .{@max(state.proxy_probe_ms, 0)}) catch "超时",
        .timeout => "超时",
        .failed => "失败",
    };
}

/// 设置页行标签（buf 由调用方提供；代理地址附带探测状态）
fn settingLabelText(state: *const AppState, id: SettingId, buf: []u8) []const u8 {
    const base = settingLabel(id);
    if (id != .proxy_url) return base;
    var sbuf: [24]u8 = undefined;
    const status = proxyStatusText(state, &sbuf);
    return std.fmt.bufPrint(buf, "{s}（{s}）", .{ base, status }) catch base;
}

/// 值的显示文本（buf 由调用方提供）
fn settingValueText(state: *AppState, id: SettingId, buf: []u8) []const u8 {
    return switch (id) {
        .max_output_tokens => if (state.config.max_output_tokens == 0)
            "0（默认）"
        else
            formatK(buf, state.config.max_output_tokens),
        .interleaved_mode => if (state.config.interleaved_mode.len == 0)
            "自动"
        else if (std.mem.eql(u8, state.config.interleaved_mode, "on"))
            "强制开"
        else if (std.mem.eql(u8, state.config.interleaved_mode, "off"))
            "强制关（有 400 风险）"
        else
            "自动",
        .auto_compact => if (state.config.auto_compact) "开" else "关",
        .auto_compact_pct => std.fmt.bufPrint(buf, "{d}%", .{state.config.auto_compact_pct}) catch "",
        .keep_recent_tokens => formatK(buf, state.config.keep_recent_tokens),
        .compaction_thinking => if (state.config.compaction_thinking.len == 0 or
            std.mem.eql(u8, state.config.compaction_thinking, "follow"))
            "跟随会话"
        else
            state.config.compaction_thinking,
        .summary_garbage_check => if (state.config.summary_garbage_check) "开" else "关（盲采）",
        .compaction_retry => if (state.config.compaction_retry) "开" else "关",
        .compaction_strip_thinking => if (state.config.compaction_strip_thinking.len == 0)
            "总是" // 缺省 = 总是（2026-10-16 用户定）
        else if (std.mem.eql(u8, state.config.compaction_strip_thinking, "never"))
            "从不"
        else if (std.mem.eql(u8, state.config.compaction_strip_thinking, "retry_only"))
            "仅失败重试时"
        else if (std.mem.eql(u8, state.config.compaction_strip_thinking, "always"))
            "总是"
        else
            "总是",
        .fold_old_tool_outputs => if (state.config.fold_old_tool_outputs) "开" else "关",
        .proxy_url => if (state.config.proxy_url.len == 0) "（未设置）" else state.config.proxy_url,
        .proxy_ai => if (state.config.proxy_for_ai) "开 ⚠" else "关",
        .proxy_allow_tools => if (state.config.proxy_allow_tools) "开" else "关",
        .proxy_allow_insecure => if (state.config.allow_insecure_cert) "开 ⚠" else "关",
        .restore_defaults => "Enter 确认",
    };
}

/// 设置页数字行（Enter 可键盘输入）
/// 设置页可视窗口（滚动跟随）：选中行始终可见；为顶/底指示行预留空间。
pub const SettingsWindow = struct {
    start: usize,
    count: usize,
    more_above: bool,
    more_below: bool,
};

pub fn settingsWindow(sel: usize, scroll_in: usize, avail_in: usize) SettingsWindow {
    const n: usize = settings_layout.len;
    const avail = @max(avail_in, 1);
    var start: usize = @min(scroll_in, n -| 1);
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        var rows: usize = avail;
        if (start > 0) rows -|= 1;
        if (start + rows < n) rows -|= 1;
        const count: usize = @max(rows, 1);
        if (sel < start) {
            start = sel;
            continue;
        }
        if (sel >= start + count) {
            start = sel + 1 - count;
            continue;
        }
        break;
    }
    // 选中第一个可选项时把上方组标题一起露出来
    //（否则最小滚动会把标题滚出视野，出现"第一项已选中却提示上面还有 1 项"）
    const first_selectable = comptime blk: {
        for (settings_layout, 0..) |r, i| {
            if (r.id != null) break :blk i;
        }
        break :blk 0;
    };
    if (sel == first_selectable) start = 0;
    var count: usize = avail;
    if (start > 0) count -|= 1;
    if (start + count < n) count -|= 1;
    count = @max(count, 1);
    return .{ .start = start, .count = count, .more_above = start > 0, .more_below = start + count < n };
}

fn isTextSetting(id: SettingId) bool {
    return id == .proxy_url;
}

/// 设置页编辑允许字符（文本行 = URL 字符集；数字行 = 数字/./k/K/%）
fn settingsCharAllowed(id: SettingId, c: u21) bool {
    if (isTextSetting(id)) {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == ':' or c == '/' or c == '.' or c == '-' or c == '_' or c == '+' or c == '%' or c == '@' or c == '[';
    }
    return (c >= '0' and c <= '9') or c == '.' or c == 'k' or c == 'K' or c == '%';
}

fn isNumericSetting(id: SettingId) bool {
    return switch (id) {
        .max_output_tokens, .auto_compact_pct, .keep_recent_tokens => true,
        else => false,
    };
}

/// 解析设置页数值输入：数字 + 可选一位小数 + 可选 k/K（×1000）/ %（忽略）后缀。
/// "20k" → 20000；"0.5k" → 500；"85%" → 85；空/非法 → null。
fn parseSettingNumber(raw: []const u8) ?u64 {
    var s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return null;
    var mult: u64 = 1;
    if (s[s.len - 1] == '%') {
        s = s[0 .. s.len - 1];
    } else if (s[s.len - 1] == 'k' or s[s.len - 1] == 'K') {
        mult = 1000;
        s = s[0 .. s.len - 1];
    }
    if (s.len == 0) return null;
    var int_part: u64 = 0;
    var frac: ?u64 = null;
    var seen_dot = false;
    for (s) |c| {
        if (c == '.') {
            if (seen_dot) return null;
            seen_dot = true;
            continue;
        }
        if (c < '0' or c > '9') return null;
        const d: u64 = c - '0';
        if (seen_dot) {
            if (frac != null) return null;
            frac = d;
        } else {
            int_part = int_part * 10 + d;
            if (int_part > 1_000_000_000) return null;
        }
    }
    var v = int_part * mult;
    if (frac) |f| v += f * (mult / 10);
    return v;
}

/// 在预设档位表中取“当前值的下一个”（找不到当前值 → 取第一个；wrap）
fn nextInSteps(comptime T: type, steps: []const T, cur: T) T {
    const is_str = T == []const u8;
    for (steps, 0..) |s, i| {
        const eq = if (is_str) std.mem.eql(u8, s, cur) else std.meta.eql(s, cur);
        if (eq) return steps[(i + 1) % steps.len];
    }
    return steps[0];
}

/// token 数的 k 写法（整数 k / 一位小数 k；非整百原样）
fn formatK(buf: []u8, tokens: usize) []const u8 {
    if (tokens == 0) return "0";
    if (tokens % 1000 == 0) return std.fmt.bufPrint(buf, "{d}k", .{tokens / 1000}) catch "";
    if (tokens % 100 == 0) return std.fmt.bufPrint(buf, "{d}.{d}k", .{ tokens / 1000, (tokens % 1000) / 100 }) catch "";
    if (tokens >= 100_000) return std.fmt.bufPrint(buf, "{d}k", .{(tokens + 500) / 1000}) catch "";
    return std.fmt.bufPrint(buf, "{d}", .{tokens}) catch "";
}

/// 合法思考强度（"" 表示默认不发送；表外模型也允许这些常见档位）
fn isThinkingLevel(s: []const u8) bool {
    const known = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    for (known) |k| {
        if (std.mem.eql(u8, s, k)) return true;
    }
    return false;
}

/// 未知模型的档位全集（全档位可选：表外模型让用户自行尝试；菜单会加提示）
const thinking_levels_unknown = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

/// 模型档位解析结果（供菜单/钳制/发送使用）
pub const ThinkingInfo = struct {
    /// 可选项（含 off；toggle 型为 off/high——high 即"开"）
    levels: []const []const u8,
    /// 是否命中能力表（false = 未知模型：菜单提示自行尝试，发送不钳制）
    known: bool,
    /// off 的表达方式：true = 发 reasoning_effort:"none"；false = 不发送该字段
    off_none: bool = false,
};

/// 当前档位取值结果
const ThinkingChoice = struct { level: []const u8, explicit: bool };

/// provider 的能力表键：预设 id（自定义 provider 为空 → 表查找要求模型名全局唯一）
fn providerTableId(prov: ?*const config_mod.Provider) []const u8 {
    const p = prov orelse return "";
    return p.preset;
}

/// 当前模型是否回传思考（能力表 interleaved 非空）——与 createStreamJob 的
/// `job.behavior.interleaved` 同源判定：估算计入 reasoning 的条件必须与发送逐字一致。
fn countsReasoningFor(preset: []const u8, model: []const u8) bool {
    if (model.len == 0) return false;
    const e = model_table.lookup(preset, model) orelse return false;
    return e.interleaved.len > 0;
}

/// 锚点新鲜度键：provider 名 + 模型 id 的哈希（非零）。模型一变，旧锚点（旧请求的
/// 服务端实测值）口径就不可比——弃用锚点、改走全量估算。
fn modelIdentityKey(provider_name: []const u8, model: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(provider_name);
    h.update("\x00");
    h.update(model);
    return h.final() | 1; // 保证非零（0 留作"未标注"哨兵）
}

/// 模型档位解析：用户覆盖（config.model_overrides）> 能力表 > 未知全集
fn thinkingInfoFor(config: *config_mod.Config, preset: []const u8, model: []const u8) ThinkingInfo {
    if (config.modelOverride(preset, model)) |ov| {
        if (ov.levels_len > 0) {
            return .{ .levels = ov.levelsSlice(), .known = true, .off_none = false };
        }
    }
    const e = model_table.lookup(preset, model) orelse
        return .{ .levels = &thinking_levels_unknown, .known = false, .off_none = false };
    return .{ .levels = e.levels, .known = true, .off_none = e.off_none };
}

/// 全局默认档位解析到具体模型：全局值在该模型可用集内 → 原样；否则取表内最高档
/// （"未选过强度的模型默认用它支持的最高档"；未知模型原样放行）。
/// 显示与发送共用此函数，保证两者一致。
fn resolveDefaultThinking(config: *config_mod.Config, preset: []const u8, model: []const u8, global: []const u8) []const u8 {
    if (global.len == 0) return "";
    const info = thinkingInfoFor(config, preset, model);
    if (!info.known) return global;
    for (info.levels) |lv| {
        if (std.mem.eql(u8, lv, global)) return global;
    }
    // 取该模型支持的最高档（档序中的最后一个；跳过 off——"默认档"不应解析为关闭）
    const order = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    var i = order.len;
    while (i > 0) {
        i -= 1;
        for (info.levels) |lv| {
            if (std.mem.eql(u8, lv, order[i])) return lv;
        }
    }
    return "off";
}

/// 发送前钳制（仅用于"全局默认档位"场景）：不在可用集时降档
/// （先往高找、再往低找）。未知模型不钳制（放行，用户自试）。
fn clampThinking(config: *config_mod.Config, preset: []const u8, model: []const u8, level: []const u8) []const u8 {
    if (level.len == 0) return "";
    const info = thinkingInfoFor(config, preset, model);
    if (!info.known) return level;
    for (info.levels) |lv| {
        if (std.mem.eql(u8, lv, level)) return level;
    }
    const order = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    var start: usize = 0;
    for (order, 0..) |o, i| {
        if (std.mem.eql(u8, o, level)) {
            start = i;
            break;
        }
    }
    var i = start;
    while (i < order.len) : (i += 1) {
        for (info.levels) |lv| {
            if (std.mem.eql(u8, lv, order[i])) return lv;
        }
    }
    i = start;
    while (i > 0) {
        i -= 1;
        for (info.levels) |lv| {
            if (std.mem.eql(u8, lv, order[i])) return lv;
        }
    }
    return "off";
}

/// 上下文窗口解析：模型级覆盖 > provider 级覆盖 > 能力表 > 默认 128k
fn resolveContextWindow(config: *config_mod.Config, preset: []const u8, model: []const u8, provider_opt: u64) u64 {
    if (config.modelOverride(preset, model)) |ov| {
        if (ov.context_window > 0) return ov.context_window;
    }
    if (provider_opt > 0) return provider_opt;
    if (model.len > 0) {
        if (model_table.lookup(preset, model)) |e| {
            if (e.ctx > 0) return e.ctx;
        }
    }
    return 131_072;
}

fn firstToken(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] != ' ') : (i += 1) {}
    return s[0..i];
}

fn isKnownCommand(name: []const u8) bool {
    const known = [_][]const u8{ "help", "h", "?", "models", "sessions", "compact", "thinking", "cwd", "exit" };
    for (known) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

/// 输入是否为指令：以 / 开头且首词是已知指令
fn isCommandInput(input: []const u8) bool {
    if (input.len == 0 or input[0] != '/') return false;
    return isKnownCommand(firstToken(input[1..]));
}

/// 粘贴时换行会以 Enter 事件形式到达。用事件间隔区分：
/// 粘贴是毫秒级突发，人类两次按键间隔通常远大于此阈值。
const paste_enter_threshold_ms = 20;

fn isPasteNewline(delta_ms: i64) bool {
    return delta_ms >= 0 and delta_ms < paste_enter_threshold_ms;
}

/// 编译期字节重复的本地别名（utf8.repeat 返回指向编译期常量的指针，可直接隐式转切片）。
const repeatBytes = utf8.repeat;

/// 把粘贴文本插入指定输入框（清洗非法 UTF-8，避免污染历史/请求体）；
/// 返回实际新增字节数（0 = 被拒绝：超过输入框软上限）。
/// `sel_len` = 插入前输入框的选区长度（TextInput 有选区时 insertBytes = 替换选区；
/// 调用方若已先删除选区则传 0）。基准 = before - sel_len，避免“替换更短文本”被
/// 误判为 0（2026-10-20：Ctrl+A 全选旧 key 再粘贴新 key 曾误报“超过上限”）。
fn insertPastedText(allocator: Allocator, input: anytype, text: []const u8, sel_len: usize) usize {
    const before = input.value().len;
    if (std.unicode.utf8ValidateSlice(text)) {
        input.insertBytes(text);
    } else if (ai.sanitizeUtf8(allocator, text)) |clean| {
        defer allocator.free(clean);
        input.insertBytes(clean);
    } else |_| {}
    const after = input.value().len;
    const base = before -| sel_len;
    return if (after > base) after - base else 0;
}

test "insertPastedText：选区替换/上限拒绝的返回值语义（回归：粘贴误报与下溢）" {
    var input = TextInput(256){
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
    };
    input.insertBytes("oc_sk_oldkey_0123456789_abcdef"); // 31 字节
    input.selectAll();
    // 粘贴更短文本（5 字节）替换 31 字节选区：不应下溢，且返回值 = 实际插入的 5
    const sel_len: usize = 31;
    const inserted = insertPastedText(std.testing.allocator, &input, "short", sel_len);
    try std.testing.expectEqual(@as(usize, 5), inserted); // 成功替换 → 不误报“超上限”
    try std.testing.expectEqualStrings("short", input.value());
    // 无选区再粘贴：正常返回新增字节数
    const inserted2 = insertPastedText(std.testing.allocator, &input, "er", 0);
    try std.testing.expectEqual(@as(usize, 2), inserted2);
    try std.testing.expectEqualStrings("shorter", input.value());
    // 超上限：无选区且剩余空间不够 → 返回 0（调用方据此提示“已忽略”）
    var big: [300]u8 = undefined;
    @memset(&big, 'k');
    const inserted3 = insertPastedText(std.testing.allocator, &input, &big, 0);
    try std.testing.expectEqual(@as(usize, 0), inserted3);
}

const RecentEntry = struct {
    provider: usize = 0,
    name: [128]u8 = undefined,
    len: usize = 0,
};

/// 工具块渲染类型：shell 输出 / 行号 diff（定义已迁至 display.zig）
const ToolBlockKind = display_mod.ToolBlockKind;

/// 显示条目类型（懒加载显示）：与 DB 的 disp_kind 对应（0=文本 1=调用行 2=shell 3=diff），
/// fail_line 仅存在于显示层（工具失败时的红色“↳ 失败”行，与调用行成对）。
/// 用途：① 未物化的壳按类型估算行高；② reloadMessage 按类型重建内容。
const EntryKind = enum(u8) { text = 0, call_line = 1, shell_block = 2, diff_block = 3, fail_line = 4 };

fn entryKindFromDispKind(k: i64) EntryKind {
    return switch (k) {
        1 => .call_line,
        2 => .shell_block,
        3 => .diff_block,
        else => .text,
    };
}

/// 工具行的显示条目类型：优先用落库的 disp_kind；为 0（手工构造行/旧数据）时
/// 按 tool_name 回退判定（与 computeDisplayMeta 同规则）。
fn entryKindForToolRow(row: db_mod.MessageRow) EntryKind {
    if (row.disp_kind != 0) return entryKindFromDispKind(row.disp_kind);
    if (toolBlockKind(row.tool_name)) |k| return if (k == .diff) .diff_block else .shell_block;
    return .call_line;
}

const Message = struct {
    content: []const u8 = "",
    style: Style,
    /// Markdown 解析结果（仅 AI 回复使用，为 null 时按纯文本渲染）
    md: ?[]md_mod.Line = null,
    /// 用户消息：左侧渲染粉紫色竖条
    user: bool = false,
    /// 工具块：整块 rgb(20,20,20) 背景，按类型着色（首行为标题）
    tool_block: ?ToolBlockKind = null,
    /// 工具块是否执行失败（标题行标红）
    tool_error: bool = false,
    /// 思考过程（仅展示，不进历史；落库由 finalize 负责）
    reasoning: ?[]u8 = null,
    reasoning_start_ms: i64 = 0,
    reasoning_end_ms: i64 = 0,
    /// 定格后的思考耗时（毫秒；从数据库恢复时直接使用）
    reasoning_ms: i64 = 0,
    reasoning_expanded: bool = false,
    /// 本轮思考是否已发生过"正文开始"的自动折叠（每消息一次；手动展开不受夺回）
    thought_collapsed_once: bool = false,
    /// 来源数据库行 id（0 = 实时生成/内存消息）。窗口化按需重载的键。
    db_id: i64 = 0,
    /// 内容是否驻留内存（窗口化）：false 时 content/reasoning/md 已被卸载，
    /// 仅保留行数缓存供滚动定位；滚回视口时按 db_id 从库里重新加载。
    content_loaded: bool = true,
    /// 显示条目类型（DB 来源消息）：物化与重载的分支依据（见 reloadMessage）。
    entry_kind: EntryKind = .text,
    /// 懒加载壳（从未物化）：true 时行数按 estimateShellRows 估算（宽度相关）；
    /// 物化后置 false，之后的卸载走“冻结真实行数”（与窗口化既有行为一致）。
    is_shell: bool = false,
    /// 壳的行高估算输入：显示正文字节数 / 逻辑行数 / 是否有思考块
    shell_bytes: u32 = 0,
    shell_lines: u32 = 0,
    shell_thought: bool = false,
    /// 工具块首行标题（窗口化重载时与 capBlockBody 重新拼回 content）。
    /// 实时路径与物化后的卸载都保留它（省一次参数反查）；
    /// 壳消息为空：重载时按 db_id 反查最近的 assistant 行参数生成。
    tool_header: []const u8 = "",
    /// 行数缓存：drawMessages 每帧需要全部消息的行数，长会话下逐字符重算
    /// 会把输入/框选响应拖到不可用。缓存键 = 宽度 + 展开态 + 正文/思考字节数：
    /// 内容增改（各 append* 都是重新分配）、宽度变化、展开切换都会自动失效；
    /// 字节数不变的内容替换（replaceDisplayMessage）需显式调用 invalidateRowCount。
    /// row_count_width == 0 表示无效。
    row_count: usize = 0,
    row_count_width: usize = 0,
    row_count_expanded: bool = false,
    row_count_content_len: usize = 0,
    row_count_reasoning_len: usize = 0,

    /// 替换正文：接管 `owned` 所有权（须独立分配，不能是旧 content 的切片），
    /// 释放旧值并**无条件**失效行数缓存（等长替换也不会漏）。
    /// markdown 解析等关联状态由调用方在同一处维护（见 appendStreamChunk 等）。
    /// 新增"创建后可变且影响行数"的字段时，须同时并入 messageRowCountCached 的缓存键。
    fn setContent(msg: *Message, allocator: std.mem.Allocator, owned: []const u8) void {
        if (msg.content.len > 0) allocator.free(msg.content);
        msg.content = owned;
        msg.row_count_width = 0;
    }
};

/// 思考块可点击行（用于鼠标展开/折叠）
const ThoughtRow = struct {
    y: u16,
    msg: usize,
};

const max_thought_rows = 64;

// ── 文本选择（内容坐标锚定）──

const SelPoint = struct {
    msg: usize = 0,
    /// 该消息内的内容来源（思考内容排在正文之前）
    source: SelSource = .content,
    off: usize = 0,
};

/// 选区内容的来源：思考块 / 正文
const SelSource = enum(u8) { reasoning, content };

/// 非内容片段的偏移哨兵（如表格边框/填充空格）
const sel_no_off = std.math.maxInt(usize);

const SelSegment = struct {
    text: []const u8,
    /// 消息内容内的字节偏移；sel_no_off 表示不在内容中
    off: usize = sel_no_off,
    x: u16 = 0,
    width: u16 = 0,
};

const sel_segments_per_row = 32;

const SelRow = struct {
    y: u16 = 0,
    msg: usize = 0,
    source: SelSource = .content,
    segs: [sel_segments_per_row]SelSegment = undefined,
    seg_count: u8 = 0,
};

/// 选区所属区域（不允许跨区选择）
const SelArea = enum { messages, input };

/// 输入框可视行的映射（输入内容在缓冲内是连续的，故只需字节范围）
const InputSelRow = struct {
    y: u16 = 0,
    start: usize = 0,
    end: usize = 0,
    x: u16 = 0,
};

const max_input_sel_rows = 16;

/// 表单字段的屏幕行（绘制时记录，供鼠标坐标 → 字段/偏移映射）
const ProviderFormRow = struct {
    y: u16 = 0,
    x: u16 = 0,
    field: usize = 0,
};

const max_sel_rows = 128;

/// 用于排序的（消息, 来源）位置；思考内容排在正文之前
const PartPos = struct {
    msg: usize,
    source: SelSource,
};

fn partLess(a: PartPos, b: PartPos) bool {
    if (a.msg != b.msg) return a.msg < b.msg;
    return @backingInt(a.source) < @backingInt(b.source);
}

fn partEql(a: PartPos, b: PartPos) bool {
    return a.msg == b.msg and a.source == b.source;
}

fn selPointPos(p: SelPoint) PartPos {
    return .{ .msg = p.msg, .source = p.source };
}

fn selPointLess(a: SelPoint, b: SelPoint) bool {
    return partLess(selPointPos(a), selPointPos(b)) or
        (partEql(selPointPos(a), selPointPos(b)) and a.off < b.off);
}

fn orderSelPoints(a: SelPoint, b: SelPoint) [2]SelPoint {
    if (selPointLess(a, b)) return .{ a, b };
    return .{ b, a };
}

/// 跨消息/跨来源提取选中文本（两个端点自动排序，偏移会裁剪到内容长度内）
fn extractSelectionText(
    allocator: std.mem.Allocator,
    contents: []const []const u8,
    reasonings: []const []const u8,
    a: SelPoint,
    b: SelPoint,
) ![]u8 {
    const lo_hi = orderSelPoints(a, b);
    const lo = lo_hi[0];
    const hi = lo_hi[1];
    const lo_pos = selPointPos(lo);
    const hi_pos = selPointPos(hi);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var mi = lo.msg;
    while (mi <= hi.msg) : (mi += 1) {
        if (mi >= contents.len) break;
        // 每条消息内的顺序：思考内容 → 正文
        const sources = [_]SelSource{ .reasoning, .content };
        for (sources) |src| {
            const pos: PartPos = .{ .msg = mi, .source = src };
            if (partLess(pos, lo_pos) or partLess(hi_pos, pos)) continue;
            const src_text: []const u8 = switch (src) {
                .reasoning => if (mi < reasonings.len) reasonings[mi] else "",
                .content => contents[mi],
            };
            const start: usize = if (partEql(pos, lo_pos)) @min(lo.off, src_text.len) else 0;
            const end: usize = if (partEql(pos, hi_pos)) @min(hi.off, src_text.len) else src_text.len;
            if (end <= start) continue;
            if (out.items.len > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, src_text[start..end]);
        }
    }
    return out.toOwnedSlice(allocator);
}

// UTF-8 解码统一到 src/utf8.zig（此前 main/markdown/textarea 各有一份相同实现）
const utf8 = @import("utf8.zig");
const Utf8Char = utf8.Decoded;
const decodeUtf8At = utf8.decodeAt;

/// 片段内列偏移 → 字节偏移
fn offsetInSegment(seg: SelSegment, col_off: u16) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < seg.text.len) {
        const dec = decodeUtf8At(seg.text, i);
        const w: usize = tui.render.codepointWidth(dec.cp);
        if (w > 0 and col + w > col_off) return i;
        col += w;
        i += dec.len;
    }
    return seg.text.len;
}

/// 文本区间内列偏移 → 绝对字节偏移
fn offsetInRange(text: []const u8, start: usize, end: usize, col_off: u16) usize {
    var col: usize = 0;
    var i = start;
    while (i < end) {
        const dec = decodeUtf8At(text, i);
        const w: usize = tui.render.codepointWidth(dec.cp);
        if (w > 0 and col + w > col_off) return i;
        col += w;
        i += dec.len;
    }
    return end;
}

/// 输入框选中内容 = 输入缓冲的字节切片（两端自动排序、越界裁剪）
fn extractInputSelection(text: []const u8, a: usize, b: usize) []const u8 {
    const x = @min(a, text.len);
    const y = @min(b, text.len);
    const lo = @min(x, y);
    const hi = @max(x, y);
    return text[lo..hi];
}

// 思考块显示模式：暂硬编码 auto（思考时流式展开，思考完成后自动折叠），后续接入配置

/// 输入框软上限在 textarea.zig（max_input_bytes，8MB 动态缓冲）
/// 外部写入轮询间隔（毫秒）
const external_poll_interval_ms = 500;

/// 每帧最多处理的事件数（防止输入洪峰饿死重绘；超出部分留到下一帧）
const max_events_per_frame: usize = 1024;

/// 生成中可排队等待发送的消息上限（防止连打堆积）
const max_pending_sends: usize = 32;

/// 排队消息类型：用户消息（作为新回合/工具轮边界注入，会触发生成）
/// 与系统通知（仅告知，不触发生成）
const PendingKind = enum { user, notice };

const PendingSend = struct {
    kind: PendingKind,
    text: []u8,
};

/// 输入框标题的"进行中"旋转动画（盲文帧），按当前时间推导，无需额外状态
const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const spinner_period_ms: i64 = 90;

/// 取当前应当显示的 spinner 帧（纯函数：由时刻推导，便于测试）
fn spinnerFrame(now_ms: i64) []const u8 {
    const idx: usize = @intCast(@mod(@divFloor(now_ms, spinner_period_ms), spinner_frames.len));
    return spinner_frames[idx];
}

/// 输入框标题：空闲 " 输入 "；生成/压缩中显示旋转动画（+ 已用时秒数）
fn inputBoxTitle(state: *AppState, buf: []u8) []const u8 {
    const busy = state.isStreaming() or state.isCompacting();
    if (!busy) return " 输入 ";
    const now = std.Io.Timestamp.now(state.io, .awake).toMilliseconds();
    const frame = spinnerFrame(now);
    // 统一文案：手动压缩与工具轮间隙的自动压缩在用户看来都是"压缩中"
    const what: []const u8 = if (state.isCompacting() or state.compact_live_running.load(.acquire)) "压缩中" else "生成中";
    // 回合起始缺失（如压缩）时不显示秒数
    if (state.stream_start_ms >= 0 and !std.mem.eql(u8, what, "压缩中")) {
        const secs = @divFloor(now - state.stream_start_ms, 1000);
        return std.fmt.bufPrint(buf, " {s} {s} {d}s ", .{ frame, what, secs }) catch " 处理中 ";
    }
    return std.fmt.bufPrint(buf, " {s} {s} ", .{ frame, what }) catch " 处理中 ";
}

// ── 断连自动重试（对齐 pi / opencode 的做法：整请求重发，非续传）──
/// 最大重试次数（初次尝试之外）；只重试网络错误与流截断，取消/确定性错误不重试
const stream_retry_max: u32 = 3;
/// 基础退避毫秒数（指数增长 + 抖动；测试可调小以加速）
var stream_retry_base_delay_ms: u64 = 2000;

/// ── 空闲看门狗（长读超时兜底）──
/// TCP 半开连接（服务端不发也不关）会让阻塞读永久挂住；超过此秒数没收到
/// 任何字节就 netShutdown(.both) 唤醒阻塞读（→ 截断检测 → 重试/收尾）。
/// 覆盖全部长阻塞网络路径：流式主请求、手动 /compact（异步）、工具轮中途
/// 压缩（主循环泵）、同步压缩（专用看门狗线程）与模型列表拉取（专用槽位+线程）。
/// 正常思考期静默远短于此（实测最长 153s 的是异常流）；0 = 关闭看门狗。
var stream_idle_timeout_ms: i64 = 180_000;

// ── 旧工具输出折叠（控制上下文占用）──
// 折叠/压缩的纯计算在 context.zig（保护窗口、批量阈值、区间选择等）
const StreamStatus = enum(u8) { idle, running, done, failed, canceled };

/// 交给模型的工具 schema（映射自 tools.zig）
const tool_schemas = blk: {
    var arr: [tools_mod.tool_defs.len]ai.ToolSchema = undefined;
    for (tools_mod.tool_defs, 0..) |d, i| {
        arr[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
    }
    break :blk arr;
};

const StreamEventKind = enum { turn_end, tool_start, tool_end, user_sent, retry_start, toast, work_dir_changed, system_notice, usage_update };

/// 进行中/压缩的统一强调色（标准橙色 orange）：输入框忙碌边框、压缩通知共用。
/// 终端不支持 24-bit 色时由终端降级到近似色。
const busy_accent = tui.style.Color.fromRGB(255, 165, 0);

const StreamEvent = struct {
    kind: StreamEventKind,
    name: []u8 = &.{},
    text: []u8 = &.{},
    /// 原始参数 JSON（用于构建块标题）
    args: []u8 = &.{},
    /// 块内容（bash 输出 / edit diff 文本）
    payload: []u8 = &.{},
    is_error: bool = false,
    /// 服务端真实 usage（usage_update 事件：每轮请求即时刷新上下文占用）
    usage: ai.Usage = .{},
    /// worker 当轮估算（usage_update 携带；0 = 无。中途压缩后显示立即正确的关键）
    est: usize = 0,
    /// 关联的数据库行 id（窗口化：回填到显示消息，使其滚出视口后可卸载/重载）
    db_id: i64 = 0,
};

/// 单个工具调用的渲染元数据（落库 + 重启后重建工具块用；arena 所有）
const ToolMeta = struct {
    id: []const u8,
    name: []const u8,
    display: []const u8 = "",
    is_error: bool = false,
};

/// 转录条目：消息 + 该回合的思考内容（落库供重启恢复）+ 该轮 token 用量
const TranscriptEntry = struct {
    msg: ai.Message,
    reasoning: []const u8 = "",
    reasoning_ms: i64 = 0,
    usage: ai.Usage = .{},
};

/// 流式请求的工作线程与共享数据（历史/配置均快照，避免与主线程竞争）
const StreamJob = struct {
    app: *AppState,
    arena: std.heap.ArenaAllocator,
    io: Io,
    cwd: []const u8,
    model: []const u8,
    endpoint: []const u8,
    api_key: []const u8,
    provider_name: []const u8,
    session_id: []const u8 = "",
    behavior: config_mod.Behavior = .{},
    environ_map: ?*const std.process.Environ.Map = null,
    /// 工具代理环境（use_proxy=true 且允许/已配置；否则 null；use_proxy=false 用 environ_map）
    tool_proxy_env: ?*const std.process.Environ.Map = null,
    /// 用户是否允许 AI 在工具中使用代理
    tool_allow_proxy: bool = false,
    /// 用户是否允许抓取证书无效的站点（webfetch 遇证书失败自动 -k 重试）
    tool_allow_insecure: bool = false,
    /// 工具临时目录（<data>/tmp；null = 回退系统 TEMP）
    tool_tmp_dir: ?[]const u8 = null,
    /// AI 请求专用环境（注入代理；null = 用 environ_map）
    ai_environ_map: ?*const std.process.Environ.Map = null,
    /// 数据库路径（工作线程实时落库/中途压缩时自建连接用；arena 所有，含终止符）
    db_path: [:0]const u8 = "",
    /// 会话的数字 id（worker 实时落库用；0 = 不落库，回退到 finalize 批量写）
    session_id_num: i64 = 0,
    /// 启动目录快照（工作目录失效时的回退目标；arena 所有）
    default_cwd: []const u8 = "",
    /// 中途压缩参数快照
    auto_compact_pct: u64 = 0,
    context_window: u64 = 0,
    keep_recent_tokens: usize = 0,
    /// usage 锚点（0 = 无）：job.history 前 anchor_len 条 ≈ anchor_tokens 个 token。
    /// 每轮请求成功后刷新（真实 input + 当前位置）；回合开始时从主线程拷入。
    anchor_len: usize = 0,
    anchor_tokens: u64 = 0,
    /// 本回合是否发生过中途压缩（finalize 后需按 checkpoint 重建主线程历史）
    compacted_midturn: bool = false,
    /// 本回合摘要正文曾判垃圾（校验未过）：不再自动重试（防每轮重试风暴）；force 不受限。
    /// 注意：create() 不应用默认值——createStreamJob 必须显式清零（漏了会随机跳过压缩）
    compact_rejected_midturn: bool = false,
    /// 压缩时思考档（设置页）："" = follow（跟随会话）；否则为指定档（已按模型钳制）
    compaction_effort: []const u8 = "",
    /// 摘要垃圾审核（设置页）：false = 盲采（不早停/不拒收/不查过短/不查截断）
    summary_garbage_check: bool = true,
    /// 压缩失败重试（设置页）
    compaction_retry: bool = true,
    /// 压缩时剥离思考（设置页）
    compaction_strip_thinking: StripThinkingMode = .always,
    /// 救援：本回合是否已因请求失败压缩重发过（一次性，防死循环）
    overflow_recovery_attempted: bool = false,
    /// 服务端错误详情（失败时带回给主线程展示）
    error_detail: []const u8 = "",
    /// 本回合累计的 token 用量（含缓存命中）
    usage_input: u64 = 0,
    usage_output: u64 = 0,
    usage_cached: u64 = 0,
    /// 当前轮（单次请求）的用量：写入对应的 assistant 消息
    round_usage: ai.Usage = .{},
    history: []ai.Message,
    /// 本轮代理产生的消息（assistant 工具调用 + tool 结果 + 最终回复）
    transcript: std.ArrayListUnmanaged(TranscriptEntry) = .empty,
    /// 当前回合累积的正文（arena 所有）
    content: std.ArrayListUnmanaged(u8) = .empty,
    /// 当前轮累积的思考内容（arena 所有，每轮清空）
    reasoning: std.ArrayListUnmanaged(u8) = .empty,
    /// 当前轮（最后一次尝试）的产出是否已写入转录。
    /// 轮开始时置 false，appendAssistantTurn 成功后置 true；
    /// finalize 据此判断"是否还需要用显示消息兜底落库"。
    turn_flushed: bool = false,
    reasoning_start_ms: i64 = 0,
    reasoning_end_ms: i64 = 0,
    /// 工具渲染元数据（与 transcript 中的 tool 消息按 id 对应；arena 所有）
    tool_meta: std.ArrayListUnmanaged(ToolMeta) = .empty,

    fn deinit(self: *StreamJob) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// 剪贴板写入函数签名（生产环境用 clipboard.setText；测试可注入 fake）
const ClipboardWriter = *const fn (Io, std.mem.Allocator, []const u8) bool;

/// 设置页代理地址探测状态（对代理 host:port 做 TCP 连接，测握手延迟）
const ProxyProbeState = enum {
    unset,
    invalid,
    checking,
    ok,
    timeout,
    failed,
};

const proxy_probe_timeout_ms: i64 = 1000;
const proxy_probe_hard_timeout_ms: i64 = 1500;

const ProxyProbeJob = struct {
    io: Io,
    host: [:0]u8,
    port: u16,
    refs: std.atomic.Value(u32) = .init(2),
    done: std.atomic.Value(bool) = .init(false),
    /// 0=未完成 1=ok 2=超时 3=失败
    outcome: std.atomic.Value(u8) = .init(0),
    latency_ms: std.atomic.Value(i64) = .init(0),
};

fn releaseProxyProbeJob(job: *ProxyProbeJob) void {
    if (job.refs.fetchSub(1, .acq_rel) == 1) {
        std.heap.page_allocator.free(job.host);
        std.heap.page_allocator.destroy(job);
    }
}

/// Windows 兜底：std.Io 的 connect 暂不支持 timeout；主线程 watchdog 负责显示超时
fn proxyProbeBlockingIo(job: *ProxyProbeJob) u8 {
    const opts: std.Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    if (std.Io.net.IpAddress.parse(job.host, job.port)) |addr| {
        if (addr.connect(job.io, opts)) |stream| {
            stream.close(job.io);
            return 1;
        } else |err| return if (err == error.Timeout) 2 else 3;
    } else |_| {
        if (std.Io.net.HostName.init(job.host)) |host_name| {
            if (host_name.connect(job.io, job.port, opts)) |stream| {
                stream.close(job.io);
                return 1;
            } else |err| return if (err == error.Timeout) 2 else 3;
        } else |_| return 3;
    }
}

/// 对一个已解析地址做非阻塞 TCP connect，poll 直到 deadline。
/// 返回 1=成功 2=超时 3=失败（可尝试下一个地址）
fn proxyProbePosixOne(info: *const std.c.addrinfo, deadline_ms: i64, nonblock_bit: c_int, io: Io) u8 {
    const sa = info.addr orelse return 3;
    const fd = std.c.socket(@intCast(info.family), @intCast(info.socktype), @intCast(info.protocol));
    if (fd < 0) return 3;
    defer _ = std.c.close(fd);

    const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (fl < 0) return 3;
    if (std.c.fcntl(fd, std.c.F.SETFL, fl | nonblock_bit) < 0) return 3;

    const rc = std.c.connect(fd, sa, info.addrlen);
    if (rc == 0) return 1;
    const err = std.c.errno(rc);
    if (err != .INPROGRESS and err != .AGAIN) return 3;

    while (true) {
        const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const remain = deadline_ms - now;
        if (remain <= 0) return 2;
        var pfds = [1]std.c.pollfd{.{
            .fd = fd,
            .events = @intCast(std.c.POLL.OUT),
            .revents = 0,
        }};
        const prc = std.c.poll(&pfds, 1, @intCast(@min(remain, 1000)));
        if (prc == 0) return 2;
        if (prc < 0) {
            if (std.c.errno(prc) == .INTR) continue;
            return 3;
        }
        var so_err: c_int = 0;
        var so_len: std.c.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(fd, @intCast(std.c.SOL.SOCKET), @intCast(std.c.SO.ERROR), @ptrCast(&so_err), &so_len) != 0) return 3;
        if (so_err != 0) return 3;
        return 1;
    }
}

/// POSIX：getaddrinfo + 非阻塞 connect + poll 精确超时（std.Io 0.17 尚未实现 connect timeout）
fn proxyProbePosix(job: *ProxyProbeJob, start_ms: i64) u8 {
    const deadline_ms = start_ms + proxy_probe_timeout_ms;
    var port_buf: [8]u8 = undefined;
    const port_slice = std.fmt.bufPrint(port_buf[0..7], "{d}", .{job.port}) catch return 3;
    port_buf[port_slice.len] = 0;
    const port_ptr: [*:0]const u8 = @ptrCast(&port_buf);
    var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
    hints.family = @intCast(std.c.AF.UNSPEC);
    hints.socktype = @intCast(std.c.SOCK.STREAM);
    hints.protocol = @intCast(std.c.IPPROTO.TCP);
    var res: ?*std.c.addrinfo = null;
    const gai = std.c.getaddrinfo(job.host.ptr, port_ptr, &hints, &res);
    if (@backingInt(gai) != 0) return 3;
    defer if (res) |r| std.c.freeaddrinfo(r);

    const nonblock_bit: c_int = @intCast(@as(u32, 1) << @bitOffsetOf(std.c.O, "NONBLOCK"));
    var addr_info = res;
    while (addr_info) |info| : (addr_info = info.next) {
        const r = proxyProbePosixOne(info, deadline_ms, nonblock_bit, job.io);
        if (r == 1) return 1;
        if (r == 2) return 2;
    }
    return 3;
}

fn proxyProbeWorker(job: *ProxyProbeJob) void {
    const start_ms = std.Io.Timestamp.now(job.io, .awake).toMilliseconds();
    const outcome = if (builtin.os.tag == .windows)
        proxyProbeBlockingIo(job)
    else
        proxyProbePosix(job, start_ms);
    const elapsed = std.Io.Timestamp.now(job.io, .awake).toMilliseconds() - start_ms;
    job.latency_ms.store(@max(elapsed, 0), .release);
    job.outcome.store(outcome, .release);
    job.done.store(true, .release);
    releaseProxyProbeJob(job);
}

const ProxyProbeTarget = struct {
    host: []const u8,
    port: u16,
};

/// 从代理 URL 提取 TCP 探测目标（支持省略 scheme、HostName、IPv4/IPv6 与常见代理默认端口）
fn parseProxyProbeTarget(url_in: []const u8, host_buf: []u8, url_buf: []u8) ?ProxyProbeTarget {
    const url = if (std.mem.find(u8, url_in, "://") == null)
        std.fmt.bufPrint(url_buf, "http://{s}", .{url_in}) catch return null
    else
        url_in;
    const uri = std.Uri.parse(url) catch return null;
    const scheme = uri.scheme;
    const default_port: u16 = if (std.mem.eql(u8, scheme, "http"))
        80
    else if (std.mem.eql(u8, scheme, "https"))
        443
    else if (std.mem.eql(u8, scheme, "socks") or
        std.mem.eql(u8, scheme, "socks4") or
        std.mem.eql(u8, scheme, "socks4a") or
        std.mem.eql(u8, scheme, "socks5") or
        std.mem.eql(u8, scheme, "socks5h"))
        1080
    else
        return null;
    const host_comp = uri.host orelse return null;
    var host = host_comp.toRaw(host_buf) catch return null;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        host = host[1 .. host.len - 1];
    }
    if (host.len == 0) return null;
    const port = uri.port orelse default_port;
    if (port == 0) return null;
    return .{ .host = host, .port = port };
}

const AppState = struct {
    running: bool = true,
    mode: Mode = .normal,
    io: Io = undefined,
    allocator: std.mem.Allocator = undefined,
    config: config_mod.Config = .{},
    db: ?db_mod.Db = null,
    /// 数据库路径（仅当 db 为 null 时的兜底；worker 自建连接优先用 db.path）。
    /// 留空 = 未显式指定：worker 不会去猜默认路径（防止误开无关库）。
    db_path: []const u8 = "",
    session_id: i64 = 0,
    history: std.ArrayListUnmanaged(ai.Message) = .empty,

    /// ── 会话工作目录（工具 cwd 基准）──
    /// work_dir 为空 = 用 default_cwd（程序启动目录）。
    /// 切换/加载会话时从 DB 读取；/cwd 指令与 cd 工具修改。
    /// default_cwd 是启动时冻结的绝对路径（会话 work_dir 失效时的回退）。
    work_dir: []u8 = &.{},
    default_cwd: []u8 = &.{},

    // 会话路由标识（按 SkyNet 会话生成，切换会话时更新；发给网关的亲和头）
    session_uuid: [36]u8 = undefined,
    session_uuid_ready: bool = false,
    session_uuid_for: i64 = -1,
    /// 环境变量表（用于 HTTP_PROXY/HTTPS_PROXY）
    environ_map: ?*const std.process.Environ.Map = null,
    /// AI 请求专用环境（null = 直连用 environ_map）
    ai_env: ?*std.process.Environ.Map = null,
    /// 工具 use_proxy=true 时的环境（null = 未配置代理或用户未允许）
    tool_proxy_env: ?*std.process.Environ.Map = null,
    /// 工具/AI 的基础环境：程序自身环境**剔除所有代理变量**
    /// （确保 use_proxy=false / for_ai=false 真实直连，不受 shell 里 HTTP_PROXY 干扰）
    tool_env: ?*std.process.Environ.Map = null,
    /// 设置页代理地址的连通性探测（进入设置页/提交地址时启动后台 TCP connect）
    proxy_probe_job: ?*ProxyProbeJob = null,
    proxy_probe_state: ProxyProbeState = .unset,
    proxy_probe_ms: i64 = 0,
    proxy_probe_started_ms: i64 = 0,
    /// 测试可关闭真实网络探测线程
    proxy_probe_enabled: bool = true,
    /// 工具临时目录（<data>/tmp：bash 全文、webfetch 落盘页；空 = 回退系统 TEMP）
    tool_tmp_dir: []u8 = &.{},
    /// 设置页滚动偏移（顶部行号）与最近一次绘制的可视行数（滚动跟随用）
    settings_scroll: usize = 0,
    settings_visible_rows: usize = 16,

    // 流式回复状态
    stream_status: std.atomic.Value(u8) = .init(@backingInt(StreamStatus.idle)),
    stream_cancel: std.atomic.Value(bool) = .init(false),
    stream_thread: ?std.Thread = null,
    stream_job: ?*StreamJob = null,
    stream_mutex: Io.Mutex = .init,
    /// 看门狗槽位（交给 worker 的 AI 实例；见 ai.AI.watch_slot）
    stream_watch_handle: std.atomic.Value(usize) = .init(0),
    stream_watch_last_data_ms: std.atomic.Value(i64) = .init(0),
    /// 发布/清除句柄与唤醒互斥（防句柄复用误伤；见 ai.AI.watch_slot）
    stream_watch_mutex: Io.Mutex = .init,
    /// 宿主已对当前连接发起过 shutdown 唤醒（区分截断/取消/网络错误）
    stream_watch_woken: std.atomic.Value(bool) = .init(false),
    /// 看门狗成功唤醒次数（测试断言用）
    stream_watch_wakes: std.atomic.Value(usize) = .init(0),
    /// 模型列表拉取专用看门狗槽位（菜单可在生成/压缩中打开，与流式请求
    /// 可能并存——共用槽会互相覆盖句柄，故独立一套）
    models_watch_handle: std.atomic.Value(usize) = .init(0),
    models_watch_last_data_ms: std.atomic.Value(i64) = .init(0),
    models_watch_mutex: Io.Mutex = .init,
    models_watch_woken: std.atomic.Value(bool) = .init(false),
    models_watch_wakes: std.atomic.Value(usize) = .init(0),
    stream_buf: std.ArrayListUnmanaged(u8) = .empty,
    stream_consume_pos: usize = 0,
    stream_reasoning_buf: std.ArrayListUnmanaged(u8) = .empty,
    stream_reasoning_pos: usize = 0,
    /// 工具调用/回合事件（worker → 主线程，按序消费）
    stream_events: std.ArrayListUnmanaged(StreamEvent) = .empty,
    stream_error: ?ai.AIError = null,

    /// 生成/压缩期间用户提交、等待发送的消息（主线程入队；worker 在工具轮次边界取走注入）
    pending_sends_mutex: Io.Mutex = .init,
    pending_sends: std.ArrayListUnmanaged(PendingSend) = .empty,
    /// 生成中用户切换了工作目录：待 worker 在下一次工具执行前应用。
    /// 线程安全交换（mutex 保护；worker 取走后置 null）。
    pending_work_dir_mutex: Io.Mutex = .init,
    pending_work_dir: ?[]u8 = null,
    /// 生成中用户按 /compact：排队到下一个工具轮间隙执行（与自动压缩同位置同函数）。
    /// worker 在每个轮次边界 swap(false) 取走；若本轮直到结束都没到间隙，
    /// 由 flushPendingSends 在空闲时执行。重复触发只提示不重复入队。
    compact_queued: std.atomic.Value(bool) = .init(false),
    /// 排队压缩的保留窗口覆盖（/compact N；0 = 用配置值）
    compact_queued_keep: std.atomic.Value(usize) = .init(0),
    /// 最近一次请求的 token 用量（显示源：加载时由 seedUsageFromDb 播种服务端真实值，
    /// 生成中由 usage_update 事件每轮刷新）
    last_usage: ai.Usage = .{},
    /// 本轮最后一个请求的用量（上下文占用显示：工具循环的多轮请求不累计）
    context_usage: ai.Usage = .{},
    /// 回合进行中 worker 的权威估算（每轮 usage_update 携带；中途压缩后立即变小）。
    /// 状态栏/对话框优先用它；回合结束/切换会话清空，回退主线程口径。
    worker_est: ?usize = null,
    /// usage 锚点：history 前 usage_anchor_len 条 ≈ usage_anchor_tokens 个 token。
    /// 回合收尾时记录（真实 usage）；折叠时递减；历史重建/新会话时清空。
    usage_anchor_len: ?usize = null,
    usage_anchor_tokens: u64 = 0,
    /// 锚点新鲜度键（provider 名 + 模型 id 哈希）：模型切换后锚点口径（是否含 reasoning）
    /// 不可比 → 弃用锚点走全量估算。0 = 未标注（不校验，兼容手设锚点的测试）。
    usage_anchor_key: u64 = 0,
    /// last_usage 是否来自估算（尚无真实 usage 时为 true，状态栏显示 ~ 前缀）
    usage_estimated: bool = true,
    /// 发送拦截提示已出（一次封锁只提示一条；封锁解除时由每帧刷新复位）
    limit_notice_active: bool = false,

    // 外部写入检测（CLI/其他进程写同一会话时，TUI 增量刷新）
    /// 当前会话已加载到的最大消息 id
    last_seen_msg_id: i64 = 0,
    /// 上次观察到的 SQLite data_version
    db_data_version: i64 = 0,
    last_db_poll_ms: i64 = 0,

    // 上下文压缩（compaction）
    /// 上下文窗口覆盖（0 = 用 provider 配置/启发式；CLI --max-context 用）
    context_window_override: u64 = 0,
    /// 思考强度一次性覆盖（CLI -thinking 用；空 = 不覆盖，优先于每模型记忆）
    thinking_override: []const u8 = &.{},
    /// 自动压缩触发阈值（窗口百分比；0 = 关闭；启动时从 config 播种）
    auto_compact_pct: u64 = 85,
    /// 压缩时保留的最近 token 数
    keep_recent_tokens: usize = 20_000,
    /// 已加载的最近 compaction id（用于发现外部压缩）
    last_compaction_id: i64 = 0,

    // 异步压缩（TUI /compact）：worker 流式产出摘要，主线程渲染
    compact_status: std.atomic.Value(u8) = .init(0), // 0 idle / 1 running / 2 finished
    compact_cancel: std.atomic.Value(bool) = .init(false),
    compact_thread: ?std.Thread = null,
    compact_plan: ?*CompactionPlan = null,
    compact_mutex: Io.Mutex = .init,
    compact_buf: std.ArrayListUnmanaged(u8) = .empty,
    compact_consume_pos: usize = 0,
    /// 摘要思考增量缓冲（与正文并行；同样由 compact_mutex 保护）
    compact_reasoning_buf: std.ArrayListUnmanaged(u8) = .empty,
    compact_consume_reasoning_pos: usize = 0,
    /// 工具循环中途压缩的流式显示：true = worker 正在流式产出摘要。
    /// 与 compact_status（手动 /compact 的异步状态机）互斥（生成中禁止手动压缩）。
    compact_live_running: std.atomic.Value(bool) = .init(false),
    /// true = 摘要流已结束、等待主线程收尾（消费剩余增量 + 替换标题）
    compact_live_pending: std.atomic.Value(bool) = .init(false),
    /// 中途压缩收尾元数据（compact_mutex 保护）
    compact_live_tokens_before: usize = 0,
    compact_live_summarized: usize = 0,
    compact_live_failed: bool = false,
    /// true = 本轮被取消（Ctrl+Q）导致压缩中断：不展示失败提示，直接移除气泡
    compact_live_aborted: bool = false,
    /// 压缩重试代号 / 主线程已确认代号（重试前丢弃失败尝试的显示；见 pumpCompaction）
    compact_retry_gen: std.atomic.Value(usize) = .init(0),
    compact_retry_ack: std.atomic.Value(usize) = .init(0),
    /// 压缩提示标题消息下标 / 正在流式的摘要正文消息下标
    compact_head_idx: ?usize = null,
    compact_msg_idx: ?usize = null,
    streaming_msg_idx: ?usize = null,
    message_wrap_width: usize = 0,

    // 思考块点击区域（每帧重建）
    thought_rows: [max_thought_rows]ThoughtRow = undefined,
    thought_row_count: usize = 0,

    // 模型/提供商选择状态
    model_select_index: usize = 0,
    model_view_start: usize = 0,
    model_select_models: []ai.ModelInfo = &.{},
    model_select_provider: usize = 0,
    model_select_recent: [5]RecentEntry = undefined,
    model_select_recent_count: usize = 0,

    // 添加提供商表单
    provider_form_name: TextInput(256) = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .placeholder = "例如: LM-Studio",
        .focused = true,
        .draw_fake_cursor = false, // 用真实终端光标（与主输入框同一套）
    },
    provider_form_url: TextInput(256) = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .placeholder = "例如: http://127.0.0.1:1234/v1",
        .focused = false,
        .draw_fake_cursor = false,
    },
    provider_form_key: TextInput(256) = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .placeholder = "可留空",
        .focused = false,
        .draw_fake_cursor = false,
    },
    provider_form_key_env: TextInput(256) = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .placeholder = "可留空，如 OPENAI_API_KEY",
        .focused = false,
        .draw_fake_cursor = false,
    },
    provider_form_field: usize = 0,
    provider_edit_index: ?usize = null,
    /// 表单字段的屏幕位置（每帧由 drawProviderAdd 记录；鼠标框选用）
    provider_form_rows: [4]ProviderFormRow = [4]ProviderFormRow{ .{}, .{}, .{}, .{} },
    provider_form_row_count: usize = 0,
    /// 表单字段拖选状态（框选：记录锚点字段与偏移）
    provider_form_drag: struct { active: bool = false, field: usize = 0, anchor: usize = 0 } = .{},
    /// 表单所属预设 id（空 = 自定义）
    provider_form_preset: [64]u8 = undefined,
    provider_form_preset_len: usize = 0,
    /// 删除提供商确认：待删除的提供商下标
    provider_confirm_index: ?usize = null,

    // 预设选择器
    preset_select_index: usize = 0,

    // 思考强度选择器
    thinking_select_index: usize = 0,
    /// 设置页光标（settings_layout 下标；组标题行不可选）
    settings_index: usize = 0,
    /// 设置页数值行编辑（Enter 进入；数字/./k/% 输入，Enter 提交，Esc 取消）
    settings_edit: bool = false,
    settings_edit_len: usize = 0,
    settings_edit_buf: [96]u8 = @splat(0),
    /// 编辑光标（0..settings_edit_len）与选区锚点（null = 无选区；选区 = min(anchor,cursor)..max）
    settings_cursor: usize = 0,
    settings_sel_anchor: ?usize = null,

    // 消息滚动状态
    /// 滚动锚点（锚点模型，取代旧的"距底部行数"）：视口首行所在的**全局**显示
    /// 条目下标 + 条目内行号。row ∈ [0, 条目行数]（row == 行数 = 条目后的分隔空行）。
    /// follow_tail = true 时忽略锚点：视口钉在内容末尾（默认态；流式输出自动跟随），
    /// 每帧绘制前会把锚点同步为当前尾部视口顶部，方便"上滚时从当前位置进入锚定"。
    ///
    /// 锚点模型的关键性质：视口上方/下方条目的行数变化（物化/折叠/流式追加）
    /// 都不移动视口内容——"滚动不跳变"是结构性保证，无需任何偏移补偿。
    anchor_msg: usize = 0,
    anchor_row: usize = 0,
    follow_tail: bool = true,

    /// ── 窗口化显示（仅 windowing_enabled）──
    /// 裁剪：窗口外的历史消息**整个丢弃**（连 Message 结构体也不留），
    /// 数组最顶部的消息就是已加载的最早一条；`trimmed_above` 记录被裁掉条数，
    /// 锚点/全局序号按它换算。向上滚到数组头时按 db_id 向前拉取一批插入头部。
    /// 实时消息（db_id == 0）永不裁。
    /// 本字段为“数组下标 → 全局下标”的偏移：global = local + trimmed_above。
    trimmed_above: usize = 0,
    /// 尾部是否还有被裁掉的历史（数组尾 ≠ 会话尾）。
    /// 由 trimWindow 的尾部裁剪置 true；向下回拉到会话尾时置 false。
    tail_has_more: bool = false,
    terminal_height: u16 = 0,
    menu_visible_rows: usize = 0,
    message_visible_rows: usize = 0,
    /// 窗口化开关：仅真实 TUI 运行时启用（测试与 CLI 关闭，避免干扰既有断言）
    windowing_enabled: bool = false,

    // 会话选择状态
    session_list: []const db_mod.SessionListRow = &.{},
    session_select_index: usize = 0,
    session_view_start: usize = 0,

    // 文本选择状态（内容坐标锚定，滚动时高亮跟随文本；不允许跨输入框/消息区）
    sel_area: SelArea = .messages,
    sel_anchor: SelPoint = .{},
    sel_current: SelPoint = .{},
    sel_active: bool = false,
    sel_dragging: bool = false,
    drag_x: u16 = 0,
    drag_y: u16 = 0,
    /// 边缘拖动自动滚动方向：-1 向上（更早），1 向下（更新），0 无
    auto_scroll_dir: i8 = 0,
    sel_rows: [max_sel_rows]SelRow = undefined,
    sel_row_count: usize = 0,
    input_sel_rows: [max_input_sel_rows]InputSelRow = undefined,
    input_sel_row_count: usize = 0,

    // 右上角临时悬浮通知（如"已复制 3 字符"、切换思考强度）
    toast: [96]u8 = undefined,
    toast_len: usize = 0,
    toast_until_ms: i64 = 0,

    /// 当前回合开始时间（askAI 落，收尾清空；<0 = 空闲）。用于输入框标题的
    /// "生成中 Ns" 计时与旋转动画
    stream_start_ms: i64 = -1,
    /// 输入框文本光标的屏幕坐标（每帧由 drawInput 刷新）。
    /// 真终端光标全程隐藏，但**必须**定位到文本插入点——IME 的组合串与
    /// 候选窗跟随真实光标，否则会漂到"上一帧最后写入的格子"（如生成中的标题行）
    term_cursor_x: u16 = 0,
    term_cursor_y: u16 = 0,
    term_cursor_valid: bool = false,

    // 删除会话确认状态
    confirm_session_id: i64 = 0,
    confirm_title: [128]u8 = undefined,
    confirm_title_len: usize = 0,
    confirm_stage: u8 = 0, // 1=第一次确认 2=第二次确认
    confirm_yes: bool = false, // 光标是否在"是"上（默认在"否"）

    /// 会话重命名输入框（Ctrl+R 进入；沿用 TextArea 以支持选/剪切/粘贴）。
    /// 用真实终端光标（draw_fake_cursor = false）：与主输入框同一套光标行为
    /// （方块观感 + 终端原生闪烁）；坐标在 drawRenameOverlay 里写入 term_cursor_*。
    dialog_input: textarea_mod.TextArea = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .draw_fake_cursor = false,
        .placeholder = "输入新标题…",
    },
    /// 正在重命名的会话 id（0 = 无）
    rename_session_id: i64 = 0,
    /// 输入对话框的屏幕区域（每帧由 drawRenameOverlay/drawCwdOverlay 记录；鼠标框选用）
    dialog_field_rect: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// 输入对话框拖选状态（锚点字节偏移；active = false 表示未拖动）
    dialog_drag: struct { active: bool = false, anchor: usize = 0 } = .{},
    /// cwd 编辑对话框的错误信息（非空 = 上次提交失败，红字显示；成功/取消后清空）
    cwd_edit_error: [256]u8 = undefined,
    cwd_edit_error_len: usize = 0,

    // 帮助菜单状态
    help_select_index: usize = 0,

    // 菜单返回栈（单级）：从菜单中打开另一个菜单时记录，Esc 返回上一级
    menu_parent: ?Mode = null,

    input: textarea_mod.TextArea = .{
        .style = .{ .fg = .white },
        .cursor_style = .{ .fg = .black, .bg = .white },
        .placeholder = "输入消息，Enter 发送，Ctrl+J 换行 (Esc 菜单)",
        .focused = true,
        // 用真实终端光标（见 runTui 的显隐切换 + pending_cursor 定位）：
        // 方块光标会与 IME 组合串重叠，且闪烁重写该格会连带组合串一起重绘（闪烁）
        .draw_fake_cursor = false,
    },
    input_wrap_width: usize = 80,
    input_box_top: u16 = 0,
    input_content_rows: usize = 0,
    last_key_ms: i64 = 0,

    messages: std.ArrayListUnmanaged(Message) = .empty,

    /// ── 会话工作目录辅助 ──
    /// 当前会话的有效工作目录（绝对路径）：work_dir 非空用它（有效性由
    /// healWorkDir 在回合开始/工具执行前校验），否则 default_cwd（启动目录）。
    /// 绘制热路径无 syscall（有效性用缓存状态）。
    fn effectiveWorkDir(self: *const AppState) []const u8 {
        if (self.work_dir.len > 0) return self.work_dir;
        return self.default_cwd;
    }

    /// 回合开始 / 工具执行前调用：若 work_dir 已失效（目录被删/不可访问），
    /// 发系统通知、清空 work_dir 落库（永久回退启动目录），返回 true 表示发生了回退。
    /// 检测降频：只在回合开始 + 工具执行前，不在绘制热路径。
    fn healWorkDir(self: *AppState) bool {
        if (self.work_dir.len == 0) return false;
        var d = std.Io.Dir.openDirAbsolute(self.io, self.work_dir, .{}) catch {
            // 失效：通知 + 清空（下次 effectiveWorkDir 自然回退启动目录）
            self.replaceWorkDir(&.{}) catch {};
            if (self.db) |*db| db.setSessionWorkDir(self.session_id, "") catch {};
            var buf: [512]u8 = undefined;
            const notice = std.fmt.bufPrint(&buf, "[工作目录已失效，跟随启动目录: {s}]", .{self.default_cwd}) catch "[工作目录已失效]";
            self.emitSystemNotice(notice);
            return true;
        };
        d.close(self.io);
        return false;
    }

    /// 设置当前会话工作目录（resolve 成绝对路径、校验存在、落库）；失败返回错误文本
    fn setWorkDir(self: *AppState, path: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, path, " \t\r\n");
        const base = self.effectiveWorkDir();
        // 空参数 = 回到默认目录
        if (trimmed.len == 0) {
            self.replaceWorkDir(&.{}) catch return "内存不足";
            if (self.db) |*db| db.setSessionWorkDir(self.session_id, "") catch {};
            return null;
        }
        const abs = std.fs.path.resolve(self.allocator, &.{ base, trimmed }) catch return "路径解析失败";
        defer self.allocator.free(abs);
        var d = std.Io.Dir.openDirAbsolute(self.io, abs, .{}) catch return "目录不存在或无法访问";
        d.close(self.io);
        self.replaceWorkDir(abs) catch return "内存不足";
        if (self.db) |*db| db.setSessionWorkDir(self.session_id, self.work_dir) catch {};
        // 生成中：把新目录交给 worker（下一次工具执行前应用；本回合工具立即可用）
        if (self.isStreaming()) {
            const copy = self.allocator.dupe(u8, self.work_dir) catch return null;
            self.pending_work_dir_mutex.lockUncancelable(self.io);
            if (self.pending_work_dir) |old_p| self.allocator.free(old_p);
            self.pending_work_dir = copy;
            self.pending_work_dir_mutex.unlock(self.io);
        }
        return null;
    }

    fn replaceWorkDir(self: *AppState, path: []const u8) !void {
        const copy = try self.allocator.dupe(u8, path);
        if (self.work_dir.len > 0) self.allocator.free(self.work_dir);
        self.work_dir = copy;
    }

    /// 加载会话时同步工作目录（从 DB 行读取；空 = 默认）
    fn loadWorkDirFor(self: *AppState, session_id: i64) void {
        const db = if (self.db) |*d| d else {
            self.replaceWorkDir(&.{}) catch {};
            return;
        };
        const info = db.sessionInfo(session_id) catch null;
        const wd: []const u8 = if (info) |i| i.work_dir else "";
        self.replaceWorkDir(wd) catch {};
    }

    fn currentProvider(self: *AppState) ?*config_mod.Provider {
        if (self.config.providers.items.len == 0) return null;
        for (self.config.providers.items) |*p| {
            if (std.mem.eql(u8, p.name, self.config.current_provider_name)) return p;
        }
        return &self.config.providers.items[0];
    }

    fn currentProviderIndex(self: *AppState) ?usize {
        for (self.config.providers.items, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, self.config.current_provider_name)) return i;
        }
        return null;
    }

    fn isCurrentProvider(self: *AppState, idx: usize) bool {
        if (idx >= self.config.providers.items.len) return false;
        return std.mem.eql(u8, self.config.providers.items[idx].name, self.config.current_provider_name);
    }

    fn providerNameExists(self: *AppState, name: []const u8, exclude_idx: ?usize) bool {
        for (self.config.providers.items, 0..) |p, i| {
            if (exclude_idx) |ex| {
                if (i == ex) continue;
            }
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }

    fn currentModel(self: *AppState) []const u8 {
        return self.config.current_model;
    }

    fn addMessage(self: *AppState, content: []const u8, style: Style) void {
        self.addMessageImpl(content, style, false, true);
    }

    /// 流式追加的提示行：上翻阅读时保持视口不动（不跳到底部）
    fn addStreamMessage(self: *AppState, content: []const u8, style: Style) void {
        self.addMessageImpl(content, style, false, false);
    }

    /// 用户消息：绿色文字 + 左侧粉紫色竖条
    fn addUserMessage(self: *AppState, content: []const u8) void {
        self.addUserMessageDb(content, 0);
    }

    /// 带 db_id 的用户消息（窗口化按需重载的键；实时消息传 0）
    fn addUserMessageDb(self: *AppState, content: []const u8, db_id: i64) void {
        if (content.len == 0) return;
        const owned = self.allocator.dupe(u8, content) catch return;
        self.messages.append(self.allocator, .{
            .content = owned,
            .style = .{ .fg = .green },
            .user = true,
            .db_id = db_id,
            .entry_kind = .text,
        }) catch {
            self.allocator.free(owned);
            return;
        };
        self.follow_tail = true;
    }

    fn addMessageImpl(self: *AppState, content: []const u8, style: Style, markdown: bool, stick: bool) void {
        if (content.len == 0) return;
        const owned = self.allocator.dupe(u8, content) catch return;
        var parsed: ?[]md_mod.Line = null;
        if (markdown) {
            parsed = md_mod.parse(self.allocator, owned, md_mod.default_styles) catch null;
        }
        self.messages.append(self.allocator, .{
            .content = owned,
            .style = style,
            .md = parsed,
        }) catch {
            self.allocator.free(owned);
            if (parsed) |md| md_mod.free(self.allocator, md);
            return;
        };
        if (stick) self.follow_tail = true;
    }

    fn freeDisplayMessage(self: *AppState, msg: Message) void {
        if (msg.content.len > 0) self.allocator.free(msg.content);
        if (msg.reasoning) |r| self.allocator.free(r);
        if (msg.md) |md| md_mod.free(self.allocator, md);
        if (msg.tool_header.len > 0) self.allocator.free(msg.tool_header);
    }

    /// 窗口化：卸载一条消息的驻留内容（保留行数缓存与元数据）。
    /// 只对来自数据库（db_id != 0）、非展开思考、且确实占内存的消息生效。
    fn unloadMessage(self: *AppState, msg: *Message, width: usize) void {
        if (!msg.content_loaded or msg.db_id == 0) return;
        // 先固化行数缓存（卸载后 messageRowCountCached 直接返回它）
        _ = messageRowCountCached(msg, width);
        if (msg.content.len > 0) {
            self.allocator.free(msg.content);
            msg.content = "";
        }
        if (msg.reasoning) |r| {
            self.allocator.free(r);
            msg.reasoning = null;
        }
        if (msg.md) |md| {
            md_mod.free(self.allocator, md);
            msg.md = null;
        }
        // tool_header 也释放：重载时按 db_id 反查最近的 assistant 行参数重算
        // （见 reloadMessage → materializeToolHeader → lookupToolArgs）。
        // 不再常驻：滚过的每条工具行都留一份标题会让内存随会话线性增长。
        if (msg.tool_header.len > 0) {
            self.allocator.free(msg.tool_header);
            msg.tool_header = "";
        }
        msg.content_loaded = false;
    }

    /// 窗口化/懒加载：从数据库物化一条消息的内容（内容字段 + md 解析）。
    /// 返回 false 表示无法物化（db 不可用/行已不存在），调用方应保留占位。
    /// 分支依据：优先 entry_kind（壳消息未存 tool_header），
    /// 回退到旧启发式（tool_block/user/tool_header）以兼容既有卸载路径。
    fn reloadMessage(self: *AppState, msg: *Message, width: usize) bool {
        if (msg.content_loaded) return true;
        const db = if (self.db) |*d| d else return false;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rows = db.loadMessagesRange(scratch.allocator(), self.session_id, msg.db_id, msg.db_id) catch return false;
        if (rows.len == 0) return false;
        const row = rows[0];
        const a = scratch.allocator();

        switch (msg.entry_kind) {
            .shell_block, .diff_block => {
                const tb_kind: ToolBlockKind = if (msg.entry_kind == .diff_block) .diff else .shell;
                const header: []const u8 = if (msg.tool_header.len > 0)
                    msg.tool_header
                else
                    self.materializeToolHeader(a, row, msg.entry_kind, null);
                const raw = toolDisplayBody(row.content, row.tool_display, row.is_error != 0);
                const max_lines: usize = if (tb_kind == .diff) 40 else 20;
                const capped = capBlockBody(self.allocator, raw, max_lines) catch null;
                defer if (capped) |c| self.allocator.free(c);
                const body: []const u8 = if (capped) |c| c else raw;
                msg.content = std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ header, body }) catch return false;
                msg.tool_block = tb_kind;
                msg.tool_error = row.is_error != 0;
                if (msg.tool_header.len == 0) msg.tool_header = self.allocator.dupe(u8, header) catch "";
            },
            .call_line => {
                const header: []const u8 = if (msg.tool_header.len > 0)
                    msg.tool_header
                else
                    self.materializeToolHeader(a, row, .call_line, null);
                if (row.is_error == 0) {
                    const summary = toolResultSummary(a, row.content, false) catch "";
                    msg.content = if (summary.len > 0)
                        (std.fmt.allocPrint(self.allocator, "{s} ({s})", .{ header, summary }) catch return false)
                    else
                        (self.allocator.dupe(u8, header) catch return false);
                } else {
                    msg.content = self.allocator.dupe(u8, header) catch return false;
                }
                if (msg.tool_header.len == 0) msg.tool_header = self.allocator.dupe(u8, header) catch "";
            },
            .fail_line => {
                const summary = toolResultSummary(a, row.content, true) catch "";
                var buf: [320]u8 = undefined;
                const line = std.fmt.bufPrint(&buf, "↳ 失败{s}{s}", .{
                    if (summary.len > 0) " · " else "",
                    summary,
                }) catch "↳ 失败";
                msg.content = self.allocator.dupe(u8, line) catch return false;
            },
            .text => {
                if (msg.user) {
                    msg.content = self.allocator.dupe(u8, row.content) catch return false;
                } else {
                    // assistant / summary：正文（摘要行剥包装）+ 思考
                    const body = if (std.mem.eql(u8, row.role, "summary"))
                        checkpointBody(row.content)
                    else
                        row.content;
                    if (body.len > 0) {
                        const owned = self.allocator.dupe(u8, body) catch return false;
                        msg.content = owned;
                        msg.md = md_mod.parse(self.allocator, owned, md_mod.default_styles) catch null;
                    }
                    if (row.reasoning.len > 0) {
                        msg.reasoning = self.allocator.dupe(u8, row.reasoning) catch null;
                    }
                }
            },
        }
        msg.content_loaded = true;
        msg.is_shell = false;
        msg.row_count_width = 0; // 让行数缓存按重载后的内容重算
        _ = width;
        return true;
    }

    /// 向对话历史追加一条消息（role 与 content 都会被复制，退出时统一释放）
    fn appendHistory(self: *AppState, role: []const u8, content: []const u8) void {
        if (content.len == 0) return;
        self.appendHistoryMessage(.{ .role = role, .content = content });
    }

    /// 深拷贝一条消息（含工具字段）追加到内存历史
    fn appendHistoryMessage(self: *AppState, m: ai.Message) void {
        const copy = cloneMessage(self.allocator, m) catch return;
        self.history.append(self.allocator, copy) catch {
            freeMessage(self.allocator, copy);
        };
    }

    /// 持久化一条消息并追加到内存历史（思考内容只落库，不进历史）
    fn recordMessage(
        self: *AppState,
        role: []const u8,
        content: []const u8,
        model: []const u8,
        provider: []const u8,
        reasoning: []const u8,
        reasoning_ms: i64,
    ) void {
        // 入口清洗：非法 UTF-8 会让 JSON 序列化退化为字节数组并污染历史
        const safe_content = sanitizeDup(self.allocator, content) catch return;
        defer self.allocator.free(safe_content);
        const safe_reasoning: ?[]u8 = if (reasoning.len > 0)
            (sanitizeDup(self.allocator, reasoning) catch null)
        else
            null;
        defer if (safe_reasoning) |r| self.allocator.free(r);

        const db_id = self.persistMessage(.{
            .role = role,
            .content = safe_content,
            .model = model,
            .provider = provider,
            .reasoning = if (safe_reasoning) |r| r else "",
            .reasoning_ms = reasoning_ms,
        });
        self.appendHistoryMessage(.{ .role = role, .content = safe_content, .db_id = db_id });
    }

    /// 只落库（不进历史，历史由调用方负责）；返回消息行 id（无库或失败为 0）
    fn persistMessage(self: *AppState, msg: db_mod.NewMessage) i64 {
        if (self.session_id == 0) return 0;
        const db = if (self.db) |*d| d else return 0;
        var m = msg;
        m.session_id = self.session_id;
        const id = db.insertMessage(m) catch 0;
        if (std.mem.eql(u8, m.role, "user")) {
            db.maybeSetSessionTitle(self.session_id, m.content) catch {};
        }
        if (id > self.last_seen_msg_id) self.last_seen_msg_id = id;
        return id;
    }

    /// 空闲时检测其他进程（如 CLI）写入当前会话的新消息并增量追加（外部聊天实时可见）。
    /// 用 SQLite data_version 判断外部提交，避免每帧都查消息表。
    fn pollExternalUpdates(self: *AppState) void {
        // 生成中/压缩中不轮询：本进程 worker 的独立连接写入同样会推进 data_version，
        // 轮询会把"自家写入"误判为外部更新（压缩时还会误报"外部压缩"）
        if (self.isStreaming() or self.isCompacting()) return;
        const db = if (self.db) |*d| d else return;

        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (now - self.last_db_poll_ms < external_poll_interval_ms) return;
        self.last_db_poll_ms = now;

        const dv = db.dataVersion() catch return;
        if (dv == self.db_data_version) return;
        self.db_data_version = dv;

        // 外部进程做了压缩：history 结构已变，整会话重载。
        // 只认"出现更新的 checkpoint"（cp_id > 上次）：cp_id 变小/归零只可能是
        // 会话切换后游标未同步的残留状态，重载反而会打断用户（历史 bug：
        // newSession 未复位游标 → 新会话首轮结束被误判为"外部压缩"）。
        const cp = db.latestCompaction(self.session_id) catch null;
        const cp_id = if (cp) |c| c.id else 0;
        if (cp_id > self.last_compaction_id) {
            Log.warn(.db, "外部压缩检测：cp_id={d} 上次={d}，整会话重载", .{ cp_id, self.last_compaction_id });
            self.last_compaction_id = cp_id;
            self.clearHistory();
            self.clearDisplay();
            self.loadSessionContent(self.session_id);
            self.setToast("会话已被外部压缩，已重载");
            return;
        }

        // 增量加载同样走临时 arena：轮询是周期性的，滞留在 session arena 会持续累积
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rows = db.loadMessagesAfterWith(scratch.allocator(), self.session_id, self.last_seen_msg_id) catch return;
        if (rows.len == 0) return;

        self.applyLoadedMessages(rows, false);
        // 锚点模型：锚定态下锚点指向的内容不动（新消息追加在末尾，不影响上方）；
        // 跟随态保持跟随。无需任何补偿。
        self.setToast("会话已由外部更新");
    }

    /// 有效上下文窗口：CLI 覆盖 > provider 配置 > 模型名启发式
    fn contextWindowCurrent(self: *AppState) u64 {
        if (self.context_window_override > 0) return self.context_window_override;
        const model = self.currentModel();
        const prov = self.currentProvider();
        const popt: u64 = if (prov) |p| p.opt_context_window else 0;
        return resolveContextWindow(&self.config, providerTableId(prov), model, popt);
    }

    /// 当前模型是否回传思考 → 估算是否把 reasoning 计入请求量（保证"估算=实际发送"）。
    fn currentCountsReasoning(self: *AppState) bool {
        return countsReasoningFor(providerTableId(self.currentProvider()), self.currentModel());
    }

    /// 锚点是否可用于当前模型的估算：有条目、在界内、且模型未变。
    /// key 为 0（未标注）时不校验（兼容测试手设锚点）；生产路径播种/刷新锚点时必写 key。
    fn anchorUsable(self: *AppState) ?usize {
        const al = self.usage_anchor_len orelse return null;
        if (al > self.history.items.len or self.usage_anchor_tokens == 0) return null;
        if (self.usage_anchor_key != 0) {
            const prov = self.currentProvider();
            const pname: []const u8 = if (prov) |p| p.name else "";
            if (self.usage_anchor_key != modelIdentityKey(pname, self.currentModel())) return null;
        }
        return al;
    }

    /// 估算当前请求 token（压缩决策/确认框/状态栏显示）。
    /// 取大：账本口径（真实 usage + 增量，可能过期）vs 全量字节口径（永远按当前口径算）。
    /// reasoning 计入与否跟随当前模型（currentCountsReasoning），与发送口径一致。
    fn estimateRequestTokens(self: *AppState) usize {
        // 回合进行中：worker 的估算才是权威（中途压缩后立即变小；主线程历史要等回合结束才重建）
        if (self.worker_est) |e| return e;
        const cr = self.currentCountsReasoning();
        const pure = estimateTokens(historyRequestBytesSlice(self.history.items, cr) + toolsSchemaBytes());
        if (self.anchorUsable()) |anchor_len| {
            const inc = historyRequestBytesSlice(self.history.items[anchor_len..], cr);
            const anchored: usize = @intCast(self.usage_anchor_tokens + estimateTokens(inc));
            return @max(anchored, pure);
        }
        return pure;
    }

    /// 用数据库里最后一条真实 usage 播种上下文占用（加载/切换会话后调用）：
    /// - 显示：直接使用服务端最后一次回传的真实值（input/output/cached 原样，无估算）；
    /// - 压缩决策：同时设锚点（真实值 + 其后增量估算，内部使用，不进显示）。
    /// 无数据（新会话/行已被压缩出历史）时归零（状态栏显示 0%）。
    fn seedUsageFromDb(self: *AppState) void {
        // 先归零：切到无数据会话时不能残留上一个会话的值
        self.last_usage = .{};
        self.context_usage = .{};
        self.worker_est = null;
        self.usage_anchor_len = null;
        self.usage_anchor_tokens = 0;
        self.usage_anchor_key = 0;
        self.usage_estimated = true; // 尚未有"本轮"真实数据（CLI 契约用）

        const db = if (self.db) |*d| d else return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const row = (db.lastUsageRow(scratch.allocator(), self.session_id) catch return) orelse return;
        const in_tokens: u64 = @intCast(row.input_tokens);
        const out_tokens: u64 = @intCast(row.output_tokens);
        if (in_tokens == 0) return;

        // 显示：服务端真实值原样（不做任何估算）
        self.last_usage = .{
            .input_tokens = in_tokens,
            .cached_tokens = @intCast(row.cached_tokens),
            .output_tokens = out_tokens,
        };
        self.context_usage = self.last_usage;

        // 压缩决策锚点：在 history 里定位该行；其后增量走估算（与 estimateRequestTokens 同口径）。
        // 定位不到（已被压缩出历史）则不设锚点（压缩回退纯估算）。
        for (self.history.items, 0..) |m, i| {
            if (m.db_id == row.db_id) {
                self.usage_anchor_len = i + 1;
                self.usage_anchor_tokens = in_tokens + out_tokens;
                self.usage_anchor_key = modelIdentityKey(row.provider, row.model);
                break;
            }
        }
    }

    /// 启动兜底：无需处理（新设计下无估算；无数据即 0%，由 seedUsageFromDb 归零）
    fn ensureUsageDisplayed(self: *AppState) void {
        _ = self;
    }

    /// 同步执行一次上下文压缩（CLI `compact` / 测试用；TUI 手动走异步 startCompaction，
    /// 自动压缩在 worker 首轮前执行——见 streamWorker 循环顶部）。
    /// keep_tokens_override > 0 时覆盖保留窗口（CLI --keep-tokens）。
    fn runCompaction(self: *AppState, keep_tokens_override: usize) CompactionOutcome {
        var outcome = CompactionOutcome{};
        if (self.isStreaming() or self.isCompacting()) {
            outcome.err = "正在生成中";
            return outcome;
        }
        const provider = self.currentProvider() orelse {
            outcome.err = "无可用提供商";
            return outcome;
        };
        const model = self.currentModel();
        if (model.len == 0) {
            outcome.err = "未选择模型";
            return outcome;
        }
        if (self.db == null) {
            outcome.err = "数据库不可用";
            return outcome;
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var plan = CompactionPlan{
            .app = self,
            .arena = &arena,
            .io = self.io,
            .async = false,
            .db_path = "",
            .session_id = self.session_id,
            .endpoint = provider.endpoint,
            .api_key = self.resolvedApiKey(provider),
            .model = model,
            .provider_name = provider.name,
            .behavior = blk: {
                var b = config_mod.behavior(provider);
                b.max_tokens = resolveMaxOutputTokens(&self.config, provider.preset, model);
                break :blk b;
            },
            .environ_map = self.aiEnviron(),
            .history = self.history.items,
            .counts_reasoning = countsReasoningFor(provider.preset, model),
            .keep_tokens = if (keep_tokens_override > 0) keep_tokens_override else self.keep_recent_tokens,
        };
        // 与对话/中途压缩一致：带会话思考档（历史遗留遗漏，2026-10-13 统一）
        {
            const eff = sessionThinkingEffort(self, provider.preset, model);
            plan.behavior.reasoning_effort = arena.allocator().dupe(u8, eff) catch eff;
            plan.behavior.reasoning_off_none = thinkingInfoFor(&self.config, provider.preset, model).off_none;
            plan.behavior.interleaved = if (model_table.lookup(provider.preset, model)) |e| e.interleaved else "";
        }
        // 压缩相关（设置页；默认 = 现行为）
        plan.compaction_effort = arena.allocator().dupe(u8, compactionEffortFor(&self.config, provider.preset, model)) catch "";
        plan.summary_garbage_check = self.config.summary_garbage_check;
        plan.compaction_retry = self.config.compaction_retry;
        plan.compaction_strip_thinking = parseStripThinkingMode(self.config.compaction_strip_thinking);
        self.compact_cancel.store(false, .release);
        // 同步压缩阻塞主线程：主循环无法泵看门狗 → 临时起专用看门狗线程
        // （半开连接时超时唤醒；请求结束/异常均经 defer 停止并 join）
        var wd_stop = std.atomic.Value(bool).init(false);
        const wd_thread = std.Thread.spawn(.{}, syncWatchdogLoop, .{ self, &wd_stop, WatchSlotKind.stream }) catch null;
        defer {
            wd_stop.store(true, .release);
            if (wd_thread) |t| t.join();
        }
        compactionExecute(&plan);

        outcome.compacted = plan.compacted;
        outcome.summarized_messages = plan.summarized;
        outcome.summary_len = plan.summary_len;
        outcome.tokens_before = plan.tokens_before;
        outcome.tail_start_id = plan.tail_start_id;
        outcome.err = plan.err;
        outcome.err_detail_len = plan.err_detail_len;
        if (plan.err_detail_len > 0) {
            @memcpy(outcome.err_detail_buf[0..plan.err_detail_len], plan.err_detail_buf[0..plan.err_detail_len]);
        }

        if (plan.compacted) {
            self.last_usage = .{};
            self.context_usage = .{};
            self.loadSessionContent(self.session_id);
        }
        return outcome;
    }

    fn clearDisplay(self: *AppState) void {
        for (self.messages.items) |msg| {
            self.freeDisplayMessage(msg);
        }
        self.messages.clearRetainingCapacity();
        self.follow_tail = true;
        self.clearSelection();
    }

    fn clearSelection(self: *AppState) void {
        self.sel_active = false;
        self.sel_dragging = false;
        self.auto_scroll_dir = 0;
    }

    /// 根据拖动位置更新自动滚动方向（消息区/输入框各自判定；仅在确实可以滚动时启动）
    fn updateAutoScrollDir(self: *AppState) void {
        self.auto_scroll_dir = 0;
        if (!self.sel_dragging) return;

        switch (self.sel_area) {
            .messages => {
                const rows = self.sel_rows[0..self.sel_row_count];
                if (rows.len == 0) return;
                if (self.drag_y <= rows[0].y) {
                    self.auto_scroll_dir = -1;
                } else if (self.drag_y >= rows[rows.len - 1].y) {
                    self.auto_scroll_dir = 1;
                }
            },
            .input => {
                const rows = self.input_sel_rows[0..self.input_sel_row_count];
                if (rows.len == 0) return;
                if (self.drag_y <= rows[0].y) {
                    // 向上：视口上方还有更早的行时才启动
                    if (self.input.canScrollUp()) self.auto_scroll_dir = -1;
                } else if (self.drag_y >= rows[rows.len - 1].y) {
                    // 向下：视口下方还有更晚的行时才启动
                    if (self.input.canScrollDown(self.input_wrap_width, self.input_content_rows)) {
                        self.auto_scroll_dir = 1;
                    }
                }
            },
        }
    }

    /// 自动滚动后用最新行映射重算选区端点（在绘制之后调用）
    fn refreshDragSelection(self: *AppState) void {
        if (!self.sel_dragging) return;
        switch (self.sel_area) {
            .messages => {
                if (self.pointFromScreen(self.drag_x, self.drag_y)) |p| {
                    self.sel_current = p;
                }
            },
            .input => {
                if (self.pointFromInputClamped(self.drag_x, self.drag_y)) |p| {
                    self.sel_current = p;
                }
            },
        }
    }

    /// 停止拖动（保留选区）；用于按键打断等场景
    fn stopDragging(self: *AppState) void {
        self.sel_dragging = false;
        self.auto_scroll_dir = 0;
    }

    /// 让光标在模型列表视口内可见
    fn clampModelViewStart(self: *AppState, visible: usize) void {
        if (visible == 0) return;
        if (self.model_select_index < self.model_view_start) {
            self.model_view_start = self.model_select_index;
        } else if (self.model_select_index >= self.model_view_start + visible) {
            self.model_view_start = self.model_select_index - visible + 1;
        }
    }

    /// 让光标在会话列表视口内可见
    fn clampSessionViewStart(self: *AppState, visible: usize) void {
        if (visible == 0) return;
        if (self.session_select_index < self.session_view_start) {
            self.session_view_start = self.session_select_index;
        } else if (self.session_select_index >= self.session_view_start + visible) {
            self.session_view_start = self.session_select_index - visible + 1;
        }
    }

    /// 消息区翻页步长（按实际可见行数）
    fn messagePageRows(self: *AppState) usize {
        return if (self.message_visible_rows > 0) self.message_visible_rows else 10;
    }

    /// ── 滚动锚点原语（锚点模型）──
    ///
    /// 视口位置由 (anchor_msg, anchor_row) 描述：视口首行 = 第 anchor_msg 条显示
    /// 消息的第 anchor_row 行（row == 行数时为该消息后的分隔空行）。
    /// follow_tail = true 时不看锚点，视口钉在末尾（默认态）。
    /// 消息的行数（含行数缓存）
    fn msgRows(self: *AppState, idx: usize, width: usize) usize {
        if (idx >= self.messages.items.len) return 0;
        return messageRowCountCached(&self.messages.items[idx], width);
    }

    /// 某消息"占用的总行数"（含其后分隔空行）
    fn msgSpan(self: *AppState, idx: usize, width: usize) usize {
        const rows = self.msgRows(idx, width);
        return rows + (if (idx + 1 < self.messages.items.len) @as(usize, 1) else 0);
    }

    /// 把锚点向上移动 delta 行（越过消息边界时跨到上一条消息）。
    /// 调用方需先确保处于锚定态（beginAnchor）；返回实际移动的行数。
    fn anchorMoveUp(self: *AppState, delta: usize, width: usize) usize {
        var moved: usize = 0;
        var remaining = delta;
        while (remaining > 0) {
            // 当前消息内可上移的行数 = anchor_row
            if (self.anchor_row > 0) {
                const step = @min(self.anchor_row, remaining);
                self.anchor_row -= step;
                remaining -= step;
                moved += step;
                continue;
            }
            if (self.anchor_msg == 0) break; // 已到顶
            // 跨到上一条消息：从它的分隔空行处继续（空行占 1 行，然后再进内容）
            self.anchor_msg -= 1;
            const rows = self.msgRows(self.anchor_msg, width);
            const back: usize = 1 + rows; // 分隔空行 + 消息内容
            if (remaining >= back) {
                // 直接越过整条上一条消息，锚点停在它的首行
                self.anchor_row = 0;
                remaining -= back;
                moved += back;
            } else {
                // 落在分隔空行或内容中间：从末尾往回数
                self.anchor_row = back - remaining;
                moved += remaining;
                remaining = 0;
            }
        }
        return moved;
    }

    /// 把锚点向下移动 delta 行（越过消息边界时跨到后一条消息）。
    /// 返回实际移动的行数（到底则停在末尾并回到跟随态）。
    fn anchorMoveDown(self: *AppState, delta: usize, width: usize) usize {
        var moved: usize = 0;
        var remaining = delta;
        while (remaining > 0) {
            const rows = self.msgRows(self.anchor_msg, width);
            const span = self.msgSpan(self.anchor_msg, width);
            const in_span = span - self.anchor_row;
            if (remaining < in_span) {
                self.anchor_row += remaining;
                moved += remaining;
                remaining = 0;
                break;
            }
            // 跨到下一条消息
            if (self.anchor_msg + 1 >= self.messages.items.len) {
                // 已到已加载的末尾：若尾部还有被裁历史（tail_has_more），
                // 停在末尾等回拉（下一帧 updateMessageWindow 会补），不回跟随态；
                // 否则真正到底，回跟随态。
                self.anchor_row = rows;
                moved += in_span;
                remaining = 0;
                if (!self.tail_has_more) self.follow_tail = true;
                break;
            }
            self.anchor_msg += 1;
            self.anchor_row = 0;
            moved += in_span;
            remaining -= in_span;
        }
        return moved;
    }

    /// 计算"尾部视口顶部"位置写入锚点（不改 follow_tail）。
    /// viewport_rows = 真实视口高度；从末尾往回累计行数直到凑够一屏，
    /// 只有视口内几条消息被触碰（O(可视)）。
    fn computeTailTop(self: *AppState, width: usize, viewport_rows: usize) void {
        if (self.messages.items.len == 0) {
            self.anchor_msg = 0;
            self.anchor_row = 0;
            return;
        }
        var need = if (viewport_rows > 0) viewport_rows else 1;
        var i: usize = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const span = self.msgSpan(i, width);
            if (span >= need) {
                self.anchor_msg = i;
                self.anchor_row = span - need;
                return;
            }
            need -= span;
        }
        self.anchor_msg = 0;
        self.anchor_row = 0;
    }

    /// 进入锚定模式：跟随态下先把锚点定到当前尾部视口顶部。
    fn beginAnchor(self: *AppState, width: usize) void {
        if (!self.follow_tail) return;
        self.computeTailTop(width, self.messagePageRows());
        self.follow_tail = false;
    }

    /// 向上滚动 delta 行（进入锚定态；到顶停住）。
    fn scrollUp(self: *AppState, delta: usize) void {
        const width = self.message_wrap_width;
        if (width == 0) return;
        self.beginAnchor(width);
        _ = self.anchorMoveUp(delta, width);
    }

    /// 向下滚动 delta 行（跟随态无操作；到底回到跟随态）。
    fn scrollDown(self: *AppState, delta: usize) void {
        const width = self.message_wrap_width;
        if (width == 0 or self.follow_tail) return;
        _ = self.anchorMoveDown(delta, width);
    }

    /// 是否可上滚（视口上方还有内容）
    fn canScrollUp(self: *AppState) bool {
        if (self.follow_tail) return true; // 跟随态：上方总有内容（除非空会话）
        return self.anchor_msg > 0 or self.anchor_row > 0;
    }

    /// 右上角临时悬浮通知（2 秒）
    fn setToast(self: *AppState, text: []const u8) void {
        const n = @min(text.len, self.toast.len);
        @memcpy(self.toast[0..n], text[0..n]);
        self.toast_len = n;
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.toast_until_ms = now + 2000;
    }

    /// 屏幕坐标 → 内容位置（严格命中：仅当 y 落在有文本的渲染行上）
    fn pointFromScreenStrict(self: *AppState, x: u16, y: u16) ?SelPoint {
        for (self.sel_rows[0..self.sel_row_count]) |*row| {
            if (row.y != y) continue;
            if (!rowSegmentsLive(self, row)) return null; // 陈旧行（内容已重分配）：视为无文本
            // 该行无文本（如分隔线）：取下方最近的有文本行
            if (pointInRow(row, x)) |p| return p;
            return null;
        }
        return null;
    }

    /// 屏幕坐标 → 内容位置（基于当前帧的行映射；没有映射的行取垂直距离最近的文本行）
    fn pointFromScreen(self: *AppState, x: u16, y: u16) ?SelPoint {
        const rows = self.sel_rows[0..self.sel_row_count];
        if (rows.len == 0) return null;

        // 精确命中该屏幕行
        for (rows, 0..) |*row, i| {
            if (row.y != y) continue;
            if (rowSegmentsLive(self, row)) {
                if (pointInRow(row, x)) |p| return p;
            }
            // 该行无文本（如分隔线）：优先取下方最近的有文本行
            for (rows[i + 1 ..]) |*next| {
                if (!rowSegmentsLive(self, next)) continue;
                if (pointInRow(next, x)) |p| return p;
            }
            var j = i;
            while (j > 0) {
                j -= 1;
                if (!rowSegmentsLive(self, &rows[j])) continue;
                if (pointInRow(&rows[j], x)) |p| return p;
            }
            return null;
        }

        // 光标落在没有映射的行（思考块头/空行等）或区域之外：
        // 取垂直距离最近的有文本行（同距优先下方），避免端点跳到远端
        var below: ?SelPoint = null;
        var below_dist: usize = 0;
        for (rows) |*row| {
            if (row.y < y) continue;
            if (!rowSegmentsLive(self, row)) continue;
            if (pointInRow(row, x)) |p| {
                below = p;
                below_dist = @as(usize, row.y) - y;
                break;
            }
        }
        var above: ?SelPoint = null;
        var above_dist: usize = 0;
        var j = rows.len;
        while (j > 0) {
            j -= 1;
            const row = &rows[j];
            if (row.y > y) continue;
            if (!rowSegmentsLive(self, row)) continue;
            if (pointInRow(row, x)) |p| {
                above = p;
                above_dist = @as(usize, y) - row.y;
                break;
            }
        }
        if (below) |p| {
            if (above == null or below_dist <= above_dist) return p;
        }
        return above;
    }

    /// 屏幕坐标 → 输入框内容位置（严格命中可视行）
    fn pointFromInputStrict(self: *AppState, x: u16, y: u16) ?SelPoint {
        for (self.input_sel_rows[0..self.input_sel_row_count]) |row| {
            if (row.y != y) continue;
            const text = self.input.value();
            return .{ .off = offsetInRange(text, row.start, row.end, x -| row.x) };
        }
        return null;
    }

    /// 屏幕坐标 → 输入框内容位置（垂直方向夹取到首/末可视行）
    fn pointFromInputClamped(self: *AppState, x: u16, y: u16) ?SelPoint {
        const rows = self.input_sel_rows[0..self.input_sel_row_count];
        if (rows.len == 0) return null;
        var row: InputSelRow = undefined;
        if (y <= rows[0].y) {
            row = rows[0];
        } else if (y >= rows[rows.len - 1].y) {
            row = rows[rows.len - 1];
        } else {
            for (rows) |r| {
                if (r.y == y) {
                    row = r;
                    break;
                }
            }
        }
        const text = self.input.value();
        return .{ .off = offsetInRange(text, row.start, row.end, x -| row.x) };
    }

    /// 输入框选区的字节范围 [lo, hi)；无有效选区返回 null
    fn inputSelectionRange(self: *AppState) ?[2]usize {
        if (!self.sel_active or self.sel_area != .input) return null;
        const text = self.input.value();
        const a = @min(self.sel_anchor.off, text.len);
        const b = @min(self.sel_current.off, text.len);
        const lo = @min(a, b);
        const hi = @max(a, b);
        if (hi <= lo) return null;
        return .{ lo, hi };
    }

    /// 方向键折叠输入框选区（主流编辑器语义）：左/上折叠到左边缘、右/下折叠到右边缘；
    /// 清除选区并把光标移到边缘，返回 true 表示存在有效选区并已折叠。
    /// 注意：主输入框的选区存在 app 层（sel_anchor/sel_current），input.sel_range
    /// 只是绘制时同步的镜像，因此这里以 inputSelectionRange() 为准。
    fn collapseInputSelection(self: *AppState, to_right: bool) bool {
        if (!self.sel_active or self.sel_area != .input) return false;
        if (self.inputSelectionRange()) |r| {
            self.input.cursor = if (to_right) r[1] else r[0];
            self.input.follow_cursor = true;
            self.input.sel_range = null; // 立即清除镜像，避免本帧残留高亮
            self.clearSelection();
            return true;
        }
        self.clearSelection();
        return false;
    }

    /// 删除输入框选中内容（无选区时无操作）
    fn deleteInputSelection(self: *AppState) void {
        if (self.inputSelectionRange()) |r| {
            self.input.deleteRange(r[0], r[1]);
            self.clearSelection();
        }
    }

    /// 全选输入框文本
    fn selectAllInput(self: *AppState) void {
        const text = self.input.value();
        if (text.len == 0) {
            self.clearSelection();
            return;
        }
        self.sel_area = .input;
        self.sel_anchor = .{ .off = 0 };
        self.sel_current = .{ .off = text.len };
        self.sel_active = true;
        self.sel_dragging = false;
        self.auto_scroll_dir = 0;
    }

    /// 复制选中内容到剪贴板
    fn copySelection(self: *AppState) void {
        if (!self.sel_active) return;

        if (self.sel_area == .input) {
            const text = self.input.value();
            const sel = extractInputSelection(text, self.sel_anchor.off, self.sel_current.off);
            if (sel.len == 0) {
                self.clearSelection();
                return;
            }
            if (clipboard.setText(self.io, self.allocator, sel)) {
                var note_buf: [64]u8 = undefined;
                const note = std.fmt.bufPrint(&note_buf, "已复制 {d} 字符", .{sel.len}) catch "已复制";
                self.setToast(note);
            } else {
                self.setToast("复制到剪贴板失败");
            }
            self.clearSelection();
            return;
        }

        // 窗口化保护：选区跨到的消息若已卸载，先重载（否则复制出空内容）
        if (self.windowing_enabled) {
            const lo = @min(self.sel_anchor.msg, self.sel_current.msg);
            const hi = @max(self.sel_anchor.msg, self.sel_current.msg);
            if (hi < self.messages.items.len) {
                for (self.messages.items[lo .. hi + 1]) |*m| {
                    if (!m.content_loaded) _ = self.reloadMessage(m, self.message_wrap_width);
                }
            }
        }

        const contents = self.allocator.alloc([]const u8, self.messages.items.len) catch return;
        defer self.allocator.free(contents);
        const reasonings = self.allocator.alloc([]const u8, self.messages.items.len) catch return;
        defer self.allocator.free(reasonings);
        for (self.messages.items, 0..) |m, i| {
            contents[i] = m.content;
            reasonings[i] = if (m.reasoning) |r| r else "";
        }

        const text = extractSelectionText(self.allocator, contents, reasonings, self.sel_anchor, self.sel_current) catch return;
        defer self.allocator.free(text);

        if (text.len == 0) {
            self.clearSelection();
            return;
        }

        // 选区可能覆盖历史脏字节：复制前清洗为合法 UTF-8
        var copy_text: []const u8 = text;
        var clean: ?[]u8 = null;
        if (!std.unicode.utf8ValidateSlice(text)) {
            clean = ai.sanitizeUtf8(self.allocator, text) catch null;
            if (clean) |c| copy_text = c;
        }
        defer if (clean) |c| self.allocator.free(c);

        if (clipboard.setText(self.io, self.allocator, copy_text)) {
            var note_buf: [64]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "已复制 {d} 字符", .{copy_text.len}) catch "已复制";
            self.setToast(note);
        } else {
            self.setToast("复制到剪贴板失败");
        }
        self.clearSelection();
    }

    /// 剪切输入框选中内容到剪贴板（消息区为只读，不剪切）
    fn cutSelection(self: *AppState) void {
        _ = self.cutSelectionWith(clipboard.setText);
    }

    /// 剪切实现：先写剪贴板，成功后再删除选中文本（失败则原文与选区保留，避免丢数据）。
    /// write 可注入以便单测（生产环境为 clipboard.setText）
    fn cutSelectionWith(self: *AppState, write: ClipboardWriter) bool {
        const r = self.inputSelectionRange() orelse return false;
        const text = self.input.value();
        const sel = text[r[0]..r[1]];
        if (!write(self.io, self.allocator, sel)) {
            self.setToast("剪切到剪贴板失败");
            return false;
        }
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "已剪切 {d} 字符", .{sel.len}) catch "已剪切";
        self.setToast(note);
        self.input.deleteRange(r[0], r[1]);
        self.clearSelection();
        return true;
    }

    fn clearHistory(self: *AppState) void {
        for (self.history.items) |msg| {
            freeMessage(self.allocator, msg);
        }
        self.history.clearRetainingCapacity();
        // 历史整体更换：usage 锚点失效
        self.usage_anchor_len = null;
        self.usage_anchor_tokens = 0;
        self.usage_anchor_key = 0;
    }

    /// 把数据库中的消息灌入内存历史与界面显示（无 checkpoint 版本）。
    /// `prepend_system`：增量追加传 false（历史里已有 system，勿重复前置）
    fn applyLoadedMessages(self: *AppState, rows: []const db_mod.MessageRow, prepend_system: bool) void {
        self.applyLoadedMessagesWithCheckpoint(rows, null, &.{}, true, prepend_system);
    }

    /// 把数据库中的消息灌入内存历史与界面显示
    /// - system：政策A——提示词属于程序（随源码版本升级）；DB 不含 system 行，
    ///   重建时统一前置当前值一次（`prepend_system=true`）
    /// - 有 checkpoint：历史重建为 system + 摘要伪消息 + 保留区
    /// - 摘要行（role='summary'）在显示中就地渲染（黄标题 + 思考块 + 正文）
    /// - assistant/tool：恢复工具调用字段与提示行
    fn applyLoadedMessagesWithCheckpoint(
        self: *AppState,
        rows: []const db_mod.MessageRow,
        checkpoint: ?db_mod.CompactionRow,
        compactions: []const db_mod.CompactionRow,
        with_display: bool,
        prepend_system: bool,
    ) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // 工具调用索引：id → 名称/参数（在 tool 行重建工具块/调用行时需要参数生成标题）。
        // 哈希表：长会话（上万行）下逐行线性扫描是 O(n²)（实测 15.8k 行 ~95ms
        // 仅此处），查表把这段降到 O(n)。
        var call_idx = std.StringHashMapUnmanaged(ToolCallArgs){};
        defer call_idx.deinit(arena);

        // 政策A：请求前缀 = 程序当前的 system_prompt（打开/重建时只前置这一次）
        if (prepend_system) self.appendHistory("system", system_prompt);
        // 摘要文本：优先取 role='summary' 的消息行；消息行落库失败时回退到 compaction.summary
        var summary_text: []const u8 = "";
        var summary_msg_id: i64 = 0;
        if (checkpoint) |cp| {
            summary_msg_id = cp.summary_message_id;
            if (summary_msg_id != 0) {
                for (rows) |row| {
                    if (row.id == summary_msg_id) {
                        // 历史数据可能含旧 bug 遗留的嵌套包装（模型把标签抄进摘要）→ 剥离
                        summary_text = checkpointBody(row.content);
                        break;
                    }
                }
            }
            if (summary_text.len == 0) summary_text = checkpointBody(cp.summary);
        }

        if (checkpoint != null) {
            // 被压缩区不再发送：历史 = 摘要 + 保留区（system 已由前置步骤写入）
            self.appendCheckpointHistory(summary_text);
        }

        // 注意：历史只收保留区（id >= tail_start_id），但**显示始终保留全部消息**，
        // 这样用户仍能往上滚动查看被压缩的历史。
        // 摘要行按各自的真实位置就地渲染（与生成时一致，重启后位置不变）。
        for (rows) |row| {
            if (row.id > self.last_seen_msg_id) self.last_seen_msg_id = row.id;
            const in_tail = checkpoint == null or row.id >= checkpoint.?.tail_start_id;

            // 压缩摘要行（role='summary'）：显示为黄标题 + 思考块 + 正文；不进历史
            if (std.mem.eql(u8, row.role, "summary")) {
                if (with_display) {
                    var notice_buf: [256]u8 = undefined;
                    var tokens_before: i64 = 0;
                    var summarized: usize = 0;
                    for (compactions) |cp| {
                        if (cp.summary_message_id == row.id) {
                            tokens_before = cp.tokens_before;
                            for (rows) |r| {
                                if (r.id < cp.tail_start_id) summarized += 1;
                            }
                            break;
                        }
                    }
                    const header = formatCompactionNotice(
                        &notice_buf,
                        summarized,
                        row.content.len,
                        @intCast(@max(tokens_before, 0)),
                    );
                    self.addMessage(header, .{ .fg = busy_accent });
                    self.addLoadedAssistantMessage(
                        checkpointBody(row.content),
                        row.reasoning,
                        row.reasoning_ms,
                        row.id,
                    );
                }
                continue;
            }

            if (std.mem.eql(u8, row.role, "tool")) {
                if (in_tail) {
                    // 折叠仅面向 AI：已标记折叠的行重建为 stub（与实时折叠路径同形），
                    // 未折叠的用全文。content 在 DB 里始终是全文（导出/UI 用）。
                    // stub 用栈缓冲构造，appendHistoryMessage 内部会深拷贝，无需额外分配
                    var stub_buf: [192]u8 = undefined;
                    const hist_content = if (row.folded != 0) blk: {
                        const tool_label = if (row.tool_name.len > 0) row.tool_name else "tool";
                        break :blk std.fmt.bufPrint(&stub_buf, "{s}：{s} 输出 {d} 字符。如需内容请重新调用该工具]", .{
                            context_mod.fold_marker,
                            tool_label,
                            row.content.len,
                        }) catch row.content;
                    } else row.content;
                    self.appendHistoryMessage(.{
                        .role = "tool",
                        .content = hist_content,
                        .tool_call_id = row.tool_call_id,
                        .db_id = row.id,
                        .folded = row.folded != 0,
                    });
                }
                // 找到对应的调用（优先用落库的工具名，参数从调用索引取）
                var name: []const u8 = row.tool_name;
                var args: []const u8 = "";
                if (call_idx.get(row.tool_call_id)) |ci| {
                    args = ci.arguments;
                    if (name.len == 0) name = ci.name;
                }
                // 增量刷新时，调用可能在本批次之外：从已有历史里找对应调用
                if (args.len == 0) {
                    for (self.history.items) |hm| {
                        if (hm.tool_calls) |cs| {
                            for (cs) |c| {
                                if (std.mem.eql(u8, c.id, row.tool_call_id)) {
                                    args = c.arguments;
                                    if (name.len == 0) name = c.name;
                                    break;
                                }
                            }
                        }
                    }
                }
                if (with_display) {
                    const kind = entryKindForToolRow(row);
                    if (name.len == 0) name = "tool";
                    if (kind == .call_line) {
                        const header = formatToolCallLine(arena, name, args);
                        self.appendCallLineEntry(row, header, header);
                    } else {
                        const header = toolHeaderText(arena, name, args) orelse name;
                        self.appendBlockEntry(row, kind, header);
                    }
                }
                continue;
            }

            if (std.mem.eql(u8, row.role, "assistant")) {
                const calls = parseToolCalls(arena, row.tool_calls);
                if (in_tail) {
                    // 思考一并进历史：部分网关（DeepSeek 系等）要求 assistant 消息
                    // 回传 reasoning（见 ai.zig messageToValue 的 interleaved 处理）
                    self.appendHistoryMessage(.{
                        .role = "assistant",
                        .content = row.content,
                        .reasoning = row.reasoning,
                        .tool_calls = calls,
                        .db_id = row.id,
                    });
                }
                // 先恢复正文（工具提示行/块由对应的 tool 行生成，与流式渲染顺序一致）
                if (with_display) self.addLoadedAssistantMessage(row.content, row.reasoning, row.reasoning_ms, row.id);
                if (calls) |cs| {
                    for (cs) |c| {
                        // 先到先得（与旧线性扫描的首个匹配一致；id 理论唯一，防御重复）
                        if (call_idx.getOrPut(arena, c.id)) |gop| {
                            if (!gop.found_existing) gop.value_ptr.* = .{ .name = c.name, .arguments = c.arguments };
                        } else |_| {}
                    }
                }
                continue;
            }

            // 系统通知（工作目录切换/回退等）：进历史（发送时转 user）+ 暗淡灰色显示
            if (std.mem.eql(u8, row.role, "system")) {
                if (in_tail) {
                    self.appendHistoryMessage(.{ .role = "system", .content = row.content, .db_id = row.id });
                }
                if (with_display) self.addSystemNotice(row.content);
                continue;
            }

            // user 及其他角色
            if (in_tail) {
                self.appendHistoryMessage(.{ .role = row.role, .content = row.content, .db_id = row.id });
            }
            if (with_display and std.mem.eql(u8, row.role, "user")) {
                self.addUserMessageDb(row.content, row.id);
            }
        }

        // 恢复长会话时先批量折叠较早的工具输出，避免第一轮就把整段历史发给模型
        _ = self.maybeFoldOldToolOutputs();

        // 加载会话后应用服务端最后一次真实 usage（无数据即 0%）
        self.seedUsageFromDb();
    }

    /// 从数据库恢复的 AI 回复（Markdown + 思考块，思考块默认折叠）
    fn addLoadedAssistantMessage(self: *AppState, content: []const u8, reasoning: []const u8, reasoning_ms: i64, db_id: i64) void {
        // 纯工具调用轮（无正文也无思考）没有可显示内容：不创建空消息，否则 0 行消息
        // 会让相邻消息的间隔叠成两个空行（实时路径对这类回合也不会创建显示消息）
        if (content.len == 0 and reasoning.len == 0) return;

        const owned_content: []const u8 = if (content.len > 0)
            (self.allocator.dupe(u8, content) catch return)
        else
            "";
        var parsed: ?[]md_mod.Line = null;
        if (content.len > 0) {
            parsed = md_mod.parse(self.allocator, owned_content, md_mod.default_styles) catch null;
        }
        var owned_reasoning: ?[]u8 = null;
        if (reasoning.len > 0) {
            owned_reasoning = self.allocator.dupe(u8, reasoning) catch null;
        }
        self.messages.append(self.allocator, .{
            .content = owned_content,
            .style = .{ .fg = .white },
            .md = parsed,
            .reasoning = owned_reasoning,
            .reasoning_ms = reasoning_ms,
            .db_id = db_id,
            .entry_kind = .text,
        }) catch {
            if (owned_content.len > 0) self.allocator.free(owned_content);
            if (parsed) |md| md_mod.free(self.allocator, md);
            if (owned_reasoning) |r| self.allocator.free(r);
            return;
        };
        self.follow_tail = true;
    }

    /// 加载会话内容（含 compaction checkpoint；会清空当前历史/显示）。
    /// TUI（windowing_enabled）走懒加载：元数据 + 尾部物化，内容按需加载；
    /// 其余（CLI/测试/元数据不可用）走全量路径。
    fn loadSessionContent(self: *AppState, session_id: i64) void {
        const db = if (self.db) |*d| d else return;
        // 大结果集用临时 arena 承接，处理完立即整体释放：
        // fridge 的 fetchAll 默认分配在 session arena（仅 deinit 时释放），
        // 长会话每次加载都会把全部行永久滞留其中
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const checkpoint = db.latestCompaction(session_id) catch null;
        const compactions = db.listCompactions(scratch.allocator(), session_id) catch &.{};

        // 懒加载（TUI）：只读尾部元数据（覆盖索引，不碰内容页；上方条数用 COUNT 估算）
        // + 尾部窗口物化。加载耗时/内存不再随会话规模增长。
        if (self.windowing_enabled) {
            const meta_limit: usize = 600; // 尾部元数据条数（窗口 ~500 + 余量）
            if (db.loadDisplayMetaTail(scratch.allocator(), session_id, meta_limit)) |meta| {
                self.loadSessionLazy(session_id, meta, checkpoint, compactions);
                return;
            } else |_| {}
        }

        const rows = db.loadMessagesWith(scratch.allocator(), session_id) catch {
            self.addMessage("加载会话失败", .{ .fg = .red });
            return;
        };
        self.clearHistory();
        self.clearDisplay();
        self.clearSelection();
        // 切会话丢弃排队消息：有则提示（避免“看起来已发送”的误解）
        const dropped_n = self.pendingSendsCount();
        if (dropped_n > 0) {
            var db_tb: [64]u8 = undefined;
            self.setToast(std.fmt.bufPrint(&db_tb, "已丢弃 {d} 条未发送的排队消息", .{dropped_n}) catch "已丢弃未发送的排队消息");
        }
        self.clearPendingSends();
        self.session_id = session_id;
        // 记录"上次访问"：下次启动时自动恢复该会话
        db.touchSession(session_id) catch {};
        self.loadWorkDirFor(session_id);
        self.last_seen_msg_id = 0;
        self.last_compaction_id = if (checkpoint) |c| c.id else 0;
        if (rows.len == 0 and checkpoint == null) {
            // 空会话：历史 = 当前提示词；无 usage 数据 → 上下文占用归零
            self.appendHistory("system", system_prompt);
            self.seedUsageFromDb();
            return;
        }
        self.applyLoadedMessagesWithCheckpoint(rows, checkpoint, compactions, true, true);
        Log.info(.startup, "加载会话 {d}: {d} 行, checkpoint={}", .{ session_id, rows.len, checkpoint != null });
    }

    /// 懒加载显示路径（TUI）：加载耗时/内存不随会话增长。
    /// - 历史：摘要行 + 保留区（与全量路径一致）；
    /// - 显示：按元数据逐行建条目，尾部窗口（lazy_materialize_lines 行以内）
    ///   完整构建，其余为壳（估算行高），滚入视口时经 reloadMessage 物化。
    fn loadSessionLazy(
        self: *AppState,
        session_id: i64,
        meta: []const db_mod.DisplayMetaRow,
        checkpoint: ?db_mod.CompactionRow,
        compactions: []const db_mod.CompactionRow,
    ) void {
        const db = if (self.db) |*d| d else return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        const tail_lo: i64 = if (checkpoint) |c| c.tail_start_id else 0;
        const tail_rows = db.loadMessagesRange(a, session_id, tail_lo, std.math.maxInt(i64)) catch &.{};
        // 只加载实际会用到的摘要行：最新 checkpoint 的摘要（历史需要）+ 当前
        // 尾部元数据窗口里出现的摘要（显示物化需要）。绝不能按 role 扫全会话——
        // 83k 条消息的会话会因此回表读完全部内容页（冷盘实测 ~2.4s）。
        var summary_list = std.ArrayListUnmanaged(db_mod.MessageRow).empty;
        for (tail_rows) |row| {
            if (std.mem.eql(u8, row.role, "summary")) summary_list.append(a, row) catch {};
        }
        if (checkpoint) |cp| {
            if (cp.summary_message_id != 0) {
                var found = false;
                for (summary_list.items) |r| {
                    if (r.id == cp.summary_message_id) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    if (db.loadMessageById(a, session_id, cp.summary_message_id) catch null) |row| {
                        if (std.mem.eql(u8, row.role, "summary")) summary_list.append(a, row) catch {};
                    }
                }
            }
        }
        for (meta) |m| {
            if (!std.mem.eql(u8, m.role, "summary")) continue;
            var found = false;
            for (summary_list.items) |r| {
                if (r.id == m.id) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (db.loadMessageById(a, session_id, m.id) catch null) |row| {
                    if (std.mem.eql(u8, row.role, "summary")) summary_list.append(a, row) catch {};
                }
            }
        }
        const summary_rows = summary_list.items;

        self.clearHistory();
        self.clearDisplay();
        self.clearSelection();
        // 切会话丢弃排队消息：有则提示（避免“看起来已发送”的误解）
        const dropped_n = self.pendingSendsCount();
        if (dropped_n > 0) {
            var db_tb: [64]u8 = undefined;
            self.setToast(std.fmt.bufPrint(&db_tb, "已丢弃 {d} 条未发送的排队消息", .{dropped_n}) catch "已丢弃未发送的排队消息");
        }
        self.clearPendingSends();
        self.session_id = session_id;
        db.touchSession(session_id) catch {};
        self.loadWorkDirFor(session_id);
        self.last_seen_msg_id = 0;
        self.last_compaction_id = if (checkpoint) |c| c.id else 0;

        if (meta.len == 0 and checkpoint == null) {
            self.appendHistory("system", system_prompt);
            self.seedUsageFromDb();
            return;
        }

        // 历史：摘要行（供摘要文本解析）+ 保留区
        var combined = std.ArrayListUnmanaged(db_mod.MessageRow).empty;
        combined.appendSlice(a, summary_rows) catch {};
        combined.appendSlice(a, tail_rows) catch {};
        self.applyLoadedMessagesWithCheckpoint(combined.items, checkpoint, compactions, false, true);

        // 显示：只取尾部元数据（limit 条），上方条数记入 trimmed_above——
        // 不再全量读元数据 + 建壳再裁掉（那会让加载耗时随会话线性增长）。
        const head_count: usize = blk: {
            const total = db.countMessages(a, session_id) catch 0;
            break :blk if (total > @as(i64, @intCast(meta.len))) @intCast(total - @as(i64, @intCast(meta.len))) else 0;
        };
        self.trimmed_above = head_count;
        self.tail_has_more = false; // 尾部就是会话尾（只裁了头部）
        self.buildDisplayFromMeta(meta, tail_rows, summary_rows, compactions);
        Log.info(.startup, "加载会话 {d}: {d} 行（懒加载，尾部 {d} 条元数据）", .{ session_id, head_count + meta.len, meta.len });
    }

    /// 按元数据构建显示条目（懒加载）：尾部窗口物化，其余为壳。
    fn buildDisplayFromMeta(
        self: *AppState,
        meta: []const db_mod.DisplayMetaRow,
        tail_rows: []const db_mod.MessageRow,
        summary_rows: []const db_mod.MessageRow,
        compactions: []const db_mod.CompactionRow,
    ) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // 尾部行的 id → 行（物化时取内容/参数）
        var tail_by_id = std.AutoHashMapUnmanaged(i64, *const db_mod.MessageRow){};
        defer tail_by_id.deinit(arena);
        for (tail_rows) |*r| tail_by_id.put(arena, r.id, r) catch {};
        var summary_by_id = std.AutoHashMapUnmanaged(i64, *const db_mod.MessageRow){};
        defer summary_by_id.deinit(arena);
        for (summary_rows) |*r| summary_by_id.put(arena, r.id, r) catch {};

        // 尾部工具行的参数索引：call_id → (name, arguments)（物化块/调用行时生成标题）
        var call_idx = std.StringHashMapUnmanaged(ToolCallArgs){};
        defer call_idx.deinit(arena);
        for (tail_rows) |row| {
            if (!std.mem.eql(u8, row.role, "assistant")) continue;
            if (row.tool_calls.len == 0) continue;
            const calls = parseToolCalls(arena, row.tool_calls) orelse continue;
            for (calls) |c| {
                if (call_idx.getOrPut(arena, c.id)) |gop| {
                    if (!gop.found_existing) gop.value_ptr.* = .{ .name = c.name, .arguments = c.arguments };
                } else |_| {}
            }
        }

        // 物化阈值：从尾往前累计估算行数（屏幕宽度未知时按 80 列估），
        // 到 lazy_materialize_lines 行止；这些条目完整构建，其余建壳。
        var materialize_from: usize = meta.len;
        {
            var acc: usize = 0;
            var i: usize = meta.len;
            while (i > 0) {
                i -= 1;
                const m = meta[i];
                acc += estimateShellRows(
                    @intCast(@max(m.disp_bytes, 0)),
                    @intCast(@max(m.disp_lines, 0)),
                    entryKindFromDispKind(m.disp_kind),
                    80,
                    m.has_reasoning != 0,
                ) + 1;
                if (acc >= lazy_materialize_lines) {
                    materialize_from = i;
                    break;
                }
            }
        }

        for (meta, 0..) |m, i| {
            const in_window = i >= materialize_from;
            const role = m.role;
            if (std.mem.eql(u8, role, "summary")) {
                // 压缩摘要行：黄标题（极小，常驻 db_id=0）+ 摘要正文条目
                var notice_buf: [256]u8 = undefined;
                var tokens_before: i64 = 0;
                var summarized: usize = 0;
                for (compactions) |cp| {
                    if (cp.summary_message_id == m.id) {
                        tokens_before = cp.tokens_before;
                        for (meta) |mm| {
                            if (mm.id < cp.tail_start_id) summarized += 1;
                        }
                        break;
                    }
                }
                const header = formatCompactionNotice(
                    &notice_buf,
                    summarized,
                    @intCast(@max(m.disp_bytes, 0)),
                    @intCast(@max(tokens_before, 0)),
                );
                self.addMessage(header, .{ .fg = busy_accent });
                if (in_window and summary_by_id.get(m.id) != null) {
                    const row = summary_by_id.get(m.id).?;
                    self.addLoadedAssistantMessage(checkpointBody(row.content), row.reasoning, row.reasoning_ms, m.id);
                    self.markLastEntry(.text);
                } else {
                    self.appendShellEntry(m, .text, false);
                }
                continue;
            }

            if (std.mem.eql(u8, role, "tool")) {
                const kind = entryKindFromDispKind(m.disp_kind);
                if (kind == .call_line) {
                    // 调用行（+ 错误时的失败行）；批次外/缺失时回退建壳（可后续物化）
                    if (in_window and tail_by_id.get(m.id) != null) {
                        const row = tail_by_id.get(m.id).?;
                        const header = self.materializeToolHeader(arena, row.*, .call_line, &call_idx);
                        self.appendCallLineEntry(row.*, header, header);
                    } else {
                        self.appendShellEntry(m, .call_line, false);
                        if (m.is_error != 0) self.appendShellEntry(m, .fail_line, false);
                    }
                } else {
                    // 块（bash/edit）
                    if (in_window and tail_by_id.get(m.id) != null) {
                        const row = tail_by_id.get(m.id).?;
                        const header = self.materializeToolHeader(arena, row.*, kind, &call_idx);
                        self.appendBlockEntry(row.*, kind, header);
                    } else {
                        self.appendShellEntry(m, kind, false);
                    }
                }
                continue;
            }

            if (std.mem.eql(u8, role, "assistant")) {
                // 纯工具调用轮（无正文也无思考）不建条目（与全量路径一致）
                if (m.disp_bytes == 0 and m.has_reasoning == 0) continue;
                if (in_window and tail_by_id.get(m.id) != null) {
                    const row = tail_by_id.get(m.id).?;
                    self.addLoadedAssistantMessage(row.content, row.reasoning, row.reasoning_ms, m.id);
                    self.markLastEntry(.text);
                } else {
                    self.appendShellEntry(m, .text, false);
                }
                continue;
            }

            // 系统通知（工作目录切换/回退等）
            if (std.mem.eql(u8, role, "system")) {
                if (m.disp_bytes == 0) continue;
                if (in_window and tail_by_id.get(m.id) != null) {
                    const row = tail_by_id.get(m.id).?;
                    self.addSystemNotice(row.content);
                    self.markLastEntry(.text);
                } else {
                    self.appendShellEntry(m, .text, false);
                }
                continue;
            }

            // user 及其他角色
            if (m.disp_bytes == 0) continue;
            if (in_window and tail_by_id.get(m.id) != null) {
                const row = tail_by_id.get(m.id).?;
                self.addUserMessageDb(row.content, m.id);
                self.markLastEntry(.text);
            } else {
                self.appendShellEntry(m, .text, std.mem.eql(u8, role, "user"));
            }
        }
        // 加载完毕：显示条目数已定，收缩数组容量回收增长松弛（实测 15.8k 行会话
        // 可省 ~1MB：capacity 21074 → len 14223）。流式追加路径不受影响。
        if (self.messages.capacity > self.messages.items.len) {
            self.messages.shrinkAndFree(self.allocator, self.messages.items.len);
        }
        if (self.history.capacity > self.history.items.len) {
            self.history.shrinkAndFree(self.allocator, self.history.items.len);
        }
        self.follow_tail = true;
    }

    /// 把一条 DB 行物化为显示条目追加到数组尾（窗口回拉用）。
    /// 与 buildDisplayFromMeta 的 in_window 分支同语义（工具行/助手/用户/摘要）。
    fn materializeRowAt(self: *AppState, row: db_mod.MessageRow, index: usize) void {
        _ = index;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();

        if (std.mem.eql(u8, row.role, "summary")) {
            // 回拉到压缩摘要行：重建黄色标题（"▣ 上下文已压缩…"）+ 摘要正文。
            // 标题的"已摘要 N 条"按 tail_start_id 前条数查库（尾部加载时同语义）。
            var notice_buf: [256]u8 = undefined;
            var tokens_before: i64 = 0;
            var summarized: usize = 0;
            if (self.db) |*db| {
                if (db.findCompactionBySummary(arena, self.session_id, row.id) catch null) |cp| {
                    tokens_before = cp.tokens_before;
                    const n = db.countMessagesBefore(arena, self.session_id, cp.tail_start_id) catch 0;
                    summarized = @intCast(@max(n, 0));
                }
            }
            const header = formatCompactionNotice(
                &notice_buf,
                summarized,
                row.content.len,
                @intCast(@max(tokens_before, 0)),
            );
            self.addMessage(header, .{ .fg = busy_accent });
            self.addLoadedAssistantMessage(checkpointBody(row.content), row.reasoning, row.reasoning_ms, row.id);
            self.markLastEntry(.text);
            return;
        }
        if (std.mem.eql(u8, row.role, "tool")) {
            const kind = entryKindForToolRow(row);
            if (kind == .call_line) {
                const header = self.materializeToolHeader(arena, row, .call_line, null);
                self.appendCallLineEntry(row, header, header);
            } else {
                const header = self.materializeToolHeader(arena, row, kind, null);
                self.appendBlockEntry(row, kind, header);
            }
            return;
        }
        if (std.mem.eql(u8, row.role, "assistant")) {
            if (row.content.len == 0 and row.reasoning.len == 0) return;
            self.addLoadedAssistantMessage(row.content, row.reasoning, row.reasoning_ms, row.id);
            self.markLastEntry(.text);
            return;
        }
        // user 及其他角色
        if (row.content.len == 0) return;
        self.addUserMessageDb(row.content, row.id);
        self.markLastEntry(.text);
    }

    /// 给最后一条显示条目标记类型（物化路径用；无条目时忽略）
    fn markLastEntry(self: *AppState, kind: EntryKind) void {
        if (self.messages.items.len == 0) return;
        self.messages.items[self.messages.items.len - 1].entry_kind = kind;
    }

    /// 追加一个壳条目（未物化；行高由元数据估算，滚入视口时 reloadMessage 物化）
    fn appendShellEntry(self: *AppState, m: db_mod.DisplayMetaRow, kind: EntryKind, user: bool) void {
        const style: Style = if (user)
            .{ .fg = .green }
        else if (kind == .call_line)
            tool_call_style
        else if (kind == .fail_line)
            .{ .fg = .red }
        else
            .{ .fg = .white };
        self.messages.append(self.allocator, .{
            .content = "",
            .style = style,
            .user = user,
            .db_id = m.id,
            .content_loaded = false,
            .entry_kind = kind,
            .is_shell = true,
            .shell_bytes = @intCast(@max(m.disp_bytes, 0)),
            .shell_lines = @intCast(@max(m.disp_lines, 0)),
            .shell_thought = m.has_reasoning != 0,
            .reasoning_ms = m.reasoning_ms,
        }) catch {};
    }

    /// 物化工具行的标题：优先用尾部批次的参数索引，回退到库内反查（压缩区分界等）。
    /// call_idx 为 null 时直接走库内反查（reloadMessage 的单条物化路径）。
    fn materializeToolHeader(
        self: *AppState,
        arena: Allocator,
        row: db_mod.MessageRow,
        kind: EntryKind,
        call_idx: ?*std.StringHashMapUnmanaged(ToolCallArgs),
    ) []const u8 {
        var name: []const u8 = row.tool_name;
        var args: []const u8 = "";
        if (call_idx) |idx| {
            if (idx.get(row.tool_call_id)) |ci| {
                args = ci.arguments;
                if (name.len == 0) name = ci.name;
            } else {
                args = self.lookupToolArgs(arena, row);
            }
        } else {
            args = self.lookupToolArgs(arena, row);
        }
        if (name.len == 0) name = "tool";
        if (kind == .call_line) return formatToolCallLine(arena, name, args);
        return toolHeaderText(arena, name, args) orelse name;
    }

    /// 库内反查工具调用的参数（懒加载物化块/调用行时生成标题用）；失败返回空串
    fn lookupToolArgs(self: *AppState, arena: Allocator, row: db_mod.MessageRow) []const u8 {
        const db = if (self.db) |*d| d else return "";
        const prev = (db.findPrevAssistantToolCalls(arena, self.session_id, row.id) catch null) orelse return "";
        const calls = parseToolCalls(arena, prev.tool_calls) orelse return "";
        for (calls) |c| {
            if (std.mem.eql(u8, c.id, row.tool_call_id)) return c.arguments;
        }
        return "";
    }

    /// 物化一条块工具条目（bash/edit）：标题 + 截断正文
    fn appendBlockEntry(self: *AppState, row: db_mod.MessageRow, kind: EntryKind, header: []const u8) void {
        const tb_kind: ToolBlockKind = if (kind == .diff_block) .diff else .shell;
        const raw = toolDisplayBody(row.content, row.tool_display, row.is_error != 0);
        const max_lines: usize = if (tb_kind == .diff) 40 else 20;
        const capped = capBlockBody(self.allocator, raw, max_lines) catch null;
        defer if (capped) |c| self.allocator.free(c);
        const body: []const u8 = if (capped) |c| c else raw;
        const joined = std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ header, body }) catch return;
        const header_owned = self.allocator.dupe(u8, header) catch null;
        self.messages.append(self.allocator, .{
            .content = joined,
            .style = .{ .fg = .white },
            .tool_block = tb_kind,
            .tool_error = row.is_error != 0,
            .db_id = row.id,
            .tool_header = if (header_owned) |h| h else "",
            .entry_kind = kind,
        }) catch {
            self.allocator.free(joined);
            if (header_owned) |h| self.allocator.free(h);
        };
    }

    /// 物化一条非块工具调用行（成功带结果摘要后缀）；错误时另补一条红色失败行
    fn appendCallLineEntry(self: *AppState, row: db_mod.MessageRow, header: []const u8, header_keep: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        if (row.is_error == 0) {
            const summary = toolResultSummary(a, row.content, false) catch "";
            const content = if (summary.len > 0)
                (std.fmt.allocPrint(self.allocator, "{s} ({s})", .{ header, summary }) catch return)
            else
                (self.allocator.dupe(u8, header) catch return);
            const header_owned = self.allocator.dupe(u8, header_keep) catch null;
            self.messages.append(self.allocator, .{
                .content = content,
                .style = tool_call_style,
                .db_id = row.id,
                .tool_header = if (header_owned) |h| h else "",
                .entry_kind = .call_line,
            }) catch {
                self.allocator.free(content);
                if (header_owned) |h| self.allocator.free(h);
            };
            return;
        }
        // 失败：调用行（不带摘要）+ 红色失败行
        const content = self.allocator.dupe(u8, header) catch return;
        const header_owned = self.allocator.dupe(u8, header_keep) catch null;
        self.messages.append(self.allocator, .{
            .content = content,
            .style = tool_call_style,
            .db_id = row.id,
            .tool_header = if (header_owned) |h| h else "",
            .entry_kind = .call_line,
        }) catch {
            self.allocator.free(content);
            if (header_owned) |h| self.allocator.free(h);
            return;
        };
        const summary = toolResultSummary(a, row.content, true) catch "";
        var buf: [320]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "↳ 失败{s}{s}", .{
            if (summary.len > 0) " · " else "",
            summary,
        }) catch "↳ 失败";
        const fail_content = self.allocator.dupe(u8, line) catch return;
        self.messages.append(self.allocator, .{
            .content = fail_content,
            .style = .{ .fg = .red },
            .db_id = row.id,
            .entry_kind = .fail_line,
        }) catch self.allocator.free(fail_content);
    }

    /// 仅重建内存历史（不动显示）：工具循环中途压缩后让主线程与 DB 对齐
    fn rebuildHistoryFromDb(self: *AppState) void {
        const db = if (self.db) |*d| d else return;
        // 同上：大结果集走临时 arena，处理完即释放
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const rows = db.loadMessagesWith(scratch.allocator(), self.session_id) catch return;
        const checkpoint = db.latestCompaction(self.session_id) catch null;
        const compactions = db.listCompactions(scratch.allocator(), self.session_id) catch &.{};
        self.clearHistory();
        self.last_seen_msg_id = 0;
        self.last_compaction_id = if (checkpoint) |c| c.id else 0;
        self.applyLoadedMessagesWithCheckpoint(rows, checkpoint, compactions, false, true);
        // apply 末尾会 seedUsageFromDb（那是为“会话加载”设计的：从库里最后一次真实
        // usage 播种显示）。但**压缩后的重建不能保留它**：库里最后一条 usage 属于
        // 压缩前那一轮，种回去会表现为“压完显示不刷新”（且锚点复活 → 触发决策误判）。
        // 重建完成即清账，让显示回到估算/下次响应回填：
        self.last_usage = .{};
        self.context_usage = .{};
        self.usage_anchor_len = null;
        self.usage_anchor_tokens = 0;
        self.usage_anchor_key = 0;
    }

    /// 把压缩摘要作为历史中的 checkpoint 伪消息（user 角色，内容固定利于缓存稳定）
    fn appendCheckpointHistory(self: *AppState, summary: []const u8) void {
        const wrapper = wrapCheckpoint(self.allocator, summary) catch return;
        defer self.allocator.free(wrapper);
        self.appendHistoryMessage(.{ .role = "user", .content = wrapper });
    }

    /// 切换到指定会话（生成中禁止，避免历史/显示被并发修改）
    fn loadSessionById(self: *AppState, session_id: i64) void {
        if (self.streamStatus() != .idle) return;
        self.loadSessionContent(session_id);
    }

    /// 新建会话（生成中禁止）
    fn newSession(self: *AppState) void {
        if (self.streamStatus() != .idle) return;
        const db = if (self.db) |*d| d else return;
        self.clearHistory();
        self.clearDisplay();
        // 切会话丢弃排队消息：有则提示（避免“看起来已发送”的误解）
        const dropped_n = self.pendingSendsCount();
        if (dropped_n > 0) {
            var db_tb: [64]u8 = undefined;
            self.setToast(std.fmt.bufPrint(&db_tb, "已丢弃 {d} 条未发送的排队消息", .{dropped_n}) catch "已丢弃未发送的排队消息");
        }
        self.clearPendingSends();
        self.last_seen_msg_id = 0;
        // 新会话无 compaction：复位 checkpoint 游标（否则首轮结束后，worker 落库
        // 引起 data_version 变化 → 外部轮询把"cp_id=0 ≠ 旧会话 id"误判为外部压缩，
        // 整会话重载并弹错提示）。窗口化游标一并复位，避免沿用旧会话的裁剪偏移。
        self.last_compaction_id = 0;
        self.trimmed_above = 0;
        self.tail_has_more = false;
        const sid = db.createSession("") catch {
            self.addMessage("新建会话失败", .{ .fg = .red });
            return;
        };
        self.session_id = sid;
        // 政策A：DB 不记录 system 行（提示词属于程序；加载/重建时统一前置当前值）
        self.appendHistory("system", system_prompt);
        // 新会话：无 usage 数据 → 上下文占用归零（对话后由服务端真实值替换）
        self.seedUsageFromDb();
    }

    fn handleInput(self: *AppState, input: []const u8) void {
        if (input.len == 0) return;

        // 仅当首词是已知指令时才按指令处理，否则一律发给 AI
        if (isCommandInput(input)) {
            self.handleCommand(input[1..]);
        } else {
            self.askAI(input);
        }
    }

    fn handleCommand(self: *AppState, command: []const u8) void {
        const name = firstToken(command);
        if (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "?") or std.mem.eql(u8, name, "h")) {
            self.menu_parent = null;
            self.help_select_index = 0;
            self.mode = .help_select;
        } else if (std.mem.eql(u8, name, "models")) {
            self.menu_parent = null;
            self.model_select_index = 0;
            self.mode = .model_select;
        } else if (std.mem.eql(u8, name, "sessions")) {
            self.openSessionSelect(null);
        } else if (std.mem.eql(u8, name, "compact")) {
            const rest = std.mem.trim(u8, command[name.len..], " \t");
            const keep = std.fmt.parseInt(usize, rest, 10) catch 0;
            self.runCompactCommand(keep);
        } else if (std.mem.eql(u8, name, "thinking")) {
            const rest = std.mem.trim(u8, command[name.len..], " \t");
            if (rest.len == 0) {
                self.openThinkingSelect(null);
            } else if (isThinkingLevel(rest)) {
                self.applyThinking(rest, true);
            } else {
                self.addMessage("思考强度可选: off / low / high / max", .{ .fg = .red });
            }
        } else if (std.mem.eql(u8, name, "settings")) {
            self.openSettings(null);
        } else if (std.mem.eql(u8, name, "cwd")) {
            const rest = std.mem.trim(u8, command[name.len..], " \t");
            if (rest.len == 0) {
                // 无参：打开编辑对话框（预填当前路径；独立输入框，不动主输入框草稿）
                self.startCwdEdit(null);
            } else if (self.setWorkDir(rest)) |err_msg| {
                var buf: [512]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "切换工作目录失败: {s}", .{err_msg}) catch "切换工作目录失败";
                self.addMessage(msg, .{ .fg = .red });
            } else {
                // 成功：系统通知（明文进历史；空闲时立即落库+显示，生成中排队注入）
                var buf: [512]u8 = undefined;
                const notice = std.fmt.bufPrint(&buf, "[工作目录已切换到: {s}]", .{self.effectiveWorkDir()}) catch "[工作目录已切换]";
                self.emitSystemNotice(notice);
                self.setToast("工作目录已切换");
            }
        } else if (std.mem.eql(u8, name, "exit")) {
            self.running = false;
        } else if (name.len > 0) {
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "未知指令: /{s} (输入 /help 查看帮助)", .{name}) catch return;
            self.addMessage(msg, .{ .fg = .red });
        }
    }

    /// 关闭当前菜单：有父菜单则返回上一级，否则回到主界面
    fn closeMenu(self: *AppState) void {
        if (self.menu_parent) |p| {
            self.mode = p;
            self.menu_parent = null;
        } else {
            self.mode = .normal;
        }
    }

    /// 手动压缩：先按默认保留窗口选区间，没命中再按历史字节逐级缩小
    /// （纯计算，不发请求；返回选定的保留 token 数）
    fn chooseCompactionKeep(self: *AppState, keep_override: usize) ?usize {
        const cr = self.currentCountsReasoning();
        if (keep_override > 0) {
            return if (selectCompactionRange(self.history.items, keep_override * 4, cr) != null) keep_override else null;
        }
        if (self.keep_recent_tokens > 0 and
            selectCompactionRange(self.history.items, self.keep_recent_tokens * 4, cr) != null)
        {
            return self.keep_recent_tokens;
        }
        const hist_bytes = historyRequestBytesSlice(self.history.items, cr);
        const fractions = [_]usize{ 2, 4, 8, 16, 32 };
        for (fractions) |f| {
            const k = hist_bytes / f / 4;
            if (k == 0) break;
            if (selectCompactionRange(self.history.items, k * 4, cr) != null) return k;
        }
        return null;
    }

    fn runCompactionAdaptive(self: *AppState) CompactionOutcome {
        const keep = self.chooseCompactionKeep(0) orelse return CompactionOutcome{};
        return self.runCompaction(keep);
    }

    /// 手动压缩当前会话（TUI `/compact [保留token]` 与帮助菜单共用）：异步 + 摘要流式
    fn runCompactCommand(self: *AppState, keep_tokens: usize) void {
        self.startCompaction(keep_tokens);
    }

    /// 当前思考强度：CLI 一次性覆盖 > 每模型记忆 > 全局默认（按能力表解析到该模型
    /// 支持的最高档位——全局值不被支持时显示与发送保持一致，不再"继承"不可用档）。
    /// explicit = 用户显式设置过（发送时不钳制，尊重用户选择）
    fn currentThinkingEx(self: *AppState) ThinkingChoice {
        if (self.thinking_override.len > 0) return .{ .level = self.thinking_override, .explicit = true };
        const model = self.currentModel();
        const pid = providerTableId(self.currentProvider());
        const per = self.config.thinkingFor(pid, model);
        if (per.len > 0) return .{ .level = per, .explicit = true };
        return .{ .level = resolveDefaultThinking(&self.config, pid, model, self.config.thinking), .explicit = false };
    }

    /// 应用思考强度（写每模型记忆；persist=true 时写入 config.json）。
    /// 右上角弹一个 2 秒的悬浮通知；档位不在能力表时附加提示。
    fn applyThinking(self: *AppState, value: []const u8, persist: bool) void {
        const model = self.currentModel();
        const pid = providerTableId(self.currentProvider());
        if (model.len > 0) {
            self.config.setThinkingFor(self.allocator, pid, model, value);
        } else {
            self.config.setThinking(self.allocator, value);
        }
        if (persist) self.config.save(self.io, self.allocator);
        var buf: [96]u8 = undefined;
        const label = if (value.len == 0) "未设置" else value;
        const info = thinkingInfoFor(&self.config, pid, model);
        var miss = false;
        if (info.known and value.len > 0) {
            miss = true;
            for (info.levels) |lv| {
                if (std.mem.eql(u8, lv, value)) {
                    miss = false;
                    break;
                }
            }
        }
        if (miss) {
            if (std.fmt.bufPrint(&buf, "思考强度: {s}（能力表中无此档位，可能报错）", .{label})) |msg| {
                self.setToast(msg);
            } else |_| {}
        } else {
            if (std.fmt.bufPrint(&buf, "思考强度: {s}", .{label})) |msg| {
                self.setToast(msg);
            } else |_| {}
        }
    }

    /// 打开思考强度选单（parent 非空时 Esc 返回该菜单）
    fn openThinkingSelect(self: *AppState, parent: ?Mode) void {
        const pid = providerTableId(self.currentProvider());
        const info = thinkingInfoFor(&self.config, pid, self.currentModel());
        const cur = self.currentThinkingEx().level;
        self.thinking_select_index = 0;
        for (info.levels, 0..) |lv, i| {
            if (std.mem.eql(u8, lv, cur)) {
                self.thinking_select_index = i;
                break;
            }
        }
        self.menu_parent = parent;
        self.mode = .thinking_select;
    }

    fn handleThinkingSelectKey(self: *AppState, key: tui.KeyEvent) void {
        const pid = providerTableId(self.currentProvider());
        const levels = thinkingInfoFor(&self.config, pid, self.currentModel()).levels;
        const total = levels.len;
        switch (key.code) {
            .up => {
                self.thinking_select_index = if (self.thinking_select_index == 0) total - 1 else self.thinking_select_index - 1;
            },
            .down => {
                self.thinking_select_index = if (self.thinking_select_index + 1 >= total) 0 else self.thinking_select_index + 1;
            },
            .enter => {
                if (self.thinking_select_index < total) {
                    self.applyThinking(levels[self.thinking_select_index], true);
                }
                self.mode = .normal;
                self.menu_parent = null;
            },
            .esc => self.closeMenu(),
            else => {},
        }
    }

    fn isCompacting(self: *AppState) bool {
        return self.compact_status.load(.acquire) == 1;
    }

    fn openSettings(self: *AppState, parent: ?Mode) void {
        self.settings_edit = false;
        self.settings_index = 0;
        self.settings_scroll = 0;
        self.settingsMove(1); // 跳过组标题，定位到首个可选项
        self.menu_parent = parent;
        self.mode = .settings;
        self.startProxyProbe();
    }

    /// 在可选项之间移动（跳过组标题；wrap）
    fn settingsMove(self: *AppState, dir: i32) void {
        const n = settings_layout.len;
        var i = self.settings_index;
        var guard: usize = 0;
        while (guard < n) : (guard += 1) {
            if (dir < 0) {
                i = if (i == 0) n - 1 else i - 1;
            } else {
                i = if (i + 1 >= n) 0 else i + 1;
            }
            if (settings_layout[i].id != null) {
                self.settings_index = i;
                self.settings_scroll = settingsWindow(i, self.settings_scroll, self.settings_visible_rows).start;
                return;
            }
        }
    }

    fn handleSettingsKey(self: *AppState, key: tui.KeyEvent) void {
        // 数值/文本输入模式：编辑键（Esc 取消；Enter 提交；Ctrl+A 全选）
        if (self.settings_edit) {
            if (isCtrlA(key)) {
                self.settings_sel_anchor = 0;
                self.settings_cursor = self.settings_edit_len;
                return;
            }
            switch (key.code) {
                .esc => {
                    self.settings_edit = false;
                    self.settings_sel_anchor = null;
                },
                .enter => self.commitSettingsEdit(),
                .backspace => {
                    if (self.settingsSelRange()) |r| {
                        self.settingsEditDeleteRange(r[0], r[1]);
                    } else if (self.settings_cursor > 0) {
                        self.settingsEditDeleteRange(self.settings_cursor - 1, self.settings_cursor);
                    }
                    self.settings_sel_anchor = null;
                },
                .delete => {
                    if (self.settingsSelRange()) |r| {
                        self.settingsEditDeleteRange(r[0], r[1]);
                    } else if (self.settings_cursor < self.settings_edit_len) {
                        self.settingsEditDeleteRange(self.settings_cursor, self.settings_cursor + 1);
                    }
                    self.settings_sel_anchor = null;
                },
                .left => self.settingsEditMove(-1),
                .right => self.settingsEditMove(1),
                .home => {
                    self.settings_cursor = 0;
                    self.settings_sel_anchor = null;
                },
                .end => {
                    self.settings_cursor = self.settings_edit_len;
                    self.settings_sel_anchor = null;
                },
                .char => |c| {
                    const id = if (settings_layout[self.settings_index].id) |x| x else .restore_defaults;
                    if (settingsCharAllowed(id, c)) {
                        const b = [_]u8{@intCast(c)};
                        _ = self.settingsEditInsert(&b);
                    }
                },
                else => {},
            }
            return;
        }
        switch (key.code) {
            .up => self.settingsMove(-1),
            .down => self.settingsMove(1),
            .enter => {
                if (settings_layout[self.settings_index].id) |id| {
                    if (id == .restore_defaults) {
                        // 恢复默认：两关确认（参考压缩确认框）
                        self.confirm_stage = 1;
                        self.confirm_yes = false;
                        self.mode = .settings_reset_confirm;
                    } else if (isNumericSetting(id) or isTextSetting(id)) {
                        // 数字/文本行：Enter 进入键盘输入（←→ 仍走预设档位）
                        self.settings_edit = true;
                        self.settings_edit_len = 0;
                        self.settings_sel_anchor = null;
                        // 文本行：预填当前值（光标在末尾），不提供全选——编辑基于现有内容
                        if (isTextSetting(id)) {
                            const cur = self.config.proxy_url;
                            const n = @min(cur.len, self.settings_edit_buf.len);
                            @memcpy(self.settings_edit_buf[0..n], cur[0..n]);
                            self.settings_edit_len = n;
                        } else if (isNumericSetting(id)) {
                            // 数字行同样预填当前值（配合 Ctrl+A 可整体替换）
                            const v: u64 = switch (id) {
                                .max_output_tokens => self.config.max_output_tokens,
                                .auto_compact_pct => self.config.auto_compact_pct,
                                .keep_recent_tokens => self.config.keep_recent_tokens,
                                else => 0,
                            };
                            const txt = std.fmt.bufPrint(&self.settings_edit_buf, "{d}", .{v}) catch "";
                            self.settings_edit_len = txt.len;
                        }
                        self.settings_cursor = self.settings_edit_len;
                        self.settings_sel_anchor = null;
                    } else {
                        self.cycleSetting(id);
                    }
                }
            },
            .left, .right => {
                if (settings_layout[self.settings_index].id) |id| self.cycleSetting(id);
            },
            .esc => self.closeMenu(),
            else => {},
        }
    }

    /// 设置页编辑态选区（null = 无）
    fn settingsSelRange(self: *AppState) ?[2]usize {
        const a = self.settings_sel_anchor orelse return null;
        const c = self.settings_cursor;
        if (a == c) return null;
        return .{ @min(a, c), @max(a, c) };
    }

    fn settingsEditDeleteRange(self: *AppState, lo: usize, hi: usize) void {
        const n = self.settings_edit_len;
        if (lo >= hi or hi > n) return;
        std.mem.copyForwards(u8, self.settings_edit_buf[lo .. n - (hi - lo)], self.settings_edit_buf[hi..n]);
        self.settings_edit_len = n - (hi - lo);
        self.settings_cursor = lo;
    }

    /// 在光标处插入（替换选区；96 字节上限截断，返回实际插入字节数）
    fn settingsEditInsert(self: *AppState, text: []const u8) usize {
        if (self.settingsSelRange()) |r| self.settingsEditDeleteRange(r[0], r[1]);
        const room = self.settings_edit_buf.len - self.settings_edit_len;
        const take = @min(room, text.len);
        if (take > 0) {
            const tail = self.settings_edit_buf[self.settings_cursor..self.settings_edit_len];
            std.mem.copyBackwards(u8, self.settings_edit_buf[self.settings_cursor + take .. self.settings_edit_len + take], tail);
            @memcpy(self.settings_edit_buf[self.settings_cursor .. self.settings_cursor + take], text[0..take]);
            self.settings_edit_len += take;
            self.settings_cursor += take;
        }
        self.settings_sel_anchor = null;
        return take;
    }

    /// 光标左/右移（有选区先折叠到边缘）
    fn settingsEditMove(self: *AppState, delta: i32) void {
        if (self.settingsSelRange()) |r| {
            self.settings_cursor = if (delta < 0) r[0] else r[1];
            self.settings_sel_anchor = null;
            return;
        }
        if (delta < 0) {
            if (self.settings_cursor > 0) self.settings_cursor -= 1;
        } else if (self.settings_cursor < self.settings_edit_len) {
            self.settings_cursor += 1;
        }
    }

    /// 提交设置页数值输入（空/非法 → 取消不改；越界按各字段规则钳制）
    fn commitSettingsEdit(self: *AppState) void {
        defer {
            self.settings_edit = false;
            self.settings_sel_anchor = null;
        }
        const id = settings_layout[self.settings_index].id orelse return;
        const raw = self.settings_edit_buf[0..self.settings_edit_len];
        // 文本行（代理地址）：不进数值解析
        if (id == .proxy_url) {
            if (raw.len > 0) {
                const normalized = proxy.normalizeCustom(self.allocator, raw) orelse {
                    self.setToast("代理地址无效（示例：127.0.0.1:7890）");
                    return;
                };
                self.allocator.free(normalized);
            }
            self.config.setProxyUrl(self.allocator, raw);
            self.rebuildProxyEnv();
            self.config.save(self.io, self.allocator);
            self.startProxyProbe();
            return;
        }
        const v = parseSettingNumber(raw) orelse return;
        switch (id) {
            .max_output_tokens => self.config.max_output_tokens = @intCast(@min(v, 4_000_000)),
            .auto_compact_pct => {
                self.config.auto_compact_pct = @min(@max(v, 50), 85);
                self.auto_compact_pct = self.config.auto_compact_pct; // 本会话立即生效
            },
            .keep_recent_tokens => {
                self.config.keep_recent_tokens = @intCast(@min(v, 10_000_000));
                self.keep_recent_tokens = self.config.keep_recent_tokens; // 本会话立即生效
            },
            else => return,
        }
        self.config.save(self.io, self.allocator);
    }

    /// 调整当前设置项（开关/预设档位循环）并即时持久化
    fn cycleSetting(self: *AppState, id: SettingId) void {
        const a = self.allocator;
        switch (id) {
            .max_output_tokens => {
                const steps = [_]u32{ 0, 8_000, 16_000, 32_000, 50_000, 131_072, 393_216 };
                self.config.max_output_tokens = nextInSteps(u32, &steps, self.config.max_output_tokens);
            },
            .interleaved_mode => {
                const steps = [_][]const u8{ "", "on", "off" };
                self.config.setInterleavedMode(a, nextInSteps([]const u8, &steps, self.config.interleaved_mode));
            },
            .auto_compact => self.config.auto_compact = !self.config.auto_compact,
            .auto_compact_pct => {
                const steps = [_]u64{ 70, 80, 85 };
                self.config.auto_compact_pct = nextInSteps(u64, &steps, self.config.auto_compact_pct);
                self.auto_compact_pct = self.config.auto_compact_pct; // 本会话立即生效
            },
            .keep_recent_tokens => {
                const steps = [_]usize{ 500, 1_000, 2_000, 4_000, 8_000, 20_000, 50_000, 100_000 };
                self.config.keep_recent_tokens = nextInSteps(usize, &steps, self.config.keep_recent_tokens);
                self.keep_recent_tokens = self.config.keep_recent_tokens; // 本会话立即生效
            },
            .compaction_thinking => {
                const steps = [_][]const u8{ "", "off", "low", "medium", "high", "max" };
                self.config.setCompactionThinking(a, nextInSteps([]const u8, &steps, self.config.compaction_thinking));
            },
            .summary_garbage_check => self.config.summary_garbage_check = !self.config.summary_garbage_check,
            .compaction_retry => self.config.compaction_retry = !self.config.compaction_retry,
            .compaction_strip_thinking => {
                const steps = [_][]const u8{ "always", "retry_only", "never" };
                self.config.setCompactionStripThinking(a, nextInSteps([]const u8, &steps, self.config.compaction_strip_thinking));
            },
            .fold_old_tool_outputs => self.config.fold_old_tool_outputs = !self.config.fold_old_tool_outputs,
            .proxy_url => {},
            .proxy_ai => {
                self.config.proxy_for_ai = !self.config.proxy_for_ai;
                self.rebuildProxyEnv();
            },
            .proxy_allow_tools => {
                self.config.proxy_allow_tools = !self.config.proxy_allow_tools;
                self.rebuildProxyEnv();
            },
            .proxy_allow_insecure => self.config.allow_insecure_cert = !self.config.allow_insecure_cert,
            .restore_defaults => {},
        }
        self.config.save(self.io, self.allocator);
    }

    /// 构造异步压缩计划（历史深拷贝，供 worker 线程独占）
    fn buildCompactionPlan(
        self: *AppState,
        provider: *const config_mod.Provider,
        model: []const u8,
        keep: usize,
    ) !*CompactionPlan {
        const plan = try self.allocator.create(CompactionPlan);
        errdefer self.allocator.destroy(plan);
        const arena_ptr = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena_ptr);
        arena_ptr.* = std.heap.ArenaAllocator.init(self.allocator);
        plan.* = .{
            .app = self,
            .arena = arena_ptr,
            .io = self.io,
            .async = true,
            .session_id = self.session_id,
            .behavior = blk: {
                var b = config_mod.behavior(provider);
                b.max_tokens = resolveMaxOutputTokens(&self.config, provider.preset, model);
                break :blk b;
            },
            .environ_map = self.aiEnviron(),
            .counts_reasoning = countsReasoningFor(provider.preset, model),
            .keep_tokens = keep,
        };
        // 与对话/中途压缩一致：带会话思考档（历史遗留遗漏，2026-10-13 统一）
        {
            const eff = sessionThinkingEffort(self, provider.preset, model);
            plan.behavior.reasoning_effort = plan.arena.allocator().dupe(u8, eff) catch eff;
            plan.behavior.reasoning_off_none = thinkingInfoFor(&self.config, provider.preset, model).off_none;
            plan.behavior.interleaved = if (model_table.lookup(provider.preset, model)) |e| e.interleaved else "";
        }
        // 压缩相关（设置页；默认 = 现行为）
        plan.compaction_effort = plan.arena.allocator().dupe(u8, compactionEffortFor(&self.config, provider.preset, model)) catch "";
        plan.summary_garbage_check = self.config.summary_garbage_check;
        plan.compaction_retry = self.config.compaction_retry;
        plan.compaction_strip_thinking = parseStripThinkingMode(self.config.compaction_strip_thinking);
        errdefer plan.arena.deinit();
        const arena = plan.arena.allocator();
        // worker 自建连接时用实际打开的库路径（测试/CLI 可能不是默认路径）
        const db_path: []const u8 = if (self.db) |*d| d.path else self.db_path;
        plan.db_path = try arena.dupeSentinel(u8, db_path, 0);
        plan.endpoint = try arena.dupe(u8, provider.endpoint);
        plan.api_key = try arena.dupe(u8, self.resolvedApiKey(provider));
        plan.model = try arena.dupe(u8, model);
        plan.provider_name = try arena.dupe(u8, provider.name);
        plan.history = try arena.alloc(ai.Message, self.history.items.len);
        for (self.history.items, 0..) |m, i| {
            plan.history[i] = try cloneMessage(arena, m);
        }
        return plan;
    }

    /// 启动异步压缩：预选区间（纯计算）→ 快照历史 → worker 流式产出摘要
    fn startCompaction(self: *AppState, keep_override: usize) void {
        // 生成中：排队到下一个工具轮间隙（与自动压缩同位置同函数执行）
        if (self.isStreaming()) {
            // 间隙里的一次性压缩正在流式执行：不入队（那次就是最新的），
            // 如实告知而非谎称"已排队"（否则用户会以为请求排上了）
            if (self.compact_live_running.load(.acquire) or self.isCompacting()) {
                self.setToast("压缩正在进行中");
                return;
            }
            // 已有排队请求：不重复入队（避免连压两次），但 /compact N 的
            // 最新保留窗口生效（用户最近一次敲的指令优先）
            if (self.compact_queued.load(.acquire)) {
                if (keep_override > 0) self.compact_queued_keep.store(keep_override, .release);
                self.setToast("压缩已排队，将在下一个工具轮执行");
                return;
            }
            self.compact_queued_keep.store(keep_override, .release);
            self.compact_queued.store(true, .release);
            self.setToast("压缩已排队，将在下一个工具轮执行");
            return;
        }
        if (self.isCompacting()) {
            self.addMessage("压缩已在进行中", .{ .fg = .dark_gray });
            return;
        }
        const provider = self.currentProvider() orelse {
            self.addMessage("无可用提供商", .{ .fg = .red });
            return;
        };
        const model = self.currentModel();
        if (model.len == 0) {
            self.addMessage("未选择模型", .{ .fg = .red });
            return;
        }
        if (self.db == null) {
            self.addMessage("数据库不可用", .{ .fg = .red });
            return;
        }
        const keep = self.chooseCompactionKeep(keep_override) orelse {
            // 区分两种"不需要压缩"：刚压过（已有 checkpoint） vs 内容本来就少
            const has_checkpoint = self.last_compaction_id != 0;
            if (has_checkpoint) {
                self.addMessage("上次压缩后暂无新增内容，无需压缩", .{ .fg = .dark_gray });
            } else {
                self.addMessage("内容较少，无需压缩", .{ .fg = .dark_gray });
            }
            return;
        };
        const plan = self.buildCompactionPlan(provider, model, keep) catch {
            self.addMessage("内存分配失败", .{ .fg = .red });
            return;
        };

        self.compact_cancel.store(false, .release);
        self.resetCompactStreamState();
        self.compact_plan = plan;
        self.compact_status.store(1, .release);
        self.compact_thread = std.Thread.spawn(.{}, compactionWorker, .{plan}) catch {
            self.compact_status.store(0, .release);
            self.compact_plan = null;
            plan.deinit();
            self.addMessage("创建压缩线程失败", .{ .fg = .red });
            return;
        };
    }

    /// 重置压缩流式显示状态（新压缩开始前调用）
    fn resetCompactStreamState(self: *AppState) void {
        self.compact_mutex.lockUncancelable(self.io);
        self.compact_buf.clearRetainingCapacity();
        self.compact_consume_pos = 0;
        self.compact_reasoning_buf.clearRetainingCapacity();
        self.compact_consume_reasoning_pos = 0;
        self.compact_live_failed = false;
        self.compact_live_aborted = false;
        self.compact_mutex.unlock(self.io);
        self.compact_head_idx = null;
        self.compact_msg_idx = null;
    }

    /// 把缓冲里尚未消费的摘要增量补进显示（收尾前调用；避免最后一段被截）
    fn drainCompactBuffersInline(self: *AppState) void {
        while (true) {
            var delta: ?[]u8 = null;
            var reasoning: ?[]u8 = null;
            self.compact_mutex.lockUncancelable(self.io);
            if (self.compact_buf.items.len > self.compact_consume_pos) {
                const slice = self.compact_buf.items[self.compact_consume_pos..];
                if (self.allocator.dupe(u8, slice)) |copy| {
                    delta = copy;
                    self.compact_consume_pos = self.compact_buf.items.len;
                } else |_| {}
            }
            if (self.compact_reasoning_buf.items.len > self.compact_consume_reasoning_pos) {
                const slice = self.compact_reasoning_buf.items[self.compact_consume_reasoning_pos..];
                if (self.allocator.dupe(u8, slice)) |copy| {
                    reasoning = copy;
                    self.compact_consume_reasoning_pos = self.compact_reasoning_buf.items.len;
                } else |_| {}
            }
            self.compact_mutex.unlock(self.io);
            if (delta == null and reasoning == null) return;
            if (reasoning) |r| {
                self.appendCompactReasoning(r);
                self.allocator.free(r);
            }
            if (delta) |d| {
                self.appendCompactChunk(d);
                self.allocator.free(d);
            }
        }
    }

    /// 主循环泵：消费摘要增量（手动 /compact 与工具循环中途压缩共用）+ 结束收尾
    fn pumpCompaction(self: *AppState) void {
        const async_status = self.compact_status.load(.acquire);
        if (async_status == 0 and
            !self.compact_live_running.load(.acquire) and
            !self.compact_live_pending.load(.acquire)) return;
        // 压缩重试握手：丢弃失败尝试的气泡与缓冲，并回 ack（worker 等它后再重发）
        const retry_gen = self.compact_retry_gen.load(.acquire);
        if (retry_gen != self.compact_retry_ack.load(.acquire)) {
            self.removeCompactDisplay();
            self.compact_mutex.lockUncancelable(self.io);
            self.compact_buf.clearRetainingCapacity();
            self.compact_consume_pos = 0;
            self.compact_reasoning_buf.clearRetainingCapacity();
            self.compact_consume_reasoning_pos = 0;
            self.compact_mutex.unlock(self.io);
            self.compact_retry_ack.store(retry_gen, .release);
        }
        var delta: ?[]u8 = null;
        var reasoning: ?[]u8 = null;
        self.compact_mutex.lockUncancelable(self.io);
        if (self.compact_buf.items.len > self.compact_consume_pos) {
            const slice = self.compact_buf.items[self.compact_consume_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                delta = copy;
                self.compact_consume_pos = self.compact_buf.items.len;
            } else |_| {}
        }
        if (self.compact_reasoning_buf.items.len > self.compact_consume_reasoning_pos) {
            const slice = self.compact_reasoning_buf.items[self.compact_consume_reasoning_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                reasoning = copy;
                self.compact_consume_reasoning_pos = self.compact_reasoning_buf.items.len;
            } else |_| {}
        }
        self.compact_mutex.unlock(self.io);
        if (reasoning) |r| {
            self.appendCompactReasoning(r);
            self.allocator.free(r);
        }
        if (delta) |d| {
            self.appendCompactChunk(d);
            self.allocator.free(d);
        }
        if (self.compact_status.load(.acquire) == 2) {
            self.finalizeCompaction();
            // 压缩期间排队的消息：压缩收尾后作为新回合发出
            self.flushPendingSends();
        }
        // 工具循环中途压缩：worker 已结束 → 收尾显示（与手动压缩的收尾对齐）
        if (self.compact_live_pending.load(.acquire)) self.finishMidCompactDisplay();
    }

    /// 移除压缩显示气泡（标题 + 正文；本轮被取消时不留痕迹）
    fn removeCompactDisplay(self: *AppState) void {
        // 先移除正文（下标更大），再移除标题——否则移除后下标会偏移
        if (self.compact_msg_idx) |idx| {
            if (idx < self.messages.items.len) {
                const msg = self.messages.orderedRemove(idx);
                self.freeDisplayMessage(msg);
            }
        }
        if (self.compact_head_idx) |idx| {
            if (idx < self.messages.items.len) {
                const msg = self.messages.orderedRemove(idx);
                self.freeDisplayMessage(msg);
            }
        }
        self.compact_msg_idx = null;
        self.compact_head_idx = null;
    }

    /// 中途压缩流结束：消费剩余增量、折叠思考、替换标题为结果、状态复位
    fn finishMidCompactDisplay(self: *AppState) void {
        // 先补上最后一段增量（worker 可能在末尾写入后立刻置 pending）
        self.drainCompactBuffersInline();

        var failed = false;
        var aborted = false;
        var tokens_before: usize = 0;
        var summarized: usize = 0;
        self.compact_mutex.lockUncancelable(self.io);
        failed = self.compact_live_failed;
        aborted = self.compact_live_aborted;
        tokens_before = self.compact_live_tokens_before;
        summarized = self.compact_live_summarized;
        self.compact_buf.clearRetainingCapacity();
        self.compact_consume_pos = 0;
        self.compact_reasoning_buf.clearRetainingCapacity();
        self.compact_consume_reasoning_pos = 0;
        self.compact_live_failed = false;
        self.compact_live_aborted = false;
        self.compact_mutex.unlock(self.io);

        if (aborted) {
            // 用户取消了整轮生成：压缩气泡一并移除（不展示失败提示）
            self.removeCompactDisplay();
            self.compact_live_running.store(false, .release);
            self.compact_live_pending.store(false, .release);
            return;
        }

        if (self.compact_msg_idx) |idx| {
            if (idx < self.messages.items.len) {
                setThoughtExpanded(self, idx, false, false);
                if (failed and
                    self.messages.items[idx].content.len == 0 and
                    self.messages.items[idx].reasoning == null)
                {
                    // 失败且无任何产出：移除空消息，只留一行失败提示
                    const msg = self.messages.orderedRemove(idx);
                    self.freeDisplayMessage(msg);
                    self.compact_msg_idx = null;
                }
            }
        }
        // 压缩被拒且已止损中断（自动路径连续两次失败）：气泡文案区别于"本轮继续"
        const compaction_aborted = if (self.stream_error) |e| e == error.CompactionRejected else false;
        if (self.compact_head_idx) |idx| {
            if (failed) {
                self.replaceDisplayMessage(idx, if (compaction_aborted) "▣ 压缩失败（已停止本回合）" else "▣ 压缩失败（本轮继续）", .{ .fg = .red });
            } else {
                const len = if (self.compact_msg_idx) |mi|
                    (if (mi < self.messages.items.len) self.messages.items[mi].content.len else 0)
                else
                    0;
                var buf: [256]u8 = undefined;
                const text = formatCompactionNotice(&buf, summarized, len, tokens_before);
                self.replaceDisplayMessage(idx, text, .{ .fg = busy_accent });
            }
        } else if (failed) {
            // 失败发生在任何输出之前（无气泡）：单独一行提示
            self.addMessage(if (compaction_aborted) "▣ 压缩失败（已停止本回合）" else "▣ 压缩失败（本轮继续）", .{ .fg = .red });
        }
        self.compact_head_idx = null;
        self.compact_msg_idx = null;
        self.compact_live_running.store(false, .release);
        self.compact_live_pending.store(false, .release);
    }

    /// 确保压缩标题与摘要正文消息已创建（首块增量到达时）
    fn ensureCompactDisplayMessages(self: *AppState) void {
        if (self.compact_msg_idx != null) return;
        self.addMessage("▣ 正在压缩上下文…", .{ .fg = busy_accent });
        self.compact_head_idx = if (self.messages.items.len > 0) self.messages.items.len - 1 else null;
        self.messages.append(self.allocator, .{ .content = "", .style = .{ .fg = .white } }) catch return;
        self.compact_msg_idx = self.messages.items.len - 1;
    }

    /// 摘要思考增量追加（与普通回复的思考块一致：流式展开、正文开始时折叠）
    fn appendCompactReasoning(self: *AppState, chunk: []const u8) void {
        self.ensureCompactDisplayMessages();
        const idx = self.compact_msg_idx orelse return;
        const msg = &self.messages.items[idx];

        const first_reasoning = msg.reasoning == null;
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (msg.reasoning == null) msg.reasoning_start_ms = now;
        msg.reasoning_end_ms = now;

        const old: []const u8 = if (msg.reasoning) |r| r else "";
        const joined = self.allocator.alloc(u8, old.len + chunk.len) catch return;
        @memcpy(joined[0..old.len], old);
        @memcpy(joined[old.len..], chunk);
        if (old.len > 0) self.allocator.free(old);
        msg.reasoning = joined;

        if (first_reasoning) setThoughtExpanded(self, idx, true, false);
    }

    /// 摘要正文增量追加（首块时先放黄色标题，再建正文消息）
    fn appendCompactChunk(self: *AppState, chunk: []const u8) void {
        self.ensureCompactDisplayMessages();
        const idx = self.compact_msg_idx orelse return;
        const msg = &self.messages.items[idx];
        const first_content = msg.content.len == 0;
        const joined = self.allocator.alloc(u8, msg.content.len + chunk.len) catch return;
        @memcpy(joined[0..msg.content.len], msg.content);
        @memcpy(joined[msg.content.len..], chunk);
        msg.setContent(self.allocator, joined);
        if (msg.md) |old| md_mod.free(self.allocator, old);
        msg.md = md_mod.parse(self.allocator, joined, md_mod.default_styles) catch null;

        // 正文开始：思考结束 → 折叠（与普通回复一致）
        if (first_content and msg.reasoning != null) setThoughtExpanded(self, idx, false, false);
    }

    /// 替换一条显示消息的内容与样式（用于把"正在压缩…"标题换成结果）
    fn replaceDisplayMessage(self: *AppState, idx: usize, content: []const u8, style: Style) void {
        if (idx >= self.messages.items.len) return;
        const msg = &self.messages.items[idx];
        const owned = self.allocator.dupe(u8, content) catch return;
        if (msg.md) |old| md_mod.free(self.allocator, old);
        // setContent 接管所有权并失效行数缓存（等长替换也不会漏）
        msg.setContent(self.allocator, owned);
        msg.md = null;
        msg.style = style;
    }

    /// 异步压缩收尾：join、替换标题、按需重建历史（显示保持流式结果）
    fn finalizeCompaction(self: *AppState) void {
        if (self.compact_thread) |t| {
            t.join();
            self.compact_thread = null;
        }
        const plan = self.compact_plan orelse {
            self.compact_status.store(0, .release);
            return;
        };
        self.compact_plan = null;
        defer plan.deinit();

        // 先补齐缓冲里尚未消费的增量（与中途压缩收尾对齐；避免末段被截）
        self.drainCompactBuffersInline();

        if (plan.err) |e| {
            if (std.mem.eql(u8, e, "已取消")) {
                if (self.compact_head_idx) |idx| {
                    self.replaceDisplayMessage(idx, "▣ 压缩已取消", .{ .fg = .dark_gray });
                }
            } else {
                // 原始错误串不上屏（细节在日志；与中途压缩路径口径一致）
                const text = "▣ 压缩失败";
                if (self.compact_head_idx) |idx| {
                    self.replaceDisplayMessage(idx, text, .{ .fg = .red });
                } else {
                    // 失败发生在任何输出之前（无气泡）：单独一行提示
                    // （对齐中途压缩路径；此前该情况会静默无提示）
                    self.addMessage(text, .{ .fg = .red });
                }
                const detail = plan.err_detail_buf[0..plan.err_detail_len];
                if (detail.len > 0) {
                    var dbuf: [320]u8 = undefined;
                    const dmsg = std.fmt.bufPrint(&dbuf, "服务端返回: {s}", .{detail}) catch "";
                    if (dmsg.len > 0) self.addMessage(dmsg, .{ .fg = .dark_gray });
                }
            }
        } else if (plan.compacted) {
            // 摘要思考块折叠（与普通回复一致：正文/结果完成后自动折叠）
            if (self.compact_msg_idx) |idx| setThoughtExpanded(self, idx, false, false);
            var buf: [256]u8 = undefined;
            const text = formatCompactionNotice(&buf, plan.summarized, plan.summary_len, plan.tokens_before);
            if (self.compact_head_idx) |idx| {
                self.replaceDisplayMessage(idx, text, .{ .fg = busy_accent });
            }
            self.last_usage = .{};
            self.context_usage = .{};
            self.rebuildHistoryFromDb();
            self.last_compaction_id = if (self.db) |*db|
                (if (db.latestCompaction(self.session_id) catch null) |cp| cp.id else self.last_compaction_id)
            else
                self.last_compaction_id;
        } else {
            if (self.compact_head_idx) |idx| {
                self.replaceDisplayMessage(idx, "当前内容无需压缩", .{ .fg = .dark_gray });
            }
        }

        self.compact_mutex.lockUncancelable(self.io);
        self.compact_buf.clearRetainingCapacity();
        self.compact_consume_pos = 0;
        self.compact_reasoning_buf.clearRetainingCapacity();
        self.compact_consume_reasoning_pos = 0;
        self.compact_mutex.unlock(self.io);
        self.compact_status.store(0, .release);
        self.compact_head_idx = null;
        self.compact_msg_idx = null;
    }

    fn executeHelpCommand(self: *AppState, name: []const u8) void {
        if (std.mem.eql(u8, name, "models")) {
            self.menu_parent = .help_select;
            self.model_select_index = 0;
            self.mode = .model_select;
        } else if (std.mem.eql(u8, name, "sessions")) {
            self.openSessionSelect(.help_select);
        } else if (std.mem.eql(u8, name, "compact")) {
            // 确认框：由用户确认后再执行（输入 /compact 仍直接执行）；
            // 记录父菜单：Esc 返回上一级（与删除会话确认框一致）
            self.menu_parent = .help_select;
            self.confirm_stage = 1;
            self.confirm_yes = false;
            self.mode = .compact_confirm;
        } else if (std.mem.eql(u8, name, "thinking")) {
            self.openThinkingSelect(.help_select);
        } else if (std.mem.eql(u8, name, "settings")) {
            self.openSettings(.help_select);
        } else if (std.mem.eql(u8, name, "cwd")) {
            // 打开工作目录编辑对话框（独立输入框：不清空主输入框草稿）；
            // Esc 返回帮助菜单
            self.startCwdEdit(.help_select);
        } else if (std.mem.eql(u8, name, "exit")) {
            self.running = false;
        } else {
            self.mode = .normal;
        }
    }

    fn handleHelpSelectKey(self: *AppState, key: tui.KeyEvent) void {
        const total = help_commands.len;
        switch (key.code) {
            .up => {
                // 首项再向上 → 跳到最后一项
                self.help_select_index = if (self.help_select_index == 0) total - 1 else self.help_select_index - 1;
            },
            .down => {
                // 末项再向下 → 跳到第一项
                self.help_select_index = if (self.help_select_index + 1 >= total) 0 else self.help_select_index + 1;
            },
            .enter => {
                self.executeHelpCommand(help_commands[self.help_select_index].name);
            },
            .esc => {
                self.closeMenu();
            },
            else => {},
        }
    }

    fn openSessionSelect(self: *AppState, parent: ?Mode) void {
        const db = if (self.db) |*d| d else {
            self.addMessage("数据库不可用，无法浏览会话", .{ .fg = .red });
            return;
        };
        const rows = db.listSessions() catch {
            self.addMessage("加载会话列表失败", .{ .fg = .red });
            return;
        };
        self.session_list = rows;

        // 光标定位到当前会话（列表第 0 项是"新建会话"）
        self.session_select_index = 0;
        for (rows, 0..) |s, i| {
            if (s.id == self.session_id) {
                self.session_select_index = i + 1;
                break;
            }
        }
        // 初始滚动位置：确保选中项可见
        const visible = if (self.menu_visible_rows > 0) self.menu_visible_rows else 10;
        self.session_view_start = if (self.session_select_index >= visible)
            self.session_select_index - visible + 1
        else
            0;
        self.menu_parent = parent;
        self.mode = .session_select;
    }

    fn handleSessionSelectKey(self: *AppState, key: tui.KeyEvent) void {
        const total = self.session_list.len + 1; // +1: 新建会话
        const visible = if (self.menu_visible_rows > 0) self.menu_visible_rows else 10;

        // Ctrl+R：重命名当前选中的会话（第一项"新建会话"不可重命名）
        if (key.modifiers.ctrl) {
            if (key.code == .char and (key.code.char == 18 or key.code.char == 'r' or key.code.char == 'R')) {
                if (self.session_select_index == 0) return;
                self.startSessionRename(self.session_list[self.session_select_index - 1]);
                return;
            }
        }

        switch (key.code) {
            .up => {
                self.session_select_index = if (self.session_select_index == 0) total - 1 else self.session_select_index - 1;
                self.clampSessionViewStart(visible);
            },
            .down => {
                self.session_select_index = if (self.session_select_index + 1 >= total) 0 else self.session_select_index + 1;
                self.clampSessionViewStart(visible);
            },
            .enter => {
                if (self.session_select_index == 0) {
                    self.newSession();
                } else {
                    const s = self.session_list[self.session_select_index - 1];
                    self.loadSessionById(s.id);
                }
                self.menu_parent = null;
                self.mode = .normal;
            },
            .delete => {
                // 第一项"新建会话"不可删除
                if (self.session_select_index == 0) return;
                const s = self.session_list[self.session_select_index - 1];
                self.confirm_session_id = s.id;
                const copy_len = @min(s.title.len, self.confirm_title.len - 1);
                @memcpy(self.confirm_title[0..copy_len], s.title[0..copy_len]);
                self.confirm_title_len = copy_len;
                self.confirm_stage = 1;
                self.confirm_yes = false; // 默认停在"否"
                self.mode = .session_confirm;
            },
            .esc => {
                self.closeMenu();
            },
            else => {},
        }
    }

    /// 进入重命名模式：把当前标题填入输入框（全选，方便直接覆盖）
    fn startSessionRename(self: *AppState, s: db_mod.SessionListRow) void {
        self.rename_session_id = s.id;
        self.dialog_input.clear();
        if (s.title.len > 0) self.dialog_input.insertBytes(s.title);
        // 不预选：光标落在末尾，用户按需 Ctrl+A 或手动选择（与常见重命名交互一致）
        self.dialog_input.sel_range = null;
        self.dialog_input.cursor = self.dialog_input.value().len;
        self.dialog_input.follow_cursor = true;
        self.mode = .session_rename;
    }

    /// 保存重命名（空标题不允许保存，保留原标题并提示）
    fn commitSessionRename(self: *AppState) void {
        const db = if (self.db) |*d| d else return;
        const title = std.mem.trim(u8, self.dialog_input.value(), " \t\r\n");
        if (title.len == 0) {
            self.setToast("标题不能为空");
            return;
        }
        if (self.rename_session_id != 0) {
            db.setSessionTitle(self.rename_session_id, title) catch {
                self.setToast("重命名失败");
                self.cancelSessionRename();
                return;
            };
        }
        // 刷新列表（标题变更后排序不变，但内容要更新）
        self.session_list = db.listSessions() catch self.session_list;
        self.setToast("已重命名");
        self.cancelSessionRename();
    }

    fn cancelSessionRename(self: *AppState) void {
        self.rename_session_id = 0;
        self.dialog_input.clear();
        self.mode = .session_select;
    }

    fn handleSessionRenameKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .enter => self.commitSessionRename(),
            .esc => self.cancelSessionRename(),
            .char => |c| {
                // Ctrl 组合：A 全选 / X 剪切 / C 复制（复用输入框选区机制）
                if (key.modifiers.ctrl) {
                    switch (c) {
                        'a', 'A', 1 => {
                            if (self.dialog_input.value().len > 0) {
                                self.dialog_input.sel_range = .{ 0, self.dialog_input.value().len };
                                self.dialog_input.cursor = self.dialog_input.value().len;
                            }
                        },
                        'x', 'X', 24 => self.cutDialogSelection(),
                        'c', 'C' => self.copyDialogSelection(),
                        else => {},
                    }
                    return;
                }
                // 有选区：输入即替换选中内容（TextArea 不自动处理，需在此显式删除）
                if (self.dialogSelectionRange()) |r| self.dialog_input.deleteRange(r[0], r[1]);
                if (c >= 0x20) self.dialog_input.insertCodepoint(c);
            },
            .backspace => {
                if (self.dialogSelectionRange()) |r| {
                    self.dialog_input.deleteRange(r[0], r[1]);
                } else {
                    self.dialog_input.deleteBackward();
                }
            },
            .delete => {
                if (self.dialogSelectionRange()) |r| {
                    self.dialog_input.deleteRange(r[0], r[1]);
                } else {
                    self.dialog_input.deleteForward();
                }
            },
            .left => {
                if (!self.dialog_input.collapseSelection(false)) self.dialog_input.moveCursorLeft();
            },
            .right => {
                if (!self.dialog_input.collapseSelection(true)) self.dialog_input.moveCursorRight();
            },
            .home => {
                _ = self.dialog_input.collapseSelection(false);
                self.dialog_input.moveCursorHome();
            },
            .end => {
                _ = self.dialog_input.collapseSelection(true);
                self.dialog_input.moveCursorEnd();
            },
            else => {},
        }
    }

    /// 重命名框的屏幕坐标 → 字节偏移（含视口滚动）；不在字段内返回 null
    fn dialogPointAt(self: *AppState, x: u16, y: u16) ?usize {
        const r = self.dialog_field_rect;
        if (r.width == 0 or y != r.y or x < r.x or x >= r.x + r.width) return null;
        const width: usize = r.width;
        const row_index = self.dialog_input.view_start; // 单行视口：显示的第一行
        const range = self.dialog_input.rowByteRange(width, row_index) orelse return null;
        const text = self.dialog_input.value();
        const off_in_row = offsetInRange(text, range[0], range[1], x - r.x);
        return off_in_row;
    }

    /// 重命名输入框的选区范围（两端排序、越界裁剪）；无有效选区返回 null
    fn dialogSelectionRange(self: *const AppState) ?[2]usize {
        const r = self.dialog_input.sel_range orelse return null;
        const text_len = self.dialog_input.value().len;
        const lo = @min(r[0], text_len);
        const hi = @min(r[1], text_len);
        if (hi <= lo) return null;
        return .{ lo, hi };
    }

    /// 复制重命名输入框选区（成功后清选区，与主输入框 Ctrl+C 一致）
    fn copyDialogSelection(self: *AppState) void {
        const r = self.dialogSelectionRange() orelse return;
        const sel = self.dialog_input.value()[r[0]..r[1]];
        if (clipboard.setText(self.io, self.allocator, sel)) {
            var note_buf: [64]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "已复制 {d} 字符", .{sel.len}) catch "已复制";
            self.setToast(note);
        } else {
            self.setToast("复制到剪贴板失败");
        }
        self.dialog_input.sel_range = null;
    }

    /// 剪切重命名输入框选区（先写剪贴板，成功后再删除）
    fn cutDialogSelection(self: *AppState) void {
        const r = self.dialogSelectionRange() orelse return;
        const sel = self.dialog_input.value()[r[0]..r[1]];
        if (!clipboard.setText(self.io, self.allocator, sel)) {
            self.setToast("剪切到剪贴板失败");
            return;
        }
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "已剪切 {d} 字符", .{sel.len}) catch "已剪切";
        self.setToast(note);
        self.dialog_input.deleteRange(r[0], r[1]);
    }

    /// ── 工作目录编辑对话框（/cwd 无参 或 帮助菜单选 cwd）──
    /// 独立输入框（不影响主输入框草稿）；预填 work_dir 本体（空 = 浮动状态）、
    /// 光标在末尾、不预选；空输入 Enter = 重置为浮动（跟随启动目录）；
    /// 无效路径 = 留在框内红字报错。
    fn startCwdEdit(self: *AppState, parent: ?Mode) void {
        self.menu_parent = parent;
        self.dialog_input.clear();
        // 预填 work_dir 本体（而非 effectiveWorkDir）：预填=显式设置过，空=浮动
        if (self.work_dir.len > 0) self.dialog_input.insertBytes(self.work_dir);
        self.dialog_input.placeholder = "留空 = 跟随启动目录";
        self.dialog_input.sel_range = null;
        self.dialog_input.cursor = self.dialog_input.value().len;
        self.dialog_input.follow_cursor = true;
        self.cwd_edit_error_len = 0;
        self.mode = .cwd_edit;
    }

    fn setCwdEditError(self: *AppState, msg: []const u8) void {
        const n = @min(msg.len, self.cwd_edit_error.len);
        @memcpy(self.cwd_edit_error[0..n], msg[0..n]);
        self.cwd_edit_error_len = n;
    }

    /// 提交：空输入 = 重置为浮动（跟随启动目录）；无效路径 = 留在框内报错；
    /// 成功 = 切换/重置 + 通知 + 关闭
    fn commitCwdEdit(self: *AppState) void {
        const raw = std.mem.trim(u8, self.dialog_input.value(), " \t\r\n");
        if (raw.len == 0) {
            // 空输入：重置为浮动状态（跟随启动目录）——Enter 永远表示"应用输入框内容"
            _ = self.setWorkDir("");
            var buf: [512]u8 = undefined;
            const notice = std.fmt.bufPrint(&buf, "[工作目录已重置，跟随启动目录: {s}]", .{self.effectiveWorkDir()}) catch "[工作目录已重置]";
            self.emitSystemNotice(notice);
            self.setToast("工作目录已重置");
            self.cancelCwdEdit();
            return;
        }
        if (self.setWorkDir(raw)) |err_msg| {
            self.setCwdEditError(err_msg);
            return; // 留在对话框，用户可直接改
        }
        var buf: [512]u8 = undefined;
        const notice = std.fmt.bufPrint(&buf, "[工作目录已切换到: {s}]", .{self.effectiveWorkDir()}) catch "[工作目录已切换]";
        self.emitSystemNotice(notice);
        self.setToast("工作目录已切换");
        self.cancelCwdEdit();
    }

    fn cancelCwdEdit(self: *AppState) void {
        self.cwd_edit_error_len = 0;
        self.dialog_input.clear();
        const parent = self.menu_parent;
        self.menu_parent = null;
        self.mode = parent orelse .normal;
    }

    fn handleCwdEditKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .enter => self.commitCwdEdit(),
            .esc => self.cancelCwdEdit(),
            .char => |c| {
                if (key.modifiers.ctrl) {
                    switch (c) {
                        'a', 'A', 1 => {
                            if (self.dialog_input.value().len > 0) {
                                self.dialog_input.sel_range = .{ 0, self.dialog_input.value().len };
                                self.dialog_input.cursor = self.dialog_input.value().len;
                            }
                        },
                        'x', 'X', 24 => self.cutDialogSelection(),
                        'c', 'C' => self.copyDialogSelection(),
                        else => {},
                    }
                    return;
                }
                if (self.dialogSelectionRange()) |r| self.dialog_input.deleteRange(r[0], r[1]);
                if (c >= 0x20) {
                    self.dialog_input.insertCodepoint(c);
                    self.cwd_edit_error_len = 0; // 编辑后清错误提示
                }
            },
            .backspace => {
                if (self.dialogSelectionRange()) |r| {
                    self.dialog_input.deleteRange(r[0], r[1]);
                } else {
                    self.dialog_input.deleteBackward();
                }
                self.cwd_edit_error_len = 0;
            },
            .delete => {
                if (self.dialogSelectionRange()) |r| {
                    self.dialog_input.deleteRange(r[0], r[1]);
                } else {
                    self.dialog_input.deleteForward();
                }
                self.cwd_edit_error_len = 0;
            },
            .left => {
                if (!self.dialog_input.collapseSelection(false)) self.dialog_input.moveCursorLeft();
            },
            .right => {
                if (!self.dialog_input.collapseSelection(true)) self.dialog_input.moveCursorRight();
            },
            .home => {
                _ = self.dialog_input.collapseSelection(false);
                self.dialog_input.moveCursorHome();
            },
            .end => {
                _ = self.dialog_input.collapseSelection(true);
                self.dialog_input.moveCursorEnd();
            },
            else => {},
        }
    }

    fn handleSessionConfirmKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .left, .right, .tab, .back_tab => {
                self.confirm_yes = !self.confirm_yes;
            },
            .enter => {
                if (!self.confirm_yes) {
                    // 选择"否" → 取消
                    self.confirm_stage = 0;
                    self.mode = .session_select;
                    return;
                }
                if (self.confirm_stage == 1) {
                    // 第一关通过，进入第二关（光标重新回到"否"）
                    self.confirm_stage = 2;
                    self.confirm_yes = false;
                } else {
                    self.deleteConfirmedSession();
                }
            },
            .esc => {
                self.confirm_stage = 0;
                self.mode = .session_select;
            },
            else => {},
        }
    }

    fn deleteConfirmedSession(self: *AppState) void {
        const db = if (self.db) |*d| d else return;
        const del_id = self.confirm_session_id;

        db.deleteSession(del_id) catch {
            self.addMessage("删除会话失败", .{ .fg = .red });
            self.confirm_stage = 0;
            self.mode = .session_select;
            return;
        };

        // 删除的是当前会话 → 切换到最近会话，没有则新建
        if (del_id == self.session_id) {
            const latest = db.latestSession() catch null;
            if (latest) |s| {
                self.loadSessionById(s.id);
            } else {
                self.newSession();
            }
        }

        // 刷新列表并修正光标
        self.session_list = db.listSessions() catch &.{};
        const total = self.session_list.len + 1;
        if (self.session_select_index >= total) {
            self.session_select_index = total - 1;
        }
        if (self.session_view_start > 0 and self.session_view_start >= total) {
            self.session_view_start = 0;
        }

        self.confirm_stage = 0;
        self.mode = .session_select;
    }

    // ── 代理环境映射 ──

    fn aiEnviron(self: *AppState) ?*const std.process.Environ.Map {
        // 兜底必须是剔除代理变量的基础环境：否则 shell 里的 HTTP_PROXY 会绕过 for_ai 开关
        return if (self.ai_env) |m| m else self.toolBaseEnviron();
    }

    /// 工具 use_proxy=true 时的环境（null = 未配置代理或用户未允许）
    fn toolProxyEnviron(self: *AppState) ?*const std.process.Environ.Map {
        return if (self.tool_proxy_env) |m| m else null;
    }

    /// 工具/AI 的基础环境（已剔除代理变量；构建失败则退化为原环境）
    fn toolBaseEnviron(self: *AppState) ?*const std.process.Environ.Map {
        return if (self.tool_env) |m| m else self.environ_map;
    }

    /// 按当前配置重建代理注入映射（设置变更/启动/CLI 入口时调用）
    fn rebuildProxyEnv(self: *AppState) void {
        const a = self.allocator;
        self.freeProxyEnv(&self.ai_env);
        self.freeProxyEnv(&self.tool_proxy_env);
        const settings = self.config.proxySettings();
        // 工具/AI 的基础环境：剔除代理变量，保证开关语义真实（与是否配置代理无关）
        if (self.tool_env == null) self.tool_env = buildEnvWithoutProxy(a, self.environ_map) catch null;
        const url = proxy.resolveAny(a, settings, self.environ_map) orelse return;
        defer a.free(url);
        const base = self.toolBaseEnviron();
        // 工具：用户允许才建注入环境（AI 用 use_proxy 参数按次选择）
        if (settings.allow_tools) self.tool_proxy_env = buildEnvWithProxy(a, base, url) catch null;
        // AI 自身请求：只看「AI 请求经代理」开关
        if (settings.for_ai) self.ai_env = buildEnvWithProxy(a, base, url) catch null;
    }

    /// 解析工具临时目录 <data>/tmp（数据目录不可解析时 null，工具回退系统 TEMP）
    fn resolveToolTmpDir(allocator: Allocator, io: Io) ?[]u8 {
        const data = paths.resolveDataDir(io, allocator) orelse return null;
        defer allocator.free(data.path);
        return paths.join(allocator, data.path, "tmp") catch null;
    }

    /// 测试收尾：释放全部代理相关环境（生产路径不调用，进程退出即回收）
    fn freeAllProxyEnvs(self: *AppState) void {
        self.freeProxyEnv(&self.ai_env);
        self.freeProxyEnv(&self.tool_proxy_env);
        self.freeProxyEnv(&self.tool_env);
    }

    fn freeProxyEnv(self: *AppState, slot: *?*std.process.Environ.Map) void {
        if (slot.*) |m| {
            m.deinit();
            self.allocator.destroy(m);
            slot.* = null;
        }
    }

    /// 释放当前探测任务（仅释放主线程引用；探测线程若仍在跑会自行释放它那一份）
    fn releaseProxyProbe(self: *AppState) void {
        if (self.proxy_probe_job) |job| {
            self.proxy_probe_job = null;
            releaseProxyProbeJob(job);
        }
    }

    /// 触发一次代理地址 TCP 连通性/延迟探测（异步；不阻塞 TUI）
    fn startProxyProbe(self: *AppState) void {
        if (!self.proxy_probe_enabled) return;
        self.releaseProxyProbe();
        self.proxy_probe_ms = 0;
        if (self.config.proxy_url.len > 0 and !proxy.isValidCustom(self.config.proxy_url)) {
            self.proxy_probe_state = .invalid;
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const url = proxy.resolveAny(scratch.allocator(), self.config.proxySettings(), self.environ_map) orelse {
            self.proxy_probe_state = .unset;
            return;
        };
        var host_buf: [254]u8 = undefined;
        var url_buf: [300]u8 = undefined;
        const target = parseProxyProbeTarget(url, &host_buf, &url_buf) orelse {
            self.proxy_probe_state = .invalid;
            return;
        };
        const host_copy = std.heap.page_allocator.dupeSentinel(u8, target.host, 0) catch {
            self.proxy_probe_state = .failed;
            return;
        };
        const job = std.heap.page_allocator.create(ProxyProbeJob) catch {
            std.heap.page_allocator.free(host_copy);
            self.proxy_probe_state = .failed;
            return;
        };
        job.* = .{ .io = self.io, .host = host_copy, .port = target.port };
        const thread = std.Thread.spawn(.{}, proxyProbeWorker, .{job}) catch {
            std.heap.page_allocator.free(host_copy);
            std.heap.page_allocator.destroy(job);
            self.proxy_probe_state = .failed;
            return;
        };
        thread.detach();
        self.proxy_probe_job = job;
        self.proxy_probe_state = .checking;
        self.proxy_probe_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    /// 主循环每帧轮询代理探测结果（含主线程超时兜底，防 DNS 卡死）
    fn pollProxyProbe(self: *AppState) void {
        if (self.proxy_probe_state != .checking) return;
        const job = self.proxy_probe_job orelse {
            self.proxy_probe_state = .failed;
            return;
        };
        if (job.done.load(.acquire)) {
            const outcome = job.outcome.load(.acquire);
            self.proxy_probe_ms = @max(job.latency_ms.load(.acquire), 0);
            self.proxy_probe_state = switch (outcome) {
                1 => .ok,
                2 => .timeout,
                else => .failed,
            };
            self.proxy_probe_job = null;
            releaseProxyProbeJob(job);
            return;
        }
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (now - self.proxy_probe_started_ms >= proxy_probe_hard_timeout_ms) {
            self.proxy_probe_state = .timeout;
            self.proxy_probe_job = null;
            releaseProxyProbeJob(job);
        }
    }

    /// 基础环境剔除代理变量（HTTP(S)_PROXY / ALL_PROXY / NO_PROXY，大小写）
    fn buildEnvWithoutProxy(a: Allocator, base: ?*const std.process.Environ.Map) !*std.process.Environ.Map {
        const m = try a.create(std.process.Environ.Map);
        errdefer a.destroy(m);
        m.* = std.process.Environ.Map.init(a);
        errdefer m.deinit();
        const skip = [_][]const u8{ "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy" };
        if (base) |b| {
            outer: for (b.keys(), b.values()) |k, v| {
                for (skip) |s| {
                    if (std.mem.eql(u8, k, s)) continue :outer;
                }
                try m.put(k, v);
            }
        }
        return m;
    }

    /// 注入到子进程的 NO_PROXY：回环 + *.localhost + IPv4 私有/保留段（与 proxy.shouldBypassProxy 一致）
    const injected_no_proxy = "localhost,*.localhost,127.0.0.0/8,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,::1";

    fn buildEnvWithProxy(a: Allocator, base: ?*const std.process.Environ.Map, url: []const u8) !*std.process.Environ.Map {
        const m = try a.create(std.process.Environ.Map);
        errdefer a.destroy(m);
        m.* = std.process.Environ.Map.init(a);
        errdefer m.deinit();
        if (base) |b| {
            for (b.keys(), b.values()) |k, v| {
                try m.put(k, v);
            }
        }
        try m.put("HTTP_PROXY", url);
        try m.put("HTTPS_PROXY", url);
        try m.put("http_proxy", url);
        try m.put("https_proxy", url);
        try m.put("NO_PROXY", injected_no_proxy);
        try m.put("no_proxy", injected_no_proxy);
        return m;
    }

    /// 每个 SkyNet 会话的稳定路由标识（网关的 x-opencode-session /
    /// OpenAI 的 prompt_cache_key 都用它做缓存亲和）。
    /// 由会话 id 确定性派生：跨重启、切换会话后回来都不变，保证服务端前缀缓存可复用。
    fn sessionUuid(self: *AppState) []const u8 {
        if (!self.session_uuid_ready or self.session_uuid_for != self.session_id) {
            var seed_buf: [64]u8 = undefined;
            const seed = std.fmt.bufPrint(&seed_buf, "skynet:session:{d}", .{self.session_id}) catch "skynet:session:0";
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(seed, &hash, .{});
            const hex = std.fmt.bytesToHex(hash[0..16], .lower);
            @memcpy(self.session_uuid[0..8], hex[0..8]);
            self.session_uuid[8] = '-';
            @memcpy(self.session_uuid[9..13], hex[8..12]);
            self.session_uuid[13] = '-';
            @memcpy(self.session_uuid[14..18], hex[12..16]);
            self.session_uuid[18] = '-';
            @memcpy(self.session_uuid[19..23], hex[16..20]);
            self.session_uuid[23] = '-';
            @memcpy(self.session_uuid[24..36], hex[20..32]);
            self.session_uuid_ready = true;
            self.session_uuid_for = self.session_id;
        }
        return self.session_uuid[0..];
    }

    fn streamStatus(self: *AppState) StreamStatus {
        return @fromBackingInt(@intCast(self.stream_status.load(.acquire)));
    }

    fn setStreamStatus(self: *AppState, s: StreamStatus) void {
        self.stream_status.store(@backingInt(s), .release);
    }

    fn isStreaming(self: *AppState) bool {
        return self.streamStatus() == .running;
    }

    /// Ctrl+Q：中断生成或压缩（worker 在下一块数据到达时退出）
    fn cancelStream(self: *AppState) void {
        if (self.isCompacting()) {
            self.compact_cancel.store(true, .release);
            // 半开连接时阻塞读不会返回，主动唤醒（否则取消要等看门狗超时）
            self.wakeBlockedRead();
            return;
        }
        if (self.isStreaming()) {
            self.stream_cancel.store(true, .release);
            // 半开连接时阻塞读不会返回，主动 shutdown 唤醒（否则取消要等到超时）
            self.wakeBlockedRead();
        }
    }

    /// 用 netShutdown(.both) 唤醒阻塞的流式读（半开连接场景）。
    /// 被唤醒的读会返回 0/错误 → 走现有截断检测/取消路径。
    /// 用 .both 而非 .recv：Windows 上 AFD 的 receive-only 断开不会完成挂起的读
    /// （实测 .recv 永久挂起、.both 毫秒级唤醒）。
    /// 锁内取句柄+shutdown：与 worker 的发布/清除互斥，杜绝句柄被系统复用后误伤。
    fn wakeBlockedRead(self: *AppState) void {
        self.wakeSlot(&self.stream_watch_handle, &self.stream_watch_woken, &self.stream_watch_mutex, &self.stream_watch_wakes);
    }

    /// 通用槽位唤醒（锁内取句柄 + shutdown；woken 先行置位供错误归类）
    fn wakeSlot(
        self: *AppState,
        handle: *std.atomic.Value(usize),
        woken: *std.atomic.Value(bool),
        mutex: *Io.Mutex,
        wakes: *std.atomic.Value(usize),
    ) void {
        mutex.lockUncancelable(self.io);
        defer mutex.unlock(self.io);
        const h = handle.load(.acquire);
        if (h == 0) return;
        const sock = ai.handleFromUsize(h) orelse return;
        // 先置唤醒标记再 shutdown：worker 读返回后据此归类（截断/取消而非网络错误）
        woken.store(true, .release);
        self.io.vtable.netShutdown(self.io.userdata, sock, .both) catch return;
        _ = wakes.fetchAdd(1, .release);
    }

    /// 通用空闲看门狗检查：槽位有活跃请求且超阈值无字节到达 → 唤醒阻塞读。
    /// 无场景守卫（槽位为空时自身早退）；供主循环与专用看门狗线程共用。
    /// 阈值 = stream_idle_timeout_ms（0 = 关闭；测试可注入小值）。
    fn watchdogCheckSlot(
        self: *AppState,
        handle: *std.atomic.Value(usize),
        last_data: *std.atomic.Value(i64),
        woken: *std.atomic.Value(bool),
        mutex: *Io.Mutex,
        wakes: *std.atomic.Value(usize),
    ) void {
        if (stream_idle_timeout_ms <= 0) return;
        const h = handle.load(.acquire);
        if (h == 0) return;
        const last = last_data.load(.acquire);
        if (last == 0) return;
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (now - last < stream_idle_timeout_ms) return;
        Log.warn(.api, "空闲超时（{d}s 无数据），唤醒阻塞读", .{@divTrunc(now - last, 1000)});
        self.wakeSlot(handle, woken, mutex, wakes);
        // 重置打点：唤醒后若读仍未返回（极端情况），下个周期再试，避免风暴
        last_data.store(now, .release);
    }

    /// 流式/压缩槽位检查（主循环与压缩同步线程用）
    fn watchdogCheck(self: *AppState) void {
        self.watchdogCheckSlot(&self.stream_watch_handle, &self.stream_watch_last_data_ms, &self.stream_watch_woken, &self.stream_watch_mutex, &self.stream_watch_wakes);
    }

    /// 模型列表槽位检查（专用线程用）
    fn watchdogCheckModels(self: *AppState) void {
        self.watchdogCheckSlot(&self.models_watch_handle, &self.models_watch_last_data_ms, &self.models_watch_woken, &self.models_watch_mutex, &self.models_watch_wakes);
    }

    /// 主循环每帧调用：流式 / 手动压缩（异步）/ 工具轮中途压缩进行中才检查。
    /// （同步压缩阻塞主线程、主循环停摆，由 runCompaction 的专用看门狗线程覆盖）
    fn streamWatchdog(self: *AppState) void {
        if (!self.isStreaming() and !self.isCompacting() and !self.compact_live_running.load(.acquire)) return;
        self.watchdogCheck();
    }

    /// API Key：配置文件优先，为空时按 provider 指定的环境变量回退（Pi 风格）
    fn resolvedApiKey(self: *AppState, provider: *const config_mod.Provider) []const u8 {
        if (provider.api_key.len > 0) return provider.api_key;
        const env_name = provider.effectiveApiKeyEnv();
        if (env_name.len == 0) return "";
        const env = self.environ_map orelse return "";
        return env.get(env_name) orelse "";
    }

    fn createStreamJob(self: *AppState, provider: *const config_mod.Provider, model: []const u8) !*StreamJob {
        const allocator = self.allocator;
        const job = try allocator.create(StreamJob);
        errdefer allocator.destroy(job);
        job.app = self;
        job.arena = std.heap.ArenaAllocator.init(allocator);
        errdefer job.arena.deinit();
        job.io = self.io;
        const arena = job.arena.allocator();
        // 工具 cwd = 会话工作目录（空/失效时回退启动目录，见 effectiveWorkDir）。
        // 两者都空时（如测试里未设 default_cwd 的裸 AppState）回退进程当前目录，
        // 否则 job.cwd 为空串会让工具在相对路径上断言崩溃（openDirAbsolute）。
        const eff_cwd = self.effectiveWorkDir();
        job.cwd = if (eff_cwd.len > 0)
            try arena.dupe(u8, eff_cwd)
        else
            std.process.currentPathAlloc(self.io, arena) catch try arena.dupe(u8, ".");
        job.default_cwd = try arena.dupe(u8, self.default_cwd);
        job.model = try arena.dupe(u8, model);
        job.endpoint = try arena.dupe(u8, provider.endpoint);
        job.api_key = try arena.dupe(u8, self.resolvedApiKey(provider));
        job.provider_name = try arena.dupe(u8, provider.name);
        job.session_id = try arena.dupe(u8, self.sessionUuid());
        job.behavior = config_mod.behavior(provider);
        // 思考强度：每模型记忆优先（显式设置尊重用户，原样发送）；全局默认则先解析到
        // 该模型支持的档位（显示与发送一致），再钳制兜底。
        // 拷进 job arena，避免主线程改动导致悬空。
        job.behavior.reasoning_effort = try arena.dupe(u8, sessionThinkingEffort(self, provider.preset, model));
        job.behavior.reasoning_off_none = thinkingInfoFor(&self.config, provider.preset, model).off_none;
        // 思考回传字段：设置页可强制开/关（auto = 跟随能力表）
        job.behavior.interleaved = interleavedFieldFor(&self.config, provider.preset, model);
        // 输出上限（含思考）：用户配置按模型钳制；0 = 不发
        job.behavior.max_tokens = resolveMaxOutputTokens(&self.config, provider.preset, model);
        // 压缩相关（设置页；默认 = 现行为）：思考档 / 垃圾审核 / 失败重试 / 剥离思考
        job.compaction_effort = try arena.dupe(u8, compactionEffortFor(&self.config, provider.preset, model));
        job.summary_garbage_check = self.config.summary_garbage_check;
        job.compaction_retry = self.config.compaction_retry;
        job.compaction_strip_thinking = parseStripThinkingMode(self.config.compaction_strip_thinking);
        job.environ_map = self.toolBaseEnviron();
        job.tool_proxy_env = self.toolProxyEnviron();
        job.tool_allow_proxy = self.config.proxy_allow_tools;
        job.tool_allow_insecure = self.config.allow_insecure_cert;
        job.tool_tmp_dir = if (self.tool_tmp_dir.len > 0) self.tool_tmp_dir else null;
        job.ai_environ_map = self.aiEnviron();
        // worker 自建连接时用实际打开的库路径（测试/CLI 可能不是默认路径）
        const db_path: []const u8 = if (self.db) |*d| d.path else self.db_path;
        job.db_path = try arena.dupeSentinel(u8, db_path, 0);
        job.session_id_num = self.session_id;
        job.auto_compact_pct = if (self.config.auto_compact) self.auto_compact_pct else 0;
        job.context_window = self.contextWindowCurrent();
        job.keep_recent_tokens = self.keep_recent_tokens;
        // create() 不应用结构体默认值：以下字段必须显式清零（否则是未初始化内存）
        job.round_usage = .{};
        job.anchor_len = 0;
        job.anchor_tokens = 0;
        // usage 锚点随历史拷进 job（增量估算用）；越界或模型已切换（anchorUsable 校验）时不带
        if (self.anchorUsable()) |al| {
            job.anchor_len = al;
            job.anchor_tokens = self.usage_anchor_tokens;
        }
        job.compacted_midturn = false;
        job.compact_rejected_midturn = false; // 同上：漏清零 → 随机跳过本回合自动压缩（2026-10-13 修复）
        job.overflow_recovery_attempted = false;
        job.error_detail = "";
        job.usage_input = 0;
        job.usage_output = 0;
        job.usage_cached = 0;
        job.transcript = .empty;
        job.content = .empty;
        job.reasoning = .empty;
        job.reasoning_start_ms = 0;
        job.reasoning_end_ms = 0;
        job.tool_meta = .empty;
        job.history = try arena.alloc(ai.Message, self.history.items.len);
        for (self.history.items, 0..) |m, i| {
            job.history[i] = try cloneMessage(arena, m);
        }
        return job;
    }

    fn removeStreamingMessage(self: *AppState) void {
        if (self.streaming_msg_idx) |idx| {
            if (idx < self.messages.items.len) {
                self.freeDisplayMessage(self.messages.items[idx]);
                _ = self.messages.orderedRemove(idx);
                // 锚点模型：移除的是流式空消息（始终在末尾，锚点之前不可能有它），
                // 锚点指向的内容不动；若锚点引用被移除的下标则钳到新末尾。
                if (!self.follow_tail and self.anchor_msg >= self.messages.items.len) {
                    self.anchor_msg = if (self.messages.items.len > 0) self.messages.items.len - 1 else 0;
                    self.anchor_row = 0;
                }
            }
            self.streaming_msg_idx = null;
        }
    }

    /// 一行式工具提示（非块渲染的工具，如 ls/read/grep）
    fn addToolNoteLine(self: *AppState, comptime fmt: []const u8, args: anytype, style: Style) void {
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.addStreamMessage(line, style);
        // 失败行：窗口化重载按失败行形态重建（与调用行同 db_id）
        if (self.messages.items.len > 0) {
            const msg = &self.messages.items[self.messages.items.len - 1];
            if (!msg.user and msg.md == null and msg.tool_block == null) msg.entry_kind = .fail_line;
        }
    }

    /// 向指定提示行追加后缀（工具结果统计，如 ` (3.0KB)`）
    fn appendNoteSuffixAt(self: *AppState, idx: usize, suffix: []const u8) void {
        if (suffix.len == 0) return;
        if (idx >= self.messages.items.len) return;
        const msg = &self.messages.items[idx];
        if (msg.tool_block != null or msg.md != null or msg.user) return;

        const joined = std.fmt.allocPrint(self.allocator, "{s} ({s})", .{ msg.content, suffix }) catch return;
        msg.setContent(self.allocator, joined);
    }

    /// 向最后一条提示行追加后缀（实时路径：调用行刚输出，结果随后到达）
    fn appendLastNoteSuffix(self: *AppState, suffix: []const u8) void {
        if (self.messages.items.len == 0) return;
        self.appendNoteSuffixAt(self.messages.items.len - 1, suffix);
    }

    /// 创建工具块消息（仅标题行）；成功返回 true
    fn beginToolBlock(self: *AppState, name: []const u8, args_json: []const u8, kind: ToolBlockKind) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const header = toolHeaderText(arena_state.allocator(), name, args_json) orelse return false;

        const owned = self.allocator.dupe(u8, header) catch return false;
        // 窗口化：块标题单独留一份（卸载后重载时拼回内容用）
        const header_owned = self.allocator.dupe(u8, header) catch "";
        self.messages.append(self.allocator, .{
            .content = owned,
            .style = .{ .fg = .white },
            .tool_block = kind,
            .tool_header = header_owned,
            .entry_kind = if (kind == .diff) .diff_block else .shell_block,
        }) catch {
            self.allocator.free(owned);
            if (header_owned.len > 0) self.allocator.free(header_owned);
            return false;
        };
        return true;
    }

    /// 窗口化：给最后一条消息记下工具调用行文本（卸载后重载时恢复该行）
    fn setLastToolHeader(self: *AppState, line: []const u8) void {
        if (self.messages.items.len == 0) return;
        const msg = &self.messages.items[self.messages.items.len - 1];
        if (msg.tool_header.len > 0) self.allocator.free(msg.tool_header);
        msg.tool_header = self.allocator.dupe(u8, line) catch "";
        // 该行是工具调用行（非块）：物化/重载按调用行形态重建
        if (msg.entry_kind == .text and msg.tool_block == null and !msg.user) msg.entry_kind = .call_line;
    }

    /// 向最近的工具块追加正文（bash 输出 / diff）；失败返回 false
    fn appendToolBlockBody(self: *AppState, kind: ToolBlockKind, body: []const u8, is_error: bool) bool {
        if (body.len == 0) return false;
        if (self.messages.items.len == 0) return false;
        const idx = self.messages.items.len - 1;
        const msg = &self.messages.items[idx];
        if (msg.tool_block == null or msg.tool_block.? != kind) return false;
        if (is_error) msg.tool_error = true;

        const max_lines: usize = if (kind == .diff) 40 else 20;
        const capped = capBlockBody(self.allocator, body, max_lines) catch return false;
        defer self.allocator.free(capped);

        const joined = std.fmt.allocPrint(self.allocator, "{s}\n{s}", .{ msg.content, capped }) catch return false;
        msg.setContent(self.allocator, joined);

        return true;
    }

    fn askAI(self: *AppState, question: []const u8) void {
        // 生成中忽略发送
        if (self.isStreaming()) return;
        if (self.isCompacting()) {
            self.addMessage("正在压缩上下文，完成后再发送", .{ .fg = .dark_gray });
            return;
        }

        // 接近窗口阈值时的自动压缩由 worker 在首轮请求前执行（异步：界面保持可用，
        // 显示"正在压缩…"气泡）。此前这里同步压缩会冻结主线程（大会话摘要请求
        // 30~100 秒、消息滞留输入框），已移除（2026-10-12）。

        const provider = self.currentProvider() orelse {
            self.addMessage("尚无可用提供商，输入 /models 后按 Ctrl+A 添加", .{ .fg = .red });
            return;
        };

        // 回合开始：校验工作目录有效性（目录被删 → 通知 + 回退，一次）
        _ = self.healWorkDir();

        // 记录 user 消息（落库 + 内存历史）
        self.recordMessage("user", question, "", "", "", 0);
        // 回合起始计时（输入框标题的 "生成中 Ns"）
        self.stream_start_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();

        // 快照请求参数与历史（工作线程独占）
        const job = self.createStreamJob(provider, self.currentModel()) catch {
            self.addMessage("内存分配失败", .{ .fg = .red });
            return;
        };
        self.stream_job = job;

        self.stream_mutex.lockUncancelable(self.io);
        self.stream_buf.clearRetainingCapacity();
        self.stream_consume_pos = 0;
        self.stream_reasoning_buf.clearRetainingCapacity();
        self.stream_reasoning_pos = 0;
        self.clearStreamEventsLocked();
        self.stream_mutex.unlock(self.io);
        self.streaming_msg_idx = null;
        self.follow_tail = true;
        self.stream_error = null;
        self.stream_cancel.store(false, .release);
        self.setStreamStatus(.running);

        self.stream_thread = std.Thread.spawn(.{}, streamWorker, .{job}) catch {
            self.setStreamStatus(.idle);
            job.deinit();
            self.stream_job = null;
            self.addMessage("创建请求线程失败", .{ .fg = .red });
            return;
        };
    }

    /// 生成/压缩期间用户提交消息：入队（稍后由 worker 注入或轮尾发出）+ 立即显示。
    /// 调用方负责清空输入框。
    fn queuePendingSend(self: *AppState, text: []const u8) void {
        self.queuePending(PendingKind.user, text, true) catch {
            self.setToast("排队失败：内存不足");
            return;
        };
        self.setToast("已排队：将在下一个工具轮次或本轮结束后发送");
    }

    /// 入队一条消息（用户消息或系统通知）；display=true 时立即上屏。
    /// 生成中：排队等待注入；空闲：用户消息直接发新回合、通知直接落库显示。
    fn queuePending(self: *AppState, kind: PendingKind, text: []const u8, display: bool) !void {
        if (text.len == 0) return;
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        self.pending_sends_mutex.lockUncancelable(self.io);
        if (self.pending_sends.items.len >= max_pending_sends) {
            self.pending_sends_mutex.unlock(self.io);
            self.allocator.free(owned);
            self.setToast("排队消息过多（上限 32 条），请稍候");
            return;
        }
        self.pending_sends.append(self.allocator, .{ .kind = kind, .text = owned }) catch {
            self.pending_sends_mutex.unlock(self.io);
            self.allocator.free(owned);
            return;
        };
        self.pending_sends_mutex.unlock(self.io);

        if (display) self.addUserMessage(text);
    }

    /// 系统通知：不触发生成，立即落库 + 显示（生成中则排队，由工具轮边界/轮尾消费）。
    /// 用于告知 AI 环境变化（如工作目录切换/回退），明文进历史供后续回合可见。
    /// 生成中：只入队、不上屏——由 worker 注入时的 .system_notice 事件负责
    /// 唯一一次上屏（灰色样式），保证"AI 看到的顺序 == 渲染顺序"。
    fn emitSystemNotice(self: *AppState, text: []const u8) void {
        if (text.len == 0) return;
        if (self.isStreaming() or self.isCompacting()) {
            // 生成中：排队（display=false：不上屏，避免与注入事件重复；
            // 也避免错误地走 user 样式）
            self.queuePending(PendingKind.notice, text, false) catch {};
            return;
        }
        // 空闲：立即落库 + 进历史 + 显示（不调 askAI）
        self.recordMessage("system", text, "", "", "", 0);
        self.addSystemNotice(text);
    }

    /// 系统通知的显示（暗淡灰色，与用户/AI 消息区分）
    fn addSystemNotice(self: *AppState, text: []const u8) void {
        if (text.len == 0) return;
        const owned = self.allocator.dupe(u8, text) catch return;
        self.messages.append(self.allocator, .{
            .content = owned,
            .style = .{ .fg = .dark_gray },
            .entry_kind = .text,
        }) catch {
            self.allocator.free(owned);
            return;
        };
        self.follow_tail = true;
    }

    /// 取走最早一条排队消息（无则 null；调用方负责释放）
    fn takeFirstPendingSend(self: *AppState) ?PendingSend {
        self.pending_sends_mutex.lockUncancelable(self.io);
        defer self.pending_sends_mutex.unlock(self.io);
        if (self.pending_sends.items.len == 0) return null;
        return self.pending_sends.orderedRemove(0);
    }

    /// 当前排队消息条数（会话切换提示用）
    fn pendingSendsCount(self: *AppState) usize {
        self.pending_sends_mutex.lockUncancelable(self.io);
        defer self.pending_sends_mutex.unlock(self.io);
        return self.pending_sends.items.len;
    }

    /// 把取出的排队消息放回队首（flush 拦截用）；失败则释放文本
    fn pushFrontPendingSend(self: *AppState, item: PendingSend) bool {
        self.pending_sends_mutex.lockUncancelable(self.io);
        defer self.pending_sends_mutex.unlock(self.io);
        self.pending_sends.insert(self.allocator, 0, item) catch {
            self.allocator.free(item.text);
            return false;
        };
        return true;
    }

    /// 清空排队消息并释放文本（会话切换 / 退出清理）
    fn clearPendingSends(self: *AppState) void {
        self.pending_sends_mutex.lockUncancelable(self.io);
        defer self.pending_sends_mutex.unlock(self.io);
        for (self.pending_sends.items) |p| self.allocator.free(p.text);
        self.pending_sends.clearRetainingCapacity();
        self.pending_work_dir_mutex.lockUncancelable(self.io);
        defer self.pending_work_dir_mutex.unlock(self.io);
        if (self.pending_work_dir) |p| self.allocator.free(p);
        self.pending_work_dir = null;
    }

    /// 一轮结束（正常/取消/失败）或压缩收尾后：若仍有排队消息，取最早一条作为新回合发出。
    /// 其余留在队列中，由下一回合的 worker 在工具轮次边界注入。
    /// 排队的压缩请求（生成中按的 /compact）若本轮直到结束都没碰到工具轮间隙
    /// （如单轮纯回答、被取消），在这里补执行，避免请求丢失。
    fn flushPendingSends(self: *AppState) void {
        if (!self.running) return;
        if (self.isStreaming() or self.isCompacting()) return;
        if (self.currentProvider() == null) return; // 无可用提供商：保留队列，待配置就绪
        if (self.compact_queued.swap(false, .acquire)) {
            const keep_override = self.compact_queued_keep.swap(0, .acquire);
            self.startCompaction(keep_override);
            if (self.isCompacting()) return; // 压缩期间不再发下一条
        }
        // 先消费队列头部的系统通知（不触发生成，落库+显示后继续取）；
        // 遇到用户消息则作为新回合发出（只发一条，其余留给下一轮工具边界）
        while (self.takeFirstPendingSend()) |item| {
            switch (item.kind) {
                .notice => {
                    defer self.allocator.free(item.text);
                    self.recordMessage("system", item.text, "", "", "", 0);
                    self.addSystemNotice(item.text);
                },
                .user => {
                    // 发送拦截（自动压缩关闭 + 估算 ≥90%）：消息放回队首保留，
                    // 等条件解除（手动压缩/打开自动压缩）后由下一次 flush 发出
                    if (self.contextLimitSendBlocked()) {
                        _ = self.pushFrontPendingSend(item);
                        self.notifyContextLimitBlocked();
                        return;
                    }
                    defer self.allocator.free(item.text);
                    self.askAI(item.text);
                    return;
                },
            }
        }
    }

    /// auto（硬编码）：思考结束后自动折叠正在流式的思考块。
    /// "思考结束"包括：正文开始、回合结束（工具轮）、整个请求收尾
    fn collapseStreamingThought(self: *AppState) void {
        const idx = self.streaming_msg_idx orelse return;
        if (idx >= self.messages.items.len) return;
        if (self.messages.items[idx].reasoning == null) return;
        setThoughtExpanded(self, idx, false, false);
    }

    /// 当前回合结束：保留有内容的消息，丢弃空回合
    fn closeCurrentTurn(self: *AppState) void {
        self.collapseStreamingThought();
        if (self.streaming_msg_idx) |idx| {
            if (idx < self.messages.items.len) {
                const msg = &self.messages.items[idx];
                if (msg.content.len == 0 and msg.reasoning == null) {
                    self.removeStreamingMessage();
                    return;
                }
            }
            self.streaming_msg_idx = null;
        }
    }

    /// 确保存在进行中的 assistant 消息（工具轮之间会重新创建）
    fn ensureStreamingMessage(self: *AppState) ?usize {
        if (self.streaming_msg_idx) |idx| {
            if (idx < self.messages.items.len) return idx;
        }
        self.messages.append(self.allocator, .{
            .content = "",
            .style = .{ .fg = .white },
            .md = null,
        }) catch return null;
        const idx = self.messages.items.len - 1;
        self.streaming_msg_idx = idx;
        // 诊断：记录流式消息创建时刻（回合开始后 ms）——增量是否"迟到最后才来"
        // （如网关/代理缓冲 SSE）可由本行与"回合结束"行的间隔判断
        if (self.stream_start_ms > 0) {
            const dt = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.stream_start_ms;
            Log.info(.stream, "流式消息创建（回合开始后 {d}ms）", .{dt});
        }
        // 锚点模型：新空消息在末尾，不影响锚点指向的视口内容
        return idx;
    }

    fn clearStreamEventsLocked(self: *AppState) void {
        for (self.stream_events.items) |ev| {
            if (ev.name.len > 0) self.allocator.free(ev.name);
            if (ev.text.len > 0) self.allocator.free(ev.text);
            if (ev.args.len > 0) self.allocator.free(ev.args);
            if (ev.payload.len > 0) self.allocator.free(ev.payload);
        }
        self.stream_events.clearRetainingCapacity();
    }

    /// 每帧取出增量与事件并检测结束状态
    fn pumpStream(self: *AppState) void {
        // 1) 内容增量（先于事件处理，保证显示顺序）
        var content: ?[]u8 = null;
        var reasoning: ?[]u8 = null;
        var events: std.ArrayListUnmanaged(StreamEvent) = .empty;
        self.stream_mutex.lockUncancelable(self.io);
        if (self.stream_buf.items.len > self.stream_consume_pos) {
            const slice = self.stream_buf.items[self.stream_consume_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                content = copy;
                self.stream_consume_pos = self.stream_buf.items.len;
            } else |_| {}
        }
        if (self.stream_reasoning_buf.items.len > self.stream_reasoning_pos) {
            const slice = self.stream_reasoning_buf.items[self.stream_reasoning_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                reasoning = copy;
                self.stream_reasoning_pos = self.stream_reasoning_buf.items.len;
            } else |_| {}
        }
        if (self.stream_events.items.len > 0) {
            events = self.stream_events;
            self.stream_events = .empty;
        }
        self.stream_mutex.unlock(self.io);

        self.applyStreamFrame(reasoning, content);
        if (reasoning) |c| self.allocator.free(c);
        if (content) |c| self.allocator.free(c);

        // 2) 事件：回合结束 / 工具调用
        if (events.items.len > 0) {
            for (events.items) |ev| {
                const block_kind = toolBlockKind(ev.name);
                switch (ev.kind) {
                    .turn_end => {
                        // 窗口化：把刚落库的 assistant 行 id 回填到当前显示消息，
                        // 使其滚出视口后可被卸载/重载（必须在 closeCurrentTurn 之前，
                        // 后者会清空 streaming_msg_idx）
                        if (ev.db_id != 0) {
                            if (self.streaming_msg_idx) |idx| {
                                if (idx < self.messages.items.len) {
                                    self.messages.items[idx].db_id = ev.db_id;
                                }
                            }
                        }
                        self.closeCurrentTurn();
                    },
                    .user_sent => self.setToast("排队消息已送达"),
                    .usage_update => {
                        // 服务端每轮真实用量：即时刷新上下文占用与缓存命中率
                        if (ev.usage.input_tokens > 0) {
                            self.last_usage = ev.usage;
                            self.context_usage = ev.usage;
                            self.usage_estimated = false;
                            // worker 当轮估算：中途压缩后显示立即正确（主线程历史要回合结束才重建）
                            self.worker_est = if (ev.est > 0) ev.est else null;
                        } else if (ev.est > 0) {
                            // 估算刷新（压缩完成时 worker 主动推）：真实账本已过期 → 清零，
                            // 显示立即切到压缩后的新估算（否则状态栏挂着压缩前的旧数）
                            self.last_usage = .{};
                            self.context_usage = .{};
                            self.usage_estimated = true;
                            self.worker_est = ev.est;
                        }
                    },
                    .system_notice => {
                        // 系统通知（worker 注入路径）：上屏。
                        // 落库与进历史已在 worker 侧完成（injectPendingSends → persistTranscriptEntry）
                        if (ev.text.len > 0) self.addSystemNotice(ev.text);
                    },
                    .work_dir_changed => {
                        // worker 的 cd 工具改了会话工作目录：同步到主线程（显示/后续回合）。
                        // 空文本 = worker 检测到目录失效并已回退（DB 已清空）：同步清内存，
                        // 避免帮助栏显示旧路径、下回合 heal 重复检测并重复通知。
                        if (ev.text.len > 0) {
                            self.replaceWorkDir(ev.text) catch {};
                        } else {
                            self.replaceWorkDir(&.{}) catch {};
                        }
                    },
                    .toast => {
                        // worker 侧请求的短提示（如排队压缩无内容可压）
                        if (ev.text.len > 0) self.setToast(ev.text);
                    },
                    .retry_start => {
                        // 丢弃失败尝试的部分显示（思考/正文），改为一行重试提示
                        self.removeStreamingMessage();
                        self.addStreamMessage(ev.text, .{ .fg = .dark_gray });
                    },
                    .tool_start => {
                        // bash/edit：先放一个只含标题的块（结果到达后追加正文）
                        const started = if (block_kind != null) self.beginToolBlock(ev.name, ev.args, block_kind.?) else false;
                        if (!started) {
                            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
                            defer arena_state.deinit();
                            const line = formatToolCallLine(arena_state.allocator(), ev.name, ev.args);
                            self.addStreamMessage(line, tool_call_style);
                            // 窗口化：调用行文本留一份（卸载后重载时恢复该行）
                            self.setLastToolHeader(line);
                        }
                    },
                    .tool_end => {
                        var handled = false;
                        if (block_kind) |kind| {
                            const body = if (ev.is_error) ev.text else ev.payload;
                            if (self.appendToolBlockBody(kind, body, ev.is_error)) handled = true;
                        }
                        // 非块工具：成功回填统计到调用行末尾；失败出红色错误行
                        if (!handled) {
                            if (ev.is_error) {
                                self.addToolNoteLine("↳ 失败 · {s}", .{ev.text}, .{ .fg = .red });
                            } else {
                                self.appendLastNoteSuffix(ev.text);
                            }
                        }
                        // 窗口化：工具行的 db_id 回填到刚处理的显示消息
                        // （块工具 → 块消息；非块工具 → 调用行/错误行）
                        if (ev.db_id != 0) {
                            if (block_kind != null) {
                                // 块：从末尾回找最近的块消息
                                var k: usize = self.messages.items.len;
                                while (k > 0) {
                                    k -= 1;
                                    const m = &self.messages.items[k];
                                    if (m.tool_block != null) {
                                        m.db_id = ev.db_id;
                                        break;
                                    }
                                    if (m.tool_block == null and m.user) break; // 越过了本轮
                                }
                            } else if (self.messages.items.len > 0) {
                                const m = &self.messages.items[self.messages.items.len - 1];
                                if (!m.user and m.md == null and m.tool_block == null) m.db_id = ev.db_id;
                            }
                        }
                    },
                }
                if (ev.name.len > 0) self.allocator.free(ev.name);
                if (ev.text.len > 0) self.allocator.free(ev.text);
                if (ev.args.len > 0) self.allocator.free(ev.args);
                if (ev.payload.len > 0) self.allocator.free(ev.payload);
            }
            events.deinit(self.allocator);
        }

        // 3) 状态检查：收尾后把仍未送达的排队消息作为新回合发出
        switch (self.streamStatus()) {
            .done, .canceled => {
                self.finalizeStream(null);
                self.flushPendingSends();
            },
            .failed => {
                self.finalizeStream(self.stream_error);
                self.flushPendingSends();
            },
            else => {},
        }
    }

    /// 应用一帧增量（可回放测试）：思考增量存在时**保持展开**；
    /// 仅"纯正文帧"才折叠思考块。
    /// 背景（2026-10-24 日志取证）：网关/代理会把多个 SSE chunk 缓冲后同帧到达，
    /// 某些回合"首块思考"与"首块正文"毫秒级相同——旧实现先应用思考（展开）再应用
    /// 正文（折叠），同帧内净效果 = 折叠且再也等不到 `first_reasoning`，思考全程不可见。
    fn applyStreamFrame(self: *AppState, reasoning: ?[]const u8, content: ?[]const u8) void {
        if (reasoning) |c| self.appendStreamReasoning(c);
        if (content) |c| self.appendStreamChunk(c);
        // 纯正文帧且尚未自动折叠过 → 折叠一次（"正文开始"信号）。
        // 同帧混合（reasoning+content）不折叠：思考仍在流，以展开收尾。
        if (content != null and reasoning == null) {
            const idx = self.streaming_msg_idx orelse return;
            if (idx >= self.messages.items.len) return;
            const msg = &self.messages.items[idx];
            if (msg.reasoning != null and !msg.thought_collapsed_once and msg.content.len > 0) {
                msg.thought_collapsed_once = true;
                setThoughtExpanded(self, idx, false, false);
            }
        }
    }

    fn appendStreamChunk(self: *AppState, chunk: []const u8) void {
        const idx = self.ensureStreamingMessage() orelse return;
        const msg = &self.messages.items[idx];

        const first_content = msg.content.len == 0;
        // 诊断：首块正文到达时刻（回合开始后 ms）——判断流式是否被上游/代理缓冲
        if (first_content and self.stream_start_ms > 0) {
            const dt = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.stream_start_ms;
            Log.info(.stream, "首块正文到达（回合开始后 {d}ms）", .{dt});
        }

        const joined = self.allocator.alloc(u8, msg.content.len + chunk.len) catch return;
        @memcpy(joined[0..msg.content.len], msg.content);
        @memcpy(joined[msg.content.len..], chunk);
        msg.setContent(self.allocator, joined);

        // 重新解析 Markdown（整段，KB 级内容足够快）
        if (msg.md) |old| md_mod.free(self.allocator, old);
        msg.md = md_mod.parse(self.allocator, joined, md_mod.default_styles) catch null;

        // 思考块的折叠由 applyStreamFrame 按"纯正文帧"裁决（同帧混合时不折叠）
    }

    fn appendStreamReasoning(self: *AppState, chunk: []const u8) void {
        const idx = self.ensureStreamingMessage() orelse return;
        const msg = &self.messages.items[idx];

        const first_reasoning = msg.reasoning == null;
        // 诊断：首块思考到达时刻（回合开始后 ms）
        if (first_reasoning and self.stream_start_ms > 0) {
            const dt = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.stream_start_ms;
            Log.info(.stream, "首块思考到达（回合开始后 {d}ms）", .{dt});
        }
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        if (msg.reasoning == null) msg.reasoning_start_ms = now;
        msg.reasoning_end_ms = now;

        const old: []const u8 = if (msg.reasoning) |r| r else "";
        const joined = self.allocator.alloc(u8, old.len + chunk.len) catch return;
        @memcpy(joined[0..old.len], old);
        @memcpy(joined[old.len..], chunk);
        if (old.len > 0) self.allocator.free(old);
        msg.reasoning = joined;

        // 思考增量到达 = 仍在思考：保持展开（幂等；同帧含正文时也以展开收尾）
        setThoughtExpanded(self, idx, true, false);
    }

    /// 收尾：join 线程、转录入历史、落库、清理共享状态（err 非空时显示错误）
    /// 把流缓冲里尚未消费的增量（正文/思考）搬进显示消息。
    /// 与 pumpStream 的区别：不处理事件、不做状态检查（避免从 finalizeStream
    /// 调用时递归），仅用于收尾前把最后一段增量补上。
    fn drainStreamBuffers(self: *AppState) void {
        var content: ?[]u8 = null;
        var reasoning: ?[]u8 = null;
        self.stream_mutex.lockUncancelable(self.io);
        if (self.stream_buf.items.len > self.stream_consume_pos) {
            const slice = self.stream_buf.items[self.stream_consume_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                content = copy;
                self.stream_consume_pos = self.stream_buf.items.len;
            } else |_| {}
        }
        if (self.stream_reasoning_buf.items.len > self.stream_reasoning_pos) {
            const slice = self.stream_reasoning_buf.items[self.stream_reasoning_pos..];
            if (self.allocator.dupe(u8, slice)) |copy| {
                reasoning = copy;
                self.stream_reasoning_pos = self.stream_reasoning_buf.items.len;
            } else |_| {}
        }
        self.stream_mutex.unlock(self.io);

        if (reasoning) |c| {
            self.appendStreamReasoning(c);
            self.allocator.free(c);
        }
        if (content) |c| {
            self.appendStreamChunk(c);
            self.allocator.free(c);
        }
    }

    fn finalizeStream(self: *AppState, err: ?ai.AIError) void {
        if (self.stream_thread) |t| {
            t.join();
            self.stream_thread = null;
        }

        // 线程结束后补搬一次缓冲尾部：把网络线程最后写入、主循环还没搬走的增量
        // （思考/正文）刷进显示消息，否则思考最后一段会被截。
        // 注意：不能调用 pumpStream()——finalizeStream 本身可能由 pumpStream 调用
        // （状态检查阶段），会无限递归；这里只做增量搬运。
        self.drainStreamBuffers();

        // 收尾前折叠最后一个思考块（最终回答可能没有正文，或思考中被取消）
        self.collapseStreamingThought();

        // 定格当前回合的思考时长与文本
        var reasoning_text: []const u8 = "";
        var reasoning_ms: i64 = 0;
        if (self.streaming_msg_idx) |idx| {
            if (idx < self.messages.items.len) {
                const msg = &self.messages.items[idx];
                if (msg.reasoning != null and msg.reasoning_ms == 0) {
                    msg.reasoning_ms = if (msg.reasoning_end_ms > msg.reasoning_start_ms)
                        msg.reasoning_end_ms - msg.reasoning_start_ms
                    else
                        0;
                }
                reasoning_text = if (msg.reasoning) |r| r else "";
                reasoning_ms = msg.reasoning_ms;
            }
        }

        // 转录 → 内存历史 + 落库（含工具交互）；每轮的思考挂在对应 assistant 消息上
        var error_detail: []const u8 = "";
        if (self.stream_job) |job| {
            // 必须在 job.deinit() 前复制出来（slice 指向 job arena）
            if (job.error_detail.len > 0) {
                error_detail = self.allocator.dupe(u8, job.error_detail) catch "";
            }

            var worker_persisted_max: i64 = 0;

            for (job.transcript.items) |entry| {
                const m = entry.msg;
                // 实时落库路径：worker 已写入，只补进主线程历史（避免重复写库）
                if (m.db_id != 0) {
                    if (m.db_id > worker_persisted_max) worker_persisted_max = m.db_id;
                    self.appendHistoryMessage(m);
                    continue;
                }
                // 工具调用 → JSON 文本落库
                var calls_json: []const u8 = "";
                var calls_buf: ?[]u8 = null;
                defer if (calls_buf) |b| self.allocator.free(b);
                if (m.tool_calls) |calls| {
                    if (toolCallsToJson(self.allocator, calls)) |json| {
                        calls_buf = json;
                        calls_json = json;
                    } else |_| {}
                }
                // 工具结果：取出渲染元数据（工具名 / diff 正文 / 错误标志）
                var t_name: []const u8 = "";
                var t_display: []const u8 = "";
                var t_error: i64 = 0;
                if (std.mem.eql(u8, m.role, "tool")) {
                    if (m.tool_call_id) |cid| {
                        for (job.tool_meta.items) |tm| {
                            if (std.mem.eql(u8, tm.id, cid)) {
                                t_name = tm.name;
                                t_display = tm.display;
                                t_error = if (tm.is_error) 1 else 0;
                                break;
                            }
                        }
                    }
                }
                const db_id = self.persistMessage(.{
                    .role = m.role,
                    .content = m.content,
                    .model = job.model,
                    .provider = job.provider_name,
                    .reasoning = entry.reasoning,
                    .reasoning_ms = entry.reasoning_ms,
                    .tool_calls = calls_json,
                    .tool_call_id = m.tool_call_id orelse "",
                    .tool_name = t_name,
                    .tool_display = t_display,
                    .is_error = t_error,
                    .input_tokens = @intCast(entry.usage.input_tokens),
                    .cached_tokens = @intCast(entry.usage.cached_tokens),
                    .output_tokens = @intCast(entry.usage.output_tokens),
                });
                if (db_id > worker_persisted_max) worker_persisted_max = db_id;
                var hist = m;
                hist.db_id = db_id;
                self.appendHistoryMessage(hist);
            }
            // worker 落库的行不算"外部写入"：同步游标，避免外部轮询把它们当新消息重复加载
            if (worker_persisted_max > self.last_seen_msg_id) self.last_seen_msg_id = worker_persisted_max;

            // 取消/出错时当前回合可能未入转录：用显示消息兜底落库。
            // has_final 只看"整回合有没有带正文的 assistant"——工具轮之后的那一轮
            // 中断时，前面轮次的正文会让它误判为已收尾。turn_flushed 精确标记
            // "当前轮是否已进转录"，据此判断是否需要兜底。
            if (!job.turn_flushed) {
                if (self.streaming_msg_idx) |idx| {
                    if (idx < self.messages.items.len) {
                        const content = self.messages.items[idx].content;
                        if (content.len > 0 or reasoning_text.len > 0) {
                            const fallback_id = self.persistMessage(.{
                                .role = "assistant",
                                .content = content,
                                .model = job.model,
                                .provider = job.provider_name,
                                .reasoning = reasoning_text,
                                .reasoning_ms = reasoning_ms,
                            });
                            // 窗口化：兜底落库的行 id 同样回填，使该消息可卸载/重载
                            if (fallback_id != 0) self.messages.items[idx].db_id = fallback_id;
                        }
                    }
                }
            }

            // 窗口化：最终轮（无工具调用，不会有 turn_end 事件）的 assistant 行 id
            // 回填——取转录里最后一条 assistant（其 db_id 由 persistTranscriptEntry
            // 或上面的批量落库写入）。必须在 closeCurrentTurn 前做。
            if (self.streaming_msg_idx) |idx| {
                if (idx < self.messages.items.len and self.messages.items[idx].db_id == 0) {
                    var k: usize = job.transcript.items.len;
                    while (k > 0) {
                        k -= 1;
                        const e = job.transcript.items[k];
                        if (std.mem.eql(u8, e.msg.role, "assistant") and e.msg.db_id != 0) {
                            self.messages.items[idx].db_id = e.msg.db_id;
                            break;
                        }
                    }
                }
            }
        }

        self.closeCurrentTurn();

        if (self.stream_job) |job| {
            const compacted_midturn = job.compacted_midturn;
            // 注意：上下文占用/缓存显示已由每轮 usage_update 事件实时刷新（round_usage），
            // 这里不再用累计值覆盖（累计是多轮求和，会虚高）。
            Log.info(.stream, "回合结束 status={s} in={d} out={d} cached={d} compacted={} err={s}", .{
                @tagName(self.streamStatus()),
                job.usage_input,
                job.usage_output,
                job.usage_cached,
                compacted_midturn,
                if (err) |e| @errorName(e) else "-",
            });
            // 上下文占用/缓存：保留最后一轮的真实值（usage_update 已写入）；
            // 仅兜底：若整个回合没收到过任何真实值（如首轮即失败），保持原样（0%）
            if (job.round_usage.input_tokens > 0) {
                self.last_usage = job.round_usage;
                self.context_usage = job.round_usage;
                self.usage_estimated = false; // 本轮真实用量（CLI 契约）
            }
            // usage 锚点：本轮最后一轮真实 usage + 其后增量，供下次估算使用。
            // 只认正常结束的回合：取消/失败时 history 可能含部分内容，用旧 usage 当锚点会低估
            const anchor_tokens: u64 = job.round_usage.input_tokens + job.round_usage.output_tokens;
            const anchor_ok = self.streamStatus() == .done and err == null and job.round_usage.input_tokens > 0;
            const anchor_key = modelIdentityKey(job.provider_name, job.model);
            job.deinit();
            self.stream_job = null;
            // 回合结束：停止输入框标题的计时（flushPendingSends 会为新回合重新落时间）
            self.stream_start_ms = -1;
            // 回合结束：worker 估算退场（主线程历史/锚点即将按 checkpoint 重建为权威口径）
            self.worker_est = null;
            // 工具循环中途压缩过：主线程历史按 checkpoint 重建（显示保持不变）
            if (compacted_midturn) {
                self.rebuildHistoryFromDb();
                self.usage_anchor_len = null; // 重建后的前缀与 round_usage 不对应
                self.usage_anchor_tokens = 0;
                self.usage_anchor_key = 0;
            } else if (anchor_ok) {
                self.usage_anchor_tokens = anchor_tokens;
                self.usage_anchor_len = self.history.items.len;
                self.usage_anchor_key = anchor_key;
            } else {
                self.usage_anchor_len = null;
                self.usage_anchor_tokens = 0;
                self.usage_anchor_key = 0;
            }
        }
        defer if (error_detail.len > 0) self.allocator.free(error_detail);

        self.stream_mutex.lockUncancelable(self.io);
        self.stream_buf.clearRetainingCapacity();
        self.stream_consume_pos = 0;
        self.stream_reasoning_buf.clearRetainingCapacity();
        self.stream_reasoning_pos = 0;
        self.clearStreamEventsLocked();
        self.stream_mutex.unlock(self.io);
        self.stream_error = null;
        self.setStreamStatus(.idle);

        // 回合无恙：检查是否需要批量折叠较早的工具输出（只动发给模型的 history，
        // DB 的 content 始终是全文，UI/导出不受影响）
        if (err == null) {
            _ = self.maybeFoldOldToolOutputs();
        }

        if (err) |e| {
            var err_buf: [256]u8 = undefined;
            const err_msg: []const u8 = if (e == error.StreamTruncated)
                "连接中断：响应流未正常结束，本次回复可能不完整（可重发消息重试）"
            else if (e == error.HttpsProxyUnsupported)
                "AI 请求失败：https 端点不能经代理（std 0.17 的 CONNECT 隧道会静默降级为明文，已拒绝）。请关闭设置页「AI 请求经代理」，或改用 http 端点"
            else if (error_detail.len > 0 and isContextOverflowText(error_detail))
                "AI 请求失败（上下文超限）：自动压缩恢复未成功（可 /compact 或换更大窗口模型）"
            else
                std.fmt.bufPrint(&err_buf, "AI 请求失败: {}", .{e}) catch "AI 请求失败";
            self.addMessage(err_msg, .{ .fg = .red });
            if (error_detail.len > 0) {
                // 只取首行、截断到 ~200 字符
                const nl = std.mem.indexOfScalar(u8, error_detail, '\n') orelse error_detail.len;
                var line = error_detail[0..nl];
                if (line.len > 200) {
                    var cut: usize = 200;
                    while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
                    line = line[0..cut];
                }
                var detail_buf: [512]u8 = undefined;
                const detail_msg = std.fmt.bufPrint(&detail_buf, "服务端返回: {s}", .{line}) catch "服务端返回错误详情";
                self.addMessage(detail_msg, .{ .fg = .dark_gray });
            }
            // 截断属瞬时网络/网关问题，配置检查清单不适用
            if (e != error.StreamTruncated) {
                self.addMessage("请检查: 1) 提供商服务是否已启动（如 LM Studio）/ 网络是否可用  2) API Key 是否正确  3) URL 与模型名称是否正确", .{ .fg = .dark_gray });
            }
        }
    }

    /// 折叠较早的工具输出（**仅面向 AI**）：只改发给模型的 history（content→stub），
    /// DB 的 `content` 始终是全文（`folded` 列记录已折，重启后按此重建 stub）；
    /// UI/导出始终用全文。返回折叠条数（0 = 未触发）。判定规则见 FoldScanner
    /// （回合保护/窗口/stub 边界），与 /context 的模拟共用同一实现，避免展示与实际不一致。
    fn maybeFoldOldToolOutputs(self: *AppState) usize {
        if (!self.config.fold_old_tool_outputs) return 0; // 设置页：折叠开关
        const db = if (self.db) |*d| d else return 0;
        if (self.history.items.len == 0) return 0;

        // 调用 id → 工具名（stub 文案用）
        const CallName = struct { id: []const u8, name: []const u8 };
        var calls = std.ArrayListUnmanaged(CallName).empty;
        defer calls.deinit(self.allocator);
        for (self.history.items) |m| {
            if (m.tool_calls) |cs| {
                for (cs) |c| calls.append(self.allocator, .{ .id = c.id, .name = c.name }) catch return 0;
            }
        }

        // 第一遍（从新到旧）：统计候选量与是否触发
        var scan = FoldScanner{};
        var i: usize = self.history.items.len;
        while (i > 0) {
            i -= 1;
            const m = self.history.items[i];
            if (scan.feed(m.role, m.content, m.db_id != 0, m.folded) == .stop) break;
        }
        if (!scan.result().triggered) return 0;

        // 第二遍：批量折叠（判定顺序与第一遍完全一致）
        var scan2 = FoldScanner{};
        var folded: usize = 0;
        var saved: usize = 0;
        var first_folded: ?usize = null; // 最小被折下标（=最早失效点）
        i = self.history.items.len;
        while (i > 0) {
            i -= 1;
            const m = &self.history.items[i];
            switch (scan2.feed(m.role, m.content, m.db_id != 0, m.folded)) {
                .stop => break,
                .skip => {},
                .candidate => {
                    const tool_name = blk: {
                        for (calls.items) |c| {
                            if (std.mem.eql(u8, c.id, m.tool_call_id orelse "")) break :blk c.name;
                        }
                        break :blk "tool";
                    };
                    // 落库：只置 folded 标记（content 保持全文，供导出/UI）
                    db.foldToolMessage(m.db_id) catch continue;
                    // history 换成 stub（仅本进程发给模型的副本）
                    var stub_buf: [192]u8 = undefined;
                    const stub = std.fmt.bufPrint(&stub_buf, "{s}：{s} 输出 {d} 字符。如需内容请重新调用该工具]", .{
                        fold_marker,
                        tool_name,
                        m.content.len,
                    }) catch continue;
                    const new_content = self.allocator.dupe(u8, stub) catch continue;
                    saved += m.content.len;
                    self.allocator.free(@constCast(m.content));
                    m.content = new_content;
                    folded += 1;
                    first_folded = i;
                },
            }
        }

        if (folded > 0) {
            // 折叠缩小了发往模型的真实前缀：锚点 token 数同步递减
            if (self.usage_anchor_len != null and saved > 0) {
                const cut: u64 = @intCast(estimateTokens(saved));
                self.usage_anchor_tokens -|= cut;
            }
            const prefix_tokens: usize = if (first_folded) |fi|
                estimateTokens(historyRequestBytesSlice(self.history.items[0..fi], self.currentCountsReasoning()))
            else
                0;
            Log.info(.fold, "折叠 {d} 条旧工具输出（约 {d}KB）；首折 idx={d}（其前约 {d} tokens，缓存预计自该处失效）", .{
                folded, saved / 1024, first_folded orelse 0, prefix_tokens,
            });
            var note_buf: [96]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "已折叠 {d} 条旧工具输出（约 {d}KB）", .{
                folded,
                saved / 1024,
            }) catch "";
            if (note.len > 0) self.setToast(note);
        }
        return folded;
    }

    fn freeModelSelectModels(self: *AppState) void {
        if (self.model_select_models.len > 0) {
            for (self.model_select_models) |m| {
                self.allocator.free(m.id);
            }
            self.allocator.free(self.model_select_models);
        }
        self.model_select_models = &.{};
    }

    // 拉取指定提供商的模型列表，成功后进入 provider_models 模式
    fn fetchModelsForProvider(self: *AppState, provider_idx: usize) bool {
        if (provider_idx >= self.config.providers.items.len) return false;
        const p = self.config.providers.items[provider_idx];

        var client = ai.AI.init(self.allocator, self.io, .{
            .api_key = self.resolvedApiKey(&p),
            .endpoint = p.endpoint,
            .model = self.config.current_model,
            .session_id = self.sessionUuid(),
            .behavior = config_mod.behavior(&p),
        });
        client.environ_map = self.aiEnviron();
        // 看门狗槽位：模型列表专用（菜单可在生成/压缩中打开，与流式请求可能并存；
        // 共用槽会互相覆盖句柄，故独立一套）
        client.watch_slot = .{
            .handle = &self.models_watch_handle,
            .last_data_ms = &self.models_watch_last_data_ms,
            .woken = &self.models_watch_woken,
            .mutex = &self.models_watch_mutex,
        };
        defer client.deinitClient();

        self.freeModelSelectModels();

        // 同步请求阻塞主线程：起专用看门狗线程（半开时超时唤醒；结束即 join）
        var wd_stop = std.atomic.Value(bool).init(false);
        const wd_thread = std.Thread.spawn(.{}, syncWatchdogLoop, .{ self, &wd_stop, WatchSlotKind.models }) catch null;
        defer {
            wd_stop.store(true, .release);
            if (wd_thread) |t| t.join();
        }

        const all_models = client.listModels() catch |err| {
            var err_buf: [256]u8 = undefined;
            const err_msg = std.fmt.bufPrint(&err_buf, "获取模型列表失败: {}", .{err}) catch "获取模型列表失败";
            self.addMessage(err_msg, .{ .fg = .red });
            if (err == error.InvalidApiKey) {
                self.addMessage("提示: API Key 可能不正确，按 Ctrl+E 编辑该提供商", .{ .fg = .yellow });
            } else {
                self.addMessage("该 API 可能不支持 /models 接口", .{ .fg = .dark_gray });
            }
            return false;
        };
        defer self.allocator.free(all_models);

        if (all_models.len == 0) {
            self.addMessage("未找到可用模型 (可能该 API 不支持 /models 接口)", .{ .fg = .yellow });
            return false;
        }

        const models_copy = self.allocator.alloc(ai.ModelInfo, all_models.len) catch {
            for (all_models) |m| {
                self.allocator.free(m.id);
            }
            return false;
        };
        @memcpy(models_copy, all_models);
        self.model_select_models = models_copy;
        self.model_select_provider = provider_idx;
        self.model_select_index = 0;
        self.model_view_start = 0;
        return true;
    }

    // 切换到指定提供商的模型
    fn selectModel(self: *AppState, provider_idx: usize, model_id: []const u8) void {
        if (provider_idx >= self.config.providers.items.len) return;
        if (model_id.len == 0) return;

        self.config.setCurrentModel(self.allocator, model_id);
        self.config.setCurrentProvider(self.allocator, self.config.providers.items[provider_idx].name);
        self.config.save(self.io, self.allocator);
        self.addRecentModel(provider_idx, model_id);
    }

    fn addRecentModel(self: *AppState, provider_idx: usize, model_id: []const u8) void {
        // 检查是否已存在
        for (0..self.model_select_recent_count) |i| {
            const e = self.model_select_recent[i];
            if (e.provider == provider_idx and std.mem.eql(u8, e.name[0..e.len], model_id)) {
                // 已存在，移到最前面
                if (i > 0) {
                    const temp = self.model_select_recent[i];
                    var j: usize = i;
                    while (j > 0) : (j -= 1) {
                        self.model_select_recent[j] = self.model_select_recent[j - 1];
                    }
                    self.model_select_recent[0] = temp;
                }
                return;
            }
        }
        // 添加新的，如果满了就移除最后一个
        if (self.model_select_recent_count >= 5) {
            var j: usize = 4;
            while (j > 0) : (j -= 1) {
                self.model_select_recent[j] = self.model_select_recent[j - 1];
            }
            self.model_select_recent_count = 4;
        }
        // 插入到最前面
        var j: usize = self.model_select_recent_count;
        while (j > 0) : (j -= 1) {
            self.model_select_recent[j] = self.model_select_recent[j - 1];
        }
        const copy_len = @min(model_id.len, 127);
        @memcpy(self.model_select_recent[0].name[0..copy_len], model_id[0..copy_len]);
        self.model_select_recent[0].len = copy_len;
        self.model_select_recent[0].provider = provider_idx;
        if (self.model_select_recent_count < 5) self.model_select_recent_count += 1;
    }

    fn providerFormActiveInput(self: *AppState) *TextInput(256) {
        return switch (self.provider_form_field) {
            0 => &self.provider_form_name,
            1 => &self.provider_form_url,
            2 => &self.provider_form_key,
            else => &self.provider_form_key_env,
        };
    }

    /// 复制当前表单字段的选区（成功后清选区）
    fn copyProviderFormSelection(self: *AppState) void {
        const input = self.providerFormActiveInput();
        const r = input.selectionRange() orelse return;
        const sel = input.value()[r[0]..r[1]];
        if (clipboard.setText(self.io, self.allocator, sel)) {
            var note_buf: [64]u8 = undefined;
            const note = std.fmt.bufPrint(&note_buf, "已复制 {d} 字符", .{sel.len}) catch "已复制";
            self.setToast(note);
        } else {
            self.setToast("复制到剪贴板失败");
        }
        input.sel_range = null;
    }

    /// 剪切当前表单字段的选区（先写剪贴板，成功后再删除）
    fn cutProviderFormSelection(self: *AppState) void {
        const input = self.providerFormActiveInput();
        const r = input.selectionRange() orelse return;
        const sel = input.value()[r[0]..r[1]];
        if (!clipboard.setText(self.io, self.allocator, sel)) {
            self.setToast("剪切到剪贴板失败");
            return;
        }
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "已剪切 {d} 字符", .{sel.len}) catch "已剪切";
        self.setToast(note);
        input.deleteRange(r[0], r[1]);
    }

    fn providerFormUpdateFocus(self: *AppState) void {
        self.provider_form_name.focused = self.provider_form_field == 0;
        self.provider_form_url.focused = self.provider_form_field == 1;
        self.provider_form_key.focused = self.provider_form_field == 2;
        self.provider_form_key_env.focused = self.provider_form_field == 3;
    }

    /// 预设表单：名称/地址来自预设，只读不可修改（仅新增时；编辑已有条目仍可改）
    fn providerFormLocked(self: *const AppState) bool {
        return self.provider_edit_index == null and self.providerFormPreset().len > 0;
    }

    fn providerFormNext(self: *AppState) void {
        var next = (self.provider_form_field + 1) % 4;
        // 只读表单跳过名称/地址两栏
        if (self.providerFormLocked() and next < 2) next = 2;
        self.provider_form_field = next;
        self.providerFormUpdateFocus();
    }

    fn providerFormPrev(self: *AppState) void {
        var prev = if (self.provider_form_field == 0) 3 else self.provider_form_field - 1;
        if (self.providerFormLocked() and prev < 2) prev = 3;
        self.provider_form_field = prev;
        self.providerFormUpdateFocus();
    }

    fn resetProviderForm(self: *AppState) void {
        self.provider_form_name.clear();
        self.provider_form_url.clear();
        self.provider_form_key.clear();
        self.provider_form_key_env.clear();
        self.provider_form_field = 0;
        self.provider_edit_index = null;
        self.provider_form_preset_len = 0;
        self.providerFormUpdateFocus();
    }

    fn providerFormPreset(self: *const AppState) []const u8 {
        return self.provider_form_preset[0..self.provider_form_preset_len];
    }

    fn setProviderFormPreset(self: *AppState, id: []const u8) void {
        const len = @min(id.len, self.provider_form_preset.len);
        @memcpy(self.provider_form_preset[0..len], id[0..len]);
        self.provider_form_preset_len = len;
    }

    fn setFormText(input: *TextInput(256), text: []const u8) void {
        input.clear();
        input.insertBytes(text);
    }

    /// 打开预设选择器（Ctrl+A / 列表项入口）
    fn startProviderAdd(self: *AppState) void {
        self.preset_select_index = 0;
        self.mode = .preset_select;
    }

    /// 选定预设后进入表单（preset 为 null 表示自定义）
    fn beginProviderFormWithPreset(self: *AppState, preset: ?*const config_mod.Preset) void {
        self.resetProviderForm();
        if (preset) |pr| {
            self.setProviderFormPreset(pr.id);
            setFormText(&self.provider_form_name, pr.id);
            setFormText(&self.provider_form_url, pr.endpoint);
            setFormText(&self.provider_form_key_env, pr.api_key_env);
            // 名称/地址只读：光标直接落在密钥栏
            self.provider_form_field = 2;
        }
        self.providerFormUpdateFocus();
        self.mode = .provider_add;
    }

    fn startProviderEdit(self: *AppState, provider_idx: usize) void {
        if (provider_idx >= self.config.providers.items.len) return;
        const p = self.config.providers.items[provider_idx];
        self.resetProviderForm();
        setFormText(&self.provider_form_name, p.name);
        setFormText(&self.provider_form_url, p.endpoint);
        setFormText(&self.provider_form_key, p.api_key);
        setFormText(&self.provider_form_key_env, p.api_key_env);
        self.setProviderFormPreset(p.preset);
        self.provider_edit_index = provider_idx;
        self.provider_form_field = 0;
        self.providerFormUpdateFocus();
        self.mode = .provider_add;
    }

    fn providerSpecFromForm(self: *const AppState, name: []const u8, url: []const u8, key: []const u8) config_mod.ProviderSpec {
        return .{
            .name = name,
            .endpoint = url,
            .api_key = key,
            .preset = self.providerFormPreset(),
            .api_key_env = self.provider_form_key_env.value(),
        };
    }

    fn saveProviderForm(self: *AppState) void {
        const name = self.provider_form_name.value();
        const url = self.provider_form_url.value();
        const key = self.provider_form_key.value();

        if (name.len == 0) {
            self.addMessage("提供商名称不能为空", .{ .fg = .red });
            self.provider_form_field = 0;
            self.providerFormUpdateFocus();
            return;
        }
        if (name.len > 64) {
            self.addMessage("提供商名称过长 (最多 64 字符)", .{ .fg = .red });
            return;
        }
        if (url.len == 0) {
            self.addMessage("API 地址不能为空", .{ .fg = .red });
            self.provider_form_field = 1;
            self.providerFormUpdateFocus();
            return;
        }

        // 编辑已有提供商
        if (self.provider_edit_index) |idx| {
            if (idx < self.config.providers.items.len) {
                if (self.providerNameExists(name, idx)) {
                    self.addMessage("已存在同名提供商", .{ .fg = .red });
                    self.provider_form_field = 0;
                    self.providerFormUpdateFocus();
                    return;
                }
                const was_current = self.isCurrentProvider(idx);
                if (!self.config.updateProvider(self.allocator, idx, self.providerSpecFromForm(name, url, key))) {
                    self.addMessage("内存分配失败", .{ .fg = .red });
                    return;
                }

                // 若重命名的是当前提供商，同步更新 current 引用
                if (was_current) {
                    self.config.setCurrentProvider(self.allocator, name);
                }

                self.config.save(self.io, self.allocator);

                // 光标定位到该提供商条目
                self.model_select_index = self.model_select_recent_count + idx;
                self.resetProviderForm();
                self.mode = .model_select;
                return;
            }
        }

        // 新增提供商
        if (self.providerNameExists(name, null)) {
            self.addMessage("已存在同名提供商", .{ .fg = .red });
            self.provider_form_field = 0;
            self.providerFormUpdateFocus();
            return;
        }
        if (!self.config.appendProvider(self.allocator, self.providerSpecFromForm(name, url, key))) {
            self.addMessage("添加提供商失败 (内存不足)", .{ .fg = .red });
            return;
        }

        // 若当前未选中任何提供商，则默认选中新添加的
        if (self.config.current_provider_name.len == 0) {
            self.config.setCurrentProvider(self.allocator, name);
        }

        self.config.save(self.io, self.allocator);

        // 光标定位到新添加的提供商条目
        self.model_select_index = self.model_select_recent_count + self.config.providers.items.len - 1;

        self.resetProviderForm();
        self.mode = .model_select;
    }

    /// 删除提供商（含当前项与最近模型引用的修正）
    fn deleteProviderAt(self: *AppState, idx: usize) void {
        if (idx >= self.config.providers.items.len) return;
        const was_current = self.isCurrentProvider(idx);
        const name_copy = self.allocator.dupe(u8, self.config.providers.items[idx].name) catch null;
        defer if (name_copy) |n| self.allocator.free(n);

        self.config.removeProvider(self.allocator, idx);

        // 最近使用列表：删除指向该项的条目，并修正后续下标
        pruneRecentProviderRefs(&self.model_select_recent, &self.model_select_recent_count, idx);

        if (was_current) {
            if (self.config.providers.items.len > 0) {
                self.config.setCurrentProvider(self.allocator, self.config.providers.items[0].name);
            } else {
                self.config.setCurrentProvider(self.allocator, "");
            }
        }

        // 光标位置修正（末项是"+ 添加提供商"）
        const total = self.model_select_recent_count + self.config.providers.items.len + 1;
        if (self.model_select_index >= total) self.model_select_index = total - 1;
        self.config.save(self.io, self.allocator);

        var sb: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&sb, "已删除提供商 {s}", .{name_copy orelse "?"}) catch "已删除提供商";
        self.addMessage(text, .{ .fg = .dark_gray });
    }

    fn isCtrlA(key: tui.KeyEvent) bool {
        if (!key.modifiers.ctrl) return false;
        return switch (key.code) {
            .char => |c| c == 1 or c == 'a' or c == 'A',
            else => false,
        };
    }

    fn isCtrlE(key: tui.KeyEvent) bool {
        if (!key.modifiers.ctrl) return false;
        return switch (key.code) {
            .char => |c| c == 5 or c == 'e' or c == 'E',
            else => false,
        };
    }

    fn handleModelSelectKey(self: *AppState, key: tui.KeyEvent) void {
        if (isCtrlA(key)) {
            self.startProviderAdd();
            return;
        }
        if (isCtrlE(key)) {
            // 编辑当前光标选中项所属的提供商
            if (self.model_select_index < self.model_select_recent_count) {
                const entry = self.model_select_recent[self.model_select_index];
                self.startProviderEdit(entry.provider);
            } else {
                const prov_idx = self.model_select_index - self.model_select_recent_count;
                self.startProviderEdit(prov_idx);
            }
            return;
        }

        const provider_count = self.config.providers.items.len;
        // 末项固定为「+ 添加提供商…」
        const total_items = self.model_select_recent_count + provider_count + 1;
        if (self.model_select_index >= total_items) {
            self.model_select_index = total_items - 1;
        }

        switch (key.code) {
            .up => {
                self.model_select_index = if (self.model_select_index == 0) total_items - 1 else self.model_select_index - 1;
            },
            .down => {
                self.model_select_index = if (self.model_select_index + 1 >= total_items) 0 else self.model_select_index + 1;
            },
            .delete => {
                // Del：删除光标所在的提供商（弹出确认对话框）
                if (self.model_select_index < self.model_select_recent_count) return;
                const prov_idx = self.model_select_index - self.model_select_recent_count;
                if (prov_idx >= provider_count) return;
                self.provider_confirm_index = prov_idx;
                self.confirm_stage = 1;
                self.confirm_yes = false; // 默认停在"否"
                self.mode = .provider_confirm;
            },
            .enter => {
                if (self.model_select_index < self.model_select_recent_count) {
                    const entry = self.model_select_recent[self.model_select_index];
                    self.selectModel(entry.provider, entry.name[0..entry.len]);
                    self.mode = .normal;
                } else if (self.model_select_index - self.model_select_recent_count >= provider_count) {
                    // 「+ 添加提供商…」
                    self.startProviderAdd();
                } else {
                    const prov_idx = self.model_select_index - self.model_select_recent_count;
                    if (self.fetchModelsForProvider(prov_idx)) {
                        self.mode = .provider_models;
                    }
                }
            },
            .esc => {
                self.closeMenu();
            },
            else => {},
        }
    }

    /// 预设选择器：Enter 选定并进入表单，末项为自定义
    fn handlePresetSelectKey(self: *AppState, key: tui.KeyEvent) void {
        const total = config_mod.presets.len + 1;
        if (self.preset_select_index >= total) self.preset_select_index = total - 1;

        switch (key.code) {
            .up => {
                self.preset_select_index = if (self.preset_select_index == 0) total - 1 else self.preset_select_index - 1;
            },
            .down => {
                self.preset_select_index = if (self.preset_select_index + 1 >= total) 0 else self.preset_select_index + 1;
            },
            .enter => {
                if (self.preset_select_index < config_mod.presets.len) {
                    self.beginProviderFormWithPreset(&config_mod.presets[self.preset_select_index]);
                } else {
                    self.beginProviderFormWithPreset(null);
                }
            },
            .esc => self.mode = .model_select,
            else => {},
        }
    }

    fn handleProviderConfirmKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .left, .right, .tab, .back_tab => {
                self.confirm_yes = !self.confirm_yes;
            },
            .enter => {
                if (!self.confirm_yes) {
                    // 选择"否" → 取消
                    self.provider_confirm_index = null;
                    self.confirm_stage = 0;
                    self.mode = .model_select;
                    return;
                }
                if (self.confirm_stage == 1) {
                    // 第一关通过，进入第二关（光标重新回到"否"）
                    self.confirm_stage = 2;
                    self.confirm_yes = false;
                } else {
                    self.deleteConfirmedProvider();
                }
            },
            .esc, .delete => {
                self.provider_confirm_index = null;
                self.confirm_stage = 0;
                self.mode = .model_select;
            },
            else => {},
        }
    }

    fn deleteConfirmedProvider(self: *AppState) void {
        const idx = self.provider_confirm_index orelse {
            self.confirm_stage = 0;
            self.mode = .model_select;
            return;
        };
        self.provider_confirm_index = null;
        self.deleteProviderAt(idx);
        self.confirm_stage = 0;
        self.mode = .model_select;
    }

    /// 压缩确认框（从 Esc 菜单进入；两关确认，参考删除会话/提供商的交互）
    fn handleCompactConfirmKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .left, .right, .tab, .back_tab => {
                self.confirm_yes = !self.confirm_yes;
            },
            .enter => {
                if (!self.confirm_yes) {
                    // 选择"否" → 返回上一级（菜单进的返帮助菜单，否则回主界面）
                    self.confirm_stage = 0;
                    self.closeMenu();
                    return;
                }
                if (self.confirm_stage == 1) {
                    // 第一关通过，进入第二关（光标重新回到"否"）
                    self.confirm_stage = 2;
                    self.confirm_yes = false;
                } else {
                    self.confirm_stage = 0;
                    self.menu_parent = null;
                    self.mode = .normal;
                    self.runCompactCommand(0);
                }
            },
            .esc, .delete => {
                // Esc 返回上一级（与删除会话确认框一致），而非关掉整个菜单
                self.confirm_stage = 0;
                self.closeMenu();
            },
            else => {},
        }
    }

    /// 恢复默认设置的确认框（两关确认，参考压缩确认交互；确认后返回设置页）
    fn handleSettingsResetConfirmKey(self: *AppState, key: tui.KeyEvent) void {
        switch (key.code) {
            .left, .right, .tab, .back_tab => self.confirm_yes = !self.confirm_yes,
            .enter => {
                if (!self.confirm_yes) {
                    self.confirm_stage = 0;
                    self.mode = .settings;
                    return;
                }
                if (self.confirm_stage == 1) {
                    self.confirm_stage = 2;
                    self.confirm_yes = false;
                } else {
                    self.confirm_stage = 0;
                    self.mode = .settings;
                    self.resetSettingsToDefaults();
                    self.setToast("已恢复默认设置");
                }
            },
            .esc, .delete => {
                self.confirm_stage = 0;
                self.mode = .settings;
            },
            else => {},
        }
    }

    /// 恢复设置页全部选项为默认值（取自 Config 字段默认；提供商/模型等不受影响）并即时保存
    fn resetSettingsToDefaults(self: *AppState) void {
        const a = self.allocator;
        const d = config_mod.Config{};
        self.config.max_output_tokens = d.max_output_tokens;
        self.config.setInterleavedMode(a, d.interleaved_mode);
        self.config.auto_compact = d.auto_compact;
        self.config.auto_compact_pct = d.auto_compact_pct;
        self.config.keep_recent_tokens = d.keep_recent_tokens;
        self.config.setCompactionThinking(a, d.compaction_thinking);
        self.config.summary_garbage_check = d.summary_garbage_check;
        self.config.compaction_retry = d.compaction_retry;
        self.config.setCompactionStripThinking(a, d.compaction_strip_thinking);
        self.config.fold_old_tool_outputs = d.fold_old_tool_outputs;
        self.config.setProxyUrl(a, config_mod.Config.proxy_default_url);
        self.config.proxy_for_ai = config_mod.Config.proxy_default_for_ai;
        self.config.proxy_allow_tools = config_mod.Config.proxy_default_allow_tools;
        self.config.allow_insecure_cert = d.allow_insecure_cert;
        self.rebuildProxyEnv();
        self.startProxyProbe();
        // 本会话立即生效
        self.auto_compact_pct = self.config.auto_compact_pct;
        self.keep_recent_tokens = self.config.keep_recent_tokens;
        self.config.save(self.io, self.allocator);
    }

    fn handleProviderModelsKey(self: *AppState, key: tui.KeyEvent) void {
        if (isCtrlE(key)) {
            self.startProviderEdit(self.model_select_provider);
            return;
        }
        if (isCtrlA(key)) {
            self.startProviderAdd();
            return;
        }

        const total = self.model_select_models.len;
        const visible = if (self.menu_visible_rows > 0) self.menu_visible_rows else 10;
        switch (key.code) {
            .up => {
                if (total > 0) {
                    self.model_select_index = if (self.model_select_index == 0) total - 1 else self.model_select_index - 1;
                    self.clampModelViewStart(visible);
                }
            },
            .down => {
                if (total > 0) {
                    self.model_select_index = if (self.model_select_index + 1 >= total) 0 else self.model_select_index + 1;
                    self.clampModelViewStart(visible);
                }
            },
            .enter => {
                if (self.model_select_index < total) {
                    const m = self.model_select_models[self.model_select_index];
                    self.selectModel(self.model_select_provider, m.id);
                    self.mode = .normal;
                }
            },
            .esc => {
                self.mode = .model_select;
                // 光标回到刚才查看的提供商条目
                const provider_count = self.config.providers.items.len;
                if (self.model_select_provider < provider_count) {
                    self.model_select_index = self.model_select_recent_count + self.model_select_provider;
                }
            },
            else => {},
        }
    }

    fn handleProviderAddKey(self: *AppState, key: tui.KeyEvent) void {
        // Ctrl 组合：U 清空 / A 全选 / X 剪切 / C 复制（与主输入框、重命名框一致）
        if (key.modifiers.ctrl) {
            switch (key.code) {
                .char => |c| {
                    if (c == 21 or c == 'u' or c == 'U') {
                        self.providerFormActiveInput().clear();
                        return;
                    }
                    if (c == 1 or c == 'a' or c == 'A') {
                        self.providerFormActiveInput().selectAll();
                        return;
                    }
                    if (c == 24 or c == 'x' or c == 'X') {
                        self.cutProviderFormSelection();
                        return;
                    }
                    if (c == 3 or c == 'c' or c == 'C') {
                        self.copyProviderFormSelection();
                        return;
                    }
                },
                else => {},
            }
        }
        switch (key.code) {
            .tab, .down => self.providerFormNext(),
            .back_tab, .up => self.providerFormPrev(),
            .enter => {
                if (self.provider_form_field < 3) {
                    self.providerFormNext();
                } else {
                    self.saveProviderForm();
                }
            },
            .esc => {
                self.resetProviderForm();
                self.mode = .model_select;
            },
            .char => |c| {
                // 有选区：输入即替换（TextInput.insertBytes 已内置处理，此处直接插入）
                if (c >= 0x20) self.providerFormActiveInput().insertCodepoint(c);
            },
            .backspace => self.providerFormActiveInput().deleteBackward(),
            .delete => self.providerFormActiveInput().deleteForward(),
            .left => {
                const input = self.providerFormActiveInput();
                if (!input.collapseSelection(false)) input.moveCursorLeft();
            },
            .right => {
                const input = self.providerFormActiveInput();
                if (!input.collapseSelection(true)) input.moveCursorRight();
            },
            .home => {
                const input = self.providerFormActiveInput();
                _ = input.collapseSelection(false);
                input.moveCursorHome();
            },
            .end => {
                const input = self.providerFormActiveInput();
                _ = input.collapseSelection(true);
                input.moveCursorEnd();
            },
            else => {},
        }
    }

    /// 发送拦截：自动压缩关闭且估算已达窗口 90% 时禁止发送（提示用户手动压缩/开自动压缩）
    fn contextLimitSendBlocked(self: *AppState) bool {
        if (self.config.auto_compact) return false;
        const window = self.contextWindowCurrent();
        if (window == 0) return false;
        const est: u64 = @intCast(self.estimateRequestTokens());
        return est * 100 >= window * 90;
    }

    /// 上限拦截提示：只上屏（addMessage = 显示层）——不入库、不进请求历史，不会发给 AI。
    /// 一次封锁只提示一条（limit_notice_active；封锁解除时由 refreshLimitNoticeFlag 复位）。
    fn notifyContextLimitBlocked(self: *AppState) void {
        if (self.limit_notice_active) return;
        self.limit_notice_active = true;
        self.addMessage("⚠ 上下文已达上限（约 90%）：消息未发送。如需继续，可手动 /compact 压缩，或到设置页把「自动压缩」打开。", .{ .fg = .red });
    }

    /// 封锁解除（估算回落/手动压缩/开自动压缩）时复位拦截提示标志（每帧调用；
    /// 标志位未置位时零成本，不计算估算）
    fn refreshLimitNoticeFlag(self: *AppState) void {
        if (self.limit_notice_active and !self.contextLimitSendBlocked()) {
            self.limit_notice_active = false;
        }
    }

    fn handleNormalKey(self: *AppState, key: tui.KeyEvent) void {
        // 任意按键打断拖动（保留选区）
        if (self.sel_dragging) self.stopDragging();

        // 记录事件间隔，用于识别粘贴产生的换行
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        const delta_ms = now_ms - self.last_key_ms;
        self.last_key_ms = now_ms;

        switch (key.code) {
            .char => |c| {
                // Ctrl 组合键：仅处理复制/剪切/全选，其余不插入字符
                if (key.modifiers.ctrl) {
                    switch (c) {
                        'c', 'C' => {
                            if (self.sel_active) self.copySelection();
                        },
                        // Ctrl+X (0x18)：剪切输入框选中内容
                        'x', 'X', 24 => {
                            if (self.sel_active) self.cutSelection();
                        },
                        'a', 'A' => self.selectAllInput(),
                        // Ctrl+Q：中断生成
                        17, 'q', 'Q' => self.cancelStream(),
                        else => {},
                    }
                    return;
                }
                // 有输入框选区时：输入即替换选中内容
                if (self.sel_active) {
                    if (self.sel_area == .input) {
                        self.deleteInputSelection();
                    } else {
                        self.clearSelection();
                    }
                }
                // Ctrl+J (LF) 视为换行；其余控制字符忽略
                if (c == '\n') {
                    self.input.insertCodepoint('\n');
                } else if (c >= 0x20) {
                    self.input.insertCodepoint(c);
                }
            },
            .enter => {
                if (self.sel_active) self.clearSelection();
                // Ctrl+Enter（或 Shift+Enter）插入换行
                if (key.modifiers.ctrl or key.modifiers.shift) {
                    self.input.insertCodepoint('\n');
                    return;
                }
                // 粘贴产生的换行：保持排版留在输入框
                if (isPasteNewline(delta_ms)) {
                    self.input.insertCodepoint('\n');
                    return;
                }
                const command = self.input.value();
                if (command.len > 0) {
                    // 指令：生成中默认忽略（压缩中照常执行，由各指令校验自身状态），
                    // 但**白名单指令**生成中也放行：
                    //   /cwd  —— 只改会话工作目录 + 排队系统通知，不干扰流式状态
                    //            （worker 在下一次工具执行前应用新目录）；
                    //   /help（含 h / ?）—— 只开主菜单，纯 UI，无副作用；
                    //   其余（/sessions、/models、/exit 等）仍拦截：生成中切换会与
                    //            worker 的落库/请求状态打架（保险方案）。
                    if (isCommandInput(command)) {
                        const cmd_name = firstToken(command[1..]);
                        const allowed_while_streaming = std.mem.eql(u8, cmd_name, "cwd") or
                            std.mem.eql(u8, cmd_name, "help") or
                            std.mem.eql(u8, cmd_name, "h") or
                            std.mem.eql(u8, cmd_name, "?");
                        if (!self.isStreaming() or allowed_while_streaming) {
                            self.handleInput(command);
                            self.input.clear();
                        } else {
                            self.setToast("生成中：该指令暂不可用（可先用 Ctrl+Q 中断）");
                        }
                        return;
                    }
                    // 上下文达上限（自动压缩关闭 + 估算 ≥90%）：拦截发送；
                    // 提示仅上屏（不入库、不进请求历史，不会发给 AI），输入框内容保留
                    if (self.contextLimitSendBlocked()) {
                        self.notifyContextLimitBlocked();
                        return;
                    }
                    // 生成/压缩中：排队，稍后在工具轮次边界注入或本轮结束后发出
                    if (self.isStreaming() or self.isCompacting()) {
                        self.queuePendingSend(command);
                        self.input.clear();
                        return;
                    }
                    // 常规发送：消息回显到聊天区（竖条代替旧前缀）
                    self.addUserMessage(command);
                    self.handleInput(command);
                    self.input.clear();
                }
            },
            .backspace => {
                if (self.sel_active and self.sel_area == .input) {
                    self.deleteInputSelection();
                } else {
                    if (self.sel_active) self.clearSelection();
                    self.input.deleteBackward();
                }
            },
            .delete => {
                if (self.sel_active and self.sel_area == .input) {
                    self.deleteInputSelection();
                } else {
                    if (self.sel_active) self.clearSelection();
                    self.input.deleteForward();
                }
            },
            .left => {
                if (!self.collapseInputSelection(false)) self.input.moveCursorLeft();
            },
            .right => {
                if (!self.collapseInputSelection(true)) self.input.moveCursorRight();
            },
            .home => {
                if (self.sel_active and self.sel_area == .input) self.clearSelection();
                self.input.moveCursorLineHome();
            },
            .end => {
                if (self.sel_active and self.sel_area == .input) self.clearSelection();
                self.input.moveCursorLineEnd();
            },
            .up => {
                // 有选区先折叠到左边缘（主流编辑器语义），再上移
                _ = self.collapseInputSelection(false);
                // 仅移动输入光标（聊天滚动用 PageUp/PageDown）
                _ = self.input.moveCursorVert(self.input_wrap_width, true);
            },
            .down => {
                _ = self.collapseInputSelection(true);
                _ = self.input.moveCursorVert(self.input_wrap_width, false);
            },
            .page_up => {
                self.scrollUp(@max(self.messagePageRows() / 2, 1));
            },
            .page_down => {
                self.scrollDown(@max(self.messagePageRows() / 2, 1));
            },
            .esc => {
                // 有选中内容时先清除选区；否则打开主菜单
                if (self.sel_active) {
                    self.clearSelection();
                } else {
                    self.menu_parent = null;
                    self.help_select_index = 0;
                    self.mode = .help_select;
                }
            },
            else => {},
        }
    }
};

// ── 无界面 CLI（脚本/自动化测试驱动同一套 agent 逻辑）──

// ── CLI 参数解析与输出辅助在 cli_args.zig（别名保持调用点不变）──
const cli_usage = cli.cli_usage;
const CliOptions = cli.CliOptions;
const isCliCommand = cli.isCliCommand;
const cliWriteStdout = cli.cliWriteStdout;
const cliWriteStderr = cli.cliWriteStderr;
const parseCliArgs = cli.parseCliArgs;
const cliJsonWrite = cli.cliJsonWrite;
/// CLI 默认路径解析：显式参数优先；否则数据目录（exe 旁 data\）内；再否则 cwd 相对（旧行为）。
/// 总是返回新分配的内存（调用方负责释放；分配失败返回 null）。
fn cliResolveDefaultPath(allocator: Allocator, io: Io, explicit: []const u8, sub: []const u8) ?[]u8 {
    if (explicit.len > 0) return allocator.dupe(u8, explicit) catch null;
    const data = paths.resolveDataDir(io, allocator) orelse return allocator.dupe(u8, sub) catch null;
    defer allocator.free(data.path);
    return paths.join(allocator, data.path, sub) catch null;
}

test "CLI 默认路径：显式参数原样返回；默认指向 exe 旁数据目录" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    // 显式指定：原样返回（不解析数据目录）
    const explicit = cliResolveDefaultPath(std.testing.allocator, io, "my.db", "skynet.db").?;
    defer std.testing.allocator.free(explicit);
    try std.testing.expectEqualStrings("my.db", explicit);

    // 未指定：数据目录内 skynet.db（测试环境 exe 在 zig-out/bin → ...\data\skynet.db）
    const resolved = cliResolveDefaultPath(std.testing.allocator, io, "", "skynet.db").?;
    defer std.testing.allocator.free(resolved);
    try std.testing.expect(std.mem.endsWith(u8, resolved, "skynet.db"));
    // 在测试进程下 exe 路径可得 → 应指向 data 子目录；否则退回相对名
    if (std.mem.indexOf(u8, resolved, "data") != null) {
        try std.testing.expect(std.fs.path.isAbsolute(resolved));
    } else {
        try std.testing.expectEqualStrings("skynet.db", resolved);
    }
}

fn cliOpenDb(allocator: Allocator, io: Io, db_path: []const u8) ?db_mod.Db {
    const path = allocator.dupeSentinel(u8, db_path, 0) catch return null;
    defer allocator.free(path);
    return db_mod.Db.openFile(allocator, io, path) catch |e| {
        if (e == error.SchemaVersionMismatch) {
            if (db_mod.probeVersionMismatch(allocator, io, path)) |mm| {
                var buf: [320]u8 = undefined;
                const msg = if (mm.db_version >= db_mod.Db.migration_min_version)
                    std.fmt.bufPrint(&buf, "数据库 schema 版本可迁移（库 v{d} < 程序 v{d}）：请在交互终端中启动 TUI 以确认迁移（会先整库备份）\n", .{ mm.db_version, mm.program_version }) catch ""
                else
                    std.fmt.bufPrint(&buf, "数据库 schema 版本过旧（库 v{d}，最低支持 v{d}）：已拒绝打开（不迁移、不删除；详见日志）\n", .{ mm.db_version, db_mod.Db.migration_min_version }) catch "";
                cliWriteStderr(io, msg);
            } else {
                cliWriteStderr(io, "数据库 schema 版本与程序不符：已拒绝打开（不迁移、不删除；详见日志）\n");
            }
        } else if (db_mod.Db.isMigrationError(e)) {
            var buf: [512]u8 = undefined;
            const backup = db_mod.Db.lastMigrateBackup();
            const msg = if (backup.len > 0)
                std.fmt.bufPrint(&buf, "数据库迁移失败（详见日志）；迁移前备份保留在 {s}，可手动恢复\n", .{backup}) catch "数据库迁移失败（详见日志）\n"
            else
                "数据库迁移失败（详见日志）\n";
            cliWriteStderr(io, msg);
        }
        return null;
    };
}

/// 会话解析结果：新建 / 已存在 / 不存在 / 参数非法
const SessionResolution = union(enum) {
    existing: i64,
    created: i64,
    not_found,
    invalid,
};

/// 解析会话参数：-new 强制新建；数字需存在；latest/空 取最近（create_if_missing 时没有则新建）
fn cliResolveSessionEx(db: *db_mod.Db, opt: CliOptions, create_if_missing: bool) SessionResolution {
    if (opt.new_session) {
        const id = db.createSession(opt.title) catch return .invalid;
        return .{ .created = id };
    }
    if (opt.session.len == 0 or std.mem.eql(u8, opt.session, "latest")) {
        if (db.latestSession() catch null) |s| return .{ .existing = s.id };
        if (!create_if_missing) return .not_found;
        const id = db.createSession(opt.title) catch return .invalid;
        return .{ .created = id };
    }
    const id = std.fmt.parseInt(i64, opt.session, 10) catch return .invalid;
    const exists = db.sessionExists(id) catch return .invalid;
    if (!exists) return .not_found;
    return .{ .existing = id };
}

fn cliPrintHelp(io: Io, to_stderr: bool) void {
    if (to_stderr) cliWriteStderr(io, cli_usage) else cliWriteStdout(io, cli_usage);
}

fn cmdSessions(allocator: Allocator, io: Io, opt: CliOptions) u8 {
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    var db = cliOpenDb(allocator, io, db_path) orelse {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    };
    defer db.deinit();

    const rows = db.listSessions() catch {
        cliWriteStderr(io, "读取会话列表失败\n");
        return 4;
    };

    if (opt.json) {
        const JRow = struct {
            id: i64,
            title: []const u8,
            messages: i64,
            last_active_at: i64,
        };
        var list = std.ArrayListUnmanaged(JRow).empty;
        defer list.deinit(allocator);
        for (rows) |r| list.append(allocator, .{
            .id = r.id,
            .title = r.title,
            .messages = r.msg_count,
            .last_active_at = r.last_active_at,
        }) catch {};
        const json = cliJsonWrite(allocator, list.items) catch {
            cliWriteStderr(io, "JSON 序列化失败\n");
            return 4;
        };
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
        return 0;
    }

    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var buf: [640]u8 = undefined;
    for (rows) |r| {
        var tb: [64]u8 = undefined;
        const rel = formatRelativeTime(&tb, now, r.last_active_at);
        const title = if (r.title.len > 0) r.title else "(未命名)";
        const line = std.fmt.bufPrint(&buf, "{d}\t{s}\t{d} 条\t{s}\n", .{ r.id, title, r.msg_count, rel }) catch continue;
        cliWriteStdout(io, line);
    }
    return 0;
}

fn cmdMessages(allocator: Allocator, io: Io, opt: CliOptions) u8 {
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    var db = cliOpenDb(allocator, io, db_path) orelse {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    };
    defer db.deinit();

    const sid = switch (cliResolveSessionEx(&db, opt, false)) {
        .existing, .created => |id| id,
        .not_found => {
            cliWriteStderr(io, "没有可用会话（可用 -session <id|latest> 指定）\n");
            return 4;
        },
        .invalid => {
            cliWriteStderr(io, "会话参数无效\n");
            return 2;
        },
    };
    const all = db.loadMessages(sid) catch {
        cliWriteStderr(io, "读取消息失败\n");
        return 4;
    };
    const rows = if (opt.limit > 0 and all.len > opt.limit) all[all.len - opt.limit ..] else all;

    if (opt.json) {
        const JRow = struct {
            id: i64,
            role: []const u8,
            content: []const u8,
            reasoning: []const u8,
            tool_name: []const u8,
            tool_call_id: []const u8,
            tool_calls: []const u8,
            is_error: i64,
        };
        var list = std.ArrayListUnmanaged(JRow).empty;
        defer list.deinit(allocator);
        for (rows) |r| list.append(allocator, .{
            .id = r.id,
            .role = r.role,
            .content = r.content,
            .reasoning = r.reasoning,
            .tool_name = r.tool_name,
            .tool_call_id = r.tool_call_id,
            .tool_calls = r.tool_calls,
            .is_error = r.is_error,
        }) catch {};
        const json = cliJsonWrite(allocator, list.items) catch {
            cliWriteStderr(io, "JSON 序列化失败\n");
            return 4;
        };
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
        return 0;
    }

    var buf: [2048]u8 = undefined;
    for (rows) |r| {
        var content = r.content;
        if (std.mem.indexOfScalar(u8, content, '\n')) |nl| content = content[0..nl];
        if (content.len > 300) {
            var cut: usize = 300;
            while (cut > 0 and (content[cut] & 0xC0) == 0x80) cut -= 1;
            content = content[0..cut];
        }
        const who = if (r.tool_name.len > 0) r.tool_name else r.role;
        const line = std.fmt.bufPrint(&buf, "#{d} [{s}] {s}\n", .{ r.id, who, content }) catch continue;
        cliWriteStdout(io, line);
    }
    return 0;
}

fn cmdNew(allocator: Allocator, io: Io, opt: CliOptions) u8 {
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    var db = cliOpenDb(allocator, io, db_path) orelse {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    };
    defer db.deinit();

    const sid = db.createSession(opt.title) catch {
        cliWriteStderr(io, "新建会话失败\n");
        return 4;
    };

    if (opt.json) {
        const J = struct { session_id: i64, title: []const u8 };
        const json = cliJsonWrite(allocator, J{ .session_id = sid, .title = opt.title }) catch return 4;
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
    } else {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d}\n", .{sid}) catch return 4;
        cliWriteStdout(io, line);
    }
    return 0;
}

/// 过程输出：工具活动行 +（--stream 时）正文增量，全部走 stderr
const CliProgress = struct {
    quiet: bool = false,
    stream: bool = false,
    show_tools: bool = true,
    printed_msgs: usize = 0,
    streamed_len: usize = 0,

    fn isToolActivity(m: Message) bool {
        if (m.tool_block != null) return true;
        return std.mem.startsWith(u8, m.content, "→ ") or
            std.mem.startsWith(u8, m.content, "↳ ") or
            std.mem.startsWith(u8, m.content, "⚙");
    }

    fn tick(self: *CliProgress, state: *AppState) void {
        if (self.quiet) return;
        const io = state.io;

        if (self.stream) {
            if (state.streaming_msg_idx) |idx| {
                if (idx < state.messages.items.len) {
                    const m = state.messages.items[idx];
                    if (m.content.len > self.streamed_len) {
                        cliWriteStderr(io, m.content[self.streamed_len..]);
                        self.streamed_len = m.content.len;
                    }
                }
            }
        }

        if (!self.show_tools) {
            // 只推进游标，不打印
            while (self.printed_msgs < state.messages.items.len) {
                if (state.streaming_msg_idx == self.printed_msgs) break;
                self.printed_msgs += 1;
            }
            return;
        }

        while (self.printed_msgs < state.messages.items.len) : (self.printed_msgs += 1) {
            const i = self.printed_msgs;
            const m = state.messages.items[i];
            // 正在流式的 assistant 消息由 --stream 通道负责（或最终答案单独输出）
            if (state.streaming_msg_idx == i) break;
            if (!isToolActivity(m)) continue;
            var first = m.content;
            if (std.mem.indexOfScalar(u8, first, '\n')) |nl| first = first[0..nl];
            if (first.len > 300) {
                var cut: usize = 300;
                while (cut > 0 and (first[cut] & 0xC0) == 0x80) cut -= 1;
                first = first[0..cut];
            }
            var buf: [512]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "{s}\n", .{first}) catch continue;
            cliWriteStderr(io, line);
        }
    }
};

/// 压缩提示文案（TUI 的 summary 气泡标题与压缩命令结果共用）
fn formatCompactionNotice(buf: []u8, compacted_count: usize, summary_len: usize, tokens_before: usize) []const u8 {
    var nb: [24]u8 = undefined;
    if (compacted_count > 0) {
        return std.fmt.bufPrint(buf, "▣ 上下文已压缩（{d} 条消息已摘要） · 摘要 {d} 字节 · 压缩前约 {s} tok", .{
            compacted_count,
            summary_len,
            formatCount(&nb, @intCast(tokens_before)),
        }) catch "▣ 上下文已压缩";
    }
    return std.fmt.bufPrint(buf, "▣ 上下文已压缩 · 摘要 {d} 字节 · 压缩前约 {s} tok", .{
        summary_len,
        formatCount(&nb, @intCast(tokens_before)),
    }) catch "▣ 上下文已压缩";
}

/// 压缩结果（errDetail 供 CLI/TUI 展示服务端错误详情）
const CompactionOutcome = struct {
    compacted: bool = false,
    summarized_messages: usize = 0,
    summary_len: usize = 0,
    tokens_before: usize = 0,
    tail_start_id: i64 = 0,
    err: ?[]const u8 = null,
    err_detail_len: usize = 0,
    err_detail_buf: [256]u8 = undefined,

    fn errDetail(self: *const CompactionOutcome) []const u8 {
        return self.err_detail_buf[0..self.err_detail_len];
    }
};

const SummaryCollector = struct {
    allocator: Allocator,
    io: Io = undefined,
    list: std.ArrayListUnmanaged(u8) = .empty,
    /// 摘要生成过程中的思考内容（落库供重载显示；不进模型历史）
    reasoning: std.ArrayListUnmanaged(u8) = .empty,
    reasoning_start_ms: i64 = 0,
    reasoning_end_ms: i64 = 0,
    /// 非空时把增量同时回传主线程渲染（worker 路径；手动压缩与中途压缩共用）
    stream_app: ?*AppState = null,
    /// 摘要正文垃圾扫描（增量；与落库前校验同一实现）：命中 ≥3 → 早停
    scanner: context_mod.SummaryScanner = .{},
    /// 早停信号（指向摘要请求 client 的 abort_requested；null = 不早停）
    abort_flag: ?*std.atomic.Value(bool) = null,
    /// 摘要垃圾审核（设置页）：false = 不扫描、不早停
    garbage_check: bool = true,

    fn deinit(self: *SummaryCollector) void {
        self.list.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
    }

    /// 思考耗时（毫秒；定格用）
    fn reasoningMs(self: *const SummaryCollector) i64 {
        if (self.reasoning_end_ms > self.reasoning_start_ms) return self.reasoning_end_ms - self.reasoning_start_ms;
        return 0;
    }

    fn cb(ctx: *anyopaque, kind: ai.DeltaKind, delta: []const u8) void {
        const self: *SummaryCollector = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .content => {
                self.list.appendSlice(self.allocator, delta) catch {};
                // 流式垃圾早停：与落库前校验同一扫描器；命中 → 掐流（最终裁决仍走落库前校验）
                // 受"摘要垃圾审核"设置控制（关 = 不扫描、不早停）
                if (self.garbage_check) {
                    self.scanner.feed(delta);
                    if (self.scanner.isGarbage()) {
                        if (self.abort_flag) |a| a.store(true, .release);
                    }
                }
            },
            .reasoning => {
                const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
                if (self.reasoning.items.len == 0) self.reasoning_start_ms = now;
                self.reasoning_end_ms = now;
                self.reasoning.appendSlice(self.allocator, delta) catch {};
            },
        }
        // 异步/中途路径：同一块增量流式回传主线程（渲染与手动 /compact 一致）
        if (self.stream_app) |app| {
            app.compact_mutex.lockUncancelable(app.io);
            defer app.compact_mutex.unlock(app.io);
            switch (kind) {
                .content => app.compact_buf.appendSlice(app.allocator, delta) catch {},
                .reasoning => app.compact_reasoning_buf.appendSlice(app.allocator, delta) catch {},
            }
        }
    }
};

/// 一次压缩任务（同步/异步共用）：持有历史快照与结果
const CompactionPlan = struct {
    app: *AppState,
    arena: *std.heap.ArenaAllocator,
    io: Io,
    /// true = 在 worker 线程执行（需要自建 DB 连接并流式回传）
    async: bool,
    db_path: [:0]const u8 = "",
    session_id: i64 = 0,
    endpoint: []const u8 = "",
    api_key: []const u8 = "",
    model: []const u8 = "",
    provider_name: []const u8 = "",
    behavior: config_mod.Behavior = .{},
    /// 压缩时思考档（设置页）："" = follow（跟随会话）；否则为指定档（已按模型钳制）
    compaction_effort: []const u8 = "",
    /// 摘要垃圾审核（设置页）
    summary_garbage_check: bool = true,
    /// 压缩失败重试（设置页）
    compaction_retry: bool = true,
    /// 压缩时剥离思考（设置页）
    compaction_strip_thinking: StripThinkingMode = .always,
    environ_map: ?*const std.process.Environ.Map = null,
    history: []ai.Message = &.{},
    /// 本计划所属模型是否回传思考（决定保留区选择/记录估算是否计入 reasoning）
    counts_reasoning: bool = false,
    keep_tokens: usize = 0,

    // 结果
    compacted: bool = false,
    summarized: usize = 0,
    summary_len: usize = 0,
    tokens_before: usize = 0,
    tail_start_id: i64 = 0,
    err: ?[]const u8 = null,
    err_detail_len: usize = 0,
    err_detail_buf: [256]u8 = undefined,

    fn deinit(self: *CompactionPlan) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        allocator.destroy(self);
    }
};

/// 执行压缩计划：选区间 → 摘要请求 → 摘要消息入库 + checkpoint 落库
fn compactionExecute(plan: *CompactionPlan) void {
    const app = plan.app;

    // 数据库连接：同步用主连接；异步在 worker 自建
    var local_db: ?db_mod.Db = null;
    const db: *db_mod.Db = if (plan.async) blk: {
        local_db = db_mod.Db.openFile(app.allocator, plan.io, plan.db_path) catch {
            plan.err = "数据库不可用";
            return;
        };
        break :blk &local_db.?;
    } else (if (app.db) |*d| d else {
        plan.err = "数据库不可用";
        return;
    });
    defer if (local_db) |*d| d.deinit();

    const range = selectCompactionRange(plan.history, plan.keep_tokens * 4, plan.counts_reasoning) orelse return;
    const prev_summary: []const u8 = if (range.summarize_start > 1 and
        isCheckpointMessage(plan.history[range.summarize_start - 1]))
        plan.history[range.summarize_start - 1].content
    else
        "";
    const built = buildBudgetedCompactionPayload(plan.arena.allocator(), plan.history, range, prev_summary, app.contextWindowCurrent(), .{ .include_thinking = plan.compaction_strip_thinking != .always }) catch {
        plan.err = "构建摘要输入失败";
        return;
    };
    var payload = built.payload;
    var payload_thinking = built.include_thinking;
    Log.info(.compact, "摘要输入 {d} 字节（预算 {d}）：{s}{s}{s}（丢最老 {d} 条）", .{
        payload.len,
        compactionPayloadBudgetBytes(app.contextWindowCurrent()),
        if (built.include_thinking) "带思考" else "剥思考",
        if (built.hard_truncated) " · 加狠截断" else "",
        if (built.dropped_messages > 0) " · 从最老端丢消息" else "",
        built.dropped_messages,
    });

    // 摘要请求：一次性路由 id + 不写 prompt cache（避免污染正式会话缓存）
    var seed: [16]u8 = undefined;
    std.Io.random(plan.io, &seed);
    const fresh_hex = std.fmt.bytesToHex(seed, .lower);
    var beh = plan.behavior;
    beh.cache_key = false;
    beh.retention = .none;
    // 压缩时思考档（设置页；"" = follow）
    if (plan.compaction_effort.len > 0) beh.reasoning_effort = plan.compaction_effort;
    var client = ai.AI.init(app.allocator, plan.io, .{
        .api_key = plan.api_key,
        .endpoint = plan.endpoint,
        .model = plan.model,
        .session_id = &fresh_hex,
        .behavior = beh,
    });
    client.environ_map = plan.environ_map;
    // 看门狗槽位：手动压缩（异步 worker）与同步压缩共用（与流式请求时间上互斥）
    client.watch_slot = .{
        .handle = &app.stream_watch_handle,
        .last_data_ms = &app.stream_watch_last_data_ms,
        .woken = &app.stream_watch_woken,
        .mutex = &app.stream_watch_mutex,
    };
    defer client.deinitClient();

    var msgs = [_]ai.Message{
        .{ .role = "system", .content = compaction_system_prompt },
        .{ .role = "user", .content = payload },
    };
    var collector = SummaryCollector{
        .allocator = app.allocator,
        .io = plan.io,
        .stream_app = if (plan.async) app else null,
        .abort_flag = &client.abort_requested,
        .garbage_check = plan.summary_garbage_check,
    };
    defer collector.deinit();
    // 断连自动重试（与主流请求同一策略：网络错误/流截断/服务端瞬时故障，
    // 上限 stream_retry_max 次；重试丢弃失败尝试的摘要产出与流式气泡）
    var attempt: u32 = 0;
    var garbage_retries: u32 = 0;
    var retry_hint: []const u8 = "";
    while (true) {
        client.streamMessage(&msgs, &.{}, &app.compact_cancel, &collector, SummaryCollector.cb, null) catch |e| {
            if (!streamErrorRetryable(e) or attempt >= stream_retry_max or app.compact_cancel.load(.acquire)) {
                // 第 2 层兜底：首试带思考、重试耗尽仍失败 → 剥思考重建后重试一次
                if (payload_thinking and e != error.Canceled and !app.compact_cancel.load(.acquire)) {
                    if (client.takeErrorBody()) |body| app.allocator.free(body);
                    payload = buildCompactionPayload(plan.arena.allocator(), plan.history, range, prev_summary, .{ .include_thinking = false }) catch {
                        plan.err = "构建摘要输入失败";
                        return;
                    };
                    if (retry_hint.len > 0) {
                        if (appendRetryHint(plan.arena.allocator(), payload, retry_hint)) |p| payload = p;
                    }
                    payload_thinking = false;
                    msgs[1].content = payload;
                    collector.list.clearRetainingCapacity();
                    collector.reasoning.clearRetainingCapacity();
                    collector.reasoning_start_ms = 0;
                    collector.reasoning_end_ms = 0;
                    if (plan.async and !compactRetryHandshake(app, &app.compact_cancel)) {
                        plan.err = "已取消";
                        return;
                    }
                    Log.warn(.compact, "压缩请求失败（{s}）→ 剥思考重试一次", .{@errorName(e)});
                    continue;
                }
                plan.err = if (e == error.Canceled) "已取消" else @errorName(e);
                if (client.takeErrorBody()) |body| {
                    defer app.allocator.free(body);
                    const n = @min(body.len, plan.err_detail_buf.len);
                    @memcpy(plan.err_detail_buf[0..n], body[0..n]);
                    plan.err_detail_len = n;
                }
                return;
            }
            // 重试：丢弃本次尝试的产出（错误体仅终态展示需要，提前释放避免泄漏）
            if (client.takeErrorBody()) |body| app.allocator.free(body);
            collector.list.clearRetainingCapacity();
            collector.reasoning.clearRetainingCapacity();
            collector.reasoning_start_ms = 0;
            collector.reasoning_end_ms = 0;
            // 异步路径：请求主线程丢弃气泡与缓冲（握手）后再重发
            if (plan.async and !compactRetryHandshake(app, &app.compact_cancel)) {
                plan.err = "已取消";
                return;
            }
            attempt += 1;
            var retry_seed: [8]u8 = undefined;
            std.Io.random(plan.io, &retry_seed);
            const jitter = @as(f32, @floatFromInt(std.mem.readInt(u64, &retry_seed, .little) % 1000)) / 1000.0;
            const delay_ms = streamRetryDelayMs(attempt, jitter);
            Log.warn(.retry, "压缩重试 {d}/{d}: {s}，等待 {d}ms", .{ attempt, stream_retry_max, @errorName(e), delay_ms });
            if (!cancelableSleep(app, delay_ms, &app.compact_cancel)) {
                plan.err = "已取消";
                return;
            }
            continue;
        };
        if (collector.list.items.len == 0) {
            plan.err = "摘要为空";
            return;
        }
        // 摘要输出异常校验（只查正文；思考不查）：续写垃圾（≥3 次 / 行首 1 次）、
        // 被上限截断、大范围压缩却过短——都视为坏输出。
        // 受"摘要垃圾审核"设置控制（关 = 盲采：拿到什么输出都采用，含半截）
        const garbage = plan.summary_garbage_check and
            (summaryTooShort(range.retain_start - range.summarize_start, collector.list.items.len) or
                context_mod.summaryLooksGarbage(collector.list.items) or
                client.last_stopped_by_length);
        if (!garbage) break;
        if (garbage_retries >= 1 or !plan.compaction_retry) {
            plan.err = "摘要输出异常（疑似续写垃圾/被截断/过短），已放弃本次压缩";
            return;
        }
        garbage_retries += 1;
        Log.warn(.compact, "摘要输出异常（续写垃圾/截断/过短）→ 重试一次（剥思考）", .{});
        // 剥离思考重试（按设置：retry_only/always 剥、never 保留）：
        // 第一人称思考是漂移燃料，且思考同样吃输出上限（2026-10-13）
        const keep_thinking = plan.compaction_strip_thinking == .never;
        payload = buildCompactionPayload(plan.arena.allocator(), plan.history, range, prev_summary, .{ .include_thinking = keep_thinking }) catch {
            plan.err = "构建摘要输入失败";
            return;
        };
        payload_thinking = keep_thinking;
        // 定向提示：追加到载荷**末尾**（前缀不变 → 提示缓存仍命中，只失效尾部一小段）
        retry_hint = if (client.last_stopped_by_length)
            context_mod.compaction_retry_hint_truncated
        else
            context_mod.compaction_retry_hint_garbage;
        if (appendRetryHint(plan.arena.allocator(), payload, retry_hint)) |p| {
            payload = p;
            msgs[1].content = payload;
        }
        collector.list.clearRetainingCapacity();
        collector.reasoning.clearRetainingCapacity();
        collector.reasoning_start_ms = 0;
        collector.reasoning_end_ms = 0;
        if (plan.async and !compactRetryHandshake(app, &app.compact_cancel)) {
            plan.err = "已取消";
            return;
        }
        continue;
    }

    // 保留区首条已落库消息的 id
    var tail_start: i64 = 0;
    for (plan.history[range.retain_start..]) |m| {
        if (m.db_id > 0) {
            tail_start = m.db_id;
            break;
        }
    }
    if (tail_start == 0) {
        plan.err = "保留区消息未落库，无法记录 checkpoint";
        return;
    }

    // 摘要作为一条 role='summary' 的消息入库；checkpoint 只引用它
    // 思考一并落库供重载显示
    const summary_msg_id = db.insertMessage(.{
        .session_id = plan.session_id,
        .role = "summary",
        .content = collector.list.items,
        .model = plan.model,
        .provider = plan.provider_name,
        .reasoning = collector.reasoning.items,
        .reasoning_ms = collector.reasoningMs(),
    }) catch 0;
    const tokens_before = estimateTokens(historyRequestBytesSlice(plan.history, plan.counts_reasoning) + toolsSchemaBytes());
    _ = db.insertCompaction(
        plan.session_id,
        if (summary_msg_id != 0) "" else collector.list.items,
        summary_msg_id,
        tail_start,
        @intCast(tokens_before),
        plan.model,
    ) catch {
        plan.err = "写入 checkpoint 失败";
        return;
    };

    plan.compacted = true;
    plan.summarized = range.retain_start - range.summarize_start;
    plan.summary_len = collector.list.items.len;
    plan.tokens_before = tokens_before;
    plan.tail_start_id = tail_start;
}

fn compactionWorker(plan: *CompactionPlan) void {
    compactionExecute(plan);
    plan.app.compact_status.store(2, .release);
}

/// 估算 job.history 发一次请求的 token 数（优先 usage 锚点 + 增量）
fn estimateJobRequestTokens(job: *const StreamJob) usize {
    const cr = job.behavior.interleaved.len > 0;
    // 取大：账本口径（真实 usage + 增量，可能过期）vs 全量字节口径（永远按当前要发什么算）。
    // 账本过期偏低时取大能照出真实大小（防漏压）；字节估算偏低时账本更准。哪个大用哪个。
    const pure = estimateTokens(historyRequestBytesSlice(job.history, cr) + toolsSchemaBytes());
    if (job.anchor_tokens > 0 and job.anchor_len <= job.history.len) {
        const inc = historyRequestBytesSlice(job.history[job.anchor_len..], cr);
        const anchored: usize = @intCast(job.anchor_tokens + estimateTokens(inc));
        return @max(anchored, pure);
    }
    return pure;
}

/// 会话当前思考档（显式设置尊重用户、原样发送；否则全局档钳制到模型可用集）——
/// 对话 / 中途压缩 / 手动压缩统一口径（2026-10-13 起）。
fn sessionThinkingEffort(self: *AppState, preset: []const u8, model: []const u8) []const u8 {
    const think = self.currentThinkingEx();
    return if (think.explicit) think.level else clampThinking(&self.config, preset, model, think.level);
}

/// 大范围压缩的摘要过短判定：1903 条消息不可能总结成 114 字符（2026-10-13 二次事故）。
/// 小范围（<100 条）不设下限，避免误伤。
fn summaryTooShort(summarized_count: usize, content_len: usize) bool {
    return summarized_count >= 100 and content_len < 200;
}

/// 压缩时剥离思考模式（设置页）：never = 从不剥；always = 首试即剥；retry_only = 仅坏输出重试时剥
pub const StripThinkingMode = enum { never, always, retry_only };

fn parseStripThinkingMode(s: []const u8) StripThinkingMode {
    if (std.mem.eql(u8, s, "never")) return .never;
    if (std.mem.eql(u8, s, "retry_only")) return .retry_only;
    if (std.mem.eql(u8, s, "always")) return .always;
    // ""（缺省/老配置）与未知值 = 总是：不剥思考时模型续写“抽风”概率高
    // （2026-10-16 实测用户定；显式“仅失败重试时”存 "retry_only"）
    return .always;
}

test "剥离思考取值解析：空串/未知 = 总是；retry_only 显式表示仅失败重试时" {
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode(""));
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode("always"));
    try std.testing.expectEqual(StripThinkingMode.retry_only, parseStripThinkingMode("retry_only"));
    try std.testing.expectEqual(StripThinkingMode.never, parseStripThinkingMode("never"));
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode("garbage"));
}

/// 压缩时思考档（设置页）：""/follow = 跟随会话；否则按模型能力钳制后的档位。
/// （未知模型按用户显式选择原样使用——设置是显式行为，不做自动安全降级。）
fn compactionEffortFor(config: *config_mod.Config, preset: []const u8, model: []const u8) []const u8 {
    const want = config.compaction_thinking;
    if (want.len == 0 or std.mem.eql(u8, want, "follow")) return "";
    return clampThinking(config, preset, model, want);
}

/// 回传思考字段（设置页覆盖）：auto = 跟随能力表；on = 强制开（表里没有按最常见字段）；
/// off = 强制关（部分网关会 400，风险自负）。
fn interleavedFieldFor(config: *config_mod.Config, preset: []const u8, model: []const u8) []const u8 {
    const table = if (model_table.lookup(preset, model)) |e| e.interleaved else "";
    if (std.mem.eql(u8, config.interleaved_mode, "off")) return "";
    if (std.mem.eql(u8, config.interleaved_mode, "on")) {
        return if (table.len > 0) table else "reasoning_content";
    }
    return table;
}

/// 重试定向提示追加：放在载荷**末尾**（前缀不变 → 提示缓存仍命中，只失效尾部一小段）。
/// 无提示返回 null；返回切片为 arena 新分配，可直接赋给可变 payload。
fn appendRetryHint(arena: Allocator, payload: []const u8, hint: []const u8) ?[]u8 {
    if (hint.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ payload, hint }) catch null;
}

/// 用户配置的输出上限（config.json: max_output_tokens，0 = 不限/不发）。
/// 按模型能力表钳制：min(用户值, 表内 max_out)；表标记 no_max_tokens 或用户值 0 → 返回 0（不发）。
fn resolveMaxOutputTokens(config: *const config_mod.Config, preset: []const u8, model: []const u8) u32 {
    const want: u32 = config.max_output_tokens;
    if (want == 0) return 0;
    const e = model_table.lookup(preset, model) orelse return want;
    if (e.no_max_tokens) return 0;
    if (e.max_out == 0) return want;
    return @intCast(@min(@as(u64, want), e.max_out));
}

/// 回合中途压缩：worker 已实时落库，整段 job.history（含当前回合）都可参与压缩。
/// `force`（手动排队请求）：跳过阈值检查（用户显式要求压缩），
/// 但仍需有可压缩内容；无可压内容时发一个 toast 提示。
/// `keep_override` > 0（/compact N）：覆盖保留窗口。
/// 返回 true 表示发生了压缩（job.compacted_midturn 置位）。
fn compactJobHistory(job: *StreamJob, db: *db_mod.Db, force: bool, keep_override: usize) bool {
    if (job.history.len < 2) return false;
    // 本回合摘要曾判垃圾：不再自动尝试（防每轮重试风暴；手动/救援 force 不受限）
    if (!force and job.compact_rejected_midturn) return false;
    const est = estimateJobRequestTokens(job);
    if (!force) {
        if (job.auto_compact_pct == 0 or job.context_window == 0) return false;
        if (est * 100 < job.context_window * job.auto_compact_pct) return false;
    }
    Log.info(.compact, "触发{s}压缩 est={d} window={d} pct={d}", .{
        if (force) "手动排队" else "中途",
        est,
        job.context_window,
        job.auto_compact_pct,
    });

    const hist = job.history;
    const arena = job.arena.allocator();
    // 区间：默认按保留窗口选；手动排队时若选不中（内容较少，默认窗口吃掉全部），
    // 按历史字节逐级缩小（与同步路径 chooseCompactionKeep 的自适应一致）
    const cr = job.behavior.interleaved.len > 0;
    const keep_bytes_default = (if (keep_override > 0)
        keep_override
    else if (job.keep_recent_tokens > 0)
        job.keep_recent_tokens
    else
        20_000) * 4;
    var range = selectCompactionRange(hist, keep_bytes_default, cr);
    if (range == null and force) {
        const hist_bytes = historyRequestBytesSlice(hist, cr);
        const fractions = [_]usize{ 2, 4, 8, 16, 32 };
        for (fractions) |f| {
            const k = hist_bytes / f / 4;
            if (k == 0) break;
            if (selectCompactionRange(hist, k * 4, cr)) |r| {
                range = r;
                break;
            }
        }
    }
    const rng = range orelse {
        if (force) pushStreamEvent(job.app, .toast, "", "上次压缩后暂无新增内容，无需压缩", "", "", false);
        return false;
    };
    const prev_summary: []const u8 = if (rng.summarize_start > 1 and
        isCheckpointMessage(hist[rng.summarize_start - 1]))
        hist[rng.summarize_start - 1].content
    else
        "";

    const built = buildBudgetedCompactionPayload(arena, hist, rng, prev_summary, job.context_window, .{ .include_thinking = job.compaction_strip_thinking != .always }) catch return false;
    var payload = built.payload;
    var payload_thinking = built.include_thinking;
    Log.info(.compact, "摘要输入 {d} 字节（预算 {d}）：{s}{s}{s}（丢最老 {d} 条）", .{
        payload.len,
        compactionPayloadBudgetBytes(job.context_window),
        if (built.include_thinking) "带思考" else "剥思考",
        if (built.hard_truncated) " · 加狠截断" else "",
        if (built.dropped_messages > 0) " · 从最老端丢消息" else "",
        built.dropped_messages,
    });

    // 摘要请求：一次性路由 id + 不写缓存
    var seed: [16]u8 = undefined;
    std.Io.random(job.io, &seed);
    const fresh_hex = std.fmt.bytesToHex(seed, .lower);
    var beh = job.behavior;
    beh.cache_key = false;
    beh.retention = .none;
    // 压缩时思考档（设置页；"" = follow）
    if (job.compaction_effort.len > 0) beh.reasoning_effort = job.compaction_effort;
    var client = ai.AI.init(job.app.allocator, job.io, .{
        .api_key = job.api_key,
        .endpoint = job.endpoint,
        .model = job.model,
        .session_id = &fresh_hex,
        .behavior = beh,
    });
    client.environ_map = job.ai_environ_map orelse job.environ_map;
    // 看门狗槽位：中途压缩在流 worker 内执行（主循环泵看门狗即可覆盖）
    client.watch_slot = .{
        .handle = &job.app.stream_watch_handle,
        .last_data_ms = &job.app.stream_watch_last_data_ms,
        .woken = &job.app.stream_watch_woken,
        .mutex = &job.app.stream_watch_mutex,
    };
    defer client.deinitClient();

    var msgs = [_]ai.Message{
        .{ .role = "system", .content = compaction_system_prompt },
        .{ .role = "user", .content = payload },
    };
    var collector = SummaryCollector{
        .allocator = job.app.allocator,
        .io = job.io,
        .stream_app = job.app, // 与手动 /compact 一致：思考 + 正文流式回传主线程
        .abort_flag = &client.abort_requested,
        .garbage_check = job.summary_garbage_check,
    };
    defer collector.deinit();
    // 取消信号：跟随本轮生成（Ctrl+Q 置位 stream_cancel）
    const cancel = &job.app.stream_cancel;
    // 流式显示开始：主线程 pumpCompaction 会消费增量并渲染（标题 + 思考块 + 正文）
    job.app.resetCompactStreamState();
    job.app.compact_live_running.store(true, .release);
    // 任一步失败都要让主线程收尾显示（失败提示），避免“正在压缩…”永久停留
    var live_finalized = false;
    defer if (!live_finalized) {
        job.app.compact_mutex.lockUncancelable(job.app.io);
        job.app.compact_live_failed = true;
        job.app.compact_live_aborted = cancel.load(.acquire);
        job.app.compact_mutex.unlock(job.app.io);
        job.app.compact_live_pending.store(true, .release);
    };
    // 断连自动重试（与主流请求同一策略；重试丢弃失败尝试的摘要与气泡）
    var attempt: u32 = 0;
    var garbage_retries: u32 = 0;
    var retry_hint: []const u8 = "";
    while (true) {
        client.streamMessage(&msgs, &.{}, cancel, &collector, SummaryCollector.cb, null) catch |e| {
            if (!streamErrorRetryable(e) or attempt >= stream_retry_max or cancel.load(.acquire)) {
                // 第 2 层兜底：首试带思考、重试耗尽仍失败 → 剥思考重建后重试一次
                if (payload_thinking and e != error.Canceled and !cancel.load(.acquire)) {
                    if (client.takeErrorBody()) |body| job.app.allocator.free(body);
                    payload = buildCompactionPayload(arena, hist, rng, prev_summary, .{ .include_thinking = false }) catch return false;
                    if (retry_hint.len > 0) {
                        if (appendRetryHint(arena, payload, retry_hint)) |p| payload = p;
                    }
                    payload_thinking = false;
                    msgs[1].content = payload;
                    collector.list.clearRetainingCapacity();
                    collector.reasoning.clearRetainingCapacity();
                    collector.reasoning_start_ms = 0;
                    collector.reasoning_end_ms = 0;
                    if (!compactRetryHandshake(job.app, cancel)) return false;
                    Log.warn(.compact, "压缩请求失败（{s}）→ 剥思考重试一次", .{@errorName(e)});
                    continue;
                }
                // 失败时释放捕获的服务端错误体（该路径不展示详情，仅避免泄漏）
                if (client.takeErrorBody()) |body| job.app.allocator.free(body);
                return false;
            }
            if (client.takeErrorBody()) |body| job.app.allocator.free(body);
            collector.list.clearRetainingCapacity();
            collector.reasoning.clearRetainingCapacity();
            collector.reasoning_start_ms = 0;
            collector.reasoning_end_ms = 0;
            // 请求主线程丢弃气泡与缓冲（握手）后再重发
            if (!compactRetryHandshake(job.app, cancel)) return false;
            attempt += 1;
            var retry_seed: [8]u8 = undefined;
            std.Io.random(job.io, &retry_seed);
            const jitter = @as(f32, @floatFromInt(std.mem.readInt(u64, &retry_seed, .little) % 1000)) / 1000.0;
            const delay_ms = streamRetryDelayMs(attempt, jitter);
            Log.warn(.retry, "中途压缩重试 {d}/{d}: {s}，等待 {d}ms", .{ attempt, stream_retry_max, @errorName(e), delay_ms });
            if (!cancelableSleep(job.app, delay_ms, cancel)) return false;
            continue;
        };
        if (collector.list.items.len == 0) return false;
        // 摘要输出异常校验（只查正文；思考不查）：续写垃圾（≥3 次 / 行首 1 次）、
        // 被上限截断、大范围压缩却过短——都视为坏输出。
        // 受"摘要垃圾审核"设置控制（关 = 盲采：拿到什么输出都采用，含半截）
        const garbage = job.summary_garbage_check and
            (summaryTooShort(rng.retain_start - rng.summarize_start, collector.list.items.len) or
                context_mod.summaryLooksGarbage(collector.list.items) or
                client.last_stopped_by_length);
        if (!garbage) break;
        if (garbage_retries >= 1 or !job.compaction_retry) {
            job.compact_rejected_midturn = true; // 本回合不再自动重试（防每轮重试风暴）
            Log.warn(.compact, "摘要输出异常（续写垃圾/截断/过短）→ 放弃本次压缩（不落库）", .{});
            return false;
        }
        garbage_retries += 1;
        Log.warn(.compact, "摘要输出异常（续写垃圾/截断/过短）→ 重试一次（剥思考）", .{});
        // 剥离思考重试（按设置：retry_only/always 剥、never 保留）：
        // 第一人称思考是漂移燃料，且思考同样吃输出上限（2026-10-13）
        const keep_thinking = job.compaction_strip_thinking == .never;
        payload = buildCompactionPayload(arena, hist, rng, prev_summary, .{ .include_thinking = keep_thinking }) catch return false;
        payload_thinking = keep_thinking;
        // 定向提示：追加到载荷**末尾**（前缀不变 → 提示缓存仍命中，只失效尾部一小段）
        retry_hint = if (client.last_stopped_by_length)
            context_mod.compaction_retry_hint_truncated
        else
            context_mod.compaction_retry_hint_garbage;
        if (appendRetryHint(arena, payload, retry_hint)) |p| {
            payload = p;
            msgs[1].content = payload;
        }
        collector.list.clearRetainingCapacity();
        collector.reasoning.clearRetainingCapacity();
        collector.reasoning_start_ms = 0;
        collector.reasoning_end_ms = 0;
        if (!compactRetryHandshake(job.app, cancel)) return false;
        continue;
    }

    // 保留区首条已落库消息的行 id（实时落库后当前回合消息也有 id）
    var tail_start: i64 = 0;
    for (hist[rng.retain_start..]) |m| {
        if (m.db_id > 0) {
            tail_start = m.db_id;
            break;
        }
    }
    if (tail_start == 0) return false;

    // 摘要入库为 role='summary' 消息（worker 用自己的连接）；思考一并落库供重载显示
    const summary_msg_id = db.insertMessage(.{
        .session_id = job.session_id_num,
        .role = "summary",
        .content = collector.list.items,
        .model = job.model,
        .provider = job.provider_name,
        .reasoning = collector.reasoning.items,
        .reasoning_ms = collector.reasoningMs(),
    }) catch 0;
    _ = db.insertCompaction(
        job.session_id_num,
        if (summary_msg_id != 0) "" else collector.list.items,
        summary_msg_id,
        tail_start,
        @intCast(est),
        job.model,
    ) catch return false;

    // 重建 job.history：system + checkpoint + 保留区
    var new_hist = std.ArrayListUnmanaged(ai.Message).empty;
    if (hist.len > 0 and std.mem.eql(u8, hist[0].role, "system")) {
        new_hist.append(arena, hist[0]) catch return false;
    }
    const wrapper = wrapCheckpoint(arena, collector.list.items) catch return false;
    new_hist.append(arena, .{ .role = "user", .content = wrapper }) catch return false;
    new_hist.appendSlice(arena, hist[rng.retain_start..]) catch return false;
    job.history = new_hist.toOwnedSlice(arena) catch return false;

    job.compacted_midturn = true;
    // 旧锚点对应压缩前的前缀：失效，避免后续轮次用错估算
    job.anchor_len = 0;
    job.anchor_tokens = 0;

    // 流式显示收尾元数据（主线程 pumpCompaction 据此把标题替换为结果）
    job.app.compact_mutex.lockUncancelable(job.app.io);
    job.app.compact_live_tokens_before = est;
    job.app.compact_live_summarized = rng.retain_start - rng.summarize_start;
    job.app.compact_live_failed = false;
    job.app.compact_live_aborted = false;
    job.app.compact_mutex.unlock(job.app.io);
    live_finalized = true;
    job.app.compact_live_pending.store(true, .release);
    return true;
}

/// 会话上下文/token 统计（compaction 调参用）
fn cmdStats(allocator: Allocator, io: Io, opt: CliOptions) u8 {
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    var db = cliOpenDb(allocator, io, db_path) orelse {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    };
    defer db.deinit();

    const sid = switch (cliResolveSessionEx(&db, opt, false)) {
        .existing, .created => |id| id,
        .not_found => {
            cliWriteStderr(io, "没有可用会话（可用 -session <id|latest> 指定）\n");
            return 4;
        },
        .invalid => {
            cliWriteStderr(io, "会话参数无效\n");
            return 2;
        },
    };
    const rows = db.loadMessages(sid) catch {
        cliWriteStderr(io, "读取消息失败\n");
        return 4;
    };
    const info = db.sessionInfo(sid) catch null;
    const checkpoint = db.latestCompaction(sid) catch null;

    // 有 checkpoint 时：请求只包含保留区，被压缩的消息不再发送
    var active: []const db_mod.MessageRow = rows;
    var compacted_count: usize = 0;
    var summary_bytes: usize = 0;
    var summary_msg_id: i64 = 0;
    if (checkpoint) |cp| {
        summary_msg_id = cp.summary_message_id;
        var start: usize = 0;
        while (start < rows.len and rows[start].id < cp.tail_start_id) : (start += 1) {}
        compacted_count = start;
        active = rows[start..];
        // 摘要字节：优先取消息行；消息行落库失败降级时用 compaction.summary 副本
        var slen = cp.summary.len;
        if (summary_msg_id != 0) {
            for (rows) |r| {
                if (r.id == summary_msg_id) {
                    slen = r.content.len;
                    break;
                }
            }
        }
        summary_bytes = slen + 120; // 摘要 + 固定包裹文本的近似开销
    }

    // 按角色统计（同时估算真正进入请求的字节：assistant 还带 tool_calls 文本）
    const RoleAgg = struct { role: []const u8, count: usize = 0, bytes: usize = 0 };
    var aggs = [_]RoleAgg{
        .{ .role = "user" },
        .{ .role = "assistant" },
        .{ .role = "tool" },
        .{ .role = "other" },
    };
    var total_bytes: usize = 0;
    // 发送口径（政策A）：前缀固定发送当前 system_prompt（不计入总量，计入请求估算）
    var request_bytes: usize = summary_bytes + system_prompt.len;
    var sent_count: usize = 0; // 实际进入请求的消息数（摘要行由包裹文本代表）
    for (active) |r| {
        if (summary_msg_id != 0 and r.id == summary_msg_id) continue; // 摘要行由包裹文本代表
        sent_count += 1;
        const idx: usize = if (std.mem.eql(u8, r.role, "user"))
            0
        else if (std.mem.eql(u8, r.role, "assistant"))
            1
        else if (std.mem.eql(u8, r.role, "tool"))
            2
        else
            3;
        aggs[idx].count += 1;
        aggs[idx].bytes += r.content.len;
        total_bytes += r.content.len;
        request_bytes += r.content.len;
        if (idx == 1) request_bytes += r.tool_calls.len;
    }

    // 工具输出明细 + 折叠模拟（只看仍在发送的）
    const Largest = struct { id: i64, tool: []const u8, bytes: usize };
    var largest = std.ArrayListUnmanaged(Largest).empty;
    defer largest.deinit(allocator);
    var tool_bytes: usize = 0;
    // 折叠模拟：与实时折叠共用同一扫描器（回合保护/窗口/stub 边界）
    var fold_scan = context_mod.FoldScanner{};
    var fi: usize = active.len;
    while (fi > 0) {
        fi -= 1;
        const r = active[fi];
        if (fold_scan.feed(r.role, r.content, true, r.folded != 0) == .stop) break;
    }
    const sim = fold_scan.result();
    for (active) |r| {
        if (summary_msg_id != 0 and r.id == summary_msg_id) continue;
        if (!std.mem.eql(u8, r.role, "tool") or r.content.len == 0) continue;
        tool_bytes += r.content.len;
        largest.append(allocator, .{
            .id = r.id,
            .tool = if (r.tool_name.len > 0) r.tool_name else "-",
            .bytes = r.content.len,
        }) catch {};
    }
    std.mem.sort(Largest, largest.items, {}, struct {
        fn desc(_: void, a: Largest, b: Largest) bool {
            return a.bytes > b.bytes;
        }
    }.desc);

    // 请求估算：历史（含 system） + 工具 schema
    var schema_bytes: usize = 0;
    for (tools_mod.tool_defs) |d| schema_bytes += d.name.len + d.description.len + d.parameters.len;
    const request_est = estimateTokens(request_bytes + schema_bytes);

    // 窗口：从配置读当前模型（provider 可显式覆盖）
    const cfg_path = cliResolveDefaultPath(allocator, io, opt.config_path, "config.json") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(cfg_path);
    var config = config_mod.Config{};
    config.loadFile(io, allocator, cfg_path, opt.config_path.len == 0);
    defer config.deinit(allocator);
    const model = config.current_model;
    var prov_opt: u64 = 0;
    var preset_id: []const u8 = "";
    for (config.providers.items) |p| {
        if (std.mem.eql(u8, p.name, config.current_provider_name)) {
            prov_opt = p.opt_context_window;
            preset_id = p.preset;
            break;
        }
    }
    const ctx_window: u64 = resolveContextWindow(&config, preset_id, model, prov_opt);
    const pct = contextUsagePercent(request_est, ctx_window);

    const title = if (info) |i| i.title else "";

    if (opt.json) {
        const JRole = struct { role: []const u8, count: usize, bytes: usize, tokens: usize };
        const JLargest = struct { id: i64, tool: []const u8, bytes: usize };
        const JTool = struct {
            bytes: usize,
            tokens: usize,
            foldable_bytes: usize,
            foldable_tokens: usize,
            foldable_count: usize,
            protect_bytes: usize,
            min_bytes: usize,
            triggered: bool,
            largest: []const JLargest,
        };
        const J = struct {
            session_id: i64,
            title: []const u8,
            messages: usize,
            compacted_messages: usize,
            summary_bytes: usize,
            roles: []const JRole,
            tools_schema_bytes: usize,
            tools_schema_tokens: usize,
            request_estimate_tokens: usize,
            context_window: u64,
            context_used_percent: u64,
            tool_output: JTool,
        };
        var jroles = std.ArrayListUnmanaged(JRole).empty;
        defer jroles.deinit(allocator);
        for (aggs) |a| {
            jroles.append(allocator, .{
                .role = a.role,
                .count = a.count,
                .bytes = a.bytes,
                .tokens = estimateTokens(a.bytes),
            }) catch {};
        }
        const top = @min(largest.items.len, 5);
        var jlargest = std.ArrayListUnmanaged(JLargest).empty;
        defer jlargest.deinit(allocator);
        for (largest.items[0..top]) |l| {
            jlargest.append(allocator, .{ .id = l.id, .tool = l.tool, .bytes = l.bytes }) catch {};
        }

        const json = cliJsonWrite(allocator, J{
            .session_id = sid,
            .title = title,
            .messages = rows.len,
            .compacted_messages = compacted_count,
            .summary_bytes = summary_bytes,
            .roles = jroles.items,
            .tools_schema_bytes = schema_bytes,
            .tools_schema_tokens = estimateTokens(schema_bytes),
            .request_estimate_tokens = request_est,
            .context_window = ctx_window,
            .context_used_percent = pct,
            .tool_output = .{
                .bytes = tool_bytes,
                .tokens = estimateTokens(tool_bytes),
                .foldable_bytes = sim.foldable_bytes,
                .foldable_tokens = estimateTokens(sim.foldable_bytes),
                .foldable_count = sim.foldable_count,
                .protect_bytes = fold_protect_bytes,
                .min_bytes = fold_min_bytes,
                .triggered = sim.triggered,
                .largest = jlargest.items,
            },
        }) catch {
            cliWriteStderr(io, "JSON 序列化失败\n");
            return 4;
        };
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
        return 0;
    }

    var buf: [512]u8 = undefined;
    {
        const line = std.fmt.bufPrint(&buf, "会话 #{d} 「{s}」 共 {d} 条消息", .{ sid, title, rows.len }) catch "";
        cliWriteStdout(io, line);
        if (compacted_count > 0) {
            const line2 = std.fmt.bufPrint(&buf, "（已压缩 {d} 条不再发送，摘要 {d} 字节）", .{ compacted_count, summary_bytes }) catch "";
            cliWriteStdout(io, line2);
        }
        cliWriteStdout(io, "\n");
    }
    cliWriteStdout(io, "以下统计仅含仍在发送的消息：\n");
    cliWriteStdout(io, "角色          条数        字符      估算token\n");
    for (aggs) |a| {
        const line = std.fmt.bufPrint(&buf, "{s: <12} {d: >5} {d: >11} {d: >13}\n", .{
            a.role, a.count, a.bytes, estimateTokens(a.bytes),
        }) catch continue;
        cliWriteStdout(io, line);
    }
    {
        const line = std.fmt.bufPrint(&buf, "合计         {d: >5} {d: >11} {d: >13}\n", .{
            sent_count, total_bytes, estimateTokens(total_bytes),
        }) catch "";
        cliWriteStdout(io, line);
    }
    {
        const line = std.fmt.bufPrint(&buf, "工具 schema  {d} 字节 ≈ {d} tok\n", .{
            schema_bytes, estimateTokens(schema_bytes),
        }) catch "";
        cliWriteStdout(io, line);
    }
    {
        var wb: [24]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "请求估算     {d} tok / 窗口 {s} = {d}%\n", .{
            request_est, formatCount(&wb, ctx_window), pct,
        }) catch "";
        cliWriteStdout(io, line);
    }
    {
        const line = std.fmt.bufPrint(&buf, "工具输出     {d} 字节 ≈ {d} tok；最大条目: ", .{
            tool_bytes, estimateTokens(tool_bytes),
        }) catch "";
        cliWriteStdout(io, line);
        const top = @min(largest.items.len, 5);
        for (largest.items[0..top], 0..) |l, i| {
            const sep = if (i + 1 < top) " | " else "\n";
            const line2 = std.fmt.bufPrint(&buf, "#{d} {s} {d}B{s}", .{ l.id, l.tool, l.bytes, sep }) catch continue;
            cliWriteStdout(io, line2);
        }
        if (top == 0) cliWriteStdout(io, "\n");
    }
    {
        const line = std.fmt.bufPrint(&buf, "折叠模拟     保护 {d}KB / 阈值 {d}KB: 可折 {d} 条 ≈ {d} 字节 ({d} tok){s}\n", .{
            fold_protect_bytes / 1024,
            fold_min_bytes / 1024,
            sim.foldable_count,
            sim.foldable_bytes,
            estimateTokens(sim.foldable_bytes),
            if (sim.triggered) " [触发]" else " [未触发]",
        }) catch "";
        cliWriteStdout(io, line);
    }
    return 0;
}

/// CLI AppState 停止时的统一清理（ask/compact 共用）
fn cliCleanupState(state: *AppState, allocator: Allocator) void {
    if (state.streamStatus() != .idle) {
        state.stream_cancel.store(true, .release);
        state.finalizeStream(null);
    }
    if (state.db) |*db| db.deinit();
    state.config.deinit(allocator);
    for (state.history.items) |m| freeMessage(allocator, m);
    state.history.deinit(allocator);
    for (state.messages.items) |m| state.freeDisplayMessage(m);
    state.messages.deinit(allocator);
    state.stream_buf.deinit(allocator);
    state.stream_reasoning_buf.deinit(allocator);
    state.clearStreamEventsLocked();
    state.stream_events.deinit(allocator);
    state.clearPendingSends();
    state.pending_sends.deinit(allocator);
    if (state.compact_status.load(.acquire) != 0) {
        state.compact_cancel.store(true, .release);
        state.finalizeCompaction();
    }
    state.compact_buf.deinit(allocator);

    state.compact_reasoning_buf.deinit(allocator);
    state.freeModelSelectModels();
    state.input.deinit();
    state.dialog_input.deinit();
}

/// 应用 CLI 的 provider/model 覆盖；返回 0 成功，否则为退出码
fn cliApplyProviderOverrides(state: *AppState, allocator: Allocator, io: Io, opt: CliOptions) u8 {
    if (opt.provider.len > 0) {
        var found = false;
        for (state.config.providers.items) |p| {
            if (std.mem.eql(u8, p.name, opt.provider)) {
                found = true;
                break;
            }
        }
        if (!found) {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "未找到提供商: {s}\n", .{opt.provider}) catch "未找到提供商\n";
            cliWriteStderr(io, msg);
            return 3;
        }
        state.config.setCurrentProvider(allocator, opt.provider);
    }
    if (opt.model.len > 0) state.config.setCurrentModel(allocator, opt.model);
    if (state.currentProvider() == null) {
        cliWriteStderr(io, "config.json 中没有可用提供商\n");
        return 3;
    }
    if (state.currentModel().len == 0) {
        cliWriteStderr(io, "未选择模型（可用 -model 指定）\n");
        return 3;
    }
    return 0;
}

/// 压缩上下文：生成摘要 checkpoint 并重建会话
fn cmdCompact(init: std.process.Init, opt: CliOptions) u8 {
    const allocator = init.gpa;
    const io = init.io;

    var state = AppState{};
    state.io = io;
    state.allocator = allocator;
    state.input.allocator = allocator;
    state.dialog_input.allocator = allocator;
    state.environ_map = init.environ_map;
    state.tool_tmp_dir = AppState.resolveToolTmpDir(allocator, io) orelse &.{};
    // 启动目录：会话 work_dir 为空/失效时的回退基准（工具 cwd 的默认值）
    state.default_cwd = blk: {
        const z = std.process.currentPathAlloc(io, allocator) catch break :blk allocator.dupe(u8, ".") catch &.{};
        defer allocator.free(z);
        break :blk allocator.dupe(u8, z) catch &.{};
    };
    const cfg_path = cliResolveDefaultPath(allocator, io, opt.config_path, "config.json") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(cfg_path);
    state.config.loadFile(io, allocator, cfg_path, opt.config_path.len == 0);
    state.rebuildProxyEnv(); // CLI 入口同步代理环境注入（此前仅 TUI 调了，bash 子进程拿不到代理变量）
    state.keep_recent_tokens = state.config.keep_recent_tokens; // 设置页：保留窗口默认值
    state.auto_compact_pct = state.config.auto_compact_pct; // 设置页：自动压缩阈值
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    state.db = cliOpenDb(allocator, io, db_path);
    if (state.db == null) {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    }
    defer cliCleanupState(&state, allocator);
    state.db_path = db_path;

    const override_code = cliApplyProviderOverrides(&state, allocator, io, opt);
    if (override_code != 0) return override_code;

    const db = &state.db.?;
    const sid = switch (cliResolveSessionEx(db, opt, false)) {
        .existing, .created => |id| id,
        .not_found => {
            cliWriteStderr(io, "没有可用会话（可用 -session <id|latest> 指定）\n");
            return 4;
        },
        .invalid => {
            cliWriteStderr(io, "会话参数无效\n");
            return 2;
        },
    };
    state.session_id = sid;
    state.loadSessionContent(sid);
    if (opt.max_context > 0) state.context_window_override = opt.max_context;
    if (opt.keep_tokens > 0) state.keep_recent_tokens = opt.keep_tokens;

    var out = if (opt.keep_tokens == 0)
        state.runCompactionAdaptive()
    else
        state.runCompaction(opt.keep_tokens);
    if (out.err) |e| {
        cliWriteStderr(io, "压缩失败: ");
        cliWriteStderr(io, e);
        cliWriteStderr(io, "\n");
        const detail = out.errDetail();
        if (detail.len > 0) {
            cliWriteStderr(io, "服务端返回: ");
            cliWriteStderr(io, detail);
            cliWriteStderr(io, "\n");
        }
        return 4;
    }

    if (opt.json) {
        const J = struct {
            session_id: i64,
            compacted: bool,
            summarized_messages: usize,
            summary_bytes: usize,
            tokens_before: usize,
            tail_start_id: i64,
        };
        const json = cliJsonWrite(allocator, J{
            .session_id = sid,
            .compacted = out.compacted,
            .summarized_messages = out.summarized_messages,
            .summary_bytes = out.summary_len,
            .tokens_before = out.tokens_before,
            .tail_start_id = out.tail_start_id,
        }) catch {
            cliWriteStderr(io, "JSON 序列化失败\n");
            return 4;
        };
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
        return 0;
    }

    if (out.compacted) {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "已压缩 {d} 条消息 → 摘要 {d} 字节（压缩前约 {d} tok，保留起点 #{d}）\n", .{
            out.summarized_messages,
            out.summary_len,
            out.tokens_before,
            out.tail_start_id,
        }) catch "";
        cliWriteStdout(io, line);
    } else {
        cliWriteStdout(io, "当前内容无需压缩\n");
    }
    return 0;
}

fn cmdAsk(init: std.process.Init, opt: CliOptions) u8 {
    const allocator = init.gpa;
    const io = init.io;
    if (opt.message.len == 0) {
        cliWriteStderr(io, "ask 需要消息文本，例如: skynet ask \"你好\"\n");
        return 2;
    }

    var state = AppState{};
    state.io = io;
    state.allocator = allocator;
    state.input.allocator = allocator;
    state.dialog_input.allocator = allocator;
    state.environ_map = init.environ_map;
    state.tool_tmp_dir = AppState.resolveToolTmpDir(allocator, io) orelse &.{};
    // 启动目录：会话 work_dir 为空/失效时的回退基准（工具 cwd 的默认值）
    state.default_cwd = blk: {
        const z = std.process.currentPathAlloc(io, allocator) catch break :blk allocator.dupe(u8, ".") catch &.{};
        defer allocator.free(z);
        break :blk allocator.dupe(u8, z) catch &.{};
    };
    const cfg_path = cliResolveDefaultPath(allocator, io, opt.config_path, "config.json") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(cfg_path);
    state.config.loadFile(io, allocator, cfg_path, opt.config_path.len == 0);
    state.rebuildProxyEnv(); // CLI 入口同步代理环境注入（此前仅 TUI 调了，bash 子进程拿不到代理变量）
    state.keep_recent_tokens = state.config.keep_recent_tokens; // 设置页：保留窗口默认值
    state.auto_compact_pct = state.config.auto_compact_pct; // 设置页：自动压缩阈值
    const db_path = cliResolveDefaultPath(allocator, io, opt.db_path, "skynet.db") orelse {
        cliWriteStderr(io, "内存不足\n");
        return 4;
    };
    defer allocator.free(db_path);
    state.db = cliOpenDb(allocator, io, db_path);
    if (state.db == null) {
        cliWriteStderr(io, "无法打开数据库\n");
        return 4;
    }
    defer cliCleanupState(&state, allocator);
    state.db_path = db_path;

    const override_code = cliApplyProviderOverrides(&state, allocator, io, opt);
    if (override_code != 0) return override_code;

    // 思考强度（仅本次请求，不写回配置；一次性覆盖，优先于每模型记忆）
    if (opt.thinking.len > 0) {
        if (!isThinkingLevel(opt.thinking)) {
            cliWriteStderr(io, "thinking 可选: off/minimal/low/medium/high/xhigh/max\n");
            return 2;
        }
        state.thinking_override = opt.thinking;
        // 能力表外档位：提示可能报错（不拦截——用户显式指定，尊重选择）
        const tinfo = thinkingInfoFor(&state.config, providerTableId(state.currentProvider()), state.currentModel());
        if (tinfo.known) {
            var found = false;
            for (tinfo.levels) |lv| {
                if (std.mem.eql(u8, lv, opt.thinking)) {
                    found = true;
                    break;
                }
            }
            if (!found) cliWriteStderr(io, "提示：该模型能力表中无此档位，可能报错\n");
        }
    }

    // 会话：-new 强制新建；否则按参数解析（latest/空 不存在则新建；数字必须存在）
    const db = &state.db.?;
    const resolution = cliResolveSessionEx(db, opt, true);
    const created = switch (resolution) {
        .created => true,
        else => false,
    };
    const sid = switch (resolution) {
        .existing, .created => |id| id,
        .not_found => {
            cliWriteStderr(io, "会话不存在（数字 id 需已存在）\n");
            return 4;
        },
        .invalid => {
            cliWriteStderr(io, "会话参数无效\n");
            return 2;
        },
    };
    state.session_id = sid;
    if (created) {
        state.appendHistory("system", system_prompt);
    } else {
        state.loadSessionContent(sid);
    }
    // CLI 覆盖：窗口大小与保留窗口（小规模测试压缩用）
    if (opt.max_context > 0) state.context_window_override = opt.max_context;
    if (opt.keep_tokens > 0) state.keep_recent_tokens = opt.keep_tokens;

    const turn_start_msgs = state.messages.items.len;
    const turn_start_hist = state.history.items.len;
    // 行 id 基线：发起前压缩会重建历史（turn_start_hist 失效）→ 答案兜底按 DB 行 id 取
    const turn_start_row: i64 = blk: {
        var mx: i64 = 0;
        for (state.history.items) |m| mx = @max(mx, m.db_id);
        break :blk mx;
    };
    var progress = CliProgress{
        .quiet = opt.quiet,
        .stream = opt.stream,
        .show_tools = !opt.no_tools,
        .printed_msgs = turn_start_msgs,
    };

    state.askAI(opt.message);
    while (state.streamStatus() != .idle) {
        state.pumpStream();
        // 空闲看门狗：半开连接（服务端不发也不关）时唤醒阻塞读
        state.streamWatchdog();
        // 异步/中途压缩的流式显示与重试握手（中途压缩重试需主线程清屏回 ack）
        state.pumpCompaction();
        progress.tick(&state);
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    progress.tick(&state);

    // 本轮最终回答（历史里最后一条有正文的 assistant）。
    // 发起前/中途压缩会重建历史（turn_start_hist 失效）→ 再按数据库行 id 兜底。
    var answer: []const u8 = "";
    var tool_calls: usize = 0;
    if (turn_start_hist <= state.history.items.len) {
        for (state.history.items[turn_start_hist..]) |m| {
            if (std.mem.eql(u8, m.role, "assistant")) {
                if (m.content.len > 0) answer = m.content;
                if (m.tool_calls) |cs| tool_calls += cs.len;
            }
        }
    }
    if (answer.len == 0) {
        const rows_opt: ?[]const db_mod.MessageRow = db.loadMessagesAfter(sid, turn_start_row) catch null;
        if (rows_opt) |rows| {
            for (rows) |m| {
                if (std.mem.eql(u8, m.role, "assistant") and m.content.len > 0) answer = m.content;
            }
        }
    }

    var error_text: ?[]const u8 = null;
    if (answer.len == 0) {
        if (turn_start_msgs < state.messages.items.len) {
            for (state.messages.items[turn_start_msgs..]) |m| {
                if (std.mem.indexOf(u8, m.content, "AI 请求失败") != null) {
                    error_text = m.content;
                    break;
                }
            }
        }
        if (error_text == null) error_text = "请求失败（无回复）";
    }

    // CLI 的 usage 字段只表示本轮真实请求：估算值不输出
    if (state.usage_estimated) state.last_usage = .{};

    if (opt.json) {
        const J = struct {
            session_id: i64,
            content: []const u8,
            model: []const u8,
            input_tokens: u64,
            cached_tokens: u64,
            output_tokens: u64,
            tool_calls: usize,
            error_message: ?[]const u8 = null,
        };
        const json = cliJsonWrite(allocator, J{
            .session_id = sid,
            .content = answer,
            .model = state.currentModel(),
            .input_tokens = state.last_usage.input_tokens,
            .cached_tokens = state.last_usage.cached_tokens,
            .output_tokens = state.last_usage.output_tokens,
            .tool_calls = tool_calls,
            .error_message = error_text,
        }) catch {
            cliWriteStderr(io, "JSON 序列化失败\n");
            return 4;
        };
        defer allocator.free(json);
        cliWriteStdout(io, json);
        cliWriteStdout(io, "\n");
    } else if (answer.len > 0) {
        const shown = cliTruncate(answer, opt.max_chars);
        cliWriteStdout(io, shown);
        if (shown.len < answer.len) {
            var nb: [48]u8 = undefined;
            const note = std.fmt.bufPrint(&nb, "…[+{d} 字节]", .{answer.len - shown.len}) catch "";
            cliWriteStdout(io, note);
        }
        if (shown.len == 0 or shown[shown.len - 1] != '\n') cliWriteStdout(io, "\n");
    }

    return if (error_text != null) 4 else 0;
}

fn runCli(init: std.process.Init, args: []const []const u8) u8 {
    const allocator = init.gpa;
    const io = init.io;
    // main() 已初始化日志；CLI 经 std.process.exit 返回，这里保证日志文件关闭
    defer Log.deinit();
    Log.info(.startup, "CLI {s}", .{if (args.len > 0) args[0] else ""});

    const opt = parseCliArgs(args) orelse {
        cliWriteStderr(io, "参数错误\n\n");
        cliPrintHelp(io, true);
        return 2;
    };

    if (std.mem.eql(u8, opt.command, "help") or
        std.mem.eql(u8, opt.command, "-h") or
        std.mem.eql(u8, opt.command, "--help"))
    {
        cliPrintHelp(io, false);
        return 0;
    }
    if (std.mem.eql(u8, opt.command, "sessions")) return cmdSessions(allocator, io, opt);
    if (std.mem.eql(u8, opt.command, "messages")) return cmdMessages(allocator, io, opt);
    if (std.mem.eql(u8, opt.command, "stats")) return cmdStats(allocator, io, opt);
    if (std.mem.eql(u8, opt.command, "compact")) return cmdCompact(init, opt);
    if (std.mem.eql(u8, opt.command, "new")) return cmdNew(allocator, io, opt);
    if (std.mem.eql(u8, opt.command, "ask")) return cmdAsk(init, opt);

    cliWriteStderr(io, "未知命令\n\n");
    cliPrintHelp(io, true);
    return 2;
}

test "帮助菜单：compact 会执行压缩命令（无数据库时安全报错）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    var compact_idx: ?usize = null;
    for (help_commands, 0..) |hc, i| {
        if (std.mem.eql(u8, hc.name, "compact")) compact_idx = i;
    }
    try std.testing.expect(compact_idx != null);

    state.mode = .help_select;
    state.help_select_index = compact_idx.?;
    state.handleHelpSelectKey(.{ .code = .enter });

    // 菜单选 compact → 打开确认框（默认停在"否"，尚未执行）
    try std.testing.expectEqual(Mode.compact_confirm, state.mode);
    try std.testing.expectEqual(@as(u8, 1), state.confirm_stage);
    try std.testing.expect(!state.confirm_yes);
}

test "压缩提示文案统一为 ▣ 样式" {
    var buf: [128]u8 = undefined;
    const s = formatCompactionNotice(&buf, 8, 1602, 3352);
    try std.testing.expect(std.mem.startsWith(u8, s, "▣ 上下文已压缩"));
    try std.testing.expect(std.mem.indexOf(u8, s, "8 条消息已摘要") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "1602 字节") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "3.3k tok") != null);
}

test "指令识别：/compact 不会被当成聊天发出去" {
    try std.testing.expect(isKnownCommand("compact"));
    try std.testing.expect(isCommandInput("/compact 500"));
    try std.testing.expect(isCommandInput("/compact"));
}

// ───────────────────────── 启动闸门（数据库版本不符） ─────────────────────────
//
// 版本不符时不进入 TUI（避免"静默内存模式"），先弹窗让用户明确选择：
//  - 库比程序旧（升级场景）：询问"重命名旧库为备份并新建空库" / "退出"；
//    选"是"则重命名（旧库数据原样保留为 skynet.old.db），然后正常启动
//    （新库持久化正常）。选"否"或重命名失败 → 退出，零改动。
//  - 库比程序新（降级场景）：告知需升级程序（含项目地址），确认后退出。
// 闸门只做"按用户明确选择的重命名"，绝不写入/删除旧库内容。

const GateChoice = enum { proceed, quit };

/// 闸门弹窗的文案与按钮（文案集中于此，便于调整）
const GateKind = enum { legacy_upgrade, newer_db };

const GateButton = struct {
    label: []const u8,
    choice: GateChoice,
};

// ── 弹窗正文折行（规则同 markdown 表格单元格：优先空格断行、行尾空格丢弃、
//    下一行跳过行首空格；单"词"长于宽度时按字符硬断）──

const WrapCursor = struct { end: usize = 0, next: usize = 0 };

/// 从 `text[start..]` 折出下一行：返回该行内容区间 [start, end) 与下一行起点 next。
/// `start` 处的前导空格会被跳过；返回 null 表示已到末尾。
fn wrapNextLine(text: []const u8, start: usize, width: usize) ?WrapCursor {
    var i = start;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i >= text.len) return null;

    var j = i;
    var col: usize = 0;
    var content_end = i;
    var break_content_end: ?usize = null; // 空格断行：内容截止（空格处）
    var break_next: ?usize = null; // 空格断行：下一行起点（空格之后）
    var overflowed = false;

    while (j < text.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(text[j]) catch 1;
        const clen = @min(len, text.len - j);
        const cp: u21 = if (clen == 1)
            text[j]
        else
            std.unicode.utf8Decode(text[j .. j + clen]) catch 0xFFFD;
        if (cp == '\n') break;
        const cw: usize = tui.render.codepointWidth(cp);
        if (cp == ' ') {
            break_content_end = j;
            break_next = j + clen;
        }
        if (cw > 0 and col + cw > width and col > 0) {
            overflowed = true;
            break;
        }
        content_end = j + clen;
        col += cw;
        j += clen;
    }

    if (overflowed and break_next != null) {
        return .{ .end = break_content_end.?, .next = break_next.? };
    }
    return .{ .end = content_end, .next = j };
}

/// 文本按宽度折行后的行数（空串计 1 行，用于高度估算）
fn wrappedRowCount(text: []const u8, width: usize) usize {
    if (width == 0) return @as(usize, 1);
    if (text.len == 0) return 1;
    var rows: usize = 0;
    var i: usize = 0;
    while (wrapNextLine(text, i, width)) |line| {
        rows += 1;
        if (line.next <= i) break; // 防御：不前进则停止
        i = line.next;
    }
    return @max(rows, 1);
}

/// 把一行文本按宽度折行绘制到内区（从 `y.*` 起；超出内区则停止）。绘制后 `y.*` 指向下一空行。
fn drawWrappedLine(buf: *Buffer, area: Rect, y: *u16, text: []const u8, style: Style) void {
    if (area.width == 0) return;
    var i: usize = 0;
    if (text.len == 0) {
        if (y.* < area.y + area.height) y.* += 1;
        return;
    }
    while (wrapNextLine(text, i, area.width)) |line| {
        if (y.* >= area.y + area.height) return;
        buf.setStringTruncated(area.x, y.*, text[i..line.end], area.width, style);
        y.* += 1;
        if (line.next <= i) return; // 防御：不前进则停止
        i = line.next;
    }
}

fn drawGateFrame(
    buf: *Buffer,
    warning: bool,
    title: []const u8,
    lines: []const []const u8,
    buttons: []const GateButton,
    selected: usize,
) void {
    buf.fillArea(.{ .x = 0, .y = 0, .width = buf.width, .height = buf.height }, ' ', .{ .fg = .reset, .bg = .reset });
    if (buf.width < 12 or buf.height < 6) return;

    const blk = Block{
        .title = title,
        .borders = Borders.ALL,
        .border_style = if (warning) .{ .fg = .red } else .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };

    const area = Rect{ .x = 0, .y = 0, .width = buf.width, .height = buf.height };
    var w: u16 = @intCast(@as(u32, area.width) * 80 / 100);
    if (w > 88) w = 88;
    w = @max(w, @min(area.width, 52));

    // 高度自适应：按内区宽度预估正文折行后的行数（内区 = 弹窗宽 - 2 边框）
    const inner_w: usize = if (w >= 2) w - 2 else 1;
    var body_rows: usize = 0;
    for (lines) |line| body_rows += wrappedRowCount(line, inner_w);
    var h: u16 = @intCast(@min(body_rows + 6, @as(usize, 0xFFFF)));
    if (h > area.height) h = area.height;

    const popup = tui.centeredRectFixed(area, w, h);
    blk.render(popup, buf);
    const inner = blk.inner(popup);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    for (lines) |line| {
        if (y >= inner.y + inner.height) break;
        drawWrappedLine(buf, .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = inner.height }, &y, line, .{ .fg = .white });
    }

    // 按钮行：贴内区最后一行居中
    if (buttons.len == 0) return;
    const btn_y = inner.y + inner.height - 1;
    var total: u16 = 0;
    for (buttons, 0..) |b, bi| {
        total +|= @intCast(tui.render.stringWidth(b.label));
        if (bi + 1 < buttons.len) total +|= 4;
    }
    var x = inner.x + (inner.width -| total) / 2;
    for (buttons, 0..) |b, bi| {
        const style: Style = if (bi == selected)
            .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
        else
            .{ .fg = .white };
        buf.setString(x, btn_y, b.label, style);
        x +|= @intCast(tui.render.stringWidth(b.label));
        if (bi + 1 < buttons.len) x +|= 4;
    }
}

const GateCtx = struct {
    warning: bool,
    title: []const u8,
    lines: []const []const u8,
    buttons: []const GateButton,
    selected: usize,
};

/// 启动闸门：只处理该弹窗的最小事件循环；返回用户选择。
/// 闸门未能运行弹窗时的处理（非交互终端/初始化失败）：输出文本提示后退出
const GateFallback = error{TerminalUnavailable};

fn runStartupGate(
    allocator: Allocator,
    backend: *tui.backend.NativeBackend,
    warning: bool,
    title: []const u8,
    lines: []const []const u8,
    buttons: []const GateButton,
) GateFallback!GateChoice {
    var terminal = Terminal.init(allocator, backend.interface()) catch return error.TerminalUnavailable;
    defer terminal.deinit();
    terminal.hideCursor() catch {};

    // 默认高亮第一个选项（升级场景 = "否：退出程序"——不可逆操作保守优先）
    var selected: usize = 0;

    while (true) {
        const ctx = GateCtx{
            .warning = warning,
            .title = title,
            .lines = lines,
            .buttons = buttons,
            .selected = selected,
        };
        terminal.draw(ctx, struct {
            fn render(c: GateCtx, buf: *Buffer) !void {
                drawGateFrame(buf, c.warning, c.title, c.lines, c.buttons, c.selected);
            }
        }.render) catch return error.TerminalUnavailable;

        const ev = backend.interface().pollEvent(150) catch return error.TerminalUnavailable;
        switch (ev) {
            .key => |key| switch (key.code) {
                .left, .right, .tab, .back_tab => {
                    if (buttons.len > 1) selected = (selected + 1) % buttons.len;
                },
                .enter => return buttons[selected].choice,
                .esc => return .quit,
                .char => |c| {
                    if (c == 'y' or c == 'Y') return buttons[buttons.len - 1].choice;
                    if (c == 'n' or c == 'N') return if (buttons.len > 1) buttons[0].choice else .quit;
                    if (buttons.len == 1) return buttons[0].choice;
                },
                else => {},
            },
            .resize => |size| {
                terminal.resize(.{ .width = size.width, .height = size.height }) catch {};
            },
            else => {},
        }
    }
}

/// 启动闸门的结果（供 main 决定退出码/提示/后续启动）
const GateOutcome = enum {
    /// 无版本问题：照常启动
    normal,
    /// 旧库已经用户确认重命名；照常启动（将创建新库）
    new_db,
    /// 用户选择退出（未做任何改动）
    quit_cancelled,
    /// 库比程序新：已告知需升级
    quit_newer_db,
    /// 重命名失败（文件未改动）
    quit_rename_failed,
    /// 无法运行弹窗（非交互终端）：已用文本提示，未做任何改动
    quit_terminal_unavailable,
};

/// 判定并处理版本不符：弹窗让用户明确选择（不静默落入内存模式）。
/// 文案中的版本号与备份名均取实际值。
fn runVersionGate(allocator: Allocator, io: Io, backend: *tui.backend.NativeBackend, db_path: []const u8) GateOutcome {
    // 尊重 -db（与 TUI 打开库的路径一致）；CLI 子命令的 -db 走 fail-fast（见 cliOpenDb）
    const path_z = allocator.dupeSentinel(u8, db_path, 0) catch return .normal;
    defer allocator.free(path_z);
    const path: [:0]const u8 = path_z;
    const mm = db_mod.probeVersionMismatch(allocator, io, path) orelse return .normal;
    if (mm.db_version == mm.program_version) return .normal; // 版本一致：打开失败另有原因，维持原流程

    if (mm.dbIsOlder()) {
        // 可迁移（migration_min_version ≤ 库版本 < 当前）：提示将自动迁移 + 备份，确认后继续。
        // 实际迁移在 openFile 里执行（备份名 `<base>.v{old}.bak.db`）。
        if (mm.db_version >= db_mod.Db.migration_min_version) {
            var lines3: [5][]const u8 = undefined;
            lines3[0] = std.fmt.allocPrint(allocator, "当前数据库为旧版结构（schema v{d}，当前 v{d}）。请选择是否自动迁移：", .{ mm.db_version, mm.program_version }) catch "";
            lines3[1] = std.fmt.allocPrint(allocator, "先整库备份（{s}.v{d}.bak.db），再逐级升级表结构；", .{ std.fs.path.basename(path), mm.db_version }) catch "";
            lines3[2] = "备份文件会保留，可自行找回或删除。";
            lines3[3] = "";
            lines3[4] = "";
            defer {
                allocator.free(lines3[0]);
                allocator.free(lines3[1]);
            }
            const buttons3 = [_]GateButton{
                .{ .label = "[ 否：退出程序 ]", .choice = .quit },
                .{ .label = "[ 是：备份并迁移 ]", .choice = .proceed },
            };
            const choice3 = runStartupGate(allocator, backend, false, " 检测到旧版本数据库 · 可自动迁移 ", &lines3, &buttons3) catch {
                cliWriteStdout(io, "检测到旧版本数据库（可自动迁移）：请在交互终端中启动以便确认。\n");
                return .quit_terminal_unavailable;
            };
            if (choice3 != .proceed) return .quit_cancelled;
            return .normal; // 放行：openFile 会完成备份 + 迁移
        }

        // 过旧（< migration_min_version）：无迁移路径，询问"重命名并继续" / "退出"
        const backup_name = db_mod.pickLegacyBackupName(allocator, io, path) catch null;
        defer if (backup_name) |b| allocator.free(b);
        const backup: []const u8 = if (backup_name) |b| b else "skynet.old.db";

        var lines: [9][]const u8 = undefined;
        lines[0] = std.fmt.allocPrint(allocator, "当前数据库为旧版结构（schema v{d} ≠ 当前 v{d}）。是否将其重命名为 {s}", .{ mm.db_version, mm.program_version, backup }) catch "";
        lines[1] = "(数据原样保留、不做任何修改)，并创建全新的 skynet.db 继续使用？";
        lines[2] = "";
        lines[3] = std.fmt.allocPrint(allocator, "旧会话记录仍在 {s} 中，之后可请 AI 帮你迁移：把该文件与 SkyNet 源码一起", .{backup}) catch "";
        lines[4] = "交给它，写一个一次性转换脚本即可（Python 标准库的 sqlite3 最适合这类工作），";
        lines[5] = "也可以直接在这里让 SkyNet 代写。";
        lines[6] = "";
        lines[7] = "说明：项目尚在起步阶段，作者有意不内置自动迁移（避免历史包袱，稳定后再专门设计），详见 README。";
        lines[8] = "";
        defer {
            allocator.free(lines[0]);
            allocator.free(lines[3]);
        }
        const buttons = [_]GateButton{
            .{ .label = "[ 否：退出程序 ]", .choice = .quit },
            .{ .label = "[ 是：重命名并继续 ]", .choice = .proceed },
        };
        const choice = runStartupGate(allocator, backend, false, " 检测到旧版本数据库 ", &lines, &buttons) catch {
            // 非交互终端（管道/无法初始化）：退化为文本说明后退出，不静默进行
            cliWriteStdout(io, "检测到旧版本数据库（schema 版本不符）：请在交互终端中启动以便选择处理方式。\n");
            cliWriteStdout(io, "如需迁移旧数据：把 skynet.db 与 SkyNet 源码交给 AI 写一次性转换脚本（详见 README）。\n");
            return .quit_terminal_unavailable;
        };
        if (choice != .proceed) return .quit_cancelled;

        const used = db_mod.renameLegacyDbFiles(allocator, io, path) catch {
            Log.err(.db, "旧库重命名失败（文件未改动）: {s}", .{path});
            return .quit_rename_failed;
        };
        defer allocator.free(used);
        Log.info(.startup, "已重命名旧库为 {s}，将创建新库", .{used});
        const n = @min(used.len, g_gate_backup_name.buf.len);
        @memcpy(g_gate_backup_name.buf[0..n], used[0..n]);
        g_gate_backup_name.len = n;
        g_gate_mismatch = mm;
        return .new_db;
    }

    // 降级场景：库比程序新——告知升级（含项目地址），确认后退出
    g_gate_mismatch = mm;
    var lines2: [7][]const u8 = undefined;
    lines2[0] = std.fmt.allocPrint(allocator, "当前数据库的 schema 版本为 v{d}，本程序支持的版本为 v{d}。该库由更新版本的", .{ mm.db_version, mm.program_version }) catch "";
    lines2[1] = "SkyNet 创建或使用过——为避免损坏数据，本程序不会打开它，也不会做任何修改。";
    lines2[2] = "";
    lines2[3] = "请升级 SkyNet 后重试。项目地址：";
    lines2[4] = "https://github.com/NeonMedusa/SkyNet";
    lines2[5] = "";
    lines2[6] = "";
    defer allocator.free(lines2[0]);
    const buttons2 = [_]GateButton{.{ .label = "[ 知道了 ]", .choice = .quit }};
    _ = runStartupGate(allocator, backend, true, " 数据库版本过新 · 无法启动 ", &lines2, &buttons2) catch .quit;
    return .quit_newer_db;
}

/// 闸门结果（跨 runVersionGate 与启动流程传递的少量状态）
var g_gate_backup_name: struct { buf: [512]u8 = undefined, len: usize = 0 } = .{};
var g_gate_mismatch: db_mod.VersionMismatch = .{};

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    // 数据目录（exe 旁 data\；拿不到时退回 cwd 的相对路径——旧行为）
    const data = paths.resolveDataDir(io, allocator);
    defer if (data) |d| allocator.free(d.path);
    const data_dir: []const u8 = if (data) |d| d.path else "";

    // 日志（<数据目录>/logs/；`SKYNET_LOG=off|error|warn|info|debug` 覆盖级别）
    Log.init(io, allocator, init.environ_map.get("SKYNET_LOG") orelse "", data_dir);
    // CLI 分支经 std.process.exit 退出（本 defer 不执行），runCli 内部自行 deinit
    defer Log.deinit();

    // 无界面子命令（ask/new/sessions/messages/help）：不初始化终端，直接执行后退出
    // TUI 的默认库：数据目录内 skynet.db（显式 -db 覆盖；见下方解析）
    const default_db_path_owned: ?[]u8 = if (data_dir.len > 0) (paths.join(allocator, data_dir, "skynet.db") catch null) else null;
    defer if (default_db_path_owned) |p| allocator.free(p);
    var tui_db_path: []const u8 = default_db_path_owned orelse "skynet.db";
    var tui_db_path_owned: ?[]u8 = null;
    defer if (tui_db_path_owned) |p| allocator.free(p);
    // TUI 的默认配置：数据目录内 config.json（缺失时自动生成）
    const tui_cfg_path_owned: ?[]u8 = if (data_dir.len > 0) (paths.join(allocator, data_dir, "config.json") catch null) else null;
    defer if (tui_cfg_path_owned) |p| allocator.free(p);
    {
        var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
        defer arg_it.deinit();
        _ = arg_it.next(); // 程序名
        var arg_list = std.ArrayListUnmanaged([]const u8).empty;
        defer arg_list.deinit(allocator);
        while (arg_it.next()) |a| try arg_list.append(allocator, a);
        if (arg_list.items.len > 0 and isCliCommand(arg_list.items[0])) {
            std.process.exit(runCli(init, arg_list.items));
        }
        // TUI 分支：同样解析 -db（与 CLI 子命令一致；默认数据目录内 skynet.db）。
        // 参数切片归属 arg_it（块结束即释放）——必须复制到长生命周期内存。
        if (arg_list.items.len > 0) {
            if (cli.parseCliArgs(arg_list.items)) |parsed| {
                if (parsed.db_path.len > 0) {
                    if (allocator.dupe(u8, parsed.db_path)) |copy| {
                        tui_db_path_owned = copy;
                        tui_db_path = copy;
                    } else |_| {}
                }
            }
        }
    }

    var backend = try tui.backend.init(allocator, io);
    defer backend.deinit();

    // 启动闸门：数据库版本不符时先弹窗让用户明确选择（不静默进入内存模式）
    const gate = runVersionGate(allocator, io, &backend, tui_db_path);
    switch (gate) {
        .quit_cancelled => {
            cliWriteStdout(io, "已取消：未对任何文件做改动。旧数据如需迁移，把 skynet.db 与 SkyNet 源码交给 AI 写一次性转换脚本即可（详见 README）。\n");
            return 0;
        },
        .quit_newer_db => {
            var eb: [320]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "错误: 数据库 schema 版本过新（库 v{d} > 程序 v{d}）——已拒绝打开，未对文件做任何修改。\n请升级 SkyNet 到最新版本后重试：https://github.com/NeonMedusa/SkyNet\n", .{ g_gate_mismatch.db_version, g_gate_mismatch.program_version }) catch "错误: 数据库版本过新——请升级 SkyNet 后重试：https://github.com/NeonMedusa/SkyNet\n";
            cliWriteStderr(io, msg);
            return 4;
        },
        .quit_rename_failed => {
            cliWriteStderr(io, "错误: 重命名旧数据库失败（文件未被改动）。请检查是否有其他程序占用 skynet.db，或手动改名后重启。\n");
            return 4;
        },
        .quit_terminal_unavailable => return 4,
        .normal, .new_db => {},
    }

    var terminal = try Terminal.init(allocator, backend.interface());
    defer terminal.deinit();

    // 先隐藏：进入主循环后按模式切换（正常模式显示在输入框插入点、形状为
    // 闪烁方块；菜单模式隐藏；见循环内 want_cursor）
    try terminal.hideCursor();
    // 启用鼠标上报（滚轮滚动聊天）；退出时务必关闭，避免终端停留在鼠标模式
    try terminal.enableMouse();
    defer terminal.disableMouse() catch {};

    // 加载配置
    var state = AppState{};
    state.io = io;
    state.allocator = allocator;
    state.input.allocator = allocator;
    state.dialog_input.allocator = allocator;
    state.environ_map = init.environ_map;
    state.tool_tmp_dir = AppState.resolveToolTmpDir(allocator, io) orelse &.{};
    // 启动目录：会话 work_dir 为空/失效时的回退基准（工具 cwd 的默认值）
    state.default_cwd = blk: {
        const z = std.process.currentPathAlloc(io, allocator) catch break :blk allocator.dupe(u8, ".") catch &.{};
        defer allocator.free(z);
        break :blk allocator.dupe(u8, z) catch &.{};
    };
    state.config.loadFile(io, allocator, tui_cfg_path_owned orelse "config.json", true);
    state.rebuildProxyEnv();
    state.keep_recent_tokens = state.config.keep_recent_tokens; // 设置页：保留窗口默认值
    state.auto_compact_pct = state.config.auto_compact_pct; // 设置页：自动压缩阈值
    // 模糊宽度策略（①←≤…按 1 列还是 2 列）：必须在首次绘制前应用
    applyAmbiguousWidth(&state);

    // 打开数据库并恢复/新建会话（尊重 -db；默认 skynet.db，与 CLI 子命令一致）
    var db_open_err: ?anyerror = null;
    const db_path_z = allocator.dupeSentinel(u8, tui_db_path, 0) catch null;
    defer if (db_path_z) |p| allocator.free(p);
    state.db = if (db_path_z) |p|
        db_mod.Db.openFile(allocator, io, p) catch |e| blk: {
            db_open_err = e;
            break :blk null;
        }
    else
        null;
    // 窗口化/懒加载：长会话只物化视口附近的消息内容（见 updateMessageWindow /
    // loadSessionLazy）。必须在 loadSessionContent 之前打开，否则会走全量加载路径。
    state.windowing_enabled = true;
    if (state.db) |*db| {
        const latest = db.latestSession() catch null;
        if (latest) |s| {
            state.loadSessionContent(s.id);
        } else {
            state.session_id = db.createSession("") catch 0;
            state.appendHistory("system", system_prompt);
        }
    } else {
        // 数据库不可用时退化为纯内存模式
        state.appendHistory("system", system_prompt);
    }
    // 启动兜底：新设计下无估算（无数据即 0%，由 seedUsageFromDb 归零），此处无需处理
    state.ensureUsageDisplayed();
    Log.info(.startup, "TUI 启动 db={s} session={d} provider={s} model={s}", .{
        if (state.db != null) "ok" else "memory",
        state.session_id,
        state.config.current_provider_name,
        state.config.current_model,
    });

    // 清理过期的工具临时文件（保留最近 7 天：会话历史里的 stub 可能仍引用）
    _ = tools_mod.cleanupStaleTempFiles(
        io,
        if (state.tool_tmp_dir.len > 0) state.tool_tmp_dir else null,
        init.environ_map,
        std.Io.Timestamp.now(io, .awake).toMilliseconds(),
        7 * 24 * 60 * 60 * 1000,
    );

    if (state.config.providers.items.len > 0) {
        if (state.config.current_model.len > 0) {
            if (state.currentProviderIndex()) |idx| {
                state.addRecentModel(idx, state.config.current_model);
            }
        }
    } else {
        state.addMessage("尚无提供商，输入 /models 后按 Ctrl+A 添加", .{ .fg = .dark_gray });
    }
    if (db_open_err) |e| {
        if (e == error.SchemaVersionMismatch) {
            state.addMessage("警告: 数据库 schema 版本与程序不符，已拒绝打开（不迁移、不删除；详见日志）。本次对话不会持久化", .{ .fg = .red });
        } else if (db_mod.Db.isMigrationError(e)) {
            // 迁移失败：告知备份位置（可手动恢复）与排查途径
            var mb: [768]u8 = undefined;
            const backup = db_mod.Db.lastMigrateBackup();
            const m = if (backup.len > 0)
                std.fmt.bufPrint(&mb, "错误: 数据库迁移失败，已中止（详见日志）。迁移前的备份保留在 {s}，可手动恢复；本次对话不会持久化。", .{backup}) catch "错误: 数据库迁移失败（详见日志）。本次对话不会持久化。"
            else
                "错误: 数据库迁移失败，已中止（详见日志）。本次对话不会持久化。";
            state.addMessage(m, .{ .fg = .red });
        } else {
            state.addMessage("警告: 数据库打开失败，本次对话不会持久化", .{ .fg = .red });
        }
    }
    // 闸门重命名过旧库：对话区留下说明（红 + 灰两段），并提示迁移途径
    if (gate == .new_db) {
        const backup = g_gate_backup_name.buf[0..g_gate_backup_name.len];
        var mb1: [640]u8 = undefined;
        const m1 = std.fmt.bufPrint(&mb1, "警告: 检测到旧版本数据库（schema v{d} ≠ 当前 v{d}）。旧库已原样重命名为 {s}，并创建了新的 skynet.db——本次对话会正常保存。", .{ g_gate_mismatch.db_version, g_gate_mismatch.program_version, backup }) catch "";
        state.addMessage(m1, .{ .fg = .red });
        var mb2: [768]u8 = undefined;
        const m2 = std.fmt.bufPrint(&mb2, "旧的会话记录仍在 {s} 中（数据未做任何修改）。如需迁移：把该文件与 SkyNet 源码一起交给 AI，请它写一个一次性转换脚本即可（Python 标准库的 sqlite3 最适合这类工作），也可以直接在这里让 SkyNet 代写。", .{backup}) catch "";
        state.addMessage(m2, .{ .fg = .dark_gray });
    }
    defer {
        // 生成中退出：中断并等待线程结束，保留已生成内容
        if (state.streamStatus() != .idle) {
            state.stream_cancel.store(true, .release);
            state.finalizeStream(null);
        }
        if (state.db) |*db| db.deinit();
        state.config.deinit(state.allocator);
        for (state.history.items) |msg| {
            freeMessage(state.allocator, msg);
        }
        state.history.deinit(state.allocator);
        if (state.work_dir.len > 0) state.allocator.free(state.work_dir);
        if (state.default_cwd.len > 0) state.allocator.free(state.default_cwd);
        for (state.messages.items) |msg| {
            state.freeDisplayMessage(msg);
        }
        state.messages.deinit(state.allocator);
        state.stream_buf.deinit(state.allocator);
        state.stream_reasoning_buf.deinit(state.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(state.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(state.allocator);
        // 压缩线程：取消并收尾后释放缓冲
        if (state.compact_status.load(.acquire) != 0) {
            state.compact_cancel.store(true, .release);
            state.finalizeCompaction();
        }
        state.compact_buf.deinit(state.allocator);

        state.compact_reasoning_buf.deinit(state.allocator);
        state.releaseProxyProbe();
        state.freeModelSelectModels();
        state.input.deinit();
        state.dialog_input.deinit();
    }

    // 输入框真实光标的显隐（按模式切换，仅在变化时调用终端 API）
    var cursor_visible = false;

    while (state.running) {
        // 流式回复：取出增量、检测结束
        if (state.streamStatus() != .idle) state.pumpStream();
        // 空闲看门狗：半开连接（服务端不发也不关）时唤醒阻塞读
        state.streamWatchdog();
        // 异步压缩：消费摘要增量 / 完成收尾
        state.pumpCompaction();
        // 设置页代理探测结果轮询（不阻塞主循环）
        state.pollProxyProbe();
        // 发送拦截提示：封锁解除后复位提示标志（一次封锁只提示一条）
        state.refreshLimitNoticeFlag();

        // 其他进程（CLI）写入当前会话时增量刷新
        state.pollExternalUpdates();

        // 边缘拖动自动滚动：先滚动，绘制后用新行映射重算选区端点
        var did_autoscroll = false;
        if (state.auto_scroll_dir != 0) {
            switch (state.sel_area) {
                .messages => {
                    if (state.auto_scroll_dir < 0) {
                        state.scrollUp(1); // 向更早的内容滚动
                    } else {
                        state.scrollDown(1); // 向更新的内容滚动
                    }
                },
                .input => {
                    state.input.scrollView(
                        state.auto_scroll_dir < 0,
                        state.input_wrap_width,
                        state.input_content_rows,
                    );
                },
            }
            did_autoscroll = true;
        }

        // 自动滚动期间缩短轮询间隔；流式输出期间保持高刷新率
        const poll_timeout: u32 = if (state.auto_scroll_dir != 0)
            30
        else if (state.isStreaming() or state.isCompacting())
            16
        else
            80;

        // 先绘制再等待事件：sel_rows 里保存的是指向消息内容的指针，
        // 而下一轮开头的 pumpStream 会重分配内容。若在事件之后再绘制，
        // 鼠标命中测试就会用到悬空的行映射（流式输出时点鼠标会崩溃）。
        // 输入框光标坐标在 render 回调内才算得出：通过 ctx 写入 terminal.pending_cursor，
        // 由 flush 作为帧尾指令随同步块一并输出（单一字节流通道，时序确定；
        // IME 组合串/候选窗跟随物理光标，定位必须与帧同通道，否则会闪烁）。
        // 光标显隐在 draw 之后按模式切换（见下方 want_cursor）
        const Ctx = struct { s: *AppState, term: *Terminal };
        try terminal.draw(Ctx{ .s = &state, .term = &terminal }, struct {
            fn render(ctx: Ctx, buf: *Buffer) !void {
                drawFrame(ctx.s, buf);
                ctx.term.pending_cursor = if (ctx.s.term_cursor_valid)
                    .{ ctx.s.term_cursor_x, ctx.s.term_cursor_y }
                else
                    null;
            }
        }.render);

        // 输入框真实光标的显隐与形状：带输入焦点的模式（主输入框/重命名框/表单字段/cwd 编辑框）
        // 显示为"闪烁方块"（DECSCUSR 1 q，终端原生渲染：粗方块观感 + 原生闪烁，
        // 且不与 IME 组合串冲突）；其余菜单/弹窗隐藏；仅在状态变化时调用终端 API。
        // 坐标由各绘制函数写入 term_cursor_x/y（后绘制的叠加层覆盖主输入框的值）。
        const want_cursor = state.term_cursor_valid and switch (state.mode) {
            .normal, .provider_add, .session_rename, .cwd_edit => true,
            .settings => state.settings_edit,
            else => false,
        };
        if (want_cursor != cursor_visible) {
            if (want_cursor) {
                terminal.showCursor() catch {};
                terminal.setCursorShape(.blinking_block) catch {};
            } else {
                terminal.hideCursor() catch {};
            }
            cursor_visible = want_cursor;
        }

        if (did_autoscroll) {
            state.refreshDragSelection();
        }

        // 一次绘制后连续排空已缓冲的事件：快速拖动鼠标时终端会按字符格逐个
        // 上报移动事件（一次读取里排入多个），若每帧只处理一个，选中高亮就会
        // 逐个事件"追赶"鼠标。首个事件按 poll_timeout 等待，其余非阻塞取走；
        // resize 会重排终端缓冲，处理完立即跳出本帧（下帧重绘后继续）。
        var wait_ms = poll_timeout;
        var drained: usize = 0;
        while (drained < max_events_per_frame) : (drained += 1) {
            const event = try backend.interface().pollEvent(wait_ms);
            wait_ms = 0;
            if (event == .none) break;
            try handleTerminalEvent(&state, &terminal, event);
            if (event == .resize) break;
        }
    }

    try terminal.showCursor();
    return 0;
}

/// 处理单个终端事件（从 runTui 主循环抽出：主循环一次绘制后批量排空事件，
/// 见那里的排空注释；本函数只做分发与状态更新）。
fn handleTerminalEvent(state: *AppState, terminal: *Terminal, event: tui.Event) !void {
    switch (event) {
        .key => |key| {
            switch (state.mode) {
                .model_select => state.handleModelSelectKey(key),
                .provider_models => state.handleProviderModelsKey(key),
                .provider_add => state.handleProviderAddKey(key),
                .provider_confirm => state.handleProviderConfirmKey(key),
                .compact_confirm => state.handleCompactConfirmKey(key),
                .thinking_select => state.handleThinkingSelectKey(key),
                .settings => state.handleSettingsKey(key),
                .settings_reset_confirm => state.handleSettingsResetConfirmKey(key),
                .preset_select => state.handlePresetSelectKey(key),
                .session_select => state.handleSessionSelectKey(key),
                .session_confirm => state.handleSessionConfirmKey(key),
                .session_rename => state.handleSessionRenameKey(key),
                .cwd_edit => state.handleCwdEditKey(key),
                .help_select => state.handleHelpSelectKey(key),
                else => state.handleNormalKey(key),
            }
        },
        .paste => |text| {
            // 终端包裹的粘贴内容（bracketed paste）：替换选中内容并插入
            switch (state.mode) {
                .normal => {
                    if (state.sel_active) {
                        if (state.sel_area == .input) {
                            state.deleteInputSelection();
                        } else {
                            state.clearSelection();
                        }
                    }
                    const inserted = insertPastedText(state.allocator, &state.input, text, 0);
                    if (inserted == 0 and text.len > 0) {
                        state.setToast("粘贴内容超过输入框上限，已忽略");
                    }
                },
                .provider_add => {
                    // 表单字段同样支持粘贴（密钥/地址通常靠粘贴输入）；
                    // TextInput.insertBytes 有选区时内置替换，故传真实选区长度作基准
                    const form_sel_len: usize = if (state.providerFormActiveInput().selectionRange()) |r| r[1] - r[0] else 0;
                    const inserted = insertPastedText(state.allocator, state.providerFormActiveInput(), text, form_sel_len);
                    if (inserted == 0 and text.len > 0) {
                        state.setToast("粘贴内容超过字段上限，已忽略");
                    }
                },
                .settings => {
                    if (state.settings_edit) {
                        const id = if (settings_layout[state.settings_index].id) |x| x else .restore_defaults;
                        var filtered: [96]u8 = undefined;
                        var paste_text: []const u8 = text;
                        if (!isTextSetting(id)) {
                            // 数字行：粘贴按允许字符过滤（与键入同一白名单）
                            var n: usize = 0;
                            for (text) |ch| {
                                if (settingsCharAllowed(id, ch)) {
                                    if (n >= filtered.len) break;
                                    filtered[n] = ch;
                                    n += 1;
                                }
                            }
                            paste_text = filtered[0..n];
                        }
                        const inserted = state.settingsEditInsert(paste_text);
                        if (paste_text.len > 0 and inserted < paste_text.len) {
                            state.setToast(if (inserted == 0) "粘贴内容超过字段上限（96 字节），已忽略" else "粘贴内容超过字段上限（96 字节），已截断");
                        }
                    }
                },
                .session_rename, .cwd_edit => {
                    // 对话框输入框：有选区先替换（TextArea 不自动处理）
                    if (state.dialogSelectionRange()) |r| state.dialog_input.deleteRange(r[0], r[1]);
                    _ = insertPastedText(state.allocator, &state.dialog_input, text, 0);
                    if (state.mode == .cwd_edit) state.cwd_edit_error_len = 0;
                },
                else => {},
            }
        },
        .mouse => |m| {
            if (state.mode == .session_rename or state.mode == .cwd_edit) {
                // 对话框输入框：点击定位 + 拖动框选（与主输入框/表单一致的交互）
                switch (m.kind) {
                    .down => {
                        if (m.button == .left) {
                            if (state.dialogPointAt(m.x, m.y)) |off| {
                                state.dialog_input.setCursor(off);
                                state.dialog_drag = .{ .active = true, .anchor = off };
                            }
                        }
                    },
                    .moved => {
                        if (state.dialog_drag.active) {
                            if (state.dialogPointAt(m.x, m.y)) |off| {
                                const a = state.dialog_drag.anchor;
                                if (a == off) {
                                    state.dialog_input.sel_range = null;
                                } else {
                                    state.dialog_input.sel_range = .{ @min(a, off), @max(a, off) };
                                    state.dialog_input.cursor = off;
                                }
                            }
                        }
                    },
                    .up => state.dialog_drag.active = false,
                    else => {},
                }
                return;
            }
            if (state.mode == .provider_add) {
                // 表单字段：点击定位 + 拖动框选（与主输入框一致的交互）
                switch (m.kind) {
                    .down => {
                        if (m.button == .left) {
                            if (providerFormPointAt(state, m.x, m.y)) |p| {
                                const input = switch (p.field) {
                                    0 => &state.provider_form_name,
                                    1 => &state.provider_form_url,
                                    2 => &state.provider_form_key,
                                    else => &state.provider_form_key_env,
                                };
                                // 点中的字段成为当前字段（焦点与光标同步）
                                state.provider_form_field = p.field;
                                state.providerFormUpdateFocus();
                                input.setCursor(p.off);
                                state.provider_form_drag = .{ .active = true, .field = p.field, .anchor = p.off };
                            }
                        }
                    },
                    .moved => {
                        if (state.provider_form_drag.active) {
                            if (providerFormPointAt(state, m.x, m.y)) |p| {
                                if (p.field == state.provider_form_drag.field) {
                                    const input = switch (p.field) {
                                        0 => &state.provider_form_name,
                                        1 => &state.provider_form_url,
                                        2 => &state.provider_form_key,
                                        else => &state.provider_form_key_env,
                                    };
                                    const a = state.provider_form_drag.anchor;
                                    const b = p.off;
                                    if (a == b) {
                                        input.sel_range = null;
                                    } else {
                                        input.sel_range = .{ @min(a, b), @max(a, b) };
                                        input.cursor = b;
                                    }
                                }
                            }
                        }
                    },
                    .up => state.provider_form_drag.active = false,
                    else => {},
                }
                return;
            }
            if (state.mode == .normal) {
                switch (m.kind) {
                    .down => {
                        if (m.button == .left) {
                            if (thoughtRowAt(state, m.y)) |tmsg| {
                                toggleThought(state, tmsg);
                            } else if (state.pointFromScreenStrict(m.x, m.y)) |p| {
                                state.sel_area = .messages;
                                state.sel_anchor = p;
                                state.sel_current = p;
                                state.sel_active = true;
                                state.sel_dragging = true;
                                state.drag_x = m.x;
                                state.drag_y = m.y;
                                state.auto_scroll_dir = 0;
                            } else if (state.pointFromInputStrict(m.x, m.y)) |p| {
                                // 单击定位输入光标（不改变视口），同时作为选区锚点
                                state.input.setCursor(p.off);
                                state.sel_area = .input;
                                state.sel_anchor = p;
                                state.sel_current = p;
                                state.sel_active = true;
                                state.sel_dragging = true;
                                state.drag_x = m.x;
                                state.drag_y = m.y;
                                state.auto_scroll_dir = 0;
                            } else {
                                state.clearSelection();
                            }
                        }
                    },
                    .moved => {
                        if (state.sel_dragging) {
                            state.drag_x = m.x;
                            state.drag_y = m.y;
                            const p = switch (state.sel_area) {
                                .messages => state.pointFromScreen(m.x, m.y),
                                .input => state.pointFromInputClamped(m.x, m.y),
                            };
                            if (p) |pt| state.sel_current = pt;
                            state.updateAutoScrollDir();
                        }
                    },
                    .up => {
                        if (state.sel_dragging) {
                            state.stopDragging();
                            // 单击（未拖动）视为清除选择
                            if (state.sel_anchor.msg == state.sel_current.msg and
                                state.sel_anchor.source == state.sel_current.source and
                                state.sel_anchor.off == state.sel_current.off)
                            {
                                state.clearSelection();
                            }
                        }
                    },
                    .scroll_up => {
                        // 滚轮按鼠标所在区域路由：输入框上方滚输入框，否则滚消息
                        if (state.input_box_top > 0 and m.y >= state.input_box_top) {
                            state.input.scrollView(true, state.input_wrap_width, state.input_content_rows);
                        } else {
                            state.scrollUp(3);
                        }
                    },
                    .scroll_down => {
                        if (state.input_box_top > 0 and m.y >= state.input_box_top) {
                            state.input.scrollView(false, state.input_wrap_width, state.input_content_rows);
                        } else {
                            state.scrollDown(3);
                        }
                    },
                    else => {},
                }
            }
        },
        .resize => |size| {
            try terminal.resize(.{ .width = size.width, .height = size.height });
            state.terminal_height = size.height;
        },
        else => {},
    }
}

/// 复制字符串并清洗非法 UTF-8（输入合法时等价于 dupe）
fn sanitizeDup(allocator: Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(s)) return allocator.dupe(u8, s);
    return ai.sanitizeUtf8(allocator, s);
}

/// 工具调用 → JSON 文本（落库用）
fn toolCallsToJson(allocator: Allocator, calls: []const ai.ToolCall) error{OutOfMemory}![]u8 {
    const Raw = struct { id: []const u8, name: []const u8, arguments: []const u8 };
    const list = try allocator.alloc(Raw, calls.len);
    defer allocator.free(list);
    for (calls, 0..) |c, i| {
        list[i] = .{ .id = c.id, .name = c.name, .arguments = c.arguments };
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(list, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// 解析落库的工具调用 JSON 文本；失败返回 null
fn parseToolCalls(allocator: Allocator, json: []const u8) ?[]ai.ToolCall {
    if (json.len == 0) return null;
    const Raw = struct { id: []const u8 = "", name: []const u8 = "", arguments: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky([]Raw, allocator, json, .{ .ignore_unknown_fields = true }) catch return null;
    const list = allocator.alloc(ai.ToolCall, parsed.len) catch return null;
    for (parsed, 0..) |r, i| {
        list[i] = .{ .id = r.id, .name = r.name, .arguments = r.arguments };
    }
    return list;
}

/// 工具 → 块渲染类型：见 display.zig 的 toolBlockKind（此处仅保留注释占位）

// （extractJsonString / extractJsonInt / extractJsonBool 已迁至 display.zig）

// （formatBytes 已迁至 display.zig）

/// token 数量的紧凑显示（1.2k / 3.4M）
fn formatCount(buf: []u8, n: u64) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    if (n < 1_000_000) {
        const scaled = n / 100;
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ scaled / 10, scaled % 10 }) catch "?";
    }
    const scaled = n / 100_000;
    return std.fmt.bufPrint(buf, "{d}.{d}M", .{ scaled / 10, scaled % 10 }) catch "?";
}

/// 模型上下文窗口大小（/models 不返回该信息，按模型名启发式匹配）
fn contextUsagePercent(used: u64, ctx: u64) u64 {
    if (ctx == 0) return 0;
    return @min(used * 100 / ctx, 999);
}

// ── 模糊宽度（config.json: ambiguous_width）──
// EAW=Ambiguous 字符（①←≤…等）的排版策略，三档：
//   auto（默认） = 窄基底 + 内置推荐名单（明显被单格字形挤压的字符族按 2 列）
//   wide         = 纯 2 列（渲染层自动补续格，CJK 传统）
//   narrow       = 纯 1 列（opencode/string-width 等生态默认）
// 用户的 width_overrides 永远最高优先（想抵消 auto 的加宽就写进 narrow 名单）。

const AmbiguousMode = enum { auto, wide, narrow };

/// 档位解析：显式 wide/narrow；""/"auto" 及未知值一律按 auto
fn parseAmbiguousMode(mode: []const u8) AmbiguousMode {
    if (std.mem.eql(u8, mode, "wide")) return .wide;
    if (std.mem.eql(u8, mode, "narrow")) return .narrow;
    return .auto;
}

const AutoWideRange = struct { lo: u21, hi: u21 };

/// auto 档内置的「推荐宽字符」名单（由项目作者长期维护：
/// 以后发现「单格字形被挤压」的字符族，直接往这里加范围即可）。
/// 仅 auto 档生效；显式 wide/narrow 是纯档位、不叠加本名单；
/// 用户 width_overrides（含 narrow）永远优先于本名单。
const auto_recommended_wide = [_]AutoWideRange{
    // 带圈/带括号数字与字母（①-⑳、⑴-⒇、⒈-⒛ 及 ⒜-ⓩ、⓵-⓿；含 ⓪——官方
    // EAW=N，但同族字形，一并加宽保持一致）。单格渲染时圈圈明显相叠，默认加宽修正。
    .{ .lo = 0x2460, .hi = 0x24FF },
    // 候选（暂未启用）：U+1F100-U+1F10A「数字+句点」补充面组合，出现频率低。
};

/// 应用模糊宽度档位与覆盖名单到渲染层（TUI 启动时调用一次）
fn applyAmbiguousWidth(state: *AppState) void {
    const mode = parseAmbiguousMode(state.config.ambiguous_width);
    tui.render.width_mod.ambiguous_width = switch (mode) {
        .wide => .wide,
        .narrow, .auto => .narrow, // auto 基底为窄，靠推荐名单做定向加宽
    };

    // 用户覆盖名单（可只配一侧；空名单即清空）
    var wide_list: std.ArrayListUnmanaged(u21) = .empty;
    defer wide_list.deinit(state.allocator);
    var narrow_list: std.ArrayListUnmanaged(u21) = .empty;
    defer narrow_list.deinit(state.allocator);
    parseWidthOverrides(state.allocator, state.config.width_overrides_wide, &wide_list);
    parseWidthOverrides(state.allocator, state.config.width_overrides_narrow, &narrow_list);

    // auto：叠加内置推荐名单；用户 narrow 名单优先（冲突的条目不加入）
    if (mode == .auto) appendAutoRecommended(state.allocator, &wide_list, narrow_list.items);

    tui.render.width_mod.setWidthOverrides(wide_list.items, narrow_list.items);
}

/// 把内置推荐名单追加进 wide 名单（渲染层上限截断；用户 narrow 名单里的字符跳过）
fn appendAutoRecommended(allocator: Allocator, wide_list: *std.ArrayListUnmanaged(u21), user_narrow: []const u21) void {
    const max = tui.render.width_mod.max_width_overrides;
    for (auto_recommended_wide) |r| {
        var cp: u32 = r.lo;
        while (cp <= r.hi) : (cp += 1) {
            const c: u21 = @intCast(cp);
            if (user_narrow.len > 0 and std.mem.indexOfScalar(u21, user_narrow, c) != null) continue;
            if (wide_list.items.len >= max) return;
            wide_list.append(allocator, c) catch return;
        }
    }
}

/// 解析宽度覆盖名单（config.json 的 width_overrides.wide/narrow）：
/// 空白/逗号分隔的 token，支持 "U+XXXX"（单点）、"U+XXXX-U+YYYY"（范围，U+ 前缀可省）
/// 或字面字符（每个 UTF-8 字符分别计入）。非法 token 跳过；总量封顶在渲染层上限。
fn parseWidthOverrides(allocator: Allocator, spec: []const u8, out: *std.ArrayListUnmanaged(u21)) void {
    const max = tui.render.width_mod.max_width_overrides;
    var it = std.mem.tokenizeAny(u8, spec, " ,\t\r\n");
    while (it.next()) |tok| {
        if (out.items.len >= max) return;
        if (tok.len >= 3 and (tok[0] == 'U' or tok[0] == 'u') and tok[1] == '+') {
            const body = tok[2..];
            if (std.mem.indexOfScalar(u8, body, '-')) |dash| {
                const lo = std.fmt.parseInt(u21, body[0..dash], 16) catch continue;
                var hi_part = body[dash + 1 ..];
                if (hi_part.len >= 3 and (hi_part[0] == 'U' or hi_part[0] == 'u') and hi_part[1] == '+') {
                    hi_part = hi_part[2..];
                }
                const hi = std.fmt.parseInt(u21, hi_part, 16) catch continue;
                var cp: u32 = lo;
                while (cp <= hi) : (cp += 1) {
                    if (out.items.len >= max) return;
                    out.append(allocator, @intCast(cp)) catch return;
                }
            } else {
                const cp = std.fmt.parseInt(u21, body, 16) catch continue;
                out.append(allocator, cp) catch return;
            }
        } else {
            // 字面字符 token：每个 UTF-8 字符加入名单
            var i: usize = 0;
            while (i < tok.len) {
                const len = std.unicode.utf8ByteSequenceLength(tok[i]) catch 1;
                if (i + len > tok.len) break;
                const cp = std.unicode.utf8Decode(tok[i .. i + len]) catch {
                    i += 1;
                    continue;
                };
                if (out.items.len >= max) return;
                out.append(allocator, cp) catch return;
                i += len;
            }
        }
    }
}

/// 缓存命中率百分比（cached/input，越高越好）
fn cacheHitPercent(cached: u64, input: u64) u64 {
    if (input == 0) return 0;
    return @min(cached * 100 / input, 100);
}

// （appendToolOpt / formatToolCallLine / toolHeaderText 已迁至 display.zig）

// （formatToolCallLine 已迁至 display.zig）

/// 工具调用行样式（橙色）
const tool_call_style = Style{ .fg = .{ .rgb = .{ .r = 235, .g = 155, .b = 60 } } };

// （toolHeaderText 已迁至 display.zig）

// （capBlockBody 已迁至 display.zig）

/// 工具块按 '\n' 取一行（不自动换行）
fn nextBlockLine(content: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= content.len) return null;
    const start = pos.*;
    const nl = std.mem.indexOfScalarPos(u8, content, start, '\n');
    const end = nl orelse content.len;
    pos.* = if (nl) |n| n + 1 else content.len;
    return content[start..end];
}

fn countBlockLines(content: []const u8) usize {
    if (content.len == 0) return 0;
    var count: usize = 1;
    for (content) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

/// shell 块标题最多折行数（超出用 … 收尾）
const shell_header_max_rows: usize = 6;

/// 工具块占用的行数：shell 折行，diff 不折行
fn countBlockRows(content: []const u8, kind: ToolBlockKind, width: usize) usize {
    if (kind == .diff) return countBlockLines(content);

    var total: usize = 0;
    var pos: usize = 0;
    var line_index: usize = 0;
    while (nextBlockLine(content, &pos)) |text| {
        var rows = countVisualLines(text, width);
        if (rows == 0) rows = 1; // 空行也占一行
        if (line_index == 0) rows = @min(rows, shell_header_max_rows);
        total += rows;
        line_index += 1;
    }
    return total;
}

const DiffLineKind = enum { context, removed, added, elide };

/// 展示行格式为 "{行号:>5} {标记} {内容}"（见 tools.zig appendNumberedLine）。
/// 必须按固定位置解析标记：内容自身可能以 "- " 开头（如 markdown 列表），
/// 对前几个字节搜子串 " - "/" + " 会把这类行误判成删除/新增。
fn diffLineKind(text: []const u8) DiffLineKind {
    if (std.mem.startsWith(u8, text, "     …")) return .elide;
    // 跳过行号：前导空格 + 数字 + 一个空格，随后是标记字符（' '/'-'/'+'）
    var i: usize = 0;
    while (i < text.len and text[i] == ' ') : (i += 1) {}
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i < text.len and text[i] == ' ') i += 1;
    if (i < text.len) {
        if (text[i] == '-') return .removed;
        if (text[i] == '+') return .added;
    }
    return .context;
}

/// 绘制工具块的一行：整行铺底色，按类型着色
fn drawToolBlockRow(
    state: *AppState,
    buf: *Buffer,
    area: Rect,
    msg_idx: usize,
    content: []const u8,
    text: []const u8,
    line_index: usize,
    kind: ToolBlockKind,
    is_error: bool,
    y: u16,
) void {
    const block_bg = Style{ .bg = .{ .rgb = .{ .r = 20, .g = 20, .b = 20 } } };

    var style = block_bg;
    if (line_index == 0) {
        style.fg = if (is_error) .red else .light_cyan;
        style.modifier = .{ .bold = true };
    } else switch (kind) {
        .shell => style.fg = .gray,
        .diff => switch (diffLineKind(text)) {
            .added => {
                style.bg = .{ .rgb = .{ .r = 20, .g = 60, .b = 30 } };
                style.fg = .light_white;
            },
            .removed => {
                style.bg = .{ .rgb = .{ .r = 70, .g = 20, .b = 30 } };
                style.fg = .light_white;
            },
            .elide, .context => style.fg = .dark_gray,
        },
    }

    // 用本行底色铺满整行（新增/删除行的底色横向贯通）
    var x = area.x;
    while (x < area.x +| area.width) : (x += 1) buf.setChar(x, y, ' ', style);

    _ = buf.putString(area.x, y, text, area.width, style);
    recordPlainRow(state, msg_idx, content, text, area.x, y);
}

fn cloneMessage(allocator: Allocator, m: ai.Message) error{OutOfMemory}!ai.Message {
    var out = ai.Message{
        .role = try sanitizeDup(allocator, m.role),
        .content = try sanitizeDup(allocator, m.content),
        .db_id = m.db_id,
    };
    errdefer {
        allocator.free(out.role);
        allocator.free(out.content);
    }
    if (m.reasoning.len > 0) {
        out.reasoning = try sanitizeDup(allocator, m.reasoning);
    }
    if (out.reasoning.len > 0) {
        errdefer allocator.free(out.reasoning);
    }
    if (m.tool_call_id) |id| {
        out.tool_call_id = try sanitizeDup(allocator, id);
    }
    if (m.tool_calls) |calls| {
        const list = try allocator.alloc(ai.ToolCall, calls.len);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |c| freeToolCall(allocator, c);
            allocator.free(list);
        }
        for (calls, 0..) |c, i| {
            list[i] = .{
                .id = try sanitizeDup(allocator, c.id),
                .name = try sanitizeDup(allocator, c.name),
                .arguments = try sanitizeDup(allocator, c.arguments),
            };
            filled = i + 1;
        }
        out.tool_calls = list;
    }
    return out;
}

fn freeToolCall(allocator: Allocator, c: ai.ToolCall) void {
    allocator.free(c.id);
    allocator.free(c.name);
    allocator.free(c.arguments);
}

fn freeMessage(allocator: Allocator, m: ai.Message) void {
    allocator.free(m.role);
    allocator.free(m.content);
    if (m.reasoning.len > 0) allocator.free(m.reasoning);
    if (m.tool_call_id) |id| allocator.free(id);
    if (m.tool_calls) |calls| {
        for (calls) |c| freeToolCall(allocator, c);
        allocator.free(calls);
    }
}

/// 扩展 history（arena 分配，旧内容复用）
fn extendHistory(arena: Allocator, old: []const ai.Message, items: []const ai.Message) error{OutOfMemory}![]ai.Message {
    const out = try arena.alloc(ai.Message, old.len + items.len);
    @memcpy(out[0..old.len], old);
    @memcpy(out[old.len..], items);
    return out;
}

fn cloneToolCalls(arena: Allocator, calls: []const ai.ToolCall) error{OutOfMemory}![]ai.ToolCall {
    const out = try arena.alloc(ai.ToolCall, calls.len);
    for (calls, 0..) |c, i| {
        out[i] = .{
            .id = try arena.dupe(u8, c.id),
            .name = try arena.dupe(u8, c.name),
            .arguments = try arena.dupe(u8, c.arguments),
        };
    }
    return out;
}

/// 把当前回合（正文 + 工具调用 + 思考）写入转录并扩展 history
fn appendAssistantTurn(job: *StreamJob, arena: Allocator, calls: []const ai.ToolCall) error{OutOfMemory}!void {
    const msg = ai.Message{
        .role = "assistant",
        .content = try arena.dupe(u8, job.content.items),
        // 思考一并进历史（后续轮次按能力表回传；见 ai.zig messageToValue）
        .reasoning = try arena.dupe(u8, job.reasoning.items),
        .tool_calls = if (calls.len > 0) try cloneToolCalls(arena, calls) else null,
    };
    const entry = TranscriptEntry{
        .msg = msg,
        .reasoning = try arena.dupe(u8, job.reasoning.items),
        .reasoning_ms = if (job.reasoning_end_ms > job.reasoning_start_ms)
            job.reasoning_end_ms - job.reasoning_start_ms
        else
            0,
        .usage = job.round_usage,
    };
    try job.transcript.append(arena, entry);
    job.history = try extendHistory(arena, job.history, &[_]ai.Message{msg});
    job.turn_flushed = true;
}

// （summarizeToolArgs 已迁至 display.zig）

/// 工具结果摘要（错误取首行，成功给大小）——转发到 display.zig
fn summarizeToolResult(arena: Allocator, result: tools_mod.Result) error{OutOfMemory}![]const u8 {
    return toolResultSummary(arena, result.content, result.is_error);
}

/// 推一个 usage 事件（worker 每轮拿到服务端真实用量后调用；线程安全）
fn pushUsageEvent(app: *AppState, usage: ai.Usage, est: usize) void {
    app.stream_mutex.lockUncancelable(app.io);
    defer app.stream_mutex.unlock(app.io);
    app.stream_events.append(app.allocator, .{
        .kind = .usage_update,
        .usage = usage,
        .est = est,
    }) catch {};
}

/// 事件入队（线程安全）
fn pushStreamEvent(
    app: *AppState,
    kind: StreamEventKind,
    name: []const u8,
    text: []const u8,
    args: []const u8,
    payload: []const u8,
    is_error: bool,
) void {
    pushStreamEventDb(app, kind, name, text, args, payload, is_error, 0);
}

/// 带 db_id 的事件入队（窗口化回填用；db_id = 0 表示无关联行）
fn pushStreamEventDb(
    app: *AppState,
    kind: StreamEventKind,
    name: []const u8,
    text: []const u8,
    args: []const u8,
    payload: []const u8,
    is_error: bool,
    db_id: i64,
) void {
    app.stream_mutex.lockUncancelable(app.io);
    defer app.stream_mutex.unlock(app.io);
    const name_copy = app.allocator.dupe(u8, name) catch return;
    const text_copy = app.allocator.dupe(u8, text) catch {
        app.allocator.free(name_copy);
        return;
    };
    const args_copy = app.allocator.dupe(u8, args) catch {
        app.allocator.free(name_copy);
        app.allocator.free(text_copy);
        return;
    };
    const payload_copy = app.allocator.dupe(u8, payload) catch {
        app.allocator.free(name_copy);
        app.allocator.free(text_copy);
        app.allocator.free(args_copy);
        return;
    };
    app.stream_events.append(app.allocator, .{
        .kind = kind,
        .name = name_copy,
        .text = text_copy,
        .args = args_copy,
        .payload = payload_copy,
        .is_error = is_error,
        .db_id = db_id,
    }) catch {
        app.allocator.free(name_copy);
        app.allocator.free(text_copy);
        app.allocator.free(args_copy);
        app.allocator.free(payload_copy);
    };
}

/// 等待主线程消费完正文/思考/事件，保证显示顺序（回合边界与工具阶段前后调用）
fn waitDrained(app: *AppState) void {
    while (true) {
        if (app.stream_cancel.load(.acquire)) return;
        app.stream_mutex.lockUncancelable(app.io);
        const drained = app.stream_consume_pos >= app.stream_buf.items.len and
            app.stream_reasoning_pos >= app.stream_reasoning_buf.items.len and
            app.stream_events.items.len == 0;
        app.stream_mutex.unlock(app.io);
        if (drained) return;
        Io.sleep(app.io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
}

/// 把转录中的一条消息立即落库（实时落库：程序意外退出也不会丢已产出的消息）。
/// 成功时把行 id 写回转录条目与 job.history 对应位置（供回合中途压缩取 tail 边界）。
/// 数据库不可用或写入失败时静默跳过：finalize 会按 db_id == 0 重试批量落库。
fn persistTranscriptEntry(job: *StreamJob, db: *db_mod.Db, entry_idx: usize, hist_idx: usize) void {
    if (entry_idx >= job.transcript.items.len or hist_idx >= job.history.len) return;
    const entry = &job.transcript.items[entry_idx];
    const m = &entry.msg;
    if (m.db_id != 0) return;

    const arena = job.arena.allocator();
    var calls_json: []const u8 = "";
    if (m.tool_calls) |calls| {
        calls_json = toolCallsToJson(arena, calls) catch "";
    }
    // 工具结果：取出渲染元数据（工具名 / diff 正文 / 错误标志）
    var t_name: []const u8 = "";
    var t_display: []const u8 = "";
    var t_error: i64 = 0;
    if (std.mem.eql(u8, m.role, "tool")) {
        if (m.tool_call_id) |cid| {
            for (job.tool_meta.items) |tm| {
                if (std.mem.eql(u8, tm.id, cid)) {
                    t_name = tm.name;
                    t_display = tm.display;
                    t_error = if (tm.is_error) 1 else 0;
                    break;
                }
            }
        }
    }
    const id = db.insertMessage(.{
        .session_id = job.session_id_num,
        .role = m.role,
        .content = m.content,
        .model = job.model,
        .provider = job.provider_name,
        .reasoning = entry.reasoning,
        .reasoning_ms = entry.reasoning_ms,
        .tool_calls = calls_json,
        .tool_call_id = m.tool_call_id orelse "",
        .tool_name = t_name,
        .tool_display = t_display,
        .is_error = t_error,
        .input_tokens = @intCast(entry.usage.input_tokens),
        .cached_tokens = @intCast(entry.usage.cached_tokens),
        .output_tokens = @intCast(entry.usage.output_tokens),
    }) catch |e| {
        // 实时落库失败（此前静默）：记日志，最终由 finalize 的批量写兜底
        Log.warn(.db, "实时落库失败: {s}", .{@errorName(e)});
        return;
    };
    if (id == 0) return;
    entry.msg.db_id = id;
    job.history[hist_idx].db_id = id;
}

/// 取（必要时打开）worker 自己的数据库连接；不可用时返回 null（回退到 finalize 批量落库）
fn ensureWorkerDb(job: *StreamJob, slot: *?db_mod.Db) ?*db_mod.Db {
    if (slot.*) |*d| return d;
    if (job.db_path.len == 0 or job.session_id_num == 0) return null;
    if (std.mem.eql(u8, job.db_path, ":memory:")) return null;
    slot.* = db_mod.Db.openFile(job.app.allocator, job.io, job.db_path) catch |e| {
        Log.debug(.db, "worker 建库失败: {s}（回退 finalize 批量落库）", .{@errorName(e)});
        return null;
    };
    return &slot.*.?;
}

/// 工具轮次边界：把用户排队消息作为 user 消息注入历史（含实时落库与转录记录），
/// 下一轮请求即可见。先整批取走（减少持锁时间），再逐条注入；失败仅丢弃该条。
/// 生成中用户切换了工作目录：取走并应用（job.cwd 立即生效；通知由主线程负责）
fn applyPendingWorkDir(job: *StreamJob) void {
    const app = job.app;
    app.pending_work_dir_mutex.lockUncancelable(app.io);
    const pending = app.pending_work_dir;
    app.pending_work_dir = null;
    app.pending_work_dir_mutex.unlock(app.io);
    if (pending) |p| {
        defer app.allocator.free(p);
        // 已在主线程校验存在；此处直接换用（cwd 生命周期到本回合结束）
        job.cwd = job.arena.allocator().dupe(u8, p) catch return;
    }
}

/// 工具执行前校验工作目录有效性：失效则回退 default_cwd（本回合工具继续可用）、
/// 清空 DB 的 work_dir，并把"失效通知"入队（与排队通知同一套机制）：
/// 由下一个轮次边界（或轮尾 flush）统一注入历史 + 落库 + 上屏。
/// 不在工具执行点直接写 history：此刻 assistant(tool_calls) 与 tool 结果之间
/// 插入消息会破坏工具调用配对（协议要求 tool 结果紧跟 tool_calls）。
/// 同时推 work_dir_changed（空文本）让主线程清内存，避免下回合重复检测/重复通知。
fn healWorkerWorkDir(job: *StreamJob) void {
    if (job.cwd.len == 0) return;
    if (dirExists(job.io, job.cwd)) return;
    // 失效：回退启动目录（本回合内工具继续可用）
    if (job.default_cwd.len > 0) {
        job.cwd = job.arena.allocator().dupe(u8, job.default_cwd) catch return;
    }
    var buf: [512]u8 = undefined;
    const notice = std.fmt.bufPrint(&buf, "[工作目录已失效，跟随启动目录: {s}]", .{job.default_cwd}) catch "[工作目录已失效]";
    // 通知入队：由轮次边界/轮尾统一处理（历史+落库+上屏，与 AI 所见顺序一致）
    queueNoticeFromWorker(job.app, notice);
    // 主线程内存同步：清 work_dir（否则帮助栏显示旧路径、下回合重复检测）
    pushStreamEvent(job.app, .work_dir_changed, "", "", "", "", false);
    // 落库清空（主线程也会在下回合 heal；这里尽力而为）
    var worker_db: ?db_mod.Db = null;
    defer if (worker_db) |*w| w.deinit();
    if (ensureWorkerDb(job, &worker_db)) |wdb| {
        wdb.setSessionWorkDir(job.session_id_num, "") catch {};
    }
}

/// 目录存在性：openDirAbsolute 对相对路径是 assert（而非错误），非绝对路径直接视为不存在。
fn dirExists(io: Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    var d = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

/// worker 侧入队系统通知（不触发生成；由轮次边界或轮尾 flush 消费）。
/// 与 queuePending 的区别：不碰 UI（worker 不能直接 setToast/addUserMessage），失败静默。
fn queueNoticeFromWorker(app: *AppState, text: []const u8) void {
    if (text.len == 0) return;
    const owned = app.allocator.dupe(u8, text) catch return;
    app.pending_sends_mutex.lockUncancelable(app.io);
    if (app.pending_sends.items.len >= max_pending_sends) {
        app.pending_sends_mutex.unlock(app.io);
        app.allocator.free(owned);
        return;
    }
    app.pending_sends.append(app.allocator, .{ .kind = .notice, .text = owned }) catch {
        app.pending_sends_mutex.unlock(app.io);
        app.allocator.free(owned);
        return;
    };
    app.pending_sends_mutex.unlock(app.io);
}

fn injectPendingSends(job: *StreamJob, worker_db: *?db_mod.Db) void {
    const app = job.app;
    var taken: std.ArrayListUnmanaged(PendingSend) = .empty;
    defer taken.deinit(app.allocator);
    {
        app.pending_sends_mutex.lockUncancelable(app.io);
        defer app.pending_sends_mutex.unlock(app.io);
        if (app.pending_sends.items.len == 0) return;
        taken.appendSlice(app.allocator, app.pending_sends.items) catch return;
        app.pending_sends.clearRetainingCapacity();
    }

    const arena = job.arena.allocator();
    for (taken.items) |item| {
        defer app.allocator.free(item.text);
        const owned = arena.dupe(u8, item.text) catch continue;
        const role: []const u8 = if (item.kind == .notice) "system" else "user";
        const msg = ai.Message{ .role = role, .content = owned };
        job.transcript.append(arena, .{ .msg = msg }) catch continue;
        job.history = extendHistory(arena, job.history, &[_]ai.Message{msg}) catch continue;
        // 立即落库（与顺序一致）；失败留给 finalize 的批量兜底
        if (ensureWorkerDb(job, worker_db)) |wdb| {
            persistTranscriptEntry(job, wdb, job.transcript.items.len - 1, job.history.len - 1);
        }
        if (item.kind == .notice) {
            // 系统通知：不打断工具循环语义，只让主线程上屏（不显示“排队消息已送达”）
            pushStreamEvent(app, .system_notice, "", item.text, "", "", false);
        } else {
            pushStreamEvent(app, .user_sent, "", "", "", "", false);
        }
    }
}

/// 可重试的流错误：网络层失败、响应流被截断、服务端瞬时故障（429/5xx）。
/// 取消与确定性错误（鉴权、参数、上下文过长等）不重试。
fn streamErrorRetryable(err: ai.AIError) bool {
    return switch (err) {
        error.NetworkError, error.StreamTruncated, error.ServerTransient => true,
        else => false,
    };
}

/// 第 attempt 次重试的退避时长：base × 2^(attempt-1)，叠加 ±25% 抖动
fn streamRetryDelayMs(attempt: u32, jitter: f32) u64 {
    const base = stream_retry_base_delay_ms * (@as(u64, 1) << @intCast(attempt - 1));
    const factor: f64 = 0.75 + 0.5 * @as(f64, jitter);
    return @intFromFloat(@as(f64, @floatFromInt(base)) * factor);
}

const WatchSlotKind = enum { stream, models };

/// 同步请求（主线程阻塞）的看门狗循环：轮询指定槽位，超阈值即唤醒阻塞读。
/// 由 runCompaction / fetchModelsForProvider 在请求期间临时起线程；
/// stop 置位后 ~50ms 内退出。
fn syncWatchdogLoop(app: *AppState, stop: *std.atomic.Value(bool), kind: WatchSlotKind) void {
    while (!stop.load(.acquire)) {
        switch (kind) {
            .stream => app.watchdogCheck(),
            .models => app.watchdogCheckModels(),
        }
        Io.sleep(app.io, Io.Duration.fromMilliseconds(50), .awake) catch {};
    }
}

/// 可取消的退避睡眠（50ms 步进检查 cancel）；返回 false = 期间被取消
fn cancelableSleep(app: *AppState, total_ms: u64, cancel: *std.atomic.Value(bool)) bool {
    var remaining = total_ms;
    while (remaining > 0) {
        if (cancel.load(.acquire)) return false;
        const step: u64 = @min(remaining, 50);
        Io.sleep(app.io, Io.Duration.fromMilliseconds(@intCast(step)), .awake) catch {};
        remaining -= step;
    }
    return !cancel.load(.acquire);
}

/// 压缩重试前握手：请求主线程丢弃失败尝试的流式气泡与缓冲，等其确认（ack）
/// 后再重发（避免新尝试的增量混进旧气泡）。返回 false = 等待期间被取消。
fn compactRetryHandshake(app: *AppState, cancel: *std.atomic.Value(bool)) bool {
    const gen = app.compact_retry_gen.fetchAdd(1, .release) + 1;
    var waited_ms: u64 = 0;
    while (app.compact_retry_ack.load(.acquire) != gen) {
        if (cancel.load(.acquire)) return false;
        // 主循环停摆兜底（正常每帧都泵）：超时后由 worker 自行清缓冲，降级继续
        if (waited_ms >= 10_000) {
            app.compact_mutex.lockUncancelable(app.io);
            app.compact_buf.clearRetainingCapacity();
            app.compact_consume_pos = 0;
            app.compact_reasoning_buf.clearRetainingCapacity();
            app.compact_consume_reasoning_pos = 0;
            app.compact_mutex.unlock(app.io);
            // 自回 ack：主线程后续（若终于跑到泵）不会再清一次，避免丢掉新尝试的增量
            app.compact_retry_ack.store(gen, .release);
            return true;
        }
        Io.sleep(app.io, Io.Duration.fromMilliseconds(10), .awake) catch {};
        waited_ms += 10;
    }
    return true;
}

fn streamRetrySleep(app: *AppState, total_ms: u64) bool {
    return cancelableSleep(app, total_ms, &app.stream_cancel);
}

fn streamWorker(job: *StreamJob) void {
    const app = job.app;
    const arena = job.arena.allocator();
    var client = ai.AI.init(app.allocator, job.io, .{
        .api_key = job.api_key,
        .endpoint = job.endpoint,
        .model = job.model,
        .session_id = job.session_id,
        .behavior = job.behavior,
    });
    client.environ_map = job.ai_environ_map orelse job.environ_map;
    // 看门狗槽位：worker 暴露 socket 句柄/打点，主线程超时后唤醒阻塞读
    client.watch_slot = .{
        .handle = &app.stream_watch_handle,
        .last_data_ms = &app.stream_watch_last_data_ms,
        .woken = &app.stream_watch_woken,
        .mutex = &app.stream_watch_mutex,
    };
    defer client.deinitClient();

    // 实时落库/中途压缩共用一条 worker 连接（主线程连接不跨线程使用）
    var worker_db: ?db_mod.Db = null;
    defer if (worker_db) |*d| d.deinit();

    // 持续循环，直到模型不再返回工具调用（自然结束）、出错或被用户取消
    rounds: while (true) {
        // 工具轮次边界：把用户排队消息注入历史（下一轮请求即可见）
        injectPendingSends(job, &worker_db);

        // 工具循环会迅速堆积上下文：发下一轮前检查并按需压缩
        // （消息已实时落库，整段历史含当前回合都可参与）。
        // 手动排队压缩（/compact）与自动压缩共用同一位置同函数：
        // 排队请求优先执行（用户显式意图先于阈值检查），且执行时跳过自动检查
        // （避免同一间隙连续压两次）。
        const manual_queued = app.compact_queued.swap(false, .acquire);
        const manual_keep = if (manual_queued) app.compact_queued_keep.swap(0, .acquire) else 0;
        if (manual_queued or job.auto_compact_pct > 0) {
            if (ensureWorkerDb(job, &worker_db)) |wdb| {
                if (manual_queued) {
                    // 手动排队：不受阈值限制（用户就是要压）；保留窗口用 /compact N 或配置值
                    if (compactJobHistory(job, wdb, true, manual_keep)) {
                        // 压缩完成立即刷新显示：真实账本已过期 → 清空，切到压缩后的新估算
                        pushUsageEvent(app, .{}, estimateJobRequestTokens(job));
                    }
                } else {
                    // 本次自动尝试是否产生了"最终拒绝"（而非继承已有 latch，如手动失败的残留）
                    const was_rejected = job.compact_rejected_midturn;
                    const compacted = compactJobHistory(job, wdb, false, 0);
                    if (!was_rejected and job.compact_rejected_midturn) {
                        // 自动压缩连续两次被拒（模型摘要输出异常）：止损——中断本回合，
                        // 把决定权交给用户（手动压缩 / 换模型 / 提醒 AI 注意写摘要）。
                        Log.warn(.compact, "自动压缩连续两次被拒 → 中断本回合（止损）", .{});
                        queueNoticeFromWorker(app, "⚠ 自动压缩连续两次失败，本回合已停止。\n原因：模型没按要求输出摘要正文——典型两种：把对话\"续写\"下去（复述工具调用/结果），或摘要被输出上限截断；两次产出均未通过摘要审核。\n垃圾/不完整的摘要已被丢弃不会进入历史、不会落库。\n可尝试（推荐顺序）：\n① 设置页 →「压缩时剥离思考」改为「总是」（推荐先试）\n② 手动 /compact 再压一次\n③ 换模型后重试");
                        app.stream_error = error.CompactionRejected;
                        app.setStreamStatus(.failed);
                        return;
                    } else if (compacted) {
                        // 中途自动压缩完成：同样立即刷新显示（不等下一轮响应，网络卡住时也能立即变小）
                        pushUsageEvent(app, .{}, estimateJobRequestTokens(job));
                    }
                }
            }
        }

        // 单轮请求：断连（网络错误/流截断）自动重试，重试会丢弃失败尝试的部分产出
        // （对齐 pi/opencode：整请求重发而非续传；输入侧靠前缀缓存几乎免费，输出侧重算）
        var tool_calls = ai.ToolCallAccumulator{ .allocator = arena };
        var attempt: u32 = 0;
        var terminal_err: ?ai.AIError = null;
        attempt_loop: while (true) {
            // 每次尝试从干净状态开始
            tool_calls = .{ .allocator = arena };
            job.content.clearRetainingCapacity();
            job.reasoning.clearRetainingCapacity();
            job.turn_flushed = false;
            job.reasoning_start_ms = 0;
            job.reasoning_end_ms = 0;

            const result = client.streamMessage(
                job.history,
                &tool_schemas,
                &app.stream_cancel,
                job,
                onStreamDelta,
                &tool_calls,
            );

            if (result) |_| {
                // 成功：累计本轮 usage（仅成功尝试计入上下文显示）
                job.usage_input += client.usage.input_tokens;
                job.usage_output += client.usage.output_tokens;
                job.usage_cached += client.usage.cached_tokens;
                job.round_usage = client.usage;
                // 每轮刷新锚点：此刻 job.history 就是刚发出的请求前缀，
                // 用真实 input 作为锚点 token（其后增量 = 本轮回复/工具结果，走估算）。
                // 比"回合开始时设一次"更准：误差被压到单轮增量级别。
                if (client.usage.input_tokens > 0) {
                    job.anchor_len = job.history.len;
                    job.anchor_tokens = client.usage.input_tokens;
                }
                // 每轮请求即时刷新主线程的上下文占用/缓存命中（不必等回合结束）
                // 同时带上 worker 的当轮估算：中途压缩后显示立即变小（主线程历史未重建）
                pushUsageEvent(app, client.usage, estimateJobRequestTokens(job));
                break :attempt_loop;
            } else |err| {
                if (!streamErrorRetryable(err) or attempt >= stream_retry_max or
                    app.stream_cancel.load(.acquire))
                {
                    // 第 3 层救援（2026-10-20 收窄）：只救"重试治不好、但压缩能治好"
                    // 的失败——① 错误体可识别为上下文超限；② 掐流（StreamTruncated：
                    // 超限的典型无错误体症状）；③ 估算用量 ≥ 窗口 70%（未知症状下的
                    // 安全网）。纯 NetworkError/ServerError 且用量不高 → 不压（白压上下文、
                    // 解决不了病根；2026-10-20 实测：58% 用量网络错误被误压，用户会话被白白收缩）。
                    const overflow = if (client.error_body) |b| isContextOverflowText(b) else false;
                    const est = estimateJobRequestTokens(job);
                    const high_usage = job.context_window > 0 and est * 100 >= job.context_window * 70;
                    const worth_rescue = overflow or err == error.StreamTruncated or high_usage;
                    if (!worth_rescue) {
                        Log.info(.retry, "重试耗尽（{s}，est={d}，非超限症状）→ 不压缩，直接失败", .{ @errorName(err), est });
                    }
                    if (err != error.Canceled and !job.overflow_recovery_attempted and
                        worth_rescue and !app.stream_cancel.load(.acquire))
                    {
                        job.overflow_recovery_attempted = true;
                        var recovered = false;
                        if (ensureWorkerDb(job, &worker_db)) |wdb| {
                            recovered = compactJobHistory(job, wdb, true, 0);
                        }
                        if (recovered) {
                            // 释放本次错误体（重发前，避免泄漏）
                            if (client.takeErrorBody()) |body| app.allocator.free(body);
                            if (overflow) {
                                Log.warn(.compact, "上下文溢出 → 已自动压缩，重发请求（一次性自愈）", .{});
                                pushStreamEvent(app, .toast, "", "上下文超限：已自动压缩并重发", "", "", false);
                            } else {
                                Log.warn(.compact, "疑似超限（{s}）→ 已自动压缩，重发请求（一次性救援）", .{@errorName(err)});
                                pushStreamEvent(app, .toast, "", "疑似超限：已自动压缩并重发", "", "", false);
                            }
                            job.content.clearRetainingCapacity();
                            job.reasoning.clearRetainingCapacity();
                            continue :rounds;
                        }
                    }
                    // 终态失败：累计本次尝试 usage（真实消耗）后走原有错误路径
                    job.usage_input += client.usage.input_tokens;
                    job.usage_output += client.usage.output_tokens;
                    job.usage_cached += client.usage.cached_tokens;
                    job.round_usage = client.usage;
                    terminal_err = err;
                    break :attempt_loop;
                }
                // 重试：丢弃本次尝试的思考/正文（显示侧由 retry_start 事件清除）；
                // 该次尝试的服务端错误体仅终态展示需要，重试前主动释放（否则泄漏）
                if (client.takeErrorBody()) |body| app.allocator.free(body);
                attempt += 1;
                var seed: [8]u8 = undefined;
                std.Io.random(job.io, &seed);
                const jitter = @as(f32, @floatFromInt(std.mem.readInt(u64, &seed, .little) % 1000)) / 1000.0;
                const delay_ms = streamRetryDelayMs(attempt, jitter);
                var note_buf: [128]u8 = undefined;
                const what: []const u8 = switch (err) {
                    error.StreamTruncated => "连接中断",
                    error.ServerTransient => "服务端瞬时故障",
                    else => "网络错误",
                };
                Log.warn(.retry, "重试 {d}/{d}: {s}（{s}），等待 {d}ms", .{ attempt, stream_retry_max, @errorName(err), what, delay_ms });
                const note = std.fmt.bufPrint(&note_buf, "↻ {s}，{d} 秒后重试（第 {d}/{d} 次）", .{
                    what, (delay_ms + 999) / 1000, attempt, stream_retry_max,
                }) catch "↻ 连接中断，重试中…";
                pushStreamEvent(app, .retry_start, "", note, "", "", false);
                // 确保主线程先把失败尝试的显示清掉，再开始退避
                waitDrained(app);
                if (!streamRetrySleep(app, delay_ms)) {
                    Log.info(.retry, "退避期间被用户取消", .{});
                    app.setStreamStatus(.canceled);
                    return;
                }
                job.content.clearRetainingCapacity();
                job.reasoning.clearRetainingCapacity();
            }
        }

        if (terminal_err) |err| {
            // 失败/取消：保留已累积的内容与工具调用后退出（同样实时落库）。
            // 思考也要计入：只有思考、正文为空的轮次（思考中取消）同样要进转录，
            // 否则 finalize 的兜底是唯一防线（而它依赖显示消息，链路更长）
            if (job.content.items.len > 0 or tool_calls.items.items.len > 0 or job.reasoning.items.len > 0) {
                if (appendAssistantTurn(job, arena, tool_calls.items.items)) |_| {
                    if (ensureWorkerDb(job, &worker_db)) |wdb| {
                        persistTranscriptEntry(job, wdb, job.transcript.items.len - 1, job.history.len - 1);
                    }
                } else |_| {}
            }
            // 取走服务端错误详情（若有）
            if (client.takeErrorBody()) |body| {
                defer app.allocator.free(body);
                job.error_detail = arena.dupe(u8, body) catch "";
            }
            if (err == error.Canceled) {
                app.setStreamStatus(.canceled);
            } else {
                app.stream_error = err;
                app.setStreamStatus(.failed);
            }
            return;
        }

        const has_content = job.content.items.len > 0;
        const has_calls = tool_calls.items.items.len > 0;
        var turn_db_id: i64 = 0;
        if (has_content or has_calls) {
            if (appendAssistantTurn(job, arena, tool_calls.items.items)) |_| {
                if (ensureWorkerDb(job, &worker_db)) |wdb| {
                    persistTranscriptEntry(job, wdb, job.transcript.items.len - 1, job.history.len - 1);
                    // 窗口化：把刚落库的行 id 随 turn_end 回传给主线程，
                    // 由主线程回填到对应显示消息（滚出视口后可卸载/重载）
                    turn_db_id = job.transcript.items[job.transcript.items.len - 1].msg.db_id;
                }
            } else |_| {}
        }
        // 输出上限截断（finish_reason="length"）：无工具调用 → 保留文本 + 系统通知提示
        if (client.last_stopped_by_length and !has_calls) {
            Log.warn(.api, "输出达到上限（max_output_tokens）：回复被截断", .{});
            queueNoticeFromWorker(app, "⚠ 输出达到上限（config.json: max_output_tokens），本轮回复被截断");
        }
        if (!has_calls) {
            app.setStreamStatus(.done);
            return;
        }

        // 确保主线程已显示完本轮正文，再进入工具阶段
        waitDrained(app);
        pushStreamEventDb(app, .turn_end, "", "", "", "", false, turn_db_id);

        // 截断的响应里工具调用参数可能不完整 → 全部按失败记录、不执行（pi 同款）
        if (client.last_stopped_by_length) {
            for (tool_calls.items.items) |tc| {
                job.tool_meta.append(arena, .{ .id = tc.id, .name = tc.name, .display = "", .is_error = true }) catch {};
                const tool_msg = ai.Message{
                    .role = "tool",
                    .content = "Tool call not executed: the model output was truncated by the output token limit (max_output_tokens); arguments may be incomplete. Re-issue the call if needed.",
                    .tool_call_id = tc.id,
                };
                job.transcript.append(arena, .{ .msg = tool_msg }) catch break;
                job.history = extendHistory(arena, job.history, &[_]ai.Message{tool_msg}) catch break;
                var tool_db_id: i64 = 0;
                if (ensureWorkerDb(job, &worker_db)) |wdb| {
                    persistTranscriptEntry(job, wdb, job.transcript.items.len - 1, job.history.len - 1);
                    tool_db_id = job.transcript.items[job.transcript.items.len - 1].msg.db_id;
                }
                pushStreamEventDb(app, .tool_end, tc.name, "未执行（输出被上限截断）", tc.arguments, "", true, tool_db_id);
            }
            Log.warn(.api, "输出达到上限：{d} 个工具调用未执行（按失败处理）", .{tool_calls.items.items.len});
            queueNoticeFromWorker(app, "⚠ 输出达到上限（config.json: max_output_tokens），本轮工具调用未执行");
            waitDrained(app);
            continue :rounds;
        }

        for (tool_calls.items.items) |tc| {
            if (app.stream_cancel.load(.acquire)) {
                app.setStreamStatus(.canceled);
                return;
            }
            // 工具执行前：应用主线程传来的新工作目录（生成中用户 /cwd），
            // 并校验当前目录有效性（失效 → 通知 + 回退启动目录）
            applyPendingWorkDir(job);
            healWorkerWorkDir(job);
            const args_summary = summarizeToolArgs(arena, tc.arguments) catch "";
            pushStreamEvent(app, .tool_start, tc.name, args_summary, tc.arguments, "", false);
            const tool_t0 = std.Io.Timestamp.now(job.io, .awake).toMilliseconds();
            if (Log.enabled()) {
                const args_head = tc.arguments[0..@min(tc.arguments.len, 160)];
                Log.debug(.tools, "执行 {s} args={s}", .{ tc.name, args_head });
            }

            // cd 工具：不走 tools.zig 执行——它改变会话工作目录（job.cwd + 落库 + 回传主线程）
            const exec_result = if (std.mem.eql(u8, tc.name, "cd"))
                execCdTool(job, arena, tc.arguments)
            else blk2: {
                // bash 超时/Ctrl+Q 的取消源（看门狗轮询）——仅对本次工具执行生效
                tools_mod.bash_cancel_flag = &job.app.stream_cancel;
                defer tools_mod.bash_cancel_flag = null;
                break :blk2 tools_mod.executeWithEnv(arena, job.io, job.cwd, tc.name, tc.arguments, .{
                    .plain = job.environ_map,
                    .with_proxy = job.tool_proxy_env,
                    .allow_tools = job.tool_allow_proxy,
                    .allow_insecure = job.tool_allow_insecure,
                    .tmp_dir = job.tool_tmp_dir,
                }) catch |e| blk: {
                    const msg = std.fmt.allocPrint(arena, "Tool execution failed: {s}", .{@errorName(e)}) catch "Tool execution failed";
                    break :blk tools_mod.Result{ .content = @constCast(msg), .is_error = true };
                };
            };
            Log.info(.tools, "完成 {s}: {d}ms {d}B err={}", .{
                tc.name,
                std.Io.Timestamp.now(job.io, .awake).toMilliseconds() - tool_t0,
                exec_result.content.len,
                exec_result.is_error,
            });

            // 裸 cd 提示：shell 是无状态子进程，单独的 cd 不会持久化。
            // 只在命令确实是"纯 cd"（无串联/管道/换行）时提示，避免噪音。
            var exec_result_final = exec_result;
            if ((std.mem.eql(u8, tc.name, "shell") or std.mem.eql(u8, tc.name, "bash")) and !exec_result.is_error) {
                if (isBareCdCommand(arena, tc.arguments)) {
                    const hint = "\n[hint] Each shell tool call runs in a fresh process; this cd did not persist. Use the cd tool to change the session working directory.";
                    const joined = std.fmt.allocPrint(arena, "{s}{s}", .{ exec_result.content, hint }) catch exec_result.content;
                    exec_result_final = .{ .content = joined, .is_error = false, .display = exec_result.display };
                }
            }
            const result_summary = summarizeToolResult(arena, exec_result_final) catch "";
            // 块内容：edit → diff 展示文本；shell → 原始输出
            const payload: []const u8 = if (exec_result_final.display) |d|
                d
            else if (std.mem.eql(u8, tc.name, "shell") or std.mem.eql(u8, tc.name, "bash"))
                exec_result_final.content
            else
                "";

            // 记录渲染元数据（落库后供重启恢复工具块）
            job.tool_meta.append(arena, .{
                .id = tc.id,
                .name = tc.name,
                .display = if (exec_result_final.display) |d| d else "",
                .is_error = exec_result_final.is_error,
            }) catch {};

            // 工具输出可能含非法 UTF-8（如 GBK 文件内容），先清洗再入历史
            const safe_content = sanitizeDup(arena, exec_result_final.content) catch exec_result_final.content;
            const tool_msg = ai.Message{
                .role = "tool",
                .content = safe_content,
                .tool_call_id = tc.id,
            };
            job.transcript.append(arena, .{ .msg = tool_msg }) catch break;
            job.history = extendHistory(arena, job.history, &[_]ai.Message{tool_msg}) catch break;
            // 工具结果立即落库：意外退出也能保住已执行的结果。
            // 先落库再推事件——窗口化需要把行 id 随事件回传（供显示消息卸载/重载）
            var tool_db_id: i64 = 0;
            if (ensureWorkerDb(job, &worker_db)) |wdb| {
                persistTranscriptEntry(job, wdb, job.transcript.items.len - 1, job.history.len - 1);
                tool_db_id = job.transcript.items[job.transcript.items.len - 1].msg.db_id;
            }
            pushStreamEventDb(app, .tool_end, tc.name, result_summary, tc.arguments, payload, exec_result_final.is_error, tool_db_id);
        }

        waitDrained(app);
    }
}

/// 判断 bash 命令是否为"纯 cd"（无串联/管道/重定向/换行；即意图大概率是持久切换）
fn isBareCdCommand(arena: Allocator, args_json: []const u8) bool {
    const cmd = extractJsonString(arena, args_json, "command") orelse return false;
    const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "cd ") and !std.mem.eql(u8, trimmed, "cd")) return false;
    // 含串联/管道/重定向/换行 → 不是纯 cd
    for (trimmed) |c| {
        if (c == '&' or c == ';' or c == '|' or c == '>' or c == '<' or c == '\n') return false;
    }
    return true;
}

/// cd 工具（worker 内执行）：把会话工作目录切到指定路径。
/// 解析基于当前 job.cwd（相对路径）、校验目录存在，成功后：
/// ① job.cwd 立即更新（后续工具调用生效）；② 落库到 session.work_dir；
/// ③ 推 work_dir_changed 事件回传主线程（状态栏/后续回合生效）。
fn execCdTool(job: *StreamJob, arena: Allocator, args_json: []const u8) tools_mod.Result {
    const path = extractJsonString(arena, args_json, "path") orelse
        return .{ .content = tryDup(arena, "Missing required parameter: path"), .is_error = true };
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    if (trimmed.len == 0) {
        return .{ .content = tryDup(arena, "Missing required parameter: path"), .is_error = true };
    }
    const abs = std.fs.path.resolve(arena, &.{ job.cwd, trimmed }) catch
        return .{ .content = tryDup(arena, "Failed to resolve path"), .is_error = true };
    // 校验：必须是已存在的目录
    var d = std.Io.Dir.openDirAbsolute(job.io, abs, .{}) catch
        return .{ .content = std.fmt.allocPrint(arena, "Directory not found: {s}", .{abs}) catch tryDup(arena, "Directory not found"), .is_error = true };
    d.close(job.io);
    job.cwd = abs;
    // 落库（worker 自建连接；失败静默——内存已切换，重启后回退启动目录）
    var worker_db: ?db_mod.Db = null;
    defer if (worker_db) |*w| w.deinit();
    if (ensureWorkerDb(job, &worker_db)) |wdb| {
        wdb.setSessionWorkDir(job.session_id_num, abs) catch {};
    }
    pushStreamEvent(job.app, .work_dir_changed, "", abs, "", "", false);
    return .{ .content = std.fmt.allocPrint(arena, "Working directory changed to: {s}", .{abs}) catch tryDup(arena, "ok"), .is_error = false };
}

/// 把字面量复制成 arena 上的可变切片（Result.content 是 []u8）
fn tryDup(arena: Allocator, s: []const u8) []u8 {
    return arena.dupe(u8, s) catch @constCast(s);
}

fn onStreamDelta(ctx: *anyopaque, kind: ai.DeltaKind, delta: []const u8) void {
    const job: *StreamJob = @ptrCast(@alignCast(ctx));
    const app = job.app;
    app.stream_mutex.lockUncancelable(app.io);
    defer app.stream_mutex.unlock(app.io);
    if (kind == .content) {
        const arena = job.arena.allocator();
        job.content.appendSlice(arena, delta) catch {};
        app.stream_buf.appendSlice(app.allocator, delta) catch {};
    } else {
        const arena = job.arena.allocator();
        const now = std.Io.Timestamp.now(job.io, .awake).toMilliseconds();
        if (job.reasoning_start_ms == 0) job.reasoning_start_ms = now;
        job.reasoning_end_ms = now;
        job.reasoning.appendSlice(arena, delta) catch {};
        app.stream_reasoning_buf.appendSlice(app.allocator, delta) catch {};
    }
}

fn drawFrame(state: *AppState, buf: *Buffer) void {
    const area = buf.getArea();

    if (area.width < 30 or area.height < 10) return;

    // 输入内容宽度：边框 + 左侧 1 列缩进
    const input_inner_w = @max(@as(usize, area.width -| 3), 1);
    state.input_wrap_width = input_inner_w;

    var input_lines = state.input.lineCount(input_inner_w);
    if (input_lines < 1) input_lines = 1;
    if (input_lines > 8) input_lines = 8;
    // 上下边框 + 内容行 + 空行 + 底部状态行（模型/提供商）
    var input_box_h: u16 = @intCast(input_lines + 4);
    // 至少给消息区留 1 行 + 帮助栏 1 行 + 输入框上边距 1 行
    if (input_box_h + 3 > area.height) input_box_h = area.height -| 3;

    // 聊天消息区：左边距 2 列，底部与输入框之间留 1 行外边距
    const chat_left_margin: u16 = 2;
    const input_top_margin: u16 = 1;

    const message_area = Rect{
        .x = area.x +| chat_left_margin,
        .y = area.y,
        .width = area.width -| chat_left_margin,
        .height = area.height -| (input_box_h + 1 + input_top_margin), // 帮助栏 + 上边距
    };
    drawMessages(state, message_area, buf);
    state.message_visible_rows = message_area.height;
    state.message_wrap_width = message_area.width;

    const input_area = Rect{
        .x = area.x,
        .y = area.y + area.height -| (input_box_h + 1),
        .width = area.width,
        .height = input_box_h,
    };
    state.input_box_top = input_area.y;
    drawInput(state, input_area, buf);

    // 叠加菜单弹窗
    switch (state.mode) {
        .model_select => drawOverlayMenu(state, area, buf, measureModelMenu(state).total_rows, drawModelSelect),
        .provider_models => drawOverlayMenu(state, area, buf, state.model_select_models.len, drawProviderModels),
        .provider_add => drawOverlayMenu(state, area, buf, 10, drawProviderAdd),
        .provider_confirm => {
            // 提供商列表在下，确认对话框叠在上面
            drawOverlayMenu(state, area, buf, measureModelMenu(state).total_rows, drawModelSelect);
            drawProviderConfirmOverlay(state, area, buf);
        },
        .compact_confirm => {
            // 帮助菜单在下，压缩确认对话框叠在上面
            drawOverlayMenu(state, area, buf, help_commands.len, drawHelpSelect);
            drawCompactConfirmOverlay(state, area, buf);
        },
        .thinking_select => drawOverlayMenu(state, area, buf, thinkingMenuRows(state), drawThinkingSelect),
        .settings => drawOverlayMenu(state, area, buf, settingsMenuRows(state), drawSettings),
        .settings_reset_confirm => {
            // 设置页在下，确认对话框叠在上面
            drawOverlayMenu(state, area, buf, settingsMenuRows(state), drawSettings);
            drawSettingsResetConfirmOverlay(state, area, buf);
        },
        .preset_select => drawOverlayMenu(state, area, buf, config_mod.presets.len + 1, drawPresetSelect),
        .session_select => drawOverlayMenu(state, area, buf, state.session_list.len + 1, drawSessionSelect),
        .session_confirm => {
            // 会话列表在下，确认对话框叠在上面
            drawOverlayMenu(state, area, buf, state.session_list.len + 1, drawSessionSelect);
            drawConfirmOverlay(state, area, buf);
        },
        .session_rename => {
            // 会话列表在下，重命名对话框叠在上面
            drawOverlayMenu(state, area, buf, state.session_list.len + 1, drawSessionSelect);
            drawRenameOverlay(state, area, buf);
        },
        .cwd_edit => {
            // 帮助菜单在下（从菜单进入时），编辑对话框叠在上面
            if (state.menu_parent != null) drawOverlayMenu(state, area, buf, help_commands.len, drawHelpSelect);
            drawCwdOverlay(state, area, buf);
        },
        .help_select => drawOverlayMenu(state, area, buf, help_commands.len, drawHelpSelect),
        else => {},
    }

    drawToast(state, area, buf);
    drawHelp(state, area, buf);
}

// 在主界面上叠加一个居中的菜单弹窗（高度随内容自适应）
fn drawOverlayMenu(
    state: *AppState,
    area: Rect,
    buf: *Buffer,
    content_rows: usize,
    comptime content: fn (*AppState, Rect, *Buffer) void,
) void {
    const max_h: u16 = @intCast(@as(u32, area.height) * 75 / 100);

    var w: u16 = @intCast(@as(u32, area.width) * 70 / 100);
    w = @max(w, @min(area.width, 44));

    var h: u16 = @intCast(@min(content_rows + 2, @as(usize, max_h)));
    h = @max(h, @min(area.height, 8));

    const popup = tui.centeredRectFixed(area, w, h);

    // 暗化弹窗以外的区域（保留原色，仅加 dim 修饰）
    dimOutsidePopup(buf, popup);

    // 清空弹窗区域（连同样式一起重置，避免背后高亮底色透出）
    clearArea(buf, popup);
    content(state, popup, buf);

    // 记录弹窗内部可见行数，供按键滚动计算使用
    state.menu_visible_rows = if (popup.height >= 2) popup.height - 2 else 0;
}

// 把区域内的单元格重置为空白（含样式与修饰符），用于叠加层清底
fn clearArea(buf: *Buffer, area: Rect) void {
    var y = area.y;
    while (y < area.y + area.height and y < buf.height) : (y += 1) {
        var x = area.x;
        while (x < area.x + area.width and x < buf.width) : (x += 1) {
            // 先经 setChar 写入空格（正确处理宽字符配对），再整体重置样式
            buf.setChar(x, y, ' ', .{ .fg = .reset, .bg = .reset });
            buf.set(x, y, .{});
        }
    }
}

fn dimOutsidePopup(buf: *Buffer, popup: Rect) void {
    var y: u16 = 0;
    while (y < buf.height) : (y += 1) {
        var x: u16 = 0;
        while (x < buf.width) {
            if (y >= popup.y and y < popup.y + popup.height and
                x >= popup.x and x < popup.x + popup.width)
            {
                x = popup.x + popup.width; // 跳过弹窗区域
                continue;
            }
            if (buf.get(x, y)) |cell| {
                if (!cell.isContinuation()) {
                    cell.modifier = cell.modifier.merge(.DIM);
                }
            }
            x += 1;
        }
    }
}

// 从 pos 处取下一段可视行（按换行符与显示宽度切分，支持中文宽字符）
fn nextVisualLine(content: []const u8, width: usize, pos: *usize) ?[]const u8 {
    if (pos.* >= content.len or width == 0) return null;
    const start = pos.*;
    var col: usize = 0;
    var i = start;
    while (i < content.len) {
        var cp_len: usize = std.unicode.utf8ByteSequenceLength(content[i]) catch 1;
        if (i + cp_len > content.len) cp_len = 1;
        const cp: u21 = if (cp_len == 1)
            content[i]
        else
            std.unicode.utf8Decode(content[i .. i + cp_len]) catch 0xFFFD;

        if (cp == '\n') {
            pos.* = i + 1;
            return content[start..i];
        }
        const w: usize = tui.render.codepointWidth(cp);
        if (col + w > width and i > start) {
            pos.* = i;
            return content[start..i];
        }
        col += w;
        i += cp_len;
    }
    pos.* = content.len;
    return content[start..];
}

fn countVisualLines(content: []const u8, width: usize) usize {
    var pos: usize = 0;
    var count: usize = 0;
    while (nextVisualLine(content, width, &pos) != null) {
        count += 1;
    }
    return count;
}

/// 思考块之后是否还有同一条消息的正文（工具块/正文）。
/// 没有正文时不再留"思考块与正文之间"的空行，避免与消息间隔叠加成两行
fn thoughtHasBody(msg: Message) bool {
    if (msg.tool_block != null) return true;
    // 优先看解析后的行数：正文为纯空白（如只剩尾随换行）时 md 已裁成 0 行，
    // 不应再保留“思考与正文之间的空行”（否则思考块与工具块间距多一行）
    if (msg.md) |md| return md.len > 0;
    return msg.content.len > 0;
}

/// 一条消息在指定宽度下占用的可视行数
fn messageRowCount(msg: Message, width: usize) usize {
    var total: usize = 0;
    // 思考块：折叠头 1 行 +（展开时）空行 + 思考内容 + 与正文之间的空行（仅有正文时）
    if (msg.reasoning != null) {
        total += 1;
        if (msg.reasoning_expanded) {
            total += 1;
            total += countVisualLines(msg.reasoning.?, width -| 2);
        }
        if (thoughtHasBody(msg)) total += 1;
    }

    // 工具块：shell 按宽度折行；diff 每逻辑行一行（不折行）
    if (msg.tool_block) |kind| return total + countBlockRows(msg.content, kind, width);

    if (msg.md) |md| {
        for (md) |*line| {
            total += md_mod.rowCount(line, width);
        }
        return total;
    }
    // 用户消息左侧占用 2 列（竖条 + 空格）
    const wrap_w = if (msg.user) width -| 2 else width;
    return total + countVisualLines(msg.content, wrap_w);
}

/// 使行数缓存失效。正文替换请优先走 `Message.setContent`（内部调用本函数并接管所有权）；
/// 直接改写缓存键未覆盖的字段后需手动调用。
fn invalidateRowCount(msg: *Message) void {
    msg.row_count_width = 0;
}

/// 带缓存的行数查询：drawMessages 每帧对全部消息调用，命中时必须 O(1)。
/// 缓存键与失效规则见 Message.row_count 字段的注释。
fn messageRowCountCached(msg: *Message, width: usize) usize {
    if (width == 0) return messageRowCount(msg.*, width);
    // 已卸载（窗口化）：行数是唯一真相（卸载时已固化）。宽度变化后该值可能
    // 略有偏差（近似），但消息一旦进入视口就会被重载并重算，自愈。
    // 不做"宽度变化就全量重载"——交互式调整窗口大小时会每帧触发全量重载。
    if (!msg.content_loaded) {
        // 懒加载壳（从未物化）：按元数据估算行高（宽度相关，按宽度缓存）。
        // 物化后 is_shell=false，之后的卸载走"冻结真实行数"（与窗口化既有行为一致）。
        if (msg.is_shell) {
            if (msg.row_count_width != width) {
                msg.row_count = estimateShellRows(msg.shell_bytes, msg.shell_lines, msg.entry_kind, width, msg.shell_thought);
                msg.row_count_width = width;
            }
            return msg.row_count;
        }
        return msg.row_count;
    }
    const rlen: usize = if (msg.reasoning) |r| r.len else 0;
    if (msg.row_count_width == width and
        msg.row_count_expanded == msg.reasoning_expanded and
        msg.row_count_content_len == msg.content.len and
        msg.row_count_reasoning_len == rlen)
    {
        return msg.row_count;
    }
    const rows = messageRowCount(msg.*, width);
    msg.row_count = rows;
    msg.row_count_width = width;
    msg.row_count_expanded = msg.reasoning_expanded;
    msg.row_count_content_len = msg.content.len;
    msg.row_count_reasoning_len = rlen;
    return rows;
}

/// 工具调用的参数索引条目（懒加载物化块/调用行时生成标题用）
const ToolCallArgs = struct { name: []const u8, arguments: []const u8 };

/// 懒加载显示：尾部完整物化的行数阈值（估算口径）。
/// 约 10 屏——首屏 + 上下滚动余量；更远的消息由窗口化机制按需物化。
const lazy_materialize_lines: usize = 400;

/// 懒加载壳的行高估算：不物化内容，仅按"字节数 + 逻辑行数"估算行数。
/// 系数由真实长会话（15.8k 行）拟合，宽度 60~200 全程偏差 ≤3.4%；
/// 真实行数在消息滚入视口物化后生效（物化会清掉 is_shell）。
/// 参数：bytes = 显示正文字节数；lines = 显示正文逻辑行数（换行数 + 1）；
///      has_reasoning = 是否有思考块（决定思考折叠头与空行）
fn estimateShellRows(bytes: usize, lines: usize, kind: EntryKind, width: usize, has_reasoning: bool) usize {
    if (width == 0) return 0;
    var rows: usize = 0;
    if (has_reasoning) {
        rows += 1; // 思考折叠头
        if (kind == .text and lines > 0) rows += 1; // 思考与正文之间的空行
    }
    switch (kind) {
        .shell_block => {
            // shell 块：标题 1 行 + 正文（≤20 行）+ 截断行 + 折行余量
            const shown = @min(lines, 20);
            const trunc: usize = if (lines > 20) 1 else 0;
            const shown_bytes = if (lines > 0) bytes * shown / lines else 0;
            const cols = shown_bytes * 3 / 2; // CF=1.5
            const wrapped = (cols + width - 1) / width;
            const extra = if (wrapped > shown) wrapped - shown else 0;
            rows += 1 + shown + trunc + extra * 5 / 4; // G=1.25
        },
        .diff_block => {
            // diff 块：标题 1 行 + 每逻辑行 1 行（≤40）+ 截断行（不折行）
            const shown = @min(lines, 40);
            const trunc: usize = if (lines > 40) 1 else 0;
            rows += 1 + shown + trunc;
        },
        .call_line, .fail_line => {
            // 调用行/失败行：单行（宽度极窄时可能折行，忽略不计）
            rows += 1;
        },
        .text => {
            // 普通文本：逻辑行数 + 折行余量
            const cols = bytes * 13 / 10; // CF=1.3
            const wrapped = (cols + width - 1) / width;
            const extra = if (wrapped > lines) wrapped - lines else 0;
            rows += lines + extra * 5 / 4; // G=1.25
        },
    }
    return if (rows == 0) 1 else rows;
}

/// 思考块头行："▸/▾ Thought: 2.3s"（可点击展开/折叠）
fn drawThoughtHeader(state: *AppState, buf: *Buffer, x: u16, y: u16, msg: Message, msg_idx: usize) void {
    const arrow: []const u8 = if (msg.reasoning_expanded) "⌵ " else "> ";
    const xpos = drawTextAt(buf, x, y, arrow, .{ .fg = .cyan });
    var tbuf: [32]u8 = undefined;
    const text = formatThoughtLabel(&tbuf, thoughtDurationMs(state, msg, msg_idx));
    _ = drawTextAt(buf, xpos, y, text, .{ .fg = .{ .rgb = .{ .r = 110, .g = 160, .b = 220 } } });
}

fn formatThoughtLabel(buf: []u8, ms: i64) []const u8 {
    const clamped = if (ms < 0) 0 else ms;
    const secs = @divTrunc(clamped, 1000);
    const tenth = @divTrunc(@mod(clamped, 1000), 100);
    return std.fmt.bufPrint(buf, "Thought: {d}.{d}s", .{ secs, tenth }) catch "Thought";
}

/// 思考耗时：优先用已定格的耗时，进行中（该消息尚无正文）时按当前时间滚动
fn thoughtDurationMs(state: *AppState, msg: Message, msg_idx: usize) i64 {
    if (msg.reasoning == null) return 0;
    if (msg.reasoning_ms > 0) return msg.reasoning_ms;
    if (msg.reasoning_start_ms == 0) return 0;
    var end = msg.reasoning_end_ms;
    if (msg.content.len == 0 and state.isStreaming() and state.streaming_msg_idx == msg_idx) {
        end = std.Io.Timestamp.now(state.io, .awake).toMilliseconds();
    }
    return if (end > msg.reasoning_start_ms) end - msg.reasoning_start_ms else 0;
}

fn recordThoughtRow(state: *AppState, y: u16, msg_idx: usize) void {
    if (state.thought_row_count >= state.thought_rows.len) return;
    state.thought_rows[state.thought_row_count] = .{ .y = y, .msg = msg_idx };
    state.thought_row_count += 1;
}

fn thoughtRowAt(state: *AppState, y: u16) ?usize {
    for (state.thought_rows[0..state.thought_row_count]) |row| {
        if (row.y == y) return row.msg;
    }
    return null;
}

/// 设置思考块展开状态；keep_view 为真时保持上方内容不动（文档流），
/// 否则仅在用户已上翻时补偿偏移，贴底时保持跟随
fn setThoughtExpanded(state: *AppState, msg_idx: usize, expanded: bool, keep_view: bool) void {
    if (msg_idx >= state.messages.items.len) return;
    const msg = &state.messages.items[msg_idx];
    // 窗口化：已卸载的消息先重载（否则 reasoning 为 null 会静默失败）
    if (!msg.content_loaded) {
        if (!state.reloadMessage(msg, state.message_wrap_width)) return;
    }
    if (msg.reasoning == null) return;
    if (msg.reasoning_expanded == expanded) return;

    const width = state.message_wrap_width;
    const rows_before = if (width > 0) messageRowCount(msg.*, width) else 0;
    msg.reasoning_expanded = expanded;

    // 锚点模型：展开/折叠只改变**该条消息自身**的行数。
    // - 锚点在其他消息：视口内容不动，无需处理；
    // - 锚点在本消息：展开/折叠插入/删除的行都在正文之前（思考头之下），
    //   若锚点行在思考头之后，行号同步平移，保持指向的视觉内容不变。
    if (width == 0 or state.follow_tail or state.anchor_msg != msg_idx) return;
    const rows_after = messageRowCount(msg.*, width);
    if (rows_after == rows_before) return;
    if (state.anchor_row == 0) return; // 锚在思考头：头部行不变
    if (rows_after > rows_before) {
        state.anchor_row += rows_after - rows_before;
        if (state.anchor_row > rows_after) state.anchor_row = rows_after;
    } else {
        const drop = rows_before - rows_after;
        state.anchor_row = if (state.anchor_row > drop) state.anchor_row - drop else 0;
    }
    _ = keep_view;
}

fn toggleThought(state: *AppState, msg_idx: usize) void {
    if (msg_idx >= state.messages.items.len) return;
    const msg = &state.messages.items[msg_idx];
    if (msg.reasoning == null) return;
    setThoughtExpanded(state, msg_idx, !msg.reasoning_expanded, true);
}

/// ── 窗口化：按锚点位置卸载/重载消息内容（锚点模型）──
///
/// 长会话（数千条）全量驻留内容会占几十 MB。这里按"锚点 ± 若干屏"维护一个
/// 驻留窗口：窗口外的消息卸载内容（释放 content/reasoning/md），滚回时按 db_id
/// 重载。只处理 db_id != 0 的历史消息；实时生成/系统提示等内存消息永不卸载。
///
/// 锚点模型下，窗口区间从锚点向上下各数 keep 行（O(可视窗口) 而非 O(全消息数)）。
/// 物化导致的行数变化不影响锚点内容（视口上方不依赖下方行数），无需补偿。
const window_keep_screens: usize = 4; // 视口上下各保留的屏数
/// 回拉触发：锚点上方可滚行数不足这么多时，向前拉一批更早历史。
/// 必须**小于** trimWindow 的 keep_lines（否则拉/裁死循环）。
const trim_pull_trigger_rows: usize = 60;

fn updateMessageWindow(state: *AppState, width: usize, viewport_rows: usize) void {
    if (!state.windowing_enabled) return;
    if (width == 0 or viewport_rows == 0) return;
    if (state.messages.items.len == 0) return;

    // 锚点位置（跟随态：先同步到尾部视口顶部）
    if (state.follow_tail) state.computeTailTop(width, viewport_rows);
    const anchor = state.anchor_msg;
    const keep = viewport_rows *| window_keep_screens;

    // 1) 向前数：从**锚点行**起向下累计 keep 行 + 一屏，得到 keep_hi。
    //    注意：锚点可能在一条长消息的中间/尾部（如 894 行的超长正文），
    //    此时视口会跨过该消息结尾、包含后续消息——必须从锚点剩余行起算
    //    （旧写法用整条 span 去凑，导致 keep_hi 截断在 anchor+1，
    //    把视口内跨界到的后续消息误判为“区间外”卸载 → 绘制空白；
    //    实测复现：894 行消息尾部锚点，下一条消息被卸载）。
    var keep_hi: usize = state.messages.items.len;
    {
        var need = keep +| viewport_rows;
        // 锚点所在消息的剩余行（含其后的分隔空行由 msgSpan 计入）
        const a_rows = state.msgRows(anchor, width);
        const a_span = state.msgSpan(anchor, width);
        const in_msg = a_span - @min(state.anchor_row, a_rows);
        if (in_msg >= need) {
            keep_hi = anchor + 1;
        } else {
            need -= in_msg;
            var i = anchor + 1;
            while (i < state.messages.items.len) : (i += 1) {
                const span = state.msgSpan(i, width);
                if (span >= need) {
                    keep_hi = i + 1;
                    break;
                }
                need -= span;
            }
        }
    }
    // 2) 向后数：锚点起向上累计 keep 行，得到 keep_lo（反向数行）
    var keep_lo: usize = 0;
    {
        var need = keep;
        var i = anchor;
        // 锚点行本身算入
        if (state.anchor_row < need) need -= state.anchor_row else need = 0;
        while (i > 0 and need > 0) {
            i -= 1;
            const span = state.msgSpan(i, width);
            if (span >= need) break;
            need -= span;
        }
        keep_lo = i;
    }

    // 3) 区间内重载、区间外卸载（只遍历窗口区间 + 边界外一条，O(窗口大小)）
    var i = keep_lo;
    while (i < keep_hi) : (i += 1) {
        const msg = &state.messages.items[i];
        if (!msg.content_loaded) _ = state.reloadMessage(msg, width);
    }
    // 区间外：锚点下方一段（只扫到下一个已卸载的即可）
    var j = keep_hi;
    while (j < state.messages.items.len) : (j += 1) {
        const msg = &state.messages.items[j];
        if (!msg.content_loaded) break;
        state.unloadMessage(msg, width);
    }
    // 区间外：锚点上方一段（从 keep_lo-1 向下扫到第一个已卸载的）
    if (keep_lo > 0) {
        var k = keep_lo;
        while (k > 0) {
            k -= 1;
            const msg = &state.messages.items[k];
            if (!msg.content_loaded) break;
            state.unloadMessage(msg, width);
        }
    }

    // 4) 回拉：锚点靠近数组头（上方可滚条数不足）且有被裁历史时，
    //    先向前拉一批（默认 200 条），插到数组头供继续上滚；
    //    再裁剪远端（顺序很重要：先拉后裁，避免刚拉到的又被裁掉）。
    //    触发条件与裁剪保留量解耦：用“锚点距数组头的行数”而非下标，
    //    否则保留量大时永远触发不了回拉。
    if (state.trimmed_above > 0) {
        var above_rows: usize = state.anchor_row;
        var k = state.anchor_msg;
        while (k > 0 and above_rows < trim_pull_trigger_rows) {
            k -= 1;
            above_rows +|= state.msgSpan(k, width);
        }
        if (above_rows < trim_pull_trigger_rows) {
            _ = pullHistoryAbove(state, width, 200);
        }
    }
    trimWindow(state, width);

    // 4b) 尾部不足：锚点下方可绘行数 < 一屏时——
    //     - 还有未加载历史（tail_has_more）→ 回拉一批补到尾部；
    //     - 已到会话尾 → 吸附回跟随态（**底部钳制**，等价旧模型的 max_offset 钳制）。
    //     不加钳制时锚点会越过"内容末尾 - 一屏"，视口底部露出大片空白
    //     （实测：上滚后再下滚，锚点停在倒数几条消息处、下方只剩十几行）。
    {
        var below: usize = 0;
        var bi = state.anchor_msg;
        if (bi < state.messages.items.len) {
            const rows = state.msgRows(bi, width);
            below +|= rows - @min(state.anchor_row, rows);
            bi += 1;
        }
        while (bi < state.messages.items.len and below < viewport_rows) : (bi += 1) {
            below +|= state.msgSpan(bi, width);
        }
        if (below < viewport_rows) {
            if (state.tail_has_more) {
                _ = pullHistoryBelow(state, width, 200);
            } else if (!state.follow_tail) {
                // 吸附跟随态：下一帧 computeTailTop 把锚点对齐到"内容末尾 - 一屏"
                state.follow_tail = true;
            }
        }
    }

    // 防御：锚点越界（裁剪后可能短暂不一致）时钳回合法范围
    if (state.messages.items.len == 0) {
        state.anchor_msg = 0;
        state.anchor_row = 0;
        state.follow_tail = true;
    } else if (state.anchor_msg >= state.messages.items.len) {
        state.anchor_msg = state.messages.items.len - 1;
        state.anchor_row = 0;
    }
}

/// 窗口裁剪：保留锚点上下各 window_keep_screens 屏的历史消息，
/// 更远的历史**整个丢弃**（连 Message 结构体），内存不随会话增长。
/// 实时消息（db_id == 0）永不裁：它们总在数组尾部（本轮生成），
/// 所以“头部连续段可裁”的判定天然安全。
fn trimWindow(state: *AppState, width: usize) void {
    if (state.messages.items.len == 0) return;
    // 保留量：**同时**满足"≥4 屏行数"与"≥keep_entries 条"，
    // 保证一次回拉（400 条）的量不会被下一次裁剪立刻吃掉（否则拉/裁互相抵消）。
    // 保留量：**同时**满足"≥4 屏行数"与"≥keep_entries 条"。
    // keep_entries 必须大于回拉批量（200）：回拉会把锚点推向数组中部，
    // 若保留条数小于批量，刚拉的批次会被下一帧当作"远端口"裁掉 → 死循环。
    const viewport = if (state.message_visible_rows > 0) state.message_visible_rows else state.messagePageRows();
    const keep_lines = (viewport +| 1) *| window_keep_screens;
    const keep_entries: usize = 500;

    // 头部：从锚点向上累计，直到**行数与条数两个阈值都满足**；再往前的历史可裁。
    // 注意循环退出条件：两个需求都为 0 才停（旧写法先减条目再检查，
    // 导致提前退出、保留量不足，回拉批次被下一帧裁掉→死循环）。
    var cut_hi: usize = 0;
    {
        var need_lines = keep_lines;
        var need_entries = keep_entries;
        if (state.anchor_row < need_lines) need_lines -= state.anchor_row else need_lines = 0;
        var i = state.anchor_msg;
        while (i > 0 and (need_lines > 0 or need_entries > 0)) {
            i -= 1;
            if (need_entries > 0) need_entries -= 1;
            const span = state.msgSpan(i, width);
            if (need_lines > 0) need_lines = if (span >= need_lines) 0 else need_lines - span;
        }
        cut_hi = i;
    }
    if (cut_hi > 0) {
        // 只裁历史段：遇到本轮实时消息立即停。
        // 注意 db_id == 0 不能单独作为“实时”判据：历史区也有 db_id=0 的派生显示行
        // （压缩摘要黄标题、格式化提示）。真正的“本轮”消息都在数组尾部，
        // 由保护区间 [protect_from, len) 划定。
        const protect_from = blk: {
            var p = state.messages.items.len;
            if (state.streaming_msg_idx) |idx| p = @min(p, idx);
            if (state.compact_head_idx) |idx| p = @min(p, idx);
            if (state.compact_msg_idx) |idx| p = @min(p, idx);
            break :blk p;
        };
        const n = @min(cut_hi, protect_from);
        if (n > 0) {
            clearRefsAbove(state, n);
            for (state.messages.items[0..n]) |m| state.freeDisplayMessage(m);
            const remaining = state.messages.items.len - n;
            std.mem.copyForwards(Message, state.messages.items[0..remaining], state.messages.items[n..]);
            state.messages.items.len = remaining;
            state.trimmed_above += n;
            state.anchor_msg -|= n;
        }
    }

    // 尾部裁剪：锚点向下超过 keep 行且尾部是历史消息（非本轮实时）时，
    // 把远端尾部整个丢弃；tail_has_more 置 true（向下滚到数组尾时回拉）。
    {
        var need_lines = keep_lines;
        var need_entries = keep_entries;
        // 锚点所在条目剩余行 + 向后累计
        const rows = state.msgRows(state.anchor_msg, width);
        const in_msg = rows - @min(state.anchor_row, rows);
        need_lines = if (in_msg >= need_lines) 0 else need_lines - in_msg;
        var j = state.anchor_msg + 1;
        while (j < state.messages.items.len and (need_lines > 0 or need_entries > 0)) : (j += 1) {
            if (need_entries > 0) need_entries -= 1;
            const span = state.msgSpan(j, width);
            if (need_lines > 0) need_lines = if (span >= need_lines) 0 else need_lines - span;
        }
        const cut_lo = j;
        if (cut_lo < state.messages.items.len) {
            // 尾部段必须全是可丢弃的历史（不能被本轮实时消息隔断）：
            // 从 cut_lo 到末尾逐条检查，遇到 db_id == 0（实时/派生）则放弃尾部裁剪。
            var all_hist = true;
            for (state.messages.items[cut_lo..]) |m| {
                if (m.db_id == 0) {
                    all_hist = false;
                    break;
                }
            }
            if (all_hist) {
                for (state.messages.items[cut_lo..]) |m| state.freeDisplayMessage(m);
                state.messages.items.len = cut_lo;
                state.tail_has_more = true;
            }
        }
    }
}

/// 清除指向“即将被裁掉的前 n 条”的引用（保守：直接清除整个选区/思考行缓存，
/// 并钳制各保存下标；选区高亮下一帧会随新绘制重建）。
fn clearRefsAbove(state: *AppState, n: usize) void {
    if (state.sel_active and state.sel_area == .messages) {
        if (state.sel_anchor.msg < n or state.sel_current.msg < n) state.clearSelection();
    }
    state.thought_row_count = 0; // 每帧重建，直接清空
    if (state.streaming_msg_idx) |idx| {
        state.streaming_msg_idx = if (idx >= n) idx - n else null;
    }
    if (state.compact_msg_idx) |idx| state.compact_msg_idx = if (idx >= n) idx - n else null;
    if (state.compact_head_idx) |idx| state.compact_head_idx = if (idx >= n) idx - n else null;
}

/// 向上滚动到窗口头部时，按 db_id 回拉一批更早的历史插入数组头。
/// 返回拉取条数（0 = 已到会话开头）。
fn pullHistoryAbove(state: *AppState, width: usize, count: usize) usize {
    _ = width;
    if (!state.windowing_enabled) return 0;
    if (state.messages.items.len == 0) return 0;
    const db = if (state.db) |*d| d else return 0;
    // 取数组中**最小**的 db_id（最早已加载行）。不能取“头部第一个非 0”：
    // 数组头可能是 db_id == 0 的派生行（压缩摘要标题），跳过它会取到更大的 id，
    // 导致反复回拉同一批（拉进来又被裁，锚点震荡）。
    var min_id: i64 = 0;
    for (state.messages.items) |m| {
        if (m.db_id == 0) continue;
        if (min_id == 0 or m.db_id < min_id) min_id = m.db_id;
    }
    if (min_id == 0) return 0;
    var scratch = std.heap.ArenaAllocator.init(state.allocator);
    defer scratch.deinit();
    const rows = db.loadMessagesBefore(scratch.allocator(), state.session_id, min_id, count) catch return 0;
    if (rows.len == 0) return 0;

    // 保存锚定态：materializeRowAt 内部（addLoadedAssistantMessage / addUserMessageDb）
    // 会把 follow_tail 置 true（那是"加载会话"路径的语义：新内容应贴底跟随），
    // 但回拉是向**头部**插入历史，必须保持用户当前的锚定位置不变，否则锚点会被
    // 重置到尾端，与回拉互相抵消（实测表现：拉/裁死循环、锚点卡住）。
    const saved_follow = state.follow_tail;
    const saved_anchor_msg = state.anchor_msg;
    const saved_anchor_row = state.anchor_row;

    // 降序 → 反转成升序，逐条物化为显示条目插到头部。
    // 复用懒加载物化路径：这里直接用 buildDisplayFromMeta 的单条子集逻辑，
    // 为避免大改，插入前先临时 append 到尾部再用 rotate 移到头部？
    // 简单稳妥：逐条插入头部（条数少，O(n) 移动可接受）。
    var inserted: usize = 0;
    var i: usize = rows.len;
    while (i > 0) {
        i -= 1;
        const row = rows[i];
        const n_before = state.messages.items.len;
        state.materializeRowAt(row, 0); // 先追加到尾部
        if (state.messages.items.len == n_before) continue;
        // 把最后一条旋转到头部
        const last = state.messages.items[state.messages.items.len - 1];
        var k: usize = state.messages.items.len - 1;
        while (k > 0) : (k -= 1) {
            state.messages.items[k] = state.messages.items[k - 1];
        }
        state.messages.items[0] = last;
        inserted += 1;
    }
    if (inserted > 0) {
        state.trimmed_above -|= inserted;
        // 恢复锚定态：锚点随头部插入整体后移 inserted（指向同一条内容）
        state.follow_tail = saved_follow;
        state.anchor_msg = saved_anchor_msg + inserted;
        state.anchor_row = saved_anchor_row;
        // 下标引用整体后移 inserted
        if (state.streaming_msg_idx) |idx| state.streaming_msg_idx = idx + inserted;
        if (state.compact_msg_idx) |idx| state.compact_msg_idx = idx + inserted;
        if (state.compact_head_idx) |idx| state.compact_head_idx = idx + inserted;
    }
    return inserted;
}

/// 向下滚动到窗口尾部时，按 db_id 回拉一批更晚的历史追加到数组尾。
/// 返回拉取条数（0 = 已到会话尾）。
fn pullHistoryBelow(state: *AppState, width: usize, count: usize) usize {
    _ = width;
    if (!state.windowing_enabled) return 0;
    if (state.messages.items.len == 0) return 0;
    const db = if (state.db) |*d| d else return 0;
    // 取数组中**最大**的 db_id（最晚已加载行）
    var max_id: i64 = 0;
    for (state.messages.items) |m| {
        if (m.db_id == 0) continue;
        if (m.db_id > max_id) max_id = m.db_id;
    }
    if (max_id == 0) return 0;
    var scratch = std.heap.ArenaAllocator.init(state.allocator);
    defer scratch.deinit();
    const rows = db.loadMessagesAfterLimited(scratch.allocator(), state.session_id, max_id, count) catch return 0;
    if (rows.len == 0) {
        state.tail_has_more = false; // 已到会话尾
        return 0;
    }

    // 保存锚定态（materializeRowAt 会置 follow_tail，见 pullHistoryAbove 注释）
    const saved_follow = state.follow_tail;
    const saved_anchor_msg = state.anchor_msg;
    const saved_anchor_row = state.anchor_row;

    var inserted: usize = 0;
    for (rows) |row| {
        const n_before = state.messages.items.len;
        state.materializeRowAt(row, state.messages.items.len);
        if (state.messages.items.len > n_before) inserted += 1;
    }
    if (inserted > 0) {
        state.follow_tail = saved_follow;
        state.anchor_msg = saved_anchor_msg;
        state.anchor_row = saved_anchor_row;
        // 若拉到会话尾（不足一批），标记尾部已完整
        if (inserted < count) state.tail_has_more = false;
    } else {
        state.tail_has_more = false;
    }
    return inserted;
}

fn drawMessages(state: *AppState, area: Rect, buf: *Buffer) void {
    if (area.height == 0 or area.width == 0) return;

    const width: usize = area.width;
    const visible_lines = @as(usize, area.height);

    // 窗口化：先按视口位置卸载/重载消息内容（保证视口附近的内容已驻留）
    updateMessageWindow(state, width, visible_lines);

    state.sel_row_count = 0;
    state.thought_row_count = 0;

    if (state.messages.items.len == 0) {
        buf.setString(area.x, area.y, "暂无消息", .{ .fg = .dark_gray });
        return;
    }

    // 锚点模型：视口从 (anchor_msg, anchor_row) 开始向下绘制。
    // 跟随态：锚点 = 尾部视口顶部（按真实视口高度回数）。
    // 上/下方消息的行数变化（物化/折叠/流式追加）不影响本视口——无需补偿。
    if (state.follow_tail) state.computeTailTop(width, visible_lines);
    if (state.anchor_msg >= state.messages.items.len) {
        state.anchor_msg = state.messages.items.len - 1;
        state.anchor_row = 0;
    }
    const start_line = state.anchor_row;

    // 从锚点开始绘制（同时构建选择映射）
    var current_line: usize = 0;
    var y = area.y;
    outer: for (state.messages.items[state.anchor_msg..], state.anchor_msg..) |*msg, msg_idx| {
        // 整条消息完全位于视口之上：用缓存行数直接跳过，不触碰其内容。
        const msg_rows = messageRowCountCached(msg, width);
        const sep_rows: usize = if (msg_idx + 1 < state.messages.items.len) 1 else 0;
        if (current_line + msg_rows + sep_rows <= start_line) {
            current_line += msg_rows + sep_rows;
            continue;
        }

        // 思考块：折叠头（可点击切换）+ 展开时的思考内容
        if (msg.reasoning != null) {
            if (current_line >= start_line) {
                if (y >= area.y + area.height) break :outer;
                drawThoughtHeader(state, buf, area.x, y, msg.*, msg_idx);
                recordThoughtRow(state, y, msg_idx);
                y += 1;
            }
            current_line += 1;

            if (msg.reasoning_expanded) {
                // 头与思考内容之间空一行
                if (current_line >= start_line) {
                    if (y >= area.y + area.height) break :outer;
                    y += 1;
                }
                current_line += 1;

                var tpos: usize = 0;
                while (nextVisualLine(msg.reasoning.?, width -| 2, &tpos)) |text| {
                    if (current_line >= start_line) {
                        if (y >= area.y + area.height) break :outer;
                        _ = buf.putString(area.x +| 2, y, text, area.width -| 2, .{ .fg = .dark_gray });
                        recordReasoningRow(state, msg_idx, msg.reasoning.?, text, area.x +| 2, y);
                        y += 1;
                    }
                    current_line += 1;
                }
            }

            // 思考块与正文之间空一行（无正文时不留，避免与消息间隔叠成两行）
            if (thoughtHasBody(msg.*)) {
                if (current_line >= start_line) {
                    if (y >= area.y + area.height) break :outer;
                    y += 1;
                }
                current_line += 1;
            }
        }

        if (msg.tool_block) |block_kind| {
            // 工具块：整块底色。shell 标题/输出自动折行；diff 每行一条（截断）
            var lpos: usize = 0;
            var line_index: usize = 0;
            while (nextBlockLine(msg.content, &lpos)) |text| {
                if (block_kind == .diff) {
                    if (current_line >= start_line) {
                        if (y >= area.y + area.height) break :outer;
                        drawToolBlockRow(state, buf, area, msg_idx, msg.content, text, line_index, block_kind, msg.tool_error, y);
                        y += 1;
                    }
                    current_line += 1;
                } else {
                    var vpos: usize = 0;
                    var vindex: usize = 0;
                    while (true) : (vindex += 1) {
                        const seg_opt = nextVisualLine(text, width, &vpos);
                        const seg: []const u8 = seg_opt orelse "";
                        var more = vpos < text.len;
                        var show_ellipsis = false;
                        // 标题超过上限：最后一行以 … 收尾
                        if (line_index == 0 and vindex + 1 >= shell_header_max_rows and more) {
                            show_ellipsis = true;
                            more = false;
                        }
                        if (current_line >= start_line) {
                            if (y >= area.y + area.height) break :outer;
                            const draw_text: []const u8 = if (show_ellipsis) "…" else seg;
                            drawToolBlockRow(state, buf, area, msg_idx, msg.content, draw_text, line_index, block_kind, msg.tool_error, y);
                            y += 1;
                        }
                        current_line += 1;
                        if (!more) break;
                    }
                }
                line_index += 1;
            }
        } else if (msg.md) |md| {
            for (md) |*line| {
                const rows = md_mod.rowCount(line, width);
                var r: usize = 0;
                while (r < rows) : (r += 1) {
                    if (current_line >= start_line) {
                        if (y >= area.y + area.height) break :outer;
                        md_mod.drawRow(buf, area.x, y, line, width, r, md_mod.default_styles);
                        recordMdRow(state, msg_idx, msg.content, line, width, r, area.x, y);
                        y += 1;
                    }
                    current_line += 1;
                }
            }
        } else {
            const wrap_w = if (msg.user) width -| 2 else width;
            const text_x = if (msg.user) area.x +| 2 else area.x;
            const text_w = if (msg.user) area.width -| 2 else area.width;
            var pos: usize = 0;
            while (nextVisualLine(msg.content, wrap_w, &pos)) |text| {
                if (current_line >= start_line) {
                    if (y >= area.y + area.height) break :outer;
                    if (msg.user) {
                        // 左侧竖条：与输入框边框同色（粉紫）
                        _ = buf.putString(area.x, y, "▌", 1, .{ .fg = .magenta });
                    }
                    _ = buf.putString(text_x, y, text, text_w, msg.style);
                    recordPlainRow(state, msg_idx, msg.content, text, text_x, y);
                    y += 1;
                }
                current_line += 1;
            }
        }

        // 消息之间插入一个空行
        if (msg_idx + 1 < state.messages.items.len) {
            if (current_line >= start_line) {
                if (y >= area.y + area.height) break :outer;
                y += 1;
            }
            current_line += 1;
        }
    }

    // 选中高亮（内容坐标 → 当前帧屏幕位置）
    if (state.sel_active and state.sel_area == .messages) {
        highlightSelection(state, buf);
    }

    // 滚动指示器（锚点模型）：▲ = 锚点上方还有内容；▼ = 不在跟随态
    if (!state.follow_tail or state.anchor_msg > 0 or state.anchor_row > 0) {
        if (state.anchor_msg > 0 or state.anchor_row > 0) {
            buf.setString(area.x + area.width -| 3, area.y, " ▲ ", .{ .fg = .yellow });
        }
    }
    if (!state.follow_tail) {
        buf.setString(area.x + area.width -| 3, area.y + area.height -| 1, " ▼ ", .{ .fg = .yellow });
    }
}

/// 屏幕行 → 该行的内容位置（x 超出片段范围时夹取到最近端点）
fn pointInRow(row: *const SelRow, x: u16) ?SelPoint {
    var first: ?SelPoint = null;
    var first_x: u16 = 0;
    var last: ?SelPoint = null;
    for (row.segs[0..row.seg_count]) |seg| {
        if (seg.off == sel_no_off) continue;
        if (first == null) {
            first = .{ .msg = row.msg, .source = row.source, .off = seg.off };
            first_x = seg.x;
        }
        if (x >= seg.x and x < seg.x +| seg.width) {
            return .{ .msg = row.msg, .source = row.source, .off = seg.off + offsetInSegment(seg, x - seg.x) };
        }
        last = .{ .msg = row.msg, .source = row.source, .off = seg.off + seg.text.len };
    }
    if (first) |f| {
        if (x < first_x) return f;
        return last;
    }
    return null;
}

/// 行映射是否仍指向当前消息缓冲（防御：绘制后内容被重分配/释放的陈旧行）
fn rowSegmentsLive(state: *const AppState, row: *const SelRow) bool {
    if (row.msg >= state.messages.items.len) return false;
    if (row.seg_count == 0) return true;
    const msg = state.messages.items[row.msg];
    const buf: []const u8 = if (row.source == .reasoning)
        (if (msg.reasoning) |r| r else "")
    else
        msg.content;
    if (buf.len == 0) return false;
    const base = @intFromPtr(buf.ptr);
    const end = base + buf.len;
    for (row.segs[0..row.seg_count]) |seg| {
        if (seg.off == sel_no_off) continue;
        const p = @intFromPtr(seg.text.ptr);
        if (p < base or p + seg.text.len > end) return false;
    }
    return true;
}

/// 记录一条 Markdown 渲染行的选择映射。
/// 非内容片段（边框/填充空格）不占槽位，而是折叠进前一个内容片段的宽度，
/// 这样复杂表格行也能完整记录。
fn recordMdRow(state: *AppState, msg_idx: usize, content: []const u8, line: *const md_mod.Line, width: usize, target_row: usize, x0: u16, y: u16) void {
    if (state.sel_row_count >= state.sel_rows.len) return;
    const row = &state.sel_rows[state.sel_row_count];
    row.* = .{ .y = y, .msg = msg_idx, .source = .content, .seg_count = 0 };

    var raw: [64]md_mod.Segment = undefined;
    const n = md_mod.rowSegments(line, width, target_row, &raw);

    const base = @intFromPtr(content.ptr);
    const endp = base + content.len;
    for (raw[0..n]) |seg| {
        const p = @intFromPtr(seg.text.ptr);
        const seg_x: u16 = x0 +| @as(u16, @intCast(@min(seg.x, 0xFFFF)));
        const seg_w: u16 = @intCast(@min(seg.width, 0xFFFF));
        if (p >= base and p + seg.text.len <= endp) {
            if (row.seg_count >= row.segs.len) break;
            row.segs[row.seg_count] = .{
                .text = seg.text,
                .off = p - base,
                .x = seg_x,
                .width = seg_w,
            };
            row.seg_count += 1;
        } else if (row.seg_count > 0) {
            // 条形/填充等非内容片段：并入前一个内容片段
            const prev = &row.segs[row.seg_count - 1];
            const end_x = seg_x +| seg_w;
            if (end_x > prev.x) prev.width = end_x - prev.x;
        }
    }
    state.sel_row_count += 1;
}

/// 记录一条纯文本渲染行的选择映射
fn recordPlainRow(state: *AppState, msg_idx: usize, content: []const u8, text: []const u8, x: u16, y: u16) void {
    if (state.sel_row_count >= state.sel_rows.len) return;
    const row = &state.sel_rows[state.sel_row_count];
    row.* = .{ .y = y, .msg = msg_idx, .source = .content, .seg_count = 1 };

    var entry = SelSegment{
        .text = text,
        .x = x,
        .width = @intCast(@min(tui.render.stringWidth(text), 0xFFFF)),
    };
    const base = @intFromPtr(content.ptr);
    const p = @intFromPtr(text.ptr);
    if (p >= base and p + text.len <= base + content.len) {
        entry.off = p - base;
    }
    row.segs[0] = entry;
    state.sel_row_count += 1;
}

/// 记录一条思考内容渲染行的选择映射（来源为 reasoning）
fn recordReasoningRow(state: *AppState, msg_idx: usize, reasoning: []const u8, text: []const u8, x: u16, y: u16) void {
    if (state.sel_row_count >= state.sel_rows.len) return;
    const row = &state.sel_rows[state.sel_row_count];
    row.* = .{ .y = y, .msg = msg_idx, .source = .reasoning, .seg_count = 1 };

    var entry = SelSegment{
        .text = text,
        .x = x,
        .width = @intCast(@min(tui.render.stringWidth(text), 0xFFFF)),
    };
    const base = @intFromPtr(reasoning.ptr);
    const p = @intFromPtr(text.ptr);
    if (p >= base and p + text.len <= base + reasoning.len) {
        entry.off = p - base;
    }
    row.segs[0] = entry;
    state.sel_row_count += 1;
}

/// 在渲染缓冲上叠加选中高亮（反色）
fn highlightSelection(state: *AppState, buf: *Buffer) void {
    const lo_hi = orderSelPoints(state.sel_anchor, state.sel_current);
    const lo = lo_hi[0];
    const hi = lo_hi[1];

    const lo_pos = selPointPos(lo);
    const hi_pos = selPointPos(hi);

    for (state.sel_rows[0..state.sel_row_count]) |*row| {
        const row_pos: PartPos = .{ .msg = row.msg, .source = row.source };
        if (partLess(row_pos, lo_pos) or partLess(hi_pos, row_pos)) continue;
        const content_len = if (row.msg < state.messages.items.len) blk: {
            const m = state.messages.items[row.msg];
            break :blk if (row.source == .reasoning) (if (m.reasoning) |r| r.len else 0) else m.content.len;
        } else 0;

        const range: [2]usize = if (partEql(lo_pos, hi_pos))
            .{ lo.off, hi.off }
        else if (partEql(row_pos, lo_pos))
            .{ lo.off, content_len }
        else if (partEql(row_pos, hi_pos))
            .{ 0, hi.off }
        else
            .{ 0, content_len };
        if (range[1] <= range[0]) continue;

        for (row.segs[0..row.seg_count]) |seg| {
            if (seg.off == sel_no_off) continue;
            const off = seg.off;
            if (off >= range[1] or off + seg.text.len <= range[0]) continue;

            var x = seg.x;
            var i: usize = 0;
            while (i < seg.text.len) {
                const dec = decodeUtf8At(seg.text, i);
                const w: usize = tui.render.codepointWidth(dec.cp);
                const g = off + i;
                if (g >= range[0] and g < range[1]) {
                    var k: usize = 0;
                    while (k < w) : (k += 1) {
                        if (buf.get(x +| @as(u16, @intCast(@min(k, 0xFFFF))), row.y)) |cell| {
                            cell.modifier = cell.modifier.merge(.REVERSED);
                        }
                    }
                }
                x +|= @intCast(w);
                i += dec.len;
            }
        }
    }
}

const ModelMenuMetrics = struct {
    selected_row: usize = 0,
    total_rows: usize = 0,
};

// 计算 drawModelSelect 的行布局（最近使用 + 提供商列表）
fn measureModelMenu(state: *AppState) ModelMenuMetrics {
    var m: ModelMenuMetrics = .{};
    var row: usize = 0;
    var idx: usize = 0;

    if (state.model_select_recent_count > 0) {
        row += 1; // "最近使用:" 标题
        for (0..state.model_select_recent_count) |_| {
            if (idx == state.model_select_index) m.selected_row = row;
            row += 1;
            idx += 1;
        }
        row += 1; // 空行
    }

    if (state.config.providers.items.len > 0) {
        row += 1; // "提供商:" 标题
        for (state.config.providers.items) |_| {
            if (idx == state.model_select_index) m.selected_row = row;
            row += 1;
            idx += 1;
        }
    }

    // 「+ 添加提供商…」固定末项
    if (idx == state.model_select_index) m.selected_row = row;
    row += 1;

    if (state.config.providers.items.len == 0 and state.model_select_recent_count == 0) {
        row += 1; // 空状态提示
    }

    m.total_rows = row;
    return m;
}

fn menuRowY(inner: Rect, row: usize, view_start: usize) ?u16 {
    if (row < view_start) return null;
    const offset = row - view_start;
    if (offset >= inner.height) return null;
    return inner.y + @as(u16, @intCast(offset));
}

// 在 (x, y) 处绘制一段文本，返回下一段的起始 x 位置
fn drawTextAt(buf: *Buffer, x: u16, y: u16, text: []const u8, style: Style) u16 {
    buf.setString(x, y, text, style);
    const w = tui.render.stringWidth(text);
    return x + @as(u16, @intCast(@min(w, 0xFFFF)));
}

// 右上角临时悬浮通知：小圆角框，2 秒后自动消失（空闲轮询 80ms，足以准时清除）
fn drawToast(state: *AppState, area: Rect, buf: *Buffer) void {
    if (state.toast_len == 0) return;
    const now = std.Io.Timestamp.now(state.io, .awake).toMilliseconds();
    if (now >= state.toast_until_ms) return;

    const text = state.toast[0..state.toast_len];
    const text_w = tui.render.stringWidth(text);
    const max_box_w: u16 = @min(@as(u16, 56), if (area.width > 4) area.width - 4 else 0);
    if (max_box_w < 12 or area.height < 8) return;
    const box_w: u16 = @intCast(@min(text_w + 4, @as(usize, max_box_w)));
    const box = Rect{
        .x = area.x + area.width - box_w - 2,
        .y = area.y + 1,
        .width = box_w,
        .height = 3,
    };
    if (box.x < area.x or box.y + box.height > area.y + area.height) return;

    clearArea(buf, box);
    const blk = Block{
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(box, buf);
    const inner = blk.inner(box);
    if (inner.height == 0 or inner.width <= 2) return;
    buf.setStringTruncated(inner.x + 1, inner.y, text, inner.width - 2, .{ .fg = .white });
}

fn drawModelSelect(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 选择模型 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    // 计算滚动位置，保证当前选中项可见
    const metrics = measureModelMenu(state);
    const visible = @as(usize, inner.height);
    var view_start: usize = 0;
    if (metrics.selected_row >= visible) {
        view_start = metrics.selected_row - visible + 1;
    }

    var row: usize = 0;
    var idx: usize = 0;

    // 最近使用的模型
    if (state.model_select_recent_count > 0) {
        if (menuRowY(inner, row, view_start)) |ry| {
            buf.setString(inner.x, ry, "最近使用:", .{ .fg = .yellow });
        }
        row += 1;

        for (0..state.model_select_recent_count) |i| {
            if (menuRowY(inner, row, view_start)) |ry| {
                const entry = state.model_select_recent[i];
                const model_name = entry.name[0..entry.len];
                const is_selected = idx == state.model_select_index;
                const is_current = state.isCurrentProvider(entry.provider) and
                    std.mem.eql(u8, model_name, state.config.current_model);

                var prefix: []const u8 = "  ";
                var style: Style = .{ .fg = .white };
                var sub_bg: Style = .{};
                if (is_selected) {
                    prefix = "> ";
                    style = .{ .fg = .black, .bg = .white };
                    sub_bg = .{ .bg = .white };
                }

                var x = inner.x;
                x = drawTextAt(buf, x, ry, prefix, style);
                x = drawTextAt(buf, x, ry, model_name, style);

                // 所属提供商（灰色）
                if (entry.provider < state.config.providers.items.len) {
                    var pbuf: [160]u8 = undefined;
                    const ptext = std.fmt.bufPrint(&pbuf, " ({s})", .{state.config.providers.items[entry.provider].name}) catch "";
                    if (ptext.len > 0) {
                        var pstyle = sub_bg;
                        pstyle.fg = .dark_gray;
                        x = drawTextAt(buf, x, ry, ptext, pstyle);
                    }
                }

                // （当前）标记（绿色）
                if (is_current) {
                    var cstyle = sub_bg;
                    cstyle.fg = .green;
                    _ = drawTextAt(buf, x, ry, " (当前)", cstyle);
                }
            }
            row += 1;
            idx += 1;
        }
        row += 1; // 空行
    }

    // 提供商列表
    if (state.config.providers.items.len > 0) {
        if (menuRowY(inner, row, view_start)) |ry| {
            buf.setString(inner.x, ry, "提供商:", .{ .fg = .yellow });
        }
        row += 1;

        for (state.config.providers.items, 0..) |p, pi| {
            if (menuRowY(inner, row, view_start)) |ry| {
                const is_selected = idx == state.model_select_index;
                const is_current = state.isCurrentProvider(pi);

                var prefix: []const u8 = "  ";
                var style: Style = .{ .fg = .white };
                var sub_bg: Style = .{};
                if (is_selected) {
                    prefix = "> ";
                    style = .{ .fg = .black, .bg = .white };
                    sub_bg = .{ .bg = .white };
                }

                var x = inner.x;
                x = drawTextAt(buf, x, ry, prefix, style);
                x = drawTextAt(buf, x, ry, p.name, style);

                // 预设名（灰色）：openai / opencode-go / 自定义
                if (p.preset.len > 0) {
                    if (config_mod.findPreset(p.preset)) |pr| {
                        var dstyle = sub_bg;
                        dstyle.fg = .dark_gray;
                        x = drawTextAt(buf, x, ry, " · ", dstyle);
                        x = drawTextAt(buf, x, ry, pr.display, dstyle);
                    }
                }

                // 缓存/会话亲和方言徽标
                const beh = config_mod.behavior(&p);
                const aff_tag: ?[]const u8 = switch (beh.affinity) {
                    .none => null,
                    .opencode => "zen",
                    .openai => "cache",
                    .openrouter => "or",
                    .fireworks => "affinity",
                };
                if (beh.cache_key or aff_tag != null) {
                    var sb: [64]u8 = undefined;
                    const tag = std.fmt.bufPrint(&sb, " [{s}{s}{s}]", .{
                        if (beh.cache_key) "cache" else "",
                        if (beh.cache_key and aff_tag != null) "+" else "",
                        aff_tag orelse "",
                    }) catch "";
                    if (tag.len > 0) {
                        var gstyle = sub_bg;
                        gstyle.fg = .dark_gray;
                        x = drawTextAt(buf, x, ry, tag, gstyle);
                    }
                }

                // env ✓ / env ✗（key 留空且配置了环境变量名时）
                const env_name = p.effectiveApiKeyEnv();
                if (p.api_key.len == 0 and env_name.len > 0) {
                    const present = if (state.environ_map) |env| env.get(env_name) != null else false;
                    var estyle = sub_bg;
                    estyle.fg = if (present) .green else .dark_gray;
                    x = drawTextAt(buf, x, ry, if (present) " [env ✓]" else " [env ✗]", estyle);
                }

                // （当前）标记（绿色）
                if (is_current) {
                    var cstyle = sub_bg;
                    cstyle.fg = .green;
                    _ = drawTextAt(buf, x, ry, " (当前)", cstyle);
                }
            }
            row += 1;
            idx += 1;
        }
    }

    // 「+ 添加提供商…」
    if (menuRowY(inner, row, view_start)) |ry| {
        const is_selected = idx == state.model_select_index;
        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .dark_gray };
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
        }
        var x = inner.x;
        x = drawTextAt(buf, x, ry, prefix, style);
        _ = drawTextAt(buf, x, ry, "+ 添加提供商…", style);
    }
    row += 1;

    if (state.config.providers.items.len == 0 and state.model_select_recent_count == 0) {
        if (menuRowY(inner, row, view_start)) |ry| {
            buf.setString(inner.x, ry, "暂无提供商，选择上方项或按 Ctrl+A", .{ .fg = .dark_gray });
        }
    }
}

/// 删除提供商后修正最近模型引用：移除指向该项的条目，后续下标整体前移
fn pruneRecentProviderRefs(recent: []RecentEntry, count: *usize, removed_idx: usize) void {
    var i: usize = 0;
    while (i < count.*) {
        const e = recent[i];
        if (e.provider == removed_idx) {
            var j = i;
            while (j + 1 < count.*) : (j += 1) {
                recent[j] = recent[j + 1];
            }
            count.* -= 1;
        } else {
            if (e.provider > removed_idx) recent[i].provider = e.provider - 1;
            i += 1;
        }
    }
}

fn drawPresetSelect(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 添加提供商 - 选择预设 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .cyan },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    const visible = @as(usize, inner.height);
    var view_start: usize = 0;
    if (state.preset_select_index >= visible) {
        view_start = state.preset_select_index - visible + 1;
    }

    var row: usize = 0;
    for (config_mod.presets, 0..) |pr, i| {
        if (menuRowY(inner, row, view_start)) |ry| {
            const is_selected = i == state.preset_select_index;
            var prefix: []const u8 = "  ";
            var style: Style = .{ .fg = .white };
            var sub_bg: Style = .{};
            if (is_selected) {
                prefix = "> ";
                style = .{ .fg = .black, .bg = .white };
                sub_bg = .{ .bg = .white };
            }
            var x = inner.x;
            x = drawTextAt(buf, x, ry, prefix, style);
            x = drawTextAt(buf, x, ry, pr.display, style);

            var e_buf: [96]u8 = undefined;
            const env_text = if (pr.api_key_env.len > 0)
                std.fmt.bufPrint(&e_buf, " [{s}]", .{pr.api_key_env}) catch ""
            else
                "";
            if (env_text.len > 0) {
                var estyle = sub_bg;
                const present = if (state.environ_map) |env| env.get(pr.api_key_env) != null else false;
                estyle.fg = if (present) .green else .dark_gray;
                x = drawTextAt(buf, x, ry, env_text, estyle);
            }

            var u_buf: [160]u8 = undefined;
            const url_text = std.fmt.bufPrint(&u_buf, "  {s}", .{pr.endpoint}) catch "";
            var ustyle = sub_bg;
            ustyle.fg = .dark_gray;
            _ = drawTextAt(buf, x, ry, url_text, ustyle);
        }
        row += 1;
    }

    // 末项：自定义
    if (menuRowY(inner, row, view_start)) |ry| {
        const is_selected = state.preset_select_index == config_mod.presets.len;
        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .dark_gray };
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
        }
        var x = inner.x;
        x = drawTextAt(buf, x, ry, prefix, style);
        _ = drawTextAt(buf, x, ry, "自定义… (手动填写全部字段)", style);
    }
}

fn drawThinkingSelect(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 选择思考强度 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    const pid = providerTableId(state.currentProvider());
    const info = thinkingInfoFor(&state.config, pid, state.currentModel());
    const levels = info.levels;
    const cur = state.currentThinkingEx().level;
    var y = inner.y;
    for (levels, 0..) |lv, i| {
        if (y >= inner.y + inner.height) break;
        const is_selected = i == state.thinking_select_index;
        const is_current = std.mem.eql(u8, lv, cur);
        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .white };
        var sub_bg: Style = .{};
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
            sub_bg = .{ .bg = .white };
        }
        var x = inner.x;
        x = drawTextAt(buf, x, y, prefix, style);
        x = drawTextAt(buf, x, y, lv, style);
        if (is_current) {
            var cstyle = sub_bg;
            cstyle.fg = .green;
            _ = drawTextAt(buf, x, y, " (当前)", cstyle);
        }
        y += 1;
    }
    // 未知模型提示（能力表外：全档位可选，需自行尝试）
    if (!info.known and y < inner.y + inner.height) {
        _ = drawTextAt(buf, inner.x + 2, y, "（不在能力表中，请自行尝试）", .{ .fg = .dark_gray });
    }
}

/// 思考选单的菜单行数（含未知模型提示行）
fn thinkingMenuRows(state: *AppState) usize {
    const pid = providerTableId(state.currentProvider());
    const info = thinkingInfoFor(&state.config, pid, state.currentModel());
    return info.levels.len + @as(usize, if (info.known) 0 else 1);
}

/// 设置页的菜单行数（条目 + 底部提示行）
fn settingsMenuRows(state: *AppState) usize {
    _ = state;
    return settings_layout.len + 1;
}

fn drawSettings(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 设置 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);
    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    // 滚动窗口：可视内容高 = 面板内高 - 1（底部提示行）
    state.settings_visible_rows = @max(inner.height -| 1, 1);
    const win = settingsWindow(state.settings_index, state.settings_scroll, state.settings_visible_rows);
    state.settings_scroll = win.start;
    var y = inner.y;
    if (win.more_above) {
        var ab: [64]u8 = undefined;
        const t = std.fmt.bufPrint(&ab, "▲ 上面还有 {d} 项", .{win.start}) catch "▲";
        _ = drawTextAt(buf, inner.x + 1, y, t, .{ .fg = .dark_gray });
        y += 1;
    }
    const end = @min(win.start + win.count, settings_layout.len);
    for (settings_layout[win.start..end], win.start..) |row, i| {
        if (y >= inner.y + inner.height) break;
        if (row.id == null) {
            _ = drawTextAt(buf, inner.x + 1, y, row.group, .{ .fg = .dark_gray, .modifier = .{ .bold = true } });
            y += 1;
            continue;
        }
        const id = row.id.?;
        const is_selected = i == state.settings_index;
        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .white };
        var value_style: Style = .{ .fg = .yellow };
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
            // 纯黑（不加 bold：部分终端把粗体黑渲染成亮黑/灰，白底上发灰）
            value_style = .{ .fg = .black, .bg = .white };
        }
        var x = inner.x;
        x = drawTextAt(buf, x, y, prefix, style);
        const editing = state.settings_edit and is_selected;
        // 编辑态（文本/数字行统一）：行不高亮（避免与字符选区冲突）；前缀青色作位置锚点，
        // 值区只画选区白底；插入光标用**真实终端光标**（与"编辑提供商"表单一致，
        // 终端原生闪烁，不冲突 IME）
        if (editing) {
            var label_buf: [64]u8 = undefined;
            x = drawTextAt(buf, x, y, settingLabelText(state, id, &label_buf), .{ .fg = .white });
            const text = state.settings_edit_buf[0..state.settings_edit_len];
            const sel = state.settingsSelRange();
            const caret = state.settings_cursor;
            var vw: u16 = @intCast(@min(tui.render.stringWidth(text), 0xFFFF));
            if (caret >= state.settings_edit_len) vw += 1; // 末尾光标占一列
            if (vw + 4 < inner.width) {
                const vx: u16 = inner.x + inner.width - 2 - vw;
                var cx = vx;
                const sel_style: Style = .{ .fg = .black, .bg = .white };
                var bi: usize = 0;
                while (bi < text.len) {
                    const n = std.unicode.utf8ByteSequenceLength(text[bi]) catch 1;
                    const m = @min(n, text.len - bi);
                    const in_sel = if (sel) |r| bi >= r[0] and bi < r[1] else false;
                    const sty: Style = if (in_sel) sel_style else .{ .fg = .yellow };
                    cx = drawTextAt(buf, cx, y, text[bi .. bi + m], sty);
                    bi += m;
                }
                // 真实终端光标：落在光标字符处（末尾 = 文本之后一格）
                const pre: []const u8 = text[0..caret];
                const pre_w: u16 = @intCast(@min(tui.render.stringWidth(pre), 0xFFFF));
                state.term_cursor_x = vx +| pre_w;
                state.term_cursor_y = y;
                state.term_cursor_valid = true;
            }
            y += 1;
            continue;
        }
        var label_buf: [64]u8 = undefined;
        _ = drawTextAt(buf, x, y, settingLabelText(state, id, &label_buf), style);
        var vb: [64]u8 = undefined;
        const vt = settingValueText(state, id, &vb);
        // 右对齐按**显示宽度**（中文 1 字 3 字节但占 2 列；用字节长度会参差不齐）
        const vw: u16 = @intCast(@min(tui.render.stringWidth(vt), 0xFFFF));
        const fits = vw + 4 < inner.width;
        if (vt.len > 0 and fits) {
            const vx: u16 = inner.x + inner.width - 2 - vw;
            _ = drawTextAt(buf, vx, y, vt, value_style);
        }
        y += 1;
    }
    if (win.more_below and y < inner.y + inner.height) {
        var bb: [64]u8 = undefined;
        const t = std.fmt.bufPrint(&bb, "▼ 下面还有 {d} 项", .{settings_layout.len - end}) catch "▼";
        _ = drawTextAt(buf, inner.x + 1, y, t, .{ .fg = .dark_gray });
        y += 1;
    }
    // 提示行贴底（有空间时）
    const hint_y = inner.y + inner.height - 1;
    if (hint_y >= y) {
        const hint = if (state.settings_edit)
            settings_edit_hint
        else
            "（←→/Enter 调整；文本行 Enter 编辑；↑↓ 滚动）";
        _ = drawTextAt(buf, inner.x + 1, hint_y, hint, .{ .fg = .dark_gray });
    }
}

fn drawProviderModels(state: *AppState, area: Rect, buf: *Buffer) void {
    var title_buf: [256]u8 = undefined;
    const provider_name = if (state.model_select_provider < state.config.providers.items.len)
        state.config.providers.items[state.model_select_provider].name
    else
        "?";
    const title = std.fmt.bufPrint(&title_buf, " 选择模型 - {s} ", .{provider_name}) catch " 选择模型 ";

    const blk = Block{
        .title = title,
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    const visible = @as(usize, inner.height);
    const total = state.model_select_models.len;

    // 使用持久化视口并做边界钳制
    var view_start = state.model_view_start;
    const max_start = if (total > visible) total - visible else 0;
    if (view_start > max_start) view_start = max_start;

    var y = inner.y;
    for (state.model_select_models, 0..) |m, i| {
        if (i < view_start) continue;
        if (y >= inner.y + inner.height) break;
        if (m.id.len == 0) continue;

        const is_selected = i == state.model_select_index;
        const is_current = state.isCurrentProvider(state.model_select_provider) and
            std.mem.eql(u8, m.id, state.config.current_model);

        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .white };
        var sub_bg: Style = .{};
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
            sub_bg = .{ .bg = .white };
        }

        var x = inner.x;
        x = drawTextAt(buf, x, y, prefix, style);
        x = drawTextAt(buf, x, y, m.id, style);

        // （当前）标记（绿色）
        if (is_current) {
            var cstyle = sub_bg;
            cstyle.fg = .green;
            _ = drawTextAt(buf, x, y, " (当前)", cstyle);
        }
        y += 1;
    }
}

fn drawSessionSelect(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 选择会话 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .cyan },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    const total = state.session_list.len + 1; // 第 0 项为"新建会话"
    const visible = @as(usize, inner.height);
    var row_start = state.session_view_start;
    const max_start = if (total > visible) total - visible else 0;
    if (row_start > max_start) row_start = max_start;

    const now = std.Io.Timestamp.now(state.io, .real).toSeconds();

    var y = inner.y;
    var i: usize = row_start;
    while (i < total and y < inner.y + inner.height) : (i += 1) {
        const is_selected = i == state.session_select_index;
        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .white };
        var sub_bg: Style = .{};
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
            sub_bg = .{ .bg = .white };
        }

        if (i == 0) {
            var x = inner.x;
            x = drawTextAt(buf, x, y, prefix, style);
            _ = drawTextAt(buf, x, y, "＋ 新建会话", style);
        } else {
            const s = state.session_list[i - 1];
            const title = if (s.title.len > 0) s.title else "(未命名)";
            var tbuf: [32]u8 = undefined;
            const rel = formatRelativeTime(&tbuf, now, s.last_active_at);

            var line_buf: [512]u8 = undefined;
            const text = std.fmt.bufPrint(&line_buf, "{s}{s}  ·  {d} 条  ·  {s}", .{ prefix, title, s.msg_count, rel }) catch prefix;
            const x = drawTextAt(buf, inner.x, y, text, style);

            if (s.id == state.session_id) {
                var cstyle = sub_bg;
                cstyle.fg = .green;
                _ = drawTextAt(buf, x, y, " (当前)", cstyle);
            }
        }
        y += 1;
    }
}

fn drawHelpSelect(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 选择操作 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .yellow },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    for (help_commands, 0..) |cmd, i| {
        if (y >= inner.y + inner.height) break;
        const is_selected = i == state.help_select_index;

        var prefix: []const u8 = "  ";
        var style: Style = .{ .fg = .white };
        var sub_bg: Style = .{};
        if (is_selected) {
            prefix = "> ";
            style = .{ .fg = .black, .bg = .white };
            sub_bg = .{ .bg = .white };
        }

        var name_buf: [20]u8 = undefined;
        const name_padded = std.fmt.bufPrint(&name_buf, "{s:<12}", .{cmd.name}) catch cmd.name;

        var x = inner.x;
        x = drawTextAt(buf, x, y, prefix, style);
        x = drawTextAt(buf, x, y, name_padded, style);

        var dstyle = sub_bg;
        dstyle.fg = if (is_selected) .black else .dark_gray;
        _ = drawTextAt(buf, x, y, cmd.desc, dstyle);
        y += 1;
    }
}

fn drawRenameOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 60 / 100);
    w = @min(@max(w, 44), 80);
    var h: u16 = 7;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);

    const blk = Block{
        .title = " 重命名会话 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .cyan },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(popup, buf);

    const inner = blk.inner(popup);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    var id_buf: [64]u8 = undefined;
    const hint = std.fmt.bufPrint(&id_buf, "会话 #{d}", .{state.rename_session_id}) catch "会话";
    buf.setString(inner.x, y, hint, .{ .fg = .dark_gray });
    y += 2;

    // 输入框（单行）：选区高亮由 TextArea.render 处理
    state.dialog_input.focused = true;
    const field_area = Rect{ .x = inner.x, .y = y, .width = inner.width, .height = 1 };
    state.dialog_field_rect = field_area; // 记录屏幕区域（鼠标框选用）
    // 与主输入框同一套光标：先应用视口，再算真实终端光标坐标，最后渲染
    state.dialog_input.applyViewport(field_area.width, 1);
    if (inputCursorScreenPos(&state.dialog_input, field_area)) |p| {
        state.term_cursor_x = p[0];
        state.term_cursor_y = p[1];
        state.term_cursor_valid = true;
    }
    state.dialog_input.render(field_area, buf);

    if (inner.height > 3) {
        buf.setString(inner.x, inner.y + inner.height -| 1, "Enter 保存 · Esc 取消 · Ctrl+A 全选 · Ctrl+X 剪切", .{ .fg = .dark_gray });
    }
}

fn drawCwdOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 60 / 100);
    w = @min(@max(w, 44), 80);
    var h: u16 = 8;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);

    const blk = Block{
        .title = " 切换工作目录 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .cyan },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(popup, buf);

    const inner = blk.inner(popup);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    // 当前目录（参考值；输入框里是要切换到的目标）
    var cur_buf: [1024]u8 = undefined;
    const cur = if (state.work_dir.len > 0)
        (std.fmt.bufPrint(&cur_buf, "当前: {s}", .{state.work_dir}) catch "当前目录")
    else
        "当前: 未设置（跟随启动目录）";
    buf.setStringTruncated(inner.x, y, cur, inner.width, .{ .fg = .dark_gray });
    y += 2;

    // 输入框（单行）：选区高亮由 TextArea.render 处理
    state.dialog_input.focused = true;
    const field_area = Rect{ .x = inner.x, .y = y, .width = inner.width, .height = 1 };
    state.dialog_field_rect = field_area; // 记录屏幕区域（鼠标框选用）
    // 与主输入框同一套光标：先应用视口，再算真实终端光标坐标，最后渲染
    state.dialog_input.applyViewport(field_area.width, 1);
    if (inputCursorScreenPos(&state.dialog_input, field_area)) |p| {
        state.term_cursor_x = p[0];
        state.term_cursor_y = p[1];
        state.term_cursor_valid = true;
    }
    state.dialog_input.render(field_area, buf);

    // 错误行（提交失败时红字；否则帮助行）
    if (inner.height > 4) {
        if (state.cwd_edit_error_len > 0) {
            var ebuf: [288]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "✗ {s}", .{state.cwd_edit_error[0..state.cwd_edit_error_len]}) catch "✗ 无效路径";
            buf.setStringTruncated(inner.x, inner.y + 4, emsg, inner.width, .{ .fg = .red });
        }
        buf.setString(inner.x, inner.y + inner.height -| 1, "Enter 应用 · Esc 取消 · 清空输入=跟随启动目录", .{ .fg = .dark_gray });
    }
}

fn drawConfirmOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 50 / 100);
    w = @min(@max(w, 40), 64);
    var h: u16 = 6;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);
    drawConfirmDialog(state, popup, buf);
}

fn drawConfirmDialog(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 确认删除 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .red },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;

    // 第一行：问题
    if (state.confirm_stage == 1) {
        var qb: [96]u8 = undefined;
        const q = std.fmt.bufPrint(&qb, "是否要删除会话 #{d}？", .{state.confirm_session_id}) catch "是否要删除？";
        buf.setString(inner.x, y, q, .{ .fg = .white });
    } else {
        buf.setString(inner.x, y, "真的要删除吗？", .{ .fg = .red, .modifier = .{ .bold = true } });
    }
    y += 1;

    // 第二行：标题 / 警告
    if (inner.height > 1) {
        if (state.confirm_stage == 1) {
            var tb: [160]u8 = undefined;
            const title = if (state.confirm_title_len > 0) state.confirm_title[0..state.confirm_title_len] else "(未命名)";
            const t = std.fmt.bufPrint(&tb, "「{s}」", .{title}) catch "";
            if (t.len > 0) buf.setString(inner.x, y, t, .{ .fg = .dark_gray });
        } else {
            buf.setString(inner.x, y, "删除后无法恢复，消息将一并删除", .{ .fg = .dark_gray });
        }
    }
    y += 2;

    // 按钮行：居中 [ 否 ]  [ 是 ]
    if (y >= inner.y + inner.height) return;
    const no_text = "[ 否 ]";
    const yes_text = "[ 是 ]";
    const no_w = tui.render.stringWidth(no_text);
    const gap: usize = 4;
    const yes_w = tui.render.stringWidth(yes_text);
    const total_w: u16 = @intCast(no_w + gap + yes_w);
    var x = inner.x + (inner.width -| total_w) / 2;

    const no_style: Style = if (!state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };
    const yes_style: Style = if (state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };

    x = drawTextAt(buf, x, y, no_text, no_style);
    _ = drawTextAt(buf, x + @as(u16, @intCast(gap)), y, yes_text, yes_style);
}

fn drawProviderConfirmOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 50 / 100);
    w = @min(@max(w, 40), 64);
    var h: u16 = 6;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);
    drawProviderConfirmDialog(state, popup, buf);
}

fn drawProviderConfirmDialog(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 确认删除提供商 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = .red },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    const target = if (state.provider_confirm_index) |idx|
        (if (idx < state.config.providers.items.len) state.config.providers.items[idx] else null)
    else
        null;

    var y = inner.y;

    // 第一行：问题
    if (state.confirm_stage == 1) {
        var qb: [160]u8 = undefined;
        const name = if (target) |p| p.name else "?";
        const q = std.fmt.bufPrint(&qb, "是否要删除提供商「{s}」？", .{name}) catch "是否要删除提供商？";
        buf.setString(inner.x, y, q, .{ .fg = .white });
    } else {
        buf.setString(inner.x, y, "真的要删除吗？", .{ .fg = .red, .modifier = .{ .bold = true } });
    }
    y += 1;

    // 第二行：地址 / 警告
    if (inner.height > 1) {
        if (state.confirm_stage == 1) {
            if (target) |p| {
                var tb: [200]u8 = undefined;
                const t = std.fmt.bufPrint(&tb, "{s}", .{p.endpoint}) catch "";
                if (t.len > 0) buf.setString(inner.x, y, t, .{ .fg = .dark_gray });
            }
        } else {
            buf.setString(inner.x, y, "删除后需重新填写地址与密钥", .{ .fg = .dark_gray });
        }
    }
    y += 2;

    // 按钮行：居中 [ 否 ]  [ 是 ]
    if (y >= inner.y + inner.height) return;
    const no_text = "[ 否 ]";
    const yes_text = "[ 是 ]";
    const no_w = tui.render.stringWidth(no_text);
    const gap: usize = 4;
    const yes_w = tui.render.stringWidth(yes_text);
    const total_w: u16 = @intCast(no_w + gap + yes_w);
    var x = inner.x + (inner.width -| total_w) / 2;

    const no_style: Style = if (!state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };
    const yes_style: Style = if (state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };

    x = drawTextAt(buf, x, y, no_text, no_style);
    _ = drawTextAt(buf, x + @as(u16, @intCast(gap)), y, yes_text, yes_style);
}

fn drawCompactConfirmOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 50 / 100);
    w = @min(@max(w, 40), 64);
    var h: u16 = 6;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);
    drawCompactConfirmDialog(state, popup, buf);
}

fn drawCompactConfirmDialog(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 确认压缩上下文 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = busy_accent },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    if (state.confirm_stage == 1) {
        buf.setString(inner.x, y, "是否要压缩当前会话的上下文？", .{ .fg = .white });
    } else {
        buf.setString(inner.x, y, "真的要压缩吗？", .{ .fg = .red, .modifier = .{ .bold = true } });
    }
    y += 1;

    if (inner.height > 1) {
        if (state.confirm_stage == 1) {
            var nb: [24]u8 = undefined;
            var tb: [200]u8 = undefined;
            const t = std.fmt.bufPrint(&tb, "将把较早消息交给模型生成摘要（当前约 {s} tok）", .{
                formatCount(&nb, @intCast(state.estimateRequestTokens())),
            }) catch "将把较早消息交给模型生成摘要";
            buf.setString(inner.x, y, t, .{ .fg = .dark_gray });
        } else {
            buf.setString(inner.x, y, "较早消息将只保留摘要；原文仍可回看（会产生一次模型请求）", .{ .fg = .dark_gray });
        }
    }
    y += 2;

    // 按钮行：居中 [ 否 ]  [ 是 ]
    if (y >= inner.y + inner.height) return;
    const no_text = "[ 否 ]";
    const yes_text = "[ 是 ]";
    const no_w = tui.render.stringWidth(no_text);
    const gap: usize = 4;
    const yes_w = tui.render.stringWidth(yes_text);
    const total_w: u16 = @intCast(no_w + gap + yes_w);
    var x = inner.x + (inner.width -| total_w) / 2;

    const no_style: Style = if (!state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };
    const yes_style: Style = if (state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };

    x = drawTextAt(buf, x, y, no_text, no_style);
    _ = drawTextAt(buf, x + @as(u16, @intCast(gap)), y, yes_text, yes_style);
}

fn drawSettingsResetConfirmOverlay(state: *AppState, area: Rect, buf: *Buffer) void {
    var w: u16 = @intCast(@as(u32, area.width) * 50 / 100);
    w = @min(@max(w, 40), 64);
    var h: u16 = 6;
    if (h > area.height) h = area.height;
    const popup = tui.centeredRectFixed(area, w, h);

    dimOutsidePopup(buf, popup);
    clearArea(buf, popup);
    drawSettingsResetConfirmDialog(state, popup, buf);
}

fn drawSettingsResetConfirmDialog(state: *AppState, area: Rect, buf: *Buffer) void {
    const blk = Block{
        .title = " 恢复默认设置 ",
        .borders = Borders.ALL,
        .border_style = .{ .fg = busy_accent },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    var y = inner.y;
    if (state.confirm_stage == 1) {
        buf.setString(inner.x, y, "把设置页全部选项恢复为默认值？", .{ .fg = .white });
    } else {
        buf.setString(inner.x, y, "真的要恢复默认吗？", .{ .fg = .red, .modifier = .{ .bold = true } });
    }
    y += 1;

    if (inner.height > 1) {
        if (state.confirm_stage == 1) {
            buf.setString(inner.x, y, "压缩与上下文相关选项回到出厂值（提供商、模型、会话不受影响）", .{ .fg = .dark_gray });
        } else {
            buf.setString(inner.x, y, "立即生效并写入 config.json", .{ .fg = .dark_gray });
        }
    }
    y += 2;

    if (y >= inner.y + inner.height) return;
    const no_text = "[ 否 ]";
    const yes_text = "[ 是 ]";
    const no_w = tui.render.stringWidth(no_text);
    const gap: usize = 4;
    const yes_w = tui.render.stringWidth(yes_text);
    const total_w: u16 = @intCast(no_w + gap + yes_w);
    var x = inner.x + (inner.width -| total_w) / 2;

    const no_style: Style = if (!state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };
    const yes_style: Style = if (state.confirm_yes)
        .{ .fg = .black, .bg = .white, .modifier = .{ .bold = true } }
    else
        .{ .fg = .white };

    x = drawTextAt(buf, x, y, no_text, no_style);
    _ = drawTextAt(buf, x + @as(u16, @intCast(gap)), y, yes_text, yes_style);
}

fn formatRelativeTime(buf: []u8, now: i64, ts: i64) []const u8 {
    var diff = now - ts;
    if (diff < 0) diff = 0;
    if (diff < 60) return std.fmt.bufPrint(buf, "刚刚", .{}) catch "";
    if (diff < 3600) return std.fmt.bufPrint(buf, "{d} 分钟前", .{@divTrunc(diff, 60)}) catch "";
    if (diff < 86400) return std.fmt.bufPrint(buf, "{d} 小时前", .{@divTrunc(diff, 3600)}) catch "";
    if (diff < 86400 * 30) return std.fmt.bufPrint(buf, "{d} 天前", .{@divTrunc(diff, 86400)}) catch "";
    if (diff < 86400 * 365) return std.fmt.bufPrint(buf, "{d} 个月前", .{@divTrunc(diff, 86400 * 30)}) catch "";
    return std.fmt.bufPrint(buf, "{d} 年前", .{@divTrunc(diff, 86400 * 365)}) catch "";
}

fn drawProviderAdd(state: *AppState, area: Rect, buf: *Buffer) void {
    const title = if (state.provider_edit_index != null) " 编辑提供商 " else " 添加提供商 ";
    const blk = Block{
        .title = title,
        .borders = Borders.ALL,
        .border_style = .{ .fg = .cyan },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height < 10 or inner.width < 24) return;

    var y = inner.y + 1;
    state.provider_form_row_count = 0; // 每帧重建（鼠标框选用）
    if (state.providerFormLocked()) {
        // 预设字段：名称/地址只读展示
        drawFormStatic(buf, inner, y, "名称", state.provider_form_name.value());
        y += 2;
        drawFormStatic(buf, inner, y, "地址", state.provider_form_url.value());
        y += 2;
        var locked_rect: ?Rect = null;
        if (drawFormField(buf, inner, y, "密钥", &state.provider_form_key, state.provider_form_field == 2)) |fr| {
            if (state.provider_form_field == 2) locked_rect = fr;
        }
        recordProviderFormRow(state, inner.x, y, 2);
        y += 2;
        if (drawFormField(buf, inner, y, "环境变量", &state.provider_form_key_env, state.provider_form_field == 3)) |fr| {
            if (state.provider_form_field == 3) locked_rect = fr;
        }
        recordProviderFormRow(state, inner.x, y, 3);
        // 真实终端光标：定位到当前字段的插入点（与主输入框同一套光标行为）
        if (locked_rect) |fr| setFormCursor(state, fr);

        if (y + 2 < inner.y + inner.height) {
            buf.setString(inner.x, y + 2, "名称/地址来自预设不可修改；密钥留空时回退读环境变量 (Ctrl+U/Ctrl+A/Ctrl+X 支持)", .{ .fg = .dark_gray });
        }
        return;
    }

    var focused_rect: ?Rect = null;
    if (drawFormField(buf, inner, y, "名称", &state.provider_form_name, state.provider_form_field == 0)) |fr| {
        if (state.provider_form_field == 0) focused_rect = fr;
    }
    recordProviderFormRow(state, inner.x, y, 0);
    y += 2;
    if (drawFormField(buf, inner, y, "地址", &state.provider_form_url, state.provider_form_field == 1)) |fr| {
        if (state.provider_form_field == 1) focused_rect = fr;
    }
    recordProviderFormRow(state, inner.x, y, 1);
    y += 2;
    if (drawFormField(buf, inner, y, "密钥", &state.provider_form_key, state.provider_form_field == 2)) |fr| {
        if (state.provider_form_field == 2) focused_rect = fr;
    }
    recordProviderFormRow(state, inner.x, y, 2);
    y += 2;
    if (drawFormField(buf, inner, y, "环境变量", &state.provider_form_key_env, state.provider_form_field == 3)) |fr| {
        if (state.provider_form_field == 3) focused_rect = fr;
    }
    recordProviderFormRow(state, inner.x, y, 3);
    // 真实终端光标：定位到当前字段的插入点
    if (focused_rect) |fr| setFormCursor(state, fr);

    if (y + 2 < inner.y + inner.height) {
        buf.setString(inner.x, y + 2, "名称与地址必填；密钥留空时回退读环境变量 (Ctrl+U/Ctrl+A/Ctrl+X 支持)", .{ .fg = .dark_gray });
    }
}

/// 把当前表单字段的插入点写入真实终端光标坐标（在字段 Rect 内）
fn setFormCursor(state: *AppState, field_rect: Rect) void {
    if (state.providerFormActiveInput().cursorScreenPos(field_rect)) |p| {
        state.term_cursor_x = p[0];
        state.term_cursor_y = p[1];
        state.term_cursor_valid = true;
    }
}

/// 记录表单字段的屏幕位置（inner.x + 标签宽度 → 文本起点 x）
fn recordProviderFormRow(state: *AppState, inner_x: u16, y: u16, field: usize) void {
    if (state.provider_form_row_count >= state.provider_form_rows.len) return;
    const label = switch (field) {
        0 => "名称: ",
        1 => "地址: ",
        2 => "密钥: ",
        else => "环境变量: ",
    };
    const off = tui.render.stringWidth(label);
    state.provider_form_rows[state.provider_form_row_count] = .{
        .y = y,
        .x = inner_x +| @as(u16, @intCast(@min(off, 0xFFFF))),
        .field = field,
    };
    state.provider_form_row_count += 1;
}

/// 屏幕坐标 → 表单字段位置（字段下标 + 字节偏移）；y 不匹配任何字段返回 null
fn providerFormPointAt(state: *AppState, x: u16, y: u16) ?struct { field: usize, off: usize } {
    for (state.provider_form_rows[0..state.provider_form_row_count]) |row| {
        if (row.y != y) continue;
        const input = switch (row.field) {
            0 => &state.provider_form_name,
            1 => &state.provider_form_url,
            2 => &state.provider_form_key,
            else => &state.provider_form_key_env,
        };
        const text = input.value();
        return .{ .field = row.field, .off = offsetInRange(text, 0, text.len, x -| row.x) };
    }
    return null;
}

/// 只读字段：标签 + 值（无输入框，浅色展示）
fn drawFormStatic(buf: *Buffer, inner: Rect, y: u16, label: []const u8, value: []const u8) void {
    var lbuf: [24]u8 = undefined;
    const label_text = std.fmt.bufPrint(&lbuf, "{s}: ", .{label}) catch label;
    buf.setString(inner.x, y, label_text, .{ .fg = .dark_gray });

    const off = tui.render.stringWidth(label_text);
    const x = inner.x +| @as(u16, @intCast(@min(off, 0xFFFF)));
    if (x >= inner.x + inner.width) return;
    buf.setStringTruncated(x, y, value, inner.x + inner.width - x, .{ .fg = .dark_gray });
}

fn drawFormField(buf: *Buffer, inner: Rect, y: u16, label: []const u8, input: *TextInput(256), focused: bool) ?Rect {
    const label_style: Style = if (focused)
        .{ .fg = .cyan, .modifier = .{ .bold = true } }
    else
        .{ .fg = .dark_gray };

    var lbuf: [24]u8 = undefined;
    const label_text = std.fmt.bufPrint(&lbuf, "{s}: ", .{label}) catch label;
    buf.setString(inner.x, y, label_text, label_style);

    // 用显示宽度而非字节数计算偏移（中文标签宽度 ≠ 字节数）
    const off = tui.render.stringWidth(label_text);
    const x = inner.x +| @as(u16, @intCast(@min(off, 0xFFFF)));
    if (x >= inner.x + inner.width) return null;
    const field = Rect{
        .x = x,
        .y = y,
        .width = inner.x + inner.width - x,
        .height = 1,
    };
    input.render(field, buf);
    return field;
}

/// 计算输入框文本光标在屏幕上的坐标（供真实终端光标定位：IME 组合串与候选窗
/// 跟随真实光标）。光标在视口外或内容区不可用时返回 null。
/// 与 TextArea.render 的假光标绘制位置保持一致（含"折行边界在虚拟下一行行首"的情形）。
fn inputCursorScreenPos(input: *const textarea_mod.TextArea, content: Rect) ?[2]u16 {
    if (content.width == 0 or content.height == 0) return null;
    const rc = input.cursorRowCol(content.width);
    const offset = rc.row -| input.view_start;
    if (offset >= content.height) return null; // 光标不在视口内：不定位
    const y = content.y +| @as(u16, @intCast(@min(offset, 0xFFFF)));
    const col = @min(rc.col, content.width);
    const x = content.x +| @as(u16, @intCast(@min(col, 0xFFFF)));
    return .{ x, y };
}

fn drawInput(state: *AppState, area: Rect, buf: *Buffer) void {
    // 每帧重建（菜单/小窗口等无法计算时保持 invalid，避免残留旧坐标）
    state.term_cursor_valid = false;
    // 标题反映进行中状态（旋转动画 + 秒数）；边框在忙碌时换色便于余光可辨
    var title_buf: [48]u8 = undefined;
    const title = inputBoxTitle(state, &title_buf);
    // 标题反映进行中状态（旋转动画 + 秒数）；边框按状态换色便于余光可辨：
    // 生成中 = 青色；压缩中（手动或工具轮间隙）= 橙色强调色；空闲 = 品红
    const compacting_now = state.isCompacting() or state.compact_live_running.load(.acquire);
    const border_color: tui.style.Color = if (compacting_now)
        busy_accent
    else if (state.isStreaming())
        .cyan
    else
        .magenta;
    const blk = Block{
        .title = title,
        .borders = Borders.ALL,
        .border_style = .{ .fg = border_color },
        .title_style = .{ .fg = .white, .modifier = .{ .bold = true } },
        .border_symbols = BorderSymbols.rounded(),
    };
    blk.render(area, buf);

    const inner = blk.inner(area);
    if (inner.height == 0 or inner.width == 0) return;

    state.input_sel_row_count = 0;
    state.input_content_rows = 0;

    // 内容区：左缩进 1 列对齐状态栏；底部预留 1 空行 + 1 状态行
    if (inner.height > 2 and inner.width > 1) {
        const content = Rect{
            .x = inner.x + 1,
            .y = inner.y,
            .width = inner.width - 1,
            .height = inner.height - 2,
        };
        state.input_content_rows = content.height;
        // 记录文本光标屏幕坐标：主循环据此定位真实终端光标（IME 组合串/候选窗跟随）。
        // 仅普通模式：弹窗模式（重命名/表单）由各自的绘制函数设置光标，避免主输入框
        // 的位置覆盖弹窗内的光标（弹窗叠在输入框之上时坐标会错位）。
        if (state.mode == .normal) {
            if (inputCursorScreenPos(&state.input, content)) |p| {
                state.term_cursor_x = p[0];
                state.term_cursor_y = p[1];
                state.term_cursor_valid = true;
            }
        }
        // 选区交给 TextArea 渲染（光标叠加在选中字符上时使用灰底光标块）
        state.input.sel_range = if (state.sel_active and state.sel_area == .input)
            state.inputSelectionRange()
        else
            null;
        state.input.applyViewport(content.width, content.height);
        state.input.render(content, buf);

        // 构建输入框选择映射（与 render 的视口保持一致）
        const view_start = state.input.view_start;
        var row_index = view_start;
        var y = content.y;
        while (y < content.y + content.height and state.input_sel_row_count < state.input_sel_rows.len) : (row_index += 1) {
            const range = state.input.rowByteRange(content.width, row_index) orelse break;
            state.input_sel_rows[state.input_sel_row_count] = .{
                .y = y,
                .start = range[0],
                .end = range[1],
                .x = content.x,
            };
            state.input_sel_row_count += 1;
            y += 1;
        }

        // 输入框选区高亮由 TextArea.render 处理（见 sel_range）
    }

    // 状态栏：模型 · 提供商（淡灰色）
    drawInputStatus(state, .{
        .x = inner.x,
        .y = inner.y + inner.height - 1,
        .width = inner.width,
        .height = 1,
    }, buf);
}

fn drawInputStatus(state: *AppState, area: Rect, buf: *Buffer) void {
    if (area.height == 0 or area.width == 0) return;

    var x = area.x;
    const end_x = area.x +| area.width;

    const model = state.currentModel();
    var provider_name: []const u8 = "";
    if (state.currentProvider()) |p| provider_name = p.name;

    if (model.len > 0) {
        // 最左：上下文占用（已用/窗口 + 百分比，按压力着色）。
        // 取大：服务端最近一次真实回传 vs 当前估算（回合中为 worker 权威估算）——
        // 账本过期偏低时显示真实大小；估算胜出时加 ~ 前缀。
        const real_tokens = state.context_usage.input_tokens + state.context_usage.output_tokens;
        const est_tokens: u64 = @intCast(state.estimateRequestTokens());
        const est_wins = est_tokens > real_tokens;
        const used_tokens = if (est_wins) est_tokens else real_tokens;
        {
            const ctx = state.contextWindowCurrent();
            const pct = contextUsagePercent(used_tokens, ctx);
            var b0: [24]u8 = undefined;
            var b1: [24]u8 = undefined;
            var sb: [96]u8 = undefined;
            const size_text = std.fmt.bufPrint(&sb, " {s}{s}/{s} ", .{
                if (est_wins) "~" else "",
                formatCount(&b0, used_tokens),
                formatCount(&b1, ctx),
            }) catch "";
            if (size_text.len > 0) {
                x = drawStatusSegment(buf, x, end_x, area.y, size_text, .{ .fg = .dark_gray });
            }
            var pb: [16]u8 = undefined;
            const pct_text = std.fmt.bufPrint(&pb, "{d}%", .{pct}) catch "";
            if (pct_text.len > 0) {
                const pct_color: tui.style.Color = if (pct >= 80) .red else if (pct >= 50) .yellow else .green;
                x = drawStatusSegment(buf, x, end_x, area.y, pct_text, .{ .fg = pct_color });
            }
            x = drawStatusSegment(buf, x, end_x, area.y, " ·", .{ .fg = .dark_gray });
        }

        x = drawStatusSegment(buf, x, end_x, area.y, " ", .{ .fg = .dark_gray });
        x = drawStatusSegment(buf, x, end_x, area.y, model, .{ .fg = .cyan });
        if (provider_name.len > 0) {
            x = drawStatusSegment(buf, x, end_x, area.y, " · ", .{ .fg = .dark_gray });
            x = drawStatusSegment(buf, x, end_x, area.y, provider_name, .{ .fg = .dark_gray });
        }
        const think_now = state.currentThinkingEx().level;
        if (think_now.len > 0) {
            var tb: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&tb, " · think:{s}", .{think_now}) catch "";
            if (text.len > 0) {
                x = drawStatusSegment(buf, x, end_x, area.y, text, .{ .fg = .yellow });
            }
        }
        if (state.context_usage.input_tokens > 0) {
            // 有数据（服务端真实回传）：缓存命中 + 命中率。
            // cached=0（全 miss）同样显示完整段（"缓存 0/141.5k 0%"）：明确本次
            // 整段输入未命中，且避免与前一字段粘连（曾出现 "think:max0%"）。
            var cb0: [24]u8 = undefined;
            var cb1: [24]u8 = undefined;
            var sb: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&sb, " · 缓存 {s}/{s} ", .{
                formatCount(&cb0, state.context_usage.cached_tokens),
                formatCount(&cb1, state.context_usage.input_tokens),
            }) catch "";
            if (text.len > 0) {
                x = drawStatusSegment(buf, x, end_x, area.y, text, .{ .fg = .dark_gray });
            }
            // 命中率：高命中绿色、中等黄色、低命中红色（与上下文占用同风格）
            const hit = cacheHitPercent(state.context_usage.cached_tokens, state.context_usage.input_tokens);
            var hb: [16]u8 = undefined;
            const hit_text = std.fmt.bufPrint(&hb, "{d}%", .{hit}) catch "";
            if (hit_text.len > 0) {
                const hit_color: tui.style.Color = if (hit >= 80) .green else if (hit >= 50) .yellow else .red;
                x = drawStatusSegment(buf, x, end_x, area.y, hit_text, .{ .fg = hit_color });
            }
        } else {
            // 无数据（新会话/未发过消息）：命中率 0%（数据仅来自服务端真实回传）
            x = drawStatusSegment(buf, x, end_x, area.y, " · 缓存 0% ", .{ .fg = .dark_gray });
        }
    } else if (provider_name.len > 0) {
        var sb: [192]u8 = undefined;
        const text = std.fmt.bufPrint(&sb, " 未选择模型 · {s}", .{provider_name}) catch " 未选择模型";
        _ = drawStatusSegment(buf, x, end_x, area.y, text, .{ .fg = .dark_gray });
    } else {
        _ = drawStatusSegment(buf, x, end_x, area.y, " 未选择模型", .{ .fg = .dark_gray });
    }
}

fn drawStatusSegment(buf: *Buffer, x: u16, end_x: u16, y: u16, text: []const u8, style: Style) u16 {
    if (x >= end_x or text.len == 0) return x;
    buf.setStringTruncated(x, y, text, end_x - x, style);
    const w = tui.render.stringWidth(text);
    return x +| @as(u16, @intCast(@min(w, 0xFFFF)));
}

fn drawHelp(state: *AppState, area: Rect, buf: *Buffer) void {
    const y = area.y + area.height - 1;

    // 右端：操作提示（按模式；菜单打开时显示菜单自身的按键说明）
    var busy_buf: [96]u8 = undefined;
    const busy_hint: []const u8 = if (state.mode != .normal)
        ""
    else if (state.isCompacting())
        " [Ctrl+Q] 中断压缩 "
    else if (state.isStreaming())
        std.fmt.bufPrint(&busy_buf, " [Enter] 排队发送  [Ctrl+Q] 中断生成  [PgUp/PgDn] 滚动 ", .{}) catch " [Ctrl+Q] 中断生成 "
    else
        "";
    const help = if (busy_hint.len > 0) busy_hint else switch (state.mode) {
        .model_select => " [Ctrl+A] 添加  [Ctrl+E] 编辑  [Del] 删除  [Esc] 取消 ",
        .provider_models => " [↑↓] 选择模型  [Enter] 确认  [Ctrl+E] 编辑提供商  [Esc] 返回 ",
        .preset_select => " [↑↓] 选择预设  [Enter] 下一步  [Esc] 返回 ",
        .provider_confirm => " [←→] 切换选项  [Enter] 确认  [Esc] 取消 ",
        .compact_confirm => " [←→] 切换选项  [Enter] 确认  [Esc] 取消 ",
        .thinking_select => " [↑↓] 选择思考强度  [Enter] 确认  [Esc] 返回 ",
        .settings => " [↑↓] 选择  [←→/Enter] 调整  [Esc] 返回 ",
        .settings_reset_confirm => " [←→] 切换选项  [Enter] 确认  [Esc] 取消 ",
        .provider_add => " [Tab] 切换字段  [Enter] 下一项/保存  [Esc] 取消 ",
        .session_select => " [↑↓] 选择会话  [Enter] 加载/新建  [Ctrl+R] 重命名  [Del] 删除  [Esc] 取消 ",
        .session_rename => " [Enter] 保存  [Esc] 取消  [Ctrl+A] 全选  [Ctrl+X] 剪切  [Ctrl+C] 复制 ",
        .session_confirm => " [←→] 切换选项  [Enter] 确认  [Esc] 取消 ",
        .help_select => " [↑↓] 选择指令  [Enter] 执行  [Esc] 取消 ",
        else => " [Enter] 发送  [Ctrl+J] 换行  [PgUp/PgDn] 滚动  [Esc] 菜单 ",
    };
    const help_width = tui.render.stringWidth(help);
    const help_x = area.x + (area.width -| @as(u16, @intCast(help_width)));
    buf.setString(help_x, y, help, .{ .fg = .dark_gray });

    // 左端：当前会话工作目录（任何模式下都显示；左起 1 列缩进，与提示保持 2 列间隔；超长中部截断）
    const wd = state.effectiveWorkDir();
    if (wd.len == 0) return;
    const left_pad: usize = 1;
    const budget: usize = if (help_x > area.x + left_pad + 2)
        @as(usize, help_x - area.x - left_pad - 2)
    else
        0;
    var dir_buf: [1024]u8 = undefined;
    const shown = truncatePathMiddle(&dir_buf, wd, budget);
    if (shown.len > 0) buf.setString(area.x + @as(u16, @intCast(left_pad)), y, shown, .{ .fg = .dark_gray });
}

/// 路径中部截断：宽度足够时原样返回；超长时保留首尾、中间用 "…" 连接
/// （首尾各分一半宽度，尾部略多）。空间不足返回空串。
fn truncatePathMiddle(buf: []u8, path: []const u8, budget: usize) []const u8 {
    if (path.len == 0) return "";
    const full_w = tui.render.stringWidth(path);
    if (full_w <= budget) return path;
    const ell = "…";
    const ell_w = tui.render.stringWidth(ell);
    if (budget <= ell_w + 4) return ""; // 空间太小：省略显示
    const avail = budget - ell_w;
    const head_budget = avail / 2;
    const tail_budget = avail - head_budget;
    // 头部：从前往后累计显示宽度（按码点切分）
    var head_end: usize = 0;
    {
        var w: usize = 0;
        while (head_end < path.len) {
            var e = head_end + 1;
            while (e < path.len and (path[e] & 0xC0) == 0x80) e += 1; // 续字节
            const cw = tui.render.stringWidth(path[head_end..e]);
            if (w + cw > head_budget) break;
            w += cw;
            head_end = e;
        }
    }
    // 尾部：从后往前累计
    var tail_start: usize = path.len;
    {
        var w: usize = 0;
        while (tail_start > 0) {
            var s = tail_start - 1;
            while (s > 0 and (path[s] & 0xC0) == 0x80) s -= 1; // 回退到码点起点
            const cw = tui.render.stringWidth(path[s..tail_start]);
            if (w + cw > tail_budget) break;
            w += cw;
            tail_start = s;
        }
    }
    // 首尾需有实际内容且不重叠
    if (head_end == 0 or tail_start >= path.len or head_end >= tail_start) return "";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ path[0..head_end], ell, path[tail_start..] }) catch "";
}

test {
    // 让 `zig build test` 收集这些文件中的测试
    _ = @import("ai.zig");
    _ = @import("db.zig");
    _ = @import("markdown.zig");
    _ = @import("regex.zig");
    _ = @import("textarea.zig");
    _ = @import("tools.zig");
    _ = @import("html.zig");
    _ = @import("web.zig");
    _ = @import("context.zig");
    _ = @import("cli_args.zig");
    _ = @import("log.zig");
    _ = @import("display.zig");
    _ = @import("paths.zig");
}

test "历史消息会清洗非法 UTF-8（避免 JSON 退化为字节数组）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
    }

    const bad = [_]u8{ 'h', 'i', 0xB7, 'x' }; // 0xB7：GBK 常见字节，非法 UTF-8
    state.appendHistory("user", &bad);

    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);
    const content = state.history.items[0].content;
    try std.testing.expect(std.unicode.utf8ValidateSlice(content));
    try std.testing.expectEqualStrings("hi\u{FFFD}x", content);

    // 构建请求体时 content 必须是 JSON 字符串而非数字数组
    const body = try ai.buildRequestBody(std.testing.allocator, "m", state.history.items, &.{}, "", .{});
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":[") == null);
}

test "绘制非法 UTF-8 不崩溃（宽容输出）" {
    var buf = try tui.render.Buffer.init(std.testing.allocator, 8, 1);
    defer buf.deinit();
    const bad = [_]u8{ 'a', 0xFF, 'b', 0xC3, 0x28 };
    const written = buf.putString(0, 0, &bad, 8, .{});
    try std.testing.expect(written > 0);
}

test "输出上限：用户配置按模型钳制（表 max_out / no_max_tokens / 0=不发）" {
    var cfg = config_mod.Config{};
    defer cfg.deinit(std.testing.allocator);
    cfg.max_output_tokens = 50_000;
    // 表里有上限：取 min
    try std.testing.expectEqual(@as(u32, 50_000), resolveMaxOutputTokens(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    cfg.max_output_tokens = 500_000;
    try std.testing.expectEqual(@as(u32, 393216), resolveMaxOutputTokens(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    // 表里无数据：原样
    try std.testing.expectEqual(@as(u32, 500_000), resolveMaxOutputTokens(&cfg, "nope", "nope"));
    // 0 = 不发
    cfg.max_output_tokens = 0;
    try std.testing.expectEqual(@as(u32, 0), resolveMaxOutputTokens(&cfg, "opencode-go", "deepseek-v4.1-flash"));
}

test "设置页助手：压缩思考档 / 回传思考覆盖 / 剥离思考模式 + 提示追加" {
    var cfg = config_mod.Config{};
    defer cfg.deinit(std.testing.allocator);
    // 压缩思考档：缺省/ follow → ""（跟随会话）；显式值按模型钳制
    try std.testing.expectEqualStrings("", compactionEffortFor(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    cfg.setCompactionThinking(std.testing.allocator, "low");
    try std.testing.expectEqualStrings("low", compactionEffortFor(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    cfg.setCompactionThinking(std.testing.allocator, "follow");
    try std.testing.expectEqualStrings("", compactionEffortFor(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    // 回传思考：auto 跟随能力表 / off 强制关 / on 强制开（表里没有按常见字段）
    try std.testing.expectEqualStrings("reasoning_content", interleavedFieldFor(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    cfg.setInterleavedMode(std.testing.allocator, "off");
    try std.testing.expectEqualStrings("", interleavedFieldFor(&cfg, "opencode-go", "deepseek-v4.1-flash"));
    cfg.setInterleavedMode(std.testing.allocator, "on");
    try std.testing.expectEqualStrings("reasoning_content", interleavedFieldFor(&cfg, "nope", "nope"));
    // 剥离思考模式解析（2026-10-16 起缺省 = 总是；retry_only 显式表示仅失败重试时）
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode(""));
    try std.testing.expectEqual(StripThinkingMode.retry_only, parseStripThinkingMode("retry_only"));
    try std.testing.expectEqual(StripThinkingMode.never, parseStripThinkingMode("never"));
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode("always"));
    try std.testing.expectEqual(StripThinkingMode.always, parseStripThinkingMode("??"));
    // 提示追加在末尾（前缀不变 → 缓存保前缀）
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = appendRetryHint(arena.allocator(), "PAYLOAD", "HINT").?;
    try std.testing.expectEqualStrings("PAYLOAD\n\nHINT", p);
    try std.testing.expect(appendRetryHint(arena.allocator(), "PAYLOAD", "") == null);
}

test "思考档统一：sessionThinkingEffort（未设置 / 全局档钳制 / 未知放行）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);
    // 未设置 → 空（不发送）
    try std.testing.expectEqualStrings("", sessionThinkingEffort(&state, "opencode-go", "deepseek-v4.1-flash"));
    // 全局 max（模型支持）→ max
    state.config.setThinking(std.testing.allocator, "max");
    try std.testing.expectEqualStrings("max", sessionThinkingEffort(&state, "opencode-go", "deepseek-v4.1-flash"));
    // 未知模型 → 原样放行（不钳制）
    try std.testing.expectEqualStrings("max", sessionThinkingEffort(&state, "nope", "nope"));
}

test "摘要过短判定：大范围压缩 114 字符 → 垃圾；小范围不设下限" {
    try std.testing.expect(summaryTooShort(1903, 114));
    try std.testing.expect(!summaryTooShort(1903, 3000));
    try std.testing.expect(!summaryTooShort(20, 50));
}

test "回合进行中：显示优先用 worker 估算（中途压缩后立即变小）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);
    const base = state.estimateRequestTokens();
    state.worker_est = 12345;
    try std.testing.expectEqual(@as(usize, 12345), state.estimateRequestTokens());
    state.worker_est = null;
    try std.testing.expectEqual(base, state.estimateRequestTokens());
}

test "rebuildHistoryFromDb 清空用量锚点（压缩后不再挂压缩前的旧账本）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    const db_path = "skynet_test_rebuild_anchor.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_rebuild_anchor.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_rebuild_anchor.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;
    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_rebuild_anchor.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_rebuild_anchor.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    _ = state.persistMessage(.{ .role = "user", .content = "历史上的第一条" });
    state.appendHistory("user", "历史上的第一条");

    // 模拟“会话加载后播种”：真实用量 600k 的锚点 + 显示账本
    state.usage_anchor_len = state.history.items.len;
    state.usage_anchor_tokens = 600_000;
    state.usage_anchor_key = 0;
    state.context_usage = .{ .input_tokens = 600_000, .output_tokens = 1_000 };
    try std.testing.expect(state.estimateRequestTokens() >= 600_000);

    // 压缩收尾顺序：清真实账本 + 重建历史 → 锚点必须失效，估算回落到当前口径
    state.last_usage = .{};
    state.context_usage = .{};
    state.rebuildHistoryFromDb();
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expectEqual(@as(u64, 0), state.usage_anchor_tokens);
    try std.testing.expect(state.estimateRequestTokens() < 600_000);
}

test "finalizeCompaction：压缩成功后清账+重建（构造完成态 plan，不走网络）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    const db_path = "skynet_test_finalize_clear.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_clear.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_clear.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;
    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_clear.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_clear.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
        state.input.deinit();
        state.dialog_input.deinit();
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:1/v1",
        .preset = "openai",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    _ = state.persistMessage(.{ .role = "user", .content = "第一条" });
    state.appendHistory("user", "第一条");
    // 关键：库里带着“压缩前那一轮”的真实 usage（重建末尾的 seedUsageFromDb
    // 会读它——这正是线上“压完显示不刷新”的复活源）
    _ = state.persistMessage(.{
        .role = "assistant",
        .content = "回复",
        .input_tokens = 600_000,
        .cached_tokens = 599_000,
        .output_tokens = 1_000,
    });
    state.appendHistory("assistant", "回复");

    // 模拟回合后的真实账本 + 锚点（压缩前状态）
    state.last_usage = .{ .input_tokens = 600_000, .output_tokens = 1_000 };
    state.context_usage = state.last_usage;
    state.usage_anchor_len = state.history.items.len;
    state.usage_anchor_tokens = 600_000;
    state.usage_anchor_key = 0;
    try std.testing.expect(state.estimateRequestTokens() >= 600_000);

    // 构造“成功完成”的异步 plan（不发起网络）并置完成态
    const provider = &state.config.providers.items[0];
    const plan = try state.buildCompactionPlan(provider, "mock-model", 20_000);
    plan.compacted = true;
    plan.summarized = 1;
    plan.summary_len = 100;
    plan.tokens_before = 600_000;
    state.compact_plan = plan;
    state.compact_status.store(2, .release);

    // 走真实泵路径（主循环每帧调用的那个）
    state.pumpCompaction();

    try std.testing.expectEqual(@as(u8, 0), state.compact_status.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), state.context_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), state.last_usage.input_tokens);
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expect(state.estimateRequestTokens() < 600_000);
}

/// mock 服务器端口探测（测试跳过判定用）：标记文件可能陈旧（脚本被硬杀时 finally 不执行），
/// 直接 TCP 连接最可靠——连不上就跳过，避免测试在死服务器上跑出崩溃/泄漏。
fn mockServerAlive(io: Io, port: u16) bool {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return false;
    const stream = addr.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

test "集成：HTTP 400 错误路径（需本地 mock 服务器 127.0.0.1:18124）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    // mock 脚本会在启动时写标记文件；没有标记就不连接（避免无谓的报错噪声）
    std.Io.Dir.cwd().access(io, "test/mock_18124.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18124)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "mock400", .endpoint = "http://127.0.0.1:18124/v1" });
    state.config.setCurrentProvider(std.testing.allocator, "mock400");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    state.askAI("触发 400");

    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 800) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }

    var saw_server_error = false;
    var saw_detail = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "ServerError") != null) saw_server_error = true;
        if (std.mem.indexOf(u8, m.content, "mock 400") != null) saw_detail = true;
    }
    if (!saw_server_error) return error.SkipZigTest;
    try std.testing.expect(saw_detail);
}

test "集成：响应流被截断（需 mock 18126，中途断开无 [DONE]/finish_reason）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    // mock 脚本会在启动时写标记文件；没有标记就不连接（避免无谓的报错噪声）
    std.Io.Dir.cwd().access(io, "test/mock_18126.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18126)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "mock126", .endpoint = "http://127.0.0.1:18126/v1" });
    state.config.setCurrentProvider(std.testing.allocator, "mock126");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 加速退避（真实值 2s/4s）：本测试验证"重试预算耗尽后报错"的路径
    const saved_delay = stream_retry_base_delay_ms;
    stream_retry_base_delay_ms = 20;
    defer stream_retry_base_delay_ms = saved_delay;

    state.askAI("触发截断");

    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 2000) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    // 关键断言：必须显式报"连接中断/截断"，而不是静默地当成正常结束
    var saw_truncated = false;
    var saw_checklist = false;
    var saw_failed = false;
    var retry_notes: usize = 0;
    var saw_retry_2 = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "响应流未正常结束") != null) saw_truncated = true;
        if (std.mem.indexOf(u8, m.content, "请检查: 1)") != null) saw_checklist = true;
        if (std.mem.indexOf(u8, m.content, "AI 请求失败") != null) saw_failed = true;
        if (std.mem.indexOf(u8, m.content, "↻ 连接中断") != null) retry_notes += 1;
        if (std.mem.indexOf(u8, m.content, "重试（第 2/3 次）") != null) saw_retry_2 = true;
    }
    try std.testing.expect(saw_truncated);
    try std.testing.expect(!saw_failed); // 截断使用友好文案，不走通用失败格式
    try std.testing.expect(!saw_checklist); // 截断属瞬时问题，不显示配置检查清单
    // 重试预算：共重试 3 次（提示三条），第三条为最后一次
    try std.testing.expectEqual(@as(usize, 3), retry_notes);
    try std.testing.expect(saw_retry_2);
}

test "工具块：内容构建与底色渲染" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // shell 块：标题 + 输出
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"echo hi\"}", .shell));
    try std.testing.expect(state.appendToolBlockBody(.shell, "hi\nthere", false));
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expectEqualStrings("$ echo hi\nhi\nthere", state.messages.items[0].content);
    try std.testing.expectEqual(@as(usize, 3), messageRowCount(state.messages.items[0], 80));

    // diff 块：上下文/删除/新增 三种底色
    try std.testing.expect(state.beginToolBlock("edit", "{\"path\":\"a.txt\"}", .diff));
    try std.testing.expect(state.appendToolBlockBody(.diff, "    1   ctx\n    2 - old\n    2 + new", false));
    const content = state.messages.items[1].content;
    try std.testing.expectEqual(@as(usize, 4), messageRowCount(state.messages.items[1], 80));

    var buf = try tui.render.Buffer.init(std.testing.allocator, 24, 3);
    defer buf.deinit();
    const area = Rect{ .x = 0, .y = 0, .width = 24, .height = 3 };
    drawToolBlockRow(&state, &buf, area, 1, content, "    1   ctx", 1, .diff, false, 0);
    drawToolBlockRow(&state, &buf, area, 1, content, "    2 - old", 2, .diff, false, 1);
    drawToolBlockRow(&state, &buf, area, 1, content, "    2 + new", 3, .diff, false, 2);

    const block_bg = tui.style.Color{ .rgb = .{ .r = 20, .g = 20, .b = 20 } };
    const removed_bg = tui.style.Color{ .rgb = .{ .r = 70, .g = 20, .b = 30 } };
    const added_bg = tui.style.Color{ .rgb = .{ .r = 20, .g = 60, .b = 30 } };
    try std.testing.expect(buf.get(0, 0).?.bg.eql(block_bg));
    try std.testing.expect(buf.get(0, 1).?.bg.eql(removed_bg));
    try std.testing.expect(buf.get(0, 2).?.bg.eql(added_bg));
    // 整行铺满底色
    try std.testing.expect(buf.get(23, 1).?.bg.eql(removed_bg));

    // 错误块：标题行标红
    const red = tui.style.Color.red;
    drawToolBlockRow(&state, &buf, area, 1, content, "← Edit a.txt", 0, .diff, true, 0);
    try std.testing.expect(buf.get(0, 0).?.fg.eql(red));
}

test "diff 行分类：内容以 '- ' 开头不误判（markdown 列表场景）" {
    // 上下文行内容以 "- " 开头 → 仍为 context（旧实现按子串搜 " - " 会误判为删除）
    try std.testing.expectEqual(DiffLineKind.context, diffLineKind("   73   - 工具没有确认环节"));
    try std.testing.expectEqual(DiffLineKind.context, diffLineKind("   74   - 提供商预设基本未经实测"));
    // 删除行内容以 "- " 开头 → removed
    try std.testing.expectEqual(DiffLineKind.removed, diffLineKind("   75 - - prompt 缓存亲和、工具输出折叠"));
    // 新增行内容以 "- " 开头 → added（旧实现先命中内容里的 " - "，误判为 removed）
    try std.testing.expectEqual(DiffLineKind.added, diffLineKind("   75 + - prompt 缓存亲和、工具输出折叠"));
    // 内容中部出现 " - " 同样不受影响
    try std.testing.expectEqual(DiffLineKind.context, diffLineKind("   76   说明 - 细节"));
    try std.testing.expectEqual(DiffLineKind.added, diffLineKind("   76 + 说明 - 细节"));
    // 常规三态
    try std.testing.expectEqual(DiffLineKind.context, diffLineKind("    1   ctx"));
    try std.testing.expectEqual(DiffLineKind.removed, diffLineKind("    2 - old"));
    try std.testing.expectEqual(DiffLineKind.added, diffLineKind("    2 + new"));
    // 行号超过 5 位（{d:>5} 不再补空格）
    try std.testing.expectEqual(DiffLineKind.removed, diffLineKind("100000 - x"));
    // elide 行
    try std.testing.expectEqual(DiffLineKind.elide, diffLineKind("     …"));
}

test "diff 渲染：列表项上下文不染色、带 - 的新增行仍绿" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }
    try std.testing.expect(state.beginToolBlock("edit", "{\"path\":\"README.md\"}", .diff));
    try std.testing.expect(state.appendToolBlockBody(.diff, "   73   - 工具没有确认环节\n   75 - - 旧行\n   75 + - 新行", false));
    const content = state.messages.items[0].content;

    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 3);
    defer buf.deinit();
    const area = Rect{ .x = 0, .y = 0, .width = 40, .height = 3 };
    drawToolBlockRow(&state, &buf, area, 0, content, "   73   - 工具没有确认环节", 1, .diff, false, 0);
    drawToolBlockRow(&state, &buf, area, 0, content, "   75 - - 旧行", 2, .diff, false, 1);
    drawToolBlockRow(&state, &buf, area, 0, content, "   75 + - 新行", 3, .diff, false, 2);

    const block_bg = tui.style.Color{ .rgb = .{ .r = 20, .g = 20, .b = 20 } };
    const removed_bg = tui.style.Color{ .rgb = .{ .r = 70, .g = 20, .b = 30 } };
    const added_bg = tui.style.Color{ .rgb = .{ .r = 20, .g = 60, .b = 30 } };
    try std.testing.expect(buf.get(0, 0).?.bg.eql(block_bg)); // 列表项上下文：默认底色
    try std.testing.expect(buf.get(0, 1).?.bg.eql(removed_bg));
    try std.testing.expect(buf.get(0, 2).?.bg.eql(added_bg));
}

test "工具块：shell 标题自动折行渲染（含上限）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 20;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // "$ " + 40 字符 = 42 → 宽 20 → 3 行
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"0123456789012345678901234567890123456789\"}", .shell));
    try std.testing.expectEqual(@as(usize, 3), messageRowCount(state.messages.items[0], 20));

    var buf = try tui.render.Buffer.init(std.testing.allocator, 20, 4);
    defer buf.deinit();
    drawMessages(&state, Rect{ .x = 0, .y = 0, .width = 20, .height = 4 }, &buf);

    // 首行以 $ 开头，续行保持标题样式（青色）
    try std.testing.expectEqual(@as(u21, '$'), buf.get(0, 0).?.char);
    const cyan = tui.style.Color.light_cyan;
    try std.testing.expect(buf.get(0, 1).?.fg.eql(cyan));
    try std.testing.expect(buf.get(0, 2).?.fg.eql(cyan));

    // 超长标题：折行数封顶，最后一行以 … 收尾
    const long_cmd: [200]u8 = @splat('x');
    var args_buf: [256]u8 = undefined;
    const args = std.fmt.bufPrint(&args_buf, "{{\"command\":\"{s}\"}}", .{long_cmd}) catch unreachable;
    try std.testing.expect(state.beginToolBlock("bash", args, .shell));
    try std.testing.expectEqual(@as(usize, shell_header_max_rows), messageRowCount(state.messages.items[1], 20));
}

test "工具调用行格式（单行摘要）" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "→ Read src/main.zig [limit=30, offset=2012]",
        formatToolCallLine(a, "read", "{\"path\":\"src/main.zig\",\"offset\":2012,\"limit\":30}"),
    );
    try std.testing.expectEqualStrings(
        "→ Read src/main.zig",
        formatToolCallLine(a, "read", "{\"path\":\"src/main.zig\"}"),
    );
    try std.testing.expectEqualStrings(
        "→ Grep \"fn main\" [glob=*.zig, ignore_case, literal]",
        formatToolCallLine(a, "grep", "{\"pattern\":\"fn main\",\"glob\":\"*.zig\",\"ignore_case\":true,\"literal\":true}"),
    );
    try std.testing.expectEqualStrings(
        "→ Grep \"TODO\" [path=src]",
        formatToolCallLine(a, "grep", "{\"pattern\":\"TODO\",\"path\":\"src\"}"),
    );
    try std.testing.expectEqualStrings(
        "→ Glob **/*.zig [path=src]",
        formatToolCallLine(a, "find", "{\"pattern\":\"**/*.zig\",\"path\":\"src\"}"),
    );
    try std.testing.expectEqualStrings(
        "→ List .",
        formatToolCallLine(a, "ls", "{\"path\":\".\"}"),
    );
    try std.testing.expectEqualStrings(
        "→ List src",
        formatToolCallLine(a, "ls", "{\"path\":\"src\"}"),
    );
    try std.testing.expectEqualStrings(
        "→ Write a.txt (5B)",
        formatToolCallLine(a, "write", "{\"path\":\"a.txt\",\"content\":\"hello\"}"),
    );
    // 大小统计：1234 字节 → 1.2KB
    const big: [1234]u8 = @splat('x');
    var args_buf: [1400]u8 = undefined;
    const big_args = std.fmt.bufPrint(&args_buf, "{{\"path\":\"a.txt\",\"content\":\"{s}\"}}", .{big}) catch unreachable;
    try std.testing.expectEqualStrings(
        "→ Write a.txt (1.2KB)",
        formatToolCallLine(a, "write", big_args),
    );
}

test "加载历史：工具交互恢复与提示词政策（前置当前值）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    const rows = [_]db_mod.MessageRow{
        .{ .id = 2, .role = "user", .content = "列出文件" },
        .{ .id = 3, .role = "assistant", .content = "", .tool_calls = "[{\"id\":\"call_1\",\"name\":\"ls\",\"arguments\":\"{\\\"path\\\":\\\".\\\"}\"}]" },
        .{ .id = 4, .role = "tool", .content = "src/\n", .tool_call_id = "call_1", .tool_name = "ls", .is_error = 0 },
        .{ .id = 5, .role = "assistant", .content = "目录里有 src/", .reasoning = "先看看", .reasoning_ms = 800 },
        // shell 工具块（正文即原始输出）
        .{ .id = 6, .role = "assistant", .content = "", .tool_calls = "[{\"id\":\"call_2\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}]" },
        .{ .id = 7, .role = "tool", .content = "hi\n", .tool_call_id = "call_2", .tool_name = "bash", .is_error = 0 },
        // edit 工具块（正文来自落库的 diff）
        .{ .id = 8, .role = "assistant", .content = "", .tool_calls = "[{\"id\":\"call_3\",\"name\":\"edit\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}]" },
        .{ .id = 9, .role = "tool", .content = "Successfully replaced 1 block(s) in a.txt.", .tool_call_id = "call_3", .tool_name = "edit", .tool_display = "    1 - old\n    1 + new", .is_error = 0 },
    };
    state.applyLoadedMessages(&rows, true);

    // 历史：前缀为当前提示词（库里不再有 system 行）；工具字段恢复
    try std.testing.expectEqual(@as(usize, 9), state.history.items.len);
    try std.testing.expectEqualStrings(system_prompt, state.history.items[0].content);
    try std.testing.expect(state.history.items[2].tool_calls != null);
    try std.testing.expectEqualStrings("ls", state.history.items[2].tool_calls.?[0].name);
    try std.testing.expectEqualStrings("call_1", state.history.items[3].tool_call_id.?);

    // 界面：⚙/↳ 提示行 + 最终回答
    var joined = std.ArrayListUnmanaged(u8).empty;
    defer joined.deinit(std.testing.allocator);
    for (state.messages.items) |m| {
        try joined.appendSlice(std.testing.allocator, m.content);
        try joined.append(std.testing.allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "→ List . (5B)") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "↳ 完成") == null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "目录里有 src/") != null);

    // 工具块重建：bash → shell 块（标题 + 输出），edit → diff 块（- / + 行）
    var shell: ?Message = null;
    var diff: ?Message = null;
    for (state.messages.items) |m| {
        if (m.tool_block == .shell) shell = m;
        if (m.tool_block == .diff) diff = m;
    }
    try std.testing.expect(shell != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.?.content, "$ echo hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell.?.content, "hi") != null);
    try std.testing.expect(diff != null);
    try std.testing.expect(std.mem.indexOf(u8, diff.?.content, "← Edit a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff.?.content, "    1 - old") != null);
    try std.testing.expect(std.mem.indexOf(u8, diff.?.content, "    1 + new") != null);
    try std.testing.expectEqual(@as(usize, 3), messageRowCount(diff.?, 80));
}

test "工具调用 JSON 往返" {
    const calls = [_]ai.ToolCall{
        .{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a b.txt\"}" },
        .{ .id = "call_2", .name = "ls", .arguments = "{}" },
    };
    const json = try toolCallsToJson(std.testing.allocator, &calls);
    defer std.testing.allocator.free(json);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const back = parseToolCalls(arena_state.allocator(), json).?;
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expectEqualStrings("call_1", back[0].id);
    try std.testing.expectEqualStrings("read", back[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a b.txt\"}", back[0].arguments);
    try std.testing.expectEqualStrings("call_2", back[1].id);
}

test "集成：工具调用循环（需本地 mock 服务器 127.0.0.1:18123）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    // mock 脚本会在启动时写标记文件；没有标记就不连接（避免无谓的报错噪声）
    std.Io.Dir.cwd().access(io, "test/mock_18123.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18123)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    // 真实落库验证：用临时数据库跑完整回合
    const db_path = "skynet_test_integration.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_integration.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_integration.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;

    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_integration.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_integration.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
    }

    // preset=openai：验证缓存参数（prompt_cache_key）、会话亲和头与流式 usage 确实发出
    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18123/v1",
        .preset = "openai",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    state.askAI("列一下目录");

    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 1500) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    // 没有本地 mock 服务器时（连接失败）跳过，其余失败照常报错
    var connection_failure = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "NetworkError") != null or
            std.mem.indexOf(u8, m.content, "Unexpected") != null) connection_failure = true;
    }
    if (connection_failure) return error.SkipZigTest;
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    var display = std.ArrayListUnmanaged(u8).empty;
    defer display.deinit(std.testing.allocator);
    for (state.messages.items) |m| {
        try display.appendSlice(std.testing.allocator, m.content);
        try display.append(std.testing.allocator, '\n');
    }
    try std.testing.expect(std.mem.indexOf(u8, display.items, "→ List") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "→ List . (") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "目录里有文件") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "MOCK_ERROR") == null);

    // usage：mock 每轮返回 prompt 100 / cached 80；显示保留最后一轮真实值
    // （89edfa6：不再用回合累计值覆盖——多轮求和会虚高）
    try std.testing.expectEqual(@as(u64, 100), state.last_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 80), state.last_usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 100), state.context_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 80), state.context_usage.cached_tokens);

    // shell 工具块：标题 + 输出在同一块消息内
    var shell_block: ?Message = null;
    for (state.messages.items) |m| {
        if (m.tool_block == .shell) shell_block = m;
    }
    try std.testing.expect(shell_block != null);
    try std.testing.expect(std.mem.indexOf(u8, shell_block.?.content, "$ Write-Output mock-out") != null);
    try std.testing.expect(std.mem.indexOf(u8, shell_block.?.content, "mock-out") != null);
    try std.testing.expectEqual(@as(usize, 2), messageRowCount(shell_block.?, 80));

    // 每个工具轮次 + 最终回复的思考都要显示（live），且请求结束后全部自动折叠
    var live_r1 = false;
    var live_r2 = false;
    var live_final = false;
    for (state.messages.items) |m| {
        if (m.reasoning) |r| {
            try std.testing.expect(!m.reasoning_expanded); // auto：思考结束后折叠
            if (std.mem.indexOf(u8, r, "让我先想想") != null) live_r1 = true;
            if (std.mem.indexOf(u8, r, "再看命令输出") != null) live_r2 = true;
            if (std.mem.indexOf(u8, r, "信息齐了") != null) live_final = true;
        }
    }
    try std.testing.expect(live_r1);
    try std.testing.expect(live_r2);
    try std.testing.expect(live_final);

    var saw_tool_msg = false;
    var saw_tool_calls = false;
    for (state.history.items) |m| {
        if (std.mem.eql(u8, m.role, "tool")) saw_tool_msg = true;
        if (m.tool_calls != null) saw_tool_calls = true;
    }
    try std.testing.expect(saw_tool_msg);
    try std.testing.expect(saw_tool_calls);

    // 落库验证：工具调用与工具结果都已持久化；每轮思考也要落库（重启可见）
    if (state.db) |*db| {
        const persisted = db.loadMessages(state.session_id) catch &.{};
        var db_calls = false;
        var db_tool = false;
        var db_r1 = false;
        var db_r2 = false;
        var db_final = false;
        for (persisted) |m| {
            if (std.mem.eql(u8, m.role, "assistant") and m.tool_calls.len > 0) {
                db_calls = true;
                if (std.mem.indexOf(u8, m.reasoning, "让我先想想") != null) db_r1 = true;
                if (std.mem.indexOf(u8, m.reasoning, "再看命令输出") != null) db_r2 = true;
            }
            if (std.mem.eql(u8, m.role, "tool") and m.tool_call_id.len > 0) db_tool = true;
            if (std.mem.eql(u8, m.role, "assistant") and m.tool_calls.len == 0 and
                std.mem.indexOf(u8, m.reasoning, "信息齐了") != null) db_final = true;
        }
        try std.testing.expect(db_calls);
        try std.testing.expect(db_tool);
        try std.testing.expect(db_r1);
        try std.testing.expect(db_r2);
        try std.testing.expect(db_final);
    }
}

test "生成中回车排队：入队+显示+清空输入；指令与空输入保持忽略" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.input.deinit();
        state.dialog_input.deinit();
    }

    // 模拟流式进行中
    state.setStreamStatus(.running);

    // 回车：消息入队 + 立即上屏 + 输入框清空
    // （last_key_ms 置 0：模拟人类按键间隔，避免被"粘贴换行"启发式误判）
    state.input.insertBytes("生成中插一句");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqualStrings("生成中插一句", state.pending_sends.items[0].text);
    try std.testing.expectEqual(PendingKind.user, state.pending_sends.items[0].kind);
    try std.testing.expectEqual(@as(usize, 0), state.input.value().len);
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expect(state.messages.items[0].user);
    try std.testing.expectEqualStrings("生成中插一句", state.messages.items[0].content);

    // 指令：生成中默认拦截（不排队、不清空输入）；/help 与 /cwd 已加入白名单，
    // 这里用仍被拦截的 /sessions 验证保险语义
    state.input.insertBytes("/sessions");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqualStrings("/sessions", state.input.value());

    // 空输入：无动作
    state.input.clear();
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);

    // 连续提交：FIFO 排队
    state.input.insertBytes("第二条");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 2), state.pending_sends.items.len);
    try std.testing.expectEqualStrings("生成中插一句", state.pending_sends.items[0].text);
    try std.testing.expectEqual(PendingKind.user, state.pending_sends.items[0].kind);
    try std.testing.expectEqualStrings("第二条", state.pending_sends.items[1].text);
}

test "上下文上限拦截：自动压缩关闭 + 估算≥90% 时拒发（提示只上屏，不入库不进历史）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        state.input.deinit();
        state.dialog_input.deinit();
        state.config.deinit(std.testing.allocator);
    }

    // 小窗口 + 大历史：估算 ≥ 90%（自动压缩关闭）
    state.context_window_override = 10_000;
    state.config.auto_compact = false;
    const big = try std.testing.allocator.alloc(u8, 60_000);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    state.appendHistory("user", big);
    try std.testing.expect(state.contextLimitSendBlocked());

    // 发送被拦：不清空输入、不排队、出提示（显示层）
    state.input.insertBytes("hi");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("hi", state.input.value());
    try std.testing.expectEqual(@as(usize, 0), state.pending_sends.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[0].content, "上下文已达上限") != null);
    // 提示不进请求历史（历史里只有那条大消息）
    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);

    // 重复尝试：不重复刷屏（标志位去重）
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expect(state.limit_notice_active);

    // 封锁解除（估算回落）→ 每帧刷新复位标志 → 再次封锁会重新提示一条
    state.context_window_override = 10_000_000;
    state.refreshLimitNoticeFlag();
    try std.testing.expect(!state.limit_notice_active);
    state.context_window_override = 10_000;
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 2), state.messages.items.len);

    // 自动压缩打开 → 放行；估算回落 → 放行
    state.config.auto_compact = true;
    try std.testing.expect(!state.contextLimitSendBlocked());
    state.config.auto_compact = false;
    state.context_window_override = 10_000_000;
    try std.testing.expect(!state.contextLimitSendBlocked());
}

test "flush 拦截：自动压缩关闭 + 估算≥90% 时排队消息不发出（留队+提示）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.running = true;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        state.input.deinit();
        state.dialog_input.deinit();
        state.config.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:1/v1", // 不应被触达（拦截发生在请求之前）
        .preset = "openai",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 小窗口 + 大历史 + 自动压缩关闭 → 拦截
    state.context_window_override = 10_000;
    state.config.auto_compact = false;
    const big = try std.testing.allocator.alloc(u8, 60_000);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    state.appendHistory("user", big);

    state.queuePendingSend("排队消息");
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);

    state.flushPendingSends();
    // 消息未被发出：留在队列（原顺序）、未启动回合、出提示
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqualStrings("排队消息", state.pending_sends.items[0].text);
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());
    try std.testing.expect(state.messages.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[state.messages.items.len - 1].content, "上下文已达上限") != null);
}

test "排队消息：FIFO 取用/清空；flush 在无提供商或生成中时不取走" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    state.queuePendingSend("第一条");
    state.queuePendingSend("第二条");
    try std.testing.expectEqual(@as(usize, 2), state.pending_sends.items.len);

    // flush：未配置提供商 → 保留队列、不取走
    state.flushPendingSends();
    try std.testing.expectEqual(@as(usize, 2), state.pending_sends.items.len);

    // flush：生成中 → 保留队列
    state.setStreamStatus(.running);
    state.flushPendingSends();
    try std.testing.expectEqual(@as(usize, 2), state.pending_sends.items.len);
    state.setStreamStatus(.idle);

    // FIFO 取用
    const first = state.takeFirstPendingSend().?;
    defer std.testing.allocator.free(first.text);
    try std.testing.expectEqualStrings("第一条", first.text);
    const second = state.takeFirstPendingSend().?;
    defer std.testing.allocator.free(second.text);
    try std.testing.expectEqualStrings("第二条", second.text);
    try std.testing.expect(state.takeFirstPendingSend() == null);

    // clear 释放全部
    state.queuePendingSend("第三条");
    state.clearPendingSends();
    try std.testing.expectEqual(@as(usize, 0), state.pending_sends.items.len);
}

test "排队消息：生成中提交，在工具轮次间注入（需本地 mock 18123）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18123.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18123)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    const db_path = "skynet_test_pending_send.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_pending_send.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_pending_send.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;

    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_pending_send.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_pending_send.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18123/v1",
        .preset = "openai",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    const queued_text = "顺便说一句：多留意缓存";
    state.askAI("列一下目录");

    // 泵到首个工具块出现（第一轮工具已执行），此时提交排队消息
    var saw_block = false;
    var conn_fail = false;
    var guard: usize = 0;
    while (guard < 2000 and !saw_block and !conn_fail) : (guard += 1) {
        state.pumpStream();
        for (state.messages.items) |m| {
            if (m.tool_block != null) saw_block = true;
            if (std.mem.indexOf(u8, m.content, "NetworkError") != null or
                std.mem.indexOf(u8, m.content, "Unexpected") != null) conn_fail = true;
        }
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    if (conn_fail) return error.SkipZigTest;
    try std.testing.expect(saw_block);

    state.queuePendingSend(queued_text);
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);

    // 泵到底
    guard = 0;
    while (state.streamStatus() != .idle and guard < 2000) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());
    // 队列已被 worker 在轮次边界取走
    try std.testing.expectEqual(@as(usize, 0), state.pending_sends.items.len);

    // 历史：恰好一次，且位于首个 assistant 与最后 assistant 之间（轮次间注入，而非轮尾追加）
    var q_idx: ?usize = null;
    var first_a: ?usize = null;
    var last_a: ?usize = null;
    var q_count: usize = 0;
    for (state.history.items, 0..) |m, i| {
        if (std.mem.eql(u8, m.role, "assistant")) {
            if (first_a == null) first_a = i;
            last_a = i;
        }
        if (std.mem.eql(u8, m.content, queued_text)) {
            q_count += 1;
            q_idx = i;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), q_count);
    try std.testing.expect(first_a != null and last_a != null);
    try std.testing.expect(first_a.? < q_idx.?);
    try std.testing.expect(q_idx.? < last_a.?);

    // 显示：恰好一次（提交时上屏，注入时不重复）
    var display_count: usize = 0;
    for (state.messages.items) |m| {
        if (std.mem.eql(u8, m.content, queued_text)) display_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), display_count);

    // 落库：恰好一次（worker 实时落库）
    if (state.db) |*db| {
        const rows = db.loadMessages(state.session_id) catch &.{};
        var db_count: usize = 0;
        for (rows) |r| {
            if (std.mem.eql(u8, r.role, "user") and std.mem.eql(u8, r.content, queued_text)) db_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), db_count);
    }
}

test "排队消息：无活动生成时 flush 作为新回合发出（需本地 mock 18123）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18123.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18123)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    const db_path = "skynet_test_pending_flush.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_pending_flush.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_pending_flush.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;

    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_pending_flush.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_pending_flush.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18123/v1",
        .preset = "openai",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    const queued_text = "排队后自动发送";
    state.queuePendingSend(queued_text);
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);

    // 轮尾 flush：取走最早一条并立即发起新回合
    state.flushPendingSends();
    try std.testing.expectEqual(StreamStatus.running, state.streamStatus());
    try std.testing.expectEqual(@as(usize, 0), state.pending_sends.items.len);

    // 泵到底
    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 2000) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    var conn_fail = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "NetworkError") != null or
            std.mem.indexOf(u8, m.content, "Unexpected") != null) conn_fail = true;
    }
    if (conn_fail) return error.SkipZigTest;
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    // 历史：作为本回合的 user 消息恰好一次，位于首个 assistant 之前
    var q_count: usize = 0;
    var q_idx: ?usize = null;
    var first_a: ?usize = null;
    for (state.history.items, 0..) |m, i| {
        if (std.mem.eql(u8, m.role, "assistant") and first_a == null) first_a = i;
        if (std.mem.eql(u8, m.content, queued_text)) {
            q_count += 1;
            q_idx = i;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), q_count);
    try std.testing.expect(first_a != null);
    try std.testing.expect(q_idx.? < first_a.?);

    // 显示恰好一次（排队时上屏，flush 不再重复上屏）
    var display_count: usize = 0;
    for (state.messages.items) |m| {
        if (std.mem.eql(u8, m.content, queued_text)) display_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), display_count);
}

test "断连重试：错误分类与退避计算" {
    try std.testing.expect(streamErrorRetryable(error.NetworkError));
    try std.testing.expect(streamErrorRetryable(error.StreamTruncated));
    try std.testing.expect(streamErrorRetryable(error.ServerTransient)); // 429/5xx：瞬时故障可重试
    try std.testing.expect(!streamErrorRetryable(error.Canceled));
    try std.testing.expect(!streamErrorRetryable(error.ServerError)); // 400/403/404：确定性错误
    try std.testing.expect(!streamErrorRetryable(error.InvalidApiKey));
    try std.testing.expect(!streamErrorRetryable(error.JsonParseError));
    try std.testing.expect(!streamErrorRetryable(error.InvalidResponse));

    const saved = stream_retry_base_delay_ms;
    defer stream_retry_base_delay_ms = saved;
    stream_retry_base_delay_ms = 2000;
    // 中位抖动 = 基准值；0.0/1.0 = -25%/+25%；attempt 2 指数翻倍
    try std.testing.expectEqual(@as(u64, 2000), streamRetryDelayMs(1, 0.5));
    try std.testing.expectEqual(@as(u64, 4000), streamRetryDelayMs(2, 0.5));
    try std.testing.expectEqual(@as(u64, 1500), streamRetryDelayMs(1, 0.0));
    try std.testing.expectEqual(@as(u64, 2500), streamRetryDelayMs(1, 1.0));
    try std.testing.expectEqual(@as(u64, 3000), streamRetryDelayMs(2, 0.0));
}

test "断连重试：截断后自动重试成功，丢弃失败尝试的部分产出（需 mock 18127）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18127.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18127)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;

    const db_path = "skynet_test_retry.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_retry.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_retry.db-shm") catch {};
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    state.session_id = if (state.db != null) (state.db.?.createSession("") catch 0) else 0;

    defer {
        if (state.db) |*d| d.deinit();
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_retry.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_retry.db-shm") catch {};
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock127",
        .endpoint = "http://127.0.0.1:18127/v1",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock127");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 加速退避（真实值 2s/4s）
    const saved_delay = stream_retry_base_delay_ms;
    stream_retry_base_delay_ms = 20;
    defer stream_retry_base_delay_ms = saved_delay;

    // 提问嵌入唯一标记（#毫秒时间戳）：mock 只截断每个标记的第一次请求，
    // 因此测试可重复运行（不依赖 mock 进程的请求计数）
    var qbuf: [64]u8 = undefined;
    const question = std.fmt.bufPrint(&qbuf, "触发一次断连重试 #{d}", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds(),
    }) catch "触发一次断连重试";
    state.askAI(question);

    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 3000) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    // 连接失败 ≠ 测试失败（mock 未就绪时跳过）
    var connection_failure = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "NetworkError") != null or
            std.mem.indexOf(u8, m.content, "Unexpected") != null) connection_failure = true;
    }
    if (connection_failure) return error.SkipZigTest;
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    var display = std.ArrayListUnmanaged(u8).empty;
    defer display.deinit(std.testing.allocator);
    for (state.messages.items) |m| {
        try display.appendSlice(std.testing.allocator, m.content);
        try display.append(std.testing.allocator, '\n');
    }
    // 重试提示出现；失败尝试的部分思考被丢弃；最终得到完整回答；无终态错误
    try std.testing.expect(std.mem.indexOf(u8, display.items, "重试（第 1/3 次）") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "会被丢弃") == null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "重试成功：这是完整回答。") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "响应流未正常结束") == null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "AI 请求失败") == null);

    // 落库：完整回答入库；被丢弃的部分思考不入库
    if (state.db) |*db| {
        const rows = db.loadMessages(state.session_id) catch &.{};
        var final_ok = false;
        for (rows) |m| {
            if (std.mem.eql(u8, m.role, "assistant") and std.mem.indexOf(u8, m.content, "重试成功") != null) {
                final_ok = true;
                try std.testing.expectEqual(@as(i64, 100), m.input_tokens);
                try std.testing.expectEqual(@as(i64, 80), m.cached_tokens);
            }
            try std.testing.expect(std.mem.indexOf(u8, m.content, "会被丢弃") == null);
        }
        try std.testing.expect(final_ok);
    }
}

test "断连重试：HTTP 503 属瞬时故障，自动重试（需 mock 18127）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18127.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18127)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock127",
        .endpoint = "http://127.0.0.1:18127/v1",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock127");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 加速退避（真实值 2s/4s）
    const saved_delay = stream_retry_base_delay_ms;
    stream_retry_base_delay_ms = 20;
    defer stream_retry_base_delay_ms = saved_delay;

    // 标记以 503 开头：mock 对每个标记的第一次请求返回 HTTP 503（瞬时故障）
    // （旧实现把它归类为 InvalidResponse → 不可重试 → 一次重试后即失败；本测试锁定修复）
    var qbuf: [72]u8 = undefined;
    const question = std.fmt.bufPrint(&qbuf, "触发一次 503 重试 #503{d}", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds(),
    }) catch "触发一次 503 重试";
    state.askAI(question);

    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 3000) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    var connection_failure = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "NetworkError") != null or
            std.mem.indexOf(u8, m.content, "Unexpected") != null) connection_failure = true;
    }
    if (connection_failure) return error.SkipZigTest;
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    var display = std.ArrayListUnmanaged(u8).empty;
    defer display.deinit(std.testing.allocator);
    for (state.messages.items) |m| {
        try display.appendSlice(std.testing.allocator, m.content);
        try display.append(std.testing.allocator, '\n');
    }
    // 503 被识别为"服务端瞬时故障" → 重试提示出现 → 重试成功 → 无终态错误
    try std.testing.expect(std.mem.indexOf(u8, display.items, "服务端瞬时故障") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "重试（第 1/3 次）") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "重试成功：这是完整回答。") != null);
    try std.testing.expect(std.mem.indexOf(u8, display.items, "AI 请求失败") == null);
}

test "断连重试：退避期间 Ctrl+Q 可取消（需 mock 18126）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18126.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18126)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.clearPendingSends();
        state.pending_sends.deinit(std.testing.allocator);
    }

    _ = state.config.appendProvider(std.testing.allocator, .{
        .name = "mock126",
        .endpoint = "http://127.0.0.1:18126/v1",
    });
    state.config.setCurrentProvider(std.testing.allocator, "mock126");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 拉长退避，保证取消发生在睡眠期间
    const saved_delay = stream_retry_base_delay_ms;
    stream_retry_base_delay_ms = 5000;
    defer stream_retry_base_delay_ms = saved_delay;

    state.askAI("触发截断并在退避中取消");

    // 泵到重试提示出现（第一次尝试已截断、进入退避）
    var saw_note = false;
    var guard: usize = 0;
    while (guard < 2000 and !saw_note) : (guard += 1) {
        state.pumpStream();
        for (state.messages.items) |m| {
            if (std.mem.indexOf(u8, m.content, "重试（第 1/3 次）") != null) saw_note = true;
        }
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(saw_note);

    // 退避睡眠中取消：worker 应在 50ms 步进内响应并退出
    state.cancelStream();
    guard = 0;
    while (state.streamStatus() != .idle and guard < 400) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());
    // 取消路径不显示终态错误
    for (state.messages.items) |m| {
        try std.testing.expect(std.mem.indexOf(u8, m.content, "响应流未正常结束") == null);
        try std.testing.expect(std.mem.indexOf(u8, m.content, "AI 请求失败") == null);
    }
}

test "粘贴换行判定：突发间隔视为粘贴" {
    try std.testing.expect(isPasteNewline(0));
    try std.testing.expect(isPasteNewline(5));
    try std.testing.expect(isPasteNewline(19));
    try std.testing.expect(!isPasteNewline(20));
    try std.testing.expect(!isPasteNewline(200));
}

test "粘贴文本：清洗非法 UTF-8 + 表单字段可粘贴" {
    var state = AppState{};
    state.allocator = std.testing.allocator;

    // 合法文本直接插入
    _ = insertPastedText(state.allocator, &state.provider_form_key, "sk-abc123", 0);
    try std.testing.expectEqualStrings("sk-abc123", state.provider_form_key.value());

    // 非法字节（GBK）替换为 U+FFFD，不污染输入
    _ = insertPastedText(state.allocator, &state.provider_form_key, "sk-\xB7x", 0);
    try std.testing.expectEqualStrings("sk-abc123sk-\u{FFFD}x", state.provider_form_key.value());
    try std.testing.expect(std.unicode.utf8ValidateSlice(state.provider_form_key.value()));

    // 表单焦点字段路由：第 3 栏（env）粘贴
    state.provider_form_field = 3;
    _ = insertPastedText(state.allocator, state.providerFormActiveInput(), "OPENAI_API_KEY", 0);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", state.provider_form_key_env.value());

    // 大粘贴：动态缓冲完整保留（超过旧的 64KB 固定上限）
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer state.input.deinit();
    defer state.dialog_input.deinit();
    const big = try std.testing.allocator.alloc(u8, 200 * 1024);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');
    state.input.clear();
    const inserted = insertPastedText(state.allocator, &state.input, big, 0);
    try std.testing.expectEqual(big.len, inserted);
    try std.testing.expectEqual(big.len, state.input.value().len);
}

test "选中文本提取：跨消息、反向、截断" {
    const contents = [_][]const u8{ "hello", "world", "!!" };
    const no_reasoning = [_][]const u8{ "", "", "" };

    // 同一消息
    const a = try extractSelectionText(std.testing.allocator, &contents, &no_reasoning, .{ .msg = 0, .off = 1 }, .{ .msg = 0, .off = 4 });
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("ell", a);

    // 反向选择（从后往前拖）
    const b = try extractSelectionText(std.testing.allocator, &contents, &no_reasoning, .{ .msg = 1, .off = 4 }, .{ .msg = 0, .off = 2 });
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("llo\nworl", b);

    // 跨三条消息
    const c = try extractSelectionText(std.testing.allocator, &contents, &no_reasoning, .{ .msg = 0, .off = 4 }, .{ .msg = 2, .off = 1 });
    defer std.testing.allocator.free(c);
    try std.testing.expectEqualStrings("o\nworld\n!", c);

    // 偏移越界自动裁剪（start 被裁到消息末尾后该消息贡献为空）
    const d = try extractSelectionText(std.testing.allocator, &contents, &no_reasoning, .{ .msg = 0, .off = 99 }, .{ .msg = 2, .off = 99 });
    defer std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("world\n!!", d);
}

test "选中文本提取：跨思考块与正文" {
    const contents = [_][]const u8{ "答案A", "答案B" };
    const reasonings = [_][]const u8{ "思考甲", "" };

    // 思考块内部（"思考甲" 每字 3 字节）
    const a = try extractSelectionText(std.testing.allocator, &contents, &reasonings, .{ .msg = 0, .source = .reasoning, .off = 6 }, .{ .msg = 0, .source = .reasoning, .off = 9 });
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("甲", a);

    // 思考块 → 同一条消息的正文（视觉顺序：思考在前）
    const b = try extractSelectionText(std.testing.allocator, &contents, &reasonings, .{ .msg = 0, .source = .reasoning, .off = 6 }, .{ .msg = 0, .source = .content, .off = 3 });
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("甲\n答", b);

    // 上面的正文 → 下一条的思考 → 再下一条的正文
    const c = try extractSelectionText(std.testing.allocator, &contents, &reasonings, .{ .msg = 0, .source = .content, .off = 3 }, .{ .msg = 1, .source = .content, .off = 3 });
    defer std.testing.allocator.free(c);
    try std.testing.expectEqualStrings("案A\n答", c);

    // 反向跨来源（从正文往上拖回思考块）
    const d = try extractSelectionText(std.testing.allocator, &contents, &reasonings, .{ .msg = 0, .source = .content, .off = 3 }, .{ .msg = 0, .source = .reasoning, .off = 6 });
    defer std.testing.allocator.free(d);
    try std.testing.expectEqualStrings("甲\n答", d);
}

test "选区列偏移换算（含宽字符）" {
    // "a中b" 显示宽度 4（a=1,中=2,b=1）
    const seg = SelSegment{ .text = "a中b", .x = 0, .width = 4, .off = 0 };
    try std.testing.expectEqual(@as(usize, 0), offsetInSegment(seg, 0));
    try std.testing.expectEqual(@as(usize, 1), offsetInSegment(seg, 1)); // 中 的起始
    try std.testing.expectEqual(@as(usize, 1), offsetInSegment(seg, 2)); // 中 的第二列
    try std.testing.expectEqual(@as(usize, 4), offsetInSegment(seg, 3)); // b
    try std.testing.expectEqual(@as(usize, 5), offsetInSegment(seg, 4)); // 行尾
}

test "表格行选择映射：折叠非内容片段后各列均可映射" {
    const content = "| 方法 | 时间复杂度 | 空间复杂度 | 适用场景 |\n|------|------------|------------|----------|\n| 迭代法 | O(n) | O(1) | 推荐 |";
    const lines = try md_mod.parse(std.testing.allocator, content, md_mod.default_styles);
    defer md_mod.free(std.testing.allocator, lines);

    var state = AppState{};
    const header_line = &lines[0]; // 整张表是第 0 行；物理行 1 为表头（0 是上边框）
    recordMdRow(&state, 0, content, header_line, 100, 1, 0, 0);

    const row = &state.sel_rows[0];
    // 4 个单元格各留下一个内容片段（边框/填充已折叠）
    try std.testing.expectEqual(@as(u8, 4), row.seg_count);
    try std.testing.expectEqualStrings("方法", row.segs[0].text);
    try std.testing.expectEqualStrings("时间复杂度", row.segs[1].text);
    try std.testing.expectEqualStrings("空间复杂度", row.segs[2].text);
    try std.testing.expectEqualStrings("适用场景", row.segs[3].text);

    // 点击最后一列内部应命中该列内容偏移
    const last = row.segs[3];
    const hit = pointInRow(row, last.x + 1).?;
    try std.testing.expectEqual(last.off, hit.off);
}

test "拖选跨过无映射行时取距离最近的文本行" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 行映射必须指向真实消息缓冲（陈旧指针会被 rowSegmentsLive 拦截）
    const content = try std.testing.allocator.dupe(u8, "text");
    try state.messages.append(std.testing.allocator, .{ .content = content, .style = .{} });
    const reasoning = try std.testing.allocator.dupe(u8, "text");
    try state.messages.append(std.testing.allocator, .{ .content = "", .style = .{}, .reasoning = reasoning });

    const mk = struct {
        fn row(msg: usize, y: u16, source: SelSource, text: []const u8) SelRow {
            var r = SelRow{ .y = y, .msg = msg, .source = source, .seg_count = 1 };
            r.segs[0] = .{ .text = text, .x = 0, .width = 4, .off = 0 };
            return r;
        }
    };
    state.sel_rows[0] = mk.row(0, 10, .content, content);
    state.sel_rows[1] = mk.row(1, 14, .reasoning, reasoning);
    state.sel_rows[2] = mk.row(0, 16, .content, content);
    state.sel_row_count = 3;

    // y=12（无映射行，如 Thought 表头/空行）：同距优先下方 → 思考内容行
    const p = state.pointFromScreen(1, 12).?;
    try std.testing.expectEqual(SelSource.reasoning, p.source);
    try std.testing.expectEqual(@as(usize, 1), p.off);

    // 区域下方：取最后一行
    const p2 = state.pointFromScreen(1, 19).?;
    try std.testing.expectEqual(SelSource.content, p2.source);
    try std.testing.expectEqual(@as(usize, 1), p2.off);
}

test "输入框选区：提取与列偏移（含宽字符）" {
    const text = "你好\nworld";
    // 反向、越界、裁剪（区间左闭右开）
    try std.testing.expectEqualStrings("好\nwo", extractInputSelection(text, 3, 9));
    try std.testing.expectEqualStrings("好\nworld", extractInputSelection(text, 99, 3));
    try std.testing.expectEqualStrings("", extractInputSelection(text, 5, 5));

    // 列偏移（宽字符占 2 列）
    const line = "a中b"; // 宽度 4
    try std.testing.expectEqual(@as(usize, 0), offsetInRange(line, 0, line.len, 0));
    try std.testing.expectEqual(@as(usize, 1), offsetInRange(line, 0, line.len, 1)); // 中
    try std.testing.expectEqual(@as(usize, 1), offsetInRange(line, 0, line.len, 2)); // 中的第二列
    try std.testing.expectEqual(@as(usize, 4), offsetInRange(line, 0, line.len, 3)); // b
    try std.testing.expectEqual(@as(usize, 5), offsetInRange(line, 0, line.len, 4)); // 行尾
}

test "输入框全选与选区感知删除" {
    var state = AppState{};
    state.input.insertBytes("hello 你好");
    state.selectAllInput();

    try std.testing.expect(state.sel_active);
    try std.testing.expectEqual(@as(usize, 0), state.sel_anchor.off);
    try std.testing.expectEqual(state.input.value().len, state.sel_current.off);

    // 选区删除后清空
    state.deleteInputSelection();
    try std.testing.expectEqualStrings("", state.input.value());
    try std.testing.expect(!state.sel_active);

    // 空输入时全选为无操作
    state.selectAllInput();
    try std.testing.expect(!state.sel_active);

    // 部分选区删除（反向选择也正确）
    state.input.insertBytes("abcdef");
    state.sel_area = .input;
    state.sel_active = true;
    state.sel_anchor = .{ .off = 4 };
    state.sel_current = .{ .off = 1 };
    state.deleteInputSelection();
    try std.testing.expectEqualStrings("aef", state.input.value());
}

test "Ctrl+X 剪切输入框选区：先复制后删除，失败保留原文" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    // fake 剪贴板：记录写入内容，可按需模拟失败
    const Fake = struct {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        var fail: bool = false;
        fn write(_: Io, _: std.mem.Allocator, s: []const u8) bool {
            if (fail) return false;
            len = @min(s.len, text.len);
            @memcpy(text[0..len], s[0..len]);
            return true;
        }
    };
    Fake.len = 0;
    Fake.fail = false;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer state.input.deinit();
    defer state.dialog_input.deinit();

    state.input.insertBytes("hello 你好 world");
    state.sel_area = .input;
    state.sel_active = true;
    state.sel_anchor = .{ .off = 0 };
    state.sel_current = .{ .off = "hello 你好".len };
    try std.testing.expect(state.cutSelectionWith(Fake.write));
    try std.testing.expectEqualStrings("hello 你好", Fake.text[0..Fake.len]);
    try std.testing.expectEqualStrings(" world", state.input.value());
    try std.testing.expectEqual(@as(usize, 0), state.input.cursor);
    try std.testing.expect(!state.sel_active);
    try std.testing.expect(state.toast_len > 0);

    // 剪贴板写入失败：原文与选区都保留，可重试
    Fake.fail = true;
    state.sel_area = .input;
    state.sel_active = true;
    state.sel_anchor = .{ .off = 1 };
    state.sel_current = .{ .off = 6 };
    try std.testing.expect(!state.cutSelectionWith(Fake.write));
    try std.testing.expectEqualStrings(" world", state.input.value());
    try std.testing.expect(state.sel_active);

    // 选区在消息区：输入框不受影响
    state.sel_area = .messages;
    try std.testing.expect(!state.cutSelectionWith(Fake.write));
    try std.testing.expectEqualStrings(" world", state.input.value());

    // 无选区：无操作
    state.sel_active = false;
    try std.testing.expect(!state.cutSelectionWith(Fake.write));
    try std.testing.expectEqualStrings(" world", state.input.value());
}

test "主菜单选择支持首尾循环" {
    var state = AppState{};
    state.mode = .help_select;
    state.help_select_index = 0;

    // 首项向上 → 跳到最后一项
    state.handleHelpSelectKey(.{ .code = .up });
    try std.testing.expectEqual(help_commands.len - 1, state.help_select_index);

    // 末项向下 → 跳回第一项
    state.handleHelpSelectKey(.{ .code = .down });
    try std.testing.expectEqual(@as(usize, 0), state.help_select_index);

    // 普通向下
    state.handleHelpSelectKey(.{ .code = .down });
    try std.testing.expectEqual(@as(usize, 1), state.help_select_index);
}

test "陈旧行映射防护：指针悬空时命中测试不再崩溃" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    const content = try std.testing.allocator.dupe(u8, "hello world");
    try state.messages.append(std.testing.allocator, .{ .content = content, .style = .{} });

    // 模拟上一帧留下的悬空映射（内容已被流式重分配释放）
    const stale = try std.testing.allocator.alloc(u8, content.len);
    std.testing.allocator.free(stale);
    state.sel_rows[0] = .{ .y = 5, .msg = 0, .source = .content, .seg_count = 1 };
    state.sel_rows[0].segs[0] = .{ .text = stale, .off = 0, .x = 0, .width = @intCast(content.len) };
    state.sel_row_count = 1;
    try std.testing.expect(!rowSegmentsLive(&state, &state.sel_rows[0]));
    try std.testing.expect(state.pointFromScreen(0, 5) == null);

    // 有效映射正常命中
    state.sel_row_count = 0;
    recordPlainRow(&state, 0, content, content, 0, 5);
    try std.testing.expect(rowSegmentsLive(&state, &state.sel_rows[0]));
    const p = state.pointFromScreen(1, 5).?;
    try std.testing.expectEqual(@as(usize, 0), p.msg);
    try std.testing.expectEqual(@as(usize, 1), p.off);
}

test "边缘拖动自动滚动方向判定" {
    var state = AppState{};

    // ── 消息区 ──
    state.sel_rows[0] = .{ .y = 2, .msg = 0, .seg_count = 0 };
    state.sel_rows[1] = .{ .y = 3, .msg = 0, .seg_count = 0 };
    state.sel_rows[2] = .{ .y = 4, .msg = 0, .seg_count = 0 };
    state.sel_row_count = 3;
    state.sel_dragging = true;
    state.sel_area = .messages;

    // 拖到顶端 → 向上滚动
    state.drag_y = 1;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, -1), state.auto_scroll_dir);

    // 拖到底端 → 向下滚动
    state.drag_y = 4;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, 1), state.auto_scroll_dir);

    // 区域内 → 不滚动
    state.drag_y = 3;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, 0), state.auto_scroll_dir);

    // ── 输入框 ──
    // 12 字符宽 4 → 3 行内容；可视高度 2；光标在末尾时跟随视口 = 2
    state.input.clear();
    state.input.insertBytes("aaaaaaaaaaaa");
    state.input.moveCursorEnd();
    state.input_wrap_width = 4;
    state.input_content_rows = 2;
    state.input.applyViewport(4, 2);
    try std.testing.expectEqual(@as(usize, 2), state.input.view_start);
    state.input_sel_rows[0] = .{ .y = 10, .start = 0, .end = 4, .x = 0 };
    state.input_sel_rows[1] = .{ .y = 11, .start = 4, .end = 8, .x = 0 };
    state.input_sel_row_count = 2;
    state.sel_area = .input;

    // 顶边：上方还有更早的行 → 向上
    state.input.view_start = 1;
    state.drag_y = 9;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, -1), state.auto_scroll_dir);

    // 顶边但视口已在最上 → 不启动
    state.input.view_start = 0;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, 0), state.auto_scroll_dir);

    // 底边：视口下方还有更晚的行 → 向下回滚
    state.drag_y = 11;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, 1), state.auto_scroll_dir);

    // 底边但视口就在底部 → 不启动
    state.input.view_start = 2;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, 0), state.auto_scroll_dir);

    // 停止拖动后清除
    state.sel_dragging = true;
    state.input.view_start = 1;
    state.drag_y = 9;
    state.updateAutoScrollDir();
    try std.testing.expectEqual(@as(i8, -1), state.auto_scroll_dir);
    state.stopDragging();
    try std.testing.expectEqual(@as(i8, 0), state.auto_scroll_dir);
}

test "旧工具输出折叠：批量触发、全文保留、重启后请求体一致" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_fold.db";
    const wal_path = "skynet_test_fold.db-wal";
    const shm_path = "skynet_test_fold.db-shm";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, wal_path) catch {};
        Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    }

    var live = AppState{};
    live.io = io;
    live.allocator = alloc;
    live.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (live.db) |*d| d.deinit();
    const sid = try live.db.?.createSession("");
    live.session_id = sid;
    defer {
        for (live.history.items) |m| freeMessage(alloc, m);
        live.history.deinit(alloc);
        for (live.messages.items) |m| live.freeDisplayMessage(m);
        live.messages.deinit(alloc);
    }

    live.appendHistory("system", system_prompt);
    _ = live.persistMessage(.{ .role = "user", .content = "开始" });
    live.appendHistory("user", "开始");

    // 折叠机制测试：默认已改为关（2026-10-14），这里显式打开
    live.config.fold_old_tool_outputs = true;

    // 三条 100KB 工具输出：保护窗口 160KB → 最旧的 1 条应被折叠
    const call_ids = [_][]const u8{ "call_1", "call_2", "call_3" };
    const tool_names = [_][]const u8{ "read", "grep", "bash" };
    const calls = [_]ai.ToolCall{
        .{ .id = "call_1", .name = "read", .arguments = "{}" },
        .{ .id = "call_2", .name = "grep", .arguments = "{}" },
        .{ .id = "call_3", .name = "bash", .arguments = "{\"command\":\"echo hi\"}" },
    };
    const calls_json = try toolCallsToJson(alloc, &calls);
    defer alloc.free(calls_json);
    _ = live.persistMessage(.{ .role = "assistant", .content = "调用工具", .tool_calls = calls_json });
    live.appendHistoryMessage(.{ .role = "assistant", .content = "调用工具", .tool_calls = &calls });

    var tool_contents: [3][]u8 = undefined;
    for (&tool_contents, 0..) |*p, i| {
        const c = try alloc.alloc(u8, 100_000);
        @memset(c, @intCast('a' + i));
        if (i == 2) {
            // bash 输出按行分布（块渲染只保留前 20 行）
            for (c, 0..) |*b, idx| {
                if (idx % 100 == 99) b.* = '\n';
            }
        }
        p.* = c;
    }
    defer for (tool_contents) |c| alloc.free(c);
    for (tool_contents, 0..) |c, i| {
        const id = live.persistMessage(.{ .role = "tool", .content = c, .tool_call_id = call_ids[i], .tool_name = tool_names[i] });
        live.appendHistoryMessage(.{ .role = "tool", .content = c, .tool_call_id = call_ids[i], .db_id = id });
    }

    // 再追加两个空的用户回合：工具输出进入「最近 2 回合」之外才可折叠
    for (0..2) |i| {
        var ub: [16]u8 = undefined;
        const utext = std.fmt.bufPrint(&ub, "继续{d}", .{i}) catch unreachable;
        _ = live.persistMessage(.{ .role = "user", .content = utext });
        live.appendHistory("user", utext);
    }

    // 设置 usage 锚点（模拟上一轮真实 usage）：折叠后锚点 token 应递减
    live.context_usage = .{ .input_tokens = 200_000, .output_tokens = 1_000, .cached_tokens = 190_000 };
    live.usage_anchor_tokens = 201_000;
    live.usage_anchor_len = live.history.items.len;

    // 批量折叠：只折最旧的一条（最新 160KB 受保护，且达到 80KB 触发阈值）
    const folded = live.maybeFoldOldToolOutputs();
    try std.testing.expectEqual(@as(usize, 1), folded);
    // 锚点递减：100000 字节 ≈ 25000 tokens
    try std.testing.expectEqual(@as(u64, 201_000 - 25_000), live.usage_anchor_tokens);

    const h = live.history.items;
    try std.testing.expectEqual(@as(usize, 8), h.len);
    // 最旧一条：content 变成 stub，且带上工具名
    try std.testing.expect(std.mem.startsWith(u8, h[3].content, fold_marker));
    try std.testing.expect(std.mem.indexOf(u8, h[3].content, "read") != null);
    try std.testing.expect(std.mem.indexOf(u8, h[3].content, "100000") != null);
    // 较新的两条保持完整
    try std.testing.expectEqual(@as(usize, 100_000), h[4].content.len);
    try std.testing.expectEqual(@as(usize, 100_000), h[5].content.len);

    // 再跑一次不重复折叠（已无可折叠候选）
    try std.testing.expectEqual(@as(usize, 0), live.maybeFoldOldToolOutputs());

    // DB：content 始终是全文（折叠仅面向 AI），folded 标记记录已折
    const rows = try live.db.?.loadMessages(sid);
    var folded_rows: usize = 0;
    for (rows) |r| {
        if (std.mem.eql(u8, r.role, "tool") and r.folded != 0) {
            folded_rows += 1;
            try std.testing.expectEqual(@as(usize, 100_000), r.content.len);
            try std.testing.expect(std.mem.startsWith(u8, r.content, fold_marker) == false);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), folded_rows);

    // 重启：从 DB 重建的历史与实时历史生成的请求体逐字节一致（折叠后前缀仍稳定）
    var reloaded = AppState{};
    reloaded.io = io;
    reloaded.allocator = alloc;
    reloaded.session_id = sid;
    defer {
        for (reloaded.history.items) |m| freeMessage(alloc, m);
        reloaded.history.deinit(alloc);
        for (reloaded.messages.items) |m| reloaded.freeDisplayMessage(m);
        reloaded.messages.deinit(alloc);
    }
    reloaded.applyLoadedMessages(rows, true);

    var schemas: [tools_mod.tool_defs.len]ai.ToolSchema = undefined;
    for (tools_mod.tool_defs, 0..) |d, i| {
        schemas[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
    }
    const body_live = try ai.buildRequestBody(alloc, "m", live.history.items, &schemas, live.sessionUuid(), .{});
    defer alloc.free(body_live);
    const body_reload = try ai.buildRequestBody(alloc, "m", reloaded.history.items, &schemas, reloaded.sessionUuid(), .{});
    defer alloc.free(body_reload);
    try std.testing.expectEqualStrings(body_live, body_reload);
    // 折叠确实生效：请求体里只有 stub，整体显著变小
    try std.testing.expect(std.mem.indexOf(u8, body_live, fold_marker) != null);
    try std.testing.expect(body_live.len < 250_000);

    // 重启后的 UI：bash 块用全文重建（不是 stub）
    var found_bash_block = false;
    for (reloaded.messages.items) |m| {
        if (m.tool_block == .shell) {
            found_bash_block = true;
            try std.testing.expect(std.mem.startsWith(u8, m.content, "$ echo hi"));
            try std.testing.expect(std.mem.indexOf(u8, m.content, fold_marker) == null);
        }
    }
    try std.testing.expect(found_bash_block);
}

test "提示词政策：加载与新建都前置当前值；空会话同样带提示词" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_system_policy.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_system_policy.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_system_policy.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_system_policy.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_system_policy.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
    }

    // 会话 A：加载后历史 = 前置的当前提示词 + 库内消息
    const sid_a = try state.db.?.createSession("A");
    state.session_id = sid_a;
    _ = try state.db.?.insertMessage(.{ .session_id = sid_a, .role = "user", .content = "你好" });

    state.loadSessionContent(sid_a);
    try std.testing.expectEqual(@as(usize, 2), state.history.items.len);
    try std.testing.expectEqualStrings("system", state.history.items[0].role);
    try std.testing.expectEqualStrings(system_prompt, state.history.items[0].content);
    try std.testing.expectEqualStrings("你好", state.history.items[1].content);

    // 会话 B：无 system 行（新政策下新建会话即如此）；加载后仍带当前提示词
    const sid_b = try state.db.?.createSession("B");
    _ = try state.db.?.insertMessage(.{ .session_id = sid_b, .role = "user", .content = "hi" });
    state.loadSessionContent(sid_b);
    try std.testing.expectEqual(@as(usize, 2), state.history.items.len);
    try std.testing.expectEqualStrings(system_prompt, state.history.items[0].content);
    try std.testing.expectEqualStrings("hi", state.history.items[1].content);

    // 新建会话：不写 system 行；内存历史仍带当前提示词（估算同步刷新）
    state.newSession();
    const sid_new = state.session_id;
    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);
    try std.testing.expectEqualStrings(system_prompt, state.history.items[0].content);
    try std.testing.expectEqual(@as(usize, 0), (try state.db.?.loadMessages(sid_new)).len);
    try std.testing.expect(state.usage_estimated);

    // 重新加载空会话（早退路径）：历史 = 当前提示词，估算刷新
    state.loadSessionContent(sid_new);
    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);
    try std.testing.expectEqualStrings(system_prompt, state.history.items[0].content);
    try std.testing.expect(state.usage_estimated);
}

test "外部写入增量刷新：追加新消息且不重复" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_external.db";
    const wal_path = "skynet_test_external.db-wal";
    const shm_path = "skynet_test_external.db-shm";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, wal_path) catch {};
        Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
    }

    const sid = try state.db.?.createSession("t");
    state.session_id = sid;
    state.last_seen_msg_id = 0; // 尚无落库消息（库里不含 system 行）
    state.appendHistory("system", system_prompt);

    // 外部进程（第二条连接）写入 user + assistant
    {
        var other = try db_mod.Db.openFile(alloc, io, db_path);
        defer other.deinit();
        _ = try other.insertMessage(.{ .session_id = sid, .role = "user", .content = "外部消息" });
        _ = try other.insertMessage(.{ .session_id = sid, .role = "assistant", .content = "外部回复" });
    }

    state.last_db_poll_ms = 0; // 跳过轮询节流
    state.pollExternalUpdates();
    try std.testing.expectEqual(@as(usize, 3), state.history.items.len);
    try std.testing.expectEqualStrings("外部消息", state.history.items[1].content);
    try std.testing.expectEqualStrings("外部回复", state.history.items[2].content);
    try std.testing.expectEqual(@as(usize, 2), state.messages.items.len); // 用户 + AI 显示消息

    // 再次轮询：data_version 未变 → 不重复追加
    state.last_db_poll_ms = 0;
    state.pollExternalUpdates();
    try std.testing.expectEqual(@as(usize, 3), state.history.items.len);

    // 又有外部写入 → 只追加新增的那条
    {
        var other = try db_mod.Db.openFile(alloc, io, db_path);
        defer other.deinit();
        _ = try other.insertMessage(.{ .session_id = sid, .role = "user", .content = "第二条" });
    }
    state.last_db_poll_ms = 0;
    state.pollExternalUpdates();
    try std.testing.expectEqual(@as(usize, 4), state.history.items.len);
    try std.testing.expectEqualStrings("第二条", state.history.items[3].content);

    // 残留压缩游标（旧会话遗留的高值）不应被误判为"外部压缩"：
    // cp_id(0) 不大于旧值 → 走增量路径，游标保持（回归：新会话首轮误报外部压缩）
    state.last_compaction_id = 42;
    {
        var other = try db_mod.Db.openFile(alloc, io, db_path);
        defer other.deinit();
        _ = try other.insertMessage(.{ .session_id = sid, .role = "user", .content = "第三条" });
    }
    state.last_db_poll_ms = 0;
    state.pollExternalUpdates();
    try std.testing.expectEqual(@as(usize, 5), state.history.items.len); // 增量追加
    try std.testing.expectEqual(@as(i64, 42), state.last_compaction_id); // 未被误改

    // 出现更新的 checkpoint → 识别为外部压缩，整载（游标对齐新 id）
    state.last_compaction_id = 0; // 模拟正常加载后的状态
    {
        var other = try db_mod.Db.openFile(alloc, io, db_path);
        defer other.deinit();
        _ = try other.insertCompaction(sid, "EXT_SUMMARY", 0, 0, 100, "m");
    }
    state.last_db_poll_ms = 0;
    state.pollExternalUpdates();
    try std.testing.expect(state.last_compaction_id > 0);
}

test "集成：compaction（需本地 mock 服务器 127.0.0.1:18125）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18125.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18125)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_compact.db";
    const wal_path = "skynet_test_compact.db-wal";
    const shm_path = "skynet_test_compact.db-shm";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, wal_path) catch {};
        Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.compact_buf.deinit(alloc);

        state.compact_reasoning_buf.deinit(alloc);
    }

    _ = state.config.appendProvider(alloc, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18125/v1",
    });
    state.config.setCurrentProvider(alloc, "mock");
    state.config.setCurrentModel(alloc, "mock-model");

    const db = &state.db.?;
    const sid = try db.createSession("");
    state.session_id = sid;

    // 构造：system + 可压缩区（user/assistant/tool）+ 最后一条 user（保留区）
    state.appendHistory("system", system_prompt);
    const uid1 = state.persistMessage(.{ .role = "user", .content = "OLD_MARKER 用户问题一" });
    state.appendHistoryMessage(.{ .role = "user", .content = "OLD_MARKER 用户问题一", .db_id = uid1 });
    const aid1 = state.persistMessage(.{ .role = "assistant", .content = "OLD_MARKER 回答一" });
    state.appendHistoryMessage(.{ .role = "assistant", .content = "OLD_MARKER 回答一", .db_id = aid1 });
    const tid1 = state.persistMessage(.{
        .role = "tool",
        .content = "OLD_MARKER 工具输出",
        .tool_call_id = "c1",
        .tool_name = "read",
    });
    state.appendHistoryMessage(.{ .role = "tool", .content = "OLD_MARKER 工具输出", .tool_call_id = "c1", .db_id = tid1 });
    const uid2 = state.persistMessage(.{ .role = "user", .content = "最后的问题" });
    state.appendHistoryMessage(.{ .role = "user", .content = "最后的问题", .db_id = uid2 });

    state.keep_recent_tokens = 1; // 保留窗口极小：只保留最后一个 user 及其后
    const out = state.runCompaction(0);
    if (out.err) |e| {
        std.debug.print("[compact] err={s}\n", .{e});
    }
    try std.testing.expect(out.compacted);
    try std.testing.expect(out.summarized_messages >= 3);

    const cp = (try db.latestCompaction(sid)).?;
    try std.testing.expect(cp.summary_message_id != 0);
    // 摘要作为 role='summary' 的消息行入库
    var summary_row: ?db_mod.MessageRow = null;
    for (try db.loadMessages(sid)) |r| {
        if (r.id == cp.summary_message_id) summary_row = r;
    }
    try std.testing.expect(summary_row != null);
    try std.testing.expectEqualStrings("summary", summary_row.?.role);
    try std.testing.expect(std.mem.indexOf(u8, summary_row.?.content, "MOCK_SUMMARY") != null);

    // 重建后历史 = system + checkpoint + 保留区（user 开头）
    try std.testing.expectEqual(@as(usize, 3), state.history.items.len);
    try std.testing.expectEqualStrings("system", state.history.items[0].role);
    try std.testing.expect(isCheckpointMessage(state.history.items[1]));
    try std.testing.expectEqualStrings("user", state.history.items[2].role);
    try std.testing.expectEqualStrings("最后的问题", state.history.items[2].content);
    try std.testing.expectEqual(cp.id, state.last_compaction_id);

    // 压缩后的请求体：包含 checkpoint，不再包含被压缩区内容
    var schemas: [tools_mod.tool_defs.len]ai.ToolSchema = undefined;
    for (tools_mod.tool_defs, 0..) |d, i| {
        schemas[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
    }
    const body = try ai.buildRequestBody(alloc, "m", state.history.items, &schemas, state.sessionUuid(), .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "<conversation-checkpoint>") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "MOCK_SUMMARY") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "OLD_MARKER") == null);

    // 显示仍保留全部消息（含被压缩区）；边界有黄标题 + 摘要正文两条
    var display_has_old = false;
    var header_idx: ?usize = null;
    for (state.messages.items, 0..) |m, i| {
        if (std.mem.indexOf(u8, m.content, "OLD_MARKER") != null) display_has_old = true;
        if (std.mem.indexOf(u8, m.content, "▣ 上下文已压缩") != null) header_idx = i;
    }
    try std.testing.expect(display_has_old);
    try std.testing.expect(header_idx != null);
    try std.testing.expect(header_idx.? + 1 < state.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[header_idx.? + 1].content, "MOCK_SUMMARY") != null);

    // 保留区内没有可压缩内容 → 再次压缩为空操作
    const out2 = state.runCompaction(0);
    try std.testing.expect(!out2.compacted);
    try std.testing.expect(out2.err == null);
}

test "中途压缩：工具循环中压缩整段历史（含当前回合，需 mock 18125）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18125.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18125)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path: [:0]const u8 = "skynet_test_midcompact.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_midcompact.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_midcompact.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_midcompact.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_midcompact.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer state.config.deinit(alloc);
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.compact_buf.deinit(alloc);
        state.compact_reasoning_buf.deinit(alloc);
    }
    const sid = try state.db.?.createSession("");
    state.session_id = sid;

    const job = try alloc.create(StreamJob);
    defer {
        job.arena.deinit();
        alloc.destroy(job);
    }
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "mock-model",
        .endpoint = "http://127.0.0.1:18125/v1",
        .api_key = "x",
        .provider_name = "mock",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
        .auto_compact_pct = 50,
        .context_window = 500,
        .keep_recent_tokens = 1100, // keep_bytes = 4400：收下 t2(2000)+a2(2036)，t1 超预算
    };
    const arena = job.arena.allocator();

    // 全部消息均已实时落库（模拟 worker 边产出边写库）：
    // 旧回合 sys/u0/a0 + 当前回合 u1/a1/t1/a2/t2
    const Turn = struct {
        fn u(arena2: Allocator, st: *AppState, text: []const u8) !ai.Message {
            const txt = try arena2.dupe(u8, text);
            const row = st.persistMessage(.{ .role = "user", .content = txt });
            return .{ .role = "user", .content = txt, .db_id = row };
        }
        fn a(arena2: Allocator, st: *AppState, text: []const u8, call_id: []const u8) !ai.Message {
            const txt = try arena2.dupe(u8, text);
            const calls = if (call_id.len > 0)
                try cloneToolCalls(arena2, &[_]ai.ToolCall{.{ .id = try arena2.dupe(u8, call_id), .name = "read", .arguments = "{}" }})
            else
                null;
            var calls_json: []const u8 = "";
            var buf: ?[]u8 = null;
            defer if (buf) |b| alloc.free(b);
            if (calls) |cs| {
                buf = try toolCallsToJson(alloc, cs);
                calls_json = buf.?;
            }
            const row = st.persistMessage(.{ .role = "assistant", .content = txt, .tool_calls = calls_json });
            return .{ .role = "assistant", .content = txt, .tool_calls = calls, .db_id = row };
        }
        fn t(arena2: Allocator, st: *AppState, text: []const u8, call_id: []const u8) !ai.Message {
            const c = try arena2.dupe(u8, text);
            const cid = try arena2.dupe(u8, call_id);
            const row = st.persistMessage(.{ .role = "tool", .content = c, .tool_call_id = cid, .tool_name = "read" });
            return .{ .role = "tool", .content = c, .tool_call_id = cid, .db_id = row };
        }
    };

    var hist = std.ArrayListUnmanaged(ai.Message).empty;
    // system 仅存在于内存历史（政策A：不落库）
    try hist.append(arena, .{ .role = "system", .content = try arena.dupe(u8, system_prompt) });
    const old_u = repeatBytes("uuuu", 500);
    const old_a = repeatBytes("aaaa", 500);
    try hist.append(arena, try Turn.u(arena, &state, old_u));
    try hist.append(arena, try Turn.a(arena, &state, old_a, ""));
    const cur_u = repeatBytes("vvvv", 125);
    const a1 = repeatBytes("bbbb", 500);
    const t1 = repeatBytes("cccc", 500);
    const a2 = repeatBytes("dddd", 500);
    const t2 = repeatBytes("eeee", 500);
    try hist.append(arena, try Turn.u(arena, &state, cur_u)); // 当前回合 user
    try hist.append(arena, try Turn.a(arena, &state, a1, "c1"));
    try hist.append(arena, try Turn.t(arena, &state, t1, "c1"));
    try hist.append(arena, try Turn.a(arena, &state, a2, "c2"));
    try hist.append(arena, try Turn.t(arena, &state, t2, "c2"));
    job.history = try hist.toOwnedSlice(arena);

    // 设置旧锚点：压缩后应失效
    job.anchor_len = 2;
    job.anchor_tokens = 999;

    // 触发中途压缩（keep_bytes=3000：收下 t2(2000)，a2 超预算 → 保留区以 assistant 开头）
    const did = compactJobHistory(job, &state.db.?, false, 0);
    try std.testing.expect(did);
    try std.testing.expect(job.compacted_midturn);

    // 流式显示已收尾待处理（worker 已结束，主线程 pumpCompaction 会替换标题为结果）
    try std.testing.expect(state.compact_live_pending.load(.acquire));
    try std.testing.expect(state.compact_live_running.load(.acquire)); // 待主线程收尾后才复位
    // 摘要正文已在流式缓冲里（与手动 /compact 一致）
    try std.testing.expect(std.mem.indexOf(u8, state.compact_buf.items, "MOCK_SUMMARY") != null);
    // 主线程收尾：把“正在压缩…”标题替换为结果，并复位状态
    state.pumpCompaction();
    try std.testing.expect(!state.compact_live_pending.load(.acquire));
    try std.testing.expect(!state.compact_live_running.load(.acquire));
    {
        var head_idx: ?usize = null;
        for (state.messages.items, 0..) |m, i| {
            if (std.mem.indexOf(u8, m.content, "▣ 上下文已压缩") != null) head_idx = i;
        }
        try std.testing.expect(head_idx != null);
        try std.testing.expect(head_idx.? + 1 < state.messages.items.len);
        try std.testing.expect(std.mem.indexOf(u8, state.messages.items[head_idx.? + 1].content, "MOCK_SUMMARY") != null);
        // 摘要思考块：流式收尾后自动折叠，内容已收集
        const sm = state.messages.items[head_idx.? + 1];
        try std.testing.expect(sm.reasoning != null);
        try std.testing.expect(std.mem.indexOf(u8, sm.reasoning.?, "MOCK_REASONING") != null);
        try std.testing.expect(!sm.reasoning_expanded);
    }

    // history = system + checkpoint + [a2, t2]：当前回合前半段（u1/a1/t1）进摘要
    try std.testing.expectEqual(@as(usize, 4), job.history.len);
    try std.testing.expectEqualStrings("system", job.history[0].role);
    try std.testing.expect(isCheckpointMessage(job.history[1]));
    try std.testing.expectEqualStrings(a2, job.history[2].content);
    try std.testing.expectEqualStrings(t2, job.history[3].content);
    try std.testing.expect(job.history[2].db_id != 0);
    // 锚点失效（旧锚点对应压缩前的前缀）
    try std.testing.expectEqual(@as(usize, 0), job.anchor_len);
    try std.testing.expectEqual(@as(u64, 0), job.anchor_tokens);

    // checkpoint：摘要入库且 tail 指向保留区首条（a2 的行 id）
    const cp = (try state.db.?.latestCompaction(sid)).?;
    try std.testing.expect(cp.summary_message_id != 0);
    try std.testing.expectEqual(job.history[2].db_id, cp.tail_start_id);
    // 摘要文本覆盖当前回合前半段（payload 含 u1/a1）——mock 返回固定 MOCK_SUMMARY
    var mid_summary_ok = false;
    for (try state.db.?.loadMessages(sid)) |r| {
        if (r.id == cp.summary_message_id and std.mem.indexOf(u8, r.content, "MOCK_SUMMARY") != null) {
            mid_summary_ok = true;
        }
    }
    try std.testing.expect(mid_summary_ok);

    // 重启视角：按 checkpoint 重建的历史 = system + checkpoint + [a2,t2]
    var reloaded = AppState{};
    reloaded.io = io;
    reloaded.allocator = alloc;
    reloaded.session_id = sid;
    defer {
        for (reloaded.history.items) |m| freeMessage(alloc, m);
        reloaded.history.deinit(alloc);
        for (reloaded.messages.items) |m| reloaded.freeDisplayMessage(m);
        reloaded.messages.deinit(alloc);
    }
    const rows = try state.db.?.loadMessages(sid);
    reloaded.applyLoadedMessagesWithCheckpoint(rows, cp, &.{cp}, true, true);
    try std.testing.expectEqual(@as(usize, 4), reloaded.history.items.len);
    try std.testing.expectEqualStrings("assistant", reloaded.history.items[2].role);
    try std.testing.expectEqualStrings(a2, reloaded.history.items[2].content);
    try std.testing.expectEqualStrings(t2, reloaded.history.items[3].content);

    // 重启后显示：摘要行就地渲染（黄标题 + 思考块 + 正文），位置即它自己的行位置
    {
        var head_idx: ?usize = null;
        for (reloaded.messages.items, 0..) |m, i| {
            if (std.mem.indexOf(u8, m.content, "▣ 上下文已压缩") != null) head_idx = i;
        }
        try std.testing.expect(head_idx != null);
        const sm = reloaded.messages.items[head_idx.? + 1];
        try std.testing.expect(std.mem.indexOf(u8, sm.content, "MOCK_SUMMARY") != null);
        try std.testing.expect(sm.reasoning != null);
        try std.testing.expect(std.mem.indexOf(u8, sm.reasoning.?, "MOCK_REASONING") != null);
        // 注意：mock 两块思考在同一毫秒内到达 → reasoning_ms 可能为 0（与普通回复一致）
        try std.testing.expect(!sm.reasoning_expanded);
        // 摘要显示在它生成的位置（压缩发生时刻 = 保留区之后），与生成时的流式位置一致
        var tail_first: ?usize = null;
        for (reloaded.messages.items, 0..) |m, i| {
            if (std.mem.indexOf(u8, m.content, a2) != null) tail_first = i;
        }
        try std.testing.expect(tail_first != null);
        try std.testing.expect(head_idx.? > tail_first.?);
    }

    // 再压一次：保留区（a2,t2）之后没有可压缩内容 → 不再触发
    try std.testing.expect(!compactJobHistory(job, &state.db.?, false, 0));
    state.clearStreamEventsLocked();
    state.stream_events.deinit(alloc);
}

test "实时落库：persistTranscriptEntry 写入 DB 并回填 db_id（幂等）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_eager.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_eager.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_eager.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_eager.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_eager.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;

    const job = try alloc.create(StreamJob);
    defer {
        job.arena.deinit();
        alloc.destroy(job);
    }
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "m",
        .endpoint = "",
        .api_key = "",
        .provider_name = "p",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
    };
    const arena = job.arena.allocator();

    // assistant：带工具调用 + 思考 + 单轮用量
    const calls = try cloneToolCalls(arena, &[_]ai.ToolCall{.{ .id = "call_9", .name = "bash", .arguments = "{\"command\":\"echo hi\"}" }});
    var hist = std.ArrayListUnmanaged(ai.Message).empty;
    try hist.append(arena, .{ .role = "assistant", .content = try arena.dupe(u8, "先跑一下"), .tool_calls = calls });
    job.history = try hist.toOwnedSlice(arena);
    try job.transcript.append(arena, .{
        .msg = job.history[0],
        .reasoning = try arena.dupe(u8, "想一想"),
        .reasoning_ms = 42,
        .usage = .{ .input_tokens = 100, .output_tokens = 7, .cached_tokens = 88 },
    });

    persistTranscriptEntry(job, &state.db.?, 0, 0);
    const aid = job.transcript.items[0].msg.db_id;
    try std.testing.expect(aid != 0);
    try std.testing.expectEqual(aid, job.history[0].db_id); // 历史副本同步回填

    const rows = try state.db.?.loadMessages(sid);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("assistant", rows[0].role);
    try std.testing.expectEqualStrings("先跑一下", rows[0].content);
    try std.testing.expectEqualStrings("想一想", rows[0].reasoning);
    try std.testing.expectEqual(@as(i64, 42), rows[0].reasoning_ms);
    try std.testing.expectEqual(@as(i64, 100), rows[0].input_tokens);
    try std.testing.expectEqual(@as(i64, 88), rows[0].cached_tokens);
    try std.testing.expectEqual(@as(i64, 7), rows[0].output_tokens);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].tool_calls, "call_9") != null);

    // 幂等：已有 db_id 时不重复写入
    persistTranscriptEntry(job, &state.db.?, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), (try state.db.?.loadMessages(sid)).len);

    // tool 结果：渲染元数据（tool_name / is_error）随行落库
    try job.tool_meta.append(arena, .{ .id = "call_9", .name = "bash", .display = "", .is_error = true });
    var hist2 = std.ArrayListUnmanaged(ai.Message).empty;
    try hist2.appendSlice(arena, job.history);
    try hist2.append(arena, .{ .role = "tool", .content = try arena.dupe(u8, "boom"), .tool_call_id = try arena.dupe(u8, "call_9") });
    job.history = try hist2.toOwnedSlice(arena);
    try job.transcript.append(arena, .{ .msg = job.history[1] });
    persistTranscriptEntry(job, &state.db.?, 1, 1);
    try std.testing.expect(job.history[1].db_id != 0);

    var saw_tool = false;
    for (try state.db.?.loadMessages(sid)) |r| {
        if (std.mem.eql(u8, r.role, "tool")) {
            saw_tool = true;
            try std.testing.expectEqualStrings("bash", r.tool_name);
            try std.testing.expectEqual(@as(i64, 1), r.is_error);
            try std.testing.expectEqualStrings("call_9", r.tool_call_id);
        }
    }
    try std.testing.expect(saw_tool);

    // 会话 id 为 0（无法落库）：worker 不开连接，db_id 保持 0 → 回退 finalize 批量落库
    var slot: ?db_mod.Db = null;
    job.session_id_num = 0;
    try std.testing.expect(ensureWorkerDb(job, &slot) == null);
    try std.testing.expect(slot == null);
    job.session_id_num = sid;
    try std.testing.expect(ensureWorkerDb(job, &slot) != null);
    if (slot) |*d| d.deinit();
}

test "排队压缩：生成中入队去重、间隙强制压、无内容可压时提示" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18125.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18125)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_queued_compact.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_queued_compact.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_queued_compact.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_queued_compact.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_queued_compact.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.compact_buf.deinit(alloc);
        state.compact_reasoning_buf.deinit(alloc);
    }

    _ = state.config.appendProvider(alloc, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18125/v1",
    });
    state.config.setCurrentProvider(alloc, "mock");
    state.config.setCurrentModel(alloc, "mock-model");

    const sid = try state.db.?.createSession("");
    state.session_id = sid;

    // 生成中（模拟 isStreaming = true）按 /compact：应入队并提示，不启动压缩
    state.setStreamStatus(.running);
    state.startCompaction(0);
    try std.testing.expect(state.compact_queued.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), state.compact_status.load(.acquire));

    // 连续第二次触发：不重复入队（提示仍是"已排队"，状态不变）
    state.startCompaction(0);
    try std.testing.expect(state.compact_queued.load(.acquire));
    try std.testing.expectEqual(@as(u8, 0), state.compact_status.load(.acquire));

    // 已有排队请求时再按 /compact 30000：保留窗口按最新指令覆盖
    try std.testing.expectEqual(@as(usize, 0), state.compact_queued_keep.load(.acquire));
    state.startCompaction(30_000);
    try std.testing.expectEqual(@as(usize, 30_000), state.compact_queued_keep.load(.acquire));
    try std.testing.expect(state.compact_queued.load(.acquire));

    // 间隙里的一次性压缩正在流式执行时按 /compact：不入队（不谎称"已排队"）
    state.compact_queued.store(false, .release);
    state.compact_live_running.store(true, .release);
    state.startCompaction(0);
    try std.testing.expect(!state.compact_queued.load(.acquire));
    state.compact_live_running.store(false, .release);

    // 重新排队（后续步骤验证间隙执行）
    state.startCompaction(0);
    try std.testing.expect(state.compact_queued.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), state.compact_queued_keep.load(.acquire));

    // 工具轮间隙：worker swap 取走排队请求 → 强制压缩（不管阈值）
    const job = try alloc.create(StreamJob);
    defer {
        job.arena.deinit();
        alloc.destroy(job);
    }
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "mock-model",
        .endpoint = "http://127.0.0.1:18125/v1",
        .api_key = "x",
        .provider_name = "mock",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
        .auto_compact_pct = 0, // 自动压缩关闭：证明是排队请求（force）在起作用
        .context_window = 1_000_000,
        .keep_recent_tokens = 100,
    };
    const arena = job.arena.allocator();
    var hist = std.ArrayListUnmanaged(ai.Message).empty;
    try hist.append(arena, .{ .role = "system", .content = try arena.dupe(u8, system_prompt) });
    {
        // 直接落库并构造带 db_id 的历史条目（模拟 worker 已实时落库）
        const txt_u = try arena.dupe(u8, repeatBytes("AAAA", 2000));
        const row_u = state.persistMessage(.{ .role = "user", .content = txt_u });
        try hist.append(arena, .{ .role = "user", .content = txt_u, .db_id = row_u });
        const txt_a = try arena.dupe(u8, repeatBytes("BBBB", 2000));
        const row_a = state.persistMessage(.{ .role = "assistant", .content = txt_a });
        try hist.append(arena, .{ .role = "assistant", .content = txt_a, .db_id = row_a });
        const txt_u2 = try arena.dupe(u8, repeatBytes("CCCC", 500));
        const row_u2 = state.persistMessage(.{ .role = "user", .content = txt_u2 });
        try hist.append(arena, .{ .role = "user", .content = txt_u2, .db_id = row_u2 });
    }
    job.history = try hist.toOwnedSlice(arena);

    // 模拟 worker 循环里的分支：swap 取走排队标记并强制压缩
    const manual_queued = state.compact_queued.swap(false, .acquire);
    try std.testing.expect(manual_queued);
    try std.testing.expect(!state.compact_queued.load(.acquire));
    try std.testing.expect(compactJobHistory(job, &state.db.?, manual_queued, 0));
    try std.testing.expect(job.compacted_midturn);
    // 被摘要的是保留区之前的消息（AAAA/BBBB 两条）；CCCC 按 keep 窗口保留
    try std.testing.expectEqual(@as(usize, 2), job.app.compact_live_summarized);
    state.pumpCompaction(); // 收尾显示

    // 再排队一次：此时保留区内已无可摘要内容 → 不发请求，只出一个 toast 事件
    try std.testing.expect(!compactJobHistory(job, &state.db.?, true, 0));
    {
        state.stream_mutex.lockUncancelable(io);
        defer state.stream_mutex.unlock(io);
        var found: ?usize = null;
        for (state.stream_events.items, 0..) |ev, i| {
            if (ev.kind == .toast) found = i;
        }
        try std.testing.expect(found != null);
        try std.testing.expect(std.mem.indexOf(u8, state.stream_events.items[found.?].text, "无需压缩") != null);
        state.clearStreamEventsLocked();
    }
    state.stream_events.deinit(alloc);
}

test "手动压缩：小会话自适应缩小保留窗口（需 mock 18125）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    std.Io.Dir.cwd().access(io, "test/mock_18125.running", .{}) catch return error.SkipZigTest;
    if (!mockServerAlive(io, 18125)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_adaptive.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_adaptive.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_adaptive.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_adaptive.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_adaptive.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.compact_buf.deinit(alloc);

        state.compact_reasoning_buf.deinit(alloc);
    }

    _ = state.config.appendProvider(alloc, .{
        .name = "mock",
        .endpoint = "http://127.0.0.1:18125/v1",
    });
    state.config.setCurrentProvider(alloc, "mock");
    state.config.setCurrentModel(alloc, "mock-model");

    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    const f0 = repeatBytes("F0", 4000);
    const r1 = state.persistMessage(.{ .role = "user", .content = f0 });
    _ = r1;
    const f1 = repeatBytes("F1", 4000);
    _ = state.persistMessage(.{ .role = "assistant", .content = f1 });
    const f2 = repeatBytes("F2", 4000);
    _ = state.persistMessage(.{ .role = "user", .content = f2 });
    const f3 = repeatBytes("F3", 4000);
    _ = state.persistMessage(.{ .role = "assistant", .content = f3 });

    state.loadSessionContent(sid);
    try std.testing.expect((try state.db.?.latestCompaction(sid)) == null);

    // 默认保留 20k 对小会话无内容可压 → 自适应缩小后应压缩成功（异步流式路径）
    state.runCompactCommand(0);
    var guard: usize = 0;
    while (state.compact_status.load(.acquire) != 0 and guard < 1000) : (guard += 1) {
        state.pumpCompaction();
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u8, 0), state.compact_status.load(.acquire));
    try std.testing.expect((try state.db.?.latestCompaction(sid)) != null);

    // 流式摘要：完成提示（含“N 条消息已摘要”）+ 正文含 MOCK_SUMMARY
    var head_idx: ?usize = null;
    for (state.messages.items, 0..) |m, i| {
        if (std.mem.indexOf(u8, m.content, "上下文已压缩") != null) head_idx = i;
    }
    try std.testing.expect(head_idx != null);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[head_idx.?].content, "已摘要") != null);
    try std.testing.expect(head_idx.? + 1 < state.messages.items.len);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[head_idx.? + 1].content, "MOCK_SUMMARY") != null);
}

test "历史往返一致：落库重读后的请求体与实时逐字节相同" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const db_path = "skynet_test_roundtrip.db";
    const wal_path = "skynet_test_roundtrip.db-wal";
    const shm_path = "skynet_test_roundtrip.db-shm";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, wal_path) catch {};
        Io.Dir.cwd().deleteFile(io, shm_path) catch {};
    }

    var db = try db_mod.Db.openFile(std.testing.allocator, io, db_path);
    defer db.deinit();
    const sid = try db.createSession("");

    // ── 实时状态：按 finalizeStream 的成对路径（insertMessage + appendHistoryMessage）──
    var live = AppState{};
    live.io = io;
    live.allocator = std.testing.allocator;
    live.session_id = sid;
    defer {
        for (live.history.items) |m| freeMessage(std.testing.allocator, m);
        live.history.deinit(std.testing.allocator);
        for (live.messages.items) |m| live.freeDisplayMessage(m);
        live.messages.deinit(std.testing.allocator);
    }

    live.appendHistory("system", system_prompt);

    // user：前后空格、tab、行尾空格
    const user_text = " 看下 a b\tc  ";
    _ = try db.insertMessage(.{ .session_id = sid, .role = "user", .content = user_text });
    live.appendHistory("user", user_text);

    // assistant + tool_calls（arguments 含空格/转义/中文）
    const calls = [_]ai.ToolCall{.{
        .id = "call_1",
        .name = "read",
        .arguments = "{\"path\": \"src/a b.zig\", \"note\": \"含 \\\"引号\\\"  和空格\"}",
    }};
    const calls_json = try toolCallsToJson(std.testing.allocator, &calls);
    defer std.testing.allocator.free(calls_json);
    const asst_text = "读一下 \n\n 这个文件。";
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = asst_text,
        .tool_calls = calls_json,
        .reasoning = "思考内容只落库不进历史",
        .reasoning_ms = 123,
    });
    live.appendHistoryMessage(.{ .role = "assistant", .content = asst_text, .tool_calls = &calls });

    // tool：非法 UTF-8（GBK 字节）+ CRLF + 行尾空格 + 末尾换行
    const tool_text = "输出开头\r\n行尾空格   \nGBK:\xB7\xA1 结束\n";
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = tool_text,
        .tool_call_id = "call_1",
        .tool_name = "read",
    });
    live.appendHistoryMessage(.{ .role = "tool", .content = tool_text, .tool_call_id = "call_1" });

    // 纯工具调用轮：正文与思考均为空（工具循环中的常见形状）。
    // 两条路径都必须把它以 content="" 入历史（序列化为 "content": null），
    // 否则请求体出现差异会让该轮之后的缓存全部失效
    const calls2 = [_]ai.ToolCall{.{
        .id = "call_2",
        .name = "bash",
        .arguments = "{\"command\":\"echo hi\"}",
    }};
    const calls2_json = try toolCallsToJson(std.testing.allocator, &calls2);
    defer std.testing.allocator.free(calls2_json);
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = calls2_json,
    });
    live.appendHistoryMessage(.{ .role = "assistant", .content = "", .tool_calls = &calls2 });

    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "hi\n",
        .tool_call_id = "call_2",
        .tool_name = "bash",
    });
    live.appendHistoryMessage(.{ .role = "tool", .content = "hi\n", .tool_call_id = "call_2" });

    // 第二个 user
    _ = try db.insertMessage(.{ .session_id = sid, .role = "user", .content = "继续" });
    live.appendHistory("user", "继续");

    // ── 重读：全新状态从 DB 恢复 ──
    var reloaded = AppState{};
    reloaded.io = io;
    reloaded.allocator = std.testing.allocator;
    reloaded.session_id = sid;
    defer {
        for (reloaded.history.items) |m| freeMessage(std.testing.allocator, m);
        reloaded.history.deinit(std.testing.allocator);
        for (reloaded.messages.items) |m| reloaded.freeDisplayMessage(m);
        reloaded.messages.deinit(std.testing.allocator);
    }
    reloaded.applyLoadedMessages(try db.loadMessages(sid), true);

    try std.testing.expectEqual(live.history.items.len, reloaded.history.items.len);

    // 空正文纯工具调用轮必须保留在历史里（而非被丢弃），且形态一致
    var empty_round_live = false;
    var empty_round_reload = false;
    for (live.history.items) |m| {
        if (std.mem.eql(u8, m.role, "assistant") and m.content.len == 0 and m.tool_calls != null) empty_round_live = true;
    }
    for (reloaded.history.items) |m| {
        if (std.mem.eql(u8, m.role, "assistant") and m.content.len == 0 and m.tool_calls != null) empty_round_reload = true;
    }
    try std.testing.expect(empty_round_live);
    try std.testing.expect(empty_round_reload);

    // 会话路由标识确定性一致（跨重启缓存亲和的前提）
    try std.testing.expectEqualStrings(live.sessionUuid(), reloaded.sessionUuid());

    // 请求体逐字节相同（含 tool_calls、工具输出清洗结果）
    var schemas: [tools_mod.tool_defs.len]ai.ToolSchema = undefined;
    for (tools_mod.tool_defs, 0..) |d, i| {
        schemas[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
    }
    const live_body = try ai.buildRequestBody(std.testing.allocator, "m", live.history.items, &schemas, live.sessionUuid(), .{
        .cache_key = true,
        .retention = .short,
    });
    defer std.testing.allocator.free(live_body);
    const reload_body = try ai.buildRequestBody(std.testing.allocator, "m", reloaded.history.items, &schemas, reloaded.sessionUuid(), .{
        .cache_key = true,
        .retention = .short,
    });
    defer std.testing.allocator.free(reload_body);
    try std.testing.expectEqualStrings(live_body, reload_body);
}

test "思考强度：选单、设置与候选" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.config.deinit(std.testing.allocator);
    }

    // 档位合法性（放宽后：xhigh/minimal/medium 也合法）
    try std.testing.expect(isThinkingLevel("max") and isThinkingLevel("low"));
    try std.testing.expect(isThinkingLevel("xhigh") and isThinkingLevel("medium"));
    try std.testing.expect(!isThinkingLevel("bogus"));

    // 表驱动档位：已知模型命中能力表；未知模型给全集
    const info_known = thinkingInfoFor(&state.config, "opencode-go", "deepseek-v4.1-flash");
    try std.testing.expect(info_known.known);
    try std.testing.expect(info_known.levels.len >= 3); // off + 至少 low/high
    const info_unknown = thinkingInfoFor(&state.config, "some-provider", "no-such-model");
    try std.testing.expect(!info_unknown.known);
    try std.testing.expectEqual(@as(usize, 7), info_unknown.levels.len); // off+minimal+low+medium+high+xhigh+max

    // 钳制：mimo-v2.6-flash 无 max → 降到 high；未知模型放行
    try std.testing.expectEqualStrings("high", clampThinking(&state.config, "opencode-go", "mimo-v2.6-flash", "max"));
    try std.testing.expectEqualStrings("max", clampThinking(&state.config, "some-provider", "no-such-model", "max"));
    // 支持 max 的模型原样保留
    try std.testing.expectEqualStrings("max", clampThinking(&state.config, "opencode-go", "deepseek-v4.1-flash", "max"));

    // 默认档位解析：全局 max 对 mimo（无 max）→ 该模型最高档 high（显示与发送一致）
    try std.testing.expectEqualStrings("high", resolveDefaultThinking(&state.config, "opencode-go", "mimo-v2.6-flash", "max"));
    // 全局档位在模型可用集内 → 原样
    try std.testing.expectEqualStrings("max", resolveDefaultThinking(&state.config, "opencode-go", "deepseek-v4.1-flash", "max"));
    try std.testing.expectEqualStrings("low", resolveDefaultThinking(&state.config, "opencode-go", "mimo-v2.6-flash", "low"));
    // 未知模型原样放行；空全局值保持空
    try std.testing.expectEqualStrings("max", resolveDefaultThinking(&state.config, "some-provider", "no-such-model", "max"));
    try std.testing.expectEqualStrings("", resolveDefaultThinking(&state.config, "opencode-go", "mimo-v2.6-flash", ""));
    // 每模型记忆优先于全局默认（currentThinkingEx 链路）
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "mimo-v2.6-flash");
    state.config.setThinking(std.testing.allocator, "max");
    state.config.setThinkingFor(std.testing.allocator, "", "mimo-v2.6-flash", "low");
    const choice = state.currentThinkingEx();
    try std.testing.expect(choice.explicit);
    try std.testing.expectEqualStrings("low", choice.level);

    // 选单：从帮助菜单进入，光标定位到当前值；Esc 返回
    state.config.setCurrentProvider(std.testing.allocator, "mock");
    state.config.setCurrentModel(std.testing.allocator, "deepseek-v4.1-flash");
    // provider 无预设（preset 空）→ 模型名全局唯一才命中；deepseek-v4.1-flash 出现在多 provider
    // → 按未知处理（7 项）；全局 max 原样解析 → 光标定位到 max（index 6）
    state.openThinkingSelect(.help_select);
    try std.testing.expectEqual(Mode.thinking_select, state.mode);
    try std.testing.expectEqual(@as(usize, 6), state.thinking_select_index);
    state.handleThinkingSelectKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.help_select, state.mode);

    // 应用（不落盘）：每模型记忆 + 右上角悬浮通知，不往聊天区刷消息
    state.applyThinking("high", false);
    try std.testing.expectEqualStrings("high", state.config.thinkingFor("", "deepseek-v4.1-flash"));
    try std.testing.expect(state.messages.items.len == 0);
    try std.testing.expect(std.mem.indexOf(u8, state.toast[0..state.toast_len], "思考强度: high") != null);
}

test "设置页：打开/导航跳过组标题/循环与即时保存" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.proxy_probe_enabled = false; // 测试不启动真实网络探测线程
    defer state.config.deinit(std.testing.allocator);
    defer {
        state.freeAllProxyEnvs();
    }

    // 隔离持久化：把“即时保存”重定向到 tmp/，避免写到仓库根目录的 config.json（测试污染）
    // 先删除上次运行留下的文件，保证测试可重复
    std.Io.Dir.cwd().deleteFile(io, "tmp/test_settings_config.json") catch {};
    state.config.loadFile(io, std.testing.allocator, "tmp/test_settings_config.json", false);

    state.openSettings(null);
    try std.testing.expectEqual(Mode.settings, state.mode);
    try std.testing.expectEqual(@as(usize, 1), state.settings_index); // 跳过组标题 → 首个可选项

    // 开关：自动压缩
    state.settings_index = 4;
    try std.testing.expectEqual(SettingId.auto_compact, settings_layout[4].id.?);
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expect(!state.config.auto_compact);
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expect(state.config.auto_compact);

    // 档位循环：压缩时思考档 follow → off（行下标随新增行后移）
    state.settings_index = 7;
    state.handleSettingsKey(.{ .code = .right });
    try std.testing.expectEqualStrings("off", state.config.compaction_thinking);

    // 档位循环（←→）：自动压缩阈值 85 → 70（wrap；预设 70/80/85）
    state.settings_index = 5;
    state.handleSettingsKey(.{ .code = .right });
    try std.testing.expectEqual(@as(u64, 70), state.config.auto_compact_pct);

    // 数值键盘输入：Enter 进入编辑，"75%" → 75；Esc 取消不改值
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expect(state.settings_edit);
    try std.testing.expectEqualStrings("70", state.settings_edit_buf[0..state.settings_edit_len]); // 预填
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    for ("75%") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expect(!state.settings_edit);
    try std.testing.expectEqual(@as(u64, 75), state.config.auto_compact_pct);
    state.handleSettingsKey(.{ .code = .enter });
    for ("9") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .esc });
    try std.testing.expectEqual(@as(u64, 75), state.config.auto_compact_pct);

    // 保留窗口键盘输入："0.5k" → 500，且本会话立即生效
    state.settings_index = 6;
    state.handleSettingsKey(.{ .code = .enter });
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    for ("0.5k") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 500), state.config.keep_recent_tokens);
    try std.testing.expectEqual(@as(usize, 500), state.keep_recent_tokens);

    // 阈值钳制：输入 95% → 85（上限）；输入 1 → 50（下限）
    // 数字行进入编辑时预填当前值 → 先 Ctrl+A 全选再用输入替换
    state.settings_index = 5;
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("75", state.settings_edit_buf[0..state.settings_edit_len]); // 上一段改成了 75
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    for ("95%") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(u64, 85), state.config.auto_compact_pct);
    state.handleSettingsKey(.{ .code = .enter });
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    for ("1") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(u64, 50), state.config.auto_compact_pct);

    // 恢复默认：两关确认 → 全部回默认
    state.settings_index = 19;
    try std.testing.expectEqual(SettingId.restore_defaults, settings_layout[19].id.?);
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqual(Mode.settings_reset_confirm, state.mode);
    try std.testing.expectEqual(@as(u8, 1), state.confirm_stage);
    state.handleSettingsResetConfirmKey(.{ .code = .right }); // 选"是"
    state.handleSettingsResetConfirmKey(.{ .code = .enter }); // 第二关（光标回"否"）
    try std.testing.expectEqual(@as(u8, 2), state.confirm_stage);
    state.handleSettingsResetConfirmKey(.{ .code = .right });
    state.handleSettingsResetConfirmKey(.{ .code = .enter }); // 执行
    try std.testing.expectEqual(Mode.settings, state.mode);
    try std.testing.expectEqual(@as(u64, 85), state.config.auto_compact_pct);
    try std.testing.expectEqual(@as(usize, 20_000), state.config.keep_recent_tokens);
    try std.testing.expectEqual(@as(usize, 20_000), state.keep_recent_tokens);
    try std.testing.expect(!state.config.fold_old_tool_outputs);
    try std.testing.expect(state.config.auto_compact);
    // 代理默认值：预填地址 + AI 关 + 允许工具使用
    try std.testing.expectEqualStrings("127.0.0.1:7890", state.config.proxy_url);
    try std.testing.expect(!state.config.proxy_for_ai);
    try std.testing.expect(!state.config.proxy_allow_tools);
    try std.testing.expect(!state.config.allow_insecure_cert);

    // 导航 wrap 且跳过组标题
    state.settings_index = 1;
    state.settingsMove(-1);
    try std.testing.expectEqual(@as(usize, 19), state.settings_index);
    state.settingsMove(1);
    try std.testing.expectEqual(@as(usize, 1), state.settings_index);

    // 帮助菜单入口：executeHelpCommand("settings") → 打开设置页；Esc 返回帮助菜单
    state.executeHelpCommand("settings");
    try std.testing.expectEqual(Mode.settings, state.mode);
    try std.testing.expectEqual(Mode.help_select, state.menu_parent.?);
    state.handleSettingsKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.help_select, state.mode);
    // 帮助菜单再 Esc → 回主界面
    state.handleHelpSelectKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.normal, state.mode);
}

test "流式显示：思考首块自动展开；正文到达自动折叠（回放）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer state.messages.deinit(std.testing.allocator);
    state.message_wrap_width = 40;

    try state.messages.append(std.testing.allocator, .{ .content = "", .style = .{ .fg = .white } });
    state.streaming_msg_idx = 0;

    state.applyStreamFrame("先想一下", null);
    try std.testing.expect(state.messages.items[0].reasoning != null);
    try std.testing.expect(state.messages.items[0].reasoning_expanded);
    state.applyStreamFrame("，再想一下", null);
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 同帧混合：思考尾段与正文首段合并到达 → 不折叠（修复 2026-10-24 间歇性折叠）
    state.applyStreamFrame("最后想想", "正文到了");
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 之后纯正文帧 → 折叠一次
    state.applyStreamFrame(null, "更多正文");
    try std.testing.expect(!state.messages.items[0].reasoning_expanded);
    defer {
        const m = state.messages.items[0];
        if (m.content.len > 0) std.testing.allocator.free(m.content);
        if (m.reasoning) |r| std.testing.allocator.free(r);
        if (m.md) |md| md_mod.free(std.testing.allocator, md);
    }
}

test "设置页绘制：编辑态文本行不崩溃（回归：cx 累加溢出）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);
    std.Io.Dir.cwd().deleteFile(io, "tmp/test_settings_config.json") catch {};
    state.config.loadFile(io, std.testing.allocator, "tmp/test_settings_config.json", false);

    var buf = try tui.render.Buffer.init(std.testing.allocator, 62, 30);
    defer buf.deinit();
    const area = Rect{ .x = 0, .y = 0, .width = 62, .height = 30 };

    // 选中代理地址行并进入编辑态（预填 + 光标）→ 绘制（曾经在长文本/窄面板下 u16 溢出）
    state.mode = .settings;
    state.settings_index = 15;
    state.settings_edit = true;
    const url = "http://127.0.0.1:7890/very/long/path/segment";
    const n = @min(url.len, state.settings_edit_buf.len);
    @memcpy(state.settings_edit_buf[0..n], url[0..n]);
    state.settings_edit_len = n;
    state.settings_cursor = n;
    state.settings_sel_anchor = 0; // 全选
    drawSettings(&state, area, &buf);

    // 窄面板（值区放不下）也不崩溃
    var buf2 = try tui.render.Buffer.init(std.testing.allocator, 30, 24);
    defer buf2.deinit();
    const area2 = Rect{ .x = 0, .y = 0, .width = 30, .height = 24 };
    drawSettings(&state, area2, &buf2);
}

test "设置页：滚动窗口（选中跟随 / 上下指示）" {
    // 顶部：不滚动；底部有更多
    const w0 = settingsWindow(1, 0, 10);
    try std.testing.expectEqual(@as(usize, 0), w0.start);
    try std.testing.expect(!w0.more_above);
    try std.testing.expect(w0.more_below);
    // 选中超出 → 最小滚动使选中可见
    const w1 = settingsWindow(15, 0, 10);
    try std.testing.expect(w1.more_above);
    try std.testing.expect(w1.start + w1.count > 15);
    // 末尾：无底部指示
    const n = settings_layout.len;
    const w2 = settingsWindow(n - 1, 0, 10);
    try std.testing.expect(!w2.more_below);
    try std.testing.expect(w2.start + w2.count >= n);
    // 向上移动回顶部区域时滚动收缩
    const w3 = settingsWindow(2, w2.start, 10);
    try std.testing.expectEqual(@as(usize, 2), w3.start);
    // 选中第一项时窗口归零（组标题一并露出，不再提示"上面还有 1 项"）
    const w4 = settingsWindow(1, 5, 10);
    try std.testing.expectEqual(@as(usize, 0), w4.start);
    try std.testing.expect(!w4.more_above);
}

test "设置页：代理行（来源循环 / 地址编辑提交 / 两开关）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.proxy_probe_enabled = false; // 测试不启动真实网络探测线程
    defer state.config.deinit(std.testing.allocator);
    defer {
        if (state.ai_env) |m| {
            m.deinit();
            std.testing.allocator.destroy(m);
        }
        if (state.tool_proxy_env) |m| {
            m.deinit();
            std.testing.allocator.destroy(m);
        }
        if (state.tool_env) |m| {
            m.deinit();
            std.testing.allocator.destroy(m);
        }
    }
    std.Io.Dir.cwd().deleteFile(io, "tmp/test_settings_config.json") catch {};
    state.config.loadFile(io, std.testing.allocator, "tmp/test_settings_config.json", false);

    state.openSettings(null);

    // 地址：Enter 编辑（预填当前值 = 默认地址）→ Ctrl+A → 输入 → Enter 提交
    state.settings_index = 14;
    try std.testing.expectEqual(SettingId.proxy_url, settings_layout[14].id.?);
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("127.0.0.1:7890", state.settings_edit_buf[0..state.settings_edit_len]);
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    for ("127.0.0.1:7890") |c| state.handleSettingsKey(.{ .code = .{ .char = c } });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("127.0.0.1:7890", state.config.proxy_url);

    // 再次 Enter 编辑：预填现有值（不清空、不默认全选，光标在末尾）
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("127.0.0.1:7890", state.settings_edit_buf[0..state.settings_edit_len]);
    state.handleSettingsKey(.{ .code = .esc });

    // 编辑态：Ctrl+A 全选 → 粘贴替换 → Enter 提交
    state.handleSettingsKey(.{ .code = .enter }); // 进入编辑
    state.handleSettingsKey(.{ .code = .{ .char = 'a' }, .modifiers = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(?usize, 0), state.settings_sel_anchor);
    try std.testing.expectEqual(@as(usize, state.settings_edit_len), state.settings_cursor);
    try std.testing.expectEqual(@as(usize, 12), state.settingsEditInsert("9.9.9.9:1234")); // 全选替换后插入 12 字节
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("9.9.9.9:1234", state.config.proxy_url);
    // 光标移动 + Delete
    state.handleSettingsKey(.{ .code = .enter }); // 再进入（预填 9.9.9.9:1234）
    state.handleSettingsKey(.{ .code = .home });
    state.handleSettingsKey(.{ .code = .delete });
    state.handleSettingsKey(.{ .code = .enter });
    try std.testing.expectEqualStrings(".9.9.9:1234", state.config.proxy_url);

    // 三个开关：AI 请求经代理 / 允许 AI 使用代理 / 允许抓取证书无效站点
    state.settings_index = 15;
    state.handleSettingsKey(.{ .code = .left }); // off → on
    try std.testing.expect(state.config.proxy_for_ai);
    state.handleSettingsKey(.{ .code = .left }); // → off
    try std.testing.expect(!state.config.proxy_for_ai);
    state.settings_index = 16;
    try std.testing.expect(!state.config.proxy_allow_tools); // 默认关
    state.handleSettingsKey(.{ .code = .left }); // → 开
    try std.testing.expect(state.config.proxy_allow_tools);
    state.handleSettingsKey(.{ .code = .left }); // → 关
    try std.testing.expect(!state.config.proxy_allow_tools);
    state.settings_index = 17;
    try std.testing.expect(!state.config.allow_insecure_cert); // 默认关
    state.handleSettingsKey(.{ .code = .left }); // → 开
    try std.testing.expect(state.config.allow_insecure_cert);

    // 持久化落盘（tmp/）
    const saved = std.Io.Dir.cwd().readFileAlloc(io, "tmp/test_settings_config.json", std.testing.allocator, .limited(1 << 20)) catch "";
    defer if (saved.len > 0) std.testing.allocator.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"proxy\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, ".9.9.9:1234") != null); // 编辑后的最终值已落盘
}

test "设置页：代理地址标签显示探测状态" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);
    var buf: [64]u8 = undefined;

    state.proxy_probe_state = .unset;
    try std.testing.expectEqualStrings("代理地址（未设）", settingLabelText(&state, .proxy_url, &buf));
    state.proxy_probe_state = .invalid;
    try std.testing.expectEqualStrings("代理地址（无效）", settingLabelText(&state, .proxy_url, &buf));
    state.proxy_probe_state = .checking;
    try std.testing.expectEqualStrings("代理地址（检测中）", settingLabelText(&state, .proxy_url, &buf));
    state.proxy_probe_state = .ok;
    state.proxy_probe_ms = 12;
    try std.testing.expectEqualStrings("代理地址（12ms）", settingLabelText(&state, .proxy_url, &buf));
    state.proxy_probe_state = .timeout;
    try std.testing.expectEqualStrings("代理地址（超时）", settingLabelText(&state, .proxy_url, &buf));
    state.proxy_probe_state = .failed;
    try std.testing.expectEqualStrings("代理地址（失败）", settingLabelText(&state, .proxy_url, &buf));

    // 其他设置标签不受影响
    try std.testing.expectEqualStrings("自动压缩", settingLabelText(&state, .auto_compact, &buf));
}

test "代理探测：解析代理地址为 host/port" {
    var hb: [254]u8 = undefined;
    var ub: [300]u8 = undefined;
    var t = parseProxyProbeTarget("127.0.0.1:7890", &hb, &ub).?;
    try std.testing.expectEqualStrings("127.0.0.1", t.host);
    try std.testing.expectEqual(@as(u16, 7890), t.port);
    t = parseProxyProbeTarget("http://proxy.example:8080", &hb, &ub).?;
    try std.testing.expectEqualStrings("proxy.example", t.host);
    try std.testing.expectEqual(@as(u16, 8080), t.port);
    t = parseProxyProbeTarget("https://[::1]:8443", &hb, &ub).?;
    try std.testing.expectEqualStrings("::1", t.host);
    try std.testing.expectEqual(@as(u16, 8443), t.port);
    t = parseProxyProbeTarget("socks5://127.0.0.1", &hb, &ub).?;
    try std.testing.expectEqual(@as(u16, 1080), t.port);
    try std.testing.expect(parseProxyProbeTarget("ftp://x:1", &hb, &ub) == null);
    try std.testing.expect(parseProxyProbeTarget("http://:80", &hb, &ub) == null);
}

test "代理探测：未设置/无效地址不启动后台线程" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);

    state.startProxyProbe(); // 空地址 + 无环境变量
    try std.testing.expectEqual(ProxyProbeState.unset, state.proxy_probe_state);
    try std.testing.expect(state.proxy_probe_job == null);

    state.config.setProxyUrl(std.testing.allocator, "ftp://bad:1");
    state.startProxyProbe();
    try std.testing.expectEqual(ProxyProbeState.invalid, state.proxy_probe_state);
    try std.testing.expect(state.proxy_probe_job == null);
}

test "代理探测：本地监听端口返回延迟（异步探测）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);
    defer state.releaseProxyProbe();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "127.0.0.1:{d}", .{port});
    state.config.setProxyUrl(std.testing.allocator, url);
    state.startProxyProbe();
    try std.testing.expectEqual(ProxyProbeState.checking, state.proxy_probe_state);

    var guard: usize = 0;
    while (state.proxy_probe_state == .checking and guard < 400) : (guard += 1) {
        state.pollProxyProbe();
        if (state.proxy_probe_state != .checking) break;
        Io.sleep(io, Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(ProxyProbeState.ok, state.proxy_probe_state);
    try std.testing.expect(state.proxy_probe_ms >= 0);
    state.releaseProxyProbe();
}

test "思考块 auto（硬编码）：思考时展开，正文开始时折叠" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 思考开始：自动展开（流式显示）
    state.appendStreamReasoning("先想一想");
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 用户中途手动折叠再展开：不影响随后的自动折叠
    toggleThought(&state, 0);
    try std.testing.expect(!state.messages.items[0].reasoning_expanded);
    toggleThought(&state, 0);
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 同帧混合（思考+正文一起到，网关缓冲的典型形态）：保持展开
    state.applyStreamFrame("最后一段思考", "首帧正文");
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 下一帧纯正文：思考结束 → 折叠（即使中途手动展开过）
    state.applyStreamFrame(null, "正文来了");
    try std.testing.expect(!state.messages.items[0].reasoning_expanded);

    // 折叠发生在思考结束时，此后手动展开保持不被夺回
    toggleThought(&state, 0);
    try std.testing.expect(state.messages.items[0].reasoning_expanded);
    state.applyStreamFrame(null, "更多正文");
    try std.testing.expect(state.messages.items[0].reasoning_expanded);
}

test "思考块 auto（硬编码）：工具轮（无正文）在回合结束时折叠" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 只有思考、没有正文的工具轮：思考中保持展开
    state.appendStreamReasoning("先看看文件");
    try std.testing.expect(state.messages.items[0].reasoning_expanded);

    // 回合结束（turn_end / 工具阶段开始）：自动折叠
    state.closeCurrentTurn();
    try std.testing.expect(!state.messages.items[0].reasoning_expanded);

    // 工具块追加不影响折叠状态
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"echo hi\"}", .shell));
    try std.testing.expect(state.appendToolBlockBody(.shell, "hi", false));
    try std.testing.expect(!state.messages.items[0].reasoning_expanded);

    // 最终回答只有思考（无正文）时，收尾也要折叠
    state.appendStreamReasoning("收尾思考");
    try std.testing.expect(state.messages.items[2].reasoning_expanded);
    state.finalizeStream(null);
    try std.testing.expect(!state.messages.items[2].reasoning_expanded);
}

test "重启恢复：纯工具调用轮不产生空消息（工具间隔为一行）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 60;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
    }

    // 真实序列：思考+read 轮 / 纯工具调用轮（无正文无思考）+edit / 纯工具调用轮+bash
    const rows = [_]db_mod.MessageRow{
        .{ .id = 1, .role = "user", .content = "改代码" },
        .{ .id = 2, .role = "assistant", .content = "", .reasoning = "先看看", .reasoning_ms = 800, .tool_calls = "[{\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}]" },
        .{ .id = 3, .role = "tool", .content = "file body", .tool_call_id = "c1", .tool_name = "read" },
        .{ .id = 4, .role = "assistant", .content = "", .tool_calls = "[{\"id\":\"c2\",\"name\":\"edit\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}]" },
        .{ .id = 5, .role = "tool", .content = "Successfully replaced 1 block(s)", .tool_call_id = "c2", .tool_name = "edit", .tool_display = "  1 - old\n  1 + new" },
        .{ .id = 6, .role = "assistant", .content = "", .tool_calls = "[{\"id\":\"c3\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"zig build\\\"}\"}]" },
        .{ .id = 7, .role = "tool", .content = "ok\n", .tool_call_id = "c3", .tool_name = "bash" },
    };
    state.applyLoadedMessagesWithCheckpoint(&rows, null, &.{}, true, true);

    // 恢复出的显示消息：user / 思考 / read行 / edit块 / bash块（无空消息）
    try std.testing.expectEqual(@as(usize, 5), state.messages.items.len);
    for (state.messages.items) |m| {
        try std.testing.expect(m.content.len > 0 or m.reasoning != null);
        try std.testing.expect(messageRowCount(m, 60) > 0);
    }
    try std.testing.expect(state.messages.items[1].reasoning != null);
    try std.testing.expectEqual(ToolBlockKind.diff, state.messages.items[3].tool_block.?);
    try std.testing.expectEqual(ToolBlockKind.shell, state.messages.items[4].tool_block.?);

    // 渲染：Read 行与 Edit 块之间、Edit 与 bash 块之间恰好各一个空行
    var buf = try tui.render.Buffer.init(std.testing.allocator, 60, 24);
    defer buf.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 60, .height = 24 }, &buf);

    // 布局：r0 用户 / r1 空 / r2 Thought头 / r3 空 / r4 Read行 / r5 空 /
    //       r6 Edit头 / r7-r8 diff / r9 空 / r10 bash头 / r11 输出
    try std.testing.expectEqual(@as(u21, 'T'), buf.get(2, 2).?.char); // "> Thought"
    try std.testing.expectEqual(@as(u21, 'R'), buf.get(3, 4).?.char); // "→ Read"（→ 占 2 列）
    try std.testing.expectEqual(@as(u21, '←'), buf.get(0, 6).?.char); // "← Edit"
    try std.testing.expectEqual(@as(u21, '$'), buf.get(0, 10).?.char); // "$ zig build"
    for ([_]u16{ 1, 3, 5, 9 }) |blank_y| {
        for (0..60) |x| {
            const cell = buf.get(@intCast(x), blank_y).?;
            try std.testing.expect(cell.char == ' ' or cell.char == 0);
        }
    }
}

test "行数缓存：命中、自动失效（内容/宽度/展开）与显式失效" {
    const alloc = std.testing.allocator;
    var msg = Message{ .content = try alloc.dupe(u8, "aaaaaaaaaa\naaaaaaaaaa"), .style = .{} };
    defer alloc.free(msg.content);

    // 首次计算并填充缓存；再次调用为命中（返回同一值，键已记录）
    const first = messageRowCountCached(&msg, 10);
    try std.testing.expectEqual(messageRowCount(msg, 10), first);
    try std.testing.expectEqual(@as(usize, 10), msg.row_count_width);
    try std.testing.expectEqual(first, messageRowCountCached(&msg, 10));

    // 宽度变化 → 键不匹配 → 重算
    _ = messageRowCountCached(&msg, 40);
    try std.testing.expectEqual(@as(usize, 40), msg.row_count_width);

    // 等长内容替换：setContent 接管所有权并**无条件**失效（等长也不会漏）。
    // 新旧内容等长（21 字节）但行数不同：2 行（带换行）vs 3 行（无换行，宽 10 折行）
    const same_len = try alloc.dupe(u8, "aaaaaaaaaaaaaaaaaaaaa");
    msg.setContent(alloc, same_len);
    const recomputed = messageRowCountCached(&msg, 10);
    try std.testing.expectEqual(@as(usize, 3), recomputed);
    try std.testing.expectEqual(messageRowCount(msg, 10), recomputed);

    // 内容增长（字节数变化）→ 自动失效（setContent 同样无条件失效）
    const grown = try alloc.dupe(u8, "aaaaaaaaaaaaaaaaaaaaa\nmore");
    msg.setContent(alloc, grown);
    const grown_rows = messageRowCountCached(&msg, 10);
    try std.testing.expectEqual(messageRowCount(msg, 10), grown_rows);
    try std.testing.expect(grown_rows > recomputed);

    // 思考展开态变化 → 自动失效（键含展开态）
    msg.reasoning = try alloc.dupe(u8, "think think think think think");
    defer alloc.free(msg.reasoning.?);
    const collapsed = messageRowCountCached(&msg, 10);
    msg.reasoning_expanded = true;
    const expanded = messageRowCountCached(&msg, 10);
    try std.testing.expect(expanded > collapsed);
    try std.testing.expectEqual(messageRowCount(msg, 10), expanded);
}

test "窗口化：卸载后行数保持，重载后内容与行数一致（含工具块/思考/用户消息）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_window.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
    }

    // 造三条不同类型的历史消息：assistant（正文+思考）、tool 块、user
    const assistant_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "正文内容 here\n第二行",
        .reasoning = repeatBytes("思考内容", 20),
        .reasoning_ms = 1234,
    });
    const tool_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "tool output line1\nline2\nline3",
        .tool_call_id = "c1",
        .tool_name = "bash",
    });
    const user_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "user",
        .content = "用户消息",
    });

    state.applyLoadedMessages(try state.db.?.loadMessages(sid), true);
    try std.testing.expectEqual(@as(usize, 3), state.messages.items.len);

    // 记录原始状态
    const width: usize = 40;
    var rows_before: [3]usize = undefined;
    for (state.messages.items, 0..) |*m, i| rows_before[i] = messageRowCountCached(m, width);

    // 卸载全部（模拟滚动到远处）
    for (state.messages.items) |*m| state.unloadMessage(m, width);
    for (state.messages.items, 0..) |*m, i| {
        try std.testing.expect(!m.content_loaded);
        try std.testing.expectEqual(@as(usize, 0), m.content.len);
        try std.testing.expect(m.reasoning == null);
        try std.testing.expect(m.md == null);
        // 行数保持（滚动定位依赖它）
        try std.testing.expectEqual(rows_before[i], messageRowCountCached(m, width));
    }

    // 重载：内容与行数恢复一致
    for (state.messages.items) |*m| {
        try std.testing.expect(state.reloadMessage(m, width));
        try std.testing.expect(m.content_loaded);
    }
    try std.testing.expectEqualStrings("正文内容 here\n第二行", state.messages.items[0].content);
    try std.testing.expectEqualStrings(repeatBytes("思考内容", 20), state.messages.items[0].reasoning.?);
    try std.testing.expect(state.messages.items[0].md != null);
    try std.testing.expectEqualStrings("用户消息", state.messages.items[2].content);
    // 工具块：重载后含标题 + 正文（capBlockBody 后的形态）
    try std.testing.expect(state.messages.items[1].tool_block != null);
    try std.testing.expect(std.mem.indexOf(u8, state.messages.items[1].content, "line1") != null);
    for (state.messages.items, 0..) |*m, i| {
        try std.testing.expectEqual(rows_before[i], messageRowCountCached(m, width));
    }

    // 未加载的消息不参与卸载（实时消息 db_id=0 永不卸载）
    var live_msg = Message{ .content = try alloc.dupe(u8, "live"), .style = .{} };
    defer alloc.free(live_msg.content);
    state.unloadMessage(&live_msg, width);
    try std.testing.expect(live_msg.content_loaded);

    // db_id 键正确性（重载按 id 精确取行）
    try std.testing.expectEqual(assistant_id, state.messages.items[0].db_id);
    try std.testing.expectEqual(tool_id, state.messages.items[1].db_id);
    try std.testing.expectEqual(user_id, state.messages.items[2].db_id);
}

test "绘制跳过：视口之上的消息不逐行走，滚动位置正确" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 5 条消息各 3 行（总行数 = 15 + 4 个间隔 = 19），行文本唯一便于定位
    for (0..5) |i| {
        var b: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&b, "msg{d}\nmsg{d}b\nmsg{d}c", .{ i, i, i });
        state.addMessage(text, .{});
    }
    state.message_wrap_width = 40;

    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 8);
    defer buf.deinit();
    var line: [160]u8 = undefined;

    // 锚点定位：msg2 的第二行 "msg2b" 作为视口首行（上滚 9 行的等价位置）
    state.anchor_msg = 2;
    state.anchor_row = 1;
    state.follow_tail = false;
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 8 }, &buf);
    renderRowText(&buf, &line);
    const top = std.mem.trimEnd(u8, &line, " ");
    try std.testing.expect(std.mem.startsWith(u8, top, "msg2b"));

    // 贴底（跟随态）→ 尾部视口：8 行高，总 19 行 → 首行在 msg3 附近
    state.follow_tail = true;
    buf.clear();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 8 }, &buf);
    var row1: [160]u8 = undefined;
    for (0..40) |x| {
        const cell = buf.get(@intCast(x), 1).?;
        row1[x] = if (cell.char < 128) @intCast(cell.char) else '?';
    }
    const r1 = std.mem.trimEnd(u8, &row1, " ");
    try std.testing.expect(std.mem.startsWith(u8, r1, "msg3"));
}

test "思考块间距：无正文时不多留空行（与消息间隔不叠加成两行）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    const reason = try std.testing.allocator.dupe(u8, "想一想");
    // 只有思考（工具轮的 assistant 消息）：折叠 = 头 1 行，不留正文空行
    try state.messages.append(std.testing.allocator, .{ .content = "", .style = .{}, .reasoning = reason });
    try std.testing.expectEqual(@as(usize, 1), messageRowCount(state.messages.items[0], 40));

    // 展开：头 1 + 空行 1 + 思考 1 行（仍不留正文空行）
    state.messages.items[0].reasoning_expanded = true;
    try std.testing.expectEqual(@as(usize, 3), messageRowCount(state.messages.items[0], 40));
    state.messages.items[0].reasoning_expanded = false;

    // 渲染：思考头 → 空行 1 → 工具块标题（旧实现这里会多出第二个空行）
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"echo hi\"}", .shell));

    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 4);
    defer buf.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 4 }, &buf);

    // 行 0："> Thought: ..."；行 1：空行；行 2：工具块标题 "$ echo hi"
    try std.testing.expectEqual(@as(u21, 'T'), buf.get(2, 0).?.char);
    for (0..40) |x| {
        const cell = buf.get(@intCast(x), 1).?;
        try std.testing.expect(cell.char == ' ' or cell.char == 0);
    }
    try std.testing.expectEqual(@as(u21, '$'), buf.get(0, 2).?.char);

    // 思考 + 正文：头 1 + 正文前空行 1 + 正文 1
    const r2 = try std.testing.allocator.dupe(u8, "想一想");
    const c2 = try std.testing.allocator.dupe(u8, "正文");
    try state.messages.append(std.testing.allocator, .{ .content = c2, .style = .{}, .reasoning = r2 });
    try std.testing.expectEqual(@as(usize, 3), messageRowCount(state.messages.items[2], 40));

    // 布局：思考头 r0 / 空行 r1 / 工具块 r2 / 空行 r3 / 思考头 r4 / 空行 r5 / 正文 r6
    var buf2 = try tui.render.Buffer.init(std.testing.allocator, 40, 8);
    defer buf2.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 8 }, &buf2);
    try std.testing.expectEqual(@as(u21, 'T'), buf2.get(2, 4).?.char);
    for (0..40) |x| {
        const cell = buf2.get(@intCast(x), 5).?;
        try std.testing.expect(cell.char == ' ' or cell.char == 0);
    }
    try std.testing.expectEqual(@as(u21, '正'), buf2.get(0, 6).?.char);
}

test "usage 锚点：估算 = 真实 usage + 其后增量；历史重建后失效" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
    }

    try std.testing.expect(state.usage_anchor_len == null);
    state.appendHistory("system", "sys");
    state.appendHistory("user", "第一问");

    // 无锚点：纯估算（会低估中文密集内容）
    const pure = state.estimateRequestTokens();

    // 模拟一轮真实 usage（服务端计数）后设置锚点
    state.context_usage = .{ .input_tokens = 20_000, .output_tokens = 500, .cached_tokens = 19_000 };
    state.usage_anchor_tokens = 20_500;
    state.usage_anchor_len = state.history.items.len;

    // 锚定估算 = 20500 + 新增消息的估算增量
    state.appendHistory("user", repeatBytes("x", 400)); // 400B ≈ 100 tokens
    const anchored = state.estimateRequestTokens();
    try std.testing.expectEqual(@as(usize, 20_500 + 100), anchored);
    try std.testing.expect(anchored > pure);

    // 变量变化：任意新增消息只按增量估算，锚点不变
    state.appendHistory("assistant", repeatBytes("y", 40)); // 40B = 10 tokens
    try std.testing.expectEqual(@as(usize, 20_500 + 100 + 10), state.estimateRequestTokens());

    // 历史重建（clearHistory / 加载 / 新建会话）→ 锚点失效，回退纯估算
    state.clearHistory();
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expectEqual(@as(u64, 0), state.usage_anchor_tokens);

    // worker 侧：job 锚点优先于纯估算（工具循环中途压缩的阈值判定）
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var dummy_state = AppState{};
    dummy_state.allocator = std.testing.allocator;
    var msgs = [_]ai.Message{
        .{ .role = "system", .content = "sys" },
        .{ .role = "user", .content = repeatBytes("x", 400) },
    };
    var job = StreamJob{
        .app = &dummy_state,
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .io = io,
        .cwd = ".",
        .model = "m",
        .endpoint = "",
        .api_key = "",
        .provider_name = "p",
        .history = &msgs,
        .anchor_len = 1,
        .anchor_tokens = 5_000,
    };
    defer job.arena.deinit();
    try std.testing.expectEqual(@as(usize, 5_100), estimateJobRequestTokens(&job));

    // 锚点越界（历史被截断）→ 回退纯估算（不为 5100+）
    job.anchor_len = 5;
    try std.testing.expect(estimateJobRequestTokens(&job) != 5_100);

    // 每轮刷新后的形态：锚点指向全部历史（刚发完请求）→ 估算 = 真实值本身（增量 0）
    job.anchor_len = job.history.len;
    job.anchor_tokens = 900_000;
    try std.testing.expectEqual(@as(usize, 900_000), estimateJobRequestTokens(&job));
    // 本轮回复/工具结果追加后：估算 = 900k + 新增估算（误差仅限单轮增量）
    job.history = try extendHistory(job.arena.allocator(), job.history, &[_]ai.Message{
        .{ .role = "assistant", .content = repeatBytes("x", 400) }, // 400B ≈ 100 tokens
    });
    try std.testing.expectEqual(@as(usize, 900_100), estimateJobRequestTokens(&job));
}

test "估算：思考回传口径（能力表）+ 锚点随模型切换失效" {
    // 能力表口径：interleaved 非空 → 回传思考（估算计入 reasoning）
    try std.testing.expect(countsReasoningFor("opencode", "deepseek-v4.1-flash"));
    // 表外/空预设 → 不回传（不计入）
    try std.testing.expect(!countsReasoningFor("", "no-such-model-zzz"));

    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
    }
    state.appendHistory("system", "sys");
    state.appendHistory("user", "hello");

    // 锚点 key = 当前模型（默认空 provider/模型）→ 相符，用锚点（估算 = 锚点值本身）
    state.usage_anchor_tokens = 10_000;
    state.usage_anchor_len = state.history.items.len;
    state.usage_anchor_key = modelIdentityKey("", "");
    try std.testing.expectEqual(@as(usize, 10_000), state.estimateRequestTokens());

    // key=0（未标注，兼容手设锚点）不校验 → 仍用锚点
    state.usage_anchor_key = 0;
    try std.testing.expectEqual(@as(usize, 10_000), state.estimateRequestTokens());

    // 模型切换后 key 不再相符 → 弃用锚点、回退全量估算
    state.usage_anchor_key = modelIdentityKey("", "another-model");
    try std.testing.expect(state.estimateRequestTokens() != 10_000);
}

test "估算：回传思考的模型把 reasoning 计入请求量（集成）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        state.config.providers.deinit(std.testing.allocator);
    }
    // 一个 preset=opencode 的 provider + 回传型模型（interleaved = reasoning_content）
    try state.config.providers.append(std.testing.allocator, .{
        .name = @constCast("opencode"),
        .endpoint = @constCast("http://127.0.0.1"),
        .api_key = @constCast("k"),
        .preset = @constCast("opencode"),
    });
    state.config.current_provider_name = @constCast("opencode");
    state.config.current_model = @constCast("deepseek-v4.1-flash");

    state.appendHistory("system", "sys");
    state.appendHistory("user", "u");
    state.appendHistory("assistant", "a");
    state.history.items[2].reasoning = try std.testing.allocator.dupe(u8, repeatBytes("r", 400));

    const no_reasoning = estimateTokens(historyRequestBytesSlice(state.history.items, false) + toolsSchemaBytes());
    try std.testing.expect(state.estimateRequestTokens() > no_reasoning);
    try std.testing.expectEqual(no_reasoning + 100, state.estimateRequestTokens());
}

test "估算取大：账本过期偏低（口径漂移）时用字节估算防漏压；账本更大时用账本" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        state.config.providers.deinit(std.testing.allocator);
    }
    try state.config.providers.append(std.testing.allocator, .{
        .name = @constCast("opencode"),
        .endpoint = @constCast("http://127.0.0.1"),
        .api_key = @constCast("k"),
        .preset = @constCast("opencode"),
    });
    state.config.current_provider_name = @constCast("opencode");
    state.config.current_model = @constCast("deepseek-v4.1-flash");

    state.appendHistory("system", "sys");
    state.appendHistory("user", "u");
    state.appendHistory("assistant", "a");
    state.history.items[2].reasoning = try std.testing.allocator.dupe(u8, repeatBytes("r", 400));

    // 账本 = 旧口径（不含思考）的小数字：纯字节估算（含思考）明显更大 → 取大用字节估算
    state.usage_anchor_tokens = 100;
    state.usage_anchor_len = state.history.items.len;
    const pure = estimateTokens(historyRequestBytesSlice(state.history.items, true) + toolsSchemaBytes());
    try std.testing.expect(pure > 200);
    try std.testing.expectEqual(pure, state.estimateRequestTokens());

    // 账本比字节估算大（如英文内容字节估算偏低 / 真实值含思考）→ 取大用账本
    state.usage_anchor_tokens = @intCast(pure + 1_000_000);
    try std.testing.expectEqual(@as(usize, pure + 1_000_000), state.estimateRequestTokens());
}

test "usage 锚点：只认正常结束的回合，取消不设锚点" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
    }

    state.appendHistory("system", "sys");
    state.appendHistory("user", "问");

    const mkJob = struct {
        fn create(st: *AppState) *StreamJob {
            const job = st.allocator.create(StreamJob) catch unreachable;
            job.* = .{
                .app = st,
                .arena = std.heap.ArenaAllocator.init(st.allocator),
                .io = st.io,
                .cwd = ".",
                .model = "m",
                .endpoint = "",
                .api_key = "",
                .provider_name = "p",
                .history = st.history.items,
            };
            // 模拟此前至少成功过一轮：round_usage 有真实值
            job.round_usage = .{ .input_tokens = 20_000, .output_tokens = 500 };
            return job;
        }
    };

    // 取消的回合：不设锚点（history 含部分内容，旧 usage 不能代表前缀）
    state.stream_job = mkJob.create(&state);
    state.setStreamStatus(.canceled);
    state.finalizeStream(null);
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expectEqual(@as(u64, 0), state.usage_anchor_tokens);

    // 正常结束的回合：设置锚点
    state.stream_job = mkJob.create(&state);
    state.setStreamStatus(.done);
    state.finalizeStream(null);
    try std.testing.expect(state.usage_anchor_len != null);
    try std.testing.expectEqual(@as(u64, 20_500), state.usage_anchor_tokens);
}

test "finalize 兜底落库：只有思考、正文为空时思考仍入库（思考中退出场景）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_finalize_reasoning.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_reasoning.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_reasoning.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_reasoning.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_reasoning.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
    }
    state.appendHistory("system", "sys");
    state.appendHistory("user", "问");

    // 模拟"思考中取消"：显示消息只有思考、正文为空
    state.messages.append(alloc, .{
        .content = "",
        .style = .{},
        .reasoning = alloc.dupe(u8, "思考到一半就退出了") catch unreachable,
        .reasoning_ms = 500,
    }) catch unreachable;
    state.streaming_msg_idx = 0;

    const job = try alloc.create(StreamJob);
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "m",
        .endpoint = "",
        .api_key = "",
        .provider_name = "p",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
    };
    state.stream_job = job;
    state.setStreamStatus(.canceled);

    // finalizeStream 内部会 job.deinit() 并置空 stream_job（不能再手动释放）
    state.finalizeStream(null);

    // 思考仍应落库（正文为空不阻止落库）
    const rows = try state.db.?.loadMessages(sid);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("assistant", rows[0].role);
    try std.testing.expectEqualStrings("", rows[0].content);
    try std.testing.expectEqualStrings("思考到一半就退出了", rows[0].reasoning);
}

test "finalize 兜底落库：工具轮之后的轮次中断，当前轮思考仍入库（has_final 误判修复）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_finalize_midturn.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_midturn.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_midturn.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_midturn.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_finalize_midturn.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
    }
    state.appendHistory("system", "sys");
    state.appendHistory("user", "问");

    // 显示消息：当前轮（工具轮之后）只有思考、正文为空
    state.messages.append(alloc, .{
        .content = "",
        .style = .{},
        .reasoning = alloc.dupe(u8, "第二轮思考到一半就中断了") catch unreachable,
        .reasoning_ms = 300,
    }) catch unreachable;
    state.streaming_msg_idx = 0;

    const job = try alloc.create(StreamJob);
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "m",
        .endpoint = "",
        .api_key = "",
        .provider_name = "p",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
    };
    const arena = job.arena.allocator();

    // 关键前置：转录里已有一条"带正文的 assistant"（工具轮 1 的产出）→ has_final 会被误判
    try job.transcript.append(arena, .{
        .msg = .{ .role = "assistant", .content = try arena.dupe(u8, "第一轮正文") },
        .reasoning = "",
        .reasoning_ms = 0,
        .usage = .{},
    });
    // 当前轮（轮 2）在 job 侧的累积：只有思考
    try job.reasoning.appendSlice(arena, "第二轮思考到一半就中断了");

    state.stream_job = job;
    state.setStreamStatus(.canceled);
    state.finalizeStream(null);

    // 两行都应落库：转录里的轮 1（未带 db_id，走批量落库）+ 当前轮思考兜底
    const rows = try state.db.?.loadMessages(sid);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("第一轮正文", rows[0].content);
    try std.testing.expectEqualStrings("", rows[1].content);
    try std.testing.expectEqualStrings("第二轮思考到一半就中断了", rows[1].reasoning);
}

test "窗口化：流式期间照常卸载历史消息，实时消息受保护（回归：isStreaming 守卫）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_window_stream.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window_stream.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window_stream.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window_stream.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window_stream.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    state.windowing_enabled = true;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
    }

    // 造若干历史消息（足够撑出多屏），再模拟"正在生成"
    var n: usize = 0;
    while (n < 40) : (n += 1) {
        _ = try state.db.?.insertMessage(.{
            .session_id = sid,
            .role = "assistant",
            .content = "历史消息内容 repeated repeated repeated",
        });
    }
    state.applyLoadedMessages(try state.db.?.loadMessages(sid), true);
    try std.testing.expectEqual(@as(usize, 40), state.messages.items.len);
    for (state.messages.items) |*m| try std.testing.expect(m.db_id != 0);

    // 追加一条实时消息（db_id == 0，模拟正在流式生成）
    const live_content = try alloc.dupe(u8, "正在生成的实时消息");
    state.messages.append(alloc, .{
        .content = live_content,
        .style = .{ .fg = .white },
    }) catch unreachable;
    const live_idx = state.messages.items.len - 1;
    try std.testing.expectEqual(@as(i64, 0), state.messages.items[live_idx].db_id);

    // 进入流式状态
    state.setStreamStatus(.running);

    // 滚到最顶：窗口外的历史消息应被卸载（流式守卫已移除）
    state.anchor_msg = 0;
    state.anchor_row = 0;
    state.follow_tail = false;
    updateMessageWindow(&state, 40, 10);

    var unloaded_count: usize = 0;
    for (state.messages.items[0..live_idx]) |*m| {
        if (!m.content_loaded) unloaded_count += 1;
    }
    try std.testing.expect(unloaded_count > 0); // 流式期间卸载仍生效
    // 实时消息（db_id == 0）必须始终驻留
    try std.testing.expect(state.messages.items[live_idx].content_loaded);
    try std.testing.expectEqualStrings("正在生成的实时消息", state.messages.items[live_idx].content);
}

test "窗口化 2a/2b/2c：回填 db_id 后三类实时消息均可卸载并原样重载" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_window_fill.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window_fill.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_window_fill.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window_fill.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_window_fill.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    state.windowing_enabled = true;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
    }

    const width: usize = 60;

    // ── 2a：assistant 消息（正文 + 思考），模拟落库后回填 db_id ──
    const a_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "这是正文\n第二行",
        .reasoning = "这是思考内容",
        .reasoning_ms = 500,
    });
    state.addStreamMessage("这是正文\n第二行", .{ .fg = .white });
    {
        // 模拟 turn_end 回填
        const idx = state.messages.items.len - 1;
        state.messages.items[idx].reasoning = try alloc.dupe(u8, "这是思考内容");
        state.messages.items[idx].reasoning_ms = 500;
        state.messages.items[idx].db_id = a_id;
    }

    // ── 2b：块工具（bash），模拟落库后回填 db_id ──
    // 真实流程：assistant 行（带 tool_calls）先落库，tool 行随后
    _ = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = "[{\"id\":\"call_bash\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}]",
    });
    const t_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "line one\nline two\nline three",
        .tool_call_id = "call_bash",
        .tool_name = "bash",
    });
    _ = state.beginToolBlock("bash", "{\"command\":\"echo hi\"}", .shell);
    _ = state.appendToolBlockBody(.shell, "line one\nline two\nline three", false);
    {
        const idx = state.messages.items.len - 1;
        state.messages.items[idx].db_id = t_id;
    }

    // ── 2c：非块工具（read），调用行 + 后缀，db_id 给调用行 ──
    _ = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = "[{\"id\":\"call_read\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"src/foo.zig\\\",\\\"limit\\\":20,\\\"offset\\\":5}\"}]",
    });
    const r_id = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "file content here",
        .tool_call_id = "call_read",
        .tool_name = "read",
    });
    state.addStreamMessage("→ Read src/foo.zig [limit=20, offset=5]", tool_call_style);
    state.setLastToolHeader("→ Read src/foo.zig [limit=20, offset=5]");
    // 后缀与 DB 行内容长度一致（重载时从 DB 重算，两边必须能对上）
    state.appendLastNoteSuffix("17B");
    {
        const idx = state.messages.items.len - 1;
        state.messages.items[idx].db_id = r_id;
    }

    // 记录三条消息卸载前的行数与内容
    const n = state.messages.items.len;
    try std.testing.expectEqual(@as(usize, 3), n);
    var rows_before: [3]usize = undefined;
    var contents_before: [3][]u8 = undefined;
    for (state.messages.items, 0..) |*m, i| {
        rows_before[i] = messageRowCountCached(m, width);
        contents_before[i] = try alloc.dupe(u8, m.content);
    }
    defer for (contents_before) |c| alloc.free(c);

    // 全部卸载
    for (state.messages.items) |*m| state.unloadMessage(m, width);
    for (state.messages.items) |*m| try std.testing.expect(!m.content_loaded);
    // 行数保持
    for (state.messages.items, 0..) |*m, i| {
        try std.testing.expectEqual(rows_before[i], messageRowCountCached(m, width));
    }

    // 重载：2a 正文+思考恢复；2b 块（标题+正文）恢复；2c 调用行+后缀恢复
    for (state.messages.items) |*m| try std.testing.expect(state.reloadMessage(m, width));
    try std.testing.expectEqualStrings(contents_before[0], state.messages.items[0].content);
    try std.testing.expect(state.messages.items[0].reasoning != null);
    try std.testing.expectEqualStrings("这是思考内容", state.messages.items[0].reasoning.?);
    try std.testing.expectEqualStrings(contents_before[1], state.messages.items[1].content);
    try std.testing.expectEqualStrings(contents_before[2], state.messages.items[2].content);
    // 行数一致
    for (state.messages.items, 0..) |*m, i| {
        try std.testing.expectEqual(rows_before[i], messageRowCountCached(m, width));
    }
}

test "模糊宽度档位解析：显式 wide/narrow，其余一律 auto" {
    try std.testing.expectEqual(AmbiguousMode.wide, parseAmbiguousMode("wide"));
    try std.testing.expectEqual(AmbiguousMode.narrow, parseAmbiguousMode("narrow"));
    try std.testing.expectEqual(AmbiguousMode.auto, parseAmbiguousMode(""));
    try std.testing.expectEqual(AmbiguousMode.auto, parseAmbiguousMode("auto"));
    try std.testing.expectEqual(AmbiguousMode.auto, parseAmbiguousMode("bogus"));
}

test "模糊宽度应用：auto = 窄基底 + 推荐名单；wide/narrow 为纯档" {
    const allocator = std.testing.allocator;
    var state = AppState{};
    state.allocator = allocator;
    defer state.config.deinit(allocator);
    // 恢复渲染层默认（.wide + 空覆盖名单），避免影响其他测试的坐标断言
    defer tui.render.width_mod.ambiguous_width = .wide;
    defer tui.render.width_mod.setWidthOverrides(&[_]u21{}, &[_]u21{});

    // 默认（config 未配置）＝ auto：窄基底 + 推荐名单定向加宽
    try std.testing.expectEqualStrings("", state.config.ambiguous_width);
    applyAmbiguousWidth(&state);
    try std.testing.expectEqual(tui.render.width_mod.AmbiguousWidth.narrow, tui.render.width_mod.ambiguous_width);
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('①')); // 推荐名单
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('⑤'));
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth(0x24EA)); // ⓪ 同族一并加宽
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth(0x24B6)); // Ⓐ
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('—')); // 其余 A 类保持窄
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('→'));
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('中')); // 真宽不受影响

    // 用户 narrow 覆盖优先于推荐名单（① 放回窄，名单其余字符仍宽）
    state.config.setWidthOverridesNarrow(allocator, "①");
    applyAmbiguousWidth(&state);
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('①'));
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('②'));
    state.config.setWidthOverridesNarrow(allocator, "");

    // narrow = 纯窄（不叠加推荐名单）
    state.config.setAmbiguousWidth(allocator, "narrow");
    applyAmbiguousWidth(&state);
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('①'));

    // wide = 纯全宽（A 类全部 2 列，无需名单）
    state.config.setAmbiguousWidth(allocator, "wide");
    applyAmbiguousWidth(&state);
    try std.testing.expectEqual(tui.render.width_mod.AmbiguousWidth.wide, tui.render.width_mod.ambiguous_width);
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('①'));
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('—'));
}

test "宽度覆盖名单：解析（范围/单点/字面/非法 token）" {
    const alloc = std.testing.allocator;
    var list: std.ArrayListUnmanaged(u21) = .empty;
    defer list.deinit(alloc);

    parseWidthOverrides(alloc, "U+2460-U+2462", &list);
    try std.testing.expectEqualSlices(u21, &[_]u21{ 0x2460, 0x2461, 0x2462 }, list.items);
    list.clearRetainingCapacity();

    // 逗号分隔、小写 u+、U+ 前缀可省的区间上界
    parseWidthOverrides(alloc, "U+2460, u+24EA U+24EB-24EC", &list);
    try std.testing.expectEqualSlices(u21, &[_]u21{ 0x2460, 0x24EA, 0x24EB, 0x24EC }, list.items);
    list.clearRetainingCapacity();

    // 字面字符（每个字符分别计入）
    parseWidthOverrides(alloc, "— → ①ab", &list);
    try std.testing.expectEqualSlices(u21, &[_]u21{ 0x2014, 0x2192, 0x2460, 'a', 'b' }, list.items);
    list.clearRetainingCapacity();

    // 非法 token 跳过，不影响合法部分
    parseWidthOverrides(alloc, "U+ZZZ U+2460-U+ ①", &list);
    try std.testing.expectEqualSlices(u21, &[_]u21{0x2460}, list.items);
}

test "宽度覆盖应用：覆盖优先于策略，真宽字符不被 narrow 收缩" {
    const alloc = std.testing.allocator;
    var state = AppState{};
    state.allocator = alloc;
    defer state.config.deinit(alloc);
    defer tui.render.width_mod.ambiguous_width = .wide;
    defer tui.render.width_mod.setWidthOverrides(&[_]u21{}, &[_]u21{});

    // 用户的偏好档：基础策略 narrow + 带圈数字覆盖为 wide + — 覆盖为 narrow
    state.config.setAmbiguousWidth(alloc, "narrow");
    state.config.setWidthOverridesWide(alloc, "U+2460-U+2462");
    state.config.setWidthOverridesNarrow(alloc, "— 中");
    applyAmbiguousWidth(&state);

    try std.testing.expectEqual(tui.render.width_mod.AmbiguousWidth.narrow, tui.render.width_mod.ambiguous_width);
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('①')); // 覆盖为宽
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('③'));
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('④')); // 未覆盖 + narrow 策略
    try std.testing.expectEqual(@as(u2, 1), tui.render.codepointWidth('—'));
    try std.testing.expectEqual(@as(u2, 2), tui.render.codepointWidth('中')); // 真宽不被收缩
}

test "压缩确认框：菜单进入两关确认" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 菜单选 compact → 打开确认框（默认停在"否"）；记录父菜单（Esc 返回帮助菜单）
    state.executeHelpCommand("compact");
    try std.testing.expectEqual(Mode.compact_confirm, state.mode);
    try std.testing.expectEqual(Mode.help_select, state.menu_parent.?);
    try std.testing.expectEqual(@as(u8, 1), state.confirm_stage);
    try std.testing.expect(!state.confirm_yes);

    // 第一关选"否" → 返回上一级（帮助菜单），不执行
    state.handleCompactConfirmKey(.{ .code = .enter });
    try std.testing.expectEqual(Mode.help_select, state.mode);
    try std.testing.expectEqual(@as(u8, 0), state.confirm_stage);
    try std.testing.expect(state.menu_parent == null);

    // Esc 同样返回上一级（与删除会话确认框一致）
    state.executeHelpCommand("compact");
    try std.testing.expectEqual(Mode.compact_confirm, state.mode);
    state.handleCompactConfirmKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.help_select, state.mode);
    try std.testing.expectEqual(@as(u8, 0), state.confirm_stage);

    // 再进确认框：两关都选"是" → 执行压缩（无 provider 时安全报错）
    state.executeHelpCommand("compact");
    state.confirm_yes = true;
    state.handleCompactConfirmKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(u8, 2), state.confirm_stage);
    try std.testing.expect(!state.confirm_yes); // 第二关重新默认"否"
    state.confirm_yes = true;
    state.handleCompactConfirmKey(.{ .code = .enter });
    try std.testing.expectEqual(Mode.normal, state.mode);
    try std.testing.expectEqual(@as(u8, 0), state.confirm_stage);

    var found = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "无可用提供商") != null) found = true;
    }
    try std.testing.expect(found);
}

test "上下文估算：加载会话后即有占用（无需先对话）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_estimate.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_estimate.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_estimate.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_estimate.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_estimate.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.compact_buf.deinit(alloc);

        state.compact_reasoning_buf.deinit(alloc);
    }

    // 新会话（无 usage 数据）→ 上下文占用归零（不再显示估算值）；
    // 压缩/窗口化游标一并复位（防外部轮询把"cp_id=0 ≠ 旧会话 id"误判为外部压缩）
    state.last_compaction_id = 42;
    state.trimmed_above = 100;
    state.tail_has_more = true;
    state.newSession();
    try std.testing.expectEqual(@as(i64, 0), state.last_compaction_id);
    try std.testing.expectEqual(@as(usize, 0), state.trimmed_above);
    try std.testing.expect(!state.tail_has_more);
    try std.testing.expectEqual(@as(u64, 0), state.last_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), state.context_usage.input_tokens);
    try std.testing.expect(state.usage_estimated); // 尚无"本轮"真实数据（CLI 契约）
    try std.testing.expectEqual(@as(u64, 0), state.last_usage.cached_tokens);

    // 真实 usage 到来（模拟 usage_update 事件路径）
    state.last_usage = .{ .input_tokens = 500, .cached_tokens = 400, .output_tokens = 20 };
    state.context_usage = state.last_usage;
    state.usage_estimated = false;
    try std.testing.expect(!state.usage_estimated);

    // 重新加载空会话 → 归零（无 usage 行可播种）
    const sid = state.session_id;
    state.loadSessionContent(sid);
    try std.testing.expectEqual(@as(u64, 0), state.last_usage.input_tokens);
}

test "会话路由标识：按会话 id 确定性派生" {
    var a = AppState{};
    a.session_id = 42;
    const id_a = a.sessionUuid();
    var a_again = AppState{};
    a_again.session_id = 42;
    try std.testing.expectEqualStrings(id_a, a_again.sessionUuid());

    var b = AppState{};
    b.session_id = 43;
    try std.testing.expect(!std.mem.eql(u8, id_a, b.sessionUuid()));

    // UUID 形态（8-4-4-4-12）
    try std.testing.expectEqual(@as(usize, 36), id_a.len);
    try std.testing.expectEqual(@as(u8, '-'), id_a[8]);
    try std.testing.expectEqual(@as(u8, '-'), id_a[13]);
    try std.testing.expectEqual(@as(u8, '-'), id_a[18]);
    try std.testing.expectEqual(@as(u8, '-'), id_a[23]);
}

// ══════════════════════════════════════════════════════════════════════
// 独立验证（不属于原实现作者）：针对 folded 标记 / 折叠策略的对抗性测试
// ══════════════════════════════════════════════════════════════════════

/// 按实时路径模拟“用户回合 + 助手发起单个工具调用 + 返回结果”的回合：
/// 落库（拿 db_id）+ 进内存历史，与 finalizeStream 的成对流程一致。
fn verifyAppendToolRound(alloc: Allocator, st: *AppState, uid: usize, name: []const u8, args: []const u8, content: []const u8) !void {
    var ub: [16]u8 = undefined;
    const utext = try std.fmt.bufPrint(&ub, "继续{d}", .{uid});
    _ = st.persistMessage(.{ .role = "user", .content = utext });
    st.appendHistory("user", utext);
    const id_str = try std.fmt.allocPrint(alloc, "call_{d}", .{uid});
    defer alloc.free(id_str);
    const calls = [_]ai.ToolCall{.{ .id = id_str, .name = name, .arguments = args }};
    const calls_json = try toolCallsToJson(alloc, &calls);
    defer alloc.free(calls_json);
    _ = st.persistMessage(.{ .role = "assistant", .content = "", .tool_calls = calls_json });
    st.appendHistoryMessage(.{ .role = "assistant", .content = "", .tool_calls = &calls });
    const row_id = st.persistMessage(.{ .role = "tool", .content = content, .tool_call_id = id_str, .tool_name = name });
    st.appendHistoryMessage(.{ .role = "tool", .content = content, .tool_call_id = id_str, .db_id = row_id });
}

test "独立验证：折叠阈值边界与保护窗口（批量）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const Scenario = struct { sizes: []const usize, want_folded: usize };
    // sizes 按“最旧→最新”排列；每条都是 50KB 级真实量级（tools 里 cap 约 50KB）
    const scenarios = [_]Scenario{
        .{ .sizes = &.{ fold_min_bytes - 1, 200_000 }, .want_folded = 0 }, // 差 1 字节不触发
        .{ .sizes = &.{ fold_min_bytes, 200_000 }, .want_folded = 1 }, // 正好达阈值触发
        .{ .sizes = &.{ 100_000, 100_000, 100_000, 100_000 }, .want_folded = 2 }, // 保护最近 160KB
        .{ .sizes = &.{ 50_000, 50_000, 50_000, 50_000 }, .want_folded = 0 }, // 全在窗口内
        .{ .sizes = &.{ 50_000, 50_000, 50_000, 50_000, 50_000 }, .want_folded = 0 }, // 窗口外仅 50KB
        .{ .sizes = &.{ 50_000, 50_000, 50_000, 50_000, 50_000, 50_000 }, .want_folded = 2 }, // 窗口外 100KB
    };

    for (scenarios, 0..) |sc, si| {
        var path_buf: [64]u8 = undefined;
        const db_path = try std.fmt.bufPrintSentinel(&path_buf, "skynet_verify_fold_{d}.db", .{si}, 0);
        var wal_buf: [80]u8 = undefined;
        const wal_path = try std.fmt.bufPrintSentinel(&wal_buf, "{s}-wal", .{db_path}, 0);
        var shm_buf: [80]u8 = undefined;
        const shm_path = try std.fmt.bufPrintSentinel(&shm_buf, "{s}-shm", .{db_path}, 0);
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, wal_path) catch {};
        Io.Dir.cwd().deleteFile(io, shm_path) catch {};
        defer {
            Io.Dir.cwd().deleteFile(io, db_path) catch {};
            Io.Dir.cwd().deleteFile(io, wal_path) catch {};
            Io.Dir.cwd().deleteFile(io, shm_path) catch {};
        }

        var st = AppState{};
        st.io = io;
        st.allocator = alloc;
        st.db = try db_mod.Db.openFile(alloc, io, db_path);
        defer if (st.db) |*d| d.deinit();
        const sid = try st.db.?.createSession("");
        st.session_id = sid;
        defer {
            for (st.history.items) |m| freeMessage(alloc, m);
            st.history.deinit(alloc);
            for (st.messages.items) |m| st.freeDisplayMessage(m);
            st.messages.deinit(alloc);
        }

        st.appendHistory("system", system_prompt);
        _ = st.persistMessage(.{ .role = "user", .content = "开始" });
        st.appendHistory("user", "开始");

        // 折叠机制测试：默认已改为关（2026-10-14），这里显式打开
        st.config.fold_old_tool_outputs = true;

        const n = sc.sizes.len;
        const calls = try alloc.alloc(ai.ToolCall, n);
        defer alloc.free(calls);
        const ids = try alloc.alloc([]u8, n);
        defer {
            for (ids) |id| alloc.free(id);
            alloc.free(ids);
        }
        for (0..n) |i| {
            ids[i] = try std.fmt.allocPrint(alloc, "call_{d}", .{i});
            calls[i] = .{ .id = ids[i], .name = "read", .arguments = "{}" };
        }
        const calls_json = try toolCallsToJson(alloc, calls);
        defer alloc.free(calls_json);
        _ = st.persistMessage(.{ .role = "assistant", .content = "批量读取", .tool_calls = calls_json });
        st.appendHistoryMessage(.{ .role = "assistant", .content = "批量读取", .tool_calls = calls });

        for (sc.sizes, 0..) |sz, i| {
            const c = try alloc.alloc(u8, sz);
            defer alloc.free(c);
            @memset(c, 'x');
            const id = st.persistMessage(.{ .role = "tool", .content = c, .tool_call_id = ids[i], .tool_name = "read" });
            st.appendHistoryMessage(.{ .role = "tool", .content = c, .tool_call_id = ids[i], .db_id = id });
        }

        // 再追加两个空的用户回合：工具输出进入「最近 2 回合」之外才可折叠
        for (0..2) |i| {
            var ub: [16]u8 = undefined;
            const utext = try std.fmt.bufPrint(&ub, "继续{d}", .{i});
            _ = st.persistMessage(.{ .role = "user", .content = utext });
            st.appendHistory("user", utext);
        }

        const folded = st.maybeFoldOldToolOutputs();
        try std.testing.expectEqual(sc.want_folded, folded);

        // 折叠的必须是“最旧的 want_folded 条”；其余保持原长、原内容
        var idx: usize = 0;
        for (st.history.items) |m| {
            if (!std.mem.eql(u8, m.role, "tool")) continue;
            if (idx < sc.want_folded) {
                try std.testing.expect(std.mem.startsWith(u8, m.content, fold_marker));
            } else {
                try std.testing.expect(!std.mem.startsWith(u8, m.content, fold_marker));
                try std.testing.expectEqual(sc.sizes[idx], m.content.len);
            }
            idx += 1;
        }
        try std.testing.expectEqual(n, idx);

        // 折叠过的行：DB.content 仍是全文，folded = 1（折叠仅面向 AI）
        const rows = try st.db.?.loadMessages(sid);
        var db_folded: usize = 0;
        for (rows) |r| {
            if (std.mem.eql(u8, r.role, "tool") and r.folded != 0) {
                db_folded += 1;
                try std.testing.expect(std.mem.startsWith(u8, r.content, fold_marker) == false);
            }
        }
        try std.testing.expectEqual(sc.want_folded, db_folded);
    }
}

test "独立验证：folded 标记幂等，content 始终全文，db_id 不进请求体" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    var db = try db_mod.Db.openFile(alloc, io, ":memory:");
    defer db.deinit();
    const sid = try db.createSession("");

    const full = "原始工具全文\n第二行内容";
    const id = try db.insertMessage(.{ .session_id = sid, .role = "tool", .content = full, .tool_call_id = "c1", .tool_name = "bash" });
    try db.foldToolMessage(id);
    // 再次折叠：幂等（WHERE folded = 0 守卫），不产生副作用
    try db.foldToolMessage(id);
    const rows = try db.loadMessages(sid);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    // 折叠仅面向 AI：content 仍是全文，只有 folded 标记变化
    try std.testing.expectEqualStrings(full, rows[0].content);
    try std.testing.expectEqual(@as(i64, 1), rows[0].folded);

    // db_id 仅为本地字段，不参与序列化
    const msgs = [_]ai.Message{.{ .role = "tool", .content = "x", .tool_call_id = "c1", .db_id = 987654321 }};
    const body = try ai.buildRequestBody(alloc, "m", &msgs, &.{}, "sess", .{ .cache_key = true });
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "db_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "987654321") == null);
}

test "独立验证：重启后块工具用全文重建、大小统计按原文、多轮折叠前缀稳定" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_verify_display.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var live = AppState{};
    live.io = io;
    live.allocator = alloc;
    live.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (live.db) |*d| d.deinit();
    const sid = try live.db.?.createSession("");
    live.session_id = sid;
    defer {
        for (live.history.items) |m| freeMessage(alloc, m);
        live.history.deinit(alloc);
        for (live.messages.items) |m| live.freeDisplayMessage(m);
        live.messages.deinit(alloc);
    }

    live.appendHistory("system", system_prompt);
    _ = live.persistMessage(.{ .role = "user", .content = "开始" });
    live.appendHistory("user", "开始");

    // 折叠机制测试：默认已改为关（2026-10-14），这里显式打开
    live.config.fold_old_tool_outputs = true;

    // read 输出 50000 字节（非块工具；重启后大小统计应显示 48.8KB）
    const read_buf = try alloc.alloc(u8, 50_000);
    defer alloc.free(read_buf);
    @memset(read_buf, 'r');

    // bash 输出：10 行、含标记（块工具；重启后应看到 BASH_MARKER 全文而非 stub）
    var bash_out = std.ArrayListUnmanaged(u8).empty;
    defer bash_out.deinit(alloc);
    var pad: [4900]u8 = undefined;
    @memset(&pad, 'b');
    for (0..10) |li| {
        if (li == 0) {
            try bash_out.appendSlice(alloc, "BASH_MARKER head\n");
        } else {
            try bash_out.appendSlice(alloc, "BASH_MARKER ");
            try bash_out.appendSlice(alloc, &pad);
            try bash_out.append(alloc, '\n');
        }
    }

    // 回合 0：read（最旧，将被折叠）；回合 1：bash（次旧，将被折叠）
    try verifyAppendToolRound(alloc, &live, 0, "read", "{}", read_buf);
    try verifyAppendToolRound(alloc, &live, 1, "bash", "{\"command\":\"echo hi\"}", bash_out.items);
    // 回合 2..7：再 6 条 read，凑满 8 个回合（最近 2 回合受位置保护）
    for (2..8) |i| {
        try verifyAppendToolRound(alloc, &live, i, "read", "{}", read_buf);
    }

    // 第一次折叠：最近 2 回合受保护 + 保护窗口 160KB → 最旧的 2 条（read、bash）折叠
    try std.testing.expectEqual(@as(usize, 2), live.maybeFoldOldToolOutputs());

    var first_stub: []const u8 = "";
    for (live.history.items) |m| {
        if (std.mem.eql(u8, m.tool_call_id orelse "", "call_0")) first_stub = m.content;
    }
    try std.testing.expect(std.mem.startsWith(u8, first_stub, fold_marker));
    const first_stub_copy = try alloc.dupe(u8, first_stub);
    defer alloc.free(first_stub_copy);

    // 多轮：追加两个回合把更早的两条推出保护窗口，应折最旧的 2 条（call_2、call_3），旧 stub 逐字节不变
    try verifyAppendToolRound(alloc, &live, 8, "read", "{}", read_buf);
    try verifyAppendToolRound(alloc, &live, 9, "read", "{}", read_buf);
    try std.testing.expectEqual(@as(usize, 2), live.maybeFoldOldToolOutputs());
    for (live.history.items) |m| {
        if (std.mem.eql(u8, m.tool_call_id orelse "", "call_0")) {
            try std.testing.expectEqualStrings(first_stub_copy, m.content);
        }
    }
    // 第三次：已无可折叠候选（幂等）
    try std.testing.expectEqual(@as(usize, 0), live.maybeFoldOldToolOutputs());

    // 重启：从 DB 重建
    const rows = try live.db.?.loadMessages(sid);
    var reloaded = AppState{};
    reloaded.io = io;
    reloaded.allocator = alloc;
    reloaded.session_id = sid;
    defer {
        for (reloaded.history.items) |m| freeMessage(alloc, m);
        reloaded.history.deinit(alloc);
        for (reloaded.messages.items) |m| reloaded.freeDisplayMessage(m);
        reloaded.messages.deinit(alloc);
    }
    reloaded.applyLoadedMessages(rows, true);

    var schemas: [tools_mod.tool_defs.len]ai.ToolSchema = undefined;
    for (tools_mod.tool_defs, 0..) |d, i| {
        schemas[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
    }
    const live_body = try ai.buildRequestBody(alloc, "m", live.history.items, &schemas, live.sessionUuid(), .{ .cache_key = true, .retention = .short });
    defer alloc.free(live_body);
    const reload_body = try ai.buildRequestBody(alloc, "m", reloaded.history.items, &schemas, reloaded.sessionUuid(), .{ .cache_key = true, .retention = .short });
    defer alloc.free(reload_body);
    try std.testing.expectEqualStrings(live_body, reload_body);
    try std.testing.expect(std.mem.indexOf(u8, live_body, fold_marker) != null);

    // UI：块工具（bash）用全文重建，非块工具（read）大小统计按原文
    var bash_full_seen = false;
    var read_size_seen = false;
    for (reloaded.messages.items) |m| {
        if (m.tool_block == .shell) {
            bash_full_seen = true;
            try std.testing.expect(std.mem.indexOf(u8, m.content, "BASH_MARKER") != null);
            try std.testing.expect(std.mem.indexOf(u8, m.content, fold_marker) == null);
        }
        if (std.mem.indexOf(u8, m.content, "(48.8KB)") != null) read_size_seen = true;
    }
    try std.testing.expect(bash_full_seen);
    try std.testing.expect(read_size_seen);
}

test "预设选择器：选定后表单预填（含 env 名）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;

    state.startProviderAdd();
    try std.testing.expectEqual(Mode.preset_select, state.mode);
    try std.testing.expectEqual(@as(usize, 0), state.preset_select_index);

    // 选中 openai 预设（列表第 0 项）
    state.handlePresetSelectKey(.{ .code = .enter });
    try std.testing.expectEqual(Mode.provider_add, state.mode);
    try std.testing.expectEqualStrings("openai", state.providerFormPreset());
    try std.testing.expectEqualStrings("openai", state.provider_form_name.value());
    try std.testing.expectEqualStrings("https://api.openai.com/v1", state.provider_form_url.value());
    try std.testing.expectEqualStrings("OPENAI_API_KEY", state.provider_form_key_env.value());

    // 名称/地址只读：光标直接落在密钥栏，Tab 跳过前两栏
    try std.testing.expect(state.providerFormLocked());
    try std.testing.expectEqual(@as(usize, 2), state.provider_form_field);
    try std.testing.expect(state.provider_form_key.focused);
    state.providerFormNext();
    try std.testing.expectEqual(@as(usize, 3), state.provider_form_field);
    state.providerFormNext();
    try std.testing.expectEqual(@as(usize, 2), state.provider_form_field);
    state.providerFormPrev();
    try std.testing.expectEqual(@as(usize, 3), state.provider_form_field);

    // 末项为自定义：字段全空且从名称开始编辑
    state.startProviderAdd();
    state.preset_select_index = config_mod.presets.len;
    state.handlePresetSelectKey(.{ .code = .enter });
    try std.testing.expectEqualStrings("", state.providerFormPreset());
    try std.testing.expectEqualStrings("", state.provider_form_url.value());
    try std.testing.expect(!state.providerFormLocked());
    try std.testing.expectEqual(@as(usize, 0), state.provider_form_field);
}

test "删除提供商：最近模型引用前移" {
    var recent: [5]RecentEntry = undefined;
    var count: usize = 3;
    recent[0] = .{ .provider = 0, .name = undefined, .len = 0 };
    recent[1] = .{ .provider = 2, .name = undefined, .len = 0 };
    recent[2] = .{ .provider = 3, .name = undefined, .len = 0 };

    // 删除下标 0：第一条移除，其余 -1
    pruneRecentProviderRefs(&recent, &count, 0);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 1), recent[0].provider);
    try std.testing.expectEqual(@as(usize, 2), recent[1].provider);

    // 删除下标 1（原 2）：中间条目移除
    pruneRecentProviderRefs(&recent, &count, 1);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 1), recent[0].provider);
}

test "提供商删除：Del 打开确认框，两关确认" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }
    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "a", .endpoint = "http://a/v1" });
    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "b", .endpoint = "http://b/v1" });
    defer state.config.deinit(std.testing.allocator);

    // Del 落在第二个提供商 b 上 → 打开确认框（默认停在“否”）
    state.model_select_index = 1;
    state.handleModelSelectKey(.{ .code = .delete });
    try std.testing.expectEqual(Mode.provider_confirm, state.mode);
    try std.testing.expectEqual(@as(u8, 1), state.confirm_stage);
    try std.testing.expectEqual(@as(?usize, 1), state.provider_confirm_index);
    try std.testing.expect(!state.confirm_yes);

    // 第一关选“是” → 进入第二关，仍未删除
    state.confirm_yes = true;
    state.handleProviderConfirmKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(u8, 2), state.confirm_stage);
    try std.testing.expect(!state.confirm_yes);
    try std.testing.expectEqual(@as(usize, 2), state.config.providers.items.len);

    // Esc 取消 → 返回列表且未删除
    state.handleProviderConfirmKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.model_select, state.mode);
    try std.testing.expectEqual(@as(usize, 2), state.config.providers.items.len);
    try std.testing.expect(state.provider_confirm_index == null);

    // Del 落在“+ 添加提供商…”或最近模型上 → 不弹确认
    state.model_select_index = 2;
    state.handleModelSelectKey(.{ .code = .delete });
    try std.testing.expectEqual(Mode.model_select, state.mode);
}

test "env 回退：api_key 为空时读取环境变量" {
    var state = AppState{};
    state.allocator = std.testing.allocator;

    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("SKYNET_TEST_KEY", "secret-from-env");
    state.environ_map = &env_map;

    var p = config_mod.Provider{
        .name = @constCast("x"),
        .endpoint = @constCast("https://example.com/v1"),
        .api_key = @constCast(""),
        .api_key_env = @constCast("SKYNET_TEST_KEY"),
    };
    try std.testing.expectEqualStrings("secret-from-env", state.resolvedApiKey(&p));

    // 配置文件里的 key 优先
    p.api_key = @constCast("inline-key");
    try std.testing.expectEqualStrings("inline-key", state.resolvedApiKey(&p));

    // 未设置环境变量 → 空
    p.api_key = @constCast("");
    p.api_key_env = @constCast("SKYNET_NO_SUCH_KEY");
    try std.testing.expectEqualStrings("", state.resolvedApiKey(&p));
}

test "上下文窗口启发式与百分比" {
    var config = config_mod.Config{};
    defer config.deinit(std.testing.allocator);
    // 能力表命中（预设 id 精确匹配）
    try std.testing.expectEqual(@as(u64, 1_000_000), resolveContextWindow(&config, "opencode-go", "deepseek-v4.1-flash", 0));
    try std.testing.expectEqual(@as(u64, 262_144), resolveContextWindow(&config, "moonshot", "kimi-k2.6", 0));
    // provider 级覆盖优先于表
    try std.testing.expectEqual(@as(u64, 999_999), resolveContextWindow(&config, "opencode-go", "deepseek-v4.1-flash", 999_999));
    // 未知模型兜底
    try std.testing.expectEqual(@as(u64, 131_072), resolveContextWindow(&config, "", "some-local-model", 0));

    try std.testing.expectEqual(@as(u64, 0), contextUsagePercent(0, 128_000));
    try std.testing.expectEqual(@as(u64, 50), contextUsagePercent(64_000, 128_000));
    try std.testing.expectEqual(@as(u64, 100), contextUsagePercent(128_000, 128_000));
    try std.testing.expectEqual(@as(u64, 999), contextUsagePercent(1_000_000, 1));

    // 紧凑显示
    var b: [24]u8 = undefined;
    try std.testing.expectEqualStrings("131.0k", formatCount(&b, 131_072));
    try std.testing.expectEqualStrings("1.0M", formatCount(&b, 1_047_576));

    // 缓存命中率百分比
    try std.testing.expectEqual(@as(u64, 0), cacheHitPercent(0, 104_900));
    try std.testing.expectEqual(@as(u64, 0), cacheHitPercent(10, 0));
    try std.testing.expectEqual(@as(u64, 99), cacheHitPercent(104_800, 104_900));
    try std.testing.expectEqual(@as(u64, 100), cacheHitPercent(50_000, 50_000));
    try std.testing.expectEqual(@as(u64, 100), cacheHitPercent(200, 100)); // 防御：不超 100
}

test "状态栏：缓存命中率百分比与着色" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    defer state.config.deinit(std.testing.allocator);

    state.config.setCurrentModel(std.testing.allocator, "deepseek-v4.1-flash");
    state.context_usage = .{ .input_tokens = 104_900, .cached_tokens = 104_800 };

    var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
    defer buf.deinit();
    drawInputStatus(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);

    var line: [160]u8 = undefined;
    for (0..160) |i| {
        const cell = buf.get(@intCast(i), 0).?;
        line[i] = if (cell.char < 128) @intCast(cell.char) else '?';
    }
    const text = std.mem.trimEnd(u8, &line, " "); // 宽字符已置换为 '?'
    try std.testing.expect(std.mem.endsWith(u8, text, " 104.8k/104.9k 99%"));

    // 高命中率（>=80）：绿色
    const hit_x = std.mem.indexOf(u8, text, "99%").?;
    try std.testing.expect(buf.get(@intCast(hit_x), 0).?.fg.eql(tui.style.Color.green));

    // 中等命中率（>=50）：黄色
    state.context_usage = .{ .input_tokens = 104_900, .cached_tokens = 78_675 };
    var buf2 = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
    defer buf2.deinit();
    drawInputStatus(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf2);
    renderRowText(&buf2, &line);
    const text2 = std.mem.trimEnd(u8, &line, " ");
    try std.testing.expect(std.mem.endsWith(u8, text2, " 78.6k/104.9k 75%"));
    try std.testing.expect(buf2.get(@intCast(std.mem.indexOf(u8, text2, "75%").?), 0).?.fg.eql(tui.style.Color.yellow));

    // 低命中率（<50）：红色
    state.context_usage = .{ .input_tokens = 104_900, .cached_tokens = 20_000 };
    var buf3 = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
    defer buf3.deinit();
    drawInputStatus(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf3);
    renderRowText(&buf3, &line);
    const text3 = std.mem.trimEnd(u8, &line, " ");
    try std.testing.expect(std.mem.endsWith(u8, text3, " 20.0k/104.9k 19%"));
    try std.testing.expect(buf3.get(@intCast(std.mem.indexOf(u8, text3, "19%").?), 0).?.fg.eql(tui.style.Color.red));

    // 无数据（新会话/未发过消息，input=0）：显示"缓存 0%"而非整块消失
    state.context_usage = .{};
    state.usage_estimated = true;
    var buf4 = try tui.render.Buffer.init(std.testing.allocator, 200, 1);
    defer buf4.deinit();
    drawInputStatus(&state, .{ .x = 0, .y = 0, .width = 200, .height = 1 }, &buf4);
    // 直接读原始 cell（绕过 renderRowText 的 ASCII 置换）验证占位文本。
    // 整行远超 tail_buf，故从右往左收集再反转，只保留尾部。
    const expected_tail = " · 缓存 0% ";
    var tail_buf: [256]u8 = undefined;
    var tail_len: usize = 0;
    var col: usize = 200;
    while (col > 0) {
        col -= 1;
        const cell = buf4.get(@intCast(col), 0).?;
        if (cell.width == 0) continue; // 宽字符续格：无独立字符
        if (cell.char == ' ' and tail_len == 0) continue; // 跳过行尾空白
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cell.char, &enc) catch 0;
        if (tail_len + n > tail_buf.len) break;
        var k: usize = n;
        while (k > 0) {
            k -= 1;
            tail_buf[tail_len] = enc[k];
            tail_len += 1;
        }
    }
    // 反转得到正序尾部
    std.mem.reverse(u8, tail_buf[0..tail_len]);
    const raw4 = tail_buf[0..tail_len];
    try std.testing.expect(std.mem.endsWith(u8, raw4, std.mem.trimEnd(u8, expected_tail, " ")));

    // 有服务端数据但缓存为 0（全 miss）：同样显示完整段"缓存 0/X 0%"（方案 B）
    // ——明确"本次整段输入未命中"，且避免与前一字段粘连（曾出现 "think:max0%"）
    state.context_usage = .{ .input_tokens = 104_900, .cached_tokens = 0 };
    state.usage_estimated = false;
    var buf5 = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
    defer buf5.deinit();
    drawInputStatus(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf5);
    renderRowText(&buf5, &line);
    const text5 = std.mem.trimEnd(u8, &line, " ");
    try std.testing.expect(std.mem.endsWith(u8, text5, "0/104.9k 0%"));
    // 用 lastIndexOf："0%" 也是前面上下文段 "10%" 的子串（indexOf 会误中）
    const hit5_x = std.mem.lastIndexOf(u8, text5, "0%").?;
    try std.testing.expect(buf5.get(@intCast(hit5_x), 0).?.fg.eql(tui.style.Color.red));
}

test "代理注入：地址解析与两个开关的门控" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.io = std.testing.io;
    defer state.config.deinit(std.testing.allocator);
    defer {
        state.freeAllProxyEnvs();
    }
    // 模拟 shell 里有代理变量：基础环境必须剔除，开关语义才真实
    var shell_env = std.process.Environ.Map.init(std.testing.allocator);
    defer shell_env.deinit();
    try shell_env.put("HTTP_PROXY", "http://evil:1");
    try shell_env.put("NO_PROXY", "localhost");
    try shell_env.put("PATH", "/usr/bin");
    state.environ_map = &shell_env;
    state.config.setProxyUrl(std.testing.allocator, "127.0.0.1:7890");

    // 默认：两个开关都关 → 都不建注入环境
    state.rebuildProxyEnv();
    try std.testing.expect(state.tool_proxy_env == null);
    try std.testing.expect(state.ai_env == null);

    // 打开 allow_tools：只建工具环境
    state.config.proxy_allow_tools = true;
    state.rebuildProxyEnv();
    try std.testing.expect(state.tool_proxy_env != null);
    try std.testing.expectEqualStrings("http://127.0.0.1:7890", state.tool_proxy_env.?.get("HTTPS_PROXY").?);
    try std.testing.expect(state.ai_env == null);
    // 基础环境：代理变量被剔除，其余保留
    try std.testing.expect(state.tool_env != null);
    try std.testing.expect(state.tool_env.?.get("HTTP_PROXY") == null);
    try std.testing.expect(state.tool_env.?.get("PATH") != null);

    // 不允许工具 + AI 开：只建 AI 环境
    state.config.proxy_allow_tools = false;
    state.config.proxy_for_ai = true;
    state.rebuildProxyEnv();
    try std.testing.expect(state.tool_proxy_env == null);
    try std.testing.expect(state.ai_env != null);

    // 地址清空（环境变量回退到 shell 里的代理）：两个开关仍各自门控
    state.config.setProxyUrl(std.testing.allocator, "");
    state.rebuildProxyEnv();
    try std.testing.expect(state.tool_proxy_env == null);
    try std.testing.expect(state.ai_env != null);
    try std.testing.expectEqualStrings("http://evil:1", state.ai_env.?.get("HTTPS_PROXY").?);

    // 地址为空 + 无环境变量：直连（不建任何注入环境）
    var empty_env = std.process.Environ.Map.init(std.testing.allocator);
    defer empty_env.deinit();
    state.environ_map = &empty_env;
    state.rebuildProxyEnv();
    try std.testing.expect(state.tool_proxy_env == null);
    try std.testing.expect(state.ai_env == null);
}

test "进行中指示：spinner 帧按时间推导" {
    // 同周期内恒帧、跨周期换帧、整周期回绕
    try std.testing.expectEqualStrings("⠋", spinnerFrame(0));
    try std.testing.expectEqualStrings("⠋", spinnerFrame(spinner_period_ms - 1));
    try std.testing.expectEqualStrings("⠙", spinnerFrame(spinner_period_ms));
    try std.testing.expectEqualStrings("⠋", spinnerFrame(spinner_period_ms * spinner_frames.len));
    // 全部 10 帧都能取到且互不相同
    var seen: u32 = 0;
    for (0..spinner_frames.len) |i| {
        const ms = spinner_period_ms * @as(i64, @intCast(i));
        const f = spinnerFrame(ms);
        try std.testing.expectEqualStrings(spinner_frames[i], f);
        const bit = @as(u32, 1) << @intCast(i);
        try std.testing.expect((seen & bit) == 0);
        seen |= bit;
    }
}

test "进行中指示：输入框标题（空闲/生成/压缩 + 秒数）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    var buf: [48]u8 = undefined;

    // 空闲：固定标题
    try std.testing.expectEqualStrings(" 输入 ", inputBoxTitle(&state, &buf));

    // 生成中（有起始时间）：spinner + 生成中 + 秒数
    state.setStreamStatus(.running);
    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    state.stream_start_ms = now - 5000;
    const title = inputBoxTitle(&state, &buf);
    try std.testing.expect(std.mem.indexOf(u8, title, "生成中") != null);
    try std.testing.expect(std.mem.indexOf(u8, title, "5s") != null);
    // 首字符是盲文字符（三字节 UTF-8，首字节 0xE2）
    try std.testing.expect(title.len >= 3 and title[1] == 0xE2);

    // 生成中但无起始时间：不显示秒数（如压缩）
    state.stream_start_ms = -1;
    const no_secs = inputBoxTitle(&state, &buf);
    try std.testing.expect(std.mem.indexOf(u8, no_secs, "生成中") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_secs, "s ") == null);

    // 间隙里的一次性压缩（compact_live_running）：与手动压缩统一显示"压缩中"
    state.compact_live_running.store(true, .release);
    state.stream_start_ms = now - 5000;
    const mid_title = inputBoxTitle(&state, &buf);
    try std.testing.expect(std.mem.indexOf(u8, mid_title, "压缩中") != null);
    try std.testing.expect(std.mem.indexOf(u8, mid_title, "生成中") == null);
    try std.testing.expect(std.mem.indexOf(u8, mid_title, "5s") == null); // 压缩不显示秒数
    state.compact_live_running.store(false, .release);
    state.stream_start_ms = -1;

    // 压缩中：文案为"压缩中"
    state.setStreamStatus(.idle);
    state.compact_status.store(1, .release);
    try std.testing.expect(state.isCompacting());
    const compact_title = inputBoxTitle(&state, &buf);
    try std.testing.expect(std.mem.indexOf(u8, compact_title, "压缩中") != null);
    state.compact_status.store(0, .release);
}

test "输入框光标屏幕坐标：空/短文本/折行/视口滚动/视口外" {
    var ta = textarea_mod.TextArea{ .allocator = std.testing.allocator };
    defer ta.deinit();

    const content = Rect{ .x = 10, .y = 5, .width = 6, .height = 2 };

    // 空文本：内容区左上角
    try std.testing.expectEqual([2]u16{ 10, 5 }, inputCursorScreenPos(&ta, content).?);

    // 短文本：光标在末尾（文本宽度偏移）
    ta.insertBytes("abc");
    try std.testing.expectEqual([2]u16{ 13, 5 }, inputCursorScreenPos(&ta, content).?);

    // 折行：宽度 6，"abcdefg" → 光标在第二行第 1 列
    ta.insertBytes("defg");
    ta.applyViewport(6, 2);
    try std.testing.expectEqual([2]u16{ 11, 6 }, inputCursorScreenPos(&ta, content).?);

    // 视口滚动：view_start=1 时第二行显示为屏幕第一行
    ta.view_start = 1;
    try std.testing.expectEqual([2]u16{ 11, 5 }, inputCursorScreenPos(&ta, content).?);

    // 光标在视口外：返回 null（不定位真光标）
    ta.view_start = 0;
    const tiny = Rect{ .x = 10, .y = 5, .width = 6, .height = 1 };
    try std.testing.expect(inputCursorScreenPos(&ta, tiny) == null);

    // 内容区不可用：返回 null
    try std.testing.expect(inputCursorScreenPos(&ta, .{ .x = 0, .y = 0, .width = 0, .height = 0 }) == null);
}

test "进行中指示：drawInput 渲染（标题含盲文帧、边框忙碌变色）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer state.input.deinit();
    defer state.dialog_input.deinit();

    const area = Rect{ .x = 0, .y = 0, .width = 60, .height = 6 };

    // 忙碌（生成中）：边框保持青色 + 标题区出现盲文帧
    state.setStreamStatus(.running);
    state.stream_start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - 3000;
    var buf_busy = try tui.render.Buffer.init(std.testing.allocator, 60, 6);
    defer buf_busy.deinit();
    drawInput(&state, area, &buf_busy);
    try std.testing.expect(buf_busy.get(0, 0).?.fg.eql(tui.style.Color.cyan));
    var saw_braille = false;
    for (0..60) |x| {
        const c = buf_busy.get(@intCast(x), 0).?.char;
        if (c >= 0x2800 and c <= 0x28FF) saw_braille = true;
    }
    try std.testing.expect(saw_braille);

    // 压缩中（间隙里的一次性压缩）：边框换橙色强调色（与生成中区分）
    state.compact_live_running.store(true, .release);
    var buf_compacting = try tui.render.Buffer.init(std.testing.allocator, 60, 6);
    defer buf_compacting.deinit();
    drawInput(&state, area, &buf_compacting);
    try std.testing.expect(buf_compacting.get(0, 0).?.fg.eql(busy_accent));
    state.compact_live_running.store(false, .release);

    // 空闲：边框恢复品红、标题无盲文
    state.setStreamStatus(.idle);
    state.stream_start_ms = -1;
    var buf_idle = try tui.render.Buffer.init(std.testing.allocator, 60, 6);
    defer buf_idle.deinit();
    drawInput(&state, area, &buf_idle);
    try std.testing.expect(buf_idle.get(0, 0).?.fg.eql(tui.style.Color.magenta));
    for (0..60) |x| {
        const c = buf_idle.get(@intCast(x), 0).?.char;
        try std.testing.expect(c < 0x2800 or c > 0x28FF);
    }
}

/// 测试辅助：把整个 Buffer 拼为 ASCII 文本（宽字符与非 ASCII 以 '?' 占位，行列间无分隔）
fn gateBufferText(buf: *tui.render.Buffer, out: []u8) []const u8 {
    var n: usize = 0;
    for (0..buf.height) |row| {
        for (0..buf.width) |col| {
            if (n >= out.len) return out[0..n];
            const cell = buf.get(@intCast(col), @intCast(row)).?;
            out[n] = if (cell.char < 128) @intCast(cell.char) else '?';
            n += 1;
        }
    }
    return out[0..n];
}

test "启动闸门：正文折行（空格断行/硬断/宽字符）与弹窗高度自适应" {
    // 空格断行：宽度 10，"aaa bbb ccc"（11 列）→ 2 行
    try std.testing.expectEqual(@as(usize, 2), wrappedRowCount("aaa bbb ccc", 10));
    // 恰好放下：1 行
    try std.testing.expectEqual(@as(usize, 1), wrappedRowCount("aaa bbb", 7));
    // 硬断：无空格长词 → 按宽度切
    try std.testing.expectEqual(@as(usize, 3), wrappedRowCount("aaaaaaaaaaaaaaa", 6));
    // 中文按 2 列宽：宽度 10 每行 5 字
    try std.testing.expectEqual(@as(usize, 2), wrappedRowCount("十个汉字哦哦哦哦哦", 10));
    // 空串 1 行
    try std.testing.expectEqual(@as(usize, 1), wrappedRowCount("", 10));

    // 折行切分：区间内容正确且逐行推进
    {
        const text = "aaa bbb ccc";
        var it = wrapNextLine(text, 0, 10).?;
        try std.testing.expectEqualStrings("aaa bbb", text[0..it.end]);
        it = wrapNextLine(text, it.next, 10).?;
        try std.testing.expectEqualStrings("ccc", text[it.next - 3 .. it.end]);
    }

    // 长行不再画到边框外：弹窗渲染后，检查正文行的内容不越过右边框
    {
        const long_line = "this is a very long explanatory line that used to overflow the dialog border and paint outside it, which looked broken";
        const lines = [_][]const u8{ long_line, "" };
        const buttons = [_]GateButton{
            .{ .label = "[ No ]", .choice = .quit },
            .{ .label = "[ Yes ]", .choice = .proceed },
        };
        var buf = try tui.render.Buffer.init(std.testing.allocator, 80, 20);
        defer buf.deinit();
        drawGateFrame(&buf, false, " gate ", &lines, &buttons, 1);

        // 定位弹窗边框：找到 '╭'（左上角）同行最右的 '╮'（右上角）
        var box_left: ?u16 = null;
        var box_right: ?u16 = null;
        var box_top: ?u16 = null;
        outer: for (0..buf.height) |row| {
            for (0..buf.width) |col| {
                const cell = buf.get(@intCast(col), @intCast(row)).?;
                if (cell.char == '╭') {
                    box_top = @intCast(row);
                    box_left = @intCast(col);
                    var x = buf.width;
                    while (x > col) {
                        x -= 1;
                        const c2 = buf.get(x, @intCast(row)).?;
                        if (c2.char == '╮') {
                            box_right = x;
                            break;
                        }
                    }
                    break :outer;
                }
            }
        }
        try std.testing.expect(box_left != null and box_right != null and box_top != null);
        const l = box_left.?;
        const r = box_right.?;
        const top = box_top.?;
        try std.testing.expect(r > l + 4);

        // 弹窗区域内所有行：左右边框字符必须就位（正文没有画上去）
        var row: u16 = top;
        while (row < buf.height) : (row += 1) {
            const left_cell = buf.get(l, row).?;
            if (left_cell.char == ' ') {
                // 弹窗到此结束
                break;
            }
            try std.testing.expect(left_cell.char == '│' or left_cell.char == '╰' or left_cell.char == '╭');
            const right_cell = buf.get(r, row).?;
            try std.testing.expect(right_cell.char == '│' or right_cell.char == '╯' or right_cell.char == '╮');
            // 右边框之外必须为空
            var x = r + 1;
            while (x < buf.width) : (x += 1) {
                const cell = buf.get(x, row).?;
                try std.testing.expect(cell.char == ' ');
            }
        }
    }

    // 两行文本都应完整显示（不因单行过长而挤掉后文）
    {
        const lines = [_][]const u8{
            "first line is long enough to wrap once at least in a narrow dialog box for sure",
            "SECOND_LINE_MARKER",
        };
        const buttons = [_]GateButton{.{ .label = "[ ok ]", .choice = .quit }};
        var buf = try tui.render.Buffer.init(std.testing.allocator, 60, 20);
        defer buf.deinit();
        drawGateFrame(&buf, true, " t ", &lines, &buttons, 0);
        var out: [60 * 20]u8 = undefined;
        var n: usize = 0;
        for (0..buf.height) |row| {
            for (0..buf.width) |col| {
                const cell = buf.get(@intCast(col), @intCast(row)).?;
                out[n] = if (cell.char < 128) @intCast(cell.char) else '?';
                n += 1;
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, out[0..n], "SECOND_LINE_MARKER") != null);
    }
}

test "启动闸门：弹窗渲染含关键内容（标题/说明/按钮/项目地址）" {
    const alloc = std.testing.allocator;

    // 升级询问弹窗：备份名与两个按钮的 ASCII 部分必须出现
    {
        const lines = [_][]const u8{
            "old schema v6 != v7, rename to skynet.old.db?",
            "(data is preserved as-is), and create a new skynet.db?",
            "",
            "the old conversations stay in skynet.old.db; ask AI to migrate it later",
            "with a one-off script (Python sqlite3 is best suited)",
            "or ask SkyNet right here.",
            "",
            "note: no built-in auto-migration by design; see README",
            "",
        };
        const buttons = [_]GateButton{
            .{ .label = "[ No: quit ]", .choice = .quit },
            .{ .label = "[ Yes: rename & continue ]", .choice = .proceed },
        };
        var buf = try tui.render.Buffer.init(alloc, 110, 15);
        defer buf.deinit();
        drawGateFrame(&buf, false, " legacy db detected ", &lines, &buttons, 1);
        var out: [110 * 15]u8 = undefined;
        const text = gateBufferText(&buf, &out);
        try std.testing.expect(std.mem.indexOf(u8, text, "skynet.old.db") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "[ No: quit ]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "[ Yes: rename & continue ]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "legacy db detected") != null);
    }

    // 降级告知弹窗：项目地址与单一按钮必须出现
    {
        const lines = [_][]const u8{
            "db schema v8 is newer than program v7",
            "refusing to open; no modification will be made",
            "",
            "please upgrade SkyNet and retry:",
            "https://github.com/NeonMedusa/SkyNet",
            "",
            "",
        };
        const buttons = [_]GateButton{.{ .label = "[ Got it ]", .choice = .quit }};
        var buf = try tui.render.Buffer.init(alloc, 110, 13);
        defer buf.deinit();
        drawGateFrame(&buf, true, " database too new ", &lines, &buttons, 0);
        var out: [110 * 13]u8 = undefined;
        const text = gateBufferText(&buf, &out);
        try std.testing.expect(std.mem.indexOf(u8, text, "https://github.com/NeonMedusa/SkyNet") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "[ Got it ]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "database too new") != null);
    }
}

test "进行中指示：帮助栏切换（含 Ctrl+Q / 排队提示；菜单不覆盖）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    var line: [160]u8 = undefined;

    // 空闲：常规提示
    {
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        const text = std.mem.trimEnd(u8, &line, " ");
        // renderRowText 会把中文置换为 '?'，故用 ASCII 判别串
        try std.testing.expect(std.mem.indexOf(u8, text, "[Ctrl+J]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "[Enter]") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+Q") == null);
    }

    // 生成中：排队 + 中断提示
    {
        state.setStreamStatus(.running);
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        const text = std.mem.trimEnd(u8, &line, " ");
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+Q") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "PgUp") != null);
        state.setStreamStatus(.idle);
    }

    // 压缩中：仅中断压缩
    {
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        state.compact_status.store(1, .release);
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        const text = std.mem.trimEnd(u8, &line, " ");
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+Q") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "PgUp") == null); // 压缩提示不含滚动键
        state.compact_status.store(0, .release);
    }

    // 菜单打开时（即使生成中）：显示菜单自身的按键说明，不覆盖
    {
        state.setStreamStatus(.running);
        state.mode = .model_select;
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        const text = std.mem.trimEnd(u8, &line, " ");
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+A") != null); // 菜单提示未被覆盖
        try std.testing.expect(std.mem.indexOf(u8, text, "Ctrl+Q") == null);
        state.mode = .normal;
        state.setStreamStatus(.idle);
    }
}

/// 测试辅助：把一行单元格转成 ASCII 文本（宽字符以 '?' 占位）
fn renderRowText(buf: *tui.render.Buffer, out: *[160]u8) void {
    for (0..buf.width) |i| {
        const cell = buf.get(@intCast(i), 0).?;
        out[i] = if (cell.char < 128) @intCast(cell.char) else '?';
    }
}

test "流式追加消息：上翻阅读时保持视口不动（锚点模型）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    state.addUserMessage("hi");
    try std.testing.expect(state.follow_tail);

    // 上翻阅读：进入锚定态（锚点指向已读位置）
    state.anchor_msg = 0;
    state.anchor_row = 0;
    state.follow_tail = false;

    // 流式追加（工具调用行 / 工具块 / 多行内容）
    state.addStreamMessage("→ Read foo.zig", tool_call_style);
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"echo hi\"}", .shell));
    state.addStreamMessage("a\nb\nc", .{});

    // 锚点模型：锚点指向的视口首行内容不变（仍是 msg0 的第 0 行）——不跳变
    try std.testing.expectEqual(@as(usize, 0), state.anchor_msg);
    try std.testing.expectEqual(@as(usize, 0), state.anchor_row);
    try std.testing.expect(!state.follow_tail);

    // 贴底（跟随态）：新内容自动跟随（绘制时锚点重算到尾部）
    state.follow_tail = true;
    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 6);
    defer buf.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 6 }, &buf);
    try std.testing.expect(state.follow_tail);
}

test "启动恢复：打开会话即记录访问，重启加载的是它（非最大 id）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const db_path = "skynet_test_lastvisit.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var db = try db_mod.Db.openFile(std.testing.allocator, io, db_path);
    defer db.deinit();

    // A 先建、B 后建（B 的 id 更大且最近发过消息）
    const sid_a = try db.createSession("我上次访问的会话");
    const sid_b = try db.createSession("id 更大但久未用");
    _ = try db.insertMessage(.{ .session_id = sid_b, .role = "user", .content = "很久以前在 B 聊过" });
    try db.sess.exec("UPDATE \"session\" SET last_active_at = 1000 WHERE id = ?", .{sid_a});
    try db.sess.exec("UPDATE \"session\" SET last_active_at = 2000 WHERE id = ?", .{sid_b});

    // 模拟：用户打开了 A（不发言）后退出 → A 被标记为最近访问
    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.db = db_mod.Db.openFile(std.testing.allocator, io, db_path) catch null;
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }
    state.loadSessionContent(sid_a);
    try std.testing.expectEqual(sid_a, state.session_id);

    // 模拟重启：latestSession 必须返回 A（旧实现按 id 最大会返回 B）
    const latest = (try db.latestSession()).?;
    try std.testing.expectEqual(sid_a, latest.id);
}

test "空占位的流式消息移除：锚点指向的内容不动（锚点模型）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    state.addMessage("已有消息", .{});
    // 锚定在第一条消息首行（上翻阅读）
    state.anchor_msg = 0;
    state.anchor_row = 0;
    state.follow_tail = false;

    // 新建空流式消息（追加在末尾，不影响锚点）
    _ = state.ensureStreamingMessage();
    try std.testing.expectEqual(@as(usize, 0), state.anchor_msg);
    try std.testing.expectEqual(@as(usize, 0), state.anchor_row);

    // 回合结束时回收空消息 → 锚点指向的内容仍不变
    state.closeCurrentTurn();
    try std.testing.expectEqual(@as(usize, 0), state.anchor_msg);
    try std.testing.expectEqual(@as(usize, 0), state.anchor_row);
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
}

test "上翻阅读：工具调用追加消息后端到端视口不变" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 10 条历史消息（各 1 行 + 间隔 = 19 行），上翻到中途（锚定第 5 条）
    for (0..10) |i| {
        var b: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&b, "历史消息 {d}", .{i}) catch unreachable;
        state.addMessage(text, .{});
    }
    state.anchor_msg = 5;
    state.anchor_row = 0;
    state.follow_tail = false;

    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 10);
    defer buf.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 10 }, &buf);
    var row0_before: [160]u8 = undefined;
    renderRowText(&buf, &row0_before);
    const row0_text = std.mem.trimEnd(u8, &row0_before, " ");
    try std.testing.expect(row0_text.len > 0); // 确有内容可比

    // 工具调用行（流式路径）：首行内容必须原地不动
    state.addStreamMessage("→ Read foo.zig", tool_call_style);
    var buf2 = try tui.render.Buffer.init(std.testing.allocator, 40, 10);
    defer buf2.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 10 }, &buf2);
    var row0_after: [160]u8 = undefined;
    renderRowText(&buf2, &row0_after);
    try std.testing.expectEqualStrings(row0_text, std.mem.trimEnd(u8, &row0_after, " "));

    // 工具块 + 新一轮思考（ensureStreamingMessage 新建消息）同样不移动
    try std.testing.expect(state.beginToolBlock("bash", "{\"command\":\"zig build\"}", .shell));
    state.appendStreamReasoning("再想想");
    var buf3 = try tui.render.Buffer.init(std.testing.allocator, 40, 10);
    defer buf3.deinit();
    drawMessages(&state, .{ .x = 0, .y = 0, .width = 40, .height = 10 }, &buf3);
    var row0_after2: [160]u8 = undefined;
    renderRowText(&buf3, &row0_after2);
    try std.testing.expectEqualStrings(row0_text, std.mem.trimEnd(u8, &row0_after2, " "));
}

test "懒加载：与全量加载的显示条目逐条等价（含工具行/思考/摘要）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path: [:0]const u8 = "skynet_test_lazy_equiv.db";
    const cleanup = [_][]const u8{ "skynet_test_lazy_equiv.db", "skynet_test_lazy_equiv.db-wal", "skynet_test_lazy_equiv.db-shm" };
    for (cleanup) |f| Io.Dir.cwd().deleteFile(io, f) catch {};
    defer for (cleanup) |f| Io.Dir.cwd().deleteFile(io, f) catch {};

    var full = AppState{};
    full.io = io;
    full.allocator = alloc;
    full.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (full.db) |*d| d.deinit();
    const sid = try full.db.?.createSession("");
    defer {
        for (full.messages.items) |m| full.freeDisplayMessage(m);
        full.messages.deinit(alloc);
        for (full.history.items) |m| freeMessage(alloc, m);
        full.history.deinit(alloc);
    }

    // 完整序列：user / 思考+read 调用轮 / 工具结果 / bash 块 / 失败行 / edit 块 / 最终回答
    _ = try full.db.?.insertMessage(.{ .session_id = sid, .role = "user", .content = "改代码" });
    _ = try full.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .reasoning = "先看看",
        .reasoning_ms = 800,
        .tool_calls = "[{\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}]",
    });
    _ = try full.db.?.insertMessage(.{ .session_id = sid, .role = "tool", .content = "file body", .tool_call_id = "c1", .tool_name = "read" });
    _ = try full.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = "[{\"id\":\"c2\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"zig build\\\"}\"}]",
    });
    _ = try full.db.?.insertMessage(.{ .session_id = sid, .role = "tool", .content = "ok\n", .tool_call_id = "c2", .tool_name = "bash" });
    _ = try full.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = "[{\"id\":\"c3\",\"name\":\"edit\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}]",
    });
    _ = try full.db.?.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "Successfully replaced 1 block(s)",
        .tool_call_id = "c3",
        .tool_name = "edit",
        .tool_display = "  1 - old\n  1 + new",
    });
    _ = try full.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "改好了",
        .reasoning = "总结一下",
        .reasoning_ms = 300,
    });

    // 全量加载（windowing 关闭）
    full.session_id = sid;
    full.loadSessionContent(sid);
    const full_count = full.messages.items.len;
    try std.testing.expect(full_count > 0);

    // 懒加载（windowing 开启）：同一库、同一会话
    var lazy = AppState{};
    lazy.io = io;
    lazy.allocator = alloc;
    lazy.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (lazy.db) |*d| d.deinit();
    lazy.windowing_enabled = true;
    defer {
        for (lazy.messages.items) |m| lazy.freeDisplayMessage(m);
        lazy.messages.deinit(alloc);
        for (lazy.history.items) |m| freeMessage(alloc, m);
        lazy.history.deinit(alloc);
    }
    lazy.loadSessionContent(sid);

    // 条目数一致
    try std.testing.expectEqual(full_count, lazy.messages.items.len);
    // 逐条：类型 / db_id / user 标记一致
    for (full.messages.items, lazy.messages.items) |fm, lm| {
        try std.testing.expectEqual(fm.entry_kind, lm.entry_kind);
        try std.testing.expectEqual(fm.db_id, lm.db_id);
        try std.testing.expectEqual(fm.user, lm.user);
    }
    // 历史逐条一致（内容与工具字段）
    try std.testing.expectEqual(full.history.items.len, lazy.history.items.len);
    for (full.history.items, lazy.history.items) |fh, lh| {
        try std.testing.expectEqualStrings(fh.role, lh.role);
        try std.testing.expectEqualStrings(fh.content, lh.content);
        try std.testing.expectEqual(fh.db_id, lh.db_id);
    }
}

test "锚点：上滚后再下滚不会越过内容末尾（底部钳制）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.message_wrap_width = 40;
    state.message_visible_rows = 8;
    defer {
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }

    // 10 条消息（各 1 行 + 间隔 = 19 行），视口 8 行
    for (0..10) |i| {
        var b: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&b, "msg {d}", .{i}) catch unreachable;
        state.addMessage(text, .{});
    }

    var buf = try tui.render.Buffer.init(std.testing.allocator, 40, 8);
    defer buf.deinit();
    const area = Rect{ .x = 0, .y = 0, .width = 40, .height = 8 };

    // 上滚 20 行 → 锚定态
    state.scrollUp(20);
    drawMessages(&state, area, &buf);
    try std.testing.expect(!state.follow_tail);

    // 下滚 100 行（远超剩余内容）：到底后必须回跟随态，且不得停在半空
    var k: usize = 0;
    while (k < 100) : (k += 1) {
        state.scrollDown(10);
        drawMessages(&state, area, &buf);
        if (state.follow_tail) break;
    }
    try std.testing.expect(state.follow_tail);

    // 跟随态下：尾部视口首行 = 内容末尾 - 8 行（总 19 行 → 首行 11）
    var total: usize = 0;
    for (state.messages.items, 0..) |*m, i| {
        total += messageRowCountCached(m, 40);
        if (i + 1 < state.messages.items.len) total += 1;
    }
    try std.testing.expectEqual(@as(usize, 19), total);
    // 锚点应指向"内容末尾 - 8 行"（首行 11）：msg5 的第 1 行（每条 2 行：内容 + 间隔）
    try std.testing.expectEqual(@as(usize, 5), state.anchor_msg);
    try std.testing.expectEqual(@as(usize, 1), state.anchor_row);
}
test "锚点：长消息尾部时，视口跨界消息保持加载（前向覆盖含 anchor_row）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    if (std.Io.Dir.cwd().access(io, "tmp/live/live2.db", .{})) |_| {} else |_| return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.db = db_mod.Db.openFile(std.testing.allocator, io, "tmp/live/live2.db") catch return error.SkipZigTest;
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
    }
    state.windowing_enabled = true;
    state.message_visible_rows = 40;
    state.loadSessionContent(12);

    // 找 19369（894 行的长消息）
    var ix: ?usize = null;
    for (state.messages.items, 0..) |m, k| {
        if (m.db_id == 19369) {
            ix = k;
            break;
        }
    }
    const long_idx = ix orelse return error.SkipZigTest;
    const rows69 = state.msgRows(long_idx, 120);
    try std.testing.expect(rows69 >= 200); // 确认是长消息（≥ keep+viewport）

    // 第一步：让 19370 处于加载状态（把锚点放到 19370 上跑一次窗口）
    state.follow_tail = false;
    state.anchor_msg = long_idx + 1;
    state.anchor_row = 0;
    updateMessageWindow(&state, 120, 40);
    try std.testing.expect(state.messages.items[long_idx + 1].content_loaded);

    // 第二步：锚点放回 19369 尾部（视口跨界到 19370）。
    // 注意：行数取"当前真实值"——首帧的 894 可能是壳估算，物化后以实际为准。
    const real_rows = state.msgRows(long_idx, 120);
    state.anchor_msg = long_idx;
    state.anchor_row = real_rows -| 3; // 仅剩 3 行 → 视口必跨界到 19370
    updateMessageWindow(&state, 120, 40);

    // 19370 在视口内 → 必须保持加载（修复前会被误卸载 → 绘制空白）
    try std.testing.expect(state.messages.items[long_idx + 1].content_loaded);
}

test "会话重命名：Ctrl+R 进入、输入替换、Enter 保存落库" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const db_path = "skynet_test_rename.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    state.db = try db_mod.Db.openFile(std.testing.allocator, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.input.deinit();
        state.dialog_input.deinit();
    }

    const sid = try state.db.?.createSession("旧标题");
    state.session_id = sid;

    // 打开会话选择并选中该会话（第 0 项是"新建会话"，故 +1）
    state.openSessionSelect(null);
    try std.testing.expectEqual(Mode.session_select, state.mode);
    state.session_select_index = 1;
    try std.testing.expectEqual(sid, state.session_list[0].id);

    // Ctrl+R 进入重命名：标题预填、光标在末尾、不预选（用户按需 Ctrl+A）
    state.startSessionRename(state.session_list[0]);
    try std.testing.expectEqual(Mode.session_rename, state.mode);
    try std.testing.expectEqualStrings("旧标题", state.dialog_input.value());
    try std.testing.expect(state.dialog_input.sel_range == null);
    try std.testing.expectEqual(state.dialog_input.value().len, state.dialog_input.cursor);

    // Ctrl+A 全选 → 输入替换
    state.dialog_input.sel_range = .{ 0, state.dialog_input.value().len };
    const r = state.dialogSelectionRange().?;
    state.dialog_input.deleteRange(r[0], r[1]);
    state.dialog_input.insertBytes("新标题 v2");

    // Enter 保存
    state.commitSessionRename();
    try std.testing.expectEqual(Mode.session_select, state.mode);
    const row = (try state.db.?.sessionInfo(sid)).?;
    try std.testing.expectEqualStrings("新标题 v2", row.title);

    // 空标题不允许保存（保持原标题、停在重命名模式）
    state.startSessionRename(state.session_list[0]);
    state.dialog_input.clear(); // 清空内容（无选区）
    state.commitSessionRename();
    try std.testing.expectEqual(Mode.session_rename, state.mode);
    const row2 = (try state.db.?.sessionInfo(sid)).?;
    try std.testing.expectEqualStrings("新标题 v2", row2.title);
}

test "表单字段：Ctrl+A 全选、选区删除、插入替换" {
    var state = AppState{};
    state.allocator = std.testing.allocator;

    // 预填密钥字段
    state.provider_form_key.insertBytes("sk-abcdef123456");
    state.provider_form_field = 2;
    const input = state.providerFormActiveInput();
    try std.testing.expectEqualStrings("sk-abcdef123456", input.value());

    // Ctrl+A 全选 → 选区覆盖全部
    input.selectAll();
    try std.testing.expectEqual(@as(usize, 15), input.selectionRange().?[1]);

    // 全选删除（模拟 Ctrl+X 的删除部分：写剪贴板由生产路径负责）
    input.deleteSelection();
    try std.testing.expectEqualStrings("", input.value());

    // 插入替换选区
    input.insertBytes("old-key");
    input.selectAll();
    input.insertBytes("new-key");
    try std.testing.expectEqualStrings("new-key", input.value());

    // 部分选区删除
    input.sel_range = .{ 0, 4 }; // "new-"
    input.deleteSelection();
    try std.testing.expectEqualStrings("key", input.value());
}

test "会话重命名：对话框渲染（标题提示 + 输入内容 + 帮助行 + 光标定位）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    state.dialog_input.draw_fake_cursor = false; // 用真实终端光标（与生产一致）
    defer state.dialog_input.deinit();

    state.rename_session_id = 42;
    state.dialog_input.insertBytes("我的新标题");
    state.mode = .session_rename;

    var buf = try tui.render.Buffer.init(std.testing.allocator, 100, 30);
    defer buf.deinit();

    state.term_cursor_valid = false;
    const area = Rect{ .x = 0, .y = 0, .width = 100, .height = 30 };
    drawRenameOverlay(&state, area, &buf);

    // 转成 ASCII 文本检查关键内容（宽字符以 ? 占位）
    var text: [100 * 30 + 30]u8 = undefined;
    var n: usize = 0;
    var y: u16 = 0;
    while (y < 30) : (y += 1) {
        var x: u16 = 0;
        while (x < 100) : (x += 1) {
            const cell = buf.get(x, y).?;
            text[n] = if (cell.char < 128) @intCast(cell.char) else '?';
            n += 1;
        }
        text[n] = '\n';
        n += 1;
    }
    const all = text[0..n];
    try std.testing.expect(std.mem.indexOf(u8, all, "重命名会话") != null or std.mem.indexOf(u8, all, "?") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "#42") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "Enter") != null);
    // 真实终端光标坐标已写入（在对话框内，且与输入文本末列对齐）
    try std.testing.expect(state.term_cursor_valid);
    try std.testing.expect(state.term_cursor_x > 0 and state.term_cursor_y > 0);
}

test "提供商表单：绘制后真实终端光标定位到当前字段" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer {
        state.input.deinit();
        state.dialog_input.deinit();
    }

    state.mode = .provider_add;
    state.provider_form_field = 2; // 密钥字段
    state.provider_form_key.insertBytes("sk-123456");
    state.providerFormUpdateFocus();

    var buf = try tui.render.Buffer.init(std.testing.allocator, 80, 24);
    defer buf.deinit();

    state.term_cursor_valid = false;
    drawFrame(&state, &buf);

    // 真实终端光标已定位（在密钥字段的插入点：字段起点 + 9 列）
    try std.testing.expect(state.term_cursor_valid);
    try std.testing.expect(state.term_cursor_x > 0 and state.term_cursor_y > 0);
}

test "主输入框：方向键折叠选区（左/右到边缘，Home/End 清除）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    defer state.input.deinit();

    state.input.insertBytes("hello world");
    // 模拟框选 [2, 8)
    state.sel_area = .input;
    state.sel_active = true;
    state.sel_anchor = .{ .off = 2 };
    state.sel_current = .{ .off = 8 };

    // 左方向键：折叠到左边缘，选区清除
    state.handleNormalKey(.{ .code = .left });
    try std.testing.expectEqual(@as(usize, 2), state.input.cursor);
    try std.testing.expect(!state.sel_active);

    // 重新选区，右方向键：折叠到右边缘
    state.sel_active = true;
    state.sel_anchor = .{ .off = 2 };
    state.sel_current = .{ .off = 8 };
    state.handleNormalKey(.{ .code = .right });
    try std.testing.expectEqual(@as(usize, 8), state.input.cursor);
    try std.testing.expect(!state.sel_active);

    // Home：清除选区并移到行首（Home/End 不折叠到边缘，而是清除后执行自身语义）
    state.sel_active = true;
    state.sel_anchor = .{ .off = 2 };
    state.sel_current = .{ .off = 8 };
    state.handleNormalKey(.{ .code = .home });
    try std.testing.expectEqual(@as(usize, 0), state.input.cursor);
    try std.testing.expect(!state.sel_active);

    // End：清除选区并移到行尾
    state.sel_active = true;
    state.sel_anchor = .{ .off = 2 };
    state.sel_current = .{ .off = 8 };
    state.handleNormalKey(.{ .code = .end });
    try std.testing.expectEqual(@as(usize, 11), state.input.cursor);
    try std.testing.expect(!state.sel_active);

    // 无选区时左键正常移动一格
    state.input.cursor = 5;
    state.handleNormalKey(.{ .code = .left });
    try std.testing.expectEqual(@as(usize, 4), state.input.cursor);
}

test "重命名框：鼠标坐标映射与拖选" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    state.dialog_input.draw_fake_cursor = false;
    defer state.dialog_input.deinit();

    state.rename_session_id = 7;
    state.dialog_input.insertBytes("hello world");
    state.mode = .session_rename;

    var buf = try tui.render.Buffer.init(std.testing.allocator, 100, 30);
    defer buf.deinit();

    // 绘制一次以记录字段屏幕区域
    const area = Rect{ .x = 0, .y = 0, .width = 100, .height = 30 };
    drawRenameOverlay(&state, area, &buf);
    const r = state.dialog_field_rect;
    try std.testing.expect(r.width > 0);

    // 坐标映射：行内第 3 列 → 字节偏移 3
    try std.testing.expectEqual(@as(usize, 3), state.dialogPointAt(r.x + 3, r.y).?);
    // 行外（y 不匹配）→ null
    try std.testing.expect(state.dialogPointAt(r.x + 3, r.y + 1) == null);
    // 字段左侧之外 → null
    if (r.x > 0) try std.testing.expect(state.dialogPointAt(r.x - 1, r.y) == null);

    // 模拟拖选：锚点 2 → 当前 8，选区应为 [2, 8)，光标在 8
    state.dialog_drag = .{ .active = true, .anchor = 2 };
    const off8 = state.dialogPointAt(r.x + 8, r.y).?;
    const a = state.dialog_drag.anchor;
    state.dialog_input.sel_range = .{ @min(a, off8), @max(a, off8) };
    state.dialog_input.cursor = off8;
    try std.testing.expectEqual([2]usize{ 2, 8 }, state.dialog_input.sel_range.?);
    try std.testing.expectEqual(@as(usize, 8), state.dialog_input.cursor);

    // 选区内容
    const sel = extractInputSelection(state.dialog_input.value(), 2, 8);
    try std.testing.expectEqualStrings("llo wo", sel);
}

test "会话工作目录：/cwd 切换、校验、落库、回退" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_workdir.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    // 准备一个真实子目录用于切换
    std.Io.Dir.cwd().createDirPath(io, "skynet_test_wd_target") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_wd_target") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    const sid = try state.db.?.createSession("wd-test");
    state.session_id = sid;
    {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        state.default_cwd = try alloc.dupe(u8, z);
    }

    // 初始：work_dir 为空 → 有效目录 = 启动目录
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir());

    // 切到不存在的目录 → 报错、保持不变
    try std.testing.expect(state.setWorkDir("skynet_no_such_dir_xyz") != null);
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir());

    // 切到真实子目录 → 成功、绝对路径、落库
    try std.testing.expect(state.setWorkDir("skynet_test_wd_target") == null);
    try std.testing.expect(std.mem.endsWith(u8, state.effectiveWorkDir(), "skynet_test_wd_target"));
    {
        const info = (try state.db.?.sessionInfo(sid)).?;
        try std.testing.expect(std.mem.endsWith(u8, info.work_dir, "skynet_test_wd_target"));
    }

    // 加载会话时恢复 work_dir（模拟重启：清内存 → loadWorkDirFor）
    state.replaceWorkDir(&.{}) catch {};
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir());
    state.loadWorkDirFor(sid);
    try std.testing.expect(std.mem.endsWith(u8, state.effectiveWorkDir(), "skynet_test_wd_target"));

    // 空参数 → 回到默认（落库清空）
    try std.testing.expect(state.setWorkDir("") == null);
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir());
    {
        const info = (try state.db.?.sessionInfo(sid)).?;
        try std.testing.expectEqualStrings("", info.work_dir);
    }

    // 目录被删后回退：切进去再删目录 → healWorkDir 检测失效并回退（+ 清库 + 通知）
    try std.testing.expect(state.setWorkDir("skynet_test_wd_target") == null);
    std.Io.Dir.cwd().deleteTree(io, "skynet_test_wd_target") catch {};
    try std.testing.expect(state.healWorkDir()); // 检测到失效并回退
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir());
    {
        const info = (try state.db.?.sessionInfo(sid)).?;
        try std.testing.expectEqualStrings("", info.work_dir); // 已清库
    }
    // 系统通知已发（显示 + 历史 + 落库）
    var found_notice = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "工作目录已失效") != null) found_notice = true;
    }
    try std.testing.expect(found_notice);
    // 再次 heal：无 work_dir → 不再重复通知
    try std.testing.expect(!state.healWorkDir());
}

test "cd 工具：切目录（job.cwd/落库/事件）与错误路径" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_cdtool.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }
    std.Io.Dir.cwd().createDirPath(io, "skynet_test_cd_target") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_cd_target") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        state.clearStreamEventsLocked();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    const sid = try state.db.?.createSession("cd-tool-test");
    state.session_id = sid;

    // 构造一个最小 job（execCdTool 需要 job.cwd/io/session_id_num/app）
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var job = StreamJob{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = "",
        .model = "",
        .endpoint = "",
        .api_key = "",
        .provider_name = "",
        .history = &.{},
    };
    defer job.arena.deinit();
    const job_arena = job.arena.allocator();
    {
        const z = try std.process.currentPathAlloc(io, job_arena);
        job.cwd = try job_arena.dupe(u8, z);
    }
    job.session_id_num = sid;
    job.db_path = try job_arena.dupeSentinel(u8, db_path, 0); // ensureWorkerDb 需要真实路径

    // 1) 正常切换：相对路径 → 绝对路径、job.cwd 更新、落库
    {
        const r = execCdTool(&job, job_arena, "{\"path\":\"skynet_test_cd_target\"}");
        defer job_arena.free(r.content);
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.endsWith(u8, job.cwd, "skynet_test_cd_target"));
        const info = (try state.db.?.sessionInfo(sid)).?;
        try std.testing.expect(std.mem.endsWith(u8, info.work_dir, "skynet_test_cd_target"));
        // work_dir_changed 事件已入队（pumpStream 消费后更新主线程 work_dir）
        state.pumpStream();
        try std.testing.expect(std.mem.endsWith(u8, state.effectiveWorkDir(), "skynet_test_cd_target"));
    }

    // 2) 不存在的目录 → 报错、job.cwd 不变
    {
        const before = job.cwd;
        const r = execCdTool(&job, job_arena, "{\"path\":\"no_such_dir_zzz\"}");
        defer job_arena.free(r.content);
        try std.testing.expect(r.is_error);
        try std.testing.expectEqualStrings(before, job.cwd);
    }

    // 3) 缺参数 → 报错
    {
        const r = execCdTool(&job, job_arena, "{}");
        defer job_arena.free(r.content);
        try std.testing.expect(r.is_error);
    }

    // 4) 裸 cd 判定
    try std.testing.expect(isBareCdCommand(job_arena, "{\"command\":\"cd src\"}"));
    try std.testing.expect(isBareCdCommand(job_arena, "{\"command\":\"cd\"}"));
    try std.testing.expect(!isBareCdCommand(job_arena, "{\"command\":\"cd src && ls\"}"));
    try std.testing.expect(!isBareCdCommand(job_arena, "{\"command\":\"ls\"}"));
}

test "路径中部截断：保留首尾、宽度自适应、UTF-8 安全" {
    var buf: [256]u8 = undefined;
    // 宽度足够：原样返回
    try std.testing.expectEqualStrings("/a/b", truncatePathMiddle(&buf, "/a/b", 20));
    // 超长：保留首尾、中间省略号
    const p = "C:\\Users\\32182\\Develop\\SkyNet";
    const out = truncatePathMiddle(&buf, p, 20);
    try std.testing.expect(std.mem.indexOf(u8, out, "…") != null);
    try std.testing.expect(std.mem.startsWith(u8, out, "C:\\"));
    try std.testing.expect(std.mem.endsWith(u8, out, "SkyNet"));
    try std.testing.expect(tui.render.stringWidth(out) <= 20);
    // 空间太小：省略
    try std.testing.expectEqualStrings("", truncatePathMiddle(&buf, p, 4));
    // 中文路径（宽字符）：不切断码点、宽度不超预算
    const cn = "C:\\项目\\超长的中文目录名称\\子目录\\最终目录";
    const out2 = truncatePathMiddle(&buf, cn, 24);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out2));
    try std.testing.expect(tui.render.stringWidth(out2) <= 24);
    try std.testing.expect(std.mem.startsWith(u8, out2, "C:\\"));
    try std.testing.expect(std.mem.endsWith(u8, out2, "目录"));
}

test "帮助栏：任何模式下都显示 cwd（含菜单模式）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.default_cwd = try std.testing.allocator.dupe(u8, "C:\\work\\proj");
    defer std.testing.allocator.free(state.default_cwd);

    var line: [160]u8 = undefined;

    // normal：显示 cwd
    {
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        try std.testing.expect(std.mem.indexOf(u8, &line, "C:\\work\\proj") != null);
    }

    // 菜单模式（session_select）：cwd 仍显示（此前会消失）
    {
        state.mode = .session_select;
        var buf = try tui.render.Buffer.init(std.testing.allocator, 160, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 160, .height = 1 }, &buf);
        renderRowText(&buf, &line);
        try std.testing.expect(std.mem.indexOf(u8, &line, "C:\\work\\proj") != null);
        // 右端仍是菜单自身的提示
        try std.testing.expect(std.mem.indexOf(u8, &line, "重命名") != null or std.mem.indexOf(u8, &line, "Ctrl+R") != null);
        state.mode = .normal;
    }

    // 窄窗口：cwd 与右侧提示不重叠（cwd 截断或省略）
    {
        var buf = try tui.render.Buffer.init(std.testing.allocator, 60, 1);
        defer buf.deinit();
        drawHelp(&state, .{ .x = 0, .y = 0, .width = 60, .height = 1 }, &buf);
        // 逐格转文本（只取实际宽度 60，避免读到未初始化字节）
        var narrow: [60]u8 = undefined;
        for (0..60) |i| {
            const cell = buf.get(@intCast(i), 0).?;
            narrow[i] = if (cell.char < 128) @intCast(cell.char) else '?';
        }
        const text = std.mem.trimEnd(u8, &narrow, " ");
        try std.testing.expect(std.mem.indexOf(u8, text, "[Esc]") != null); // 右侧提示完整
        try std.testing.expect(tui.render.stringWidth(text) <= 60);
        // cwd 被截断（含省略号）或不显示，但绝不与右侧重叠
        if (std.mem.indexOf(u8, text, "C:") != null) {
            const esc_pos = std.mem.indexOf(u8, text, "[Esc]").?;
            try std.testing.expect(std.mem.indexOf(u8, text[0..esc_pos], "proj") == null or std.mem.indexOf(u8, text[0..esc_pos], "…") != null);
        }
    }
}

test "系统通知：空闲立即落库显示；发送时转 user" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_sysnotice.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
    }
    const sid = try state.db.?.createSession("sysnotice-test");
    state.session_id = sid;

    // 1) 空闲：emitSystemNotice → 落库（role=system）+ 进历史 + 显示（不触发 askAI）
    state.emitSystemNotice("[工作目录已切换到: C:\\x]");
    try std.testing.expectEqual(@as(usize, 1), state.history.items.len);
    try std.testing.expectEqualStrings("system", state.history.items[0].role);
    try std.testing.expectEqualStrings("[工作目录已切换到: C:\\x]", state.history.items[0].content);
    try std.testing.expect(state.history.items[0].db_id > 0);
    try std.testing.expectEqual(@as(usize, 1), state.messages.items.len);
    try std.testing.expect(!state.messages.items[0].user); // 非用户消息
    {
        const rows = try state.db.?.loadMessages(sid);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("system", rows[0].role);
    }

    // 2) 发送时 system 转 user（网关兼容）
    const body = try ai.buildRequestBody(alloc, "m", state.history.items, &.{}, "s", .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"system\"") == null);

    // 3) 生成中：排队（kind=notice，不触发新回合）
    state.setStreamStatus(.running);
    state.emitSystemNotice("[工作目录已切换到: C:\\y]");
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqual(PendingKind.notice, state.pending_sends.items[0].kind);
    state.setStreamStatus(.idle);

    // 4) 队列顺序与 kind：notice 在 user 之前按序保存（flush 消费逻辑依赖此顺序）
    state.queuePendingSend("你好");
    try std.testing.expectEqual(@as(usize, 2), state.pending_sends.items.len);
    try std.testing.expectEqual(PendingKind.notice, state.pending_sends.items[0].kind);
    try std.testing.expectEqual(PendingKind.user, state.pending_sends.items[1].kind);
    // 手动模拟 flush 的 notice 消费（不依赖 provider 配置）
    {
        const item = state.takeFirstPendingSend().?;
        defer alloc.free(item.text);
        try std.testing.expectEqual(PendingKind.notice, item.kind);
        state.recordMessage("system", item.text, "", "", "", 0);
        state.addSystemNotice(item.text);
    }
    var sys_count: usize = 0;
    for (state.history.items) |m| {
        if (std.mem.eql(u8, m.role, "system")) sys_count += 1;
    }
    try std.testing.expect(sys_count >= 2);
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len); // user 仍在队列
}

test "生成中白名单：/cwd 放行（排队通知+预置 pending_work_dir）；/help 仍拦截" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    // 准备一个真实目录用于切换
    std.Io.Dir.cwd().createDirPath(io, "skynet_test_cwd_wl") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_cwd_wl") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        state.default_cwd = try alloc.dupe(u8, z);
    }

    state.setStreamStatus(.running);

    // /cwd <dir>：生成中放行 → 输入框清空 + pending_work_dir 设置 + 通知排队
    state.input.insertBytes("/cwd skynet_test_cwd_wl");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 0), state.input.value().len); // 已执行并清空
    try std.testing.expect(state.work_dir.len > 0); // 目录已切换
    try std.testing.expect(std.mem.endsWith(u8, state.work_dir, "skynet_test_cwd_wl"));
    // 生成中：通知排队（kind=notice）
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqual(PendingKind.notice, state.pending_sends.items[0].kind);
    // 生成中：pending_work_dir 已设（worker 下次工具执行前应用）
    try std.testing.expect(state.pending_work_dir != null);

    // /sessions：生成中仍拦截 → 输入框内容保留 + 无新排队
    state.input.insertBytes("/sessions");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len); // 未新增
    try std.testing.expectEqualStrings("/sessions", state.input.value()); // 保留未清空

    // /help（含别名 h / ?）：生成中放行 → 输入框清空 + 进入主菜单
    // 注：handleCommand 直接改 mode；handleNormalKey 是 normal 模式的分发入口
    state.input.clear(); // 上一步 /sessions 被拦截后内容仍在输入框
    state.input.insertBytes("/help");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 0), state.input.value().len); // 已执行并清空
    try std.testing.expectEqual(Mode.help_select, state.mode);
    state.mode = .normal;

    // /?（别名）：同样放行
    state.input.clear();
    state.input.insertBytes("/?");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 0), state.input.value().len);
    try std.testing.expectEqual(Mode.help_select, state.mode);
    state.mode = .normal;
}

test "生成中 /cwd：通知恰好显示一次（不重复上屏），样式为 system" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    std.Io.Dir.cwd().createDirPath(io, "skynet_test_dd2") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_dd2") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.stream_reasoning_buf.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        state.default_cwd = try alloc.dupe(u8, z);
    }

    // 生成中执行 /cwd：排队但不上屏（修复点）
    state.setStreamStatus(.running);
    state.input.insertBytes("/cwd skynet_test_dd2");
    state.last_key_ms = 0;
    state.handleNormalKey(.{ .code = .enter });
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);

    // 排队阶段：显示区不应出现通知（避免与注入事件重复）
    for (state.messages.items) |m| {
        try std.testing.expect(std.mem.indexOf(u8, m.content, "工作目录已切换") == null);
    }

    // 模拟 worker 在工具轮边界注入：push .system_notice 事件 + pump
    pushStreamEvent(&state, .system_notice, "", state.pending_sends.items[0].text, "", "", false);
    state.pumpStream();

    // 恰好一次显示，且是 system 样式（非 user 绿条）
    var count: usize = 0;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "工作目录已切换") != null) {
            count += 1;
            try std.testing.expect(!m.user); // 非 user 样式
            try std.testing.expectEqualStrings("[工作目录已切换到: ", m.content[0.."[工作目录已切换到: ".len]);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "cwd 对话框：预填/提交/无效路径留框/空输入关闭/菜单父级返回" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    std.Io.Dir.cwd().createDirPath(io, "skynet_test_cwd_dlg") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_cwd_dlg") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    defer {
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        state.default_cwd = try alloc.dupe(u8, z);
    }

    // 1) 打开（模拟 /cwd 无参）：预填 work_dir 本体（初始未设置 → 为空）、光标末尾、不预选
    state.startCwdEdit(null);
    try std.testing.expectEqual(Mode.cwd_edit, state.mode);
    try std.testing.expectEqualStrings("", state.dialog_input.value()); // work_dir 本体为空
    try std.testing.expect(state.dialog_input.sel_range == null);
    try std.testing.expectEqual(state.dialog_input.value().len, state.dialog_input.cursor);

    // 2) 无效路径：留框 + 错误信息
    state.dialog_input.clear();
    state.dialog_input.insertBytes("no_such_dir_zzz");
    state.commitCwdEdit();
    try std.testing.expectEqual(Mode.cwd_edit, state.mode); // 未关闭
    try std.testing.expect(state.cwd_edit_error_len > 0);

    // 3) 编辑后错误清除
    state.handleCwdEditKey(.{ .code = .{ .char = 'x' } });
    try std.testing.expectEqual(@as(usize, 0), state.cwd_edit_error_len);

    // 4) 有效路径：切换 + 关闭 + 通知（空闲立即落库显示）
    state.dialog_input.clear();
    state.dialog_input.insertBytes("skynet_test_cwd_dlg");
    state.commitCwdEdit();
    try std.testing.expectEqual(Mode.normal, state.mode);
    try std.testing.expect(std.mem.endsWith(u8, state.effectiveWorkDir(), "skynet_test_cwd_dlg"));
    var notice_shown = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "工作目录已切换到") != null) notice_shown = true;
    }
    try std.testing.expect(notice_shown);

    // 5) 空输入：重置为浮动（跟随启动目录）——方案 B 语义
    state.startCwdEdit(null);
    // 预填应为 work_dir 本体（此时是显式设置的路径）
    try std.testing.expect(std.mem.endsWith(u8, state.dialog_input.value(), "skynet_test_cwd_dlg"));
    state.dialog_input.clear();
    state.commitCwdEdit();
    try std.testing.expectEqual(Mode.normal, state.mode);
    try std.testing.expectEqualStrings(state.default_cwd, state.effectiveWorkDir()); // 浮动：回启动目录
    try std.testing.expectEqual(@as(usize, 0), state.work_dir.len); // 已清空

    // 6) 从帮助菜单进入：Esc 返回 help_select
    state.startCwdEdit(.help_select);
    try std.testing.expectEqual(Mode.cwd_edit, state.mode);
    state.handleCwdEditKey(.{ .code = .esc });
    try std.testing.expectEqual(Mode.help_select, state.mode);
    state.mode = .normal;

    // 7) 主输入框草稿不受影响（对话框独立）
    state.input.insertBytes("我的草稿");
    state.startCwdEdit(null);
    state.cancelCwdEdit();
    try std.testing.expectEqualStrings("我的草稿", state.input.value());
}

test "worker 目录失效：通知入队 + 事件清内存 + DB 清空（下个边界统一送达）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_healw.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }
    std.Io.Dir.cwd().createDirPath(io, "skynet_test_healw_dir") catch {};
    defer std.Io.Dir.cwd().deleteTree(io, "skynet_test_healw_dir") catch {};

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.stream_reasoning_buf.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    const sid = try state.db.?.createSession("healw-test");
    state.session_id = sid;
    state.default_cwd = blk: {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        break :blk try alloc.dupe(u8, z);
    };
    // 会话先切到目标目录（落库），模拟"用户切完后删除目录"
    // 平台无关的“绝对且不存在”路径（Linux 下 C:\\... 是相对路径，会触发 openDirAbsolute 断言）
    const ghost_dir = try std.fmt.allocPrint(alloc, "{s}{c}no_such_heal_dir", .{ state.default_cwd, std.fs.path.sep });
    defer alloc.free(ghost_dir);
    try state.db.?.setSessionWorkDir(sid, ghost_dir);

    // 构造 job：cwd 指向已不存在的目录
    var job = StreamJob{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = "",
        .model = "",
        .endpoint = "",
        .api_key = "",
        .provider_name = "",
        .history = &.{},
    };
    defer job.arena.deinit();
    const ja = job.arena.allocator();
    job.cwd = try ja.dupe(u8, ghost_dir);
    job.default_cwd = try ja.dupe(u8, state.default_cwd);
    job.db_path = try ja.dupeSentinel(u8, db_path, 0);
    job.session_id_num = sid;

    // 执行：应回退 cwd、入队通知、推 work_dir_changed（空文本）、清 DB
    healWorkerWorkDir(&job);
    try std.testing.expectEqualStrings(state.default_cwd, job.cwd);
    // 通知已入队（kind=notice），不在 worker 直接写历史
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
    try std.testing.expectEqual(PendingKind.notice, state.pending_sends.items[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, state.pending_sends.items[0].text, "失效") != null);
    try std.testing.expectEqual(@as(usize, 0), state.history.items.len); // 未直接写历史
    // DB 已清空
    try std.testing.expectEqualStrings("", (try state.db.?.sessionInfo(sid)).?.work_dir);
    // 事件：work_dir_changed（空文本）→ pump 后主线程内存清空
    state.pumpStream();
    try std.testing.expectEqual(@as(usize, 0), state.work_dir.len);
    // 再次 heal：cwd 已是有效目录 → 无操作、无重复入队
    healWorkerWorkDir(&job);
    try std.testing.expectEqual(@as(usize, 1), state.pending_sends.items.len);
}

test "cwd 对话框：预填 work_dir 本体（浮动为空 / 已设置为路径）" {
    var state = AppState{};
    state.allocator = std.testing.allocator;
    state.dialog_input.allocator = std.testing.allocator;
    defer state.dialog_input.deinit();
    state.default_cwd = try std.testing.allocator.dupe(u8, "C:\\start_dir");
    defer std.testing.allocator.free(state.default_cwd);

    // 浮动状态（work_dir 为空）：输入框应为空（而非预填启动目录）
    state.startCwdEdit(null);
    try std.testing.expectEqualStrings("", state.dialog_input.value());
    try std.testing.expectEqualStrings("留空 = 跟随启动目录", state.dialog_input.placeholder);

    // 已设置状态：预填 work_dir 本体
    state.work_dir = try std.testing.allocator.dupe(u8, "C:\\my\\proj");
    defer std.testing.allocator.free(state.work_dir);
    state.startCwdEdit(null);
    try std.testing.expectEqualStrings("C:\\my\\proj", state.dialog_input.value());
}

test "usage 播种：加载后用最后一条真实 usage 替代纯估算（含增量/边界）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_seedusage.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    const sid = try state.db.?.createSession("seed-test");
    state.session_id = sid;
    state.default_cwd = blk: {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        break :blk try alloc.dupe(u8, z);
    };

    // 构造：user + assistant（带真实 usage）+ user（锚点后的增量）
    _ = try state.db.?.insertMessage(.{ .session_id = sid, .role = "user", .content = "第一问" });
    _ = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "第一答",
        .input_tokens = 100_000,
        .cached_tokens = 99_000,
        .output_tokens = 500,
    });
    _ = try state.db.?.insertMessage(.{ .session_id = sid, .role = "user", .content = repeatBytes("x", 400) }); // 400B ≈ 100 tokens

    // 加载（走完整加载路径 → seedUsageFromDb 应用真实值）
    state.loadSessionContent(sid);

    // 播种生效：显示 = 服务端真实值原样（无估算）；锚点 = input + output（供压缩决策）
    try std.testing.expectEqual(@as(u64, 100_000), state.context_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 99_000), state.context_usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 500), state.context_usage.output_tokens);
    try std.testing.expectEqual(@as(usize, 3), state.usage_anchor_len.?); // 锚点行 idx=1 + 1
    try std.testing.expectEqual(@as(u64, 100_500), state.usage_anchor_tokens);
    // 尚未有"本轮"真实数据（CLI 契约）：估算标志保持 true
    try std.testing.expect(state.usage_estimated);

    // 边界 1：锚点行不在 history（模拟被压缩掉）→ 无锚点（压缩决策回退纯估算）；
    // 但显示仍用真实值（显示与锚点解耦）
    for (state.history.items) |m| freeMessage(alloc, m);
    state.history.clearRetainingCapacity();
    state.appendHistory("system", "sys"); // 无 db_id 的裸历史
    state.seedUsageFromDb();
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expectEqual(@as(u64, 100_000), state.context_usage.input_tokens); // 显示不受影响

    // 边界 2：会话无任何 usage 行 → 归零
    const sid2 = try state.db.?.createSession("no-usage");
    state.session_id = sid2;
    _ = try state.db.?.insertMessage(.{ .session_id = sid2, .role = "user", .content = "hi" });
    state.loadSessionContent(sid2);
    try std.testing.expect(state.usage_anchor_len == null);
    try std.testing.expectEqual(@as(u64, 0), state.context_usage.input_tokens);
}

test "启动兜底：ensureUsageDisplayed 不覆盖播种值（回归）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const alloc = std.testing.allocator;

    const db_path = "skynet_test_seedstartup.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
    Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-wal") catch {};
        Io.Dir.cwd().deleteFile(io, db_path ++ "-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.dialog_input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer {
        if (state.db) |*d| d.deinit();
        state.clearPendingSends();
        state.pending_sends.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.input.deinit();
        state.dialog_input.deinit();
        if (state.work_dir.len > 0) alloc.free(state.work_dir);
        if (state.default_cwd.len > 0) alloc.free(state.default_cwd);
    }
    const sid = try state.db.?.createSession("startup-seed");
    state.default_cwd = blk: {
        const z = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(z);
        break :blk try alloc.dupe(u8, z);
    };
    _ = try state.db.?.insertMessage(.{ .session_id = sid, .role = "user", .content = "问" });
    _ = try state.db.?.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "答",
        .input_tokens = 100_000,
        .cached_tokens = 99_000,
        .output_tokens = 500,
    });

    // 模拟启动序列：loadSessionContent（含播种）→ ensureUsageDisplayed（无操作）
    state.loadSessionContent(sid);
    const seeded_cached = state.context_usage.cached_tokens;
    const seeded_in = state.context_usage.input_tokens;
    try std.testing.expectEqual(@as(u64, 99_000), seeded_cached);
    try std.testing.expectEqual(@as(u64, 100_000), seeded_in);

    state.ensureUsageDisplayed(); // 不覆盖（新设计下无操作）
    try std.testing.expectEqual(seeded_cached, state.context_usage.cached_tokens);
    try std.testing.expectEqual(seeded_in, state.context_usage.input_tokens);

    // 切到无数据会话：归零（不残留上一会话的值）
    const sid2 = try state.db.?.createSession("empty");
    state.loadSessionContent(sid2);
    try std.testing.expectEqual(@as(u64, 0), state.context_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), state.context_usage.cached_tokens);
}

test "空闲看门狗：半开连接（不发送不关闭）时唤醒阻塞读（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.input.deinit();
    }

    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(std.testing.allocator, "mockhalf");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 加速退避 + 短看门狗（本测试验证"被唤醒→截断→重试"链路）
    const saved_delay = stream_retry_base_delay_ms;
    const saved_timeout = stream_idle_timeout_ms;
    stream_retry_base_delay_ms = 20;
    stream_idle_timeout_ms = 500; // 0.5s 无数据即唤醒
    defer {
        stream_retry_base_delay_ms = saved_delay;
        stream_idle_timeout_ms = saved_timeout;
    }

    state.askAI("触发半开连接");

    // 泵 + 看门狗直到回合结束（上限 20 秒：正常路径应在 1-3 秒内被唤醒并重试耗尽）
    var guard: usize = 0;
    while (state.streamStatus() != .idle and guard < 2000) : (guard += 1) {
        state.pumpStream();
        state.streamWatchdog();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());

    // 关键断言 1：看门狗确实开枪并成功唤醒（防"因连接被拒而平凡通过"的假阳性）
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) > 0);
    // 关键断言 2：最终回合因截断重试耗尽而收尾（友好截断文案，而非通用失败）
    var saw_truncated = false;
    var saw_failed = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "响应流未正常结束") != null) saw_truncated = true;
        if (std.mem.indexOf(u8, m.content, "AI 请求失败") != null) saw_failed = true;
    }
    try std.testing.expect(saw_truncated);
    try std.testing.expect(!saw_failed);
}

test "空闲看门狗：卡死时 Ctrl+Q 立即生效（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    var state = AppState{};
    state.io = io;
    state.allocator = std.testing.allocator;
    state.input.allocator = std.testing.allocator;
    defer {
        state.config.deinit(std.testing.allocator);
        for (state.history.items) |m| freeMessage(std.testing.allocator, m);
        state.history.deinit(std.testing.allocator);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(std.testing.allocator);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(std.testing.allocator);
        state.stream_buf.deinit(std.testing.allocator);
        state.stream_reasoning_buf.deinit(std.testing.allocator);
        state.input.deinit();
    }

    _ = state.config.appendProvider(std.testing.allocator, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(std.testing.allocator, "mockhalf");
    state.config.setCurrentModel(std.testing.allocator, "mock-model");

    // 禁用看门狗：卡死只能靠 Ctrl+Q 的唤醒解除（证明取消路径独立生效）
    const saved_timeout = stream_idle_timeout_ms;
    stream_idle_timeout_ms = 0;
    defer stream_idle_timeout_ms = saved_timeout;

    state.askAI("触发半开连接");

    // 等 worker 进入阻塞读（mock 已发部分 SSE；2s 足够）
    var guard: usize = 0;
    while (guard < 200) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.running, state.streamStatus());
    try std.testing.expectEqual(@as(usize, 0), state.stream_watch_wakes.load(.acquire));

    // Ctrl+Q：应立即唤醒阻塞读并进入取消收尾（而不是等到超时）
    state.cancelStream();
    guard = 0;
    while (state.streamStatus() != .idle and guard < 500) : (guard += 1) {
        state.pumpStream();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(StreamStatus.idle, state.streamStatus());
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) > 0);
}

test "空闲看门狗：手动压缩（异步）半开卡死时自动收尾（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_wd_compact_async.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_async.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_async.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_async.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_async.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.compact_buf.deinit(alloc);
        state.compact_reasoning_buf.deinit(alloc);
        state.input.deinit();
    }

    _ = state.config.appendProvider(alloc, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(alloc, "mockhalf");
    state.config.setCurrentModel(alloc, "mock-model");

    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    // 足够长的历史（保证自适应缩小时选得中可压缩区间）
    const f0 = repeatBytes("G0", 4000);
    _ = state.persistMessage(.{ .role = "user", .content = f0 });
    const f1 = repeatBytes("G1", 4000);
    _ = state.persistMessage(.{ .role = "assistant", .content = f1 });
    const f2 = repeatBytes("G2", 4000);
    _ = state.persistMessage(.{ .role = "user", .content = f2 });
    const f3 = repeatBytes("G3", 4000);
    _ = state.persistMessage(.{ .role = "assistant", .content = f3 });
    state.loadSessionContent(sid);

    const saved_timeout = stream_idle_timeout_ms;
    const saved_delay = stream_retry_base_delay_ms;
    stream_idle_timeout_ms = 500; // 0.5s 无数据即唤醒
    stream_retry_base_delay_ms = 20; // 加速重试退避（本测试含重试链路）
    defer {
        stream_idle_timeout_ms = saved_timeout;
        stream_retry_base_delay_ms = saved_delay;
    }

    state.runCompactCommand(0);

    // 泵 + 看门狗直到压缩收尾（上限 30 秒：唤醒→截断→重试耗尽→失败收尾，数秒内）
    var guard: usize = 0;
    while (state.compact_status.load(.acquire) != 0 and guard < 3000) : (guard += 1) {
        state.pumpCompaction();
        state.streamWatchdog();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u8, 0), state.compact_status.load(.acquire));
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) > 0);
    // 至少两次尝试（初次 + 至少一次重试；每次尝试都会在超时后被唤醒）
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) >= 2);
    // 压缩失败提示（而非永久"正在压缩…"）
    var saw_fail = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "压缩失败") != null) saw_fail = true;
    }
    try std.testing.expect(saw_fail);
}

test "空闲看门狗：工具轮中途压缩半开卡死时自动收尾（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_wd_compact_mid.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_mid.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_mid.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_mid.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_mid.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.compact_buf.deinit(alloc);
        state.compact_reasoning_buf.deinit(alloc);
        state.input.deinit();
    }

    _ = state.config.appendProvider(alloc, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(alloc, "mockhalf");
    state.config.setCurrentModel(alloc, "mock-model");

    const sid = try state.db.?.createSession("");
    state.session_id = sid;

    const job = try alloc.create(StreamJob);
    defer {
        job.arena.deinit();
        alloc.destroy(job);
    }
    job.* = .{
        .app = &state,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .io = io,
        .cwd = ".",
        .model = "mock-model",
        .endpoint = "http://127.0.0.1:18131/v1",
        .api_key = "x",
        .provider_name = "mockhalf",
        .db_path = db_path,
        .session_id_num = sid,
        .history = &.{},
        .auto_compact_pct = 0, // 自动压缩关闭：证明是 force（手动排队/中途）在起作用
        .context_window = 1_000_000,
        .keep_recent_tokens = 100,
    };
    const arena = job.arena.allocator();
    var hist = std.ArrayListUnmanaged(ai.Message).empty;
    try hist.append(arena, .{ .role = "system", .content = try arena.dupe(u8, system_prompt) });
    {
        // 直接落库并构造带 db_id 的历史条目（模拟 worker 已实时落库）
        const txt_u = try arena.dupe(u8, repeatBytes("AAAA", 2000));
        const row_u = state.persistMessage(.{ .role = "user", .content = txt_u });
        try hist.append(arena, .{ .role = "user", .content = txt_u, .db_id = row_u });
        const txt_a = try arena.dupe(u8, repeatBytes("BBBB", 2000));
        const row_a = state.persistMessage(.{ .role = "assistant", .content = txt_a });
        try hist.append(arena, .{ .role = "assistant", .content = txt_a, .db_id = row_a });
        const txt_u2 = try arena.dupe(u8, repeatBytes("CCCC", 500));
        const row_u2 = state.persistMessage(.{ .role = "user", .content = txt_u2 });
        try hist.append(arena, .{ .role = "user", .content = txt_u2, .db_id = row_u2 });
    }
    job.history = try hist.toOwnedSlice(arena);

    const saved_timeout = stream_idle_timeout_ms;
    const saved_delay = stream_retry_base_delay_ms;
    stream_idle_timeout_ms = 500;
    stream_retry_base_delay_ms = 20; // 加速重试退避
    defer {
        stream_idle_timeout_ms = saved_timeout;
        stream_retry_base_delay_ms = saved_delay;
    }

    // compactJobHistory 阻塞执行（生产里跑在 stream worker 内）→ 测试用线程执行，
    // 主线程泵看门狗（模拟生产的主循环）
    const Runner = struct {
        job: *StreamJob,
        alloc: std.mem.Allocator,
        io: Io,
        result: *std.atomic.Value(bool),
        done: *std.atomic.Value(bool),
        fn run(ctx: *@This()) void {
            var db = db_mod.Db.openFile(ctx.alloc, ctx.io, ctx.job.db_path) catch {
                ctx.done.store(true, .release);
                return;
            };
            defer db.deinit();
            ctx.result.store(compactJobHistory(ctx.job, &db, true, 0), .release);
            ctx.done.store(true, .release);
        }
    };
    var result = std.atomic.Value(bool).init(true);
    var done = std.atomic.Value(bool).init(false);
    var runner = Runner{ .job = job, .alloc = alloc, .io = io, .result = &result, .done = &done };
    const th = try std.Thread.spawn(.{}, Runner.run, .{&runner});

    var guard: usize = 0;
    while (!done.load(.acquire) and guard < 3000) : (guard += 1) {
        state.pumpCompaction();
        state.streamWatchdog();
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(done.load(.acquire));
    if (done.load(.acquire)) th.join();
    // 半开 → 截断失败（而非挂起/成功）
    try std.testing.expect(!result.load(.acquire));
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) > 0);
    // 至少两次尝试（初次 + 至少一次重试）
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) >= 2);
    state.pumpCompaction(); // 收尾显示（失败提示）
    var saw_fail = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "压缩失败") != null) saw_fail = true;
    }
    try std.testing.expect(saw_fail);
}

test "空闲看门狗：同步压缩（主线程）半开卡死时自动收尾（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const db_path = "skynet_test_wd_compact_sync.db";
    Io.Dir.cwd().deleteFile(io, db_path) catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_sync.db-wal") catch {};
    Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_sync.db-shm") catch {};
    defer {
        Io.Dir.cwd().deleteFile(io, db_path) catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_sync.db-wal") catch {};
        Io.Dir.cwd().deleteFile(io, "skynet_test_wd_compact_sync.db-shm") catch {};
    }

    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    state.db = try db_mod.Db.openFile(alloc, io, db_path);
    defer if (state.db) |*d| d.deinit();
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.compact_buf.deinit(alloc);
        state.compact_reasoning_buf.deinit(alloc);
        state.input.deinit();
    }

    _ = state.config.appendProvider(alloc, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(alloc, "mockhalf");
    state.config.setCurrentModel(alloc, "mock-model");

    const sid = try state.db.?.createSession("");
    state.session_id = sid;
    state.appendHistory("system", system_prompt);
    const uid1 = state.persistMessage(.{ .role = "user", .content = "WD 用户问题一" });
    state.appendHistoryMessage(.{ .role = "user", .content = "WD 用户问题一", .db_id = uid1 });
    const aid1 = state.persistMessage(.{ .role = "assistant", .content = "WD 回答一" });
    state.appendHistoryMessage(.{ .role = "assistant", .content = "WD 回答一", .db_id = aid1 });
    const uid2 = state.persistMessage(.{ .role = "user", .content = "最后的问题" });
    state.appendHistoryMessage(.{ .role = "user", .content = "最后的问题", .db_id = uid2 });
    state.keep_recent_tokens = 1; // 保留窗口极小：只保留最后一个 user 及其后

    const saved_timeout = stream_idle_timeout_ms;
    const saved_delay = stream_retry_base_delay_ms;
    stream_idle_timeout_ms = 500;
    stream_retry_base_delay_ms = 20; // 加速重试退避
    defer {
        stream_idle_timeout_ms = saved_timeout;
        stream_retry_base_delay_ms = saved_delay;
    }

    // runCompaction 直接阻塞主线程（测试线程）执行：内部会临时起专用看门狗线程。
    // mock 侧 20s 读超时是安全网：万一看门狗失效也不会永久挂住（测试失败而非挂起）。
    const out = state.runCompaction(0);
    try std.testing.expect(out.err != null);
    try std.testing.expect(std.mem.indexOf(u8, out.err.?, "Truncated") != null);
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) > 0);
    // 至少两次尝试（初次 + 至少一次重试）
    try std.testing.expect(state.stream_watch_wakes.load(.acquire) >= 2);
}

test "空闲看门狗：模型列表拉取半开卡死时自动收尾（需 mock 18131）" {
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(std.testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    if (std.Io.Dir.cwd().access(io, "test/mock_halfopen_18131.running", .{})) |_| {} else |_| return error.SkipZigTest;
    if (!mockServerAlive(io, 18131)) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var state = AppState{};
    state.io = io;
    state.allocator = alloc;
    state.input.allocator = alloc;
    defer {
        state.config.deinit(alloc);
        for (state.history.items) |m| freeMessage(alloc, m);
        state.history.deinit(alloc);
        for (state.messages.items) |m| state.freeDisplayMessage(m);
        state.messages.deinit(alloc);
        state.clearStreamEventsLocked();
        state.stream_events.deinit(alloc);
        state.stream_buf.deinit(alloc);
        state.input.deinit();
    }

    _ = state.config.appendProvider(alloc, .{ .name = "mockhalf", .endpoint = "http://127.0.0.1:18131/v1" });
    state.config.setCurrentProvider(alloc, "mockhalf");
    state.config.setCurrentModel(alloc, "mock-model");

    const saved_timeout = stream_idle_timeout_ms;
    stream_idle_timeout_ms = 500; // 0.5s 无数据即唤醒
    defer stream_idle_timeout_ms = saved_timeout;

    // 直接阻塞测试线程执行（内部起专用看门狗线程）；
    // mock 侧 20s 读超时是安全网：万一看门狗失效也不会永久挂住（测试失败而非挂起）
    const ok = state.fetchModelsForProvider(0);
    try std.testing.expect(!ok);
    try std.testing.expect(state.models_watch_wakes.load(.acquire) > 0);
    var saw_fail = false;
    for (state.messages.items) |m| {
        if (std.mem.indexOf(u8, m.content, "获取模型列表失败") != null) saw_fail = true;
    }
    try std.testing.expect(saw_fail);
}

test "间距一致性：尾随换行数不同的正文渲染行数相同" {
    // 实测数据：assistant 正文尾随 \n\n（24 条）与 \n\n\n\n（5 条）应产生相同间距。
    // 修复前：2 行 vs 4 行间距；修复后：均 = 正文行数 + 1（消息间分隔）
    var a = Message{ .style = .{} };
    const c1 = try std.testing.allocator.dupe(u8, "正文内容\n\n");
    defer std.testing.allocator.free(c1);
    a.content = c1;
    a.md = try md_mod.parse(std.testing.allocator, c1, md_mod.default_styles);
    defer if (a.md) |md| md_mod.free(std.testing.allocator, md);

    var b = Message{ .style = .{} };
    const c2 = try std.testing.allocator.dupe(u8, "正文内容\n\n\n\n");
    defer std.testing.allocator.free(c2);
    b.content = c2;
    b.md = try md_mod.parse(std.testing.allocator, c2, md_mod.default_styles);
    defer if (b.md) |md| md_mod.free(std.testing.allocator, md);

    const rows_a = messageRowCount(a, 80);
    const rows_b = messageRowCount(b, 80);
    try std.testing.expectEqual(rows_a, rows_b); // 间距一致（修复前 2≠4）
    try std.testing.expectEqual(@as(usize, 1), rows_a); // 仅正文 1 行

    // 纯空白正文：不产生幽灵空行
    var c = Message{ .style = .{} };
    const c3 = try std.testing.allocator.dupe(u8, "\n\n\n");
    defer std.testing.allocator.free(c3);
    c.content = c3;
    c.md = try md_mod.parse(std.testing.allocator, c3, md_mod.default_styles);
    defer if (c.md) |md| md_mod.free(std.testing.allocator, md);
    try std.testing.expectEqual(@as(usize, 0), messageRowCount(c, 80));

    // 思考块 + 纯空白正文：不应留“思考与正文之间的空行”
    var d = Message{ .style = .{} };
    const r = try std.testing.allocator.dupe(u8, "思考内容");
    defer std.testing.allocator.free(r);
    const c4 = try std.testing.allocator.dupe(u8, "\n\n");
    defer std.testing.allocator.free(c4);
    d.reasoning = r;
    d.content = c4;
    d.md = try md_mod.parse(std.testing.allocator, c4, md_mod.default_styles);
    defer if (d.md) |md| md_mod.free(std.testing.allocator, md);
    // 折叠头 1 行 + 无正文（不留空行）= 1 行
    try std.testing.expectEqual(@as(usize, 1), messageRowCount(d, 80));
}
