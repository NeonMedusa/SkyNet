const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;
const config_mod = @import("config.zig");
const Log = @import("log.zig");
const proxy = @import("proxy.zig");

pub const Affinity = config_mod.Affinity;
pub const CacheRetention = config_mod.CacheRetention;
pub const Behavior = config_mod.Behavior;

pub const OpenAIConfig = struct {
    api_key: []const u8,
    model: []const u8 = "gpt-3.5-turbo",
    endpoint: []const u8 = "https://api.openai.com/v1/chat/completions",
    /// 会话路由标识（按对话稳定，用于 prompt 缓存亲和）
    session_id: []const u8 = "",
    /// 提供商请求行为（方言 / 缓存参数 / 额外头）
    behavior: config_mod.Behavior = .{},
};

/// 自定义 User-Agent（文档要求客户端标识自己而非通用 HTTP 库）
pub const user_agent = "SkyNet/0.1";

/// 端点主机名是否为 opencode.ai（仅该网关需要 x-opencode-session 等头）
pub const isOpenCodeEndpoint = config_mod.isOpenCodeHost;

/// 一次请求的 token 用量（流式最后一个 chunk 里带回）
pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: u64 = 0,
};

/// 会话路由标识最长 64 字符（OpenAI prompt_cache_key 限制）
fn clampSessionKey(buf: []u8, session_id: []const u8) []const u8 {
    if (session_id.len <= buf.len) return session_id;
    var end: usize = buf.len;
    while (end > 0 and (session_id[end] & 0xC0) == 0x80) end -= 1;
    @memcpy(buf[0..end], session_id[0..end]);
    return buf[0..end];
}

pub const ToolCall = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    /// 原始 JSON 参数文本
    arguments: []const u8 = "",
};

pub const Message = struct {
    role: []const u8,
    content: []const u8,
    /// 工具结果消息对应的调用 id（role = "tool"）
    tool_call_id: ?[]const u8 = null,
    /// 助手消息发起的工具调用
    tool_calls: ?[]const ToolCall = null,
    /// 助手消息的思考内容（仅本地使用；发送时按 behavior.interleaved 决定是否回传）
    reasoning: []const u8 = "",
    /// 落库行 id（0 = 未落库；仅本地使用，不参与请求序列化）
    db_id: i64 = 0,
    /// 已对 AI 折叠（仅本地使用；content 仍是全文，发请求前换 stub）
    folded: bool = false,
};

/// 工具定义（parameters 为 JSON Schema 文本）
pub const ToolSchema = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
};

/// 用 std.json.Value 构建请求体（正确处理 tool_calls / tools / 可选字段）
pub fn buildRequestBody(
    allocator: Allocator,
    model: []const u8,
    messages: []const Message,
    tools: []const ToolSchema,
    session_id: []const u8,
    behavior: Behavior,
) error{OutOfMemory}![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var root = std.json.ObjectMap{};
    try root.put(a, "model", .{ .string = model });
    // 不发送 temperature：使用服务端默认值（与 pi 一致；不同模型支持的取值范围不同）
    try root.put(a, "stream", .{ .bool = true });

    // 缓存亲和：prompt_cache_key / prompt_cache_retention / 流式 usage
    if (behavior.cache_key and session_id.len > 0) {
        var key_buf: [64]u8 = undefined;
        try root.put(a, "prompt_cache_key", .{ .string = try a.dupe(u8, clampSessionKey(&key_buf, session_id)) });
    }
    if (behavior.retention == .long) {
        try root.put(a, "prompt_cache_retention", .{ .string = "24h" });
    }
    if (behavior.include_usage) {
        var stream_options = std.json.ObjectMap{};
        try stream_options.put(a, "include_usage", .{ .bool = true });
        try root.put(a, "stream_options", .{ .object = stream_options });
    }

    // 输出上限（含思考；0 = 不发）。用户配置 + 按模型钳制后的值由调用方填入 behavior
    if (behavior.max_tokens > 0) {
        try root.put(a, "max_tokens", .{ .integer = @intCast(behavior.max_tokens) });
    }

    // 思考强度：openai 兼容发 reasoning_effort；DeepSeek 直连另需 thinking 开关
    // （DeepSeek 有效档位 high/max，关闭用 thinking.type=disabled）
    if (behavior.reasoning_effort.len > 0) {
        if (std.mem.eql(u8, behavior.reasoning_effort, "off")) {
            // off 的表达方式由能力表决定：部分模型（qwen 系等）只接受显式 none 才算关闭
            if (behavior.reasoning_off_none) {
                try root.put(a, "reasoning_effort", .{ .string = "none" });
            }
            if (behavior.deepseek_thinking) {
                var thinking = std.json.ObjectMap{};
                try thinking.put(a, "type", .{ .string = "disabled" });
                try root.put(a, "thinking", .{ .object = thinking });
            }
        } else {
            try root.put(a, "reasoning_effort", .{ .string = behavior.reasoning_effort });
            if (behavior.deepseek_thinking) {
                var thinking = std.json.ObjectMap{};
                try thinking.put(a, "type", .{ .string = "enabled" });
                try root.put(a, "thinking", .{ .object = thinking });
            }
        }
    }

    var msg_arr = std.json.Array.init(a);
    // 修复悬空工具调用（取消/中止导致结果缺失）后再序列化，避免服务端拒绝整个请求
    const repaired = try repairDanglingToolCalls(a, messages);
    for (repaired) |m| try msg_arr.append(try messageToValue(a, m, behavior.interleaved));
    try root.put(a, "messages", .{ .array = msg_arr });

    if (tools.len > 0) {
        var tool_arr = std.json.Array.init(a);
        for (tools) |t| {
            var fn_obj = std.json.ObjectMap{};
            try fn_obj.put(a, "name", .{ .string = t.name });
            try fn_obj.put(a, "description", .{ .string = t.description });
            const params_val: std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, a, t.parameters, .{}) catch
                .{ .object = std.json.ObjectMap{} };
            try fn_obj.put(a, "parameters", params_val);

            var tool_obj = std.json.ObjectMap{};
            try tool_obj.put(a, "type", .{ .string = "function" });
            try tool_obj.put(a, "function", .{ .object = fn_obj });
            try tool_arr.append(.{ .object = tool_obj });
        }
        try root.put(a, "tools", .{ .array = tool_arr });
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(std.json.Value{ .object = root }, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// 悬空工具调用修复时使用的固定结果文案（稳定字符串，利于前缀缓存）
pub const interrupted_tool_result = "[Tool execution was interrupted: no result was recorded. Re-invoke the tool if needed.]";

/// 修复悬空工具调用：assistant 消息声明的每个 tool_call 都必须有对应 tool 结果，
/// 否则多数服务端（OpenAI / Anthropic 兼容）会拒绝整个请求（取消/中止会留下这种消息）。
/// 在既有结果之后为缺失的调用补一条固定文案的错误结果；无悬空时原样返回。
///
/// 注意：这是**请求层**的修复，落库内容不变——因此请求体可能与 DB 历史不同
/// （补出的结果行不落库，靠固定文案在此处确定性重建）。做请求体对比/缓存分析时
/// 请以本函数的输出（buildRequestBody 的产物）为准，而非直接序列化 DB 行。
fn repairDanglingToolCalls(a: Allocator, messages: []const Message) error{OutOfMemory}![]const Message {
    var has_calls = false;
    for (messages) |m| {
        if (std.mem.eql(u8, m.role, "assistant") and m.tool_calls != null) {
            has_calls = true;
            break;
        }
    }
    if (!has_calls) return messages; // 快速路径：原样序列化

    var out = std.ArrayListUnmanaged(Message).empty;
    var i: usize = 0;
    while (i < messages.len) {
        const m = messages[i];
        try out.append(a, m);
        i += 1;
        if (!std.mem.eql(u8, m.role, "assistant")) continue;
        const calls = m.tool_calls orelse continue;
        if (calls.len == 0) continue;

        // 紧随其后的工具结果属于本批次
        const batch_start = out.items.len;
        while (i < messages.len and std.mem.eql(u8, messages[i].role, "tool")) : (i += 1) {
            try out.append(a, messages[i]);
        }
        for (calls) |c| {
            var found = false;
            for (out.items[batch_start..]) |r| {
                if (std.mem.eql(u8, r.tool_call_id orelse "", c.id)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                try out.append(a, .{
                    .role = "tool",
                    .content = interrupted_tool_result,
                    .tool_call_id = c.id,
                });
            }
        }
    }
    return out.items;
}

fn messageToValue(a: Allocator, m: Message, interleaved: []const u8) error{OutOfMemory}!std.json.Value {
    var obj = std.json.ObjectMap{};
    // 内部 role（system 通知 / summary）不直接发给网关：
    // 对话中间出现的 system 消息各网关处理不一致（有的报错、有的忽略）。
    // 统一转成 user 消息发送——文本自描述（[工作目录已切换...]），语义无歧义。
    const wire_role: []const u8 = if (std.mem.eql(u8, m.role, "system")) "user" else m.role;
    try obj.put(a, "role", .{ .string = wire_role });
    if (m.content.len == 0 and m.tool_calls != null) {
        try obj.put(a, "content", .null);
    } else {
        try obj.put(a, "content", .{ .string = m.content });
    }
    // 思考回传：部分网关（DeepSeek 系、MiMo、GLM 等）在 thinking 模式下要求
    // 历史里每个 assistant 消息都带对应 reasoning 字段——有内容发内容，
    // 没有也发空串兜底（pi / opencode 同款做法："Always set the field even
    // when empty"）。未标记 interleaved 的模型不回传（省 token）。
    if (interleaved.len > 0 and std.mem.eql(u8, m.role, "assistant")) {
        try obj.put(a, interleaved, .{ .string = m.reasoning });
    }
    if (m.tool_call_id) |id| try obj.put(a, "tool_call_id", .{ .string = id });
    if (m.tool_calls) |calls| {
        var arr = std.json.Array.init(a);
        for (calls) |c| {
            var fn_obj = std.json.ObjectMap{};
            try fn_obj.put(a, "name", .{ .string = c.name });
            try fn_obj.put(a, "arguments", .{ .string = c.arguments });
            var call_obj = std.json.ObjectMap{};
            try call_obj.put(a, "id", .{ .string = c.id });
            try call_obj.put(a, "type", .{ .string = "function" });
            try call_obj.put(a, "function", .{ .object = fn_obj });
            try arr.append(.{ .object = call_obj });
        }
        try obj.put(a, "tool_calls", .{ .array = arr });
    }
    return .{ .object = obj };
}

/// 流式增量类型：正文或思考过程
pub const DeltaKind = enum { content, reasoning };

/// 流式增量回调：每收到一段正文/思考调用一次
pub const DeltaFn = *const fn (ctx: *anyopaque, kind: DeltaKind, delta: []const u8) void;

const StreamToolCallFunction = struct {
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const StreamToolCall = struct {
    index: u32 = 0,
    id: ?[]const u8 = null,
    function: ?StreamToolCallFunction = null,
};

const StreamDelta = struct {
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_calls: ?[]const StreamToolCall = null,
};

/// 把流式 tool_calls 分片按 index 合并为完整调用。
/// 传入的 allocator 应当是短生命周期 arena（内部按需复制字符串，不做逐项释放）。
pub const ToolCallAccumulator = struct {
    allocator: Allocator,
    items: std.ArrayListUnmanaged(ToolCall) = .empty,

    pub fn deinit(self: *ToolCallAccumulator) void {
        self.items.deinit(self.allocator);
        self.items = .empty;
    }

    pub fn feed(self: *ToolCallAccumulator, deltas: []const StreamToolCall) error{OutOfMemory}!void {
        for (deltas) |d| {
            while (self.items.items.len <= d.index) {
                try self.items.append(self.allocator, .{});
            }
            const item = &self.items.items[d.index];
            if (d.id) |id| {
                if (id.len > 0 and item.id.len == 0) item.id = try self.allocator.dupe(u8, id);
            }
            if (d.function) |f| {
                if (f.name) |name| {
                    if (name.len > 0 and item.name.len == 0) item.name = try self.allocator.dupe(u8, name);
                }
                if (f.arguments) |arg| {
                    if (arg.len > 0) {
                        item.arguments = try std.mem.concat(self.allocator, u8, &.{ item.arguments, arg });
                    }
                }
            }
        }
    }
};

const StreamChoice = struct {
    delta: StreamDelta = .{},
    /// 终止原因（"stop"/"tool_calls"/"length" 等）；非空表示本流已完整生成
    finish_reason: ?[]const u8 = null,
};

const StreamUsageDetails = struct {
    cached_tokens: i64 = 0,
};

const StreamUsage = struct {
    prompt_tokens: i64 = 0,
    completion_tokens: i64 = 0,
    /// OpenAI/OpenRouter/DeepSeek 缓存的字段各不相同
    prompt_cache_hit_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    prompt_tokens_details: ?StreamUsageDetails = null,
};

const StreamChunk = struct {
    choices: []const StreamChoice = &.{},
    usage: ?StreamUsage = null,
};

/// 无进度观察日志阈值：请求持续无"真实进度"（只有保活/成本块字节）超此值 → 记 WARN。
/// **仅提示不中断**（看门狗语义保持"任意字节=活着"）；积累数据后再决定要不要"无进度就切"。
pub const no_progress_warn_ms: i64 = 180_000;

/// SSE 解析器：把字节流切成 data 行并提取 delta.content
pub const SseParser = struct {
    allocator: Allocator,
    line: std.ArrayListUnmanaged(u8) = .empty,
    finished: bool = false,
    /// 是否见过 finish_reason（部分兼容服务不发 [DONE]，两者任一均视为正常结束）
    saw_finish_reason: bool = false,
    /// finish_reason="length"（输出被上限截断）
    stopped_by_length: bool = false,
    /// 真实进度计数：含 choices 的 chunk 才 +1（保活/成本块/空行不算）
    progress_chunks: usize = 0,
    /// 工具调用分片累积器（可选）
    tool_calls: ?*ToolCallAccumulator = null,
    /// token 用量输出（可选，最后一个 chunk 带回）
    usage: ?*Usage = null,

    pub fn deinit(self: *SseParser) void {
        self.line.deinit(self.allocator);
    }

    /// 喂入任意分片的字节，遇到完整 data 行时回调 on_delta
    pub fn feed(self: *SseParser, bytes: []const u8, ctx: *anyopaque, on_delta: DeltaFn) AIError!void {
        if (self.finished) return;
        var start: usize = 0;
        for (bytes, 0..) |b, i| {
            if (b != '\n') continue;
            self.line.appendSlice(self.allocator, bytes[start..i]) catch return error.OutOfMemory;
            start = i + 1;
            self.handleLine(ctx, on_delta) catch return error.OutOfMemory;
            if (self.finished) return;
        }
        self.line.appendSlice(self.allocator, bytes[start..]) catch return error.OutOfMemory;
    }

    fn handleLine(self: *SseParser, ctx: *anyopaque, on_delta: DeltaFn) error{OutOfMemory}!void {
        defer self.line.clearRetainingCapacity();
        var text: []const u8 = self.line.items;
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        if (!std.mem.startsWith(u8, text, "data:")) return;
        const payload = std.mem.trim(u8, text[5..], " \t");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.finished = true;
            return;
        }
        var parsed = std.json.parseFromSlice(StreamChunk, self.allocator, payload, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();

        // 用量（有的提供方只在最后一个 chunk 给）
        if (parsed.value.usage) |u| {
            if (self.usage) |out| {
                out.* = .{
                    .input_tokens = if (u.prompt_tokens > 0) @intCast(u.prompt_tokens) else 0,
                    .output_tokens = if (u.completion_tokens > 0) @intCast(u.completion_tokens) else 0,
                    .cached_tokens = @intCast(@max(0, cachedFromUsage(u))),
                };
            }
        }

        if (parsed.value.choices.len == 0) return;
        self.progress_chunks += 1;
        if (parsed.value.choices[0].finish_reason) |fr| {
            if (fr.len > 0) self.saw_finish_reason = true;
            if (std.mem.eql(u8, fr, "length")) self.stopped_by_length = true;
        }
        const d = parsed.value.choices[0].delta;
        if (d.content) |c| {
            if (c.len > 0) on_delta(ctx, .content, c);
        }
        if (d.reasoning_content) |r| {
            if (r.len > 0) on_delta(ctx, .reasoning, r);
        } else if (d.reasoning) |r| {
            if (r.len > 0) on_delta(ctx, .reasoning, r);
        }
        if (d.tool_calls) |calls| {
            if (self.tool_calls) |acc| try acc.feed(calls);
        }
    }
};

/// 从各家的 usage 字段里取缓存命中 token 数
fn cachedFromUsage(u: StreamUsage) i64 {
    if (u.prompt_tokens_details) |d| {
        if (d.cached_tokens > 0) return d.cached_tokens;
    }
    if (u.prompt_cache_hit_tokens > 0) return u.prompt_cache_hit_tokens;
    return u.cached_tokens;
}

pub const AIError = error{
    InvalidApiKey,
    NetworkError,
    InvalidResponse,
    JsonParseError,
    OutOfMemory,
    InvalidUri,
    ServerError,
    Canceled,
    /// 连接中途被关闭（EOF）且响应流未经 [DONE]/finish_reason 正常终止
    StreamTruncated,
    /// 服务端瞬时故障（429 限流 / 5xx）——属"可重试"类，由调用方决定退避重发
    ServerTransient,
    /// 自动压缩连续两次被拒（模型摘要输出异常）→ 中断回合止损（2026-10-13）
    CompactionRejected,
    /// https 端点 + 代理：std 0.17 的 CONNECT 隧道失败后会静默降级为明文直发，
    /// 属于安全风险 → 明确拒绝（而不是让请求以明文离开本机）
    HttpsProxyUnsupported,
};

/// env 是否配置了 https 代理（https_proxy/HTTPS_PROXY/all_proxy）
fn httpsProxyConfigured(env: ?*const std.process.Environ.Map) bool {
    const e = env orelse return false;
    for ([_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }) |k| {
        if (e.get(k)) |v| {
            if (v.len > 0) return true;
        }
    }
    return false;
}

/// https + 代理 → 拒绝（std 会明文降级）；loopback/私有网段豁免
fn checkHttpsProxy(uri: std.Uri, env: ?*const std.process.Environ.Map) AIError!void {
    if (!std.mem.eql(u8, uri.scheme, "https")) return;
    if (proxy.shouldBypassProxy(proxy.uriHost(uri))) return;
    if (httpsProxyConfigured(env)) return error.HttpsProxyUnsupported;
}

pub const ModelInfo = struct {
    id: []const u8 = "",
};

pub const ModelsResponse = struct {
    data: []const ModelInfo = &.{},
};

/// 把非法 UTF-8 字节替换为 U+FFFD（返回新分配的内存）
pub fn sanitizeUtf8(allocator: Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < data.len) {
        const len = std.unicode.utf8ByteSequenceLength(data[i]) catch 1;
        if (len == 1) {
            if (data[i] < 0x80) {
                try out.append(allocator, data[i]);
            } else {
                try out.appendSlice(allocator, "\u{FFFD}");
            }
            i += 1;
        } else if (i + len <= data.len and std.unicode.utf8ValidateSlice(data[i .. i + len])) {
            try out.appendSlice(allocator, data[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Socket 句柄 → usize（Windows = 指针，POSIX = 整数；供跨线程原子槽存储）
pub fn handleToUsize(h: std.Io.net.Socket.Handle) usize {
    return switch (@typeInfo(std.Io.net.Socket.Handle)) {
        .pointer => @intFromPtr(h),
        .int => @intCast(h),
        else => 0,
    };
}

/// usize → Socket 句柄（失败返回 null）
pub fn handleFromUsize(v: usize) ?std.Io.net.Socket.Handle {
    return switch (@typeInfo(std.Io.net.Socket.Handle)) {
        .pointer => @ptrFromInt(v),
        .int => @intCast(v),
        else => null,
    };
}

pub const AI = struct {
    config: OpenAIConfig,
    allocator: Allocator,
    io: Io,
    /// 用于读取 HTTP(S)_PROXY 环境变量（可选）
    environ_map: ?*const std.process.Environ.Map = null,
    /// 最近一次请求的服务端错误响应体（供界面展示，调用 takeErrorBody 取走）
    error_body: ?[]u8 = null,
    /// 最近一次请求的 token 用量（含缓存命中）
    usage: Usage = .{},
    /// 最近一次请求因输出上限被截断（finish_reason="length"）
    last_stopped_by_length: bool = false,
    /// 宿主置位后，进行中的流尽快停下（**不按用户取消处理**；摘要流式垃圾早停用）
    abort_requested: std.atomic.Value(bool) = .init(false),
    /// 无进度观察（仅日志）：最近一次"真实进度"（含 choices 的 chunk）的时间戳
    last_progress_ms: i64 = 0,
    /// 已就当前无进度段打过 WARN；恢复/结束时补一条总结（仅日志）
    progress_warned: bool = false,

    /// ── 空闲看门狗（长读超时兜底）──
    /// TCP 半开连接（服务端不发也不关）会让阻塞读永久挂住；此处暴露 socket
    /// 句柄与最后收到数据的时间戳，供宿主侧超时后用 netShutdown(.both) 唤醒
    /// 阻塞的读（唤醒后走截断检测 → 重试）。槽位由宿主注入（null = 不启用）。
    /// 约定：handle 为 0 = 无进行中请求；last_data_ms 为 0 = 尚未记录。
    /// 发布/清除在 mutex 内进行，与宿主的“取句柄+shutdown”互斥；且清除先于
    /// 连接关闭（defer 顺序保证），宿主不会对已被系统复用的句柄号开枪。
    watch_slot: ?struct {
        handle: *std.atomic.Value(usize),
        last_data_ms: *std.atomic.Value(i64),
        /// 宿主已对该连接发起过 shutdown 唤醒（用于区分截断与普通网络错误）
        woken: *std.atomic.Value(bool),
        mutex: *Io.Mutex,
    } = null,

    /// ── HTTP 客户端（长生命周期，跨请求复用）──
    /// std.http.Client 自带 LRU 连接池（同 host:port 复用，默认 32 条）与懒加载
    /// CA 证书包；每次请求新建客户端等于每请求一次 TCP+TLS 握手 + 重读系统证书。
    /// 工具循环一个回合可能有几十次请求，故在 AI 生命周期内复用。
    /// 线程安全：AI 实例不跨线程共享（worker 线程各自持有）。
    client: ?http.Client = null,
    /// 代理配置的分配域（initDefaultProxies 要求比客户端活得久）
    proxy_arena: ?*std.heap.ArenaAllocator = null,

    pub fn init(allocator: Allocator, io: Io, config: OpenAIConfig) AI {
        return .{
            .config = config,
            .allocator = allocator,
            .io = io,
        };
    }

    /// 看门狗：记录当前连接句柄（同时以当前时间初始化打点：首字节前的等待
    /// 同样计入空闲——服务端接受了请求但永不响应也能被唤醒）
    fn watchSetHandle(self: *AI, handle: usize) void {
        const slot = self.watch_slot orelse return;
        slot.mutex.lockUncancelable(self.io);
        defer slot.mutex.unlock(self.io);
        // 先写时间戳再写 handle（读者看到非 0 handle 时时间戳已就绪）
        slot.last_data_ms.store(std.Io.Timestamp.now(self.io, .awake).toMilliseconds(), .release);
        // 新连接：清掉上一轮的唤醒标记
        slot.woken.store(false, .release);
        slot.handle.store(handle, .release);
    }

    /// 看门狗：收到数据时打点（仅原子写；handle 非 0 才打）
    fn watchMarkData(self: *AI) void {
        const slot = self.watch_slot orelse return;
        if (slot.handle.load(.acquire) == 0) return;
        slot.last_data_ms.store(std.Io.Timestamp.now(self.io, .awake).toMilliseconds(), .release);
    }

    /// 看门狗：清除（请求结束；先于连接关闭，见 watch_slot 注释）
    fn watchClear(self: *AI) void {
        const slot = self.watch_slot orelse return;
        slot.mutex.lockUncancelable(self.io);
        defer slot.mutex.unlock(self.io);
        slot.handle.store(0, .release);
    }

    /// 看门狗：本次连接是否被宿主唤醒过（读失败时区分截断与普通网络错误）
    fn watchWasWoken(self: *AI) bool {
        const slot = self.watch_slot orelse return false;
        return slot.woken.load(.acquire);
    }

    /// 看门狗：发布/刷新当前请求的连接句柄（重定向换连接后需刷新）
    fn watchPublishConnection(self: *AI, connection: ?*http.Client.Connection) void {
        const conn = connection orelse return;
        self.watchSetHandle(handleToUsize(conn.stream_reader.stream.socket.handle));
    }

    /// 销毁懒初始化的 HTTP 客户端与代理 arena（AI 不再使用时调用）
    pub fn deinitClient(self: *AI) void {
        if (self.client) |*c| {
            c.deinit();
            self.client = null;
        }
        if (self.proxy_arena) |pa| {
            pa.deinit();
            self.allocator.destroy(pa);
            self.proxy_arena = null;
        }
    }

    /// Windows：std 的 `Bundle.rescanWindows` 用 `CertOpenSystemStoreW("ROOT")` 取根证书；
    /// 该调用可能返回 ACCESS_DENIED（std 抛 error.Unexpected），导致首个 HTTPS 请求失败。
    /// 改用显式 `CertOpenStore(SYSTEM_W, LOCAL_MACHINE|READONLY)` 枚举同一批根证书并预填
    /// `ca_bundle`；同时设置 `now`，std 看到非 null 就不再走默认扫描。失败时保持原状。
    fn preloadWindowsRoots(self: *AI) void {
        if (@import("builtin").os.tag != .windows) return;
        const c = &self.client.?;
        const w = std.os.windows;
        const crypt32 = w.crypt32;
        const now = Io.Clock.real.now(self.io);
        var root = [4:0]u16{ 'R', 'O', 'O', 'T' };
        const flags: crypt32.CERT_STORE.FLAG = .{ .READONLY = true, .Reserved16 = 2 }; // LOCAL_MACHINE | READONLY
        const store = crypt32.CertOpenStore(.SYSTEM_W, @bitCast(@as(u32, 0)), .NULL, flags, &root) orelse return;
        defer _ = crypt32.CertCloseStore(store, .{});
        var ctx = crypt32.CertEnumCertificatesInStore(store, null);
        while (ctx) |context| : (ctx = crypt32.CertEnumCertificatesInStore(store, context)) {
            const encoded = context.pbCertEncoded[0..context.cbCertEncoded];
            const start: u32 = @intCast(c.ca_bundle.bytes.items.len);
            c.ca_bundle.bytes.appendSlice(self.allocator, encoded) catch return;
            c.ca_bundle.parseCert(self.allocator, start, now.toSeconds()) catch {
                c.ca_bundle.bytes.items.len = start;
                continue;
            };
        }
        if (c.ca_bundle.bytes.items.len > 0) c.now = now;
    }

    /// 取得可复用的 HTTP 客户端（首次调用时创建，含代理配置）
    fn getClient(self: *AI) *http.Client {
        if (self.client) |*c| return c;
        self.client = .{
            .allocator = self.allocator,
            .io = self.io,
        };
        if (self.environ_map) |env| {
            // loopback / *.localhost / 私有网段的端点永远直连（保护 LM Studio 等本地服务）
            const ep_uri = std.Uri.parse(self.config.endpoint) catch null;
            const bypass = if (ep_uri) |u| proxy.shouldBypassProxy(proxy.uriHost(u)) else false;
            if (!bypass) {
                // 代理配置的分配域必须比客户端活得久：单独 arena，随 deinitClient 释放
                const pa = self.allocator.create(std.heap.ArenaAllocator) catch return &self.client.?;
                pa.* = std.heap.ArenaAllocator.init(self.allocator);
                self.proxy_arena = pa;
                self.client.?.initDefaultProxies(pa.allocator(), env) catch {};
            }
        }
        self.preloadWindowsRoots();
        return &self.client.?;
    }

    /// 读取错误响应体（最多 4KB，兼容 gzip 等压缩），非法字节替换为 U+FFFD
    fn captureErrorBody(self: *AI, response: *http.Client.Response) void {
        if (self.error_body) |old| self.allocator.free(old);
        self.error_body = null;

        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .deflate, .gzip => self.allocator.alloc(u8, std.compress.flate.max_window_len) catch return,
            .zstd => self.allocator.alloc(u8, std.compress.zstd.default_window_len) catch return,
            .compress => &.{},
        };
        defer if (decompress_buffer.len > 0) self.allocator.free(decompress_buffer);

        var transfer_buf: [512]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buffer);

        var read_buf: [4096]u8 = undefined;
        var total: usize = 0;
        while (total < read_buf.len) {
            const n = reader.readSliceShort(read_buf[total..]) catch 0;
            if (n == 0) break;
            total += n;
        }
        if (total == 0) return;
        self.error_body = sanitizeUtf8(self.allocator, read_buf[0..total]) catch null;
    }

    /// 取走错误响应体（所有权转移给调用方）
    pub fn takeErrorBody(self: *AI) ?[]u8 {
        const body = self.error_body;
        self.error_body = null;
        return body;
    }

    // （makeClient 已由 getClient 取代：客户端跨请求复用，见字段注释）

    /// 构建会话路由头与自定义头（按 affinity 方言）：
    /// zen → x-opencode-session/client；openai → session_id/x-client-request-id/x-session-affinity；
    /// openrouter → x-session-id；fireworks → x-session-affinity
    fn appendBehaviorHeaders(self: *AI, headers: *std.ArrayListUnmanaged(http.Header)) void {
        const session_id = self.config.session_id;
        if (session_id.len > 0) {
            switch (self.config.behavior.affinity) {
                .opencode => {
                    headers.append(self.allocator, .{ .name = "x-opencode-session", .value = session_id }) catch return;
                    headers.append(self.allocator, .{ .name = "x-opencode-client", .value = "skynet" }) catch return;
                },
                .openai => {
                    headers.append(self.allocator, .{ .name = "session_id", .value = session_id }) catch return;
                    headers.append(self.allocator, .{ .name = "x-client-request-id", .value = session_id }) catch return;
                    headers.append(self.allocator, .{ .name = "x-session-affinity", .value = session_id }) catch return;
                },
                .openrouter => {
                    headers.append(self.allocator, .{ .name = "x-session-id", .value = session_id }) catch return;
                },
                .fireworks => {
                    headers.append(self.allocator, .{ .name = "x-session-affinity", .value = session_id }) catch return;
                },
                .none => {},
            }
        }
        for (self.config.behavior.extra_headers) |h| {
            if (h.name.len == 0) continue;
            headers.append(self.allocator, .{ .name = h.name, .value = h.value }) catch return;
        }
    }

    // 读取响应体：支持 Content-Length、chunked 传输编码与 gzip/deflate/zstd 压缩
    fn readResponseBody(self: *AI, response: *http.Client.Response, max_bytes: usize) AIError![]u8 {
        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .deflate, .gzip => self.allocator.alloc(u8, std.compress.flate.max_window_len) catch
                return error.OutOfMemory,
            .zstd => self.allocator.alloc(u8, std.compress.zstd.default_window_len) catch
                return error.OutOfMemory,
            .compress => return error.InvalidResponse,
        };
        defer if (decompress_buffer.len > 0) self.allocator.free(decompress_buffer);

        var transfer_buf: [4096]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buffer);
        return reader.allocRemaining(self.allocator, .limited(max_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.InvalidResponse,
            else => return error.NetworkError,
        };
    }

    /// 流式请求：每段增量通过 on_delta 回调；cancel 置位后尽快返回 error.Canceled
    pub fn streamMessage(
        self: *AI,
        history: []const Message,
        tools: []const ToolSchema,
        cancel: *std.atomic.Value(bool),
        ctx: *anyopaque,
        on_delta: DeltaFn,
        tool_calls: ?*ToolCallAccumulator,
    ) AIError!void {
        self.usage = .{};
        self.last_stopped_by_length = false;
        self.abort_requested.store(false, .release);
        self.last_progress_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.progress_warned = false;
        // 观察项（仅日志）：请求带着"无进度"状态结束时补一条总结
        defer if (self.progress_warned) {
            Log.warn(.api, "无进度结束（请求终止）：共 {d}s（期间仅收到保活类字节）", .{std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.last_progress_ms});
        };
        const t0 = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        Log.info(.api, "请求 model={s} 消息={d} 工具={d}", .{ self.config.model, history.len, tools.len });
        const body_json = try buildRequestBody(
            self.allocator,
            self.config.model,
            history,
            tools,
            self.config.session_id,
            self.config.behavior,
        );
        defer self.allocator.free(body_json);
        logRequestBodyFingerprint(body_json);

        // Build full URL
        const base = self.config.endpoint;
        const suffix = "/chat/completions";
        const full_url = if (std.mem.endsWith(u8, base, suffix))
            base
        else blk: {
            const len = base.len + suffix.len;
            const buf = self.allocator.alloc(u8, len) catch return error.OutOfMemory;
            @memcpy(buf[0..base.len], base);
            @memcpy(buf[base.len..len], suffix);
            break :blk buf;
        };
        defer if (full_url.ptr != base.ptr) self.allocator.free(full_url);

        const uri = Uri.parse(full_url) catch return error.InvalidUri;
        try checkHttpsProxy(uri, self.environ_map);

        const auth_header: ?[]const u8 = if (self.config.api_key.len > 0)
            std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.config.api_key}) catch return error.OutOfMemory
        else
            null;
        defer if (auth_header) |h| self.allocator.free(h);

        // 复用长生命周期客户端（连接池 + CA 证书包跨请求保持）
        const client = self.getClient();

        var extra_headers = std.ArrayListUnmanaged(http.Header).empty;
        defer extra_headers.deinit(self.allocator);
        self.appendBehaviorHeaders(&extra_headers);

        var request = client.request(.POST, uri, .{
            .keep_alive = true,
            .extra_headers = extra_headers.items,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .authorization = if (auth_header) |h| .{ .override = h } else .omit,
                .content_type = .{ .override = "application/json" },
            },
        }) catch return error.NetworkError;
        defer request.deinit();

        // 看门狗：连接一建立就暴露句柄——覆盖“等响应头”与“读正文”两个阻塞点
        // （TCP 半开时两者都会永久挂起；defer 顺序保证 watchClear 先于连接关闭）
        self.watchPublishConnection(request.connection);
        defer self.watchClear();

        request.sendBodyComplete(body_json) catch {
            if (cancel.load(.acquire)) return error.Canceled;
            if (self.watchWasWoken()) return error.StreamTruncated;
            return error.NetworkError;
        };

        var redirect_buf: [4096]u8 = undefined;
        var response = request.receiveHead(&redirect_buf) catch {
            if (cancel.load(.acquire)) return error.Canceled;
            if (self.watchWasWoken()) return error.StreamTruncated;
            return error.NetworkError;
        };
        // 重定向可能换了连接：刷新句柄
        self.watchPublishConnection(request.connection);

        // 网关端点标识（缓存诊断：同会话端点漂移 → miss 可归因于路由）
        var endpoint_buf: [64]u8 = undefined;
        const endpoint_id = copyHeaderValue(response.head, "x-opencode-endpoint-id", &endpoint_buf);

        const status = response.head.status;
        if (status.class() != .success) {
            // 非成功响应记录状态码：此前该信息在错误分类中被静默丢弃，事后无从诊断
            Log.warn(.api, "HTTP {s}（非成功响应）", .{@tagName(status)});
        }
        if (status == .unauthorized) return error.InvalidApiKey;
        // 429 限流与 5xx：服务端瞬时故障 → 可重试（对齐 pi/opencode 的重试面）
        if (status == .too_many_requests or status.class() == .server_error) {
            self.captureErrorBody(&response);
            return error.ServerTransient;
        }
        if (status == .not_found or status == .bad_request or status == .forbidden) {
            self.captureErrorBody(&response);
            if (self.error_body) |body| {
                if (body.len > 0) Log.warn(.api, "服务端返回（前 300 字节）: {s}", .{body[0..@min(body.len, 300)]});
            }
            return error.ServerError;
        }
        if (status.class() != .success) {
            self.captureErrorBody(&response);
            return error.InvalidResponse;
        }

        // 逐块读取响应体（兼容 chunked 与 gzip 等压缩）
        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .deflate, .gzip => self.allocator.alloc(u8, std.compress.flate.max_window_len) catch
                return error.OutOfMemory,
            .zstd => self.allocator.alloc(u8, std.compress.zstd.default_window_len) catch
                return error.OutOfMemory,
            .compress => return error.InvalidResponse,
        };
        defer if (decompress_buffer.len > 0) self.allocator.free(decompress_buffer);

        var transfer_buf: [4096]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buffer);

        var parser = SseParser{ .allocator = self.allocator, .tool_calls = tool_calls, .usage = &self.usage };
        defer parser.deinit();

        var aborted_early = false;
        var read_buf: [4096]u8 = undefined;
        while (!parser.finished) {
            if (cancel.load(.acquire)) return error.Canceled;
            const n = reader.readSliceShort(&read_buf) catch {
                // 唤醒来源区分：用户取消优先；宿主看门狗唤醒 → 按截断（可重试）；
                // 否则普通网络错误
                if (cancel.load(.acquire)) return error.Canceled;
                if (self.watchWasWoken()) return error.StreamTruncated;
                return error.NetworkError;
            };
            if (n == 0) break;
            self.watchMarkData(); // 看门狗保持现状：任意字节（含保活）都算"活着"
            const progress_before = parser.progress_chunks;
            try parser.feed(read_buf[0..n], ctx, on_delta);
            // 无进度观察（仅日志）：真实进度 = 含 choices 的 chunk；保活/成本块不算
            const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            if (parser.progress_chunks != progress_before) {
                if (self.progress_warned) {
                    Log.warn(.api, "无进度结束：共 {d}s（期间仅收到保活类字节）", .{now_ms - self.last_progress_ms});
                    self.progress_warned = false;
                }
                self.last_progress_ms = now_ms;
            } else if (!self.progress_warned and now_ms - self.last_progress_ms >= no_progress_warn_ms) {
                self.progress_warned = true;
                Log.warn(.api, "无进度 {d}s：连接仍在收字节（保活类），仅提示不中断", .{@divTrunc(now_ms - self.last_progress_ms, 1000)});
            }
            // 宿主主动早停（摘要流式垃圾）：按"正常结束"停下，最终裁决交给落库前校验
            if (self.abort_requested.load(.acquire)) {
                aborted_early = true;
                Log.warn(.api, "输出被主动早停（abort_requested）", .{});
                break;
            }
        }
        // 对端关闭连接（EOF）且流未经 [DONE]/finish_reason 正常终止 → 判定为截断。
        // 否则"纯思考/部分内容被截断"会被当成正常结束：用户只看到输出停住、无任何提示。
        if (!aborted_early and !parser.finished and !parser.saw_finish_reason) {
            if (cancel.load(.acquire)) return error.Canceled;
            Log.warn(.api, "流被截断（无 [DONE]/finish_reason）({d}ms)", .{std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - t0});
            return error.StreamTruncated;
        }
        self.last_stopped_by_length = parser.stopped_by_length;
        Log.info(.api, "响应 {d}ms in={d} cached={d} out={d} endpoint={s}", .{
            std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - t0,
            self.usage.input_tokens,
            self.usage.cached_tokens,
            self.usage.output_tokens,
            endpoint_id,
        });
    }

    /// 缓存诊断：请求体指纹（固定偏移处的哈希 + 全长，偏移按 4× 递增便于定位漂移点）。
    /// 与响应里的 cached= 对照：指纹未变而 cached 低 → 网关侧；指纹变了 → 我们改了前缀
    /// （折叠/压缩/重建），且可从最近一个“仍相同”的偏移估算失效位置。
    fn logRequestBodyFingerprint(body: []const u8) void {
        const Wyhash = std.hash.Wyhash;
        const cuts = [_]usize{ 4 << 10, 16 << 10, 64 << 10, 256 << 10, 1 << 20, 4 << 20 };
        var h: [cuts.len]u64 = .{ 0, 0, 0, 0, 0, 0 };
        for (cuts, 0..) |c, i| {
            if (body.len >= c) h[i] = Wyhash.hash(0, body[0..c]);
        }
        Log.info(.cache, "请求指纹 bytes={d} h4k={x} h16k={x} h64k={x} h256k={x} h1m={x} h4m={x} full={x}", .{
            body.len, h[0], h[1], h[2], h[3], h[4], h[5], Wyhash.hash(0, body),
        });
    }

    /// 从响应头复制一个字段值（大小写不敏感）到调用方缓冲；找不到返回 ""。
    pub fn copyHeaderValue(head: http.Client.Response.Head, name: []const u8, buf: []u8) []const u8 {
        var it = head.iterateHeaders();
        while (it.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, name)) {
                const n = @min(hdr.value.len, buf.len);
                @memcpy(buf[0..n], hdr.value[0..n]);
                return buf[0..n];
            }
        }
        return "";
    }

    pub fn listModels(self: *AI) AIError![]ModelInfo {
        const base = self.config.endpoint;
        const full_url = blk: {
            if (std.mem.endsWith(u8, base, "/v1")) {
                const suffix = "/models";
                const len = base.len + suffix.len;
                const buf = self.allocator.alloc(u8, len) catch return error.OutOfMemory;
                @memcpy(buf[0..base.len], base);
                @memcpy(buf[base.len..len], suffix);
                break :blk buf;
            }
            if (std.mem.endsWith(u8, base, "/")) {
                const suffix = "models";
                const len = base.len + suffix.len;
                const buf = self.allocator.alloc(u8, len) catch return error.OutOfMemory;
                @memcpy(buf[0..base.len], base);
                @memcpy(buf[base.len..len], suffix);
                break :blk buf;
            }
            const suffix = "/models";
            const len = base.len + suffix.len;
            const buf = self.allocator.alloc(u8, len) catch return error.OutOfMemory;
            @memcpy(buf[0..base.len], base);
            @memcpy(buf[base.len..len], suffix);
            break :blk buf;
        };
        defer self.allocator.free(full_url);

        const uri = Uri.parse(full_url) catch return error.InvalidUri;
        try checkHttpsProxy(uri, self.environ_map);

        const auth_header: ?[]const u8 = if (self.config.api_key.len > 0)
            std.fmt.allocPrint(self.allocator, "Bearer {s}", .{self.config.api_key}) catch return error.OutOfMemory
        else
            null;
        defer if (auth_header) |h| self.allocator.free(h);

        // 与 streamMessage 使用同一个复用客户端
        const client = self.getClient();

        var extra_headers = std.ArrayListUnmanaged(http.Header).empty;
        defer extra_headers.deinit(self.allocator);
        self.appendBehaviorHeaders(&extra_headers);

        var request = client.request(.GET, uri, .{
            .keep_alive = true,
            .extra_headers = extra_headers.items,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .authorization = if (auth_header) |h| .{ .override = h } else .omit,
            },
        }) catch return error.NetworkError;
        defer request.deinit();

        // 看门狗：连接建立即暴露句柄（覆盖“等响应头/读正文”两个阻塞点；
        // 半开时宿主可唤醒阻塞读 → 请求以网络错误收尾，不永久挂起）
        self.watchPublishConnection(request.connection);
        defer self.watchClear();

        // GET 请求使用 sendBodiless
        request.sendBodiless() catch return error.NetworkError;

        var redirect_buf: [4096]u8 = undefined;
        var response = request.receiveHead(&redirect_buf) catch return error.NetworkError;
        // 重定向可能换了连接：刷新句柄
        self.watchPublishConnection(request.connection);

        const status = response.head.status;
        if (status == .unauthorized) return error.InvalidApiKey;
        if (status.class() != .success) return error.ServerError;

        // 读取响应体（兼容 chunked 与 gzip 压缩）
        const response_body = try self.readResponseBody(&response, 4 * 1024 * 1024);
        defer self.allocator.free(response_body);

        var parsed = std.json.parseFromSlice(ModelsResponse, self.allocator, response_body, .{
            .ignore_unknown_fields = true,
        }) catch {
            return &[_]ModelInfo{};
        };
        defer parsed.deinit();

        // 深拷贝：复制每个模型的 id 字符串
        const models = parsed.value.data;
        const result = self.allocator.alloc(ModelInfo, models.len) catch return error.OutOfMemory;
        for (models, 0..) |model, i| {
            result[i] = .{
                .id = self.allocator.dupe(u8, model.id) catch {
                    // 部分分配失败，释放已分配的
                    for (result[0..i]) |m| {
                        self.allocator.free(m.id);
                    }
                    self.allocator.free(result);
                    return error.OutOfMemory;
                },
            };
        }
        return result;
    }
};

test "sanitizeUtf8 替换非法字节" {
    const valid = "你好abc";
    const a = try sanitizeUtf8(std.testing.allocator, valid);
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings(valid, a);

    // 0xFF 非法；0xC3 0x28 不构成合法序列；单字节 >0x7F 非法
    const invalid = [_]u8{ 'a', 0xFF, 'b', 0xC3, 0x28, 'c' };
    const b = try sanitizeUtf8(std.testing.allocator, &invalid);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}(c", b);

    // 截断的多字节序列
    const truncated = [_]u8{ 0xE4, 0xBD };
    const c = try sanitizeUtf8(std.testing.allocator, &truncated);
    defer std.testing.allocator.free(c);
    try std.testing.expectEqualStrings("\u{FFFD}\u{FFFD}", c);
}

test "opencode 端点识别与请求头" {
    try std.testing.expect(isOpenCodeEndpoint("https://opencode.ai/zen/go/v1"));
    try std.testing.expect(isOpenCodeEndpoint("https://OPENCODE.AI/x"));
    try std.testing.expect(isOpenCodeEndpoint("https://user@opencode.ai:443/v1"));
    try std.testing.expect(!isOpenCodeEndpoint("http://127.0.0.1:1234/v1"));
    try std.testing.expect(!isOpenCodeEndpoint("https://api.openai.com/v1"));
    try std.testing.expect(!isOpenCodeEndpoint("https://notopencode.ai/v1"));
    try std.testing.expect(!isOpenCodeEndpoint("opencode.ai/v1"));

    var client = AI.init(std.testing.allocator, undefined, .{
        .api_key = "",
        .endpoint = "https://opencode.ai/zen/go/v1",
        .model = "m",
        .session_id = "abc",
        .behavior = .{ .affinity = .opencode },
    });
    var headers = std.ArrayListUnmanaged(http.Header).empty;
    defer headers.deinit(std.testing.allocator);
    client.appendBehaviorHeaders(&headers);
    try std.testing.expectEqual(@as(usize, 2), headers.items.len);
    try std.testing.expectEqualStrings("x-opencode-session", headers.items[0].name);
    try std.testing.expectEqualStrings("abc", headers.items[0].value);
    try std.testing.expectEqualStrings("x-opencode-client", headers.items[1].name);
    try std.testing.expectEqualStrings("skynet", headers.items[1].value);

    // 非 opencode 方言：不发这两个头
    var other = AI.init(std.testing.allocator, undefined, .{
        .api_key = "",
        .endpoint = "http://127.0.0.1:1234/v1",
        .model = "m",
        .session_id = "abc",
    });
    var headers2 = std.ArrayListUnmanaged(http.Header).empty;
    defer headers2.deinit(std.testing.allocator);
    other.appendBehaviorHeaders(&headers2);
    try std.testing.expectEqual(@as(usize, 0), headers2.items.len);
}

test "请求头：各家会话亲和方言 + 自定义头" {
    const cases = [_]struct {
        affinity: Affinity,
        expected: []const []const u8,
    }{
        .{ .affinity = .openai, .expected = &.{ "session_id", "x-client-request-id", "x-session-affinity" } },
        .{ .affinity = .openrouter, .expected = &.{"x-session-id"} },
        .{ .affinity = .fireworks, .expected = &.{"x-session-affinity"} },
        .{ .affinity = .none, .expected = &.{} },
    };
    for (cases) |case| {
        const extra = [_]config_mod.HeaderKV{.{ .name = "X-Org", .value = "acme" }};
        var client = AI.init(std.testing.allocator, undefined, .{
            .api_key = "",
            .model = "m",
            .session_id = "sess-1",
            .behavior = .{ .affinity = case.affinity, .extra_headers = &extra },
        });
        var headers = std.ArrayListUnmanaged(http.Header).empty;
        defer headers.deinit(std.testing.allocator);
        client.appendBehaviorHeaders(&headers);

        try std.testing.expectEqual(case.expected.len + 1, headers.items.len);
        for (case.expected, 0..) |name, i| {
            try std.testing.expectEqualStrings(name, headers.items[i].name);
            try std.testing.expectEqualStrings("sess-1", headers.items[i].value);
        }
        const last = headers.items[headers.items.len - 1];
        try std.testing.expectEqualStrings("X-Org", last.name);
        try std.testing.expectEqualStrings("acme", last.value);
    }
}

test "请求体：缓存参数与流式 usage" {
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};

    // 开启缓存 key（short）→ 只有 prompt_cache_key；usage 默认开启（跟随服务端默认值）
    const short_body = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "sess-1", .{
        .cache_key = true,
        .retention = .short,
    });
    defer std.testing.allocator.free(short_body);
    try std.testing.expect(std.mem.indexOf(u8, short_body, "\"prompt_cache_key\":\"sess-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, short_body, "prompt_cache_retention") == null);
    try std.testing.expect(std.mem.indexOf(u8, short_body, "\"include_usage\":true") != null);

    // 显式关闭 include_usage（个别网关不认 stream_options 时的逃生门）→ 不出现
    const no_usage = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "sess-1", .{
        .cache_key = true,
        .retention = .short,
        .include_usage = false,
    });
    defer std.testing.allocator.free(no_usage);
    try std.testing.expect(std.mem.indexOf(u8, no_usage, "stream_options") == null);

    // long → 24h 保留 + stream_options
    const long_body = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "sess-1", .{
        .cache_key = true,
        .retention = .long,
    });
    defer std.testing.allocator.free(long_body);
    try std.testing.expect(std.mem.indexOf(u8, long_body, "\"prompt_cache_retention\":\"24h\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, long_body, "\"include_usage\":true") != null);

    // 不发送 temperature：使用服务端默认值
    try std.testing.expect(std.mem.indexOf(u8, short_body, "temperature") == null);
    try std.testing.expect(std.mem.indexOf(u8, long_body, "temperature") == null);

    // 无 session_id → 不发 key；超长 key 截断到 64
    const no_sess = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .cache_key = true });
    defer std.testing.allocator.free(no_sess);
    try std.testing.expect(std.mem.indexOf(u8, no_sess, "prompt_cache_key") == null);

    const long_id: [100]u8 = @splat('x');
    const clamped = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, &long_id, .{ .cache_key = true });
    defer std.testing.allocator.free(clamped);
    try std.testing.expect(std.mem.indexOf(u8, clamped, "prompt_cache_key") != null);
    try std.testing.expect(std.mem.indexOf(u8, clamped, &long_id) == null);
}

test "请求体：max_tokens 输出上限（>0 才发）" {
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};
    const with_cap = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .max_tokens = 50000 });
    defer std.testing.allocator.free(with_cap);
    try std.testing.expect(std.mem.indexOf(u8, with_cap, "\"max_tokens\":50000") != null);
    const without = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{});
    defer std.testing.allocator.free(without);
    try std.testing.expect(std.mem.indexOf(u8, without, "max_tokens") == null);
}

test "请求体：思考强度（reasoning_effort / deepseek thinking）" {
    const messages = [_]Message{.{ .role = "user", .content = "hi" }};

    // 通用 openai 兼容：只发 reasoning_effort
    const b1 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .reasoning_effort = "max" });
    defer std.testing.allocator.free(b1);
    try std.testing.expect(std.mem.indexOf(u8, b1, "\"reasoning_effort\":\"max\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, b1, "\"thinking\"") == null);

    // DeepSeek 直连：thinking enabled + effort
    const b2 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{
        .reasoning_effort = "high",
        .deepseek_thinking = true,
    });
    defer std.testing.allocator.free(b2);
    try std.testing.expect(std.mem.indexOf(u8, b2, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, b2, "\"thinking\":{\"type\":\"enabled\"}") != null);

    // off：DeepSeek 发 disabled 且不带 effort；普通 provider 两个都不发
    const b3 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{
        .reasoning_effort = "off",
        .deepseek_thinking = true,
    });
    defer std.testing.allocator.free(b3);
    try std.testing.expect(std.mem.indexOf(u8, b3, "\"thinking\":{\"type\":\"disabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, b3, "reasoning_effort") == null);

    const b4 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .reasoning_effort = "off" });
    defer std.testing.allocator.free(b4);
    try std.testing.expect(std.mem.indexOf(u8, b4, "thinking") == null);
    try std.testing.expect(std.mem.indexOf(u8, b4, "reasoning_effort") == null);

    // off + off_none（能力表：qwen 系等只认显式 none）→ 发 reasoning_effort:"none"
    const b5 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{
        .reasoning_effort = "off",
        .reasoning_off_none = true,
    });
    defer std.testing.allocator.free(b5);
    try std.testing.expect(std.mem.indexOf(u8, b5, "\"reasoning_effort\":\"none\"") != null);
}

test "SSE 解析：usage 缓存字段（三家命名）" {
    var collector = TestCollector{};
    defer collector.deinit();

    // OpenAI 风格：prompt_tokens_details.cached_tokens
    var usage = Usage{};
    var parser = SseParser{ .allocator = std.testing.allocator, .usage = &usage };
    defer parser.deinit();
    try parser.feed("data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":80}}}\n", &collector, TestCollector.append);
    try std.testing.expectEqual(@as(u64, 100), usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 5), usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 80), usage.cached_tokens);

    // DeepSeek 风格：prompt_cache_hit_tokens（无 choices）
    var usage2 = Usage{};
    var parser2 = SseParser{ .allocator = std.testing.allocator, .usage = &usage2 };
    defer parser2.deinit();
    try parser2.feed("data: {\"choices\":[],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":7,\"prompt_cache_hit_tokens\":150,\"prompt_cache_miss_tokens\":50}}\n", &collector, TestCollector.append);
    try std.testing.expectEqual(@as(u64, 150), usage2.cached_tokens);
}

const TestCollector = struct {
    content: std.ArrayListUnmanaged(u8) = .empty,
    reasoning: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *TestCollector) void {
        self.content.deinit(std.testing.allocator);
        self.reasoning.deinit(std.testing.allocator);
    }

    fn append(ctx: *anyopaque, kind: DeltaKind, delta: []const u8) void {
        const self: *TestCollector = @ptrCast(@alignCast(ctx));
        const target = if (kind == .reasoning) &self.reasoning else &self.content;
        target.appendSlice(std.testing.allocator, delta) catch {};
    }
};

test "SSE 解析：正常行、Cross-feed 分片、CRLF" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    // 一次性完整的行（含 CRLF）
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\r\n", &collector, TestCollector.append);
    // 跨两次 feed 的 JSON 分片
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"世", &collector, TestCollector.append);
    try parser.feed("界\"}}]}\n", &collector, TestCollector.append);
    // 无空格写法
    try parser.feed("data:{\"choices\":[{\"delta\":{\"content\":\"!\"}}]}\n", &collector, TestCollector.append);
    // 最后一行未换行：保留在缓冲中不产生内容
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"?\"}}]}", &collector, TestCollector.append);
    try std.testing.expectEqualStrings("你好世界!", collector.content.items);

    // 补上换行后处理
    try parser.feed("\n", &collector, TestCollector.append);
    try std.testing.expectEqualStrings("你好世界!?", collector.content.items);
    try std.testing.expect(!parser.finished);
}

test "SSE 解析：[DONE] 终止、忽略非 data 行与无效 JSON" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    try parser.feed(": keepalive\n", &collector, TestCollector.append);
    try parser.feed("event: message\n", &collector, TestCollector.append);
    try parser.feed("data: {invalid json}\n", &collector, TestCollector.append);
    // role-only 的 delta 不产生内容
    try parser.feed("data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n", &collector, TestCollector.append);
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n", &collector, TestCollector.append);
    try parser.feed("data: [DONE]\n", &collector, TestCollector.append);

    try std.testing.expectEqualStrings("ok", collector.content.items);
    try std.testing.expect(parser.finished);

    // 结束后再喂数据不再产生内容
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n", &collector, TestCollector.append);
    try std.testing.expectEqualStrings("ok", collector.content.items);
}

test "SSE 解析：空行与 data: 空载荷" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    try parser.feed("\n", &collector, TestCollector.append);
    try parser.feed("data:\n", &collector, TestCollector.append);
    try parser.feed("data: \n", &collector, TestCollector.append);
    try std.testing.expectEqual(@as(usize, 0), collector.content.items.len);
    try std.testing.expect(!parser.finished);
}

test "SSE 解析：思考字段（reasoning_content 与 reasoning）" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    try parser.feed("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"让我想\"}}]}\n", &collector, TestCollector.append);
    // OpenRouter 风格的 reasoning 字段
    try parser.feed("data: {\"choices\":[{\"delta\":{\"reasoning\":\"想\"}}]}\n", &collector, TestCollector.append);
    // content 为 null 不应报错，也不产生正文
    try parser.feed("data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":null}}]}\n", &collector, TestCollector.append);
    // 正文开始
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"答案\"}}]}\n", &collector, TestCollector.append);

    try std.testing.expectEqualStrings("让我想想", collector.reasoning.items);
    try std.testing.expectEqualStrings("答案", collector.content.items);
}

test "SSE 解析：进度计数（含 choices 才算进度；成本块/保活不算）" {
    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();
    var dummy: u8 = 0;
    const noop = struct {
        fn cb(_: *anyopaque, _: DeltaKind, _: []const u8) void {}
    }.cb;
    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n", @ptrCast(&dummy), noop);
    try std.testing.expectEqual(@as(usize, 1), parser.progress_chunks);
    try parser.feed("data: {\"choices\":[],\"cost\":\"0.01\"}\n", @ptrCast(&dummy), noop);
    try parser.feed(": keepalive\n", @ptrCast(&dummy), noop);
    try std.testing.expectEqual(@as(usize, 1), parser.progress_chunks);
}

test "SSE 解析：finish_reason 终止标志（截断检测前提）" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    // 只有思考增量：两个终止标志都未置位 —— 此时若连接断开应判定为截断
    try parser.feed("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"想\"}}]}\n", &collector, TestCollector.append);
    try std.testing.expect(!parser.finished);
    try std.testing.expect(!parser.saw_finish_reason);

    // 显式 null / 空串不算完成
    try parser.feed("data: {\"choices\":[{\"delta\":{},\"finish_reason\":null}]}\n", &collector, TestCollector.append);
    try parser.feed("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"\"}]}\n", &collector, TestCollector.append);
    try std.testing.expect(!parser.saw_finish_reason);

    // finish_reason 置位（部分兼容服务只发它、不发 [DONE]）
    try parser.feed("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n", &collector, TestCollector.append);
    try std.testing.expect(parser.saw_finish_reason);

    // [DONE] 仍正常置 finished（与 finish_reason 两者任一即可判定完成）
    try parser.feed("data: [DONE]\n\n", &collector, TestCollector.append);
    try std.testing.expect(parser.finished);
}

test "SSE 解析：[DONE] 单独出现也判定完成（保持兼容）" {
    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator };
    defer parser.deinit();

    try parser.feed("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n", &collector, TestCollector.append);
    try parser.feed("data: [DONE]\n", &collector, TestCollector.append);
    try std.testing.expect(parser.finished);
    try std.testing.expect(!parser.saw_finish_reason);
}

test "工具调用分片累积" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var acc = ToolCallAccumulator{ .allocator = arena_state.allocator() };
    defer acc.deinit();

    var collector = TestCollector{};
    defer collector.deinit();

    var parser = SseParser{ .allocator = std.testing.allocator, .tool_calls = &acc };
    defer parser.deinit();

    try parser.feed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}\n", &collector, TestCollector.append);
    try parser.feed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a.txt\\\"}\"}}]}}]}\n", &collector, TestCollector.append);
    try parser.feed("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_2\",\"function\":{\"name\":\"ls\",\"arguments\":\"{}\"}}]}}]}\n", &collector, TestCollector.append);

    try std.testing.expectEqual(@as(usize, 2), acc.items.items.len);
    try std.testing.expectEqualStrings("call_1", acc.items.items[0].id);
    try std.testing.expectEqualStrings("read", acc.items.items[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", acc.items.items[0].arguments);
    try std.testing.expectEqualStrings("call_2", acc.items.items[1].id);
    try std.testing.expectEqualStrings("ls", acc.items.items[1].name);
    try std.testing.expectEqualStrings("{}", acc.items.items[1].arguments);
}

test "请求体：工具定义与工具消息" {
    const messages = [_]Message{
        .{ .role = "system", .content = "sys" },
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "", .tool_calls = &.{.{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a.txt\"}" }} },
        .{ .role = "tool", .content = "file content", .tool_call_id = "call_1" },
    };
    const tools = [_]ToolSchema{.{ .name = "read", .description = "Read", .parameters = "{\"type\":\"object\"}" }};
    const body = try buildRequestBody(std.testing.allocator, "m", &messages, &tools, "", .{});
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_call_id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":null") != null);
}

test "请求体：悬空工具调用自动补齐固定结果（取消/中止场景）" {
    const alloc = std.testing.allocator;

    // 场景 A：3 个调用只有 1 个结果（工具批次中途取消）→ 补 2 条固定文案结果
    const messages = [_]Message{
        .{ .role = "system", .content = "sys" },
        .{ .role = "user", .content = "干活" },
        .{
            .role = "assistant",
            .content = "",
            .tool_calls = &.{
                .{ .id = "c1", .name = "read", .arguments = "{}" },
                .{ .id = "c2", .name = "bash", .arguments = "{}" },
                .{ .id = "c3", .name = "grep", .arguments = "{}" },
            },
        },
        .{ .role = "tool", .content = "结果1", .tool_call_id = "c1" },
        // 注意：这里没有 c2/c3 的结果
        .{ .role = "user", .content = "继续" },
    };
    const body = try buildRequestBody(alloc, "m", &messages, &.{}, "sess", .{});
    defer alloc.free(body);
    // 补齐：固定文案出现在请求体，且 tool_call_id 对得上
    try std.testing.expect(std.mem.indexOf(u8, body, interrupted_tool_result) != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_call_id\":\"c2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_call_id\":\"c3\"") != null);
    // 原有结果保留且只出现一次
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"结果1\""));
    // 补齐结果必须插在"继续"之前（工具结果紧跟批次）
    const pos_c2 = std.mem.indexOf(u8, body, "\"tool_call_id\":\"c2\"").?;
    const pos_next_user = std.mem.indexOf(u8, body, "继续").?;
    try std.testing.expect(pos_c2 < pos_next_user);

    // 场景 B：调用全部有结果 → 请求体不出现固定文案（不干扰正常路径）
    const complete = [_]Message{
        .{ .role = "assistant", .content = "", .tool_calls = &.{.{ .id = "c1", .name = "read", .arguments = "{}" }} },
        .{ .role = "tool", .content = "ok", .tool_call_id = "c1" },
    };
    const body_b = try buildRequestBody(alloc, "m", &complete, &.{}, "sess", .{});
    defer alloc.free(body_b);
    try std.testing.expect(std.mem.indexOf(u8, body_b, interrupted_tool_result) == null);

    // 场景 C：确定性（同输入两次构建逐字节相同，前缀缓存可用）
    const body_c1 = try buildRequestBody(alloc, "m", &messages, &.{}, "sess", .{});
    defer alloc.free(body_c1);
    const body_c2 = try buildRequestBody(alloc, "m", &messages, &.{}, "sess", .{});
    defer alloc.free(body_c2);
    try std.testing.expectEqualStrings(body_c1, body_c2);

    // 场景 D：多个悬空批次（连续两个被取消的工具轮）互不干扰
    const two_batches = [_]Message{
        .{ .role = "assistant", .content = "", .tool_calls = &.{.{ .id = "a1", .name = "read", .arguments = "{}" }} },
        .{ .role = "assistant", .content = "", .tool_calls = &.{.{ .id = "b1", .name = "bash", .arguments = "{}" }} },
        .{ .role = "user", .content = "再来" },
    };
    const body_d = try buildRequestBody(alloc, "m", &two_batches, &.{}, "sess", .{});
    defer alloc.free(body_d);
    try std.testing.expect(std.mem.indexOf(u8, body_d, "\"tool_call_id\":\"a1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body_d, "\"tool_call_id\":\"b1\"") != null);
    // a1 的补齐结果在 b1 的 assistant 消息之前
    const pos_a1 = std.mem.indexOf(u8, body_d, "\"tool_call_id\":\"a1\"").?;
    const pos_b1_call = std.mem.indexOf(u8, body_d, "\"id\":\"b1\"").?;
    try std.testing.expect(pos_a1 < pos_b1_call);
}

test "请求体：真实工具 schema（线程内构建，回归 arena UAF）" {
    const tools_mod = @import("tools.zig");
    const T = struct {
        fn run() void {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();

            var schemas: [tools_mod.tool_defs.len]ToolSchema = undefined;
            for (tools_mod.tool_defs, 0..) |d, i| {
                schemas[i] = .{ .name = d.name, .description = d.description, .parameters = d.parameters };
            }

            var messages = std.ArrayListUnmanaged(Message).empty;
            messages.append(a, .{ .role = "user", .content = "列一下目录" }) catch return;
            const body = buildRequestBody(a, "mock-model", messages.items, &schemas, "", .{}) catch return;
            if (std.mem.indexOf(u8, body, "\"tools\"") == null) @panic("no tools");
            if (std.mem.indexOf(u8, body, "\"required\"") == null) @panic("missing edit schema fields");
        }
    };
    const t = try std.Thread.spawn(.{}, T.run, .{});
    t.join();
}

test "请求体：思考回传（interleaved 字段按能力表发送）" {
    const messages = [_]Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "hello", .reasoning = "让我想想" },
        .{ .role = "user", .content = "again" },
    };

    // 1. DeepSeek 系（reasoning_content）：assistant 带回思考内容
    const b1 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .interleaved = "reasoning_content" });
    defer std.testing.allocator.free(b1);
    try std.testing.expect(std.mem.indexOf(u8, b1, "\"reasoning_content\":\"让我想想\"") != null);

    // 2. 未标记（OpenAI 系等）：不回传（省 token）
    const b2 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{});
    defer std.testing.allocator.free(b2);
    try std.testing.expect(std.mem.indexOf(u8, b2, "reasoning_content") == null);
    try std.testing.expect(std.mem.indexOf(u8, b2, "让我想想") == null);

    // 3. 空串兜底：assistant 无思考时也发空字段（pi/opencode 同款）
    const no_reasoning = [_]Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "assistant", .content = "hello" },
    };
    const b3 = try buildRequestBody(std.testing.allocator, "m", &no_reasoning, &.{}, "", .{ .interleaved = "reasoning_content" });
    defer std.testing.allocator.free(b3);
    try std.testing.expect(std.mem.indexOf(u8, b3, "\"reasoning_content\":\"\"") != null);

    // 4. reasoning_text 变体（llama.cpp 等）
    const b4 = try buildRequestBody(std.testing.allocator, "m", &messages, &.{}, "", .{ .interleaved = "reasoning_text" });
    defer std.testing.allocator.free(b4);
    try std.testing.expect(std.mem.indexOf(u8, b4, "\"reasoning_text\":\"让我想想\"") != null);

    // 5. user/tool 消息不带该字段（只有 assistant）
    const tool_msgs = [_]Message{
        .{ .role = "user", .content = "hi" },
        .{ .role = "tool", .content = "result", .tool_call_id = "c1" },
    };
    const b5 = try buildRequestBody(std.testing.allocator, "m", &tool_msgs, &.{}, "", .{ .interleaved = "reasoning_content" });
    defer std.testing.allocator.free(b5);
    try std.testing.expect(std.mem.indexOf(u8, b5, "reasoning_content") == null);
}

test "copyHeaderValue：大小写不敏感取响应头（缓存诊断用）" {
    const raw = "HTTP/1.1 200 OK\r\nX-Opencode-Endpoint-Id: novita-deepseek\r\nContent-Type: text/plain\r\n\r\n";
    const head = try http.Client.Response.Head.parse(raw);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("novita-deepseek", AI.copyHeaderValue(head, "x-opencode-endpoint-id", &buf));
    try std.testing.expectEqualStrings("", AI.copyHeaderValue(head, "missing", &buf));
    // 超长值截断到缓冲大小
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("novi", AI.copyHeaderValue(head, "x-opencode-endpoint-id", &tiny));
}
