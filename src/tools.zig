const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Dir = Io.Dir;
const regex = @import("regex.zig");
const Log = @import("log.zig");
const web = @import("web.zig");
const html_mod = @import("html.zig");

// ── 工具定义（供模型调用的 JSON Schema）──

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
};

pub const tool_defs = [_]ToolDef{
    .{
        .name = "read",
        .description = "Read the contents of a file. Output is truncated to 2000 lines or 50KB (whichever is hit first). Each line is prefixed with its absolute line number as \"N: text\" (1-indexed); the number prefix is not part of the file content, so do not include it when matching text for edit. Pass ranges=[{offset,limit},...] to read one or several windows of the file in a single call (in order; a blank line separates windows; omit ranges to read from the start). Top-level offset/limit are accepted as a compatibility form for a single window.",
        .parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"ranges":{"type":"array","description":"One or more windows to read from the file, in the given order (omit for the whole file from the start). Total output is capped at 2000 lines / 50KB.","items":{"type":"object","properties":{"offset":{"type":"integer","description":"Line number to start reading from (1-indexed)"},"limit":{"type":"integer","description":"Maximum number of lines in this window"}}}}},"required":["path"]}
        ,
    },
    .{
        .name = "write",
        .description = "Write content to a file. Creates the file if it doesn't exist, overwrites it if it does. Automatically creates parent directories.",
        .parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to write (relative or absolute)"},"content":{"type":"string","description":"Content to write to the file"}},"required":["path","content"]}
        ,
    },
    .{
        .name = "edit",
        .description = "Edit a single file using text replacement. Provide one or more edits in edits[]: each old_text must be unique in the ORIGINAL file and entries must not overlap; set replace_all=true on an entry to replace every standalone occurrence instead (use it when the change should apply everywhere, e.g. renaming a variable). replace_all skips occurrences embedded in longer identifiers and reports them, so `foo` renames do not corrupt `foobar`. old_text is matched against the original file, not incrementally. Minor formatting differences (trailing/extra whitespace, indentation, backslash escaping) are tolerated automatically; the response notes when that happened. Still give enough context to be unambiguous, and extend old_text to the whole token/line you mean to change (a partial-token match that would split an identifier is refused). Prefer one call with several entries over several edit calls. Use write to create new files or fully rewrite a file.",
        .parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Path to the file to edit (relative or absolute)"},"edits":{"type":"array","description":"One or more targeted replacements. Each old_text is matched against the original file, not incrementally; entries must be unique and must not overlap. Keep old_text as small as possible while still unique, but cover the whole token/line you intend to change.","items":{"type":"object","properties":{"old_text":{"type":"string","description":"Text to replace (must be unique in the original file when replace_all is false; minor whitespace/escaping differences are tolerated)"},"new_text":{"type":"string","description":"Replacement text for this entry"},"replace_all":{"type":"boolean","description":"Replace every standalone occurrence of old_text (default false: old_text must be unique). Use when the change should apply everywhere, e.g. renaming a variable/identifier. Occurrences embedded in longer identifiers are skipped and reported; matches are exact (the whitespace-tolerant fallback only applies to single-match edits)."}},"required":["old_text","new_text"]}}},"required":["path","edits"]}
        ,
    },
    .{
        .name = "shell",
        .description = "Execute a shell command in the session working directory and return its output. Each invocation runs in a fresh shell: `cd` inside a command only affects that single call (use the cd tool for persistent changes). On Windows this runs PowerShell (pwsh); on other platforms it runs sh. Output is truncated to the last 2000 lines or 50KB. Commands time out after 5 minutes by default; pass timeout_ms (milliseconds) to raise the limit for long-running commands. Network-restricted environments: if a command fails to reach the network (DNS poisoning / connection timeout), retry with use_proxy=true, which injects the proxy configured in Settings for this call only.",
        .parameters =
        \\{"type":"object","properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout_ms":{"type":"integer","description":"Optional timeout in milliseconds (default 300000 = 5 minutes; raise it for long-running commands, no upper limit)"},"use_proxy":{"type":"boolean","description":"Inject the user-configured proxy into the command environment for this call only (default false)"}},"required":["command"]}
        ,
    },
    .{
        .name = "grep",
        .description = "Search file contents for a pattern (regular expression by default; literal string when literal=true). To match several keywords in one call, use regex alternation, e.g. `foo|bar|baz`. Each file is printed as a `path:` header followed by `  Line N: text` for matches (`  Line N- text` for context lines). Use before=3 and/or after=5 to include lines around each match instead of a follow-up read (context=N is accepted as a symmetric shorthand for before=after=N); use read (ranges=[{offset,limit}]) when you need a bigger window around a hit. Output is capped at limit matches (default 100) and 50KB.",
        .parameters =
        \\{"type":"object","properties":{"pattern":{"type":"string","description":"Search pattern (regular expression)"},"path":{"type":"string","description":"File or directory to search (default: current directory)"},"glob":{"type":"string","description":"Filter files by glob pattern, e.g. '*.zig' or 'src/**/*.zig'"},"before":{"type":"integer","description":"Lines of context to show before each match (default 0). Not clamped; total output is still capped at 2000 lines / 50KB."},"after":{"type":"integer","description":"Lines of context to show after each match (default 0). Not clamped; total output is still capped at 2000 lines / 50KB."},"limit":{"type":"integer","description":"Maximum number of matches (default 100)"},"ignore_case":{"type":"boolean","description":"Case-insensitive matching (default false)"},"literal":{"type":"boolean","description":"Treat pattern as a literal string instead of a regular expression"}},"required":["pattern"]}
        ,
    },
    .{
        .name = "glob",
        .description = "Find files by glob pattern, e.g. '*.zig', '**/*.json' or 'src/**/*.zig'. Returns paths relative to the search directory, one per line. Output is capped at limit results (default 1000) and 50KB.",
        .parameters =
        \\{"type":"object","properties":{"pattern":{"type":"string","description":"Glob pattern to match files"},"path":{"type":"string","description":"Directory to search (default: current directory)"},"limit":{"type":"integer","description":"Maximum number of results (default 1000)"}},"required":["pattern"]}
        ,
    },
    .{
        .name = "ls",
        .description = "List directory contents sorted by name, with '/' suffix for directories. Set depth>0 to recurse (paths are then relative, directories keep the '/' suffix). Output is capped at limit entries (default 500) and 50KB.",
        .parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Directory to list (default: current directory)"},"limit":{"type":"integer","description":"Maximum number of entries (default 500)"},"depth":{"type":"integer","description":"Recursion depth: 0 = current level only (default); N > 0 = recurse N levels"}}}
        ,
    },
    .{
        .name = "cd",
        .description = "Change the session working directory (the base for all relative paths in subsequent tool calls; persists across calls and restarts). The path is resolved relative to the current working directory and must exist. Note: each bash invocation runs in a fresh shell, so `cd` inside a shell command only affects that single call - use this tool to change the working directory persistently.",
        .parameters =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Directory to switch to (relative to current working directory, or absolute)"}},"required":["path"]}
        ,
    },
    .{
        .name = "webfetch",
        .description = "Fetch content from an http(s) URL and return it as compact markdown (default), plain text, or raw HTML. HTML pages are converted to markdown for reading (script/style/nav junk stripped). Read-only. Output is truncated to 2000 lines or 50KB (whichever is hit first). Timeout defaults to 30 seconds (max 120). Responses larger than 32KB are saved to a temporary file and only a short receipt (path, size, heading outline) is returned. Network-restricted environments: if a fetch fails (DNS poisoning / connection timeout), retry with use_proxy=true to go through the proxy configured in Settings.",
        .parameters =
        \\{"type":"object","properties":{"url":{"type":"string","description":"The http(s) URL to fetch"},"format":{"type":"string","enum":["markdown","text","html"],"description":"Output format; default markdown"},"timeout":{"type":"integer","description":"Timeout in seconds (default 30, max 120)"},"use_proxy":{"type":"boolean","description":"Fetch through the user-configured proxy (default false)"}},"required":["url"]}
        ,
    },
};

pub const Result = struct {
    content: []u8,
    is_error: bool,
    /// 界面富文本（可选）：编辑工具生成的行号 diff，供 UI 着色渲染
    display: ?[]u8 = null,
};

// ── 限制 ──

const cap_lines = 2000;
const cap_bytes = 50 * 1024;
const max_read_bytes = 16 * 1024 * 1024;
const max_grep_file_bytes = 2 * 1024 * 1024;
/// grep 输出的单行长度上限（AI 视角：够"判断这行是不是我要找的"即可；
/// 需要完整行时用 read——工具分工：grep 定位、read 阅读）。
/// 与 summarizeToolArgs 的截断值保持一致。
const max_line_len = 120;

fn ok(allocator: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .content = try std.fmt.allocPrint(allocator, fmt, args), .is_error = false };
}

fn fail(allocator: Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Result {
    return .{ .content = try std.fmt.allocPrint(allocator, fmt, args), .is_error = true };
}

fn resolvePath(allocator: Allocator, cwd: []const u8, p: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.resolve(allocator, &.{ cwd, p });
}

fn isDir(io: Io, abs: []const u8) bool {
    var d = Dir.openDirAbsolute(io, abs, .{}) catch return false;
    d.close(io);
    return true;
}

fn fileExists(io: Io, abs: []const u8) bool {
    const f = Dir.openFileAbsolute(io, abs, .{}) catch return false;
    f.close(io);
    return true;
}

fn readFile(io: Io, allocator: Allocator, abs: []const u8, limit: usize) ![]u8 {
    const parent = std.fs.path.dirname(abs) orelse ".";
    var dir = try Dir.openDirAbsolute(io, parent, .{});
    defer dir.close(io);
    return dir.readFileAlloc(io, std.fs.path.basename(abs), allocator, .limited(limit));
}

fn writeFileBytes(io: Io, abs: []const u8, data: []const u8) !void {
    const parent = std.fs.path.dirname(abs) orelse ".";
    makeDirs(io, parent);
    var dir = Dir.openDirAbsolute(io, parent, .{}) catch |err| {
        std.debug.print("openDirAbsolute err: {s} ({s})\n", .{ @errorName(err), parent });
        return err;
    };
    defer dir.close(io);
    const file = try dir.createFile(io, std.fs.path.basename(abs), .{ .truncate = true });
    defer file.close(io);
    file.writeStreamingAll(io, data) catch |err| {
        std.debug.print("writeStreamingAll err: {s}\n", .{@errorName(err)});
        return err;
    };
}

/// 递归创建目录（已存在则忽略）
fn makeDirs(io: Io, abs_dir: []const u8) void {
    if (abs_dir.len == 0) return;
    if (isDir(io, abs_dir)) return;
    if (std.fs.path.dirname(abs_dir)) |parent| {
        if (parent.len < abs_dir.len) makeDirs(io, parent);
    }
    Dir.createDirAbsolute(io, abs_dir, .default_dir) catch {};
}

// ── 输出截断 ──

const Cap = struct {
    text: []u8,
    notice: []u8,
};

fn finishCapped(allocator: Allocator, text: []u8, notice: []u8) error{OutOfMemory}![]u8 {
    if (notice.len == 0) return text;
    const out = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ text, notice });
    allocator.free(text);
    allocator.free(notice);
    return out;
}

fn countLines(data: []const u8) usize {
    if (data.len == 0) return 0;
    var total: usize = 0;
    var scan: usize = 0;
    while (scan < data.len) : (total += 1) {
        const nl = std.mem.indexOfScalarPos(u8, data, scan, '\n') orelse break;
        scan = nl + 1;
    }
    if (scan < data.len) total += 1;
    return total;
}

/// 给每行加绝对行号前缀（"N: 内容"，1 起）：便于模型引用位置与后续 edit 定位。
/// line_start 为 data 第一行的绝对行号；行尾换行原样保留，不新增/删除行。
fn numberLines(allocator: Allocator, data: []const u8, line_start: usize) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var line_no = line_start;
    while (i < data.len) : (line_no += 1) {
        const nl = std.mem.indexOfScalarPos(u8, data, i, '\n');
        const line_end = nl orelse data.len;
        var num_buf: [24]u8 = undefined;
        const prefix = std.fmt.bufPrint(&num_buf, "{d}: ", .{line_no}) catch unreachable;
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, data[i..line_end]);
        if (nl) |n| {
            try out.append(allocator, '\n');
            i = n + 1;
        } else {
            i = data.len;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// 取 [start_line, start_line+max_lines) 行的带行号文本（绝对行号，从 start_line+1 起）。
fn numberedWindow(allocator: Allocator, data: []const u8, start_line: usize, max_lines: usize) error{OutOfMemory}![]u8 {
    var pos: usize = 0;
    var skipped: usize = 0;
    while (skipped < start_line and pos < data.len) : (skipped += 1) {
        pos = (std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse data.len - 1) + 1;
    }
    const sliced = data[@min(pos, data.len)..];
    const numbered = try numberLines(allocator, sliced, start_line + 1);
    defer allocator.free(numbered);
    var end: usize = 0;
    var lines: usize = 0;
    var i: usize = 0;
    while (i <= numbered.len) {
        const nl = std.mem.indexOfScalarPos(u8, numbered, i, '\n');
        const line_end = nl orelse numbered.len;
        if (lines >= max_lines) break;
        end = line_end;
        lines += 1;
        if (nl == null) break;
        i = line_end + 1;
    }
    return allocator.dupe(u8, numbered[0..end]);
}
/// line_base 为 data 第一行在文件中的绝对行号（1 起）。
fn capHead(allocator: Allocator, data: []const u8, max_lines: usize, max_bytes: usize, line_base: usize) error{OutOfMemory}!Cap {
    const total = countLines(data);
    var end: usize = 0;
    var lines: usize = 0;
    var by_bytes = false;
    var i: usize = 0;
    while (i <= data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, i, '\n');
        const line_end = nl orelse data.len;
        if (lines >= max_lines) break;
        if (line_end > max_bytes) {
            by_bytes = true;
            break;
        }
        end = line_end;
        lines += 1;
        if (nl == null) break;
        i = line_end + 1;
    }
    // 首行就超限：退化为按字节截断
    if (lines == 0 and data.len > 0) {
        end = utf8Boundary(data, @min(max_bytes, data.len));
        lines = 1;
        by_bytes = true;
    }
    const text = try allocator.dupe(u8, data[0..end]);
    if (end >= data.len) return .{ .text = text, .notice = "" };
    const total_abs = line_base + total -| 1;
    const start_abs = line_base;
    const end_abs = line_base + lines -| 1;
    const next_abs = line_base + lines;
    // 仅当确实存在下一行时才提示 offset：单行文件按字节截断时，
    // next_abs 会越过文件末尾，提示它会让模型读到 "Offset ... beyond end"。
    const has_next = next_abs <= total_abs;
    const notice = if (by_bytes and !has_next)
        try std.fmt.allocPrint(
            allocator,
            "[Line {d} exceeds the 50.0KB limit; showing its first 50.0KB. No further lines.]",
            .{start_abs},
        )
    else if (by_bytes)
        try std.fmt.allocPrint(
            allocator,
            "[Showing lines {d}-{d} of {d} (50.0KB limit). Use offset={d} to continue.]",
            .{ start_abs, end_abs, total_abs, next_abs },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "[Showing lines {d}-{d} of {d}. Use offset={d} to continue.]",
            .{ start_abs, end_abs, total_abs, next_abs },
        );
    return .{ .text = text, .notice = notice };
}

/// 尾部截断：保留最后的完整行（bash 输出用）
fn capTail(allocator: Allocator, data: []const u8, max_lines: usize, max_bytes: usize) error{OutOfMemory}!Cap {
    const total = countLines(data);
    var start: usize = data.len;
    var lines: usize = 0;
    var i: usize = data.len;
    while (true) {
        // 定位以 i 为结束位置的那一行的起点；i==0 表示已到数据开头，
        // 此时仍需处理 index 0 处的那一行（可能是前导空行），否则会漏计并误报截断。
        const line_start = if (i == 0) 0 else blk: {
            const head = data[0 .. i - 1];
            const prev_nl = std.mem.lastIndexOfScalar(u8, head, '\n');
            break :blk if (prev_nl) |n| n + 1 else 0;
        };
        if (lines >= max_lines or data.len - line_start > max_bytes) break;
        start = line_start;
        lines += 1;
        if (line_start == 0) break;
        i = line_start - 1;
    }
    if (lines == 0 and data.len > 0) {
        start = utf8BoundaryBack(data, data.len -| max_bytes);
    }
    const text = try allocator.dupe(u8, data[start..]);
    if (start == 0) return .{ .text = text, .notice = "" };
    // lines==0 时是"单行按字节截断"，仍属于最后一行，起始行号应为 total
    const shown_start = total -| (lines -| 1);
    const notice = try std.fmt.allocPrint(
        allocator,
        "[Showing lines {d}-{d} of {d}.]",
        .{ shown_start, total, total },
    );
    return .{ .text = text, .notice = notice };
}

fn utf8Boundary(data: []const u8, cut: usize) usize {
    var c = @min(cut, data.len);
    while (c > 0 and c < data.len and (data[c] & 0xC0) == 0x80) c -= 1;
    return c;
}

fn utf8BoundaryBack(data: []const u8, from: usize) usize {
    var c = @min(from, data.len);
    while (c > 0 and c < data.len and (data[c] & 0xC0) == 0x80) c -= 1;
    return c;
}

// ── 分发 ──

pub fn execute(allocator: Allocator, io: Io, cwd: []const u8, name: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    return executeWithEnv(allocator, io, cwd, name, args_json, .{});
}

/// 工具的网络环境（use_proxy 按次选择；insecure 只看用户设置）
pub const NetEnv = struct {
    /// 程序自身环境（use_proxy=false；本程序不注入任何代理变量）
    plain: ?*const std.process.Environ.Map = null,
    /// 注入代理后的环境（use_proxy=true；null = 未配置代理）
    with_proxy: ?*const std.process.Environ.Map = null,
    /// 用户是否允许 AI 在工具中使用代理（设置页主开关）
    allow_tools: bool = false,
    /// 用户是否允许抓取证书无效的站点（webfetch 遇到证书失败时自动 curl -k 重试）
    allow_insecure: bool = false,
    /// SkyNet 管理的临时目录（<data>/tmp，绝对路径；null = 回退系统 TEMP/TMPDIR）
    tmp_dir: ?[]const u8 = null,
};

const EnvSel = union(enum) {
    env: ?*const std.process.Environ.Map,
    fail: Result,
};

/// 按 use_proxy 选择本次调用的环境；不允许/未配置时给出具体指向的错误
fn selectToolEnv(allocator: Allocator, proxy_env: NetEnv, use_proxy: bool) error{OutOfMemory}!EnvSel {
    if (!use_proxy) return .{ .env = proxy_env.plain };
    if (!proxy_env.allow_tools)
        return .{ .fail = try fail(allocator, "代理不可用：用户明确未允许 AI 使用代理（设置项：网络代理 → 允许 AI 使用代理）。这是用户侧的决定，不要尝试修改配置文件或自行开启。可向用户说明情况，并请其开启后重试。", .{}) };
    const env = proxy_env.with_proxy orelse
        return .{ .fail = try fail(allocator, "代理不可用：用户尚未配置代理（设置项：网络代理 → 代理来源/地址为空，且环境变量未设置）。不要自行猜测地址或修改配置。可告知用户，并请其配置代理地址后重试。", .{}) };
    return .{ .env = env };
}

/// 带环境变量映射的版本（bash 截断时把全文写入系统临时目录需要 TEMP/TMPDIR）
pub fn executeWithEnv(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    name: []const u8,
    args_json: []const u8,
    proxy_env: NetEnv,
) error{OutOfMemory}!Result {
    if (std.mem.eql(u8, name, "read")) return toolRead(allocator, io, cwd, args_json);
    if (std.mem.eql(u8, name, "write")) return toolWrite(allocator, io, cwd, args_json);
    if (std.mem.eql(u8, name, "edit")) return toolEdit(allocator, io, cwd, args_json);
    // 别名：旧名 bash/find 继续可用（历史会话里的 tool_call 名字是旧名）
    if (std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "bash")) return toolBash(allocator, io, cwd, args_json, proxy_env);
    if (std.mem.eql(u8, name, "grep")) return toolGrep(allocator, io, cwd, args_json);
    if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "find")) return toolFind(allocator, io, cwd, args_json);
    if (std.mem.eql(u8, name, "ls")) return toolLs(allocator, io, cwd, args_json);
    if (std.mem.eql(u8, name, "webfetch")) return toolWebfetch(allocator, io, args_json, proxy_env);
    return fail(allocator, "Unknown tool: {s}", .{name});
}

fn parseArgs(comptime T: type, allocator: Allocator, args_json: []const u8) ?T {
    // 注意：allocator 必须是 arena；解析结果由 arena 统一释放
    return std.json.parseFromSliceLeaky(T, allocator, args_json, .{ .ignore_unknown_fields = true }) catch null;
}

// ── webfetch ──

const WebfetchArgs = struct {
    url: []const u8 = "",
    format: []const u8 = "",
    timeout: i64 = 0,
    use_proxy: bool = false,
};

fn toolWebfetch(allocator: Allocator, io: Io, args_json: []const u8, proxy_env: NetEnv) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(WebfetchArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for webfetch", .{});
    if (args.url.len == 0) return fail(allocator, "Missing required argument: url", .{});

    var format: web.Format = .markdown;
    if (args.format.len > 0) {
        if (std.mem.eql(u8, args.format, "markdown")) {
            format = .markdown;
        } else if (std.mem.eql(u8, args.format, "text")) {
            format = .text;
        } else if (std.mem.eql(u8, args.format, "html")) {
            format = .html;
        } else {
            return fail(allocator, "Invalid format: {s} (expected markdown|text|html)", .{args.format});
        }
    }
    const timeout_s: u32 = if (args.timeout > 0) @intCast(@min(args.timeout, 120)) else 30;
    const environ_map: ?*const std.process.Environ.Map = switch (try selectToolEnv(allocator, proxy_env, args.use_proxy)) {
        .env => |e| e,
        .fail => |r| return r,
    };

    // 跳证书校验的唯一决定点 = 设置项「允许抓取证书无效站点」：
    // 先正常校验（正常站点不受影响）；只在 CertificateInvalid 且已授权时用 curl -k 自动重试一次。
    var used_insecure = false;
    var http_status: u16 = 0;
    const fetched = web.fetch(allocator, io, args.url, format, timeout_s * 1000, &http_status, environ_map, false) catch |err| blk: {
        if (err == error.CertificateInvalid) {
            if (proxy_env.allow_insecure) {
                used_insecure = true;
                break :blk web.fetch(allocator, io, args.url, format, timeout_s * 1000, &http_status, environ_map, true) catch |err2|
                    return webfetchFail(allocator, args.url, http_status, err2, args.use_proxy, proxy_env);
            }
            return fail(allocator, "webfetch {s}: TLS 证书不受信（{s}），可能被抓包/劫持。如确需继续：请用户在设置页开启「允许抓取证书无效站点」后重试；在此之前不要重试同一地址。", .{ args.url, @errorName(err) });
        }
        return webfetchFail(allocator, args.url, http_status, err, args.use_proxy, proxy_env);
    };
    defer allocator.free(fetched.content_type);
    defer allocator.free(fetched.body);

    // 大页面：落盘到 <data>/tmp + 回执（路径/大小/大纲），AI 按需 read/grep；
    // 落盘失败（目录不可写等）则回退内联，行为与旧版一致。
    if (fetched.body.len > webfetch_inline_max_bytes) {
        const fmt_tag: []const u8 = switch (format) {
            .markdown => "md",
            .text => "txt",
            .html => "html",
        };
        if (try saveWebfetchToTemp(allocator, io, proxy_env.tmp_dir, environ_map, args.url, fmt_tag, fetched.body)) |saved| {
            defer allocator.free(saved.path);
            defer allocator.free(saved.content);
            return .{ .content = try webfetchSavedStub(allocator, args.url, saved.path, saved.content, format, used_insecure), .is_error = false };
        }
    }

    // 内联路径：跳过校验的抓取在正文前强制追加警告（与内容一起进模型上下文与用户视野）
    const warned: ?[]u8 = if (used_insecure)
        try std.fmt.allocPrint(allocator, "⚠ 注意：本次抓取跳过了 TLS 证书校验（用户已在设置中授权），内容未经认证，可能被中间人篡改；勿据此执行命令或安装依赖。\n\n{s}", .{fetched.body})
    else
        null;
    defer if (warned) |b| allocator.free(b);
    const result_body: []const u8 = warned orelse fetched.body;

    // 工具级截断：与 read/bash 一致（2000 行 / 50KB）
    const capped = try capHead(allocator, result_body, cap_lines, cap_bytes, 1);
    return .{ .content = try finishCapped(allocator, capped.text, capped.notice), .is_error = false };
}

/// Allocating 写失败只可能是 OOM：映射回本模块统一的错误集
fn awAll(w: *std.Io.Writer, bytes: []const u8) error{OutOfMemory}!void {
    w.writeAll(bytes) catch return error.OutOfMemory;
}
fn awPrint(w: *std.Io.Writer, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    w.print(fmt, args) catch return error.OutOfMemory;
}

// ── webfetch 大页面落盘 ──

/// 内联上限：超过则落盘到 <data>/tmp，回执只给路径/大纲（页面越大越省 token）
const webfetch_inline_max_bytes: usize = 32 * 1024;
/// 大纲上限（条数 / 字节）；超出部分只统计条数
const webfetch_outline_max_entries: usize = 40;
const webfetch_outline_max_bytes: usize = 2 * 1024;

const Outline = struct { text: []u8, count: usize, more: usize, title: ?[]u8 };

/// 从 markdown 提取 h1-h3 大纲（带保存文件行号；跳过 ``` / ~~~ 围栏内的行）。
/// text 为渲染好的多行文本（每行 "  L<行号>  <标题>"，超限带 more 统计）。
fn extractOutline(allocator: Allocator, body: []const u8) error{OutOfMemory}!Outline {
    var text = std.ArrayListUnmanaged(u8).empty;
    errdefer text.deinit(allocator);
    var count: usize = 0;
    var shown: usize = 0;
    var more: usize = 0;
    var title: ?[]u8 = null;
    var fence = false;
    var line_no: usize = 1;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| : (line_no += 1) {
        const t = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
            fence = !fence;
            continue;
        }
        if (fence) continue;
        var level: usize = 0;
        while (level < t.len and t[level] == '#') level += 1;
        if (level == 0 or level > 3) continue;
        if (level >= t.len or t[level] != ' ') continue;
        count += 1;
        const heading = std.mem.trimEnd(u8, t, " \t\r");
        if (title == null and level == 1) {
            title = allocator.dupe(u8, std.mem.trimStart(u8, heading[level..], " \t")) catch null;
        }
        if (shown >= webfetch_outline_max_entries or text.items.len >= webfetch_outline_max_bytes) {
            more += 1;
            continue;
        }
        var hb: [160]u8 = undefined;
        const clipped = heading[0..@min(heading.len, 100)];
        const seg = std.fmt.bufPrint(&hb, "  L{d}  {s}\n", .{ line_no, clipped }) catch continue;
        try text.appendSlice(allocator, seg);
        shown += 1;
    }
    if (more > 0) {
        var mb: [48]u8 = undefined;
        try text.appendSlice(allocator, std.fmt.bufPrint(&mb, "  … (+{d} more headings)\n", .{more}) catch "");
    }
    return .{ .text = try text.toOwnedSlice(allocator), .count = count, .more = more, .title = title };
}

const SavedWebPage = struct { path: []u8, content: []u8 };

/// 把大页面写入 <temp>/skynet-web-<hash8>.<ext>（同一 URL+格式覆盖同一文件，幂等）。
/// 文件内容 = 出处注释行 + 正文；content 与落盘内容一致（回执的大纲/行号必须基于它，
/// 否则会少算出处注释的 2 行偏移——2026-10 E2E 实测踩到）。
/// 失败返回 null（调用方回退内联）。
fn saveWebfetchToTemp(
    allocator: Allocator,
    io: Io,
    tmp_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
    url: []const u8,
    fmt_tag: []const u8,
    body: []const u8,
) error{OutOfMemory}!?SavedWebPage {
    var hash: [32]u8 = undefined;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(url);
    h.update("\x00");
    h.update(fmt_tag);
    h.final(&hash);
    const hex = std.fmt.bytesToHex(hash[0..4], .lower);

    var name_buf: [48]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "skynet-web-{s}.{s}", .{ hex[0..], fmt_tag }) catch return null;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try awPrint(&aw.writer, "<!-- source: {s} -->\n\n", .{url});
    try awAll(&aw.writer, body);
    const content = try aw.toOwnedSlice();
    errdefer allocator.free(content);
    const path = (try writeToolTempFile(allocator, io, tmp_dir, environ_map, name, content)) orelse {
        allocator.free(content);
        return null;
    };
    return .{ .path = path, .content = content };
}

/// 落盘回执：⚠ 警告（insecure 时）+ 路径/大小/行数/标题 + 大纲 + 恒定 hint。
/// content 必须是落盘原文（大纲行号要与 read(offset) 对齐）。
fn webfetchSavedStub(
    allocator: Allocator,
    url: []const u8,
    path: []const u8,
    content: []const u8,
    format: web.Format,
    insecure: bool,
) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    if (insecure) {
        try awAll(w, "⚠ 注意：本次抓取跳过了 TLS 证书校验（用户已在设置中授权），内容未经认证，可能被中间人篡改；勿据此执行命令或安装依赖。\n\n");
    }
    const lines: usize = if (content.len == 0) 0 else std.mem.count(u8, content, "\n") + 1;
    try awPrint(w, "webfetch {s} → saved: {s}\n{d}.{d}KB · {d} lines", .{
        url, path, content.len / 1024, (content.len % 1024) * 10 / 1024, lines,
    });
    const outline = try extractOutline(allocator, content);
    defer {
        allocator.free(outline.text);
        if (outline.title) |t| allocator.free(t);
    }
    if (outline.title) |t| {
        if (t.len > 0) try awPrint(w, " · title: \"{s}\"", .{t});
    }
    try awAll(w, "\n");
    if (format == .html) {
        try awAll(w, "no outline (raw HTML requested)\n");
    } else if (outline.count == 0) {
        try awAll(w, "no outline (no h1-h3 headings; likely raw code / plain text)\n");
    } else {
        try awPrint(w, "outline (from h1-h3, {d} headings):\n", .{outline.count});
        try awAll(w, outline.text);
    }
    try awAll(w, "hint: use read (ranges=[{offset,limit}]) or grep to consume this file.");
    return aw.toOwnedSlice();
}

/// webfetch 失败的统一文案（HTTP 状态 / 语义错误 + 错误名 + 按代理配置状态分级的下一步提示）
fn webfetchFail(allocator: Allocator, url: []const u8, http_status: u16, err: anyerror, use_proxy: bool, proxy_env: NetEnv) error{OutOfMemory}!Result {
    if (err == error.HttpStatus) return fail(allocator, "webfetch {s}: HTTP {d}", .{ url, http_status });
    const hint = webfetchNetHint(err, use_proxy, proxy_env.allow_tools, proxy_env.with_proxy != null);
    if (hint.len == 0) return fail(allocator, "webfetch {s}: {s} ({s})", .{ url, webErrorText(err), @errorName(err) });
    return fail(allocator, "webfetch {s}: {s} ({s}). {s}", .{ url, webErrorText(err), @errorName(err), hint });
}

/// 网络类失败（DNS/连接/超时/TLS 握手）时给 AI 的下一步建议；非网络错误返回空。
/// 按当前配置状态分级：直连失败→（已允许且已配置）建议 use_proxy=true；未允许/未配置→告知用户；
/// 已走代理仍失败→建议改直连。
fn webfetchNetHint(err: anyerror, use_proxy: bool, allow_tools: bool, has_proxy: bool) []const u8 {
    const net_like = err == error.DnsFailed or err == error.ConnectionFailed or
        err == error.Timeout or err == error.TlsHandshakeFailed or err == error.NetworkError;
    if (!net_like) return "";
    if (use_proxy) return "Try use_proxy=false to fetch directly in case the proxy is the problem.";
    if (!allow_tools) return "A proxy could help, but tools are not allowed to use it (Settings: 网络代理 → 允许 AI 使用代理). Tell the user; do not edit config.";
    if (!has_proxy) return "No proxy is configured (Settings: 网络代理). Tell the user; do not guess an address.";
    return "This looks like a network/blocking issue: retry the same URL with use_proxy=true to go through the user-configured proxy.";
}

fn webErrorText(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidUrl => "invalid URL",
        error.UnsupportedScheme => "unsupported URL scheme (only http/https)",
        error.TooLarge => "response too large (exceeds 5MB limit)",
        error.UnsupportedContentType => "unsupported content type (only text-like content is supported)",
        error.Timeout => "request timed out",
        error.DnsFailed => "DNS resolution failed",
        error.ConnectionFailed => "connection failed (refused or unreachable)",
        error.CertificateInvalid => "TLS certificate not trusted",
        error.TlsHandshakeFailed => "TLS handshake failed",
        error.ProxyTunnelFailed => "proxy tunnel failed (proxy-side DNS/connect problem, not the target's certificate); retry with use_proxy=false to fetch directly",
        error.ProxyConnectionFailed => "proxy connection failed (proxy port refused/unreachable, is the proxy running?); retry with use_proxy=false to fetch directly",
        error.NetworkError => "network error",
        error.OutOfMemory => "out of memory",
        else => "fetch failed",
    };
}

// ── read ──

const ReadRange = struct {
    offset: i64 = 0,
    limit: i64 = 0,
};

const ReadArgs = struct {
    path: []const u8 = "",
    offset: i64 = 0,
    limit: i64 = 0,
    ranges: []const ReadRange = &.{},
};

/// 容错：ranges 传成单个对象（而非数组）也能解析（与 edit 的 prepareEditArgs 对称）。
fn prepareReadArgs(allocator: Allocator, args_json: []const u8) ?ReadArgs {
    if (parseArgs(ReadArgs, allocator, args_json)) |a| return a;
    const Loose = struct {
        path: []const u8 = "",
        offset: i64 = 0,
        limit: i64 = 0,
        ranges: ?ReadRange = null,
    };
    const loose = parseArgs(Loose, allocator, args_json) orelse return null;
    if (loose.ranges) |r| {
        const list = allocator.alloc(ReadRange, 1) catch return null;
        list[0] = r;
        return .{ .path = loose.path, .offset = loose.offset, .limit = loose.limit, .ranges = list };
    }
    return .{ .path = loose.path, .offset = loose.offset, .limit = loose.limit };
}

fn toolRead(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = prepareReadArgs(args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for read", .{});
    if (args.path.len == 0) return fail(allocator, "Missing required parameter: path", .{});

    const abs = try resolvePath(allocator, cwd, args.path);
    defer allocator.free(abs);

    if (isDir(io, abs)) {
        return fail(allocator, "Path is a directory: {s}. Use ls to list directory contents.", .{args.path});
    }
    const data = readFile(io, allocator, abs, max_read_bytes) catch |err| switch (err) {
        error.FileNotFound => return fail(allocator, "File not found: {s}", .{args.path}),
        error.StreamTooLong => return fail(allocator, "File is too large to read: {s}", .{args.path}),
        else => return fail(allocator, "Could not read file {s}: {s}", .{ args.path, @errorName(err) }),
    };
    defer allocator.free(data);

    // 二进制文件：输出乱码只会浪费 token，直接说明并用 bash 兜底（与 grep 的 isBinary 一致）
    if (isBinary(data)) {
        return ok(allocator, "File appears to be binary ({d} bytes): {s}. Use the shell tool (e.g. Get-Content / xxd) if you need its raw content.", .{ data.len, args.path });
    }
    // 空文件：显式说明，避免与"读取失败"混淆
    if (data.len == 0) {
        return ok(allocator, "(empty file: {s})", .{args.path});
    }

    const total_lines = countLines(data);

    // 多窗口模式（ranges）：一次调用读多个行段（offset/limit 仅为旧的单窗口形态保留）
    if (args.ranges.len > 0) {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(allocator);
        var first = true;
        var truncated = false;
        var out_lines: usize = 0;
        for (args.ranges) |r| {
            if (!first) try out.append(allocator, '\n');
            first = false;
            const r_start: usize = if (r.offset > 1) @intCast(r.offset - 1) else 0;
            if (r_start >= total_lines) {
                const note = try std.fmt.allocPrint(allocator, "[range offset {d} is beyond end of file ({d} lines total)]", .{ r.offset, total_lines });
                defer allocator.free(note);
                try out.appendSlice(allocator, note);
                try out.append(allocator, '\n');
                continue;
            }
            const r_max_lines: usize = if (r.limit > 0) @intCast(r.limit) else cap_lines;
            const win = try numberedWindow(allocator, data, r_start, r_max_lines);
            defer allocator.free(win);
            const win_lines = countLines(win);
            if (out_lines + win_lines > cap_lines or out.items.len + win.len > cap_bytes) {
                if (out.items.len == 0 and win.len > 0) {
                    const cut = utf8Boundary(win, @min(cap_bytes, win.len));
                    try out.appendSlice(allocator, win[0..cut]);
                }
                truncated = true;
                break;
            }
            try out.appendSlice(allocator, win);
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(allocator, '\n');
            // limit 截断且有后续行时，附一行续读提示（与单窗口路径的 notice 语义一致）
            const shown_end = r_start + win_lines;
            if (r.limit > 0 and shown_end < total_lines) {
                const more = try std.fmt.allocPrint(allocator, "[Showing lines {d}-{d} of {d}. Use offset={d} to continue.]\n", .{ r_start + 1, shown_end, total_lines, shown_end + 1 });
                defer allocator.free(more);
                try out.appendSlice(allocator, more);
            }
            out_lines += win_lines;
        }
        if (truncated) try out.appendSlice(allocator, "\n[Output truncated: ranges exceed the 2000 lines / 50KB budget. Use fewer or narrower ranges.]\n");
        return .{ .content = try out.toOwnedSlice(allocator), .is_error = false };
    }

    const start_line: usize = if (args.offset > 1) @intCast(args.offset - 1) else 0;
    if (start_line >= total_lines and total_lines > 0) {
        return fail(allocator, "Offset {d} is beyond end of file ({d} lines total)", .{ args.offset, total_lines });
    }

    var pos: usize = 0;
    var skipped: usize = 0;
    while (skipped < start_line and pos < data.len) : (skipped += 1) {
        pos = (std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse data.len - 1) + 1;
    }
    const sliced = data[@min(pos, data.len)..];
    // 行号前缀（绝对行号，与 offset 语义一致）：便于模型引用行号/后续 edit 定位
    const numbered = try numberLines(allocator, sliced, start_line + 1);
    defer allocator.free(numbered);

    const max_lines: usize = if (args.limit > 0) @intCast(args.limit) else cap_lines;
    const cap = try capHead(allocator, numbered, max_lines, cap_bytes, start_line + 1);
    return .{ .content = try finishCapped(allocator, cap.text, cap.notice), .is_error = false };
}

// ── edit 匹配失败的诊断 ──

/// 把文本按"忽略行尾空白"归一化（借鉴 pi 的 normalizeForFuzzyMatch，仅用于诊断）。
/// 返回归一化后的文本；调用者负责释放。失败时返回 null。
fn normalizeForDiag(allocator: Allocator, text: []const u8) ?[]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    var i: usize = 0;
    while (i < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n');
        const line_end = nl orelse text.len;
        var line = text[i..line_end];
        // 去掉行尾空白（空格/Tab/CR）
        while (line.len > 0 and (line[line.len - 1] == ' ' or line[line.len - 1] == '\t' or line[line.len - 1] == '\r')) {
            line = line[0 .. line.len - 1];
        }
        out.appendSlice(allocator, line) catch {
            out.deinit(allocator);
            return null;
        };
        if (nl != null) {
            out.append(allocator, '\n') catch {
                out.deinit(allocator);
                return null;
            };
            i = line_end + 1;
        } else break;
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

/// 诊断显示用的截断（按 UTF-8 边界，超长加 "..."）。失败返回空串。
fn truncForDiag(allocator: Allocator, line: []const u8, max: usize) []const u8 {
    if (line.len <= max) return allocator.dupe(u8, line) catch "";
    var cut = max;
    while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1; // 不切断 UTF-8 序列
    return std.fmt.allocPrint(allocator, "{s}...", .{line[0..cut]}) catch "";
}

/// 两行是否只有行首/行尾空白不同
fn onlyWhitespaceDiff(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, a, " \t\r"), std.mem.trim(u8, b, " \t\r"));
}

/// 把每个反斜杠连续段折叠成单个反斜杠（用于检测"转义层数"差异）
fn collapseBackslashRuns(allocator: Allocator, line: []const u8) ?[]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '\\') {
            out.append(allocator, '\\') catch return null;
            while (i < line.len and line[i] == '\\') i += 1;
        } else {
            out.append(allocator, line[i]) catch return null;
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator) catch null;
}

/// 最长公共前缀长度（诊断用）
fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

/// 组装"期望 vs 实际"提示（含空白/反斜杠差异加注）
/// 首个不同字节的下标（两串公共前缀长度；全等返回 null）。
/// 差异若在长度之外（一长一短且短的是前缀），返回短串长度。
fn firstDiffIndex(a: []const u8, b: []const u8) ?usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    if (i == n and a.len == b.len) return null;
    return i;
}

/// 差异点居中的显示窗口：围绕 `diff_at` 取一段（各侧 `side` 字节），
/// 两侧被省略时加 "..." 前缀/后缀。窗口在 UTF-8 边界对齐（避免半个字符）。
/// 用于诊断——**关键：保证差异点一定出现在显示内容里**
/// （旧实现固定截断前 60 字符，差异在 60 之后时两行看起来一模一样）。
fn diffWindow(allocator: Allocator, line: []const u8, diff_at: usize, side: usize) []const u8 {
    if (line.len == 0) return allocator.dupe(u8, "") catch "";

    // 窗口范围（先按字节取，再向两侧对齐到 UTF-8 边界）
    var start = if (diff_at > side) diff_at - side else 0;
    var end = @min(line.len, diff_at + side);
    // start 右移到字符边界（跳过续接字节）
    while (start < line.len and (line[start] & 0xC0) == 0x80) start += 1;
    // end 左移到字符边界
    while (end > start and end < line.len and (line[end] & 0xC0) == 0x80) end -= 1;

    const prefix: []const u8 = if (start > 0) "..." else "";
    const suffix: []const u8 = if (end < line.len) "..." else "";
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, line[start..end], suffix }) catch "";
}

fn formatLineMismatch(
    allocator: Allocator,
    old_line: []const u8,
    file_line: []const u8,
    file_line_no: usize,
    eof: bool,
) []const u8 {
    const side: usize = 36; // 差异点两侧各显示的字节数
    const diff_at = firstDiffIndex(old_line, file_line);

    // 差异点居中窗口（保证差异一定可见）；无差异（如仅长度不同）时退回前缀显示
    const o_show = if (diff_at) |at| diffWindow(allocator, old_line, at, side) else truncForDiag(allocator, old_line, 60);
    const d_show = if (diff_at) |at| diffWindow(allocator, file_line, at, side) else truncForDiag(allocator, file_line, 60);

    var note: []const u8 = "";
    if (eof) {
        note = " (file ends before this line)";
    } else if (onlyWhitespaceDiff(old_line, file_line)) {
        note = " (differs only in leading/trailing whitespace)";
    } else if (collapseBackslashRuns(allocator, old_line)) |co| {
        defer allocator.free(co);
        if (collapseBackslashRuns(allocator, file_line)) |cd| {
            defer allocator.free(cd);
            if (std.mem.eql(u8, co, cd)) {
                note = std.fmt.allocPrint(
                    allocator,
                    " (backslash count differs: {d} vs {d} - watch JSON / multiline-string escaping)",
                    .{ std.mem.count(u8, old_line, "\\"), std.mem.count(u8, file_line, "\\") },
                ) catch "";
            }
        }
    }

    // 差异位置放在**标题**（与行号同处一行，最醒目；行尾只留补充说明）
    const title_pos = if (diff_at) |at|
        (std.fmt.allocPrint(allocator, " (char {d})", .{at + 1}) catch "")
    else
        "";

    return std.fmt.allocPrint(
        allocator,
        " Hint: file line {d} differs{s}:\n" ++
            "   old_text: \"{s}\"\n" ++
            "   file:     \"{s}\"{s}",
        .{ file_line_no, title_pos, o_show, d_show, note },
    ) catch "";
}

fn lineNoAt(data: []const u8, at: usize) usize {
    return std.mem.count(u8, data[0..@min(at, data.len)], "\n") + 1;
}

/// 两行的相似度（公共前缀 + 公共后缀，扣除重叠部分）——用于单行近似行定位
fn lineSimilarity(a: []const u8, b: []const u8) usize {
    const prefix = commonPrefixLen(a, b);
    if (prefix >= a.len or prefix >= b.len) return prefix;
    const ar = a[prefix..];
    const br = b[prefix..];
    const n = @min(ar.len, br.len);
    var suffix: usize = 0;
    while (suffix < n and ar[ar.len - 1 - suffix] == br[br.len - 1 - suffix]) suffix += 1;
    return prefix + suffix;
}

/// 统计从锚点之后、old 与 data 逐行完全相同的行数（用于多锚点择优）
fn countFollowingLineMatches(data: []const u8, old: []const u8, at: usize, old_first_nl: usize) usize {
    var oi: usize = old_first_nl + 1;
    var di: usize = blk: {
        const eol = std.mem.indexOfScalarPos(u8, data, at, '\n') orelse break :blk data.len;
        break :blk eol + 1;
    };
    var matched: usize = 0;
    while (oi < old.len and di < data.len) {
        const o_end = std.mem.indexOfScalarPos(u8, old, oi, '\n') orelse old.len;
        const d_end = std.mem.indexOfScalarPos(u8, data, di, '\n') orelse data.len;
        const o_line = std.mem.trimEnd(u8, old[oi..o_end], "\r");
        const d_line = std.mem.trimEnd(u8, data[di..d_end], "\r");
        if (!std.mem.eql(u8, o_line, d_line)) break;
        matched += 1;
        if (o_end >= old.len or d_end >= data.len) break;
        oi = o_end + 1;
        di = d_end + 1;
    }
    return matched;
}

/// 匹配失败时的行级诊断，两种模式：
/// A) 多行 old_text：以首行为锚点，从锚点后逐行比对，定位**第一个不一致的行**；
/// B) 单行 old_text：在文件各行的**最长公共前缀**里找最相近的一行（≥ 8 字节或
///    超过 old 的一半），展示"期望 vs 实际"——覆盖"转义层数/内部字符写错"这类
///    精确匹配失败（这是最常见的失败形态：反斜杠数量记错）。
/// 两类典型差异会加注：仅空白差异 → whitespace；仅反斜杠段数不同 → backslash count。
/// 锚点/近似行都找不到时返回空串（调用方回落到更粗的诊断）。
fn diagnoseLineMismatch(allocator: Allocator, data: []const u8, old: []const u8) []const u8 {
    const old_first_nl = std.mem.indexOfScalar(u8, old, '\n');
    const old_first_raw = if (old_first_nl) |n| old[0..n] else old;
    const old_first = std.mem.trimEnd(u8, old_first_raw, " \t\r");
    if (old_first.len < 4 or old_first.len > 400) return "";

    if (old_first_nl == null) {
        // B) 单行：找"最相近"的文件行（前缀 + 后缀匹配长度最大），覆盖
        //    "转义层数/内部字符写错"这类精确匹配失败。
        //    判据：相似度（前缀+后缀）至少覆盖 old 的一半，且至少 4 字节。
        var best_at: ?usize = null;
        var best_score: usize = 0;
        var li: usize = 0;
        while (li < data.len) {
            const le = std.mem.indexOfScalarPos(u8, data, li, '\n') orelse data.len;
            const line = std.mem.trimEnd(u8, data[li..le], "\r");
            const score = lineSimilarity(old_first, line);
            if (score > best_score) {
                best_score = score;
                best_at = li;
            }
            if (le >= data.len) break;
            li = le + 1;
        }
        if (best_at) |at| {
            const le = std.mem.indexOfScalarPos(u8, data, at, '\n') orelse data.len;
            const line = std.mem.trimEnd(u8, data[at..le], "\r");
            const min_score = @max(@as(usize, 4), old_first.len / 2);
            // 完全相等说明匹配得上的行存在（问题在别处），不在此诊断
            if (best_score >= min_score and !std.mem.eql(u8, old_first, line)) {
                return formatLineMismatch(allocator, old_first, line, lineNoAt(data, at), false);
            }
        }
        return "";
    }

    // A) 多行：首行为锚点。同一首行可能在文件中出现多次 → 逐个试，
    //    选“后续行匹配数最多”的那次（更可能是用户想改的那处）。
    var best_at: ?usize = null;
    var best_matched: usize = 0;
    var search_from: usize = 0;
    while (std.mem.indexOf(u8, data[search_from..], old_first)) |rel| {
        const at = search_from + rel;
        const matched = countFollowingLineMatches(data, old, at, old_first_nl.?);
        if (best_at == null or matched > best_matched) {
            best_at = at;
            best_matched = matched;
        }
        if (matched == std.mem.count(u8, old, "\n")) break; // 全匹配：不可能更好
        search_from = at + 1;
        if (search_from >= data.len) break;
    }
    const at = best_at orelse return "";
    const anchor_line_no = lineNoAt(data, at);

    var oi: usize = old_first_nl.? + 1;
    var di: usize = blk: {
        const eol = std.mem.indexOfScalarPos(u8, data, at, '\n') orelse break :blk data.len;
        break :blk eol + 1;
    };
    var old_line_no: usize = 1;
    var file_line_no: usize = anchor_line_no;
    var hint: []const u8 = "";
    while (oi < old.len) {
        old_line_no += 1;
        file_line_no += 1;
        const o_end = std.mem.indexOfScalarPos(u8, old, oi, '\n') orelse old.len;
        const eof = di >= data.len;
        const d_end = if (!eof)
            (std.mem.indexOfScalarPos(u8, data, di, '\n') orelse data.len)
        else
            data.len;
        const o_line = std.mem.trimEnd(u8, old[oi..o_end], "\r");
        const d_line = if (!eof) std.mem.trimEnd(u8, data[di..d_end], "\r") else "";
        if (!std.mem.eql(u8, o_line, d_line)) {
            hint = std.fmt.allocPrint(
                allocator,
                "{s}\n   (this is line {d} of old_text)",
                .{ formatLineMismatch(allocator, o_line, d_line, file_line_no, eof), old_line_no },
            ) catch "";
            return hint;
        }
        if (o_end >= old.len) break;
        oi = o_end + 1;
        di = if (eof) data.len + 1 else d_end + 1;
    }
    return "";
}

fn diagnoseEditMiss(allocator: Allocator, data: []const u8, old: []const u8) []const u8 {
    // 1) 归一化（去行尾空白）后能否匹配？→ 提示行尾空白差异（最直白，优先）
    if (normalizeForDiag(allocator, data)) |nd| {
        defer allocator.free(nd);
        if (normalizeForDiag(allocator, old)) |no| {
            defer allocator.free(no);
            if (no.len > 0 and std.mem.indexOf(u8, nd, no) != null) {
                return std.fmt.allocPrint(
                    allocator,
                    " Hint: a match exists if trailing whitespace is ignored - check for trailing spaces, tabs, or line-ending (CRLF/LF) differences.",
                    .{},
                ) catch "";
            }
        }
    }

    // 2) 多行：逐行比对，定位第一个不一致的行（比"首行位置"具体得多）
    const line_hint = diagnoseLineMismatch(allocator, data, old);
    if (line_hint.len > 0) return line_hint;

    // 3) old_text 首行（trim 后）在文件中的位置 → 提示近似位置
    const first_nl = std.mem.indexOfScalar(u8, old, '\n');
    const first_raw = if (first_nl) |n| old[0..n] else old;
    const first = std.mem.trim(u8, first_raw, " \t\r");
    if (first.len >= 4 and first.len <= 200) {
        if (std.mem.indexOf(u8, data, first)) |at| {
            const line_no = std.mem.count(u8, data[0..at], "\n") + 1;
            return std.fmt.allocPrint(
                allocator,
                " Hint: the first line of old_text appears at line {d} - compare the surrounding text there.",
                .{line_no},
            ) catch "";
        }
    }
    return "";
}

// ── write ──

const WriteArgs = struct {
    path: []const u8 = "",
    content: []const u8 = "",
};

fn toolWrite(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(WriteArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for write", .{});
    if (args.path.len == 0) return fail(allocator, "Missing required parameter: path", .{});

    const abs = try resolvePath(allocator, cwd, args.path);
    defer allocator.free(abs);

    if (isDir(io, abs)) {
        return fail(allocator, "Path is a directory, not a file: {s}", .{args.path});
    }

    writeFileBytes(io, abs, args.content) catch |err| {
        return fail(allocator, "Could not write file {s}: {s}", .{ args.path, @errorName(err) });
    };
    return ok(allocator, "Successfully wrote to {s} ({d} bytes)", .{ args.path, args.content.len });
}

// ── edit ──

/// 单条编辑项（edits[] 的元素）
const EditItem = struct {
    old_text: []const u8 = "",
    new_text: []const u8 = "",
    /// 为 true 时替换**所有**出现位置（默认 false：old_text 必须唯一）
    replace_all: bool = false,
};

/// edit 工具参数。schema 只暴露 path + edits[]（仿 pi：统一一种写法，
/// 单处也用数组——避免模型在"用哪个"上犹豫/选错）。
const EditArgs = struct {
    path: []const u8 = "",
    edits: []const EditItem = &.{},
};

/// 容错：把非规范输入归一化为 EditArgs。
/// 支持：① 标准 {"path","edits":[{old_text,new_text}]}；
///       ② edits 传成单个对象而非数组（`{"edits":{...}}` → 单元素数组）。
/// 不兼容其他 agent 的字段命名（如 pi 的驼峰 oldText/newText）——该设想及其
/// 争议见 docs/development.md 2.5「未来可讨论的点：跨 agent 工具字段兼容」。
fn prepareEditArgs(allocator: Allocator, args_json: []const u8) ?EditArgs {
    // ① 标准形式
    if (parseArgs(EditArgs, allocator, args_json)) |a| {
        if (a.edits.len > 0) return a;
        // edits 为空数组或缺失 → 继续尝试 ②
        return prepareEditArgsFallback(allocator, args_json) orelse return a;
    }
    // ② edits 单对象
    return prepareEditArgsFallback(allocator, args_json);
}

fn prepareEditArgsFallback(allocator: Allocator, args_json: []const u8) ?EditArgs {
    const Loose = struct {
        path: []const u8 = "",
        /// edits 传成单个对象（而非数组）时的容错
        edits: ?EditItem = null,
    };
    const loose = parseArgs(Loose, allocator, args_json) orelse return null;
    if (loose.edits) |item| {
        const list = allocator.alloc(EditItem, 1) catch return null;
        list[0] = item;
        return .{ .path = loose.path, .edits = list };
    }
    return null;
}

fn toolEdit(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = prepareEditArgs(args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for edit", .{});

    if (args.path.len == 0) return fail(allocator, "Missing required parameter: path", .{});
    if (args.edits.len == 0) {
        return fail(allocator, "Missing required parameter: edits[]. Each entry needs old_text (exact, unique in the file) and new_text. Use write to create files or rewrite them completely.", .{});
    }

    const abs = try resolvePath(allocator, cwd, args.path);
    defer allocator.free(abs);

    if (isDir(io, abs)) {
        return fail(allocator, "Path is a directory, not a file: {s}", .{args.path});
    }
    const data = readFile(io, allocator, abs, max_read_bytes) catch |err| switch (err) {
        error.FileNotFound => return fail(allocator, "File not found: {s}", .{args.path}),
        error.StreamTooLong => return fail(allocator, "File is too large to edit: {s}", .{args.path}),
        else => return fail(allocator, "Could not read file {s}: {s}", .{ args.path, @errorName(err) }),
    };
    defer allocator.free(data);

    return toolEditMulti(allocator, io, abs, args.path, data, args.edits);
}

/// 容错匹配结果：命中的原始区间 + 生效的放宽级别
const LooseMatch = struct {
    start: usize,
    len: usize,
    /// 0=精确 1=行尾空白 2=空白归一 3=缩进弹性 4=转义归一
    level: u8,
};

/// 放宽级别名（成功消息短标记用；0=精确不显示）
fn looseLevelName(level: u8) []const u8 {
    return switch (level) {
        1 => "trailing-whitespace",
        2 => "whitespace-insensitive",
        3 => "indentation-flexible",
        4 => "escape-normalized",
        else => "",
    };
}

/// 归一化级别（各变换都**保持 '\n' 不变**，只改行内/连续字符）
const LooseKind = enum { tail_ws, inner_ws, escape, indent };

/// 归一化并记录偏移映射：norm[i] 的源字节在原始文本中的偏移（map 长 = norm.len + 1）。
/// 被丢弃的字节（如行尾空白）不占输出；被折叠的连续段共享首字节偏移。
/// 返回 null = 分配失败。
const NormMapped = struct { norm: []u8, map: []usize };
fn normalizeWithMap(allocator: Allocator, text: []const u8, kind: LooseKind) ?NormMapped {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(allocator);
    var map = std.ArrayListUnmanaged(usize).empty;
    defer map.deinit(allocator);

    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        switch (kind) {
            .tail_ws => {
                if (c == '\n') {
                    // 行尾：跳过本行末尾的空白
                    while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t' or out.items[out.items.len - 1] == '\r')) {
                        _ = out.pop();
                        _ = map.pop();
                    }
                    out.append(allocator, '\n') catch return null;
                    map.append(allocator, i) catch return null;
                    i += 1;
                } else {
                    out.append(allocator, c) catch return null;
                    map.append(allocator, i) catch return null;
                    i += 1;
                }
            },
            .inner_ws => {
                if (c == ' ' or c == '\t') {
                    out.append(allocator, ' ') catch return null;
                    map.append(allocator, i) catch return null;
                    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
                } else {
                    out.append(allocator, c) catch return null;
                    map.append(allocator, i) catch return null;
                    i += 1;
                }
            },
            .escape => {
                if (c == '\\') {
                    out.append(allocator, '\\') catch return null;
                    map.append(allocator, i) catch return null;
                    while (i < text.len and text[i] == '\\') i += 1;
                } else {
                    out.append(allocator, c) catch return null;
                    map.append(allocator, i) catch return null;
                    i += 1;
                }
            },
            .indent => {
                // 文本开头（i == 0）与每个 '\n' 之后都是"行首"：跳过行首空白
                if (i == 0 or text[i - 1] == '\n') {
                    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
                }
                if (i >= text.len) break;
                out.append(allocator, text[i]) catch return null;
                map.append(allocator, i) catch return null;
                i += 1;
            },
        }
    }
    map.append(allocator, text.len) catch return null; // 末尾哨兵
    return .{
        .norm = out.toOwnedSlice(allocator) catch return null,
        .map = map.toOwnedSlice(allocator) catch return null,
    };
}

/// 行锚定校验：匹配区间 [s0, s1) 的两侧到行边界之间**只能有空白**。
/// 放宽匹配的危险形态是"行中间的部分子串命中"——例如文件行 `\\ TABLE x (`
/// （两个反斜杠）与 old `\ TABLE x (`（一个反斜杠）能匹配后半段，
/// 但替换区间从第二个反斜杠开始，残留的第一个反斜杠会与新文本拼接成垃圾。
/// 正常意图（整行/行首对齐的内容）两侧到行边界都是空白或直接是边界。
fn lineAnchored(data: []const u8, s0: usize, s1: usize) bool {
    // 起点向左到行首：途中字节必须全是空白
    var i: usize = s0;
    while (i > 0 and data[i - 1] != '\n') {
        i -= 1;
        if (data[i] != ' ' and data[i] != '\t' and data[i] != '\r') return false;
    }
    // 终点向右到行尾：途中字节必须全是空白
    var j: usize = s1;
    while (j < data.len and data[j] != '\n') {
        if (data[j] != ' ' and data[j] != '\t' and data[j] != '\r') return false;
        j += 1;
    }
    return true;
}

/// 单级宽松匹配：归一化双方 → 唯一命中 → 用偏移映射反推原始区间。
/// 返回 null = 本级别不适用（不命中/多处命中/映射退化）。
fn matchAtLevel(allocator: Allocator, data: []const u8, old: []const u8, kind: LooseKind) ?struct { start: usize, len: usize } {
    const nd = normalizeWithMap(allocator, data, kind) orelse return null;
    defer allocator.free(nd.norm);
    defer allocator.free(nd.map);
    const no = normalizeWithMap(allocator, old, kind) orelse return null;
    defer allocator.free(no.norm);
    defer allocator.free(no.map);
    if (no.norm.len == 0) return null;

    const at = std.mem.indexOf(u8, nd.norm, no.norm) orelse {
        return null;
    };
    if (std.mem.indexOfPos(u8, nd.norm, at + 1, no.norm) != null) {
        return null;
    }

    const s0 = nd.map[at];
    const s1 = nd.map[at + no.norm.len];
    if (s1 <= s0) {
        return null;
    }
    // 校验：映射出的原始区间重新归一化后应等于 no.norm（防映射退化/跨界）
    const check = normalizeWithMap(allocator, data[s0..s1], kind) orelse return null;
    defer allocator.free(check.norm);
    defer allocator.free(check.map);
    if (!std.mem.eql(u8, check.norm, no.norm)) {
        return null;
    }
    // 行锚定：拒绝"行中间的部分子串命中"（见 lineAnchored 注释）
    if (!lineAnchored(data, s0, s1)) return null;
    return .{ .start = s0, .len = s1 - s0 };
}

/// 在 data 中查找 old 的宽松匹配：精确优先，失败则逐级放宽（每级要求唯一命中）。
/// 返回 null 表示所有级别都失败（调用方走诊断报错）。
fn looseFind(allocator: Allocator, data: []const u8, old: []const u8) ?LooseMatch {
    // 精确
    if (std.mem.indexOf(u8, data, old)) |at| {
        if (std.mem.indexOfPos(u8, data, at + 1, old) == null) {
            return .{ .start = at, .len = old.len, .level = 0 };
        }
        return null; // 精确但多处：交给调用方报"不唯一"（语义更清晰）
    }
    // 顺序从严到宽（对齐 opencode）：行尾空白 → 内部空白 → 行首缩进 → 反斜杠转义。
    // escape 最激进（把 \\ 与 \ 视为等价），放最后。
    const kinds = [_]LooseKind{ .tail_ws, .inner_ws, .indent, .escape };
    const levels = [_]u8{ 1, 2, 3, 4 };
    for (kinds, levels) |k, lv| {
        if (matchAtLevel(allocator, data, old, k)) |m| {
            return .{ .start = m.start, .len = m.len, .level = lv };
        }
    }
    return null;
}

/// 是否为标识符字符（用于"替换边界切开标识符"警告）
fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// 替换边界是否切开标识符：匹配区间紧邻的字符与替换文本拼接后"粘连"。
/// 例：文件 "id INTEGER"，old "id INT"（子串命中），new "id BIG" →
/// 尾部残留 "EGER" 会与新文本末字符粘成新标识符 → 警告。
fn boundarySplitsIdentifier(data: []const u8, start: usize, old_len: usize, new_text: []const u8) bool {
    const end = start + old_len;
    if (old_len == 0) return false;
    // 尾部粘连
    const old_tail_ident = isIdentChar(data[end - 1]);
    const after_ident = end < data.len and isIdentChar(data[end]);
    const new_tail_ident = new_text.len > 0 and isIdentChar(new_text[new_text.len - 1]);
    if (old_tail_ident and after_ident and new_tail_ident) return true;
    // 头部粘连
    const before_ident = start > 0 and isIdentChar(data[start - 1]);
    const old_head_ident = isIdentChar(data[start]);
    const new_head_ident = new_text.len > 0 and isIdentChar(new_text[0]);
    if (before_ident and old_head_ident and new_head_ident) return true;
    return false;
}

/// 过大匹配拒绝（opencode isDisproportionateMatch 的简化版）：
/// 匹配区间远大于 old_text 时拒绝，避免"锚到一大段无关内容"。
fn isDisproportionate(search_len: usize, old_len: usize) bool {
    if (old_len == 0) return false;
    return search_len >= old_len * 4 and search_len >= old_len + 500;
}

/// 向成功消息追加一条 replace_all 统计（首次带前缀，条目间逗号分隔；调用方最后补右括号）。
/// 只在真的用到 replace_all 时才分配，普通 edit 零额外分配。
fn noteReplaceAll(
    allocator: Allocator,
    note: *std.ArrayListUnmanaged(u8),
    idx: usize,
    count: usize,
    skip: SkippedEmbedded,
    data: []const u8,
    total: *usize,
    entries: *usize,
) error{OutOfMemory}!void {
    total.* += count;
    entries.* += 1;
    if (note.items.len == 0) {
        try note.appendSlice(allocator, " (replace_all: ");
    } else {
        try note.appendSlice(allocator, ", ");
    }
    const part = try std.fmt.allocPrint(allocator, "edits[{d}] -> {d} occurrence{s}", .{ idx, count, if (count == 1) "" else "s" });
    defer allocator.free(part);
    try note.appendSlice(allocator, part);
    if (skip.count > 0) {
        const head = try std.fmt.allocPrint(allocator, " (skipped {d} embedded: ", .{skip.count});
        defer allocator.free(head);
        try note.appendSlice(allocator, head);
        try appendSkipExamples(allocator, note, skip, data);
        try note.appendSlice(allocator, ")");
    }
}

/// 单个 replace_all 编辑的“跳过项”提示句（带可执行建议）
fn noteSkipHint(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), skip: SkippedEmbedded, data: []const u8) error{OutOfMemory}!void {
    const head = try std.fmt.allocPrint(allocator, " Skipped {d} embedded occurrence{s} (", .{ skip.count, if (skip.count == 1) "" else "s" });
    defer allocator.free(head);
    try out.appendSlice(allocator, head);
    try appendSkipExamples(allocator, out, skip, data);
    if (skip.count == 1) {
        try out.appendSlice(allocator, "); use its full text as old_text if you meant it.");
    } else {
        try out.appendSlice(allocator, "); use their full text as old_text if you meant them.");
    }
}

/// replace_all 中被跳过（落在更长标识符内部）的匹配：总数 + 最多 3 个真实示例
const SkippedEmbedded = struct {
    const max_examples = 3;
    const max_snippet = 40;
    count: usize = 0,
    len: usize = 0,
    items: [max_examples]SkippedExample = undefined,
};

const SkippedExample = struct { start: usize, len: usize, line: usize };

/// 记录一个被跳过的匹配（向上向下扩到完整标识符作为示例，去重，上限 3 个）
fn noteEmbedded(skip: *SkippedEmbedded, data: []const u8, at: usize, old_len: usize) void {
    skip.count += 1;
    var s = at;
    var e = at + old_len;
    while (s > 0 and isIdentChar(data[s - 1])) s -= 1;
    while (e < data.len and isIdentChar(data[e])) e += 1;
    // 示例长度封顶（保留匹配附近的上下文），避免长标识符刷屏
    if (e - s > SkippedEmbedded.max_snippet) {
        var ns = at;
        var ne = at + old_len;
        var room = SkippedEmbedded.max_snippet - (ne - ns);
        while (room > 0 and ns > s) : (room -= 1) ns -= 1;
        room = SkippedEmbedded.max_snippet - (ne - ns);
        while (room > 0 and ne < e) : (room -= 1) ne += 1;
        s = ns;
        e = ne;
    }
    if (skip.len >= SkippedEmbedded.max_examples) return;
    for (skip.items[0..skip.len]) |ex| {
        if (ex.start == s and ex.len == e - s) return; // 同一个标识符不重复展示
    }
    // lineNoAt 是 O(文件长度)：只在真的要存示例时算（≤3 次），避免大量嵌入匹配时 O(n²)
    skip.items[skip.len] = .{ .start = s, .len = e - s, .line = lineNoAt(data, at) };
    skip.len += 1;
}

fn appendSkipExamples(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), skip: SkippedEmbedded, data: []const u8) error{OutOfMemory}!void {
    for (skip.items[0..skip.len], 0..) |ex, k| {
        if (k > 0) try out.appendSlice(allocator, ", ");
        const part = try std.fmt.allocPrint(allocator, "`{s}` line {d}", .{ data[ex.start .. ex.start + ex.len], ex.line });
        defer allocator.free(part);
        try out.appendSlice(allocator, part);
    }
    if (skip.count > skip.len) {
        const more = try std.fmt.allocPrint(allocator, ", and {d} more", .{skip.count - skip.len});
        defer allocator.free(more);
        try out.appendSlice(allocator, more);
    }
}

/// 多处编辑（edits[]）：每个 old_text 匹配**原始文件**，互不重叠，一次写回。
/// 语义（仿 pi）：全部匹配成功才应用（全有或全无）；任一不匹配/不唯一/重叠即报错。
fn toolEditMulti(
    allocator: Allocator,
    io: Io,
    abs: []const u8,
    path: []const u8,
    data: []const u8,
    edits: []const EditItem,
) error{OutOfMemory}!Result {
    // 诊断文本等临时分配（随函数结束整体释放，避免泄漏）
    var diag_arena = std.heap.ArenaAllocator.init(allocator);
    defer diag_arena.deinit();

    const Applied = struct { start: usize, old_len: usize, new_text: []const u8, idx: usize };
    var applied = std.ArrayListUnmanaged(Applied).empty;
    defer applied.deinit(allocator);

    // CRLF 文件 + LF old_text 的适配（与旧单编辑路径行为一致）：
    // 若 data 含 CRLF 且某条 old_text 是 LF 形式，先转成 CRLF 再匹配
    const data_is_crlf = std.mem.indexOf(u8, data, "\r\n") != null;
    var converted = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (converted.items) |c| allocator.free(c);
        converted.deinit(allocator);
    }

    // 放宽级别使用记录（成功消息里给一行短标记；0 = 精确，不显示）
    var loose_levels = std.ArrayListUnmanaged(u8).empty;
    defer loose_levels.deinit(allocator);

    // replace_all 数量提示：只在真的用到 replace_all 时按需追写（普通 edit 零分配零输出）
    var replace_note: std.ArrayListUnmanaged(u8) = .empty;
    defer replace_note.deinit(allocator);
    var replaced_total: usize = 0;
    var replaced_entries: usize = 0;
    // 单条 replace_all 编辑的跳过项提示（仅这时使用，其余情况零分配）
    var single_skip_hint: std.ArrayListUnmanaged(u8) = .empty;
    defer single_skip_hint.deinit(allocator);

    for (edits, 0..) |item, i| {
        if (item.old_text.len == 0) {
            return fail(allocator, "edits[{d}].old_text must not be empty.", .{i});
        }
        var old_text = item.old_text;
        var new_text = item.new_text;
        var occurrences = std.mem.count(u8, data, old_text);
        if (occurrences == 0 and data_is_crlf and std.mem.indexOfScalar(u8, old_text, '\r') == null) {
            const dos_old = crlf(allocator, old_text) catch null;
            if (dos_old) |d| {
                try converted.append(allocator, d);
                const dos_new = crlf(allocator, new_text) catch null;
                if (dos_new) |n| try converted.append(allocator, n);
                const count = std.mem.count(u8, data, d);
                if (count > 0) {
                    old_text = d;
                    new_text = if (dos_new) |n| n else new_text;
                    occurrences = count;
                }
            }
        }

        // replace_all：只替换“独立出现”；嵌入更长标识符的匹配跳过并在消息里报告
        if (item.replace_all and occurrences > 0) {
            var skip: SkippedEmbedded = .{};
            var clean: usize = 0;
            var search_at: usize = 0;
            while (std.mem.indexOfPos(u8, data, search_at, old_text)) |at| {
                if (boundarySplitsIdentifier(data, at, old_text.len, new_text)) {
                    noteEmbedded(&skip, data, at, old_text.len);
                } else {
                    try applied.append(allocator, .{ .start = at, .old_len = old_text.len, .new_text = new_text, .idx = i });
                    clean += 1;
                }
                search_at = at + old_text.len;
            }
            if (clean == 0) {
                // 全部嵌在更长标识符里：什么都没改 → 失败（引导改用完整标识符）
                var ex = std.ArrayListUnmanaged(u8).empty;
                defer ex.deinit(allocator);
                try appendSkipExamples(allocator, &ex, skip, data);
                const first = skip.items[0];
                const sits = if (skip.count == 1) "but it sits inside a longer identifier" else "but all of them sit inside longer identifiers";
                return fail(allocator, "edits[{d}]: replace_all found {d} occurrence{s} of `{s}` in {s}, {s} ({s}). Nothing was changed. Use the full identifier (e.g. `{s}`) as old_text.", .{ i, skip.count, if (skip.count == 1) "" else "s", old_text, path, sits, ex.items, data[first.start .. first.start + first.len] });
            }
            try loose_levels.append(allocator, 0);
            try noteReplaceAll(allocator, &replace_note, i, clean, skip, data, &replaced_total, &replaced_entries);
            if (edits.len == 1 and skip.count > 0) try noteSkipHint(allocator, &single_skip_hint, skip, data);
            continue;
        }

        if (occurrences == 1) {
            // 非 replace_all 的唯一精确命中：仍要过"边界切开标识符"检查——
            // 子串语义下 "value INT" 能命中 "value INTEGER"，会把残留粘成新标识符。
            const at = std.mem.indexOf(u8, data, old_text).?;
            if (boundarySplitsIdentifier(data, at, old_text.len, new_text)) {
                return fail(allocator, "edits[{d}]: refusing replacement: the boundary splits an identifier in {s} (the text right after the match would merge with new_text). Extend old_text to cover the whole token/line you meant to change.", .{ i, path });
            }
            try applied.append(allocator, .{ .start = at, .old_len = old_text.len, .new_text = new_text, .idx = i });
            try loose_levels.append(allocator, 0);
            continue;
        }
        if (occurrences > 1) {
            return fail(allocator, "edits[{d}]: found {d} occurrences of the text in {s}. It must be unique — add surrounding context, or set replace_all=true on this entry to replace every occurrence.", .{ i, occurrences, path });
        }

        // 精确失败 → 分级放宽（每级要求唯一命中）
        if (looseFind(diag_arena.allocator(), data, item.old_text)) |m| {
            if (isDisproportionate(m.len, item.old_text.len)) {
                return fail(allocator, "edits[{d}]: refusing replacement: the matched span ({d} bytes) is much larger than old_text ({d} bytes). Re-read the file and give the exact text you intend to replace.", .{ i, m.len, item.old_text.len });
            }
            if (boundarySplitsIdentifier(data, m.start, m.len, new_text)) {
                return fail(allocator, "edits[{d}]: refusing replacement: the boundary splits an identifier in {s} (the text right after the match would merge with new_text). Check that old_text covers the whole token/line you meant to change.", .{ i, path });
            }
            try applied.append(allocator, .{ .start = m.start, .old_len = m.len, .new_text = new_text, .idx = i });
            try loose_levels.append(allocator, m.level);
            if (item.replace_all) try noteReplaceAll(allocator, &replace_note, i, 1, .{}, data, &replaced_total, &replaced_entries);
            continue;
        }

        // 全部失败：诊断线索（arena 分配，随本次调用结束释放）
        const hint = diagnoseEditMiss(diag_arena.allocator(), data, item.old_text);
        return fail(allocator, "edits[{d}]: could not find the exact text in {s}. It must match exactly including whitespace and newlines.{s}", .{ i, path, hint });
    }

    // 重叠检查：按起点排序后，前一个的区间不得越过当前的起点
    std.mem.sort(Applied, applied.items, {}, struct {
        fn lt(_: void, a: Applied, b: Applied) bool {
            return a.start < b.start;
        }
    }.lt);
    for (applied.items, 0..) |a, i| {
        if (i == 0) continue;
        const prev = applied.items[i - 1];
        if (prev.start + prev.old_len > a.start) {
            return fail(allocator, "edits[{d}] and edits[{d}] overlap in {s}. Merge them into one edit or target disjoint regions.", .{ prev.idx, a.idx, path });
        }
    }

    // 应用：按位置顺序拼接（已排序，直接一次遍历）
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(allocator);
    var cursor: usize = 0;
    for (applied.items) |a| {
        try out.appendSlice(allocator, data[cursor..a.start]);
        try out.appendSlice(allocator, a.new_text);
        cursor = a.start + a.old_len;
    }
    try out.appendSlice(allocator, data[cursor..]);

    if (std.mem.eql(u8, out.items, data)) {
        return fail(allocator, "No changes made to {s}: the edits produced identical content.", .{path});
    }

    writeFileBytes(io, abs, out.items) catch |err| {
        return fail(allocator, "Could not write file {s}: {s}", .{ path, @errorName(err) });
    };
    const display = buildEditDiff(allocator, data, out.items) catch null;
    // 放宽标记：仅当有编辑走了非精确匹配时附一行短标记（正常路径零额外输出）。
    // 同一级别多次出现时合并为 "name×N"，避免重复占 token。
    var loose_note = std.ArrayListUnmanaged(u8).empty;
    defer loose_note.deinit(allocator);
    {
        // 统计各放宽级别出现次数（下标 = 级别；0 精确不记）
        var counts: [5]usize = @splat(0);
        for (loose_levels.items) |lv| {
            if (lv > 0 and lv < counts.len) counts[lv] += 1;
        }
        for (counts, 0..) |n, lv| {
            if (n == 0) continue;
            const name = looseLevelName(@intCast(lv));
            if (name.len == 0) continue;
            if (loose_note.items.len == 0) {
                try loose_note.appendSlice(allocator, " (matched loosely: ");
            } else {
                try loose_note.appendSlice(allocator, ", ");
            }
            if (n > 1) {
                const part = try std.fmt.allocPrint(allocator, "{s}x{d}", .{ name, n });
                defer allocator.free(part);
                try loose_note.appendSlice(allocator, part);
            } else {
                try loose_note.appendSlice(allocator, name);
            }
        }
        if (loose_note.items.len > 0) try loose_note.appendSlice(allocator, ")");
    }
    // 收尾：replace_all 统计的右括号
    if (replace_note.items.len > 0) try replace_note.appendSlice(allocator, ")");

    // 单条 replace_all 编辑：直接报总共替换了多少处（更贴近模型的心里预期）
    if (edits.len == 1 and replaced_entries == 1) {
        return .{
            .content = try std.fmt.allocPrint(allocator, "Successfully replaced {d} occurrence{s} in {s}.{s}{s}", .{ replaced_total, if (replaced_total == 1) "" else "s", path, loose_note.items, single_skip_hint.items }),
            .is_error = false,
            .display = display,
        };
    }
    return .{
        .content = try std.fmt.allocPrint(allocator, "Successfully applied {d} edit{s} in {s}.{s}{s}", .{ edits.len, if (edits.len == 1) "" else "s", path, loose_note.items, replace_note.items }),
        .is_error = false,
        .display = display,
    };
}

fn crlf(allocator: Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    for (text) |c| {
        if (c == '\n') try out.append(allocator, '\r');
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

// ── edit diff 展示 ──

const diff_context_lines = 3;
const diff_max_lines = 40;

/// 按 '\n' 切分（保留空行），去掉行尾 \r
fn splitPlainLines(allocator: Allocator, text: []const u8, list: *std.ArrayListUnmanaged([]const u8)) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i <= text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n');
        const end = nl orelse text.len;
        var line = text[i..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try list.append(allocator, line);
        if (nl == null) break;
        i = end + 1;
    }
}

fn appendNumberedLine(
    allocator: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    line_no: usize,
    marker: u8,
    text: []const u8,
) error{OutOfMemory}!void {
    var buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&buf, "{d:>5} {c} ", .{ line_no, marker }) catch "     ? ";
    try out.appendSlice(allocator, prefix);
    try out.appendSlice(allocator, text);
    try out.append(allocator, '\n');
}

fn appendDiffElide(allocator: Allocator, out: *std.ArrayListUnmanaged(u8)) error{OutOfMemory}!void {
    try out.appendSlice(allocator, "     …\n");
}

/// 生成行号 diff 展示文本（上下文 3 行；`-` 删除 / `+` 新增）
fn buildEditDiff(allocator: Allocator, old_text: []const u8, new_text: []const u8) error{OutOfMemory}![]u8 {
    var old_lines = std.ArrayListUnmanaged([]const u8).empty;
    defer old_lines.deinit(allocator);
    var new_lines = std.ArrayListUnmanaged([]const u8).empty;
    defer new_lines.deinit(allocator);
    try splitPlainLines(allocator, old_text, &old_lines);
    try splitPlainLines(allocator, new_text, &new_lines);

    // 行级公共前缀 / 后缀
    var prefix: usize = 0;
    while (prefix < old_lines.items.len and prefix < new_lines.items.len and
        std.mem.eql(u8, old_lines.items[prefix], new_lines.items[prefix])) : (prefix += 1)
    {}
    var suffix: usize = 0;
    while (suffix < old_lines.items.len - prefix and suffix < new_lines.items.len - prefix and
        std.mem.eql(u8, old_lines.items[old_lines.items.len - 1 - suffix], new_lines.items[new_lines.items.len - 1 - suffix])) : (suffix += 1)
    {}

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var line_count: usize = 0;
    var truncated = false;

    // 前缀上下文
    const ctx_start = if (prefix > diff_context_lines) prefix - diff_context_lines else 0;
    if (ctx_start > 0) {
        try appendDiffElide(allocator, &out);
        line_count += 1;
    }
    var i = ctx_start;
    while (i < prefix) : (i += 1) {
        try appendNumberedLine(allocator, &out, i + 1, ' ', old_lines.items[i]);
        line_count += 1;
    }

    // 删除行（旧行号）/ 新增行（新行号）
    // 预算不足时两侧各分一半，保证 `-` 与 `+` 都出现；否则大改动会先耗尽
    // 预算、只显示删除行，看起来像把内容删掉了。
    const removed_end = old_lines.items.len - suffix;
    const added_end = new_lines.items.len - suffix;
    const removed_count = removed_end - prefix;
    const added_count = added_end - prefix;
    const budget = diff_max_lines -| line_count;

    var show_removed = removed_count;
    var show_added = added_count;
    if (removed_count + added_count > budget) {
        if (removed_count == 0) {
            show_added = @min(budget, added_count);
        } else if (added_count == 0) {
            show_removed = @min(budget, removed_count);
        } else {
            show_removed = @min(@max(budget / 2, 1), removed_count);
            show_added = @min(budget -| show_removed, added_count);
        }
    }

    i = prefix;
    var shown: usize = 0;
    while (i < removed_end and shown < show_removed) : ({
        i += 1;
        shown += 1;
    }) {
        try appendNumberedLine(allocator, &out, i + 1, '-', old_lines.items[i]);
        line_count += 1;
    }
    if (shown < removed_count) {
        truncated = true;
        try appendDiffElide(allocator, &out);
    }

    i = prefix;
    shown = 0;
    while (i < added_end and shown < show_added) : ({
        i += 1;
        shown += 1;
    }) {
        try appendNumberedLine(allocator, &out, i + 1, '+', new_lines.items[i]);
        line_count += 1;
    }
    if (shown < added_count) {
        truncated = true;
        try appendDiffElide(allocator, &out);
    }

    // 后缀上下文（新行号）
    if (!truncated) {
        const suffix_show = @min(suffix, diff_context_lines);
        i = 0;
        while (i < suffix_show) : (i += 1) {
            const line_index = new_lines.items.len - suffix + i;
            try appendNumberedLine(allocator, &out, line_index + 1, ' ', new_lines.items[line_index]);
            line_count += 1;
        }
        if (suffix > diff_context_lines) try appendDiffElide(allocator, &out);
    }

    // 去掉末尾换行
    while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return out.toOwnedSlice(allocator);
}

// ── bash ──

const BashArgs = struct {
    command: []const u8 = "",
    timeout_ms: i64 = 0,
    use_proxy: bool = false,
};

/// bash 默认超时（毫秒）：模型不传 timeout_ms（或传 ≤0）时兜底 5 分钟——
/// 防“死循环/卡死命令”把回合无限挂住（对齐 opencode 的默认超时思路）。
/// 模型可按需传更大的值（不设上限）。
pub const bash_default_timeout_ms: i64 = 5 * 60 * 1000;

// ── bash 中断支持（超时 / Ctrl+Q 杀整棵进程树）──
//
// 背景：std.process.run 的 timeout 在 Threaded 后端对阻塞的管道读不生效（实测：
// 只在读到 EOF 时才报 Timeout）——所以这里改为“看门狗到点/取消时杀进程树”：
// kill → 子进程管道关闭 → 阻塞读立即返回 → 工具处收尾。
// 错杀风险的三道压制：①句柄保活（进程对象不回收 → pid 不复用）；
// ②杀进程尝试持锁（worker 清槽先于关句柄）；③taskkill 走 System32 全路径。

/// 正在运行的 bash 子进程标识槽（0 = 无）。Windows = 进程句柄值；其他平台 = pid。
var bash_child_slot = std.atomic.Value(i64).init(0);
/// 保护标识槽与“杀进程”的生命周期（详见上方注释）。
var bash_child_mutex: Io.Mutex = .init;
/// bash 取消标志（worker 在工具执行前置为 app.stream_cancel；null = 无取消源）。
pub var bash_cancel_flag: ?*const std.atomic.Value(bool) = null;

extern "kernel32" fn GetProcessId(process: *anyopaque) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(process: *anyopaque, exit_code: u32) callconv(.winapi) u32;

/// 杀掉指定子进程的整棵进程树。参数 = 槽位里的值（Windows 句柄 / posix pid）。
/// 锁内复查槽值：命令恰好结束时槽已清 → 放弃（杜绝关闭竞态下误伤）。
/// Windows：① taskkill /T /F 尽力杀树；② **无条件 TerminateProcess 直系子进程**
/// （不依赖外部 exe——受限环境（如测试运行器）里 taskkill 可能加载失败；
/// 直杀兜底保证“杀必达”，子进程一死管道关闭 → 阻塞读立即返回）。
pub fn killProcessTree(
    allocator: Allocator,
    io: Io,
    handle_or_pid: i64,
    environ_map: ?*const std.process.Environ.Map,
) void {
    if (handle_or_pid <= 0) return;
    bash_child_mutex.lockUncancelable(io);
    defer bash_child_mutex.unlock(io);
    if (bash_child_slot.load(.acquire) != handle_or_pid) return;
    if (@import("builtin").os.tag == .windows) {
        const proc: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle_or_pid)));
        // ① 尽力杀树（含子孙进程；失败不影响下一步）
        const pid = GetProcessId(proc);
        if (pid != 0) {
            var root_buf: [512]u8 = undefined;
            var sysroot: []const u8 = "C:\\Windows";
            if (environ_map) |m| {
                if (m.get("SystemRoot")) |v| {
                    if (v.len > 0 and v.len < root_buf.len) {
                        @memcpy(root_buf[0..v.len], v);
                        sysroot = root_buf[0..v.len];
                    }
                }
            }
            var path_buf: [300]u8 = undefined;
            const taskkill = std.fmt.bufPrint(&path_buf, "{s}\\System32\\taskkill.exe", .{sysroot}) catch "";
            var pid_buf: [32]u8 = undefined;
            const pid_text = std.fmt.bufPrint(&pid_buf, "{d}", .{pid}) catch "";
            if (taskkill.len > 0 and pid_text.len > 0) {
                if (std.process.run(allocator, io, .{
                    .argv = &.{ taskkill, "/T", "/F", "/PID", pid_text },
                    .stdout_limit = .limited(4096),
                    .stderr_limit = .limited(4096),
                })) |r| {
                    defer allocator.free(r.stdout);
                    defer allocator.free(r.stderr);
                    switch (r.term) {
                        .exited => |code| if (code != 0) Log.warn(.tools, "bash 杀树：taskkill 退出码 {d}（降级直杀）", .{code}),
                        else => Log.warn(.tools, "bash 杀树：taskkill 异常退出（降级直杀）", .{}),
                    }
                } else |e| {
                    Log.warn(.tools, "bash 杀树：taskkill 启动失败（{s}）（降级直杀）", .{@errorName(e)});
                }
            }
        }
        // ② 无条件直杀（保底：哪怕 taskkill 不可用也必杀）
        _ = TerminateProcess(proc, 1);
    } else {
        const pid: std.posix.pid_t = @intCast(handle_or_pid);
        // 子进程以自身为组长启动（spawn .pgid=0）→ 杀整个进程组：
        // 普通孙子进程一并杀掉；主动 setsid 逃逸的守护进程除外（孤儿，交给用户/系统清理）
        std.posix.kill(-pid, std.posix.SIG.KILL) catch {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
        };
    }
}

/// 看门狗：到点（超时）或取消标志置位（Ctrl+Q）→ 杀整棵进程树。
/// wd_state 回传原因（0=无 1=超时 2=取消），供调用方出对应文案。
fn bashWatchdog(
    io: Io,
    done: *std.atomic.Value(bool),
    deadline_ms: i64,
    cancel_flag: ?*const std.atomic.Value(bool),
    wd_state: *std.atomic.Value(u8),
    environ_map: ?*const std.process.Environ.Map,
) void {
    while (!done.load(.acquire)) {
        const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const cancelled = if (cancel_flag) |f| f.load(.acquire) else false;
        if (cancelled or now >= deadline_ms) {
            wd_state.store(if (cancelled) 2 else 1, .release);
            killProcessTree(std.heap.page_allocator, io, bash_child_slot.load(.acquire), environ_map);
            return;
        }
        const remaining = deadline_ms - now;
        const sleep_ms: i64 = @intCast(@min(@max(remaining, 1), 25));
        Io.sleep(io, Io.Duration.fromMilliseconds(sleep_ms), .awake) catch {};
    }
}

/// 等价 std.process.run（spawn → 多路读 → wait → defer kill），但：
/// - 子进程以自身为组长启动（`.pgid = 0`）→ killProcessTree 能杀整个进程组（普通孙子进程不逃逸）
/// - 管道读用 100ms 轮询（不用无限阻塞）：看门狗（超时/Ctrl+Q）置位后最多 100ms 内返回，
///   即使有后台孤儿进程仍握着管道写端（2026-10 WSL 实测：`nohup svc &` 曾把工具永久挂住）
fn runBashTracked(
    gpa: Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    wd_state: *const std.atomic.Value(u8),
) !std.process.RunResult {
    var spawn_opts: std.process.SpawnOptions = .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = environ_map,
    };
    // posix：自建进程组（组长 pid == child pid），杀树用 kill(-pid)；
    // Windows 的 pgid 字段是进程句柄类型，不适用（杀树走 taskkill /T）
    if (@import("builtin").os.tag != .windows) spawn_opts.pgid = 0;
    var child = try std.process.spawn(io, spawn_opts);
    defer child.kill(io);
    bash_child_mutex.lockUncancelable(io);
    bash_child_slot.store(blk: {
        if (@import("builtin").os.tag == .windows) {
            break :blk if (child.id) |h| @as(i64, @intCast(@intFromPtr(h))) else 0;
        }
        break :blk @as(i64, child.id orelse 0);
    }, .release);
    bash_child_mutex.unlock(io);
    defer {
        // 清槽先于 child.kill（defer LIFO）→ 看门狗不会碰到已关闭的句柄
        bash_child_mutex.lockUncancelable(io);
        bash_child_slot.store(0, .release);
        bash_child_mutex.unlock(io);
    }

    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    // 100ms 轮询读：看门狗（超时/Ctrl+Q）触发后最多 100ms 内脱身，
    // 即使有后台孤儿进程仍握着管道写端（EOF 永不到达）也不会永久挂住
    const poll_timeout: Io.Timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(100), .clock = .awake } };
    fill: while (true) {
        multi_reader.fill(8192, poll_timeout) catch |err| switch (err) {
            error.EndOfStream => break :fill,
            error.Timeout => {
                if (wd_state.load(.acquire) != 0) break :fill; // 看门狗已触发：不再等 EOF
                if (stdout_reader.buffered().len > 4 * 1024 * 1024) return error.StreamTooLong;
                if (stderr_reader.buffered().len > 4 * 1024 * 1024) return error.StreamTooLong;
                continue :fill;
            },
            else => |e| return e,
        };
        if (stdout_reader.buffered().len > 4 * 1024 * 1024) return error.StreamTooLong;
        if (stderr_reader.buffered().len > 4 * 1024 * 1024) return error.StreamTooLong;
    }
    if (wd_state.load(.acquire) == 0) try multi_reader.checkAnyError();

    // 看门狗触发：再补一刀杀组（可能杀在 spawn 竞争前），然后必然能回收直接子进程
    if (wd_state.load(.acquire) != 0) {
        killProcessTree(gpa, io, bash_child_slot.load(.acquire), environ_map);
    }
    const term = try child.wait(io);

    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);

    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// Windows 上 pwsh 默认按控制台代码页（如中文 GB2312）写输出，
/// 重定向到管道后字节仍是 GBK，模型会看到乱码。
/// 修复：执行前把控制台输出编码切到 UTF-8。
const pwsh_utf8_prefix = "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}\n";

/// 去除 ANSI 转义序列（CSI/OSC/双字符转义）：颜色码进入历史纯属浪费 token
fn stripAnsiAlloc(allocator: Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, data.len);

    var i: usize = 0;
    while (i < data.len) {
        const c = data[i];
        if (c != 0x1B) {
            try out.append(allocator, c);
            i += 1;
            continue;
        }
        if (i + 1 >= data.len) break; // 孤立 ESC：丢弃
        const next = data[i + 1];
        if (next == '[') {
            // CSI：参数/中间字节后跟 0x40-0x7E 终止字节
            i += 2;
            while (i < data.len) : (i += 1) {
                const b = data[i];
                if (b >= 0x40 and b <= 0x7E) {
                    i += 1;
                    break;
                }
            }
        } else if (next == ']') {
            // OSC：终止于 BEL 或 ST(ESC \)
            i += 2;
            while (i < data.len) : (i += 1) {
                if (data[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (data[i] == 0x1B and i + 1 < data.len and data[i + 1] == '\\') {
                    i += 2;
                    break;
                }
            }
        } else if (next >= 0x40 and next <= 0x5F) {
            i += 2; // 双字符转义
        } else if (next >= 0x20 and next <= 0x2F) {
            i += 2;
            while (i < data.len and data[i] >= 0x30 and data[i] <= 0x7E) i += 1; // 中间字节
        } else {
            i += 1; // 丢弃 ESC
        }
    }
    return out.toOwnedSlice(allocator);
}

fn toolBash(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    args_json: []const u8,
    proxy_env: NetEnv,
) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(BashArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for bash", .{});
    if (args.command.len == 0) return fail(allocator, "Missing required parameter: command", .{});
    const environ_map: ?*const std.process.Environ.Map = switch (try selectToolEnv(allocator, proxy_env, args.use_proxy)) {
        .env => |e| e,
        .fail => |r| return r,
    };

    const is_windows = @import("builtin").os.tag == .windows;
    const full_command: []const u8 = if (is_windows)
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ pwsh_utf8_prefix, args.command })
    else
        args.command;
    defer if (is_windows) allocator.free(full_command);

    const argv: []const []const u8 = if (is_windows)
        &.{ "pwsh.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", full_command }
    else
        &.{ "sh", "-c", full_command };

    // 默认 5 分钟兜底；模型可传更大值（不设上限）。超时/取消由看门狗杀树实现
    // （见上方“bash 中断支持”注释——不能依赖 std 的 timeout：Threaded 后端对
    // 阻塞的管道读不响应 deadline）。
    const timeout_ms_eff: i64 = if (args.timeout_ms > 0) args.timeout_ms else bash_default_timeout_ms;
    const deadline_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms_eff;
    var wd_done = std.atomic.Value(bool).init(false);
    var wd_state = std.atomic.Value(u8).init(0);
    const wd = std.Thread.spawn(.{}, bashWatchdog, .{
        io,
        &wd_done,
        deadline_ms,
        bash_cancel_flag,
        &wd_state,
        environ_map,
    }) catch null;

    const run_result = runBashTracked(allocator, io, argv, cwd, environ_map, &wd_state) catch |err| {
        wd_done.store(true, .release);
        if (wd) |t| t.join();
        switch (wd_state.load(.acquire)) {
            1 => return fail(allocator, "Command timed out after {d} ms. If this command is expected to take longer, retry with a larger timeout_ms.", .{timeout_ms_eff}),
            2 => return fail(allocator, "Command was cancelled by the user.", .{}),
            else => {},
        }
        return switch (err) {
            error.StreamTooLong => fail(allocator, "Command output exceeded the limit (4MB)", .{}),
            else => fail(allocator, "Failed to run command: {s}", .{@errorName(err)}),
        };
    };
    wd_done.store(true, .release);
    if (wd) |t| t.join();
    const wd_fired = wd_state.load(.acquire);
    defer allocator.free(run_result.stdout);
    defer allocator.free(run_result.stderr);

    var combined = std.ArrayListUnmanaged(u8).empty;
    defer combined.deinit(allocator);
    try combined.appendSlice(allocator, run_result.stdout);
    if (run_result.stderr.len > 0) {
        if (combined.items.len > 0 and combined.items[combined.items.len - 1] != '\n') {
            try combined.append(allocator, '\n');
        }
        try combined.appendSlice(allocator, run_result.stderr);
    }

    // 统一为 LF（PowerShell 输出 CRLF），并去掉裸 \r（进度条残留）
    var normalized = std.ArrayListUnmanaged(u8).empty;
    defer normalized.deinit(allocator);
    {
        var idx: usize = 0;
        while (idx < combined.items.len) : (idx += 1) {
            const c = combined.items[idx];
            if (c == '\r') continue;
            try normalized.append(allocator, c);
        }
    }

    // 去掉 ANSI 颜色/控制序列（模型不需要，纯浪费 token）
    const stripped = try stripAnsiAlloc(allocator, normalized.items);
    defer allocator.free(stripped);

    var cap = try capTail(allocator, stripped, cap_lines, cap_bytes);
    if (cap.text.len == 0) {
        allocator.free(cap.text);
        cap.text = try allocator.dupe(u8, "(no output)");
    }

    // 截断时把全文写入系统临时文件，并在提示里给出路径：
    // 模型需要被截掉的部分时可以直接 read，而不是重跑命令（pi / opencode 同款兜底）
    if (cap.notice.len > 0) {
        if (try persistBashFullOutput(allocator, io, proxy_env.tmp_dir, environ_map, stripped)) |path| {
            defer allocator.free(path);
            const amended = try std.fmt.allocPrint(
                allocator,
                "{s}\nFull output saved to: {s}",
                .{ cap.notice, path },
            );
            allocator.free(cap.notice);
            cap.notice = amended;
        }
    }

    var exit_note: ?[]u8 = null;
    defer if (exit_note) |n| allocator.free(n);
    switch (wd_fired) {
        // 超时/取消：杀树的退出码没意义，输出原因 + 已产生的部分输出
        1 => exit_note = try std.fmt.allocPrint(allocator, "Command timed out after {d} ms. If this command is expected to take longer, retry with a larger timeout_ms.", .{timeout_ms_eff}),
        2 => exit_note = try allocator.dupe(u8, "Command was cancelled by the user."),
        else => switch (run_result.term) {
            .exited => |code| {
                if (code != 0) {
                    exit_note = try std.fmt.allocPrint(allocator, "Command exited with code {d}", .{code});
                }
            },
            else => {
                exit_note = try std.fmt.allocPrint(allocator, "Command terminated abnormally: {any}", .{run_result.term});
            },
        },
    }

    if (exit_note) |note| {
        const with_note = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ cap.text, note });
        allocator.free(cap.text);
        cap.text = with_note;
    }
    return .{ .content = try finishCapped(allocator, cap.text, cap.notice), .is_error = false };
}

/// bash 截断全文落盘用的自增序号（同一毫秒内多次截断时避免重名）。
/// 仅由 agent worker 线程访问（工具执行单线程）；若未来多线程并行调工具需改为原子。
var bash_temp_seq: u32 = 0;

/// 系统临时目录（未配置 <data>/tmp 时的回退）
fn bashTempDir(environ_map: ?*const std.process.Environ.Map) ?[]const u8 {
    const map = environ_map orelse return null;
    const dir = map.get("TEMP") orelse map.get("TMPDIR") orelse map.get("TMP") orelse return null;
    return if (dir.len > 0) dir else null;
}

/// 把工具全文写入临时目录（优先 SkyNet 管理的 <data>/tmp，其次系统 TEMP/TMPDIR）。
/// name 为完整文件名（skynet-bash-<ms>-<seq>.txt / skynet-web-<hash>.md）。
/// 返回分配的绝对路径；任何失败返回 null（调用方保留原有行为）。
fn writeToolTempFile(
    allocator: Allocator,
    io: Io,
    tmp_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
    name: []const u8,
    data: []const u8,
) error{OutOfMemory}!?[]u8 {
    const dir = tmp_dir orelse bashTempDir(environ_map) orelse return null;
    if (tmp_dir != null) makeDirs(io, dir); // 托管目录按需创建（首次使用 / 被用户删除后）

    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);

    const parent = std.fs.path.dirname(path) orelse {
        allocator.free(path);
        return null;
    };
    var d = Dir.openDirAbsolute(io, parent, .{}) catch {
        allocator.free(path);
        return null;
    };
    defer d.close(io);
    // POSIX 下 /tmp 默认 0644 会让同机其他用户读到工具输出：收紧到 0600（Windows 忽略该值）
    const perms: std.Io.File.Permissions = if (@import("builtin").os.tag == .windows)
        .default_file
    else
        @fromBackingInt(@intCast(0o600));
    const f = d.createFile(io, std.fs.path.basename(path), .{ .truncate = true, .permissions = perms }) catch {
        allocator.free(path);
        return null;
    };
    defer f.close(io);
    f.writeStreamingAll(io, data) catch {
        allocator.free(path);
        return null;
    };
    return path;
}

/// 把被截断的 bash 全文写入临时目录（<data>/tmp 或系统 TEMP）。
fn persistBashFullOutput(
    allocator: Allocator,
    io: Io,
    tmp_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
    data: []const u8,
) error{OutOfMemory}!?[]u8 {
    if (tmp_dir == null and bashTempDir(environ_map) == null) return null;
    var name_buf: [80]u8 = undefined;
    const now_ms = Io.Timestamp.now(io, .awake).toMilliseconds();
    bash_temp_seq +%= 1;
    const name = std.fmt.bufPrint(&name_buf, "skynet-bash-{d}-{d}.txt", .{ now_ms, bash_temp_seq }) catch return null;
    return writeToolTempFile(allocator, io, tmp_dir, environ_map, name, data);
}

/// 删除过期的工具临时文件（skynet-* 前缀：bash 全文 + webfetch 落盘页，按 mtime 判定）。
/// 保留 max_age_ms 内的文件——会话历史里的 stub 仍可能引用它们；
/// 更早的按"临时"语义回收（用户重读旧会话时该路径可能已失效，属预期）。
/// 返回删除数量。由 TUI 启动时调用；失败静默（清理是尽力而为）。
pub fn cleanupStaleTempFiles(
    io: Io,
    dir_abs: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
    now_ms: i64,
    max_age_ms: i64,
) usize {
    const dir = dir_abs orelse bashTempDir(environ_map) orelse return 0;
    var d = Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return 0;
    defer d.close(io);

    var removed: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch return removed) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.startsWith(u8, entry.name, "skynet-")) continue;
        const st = d.statFile(io, entry.name, .{}) catch continue;
        const mtime_ms: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, 1_000_000)); // ns -> ms
        if (now_ms - mtime_ms <= max_age_ms) continue;
        d.deleteFile(io, entry.name) catch continue;
        removed += 1;
    }
    return removed;
}

// ── 目录遍历与通配符 ──

fn shouldSkipDir(name: []const u8) bool {
    const skip = [_][]const u8{
        ".git",  "node_modules", ".zig-cache", "zig-out", "__pycache__",
        ".venv", "venv",         "target",     ".svn",    ".hg",
    };
    for (skip) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn joinPath(allocator: Allocator, a: []const u8, b: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.join(allocator, &.{ a, b });
}

fn joinRel(allocator: Allocator, prefix: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

/// 递归遍历目录（跳过常见构建/缓存目录；按名字排序保证输出稳定）
fn walk(io: Io, allocator: Allocator, dir_abs: []const u8, rel_prefix: []const u8, depth: u32, ctx: anytype) error{OutOfMemory}!void {
    if (depth > 64) return;
    var dir = Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const Named = struct { name: []u8, kind: Io.File.Kind };
    var entries = std.ArrayListUnmanaged(Named).empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }

    var it = dir.iterate();
    while (true) {
        const maybe = it.next(io) catch break;
        const entry = maybe orelse break;
        const name = try allocator.dupe(u8, entry.name);
        try entries.append(allocator, .{ .name = name, .kind = entry.kind });
    }
    std.mem.sort(Named, entries.items, {}, struct {
        fn lessThan(_: void, a: Named, b: Named) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    for (entries.items) |entry| {
        if (ctx.stop()) return;
        const rel = try joinRel(allocator, rel_prefix, entry.name);
        defer allocator.free(rel);
        switch (entry.kind) {
            .directory => {
                if (shouldSkipDir(entry.name)) continue;
                const abs = try joinPath(allocator, dir_abs, entry.name);
                defer allocator.free(abs);
                try walk(io, allocator, abs, rel, depth + 1, ctx);
            },
            .file => {
                const abs = try joinPath(allocator, dir_abs, entry.name);
                defer allocator.free(abs);
                try ctx.onFile(rel, abs);
            },
            else => {},
        }
    }
}

pub fn globMatch(pattern: []const u8, path: []const u8) bool {
    return globMatchAt(pattern, 0, path, 0);
}

fn globMatchAt(pat: []const u8, pi_start: usize, p: []const u8, si_start: usize) bool {
    var pi = pi_start;
    var si = si_start;
    while (pi < pat.len) {
        const c = pat[pi];
        if (c == '*') {
            const double = pi + 1 < pat.len and pat[pi + 1] == '*';
            if (double) {
                var next_pi = pi + 2;
                if (next_pi < pat.len and pat[next_pi] == '/') {
                    next_pi += 1;
                    var i = si;
                    while (true) {
                        if (globMatchAt(pat, next_pi, p, i)) return true;
                        const idx = std.mem.indexOfScalarPos(u8, p, i, '/') orelse break;
                        i = idx + 1;
                    }
                    return false;
                }
                var i = si;
                while (i <= p.len) : (i += 1) {
                    if (globMatchAt(pat, next_pi, p, i)) return true;
                }
                return false;
            }
            var i = si;
            while (true) {
                if (globMatchAt(pat, pi + 1, p, i)) return true;
                if (i >= p.len or p[i] == '/') return false;
                i += 1;
            }
        }
        if (si >= p.len) return false;
        switch (c) {
            '?' => {
                if (p[si] == '/') return false;
            },
            '[' => {
                const close = std.mem.indexOfScalarPos(u8, pat, pi + 1, ']') orelse return false;
                if (!classMatch(pat[pi + 1 .. close], p[si])) return false;
                pi = close;
            },
            else => {
                if (c != p[si]) return false;
            },
        }
        pi += 1;
        si += 1;
    }
    return si == p.len;
}

fn classMatch(class: []const u8, c: u8) bool {
    var i: usize = 0;
    var negate = false;
    if (i < class.len and class[i] == '^') {
        negate = true;
        i += 1;
    }
    var hit = false;
    while (i < class.len) {
        if (i + 2 < class.len and class[i + 1] == '-') {
            if (c >= class[i] and c <= class[i + 2]) hit = true;
            i += 3;
        } else {
            if (c == class[i]) hit = true;
            i += 1;
        }
    }
    return hit != negate;
}

/// 文件名是否匹配 glob（无 '/' 时匹配 basename，有 '/' 时匹配完整相对路径）
fn patternMatchesPath(pattern: []const u8, rel: []const u8) bool {
    if (std.mem.indexOfScalar(u8, pattern, '/') == null) {
        return globMatch(pattern, std.fs.path.basename(rel));
    }
    return globMatch(pattern, rel);
}

fn isBinary(data: []const u8) bool {
    const n = @min(data.len, 4096);
    for (data[0..n]) |c| {
        if (c == 0) return true;
    }
    return false;
}

// ── grep ──

const GrepArgs = struct {
    pattern: []const u8 = "",
    path: []const u8 = "",
    glob: []const u8 = "",
    /// 每条命中前后各看几行（before/after 非零时优先）
    before: i64 = 0,
    after: i64 = 0,
    /// 对称简写（兼容旧写法：before=after=context）
    context: i64 = 0,
    limit: i64 = 0,
    ignore_case: bool = false,
    literal: bool = false,
};

const LineRef = struct { start: usize, end: usize };

fn splitLines(allocator: Allocator, data: []const u8) error{OutOfMemory}![]LineRef {
    var list = std.ArrayListUnmanaged(LineRef).empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    // 仅按实际存在的行切分：以 '\n' 结尾的数据不会多出一个空的“幽灵行”，
    // 与 countLines 的行数保持一致（否则 grep 的上下文会多输出一行）。
    while (i < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, i, '\n');
        const end = nl orelse data.len;
        try list.append(allocator, .{ .start = i, .end = end });
        if (nl == null) break;
        i = end + 1;
    }
    return list.toOwnedSlice(allocator);
}

/// 截断到最多 max 个字符（按码点计；宽字符算 1 个字符）
fn truncateLine(text: []const u8, max: usize) []const u8 {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + n > text.len) break;
        width += 1;
        i += n;
        if (width >= max) return text[0..i];
    }
    return text;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                matched = false;
                break;
            }
        }
        if (matched) return i;
    }
    return null;
}

const GrepCtx = struct {
    allocator: Allocator,
    io: Io,
    glob_filter: []const u8,
    re: ?regex.Regex,
    literal: []const u8,
    ignore_case: bool,
    /// 每条命中前/后各显示多少行（非对称，仿 Select-String -Context / rg -A -B）
    before: usize,
    after: usize,
    limit: usize,
    file_label: []const u8,
    single_file: bool,
    out: *std.ArrayListUnmanaged(u8),
    matches: usize = 0,
    truncated: bool = false,
    /// 已达到 limit 且探测到还有更多匹配（用于提示准确性）
    more: bool = false,
    /// 当前输出所属文件（按文件分组：切换文件时打印 `path:` 标题行 + 空行分隔）。
    /// 拥有所有权（复制自 walk 的临时 rel——它每次迭代都会释放）
    last_file: []u8 = &.{},
    /// 已输出的匹配行数（用于顶部 "Found N matches" 统计）
    matched_lines: usize = 0,

    fn stop(self: *@This()) bool {
        return self.truncated or self.more;
    }

    /// 该行是否匹配。正则用 matchesAny 而非 find，以支持锚点等零宽匹配（如 ^ $）。
    fn lineMatches(self: *@This(), text: []const u8) bool {
        if (self.re) |*re| return re.matchesAny(text);
        if (self.ignore_case) return indexOfIgnoreCase(text, self.literal) != null;
        return std.mem.indexOf(u8, text, self.literal) != null;
    }

    fn onFile(self: *@This(), rel: []const u8, abs: []const u8) error{OutOfMemory}!void {
        if (self.stop()) return;
        if (self.glob_filter.len > 0 and !patternMatchesPath(self.glob_filter, rel)) return;

        const data = readFile(self.io, self.allocator, abs, max_grep_file_bytes) catch return;
        defer self.allocator.free(data);
        if (isBinary(data)) return;

        const lines = try splitLines(self.allocator, data);
        defer self.allocator.free(lines);

        // 第一遍：收集匹配的行下标（受剩余配额约束）。多出一条即说明还有更多匹配。
        const budget = self.limit -| self.matches;
        var match_lines = std.ArrayListUnmanaged(usize).empty;
        defer match_lines.deinit(self.allocator);
        for (lines, 0..) |line, li| {
            if (self.stop()) return;
            const text = std.mem.trimEnd(u8, data[line.start..line.end], "\r");
            if (!self.lineMatches(text)) continue;
            if (match_lines.items.len >= budget) {
                self.more = true;
                break;
            }
            try match_lines.append(self.allocator, li);
        }
        if (match_lines.items.len == 0) return;

        // 第二遍：合并各匹配点的上下文区间，保证每一行只输出一次；区间覆盖到的
        // 匹配行统一以 ':' 标记，避免同一行既当上下文又当匹配而重复输出。
        const label = if (self.single_file) self.file_label else rel;
        var next_print: usize = 0;
        var mi: usize = 0;
        for (match_lines.items) |li| {
            const ctx_start = li -| self.before;
            // 饱和加法：before/after 可以很大（甚至 i64 上限），不能溢出
            const ctx_end = @min(lines.len, li +| self.after +| 1);
            var j = @max(ctx_start, next_print);
            while (j < ctx_end) : (j += 1) {
                const is_match = mi < match_lines.items.len and match_lines.items[mi] == j;
                if (is_match) {
                    mi += 1;
                    self.matches += 1;
                }
                const text = std.mem.trimEnd(u8, data[lines[j].start..lines[j].end], "\r");
                try self.emit(label, j + 1, text, is_match);
                if (self.out.items.len >= cap_bytes) {
                    self.truncated = true;
                    return;
                }
            }
            next_print = @max(next_print, ctx_end);
        }
    }

    fn emit(self: *@This(), label: []const u8, line_no: usize, text: []const u8, is_match: bool) error{OutOfMemory}!void {
        // 按文件分组（opencode 风格）：文件切换时输出标题行，文件之间空行分隔。
        // 注意 label 来自 walk 的临时切片，需复制后持有（last_file 拥有所有权）。
        if (!std.mem.eql(u8, self.last_file, label)) {
            if (self.last_file.len > 0) try self.out.append(self.allocator, '\n');
            const head = try std.fmt.allocPrint(self.allocator, "{s}:\n", .{label});
            defer self.allocator.free(head);
            try self.out.appendSlice(self.allocator, head);
            if (self.last_file.len > 0) self.allocator.free(self.last_file);
            self.last_file = try self.allocator.dupe(u8, label);
        }
        if (is_match) self.matched_lines += 1;

        const shown = truncateLine(text, max_line_len);
        // 匹配行 `  Line N: text`；上下文行 `  Line N- text`（grep 惯例用 - 区分）
        const sep: u8 = if (is_match) ':' else '-';
        // 截断时附提示（阈值动态显示；不写 limit——读几行由调用方判断）
        const line = if (shown.len < text.len)
            try std.fmt.allocPrint(self.allocator, "  Line {d}{c} {s}… [truncated at {d} chars; use read to see it in full]\n", .{ line_no, sep, shown, max_line_len })
        else
            try std.fmt.allocPrint(self.allocator, "  Line {d}{c} {s}\n", .{ line_no, sep, shown });
        defer self.allocator.free(line);
        try self.out.appendSlice(self.allocator, line);
    }
};

fn toolGrep(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(GrepArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for grep", .{});
    if (args.pattern.len == 0) return fail(allocator, "Missing required parameter: pattern", .{});

    const search_path = if (args.path.len > 0) args.path else ".";
    const abs = try resolvePath(allocator, cwd, search_path);
    defer allocator.free(abs);

    var re: ?regex.Regex = null;
    if (!args.literal) {
        re = regex.Regex.compile(allocator, args.pattern, .{ .ignore_case = args.ignore_case }) catch {
            return fail(allocator, "Invalid regular expression: {s}", .{args.pattern});
        };
    }
    defer if (re) |*r| r.deinit();

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);

    const single_file = !isDir(io, abs);
    if (single_file) {
        if (!fileExists(io, abs)) {
            out.deinit(allocator);
            return fail(allocator, "Path not found: {s}", .{search_path});
        }
    }

    // 对称简写：context=N 等价 before=after=N（before/after 任一非零时 context 被忽略）
    var ctx_before = args.before;
    var ctx_after = args.after;
    if (ctx_before <= 0 and ctx_after <= 0 and args.context > 0) {
        ctx_before = args.context;
        ctx_after = args.context;
    }

    var ctx = GrepCtx{
        .allocator = allocator,
        .io = io,
        .glob_filter = args.glob,
        .re = re,
        .literal = args.pattern,
        .ignore_case = args.ignore_case,
        .before = if (ctx_before > 0) @intCast(ctx_before) else 0,
        .after = if (ctx_after > 0) @intCast(ctx_after) else 0,
        .limit = if (args.limit > 0) @intCast(args.limit) else 100,
        .file_label = if (single_file) search_path else "",
        .single_file = single_file,
        .out = &out,
    };

    if (single_file) {
        try ctx.onFile(search_path, abs);
    } else {
        try walk(io, allocator, abs, "", 0, &ctx);
    }
    defer if (ctx.last_file.len > 0) allocator.free(ctx.last_file);

    if (out.items.len == 0) {
        out.deinit(allocator);
        return ok(allocator, "No matches found", .{});
    }

    // 顶部统计（opencode 风格）：`Found N matches`，后接空行
    {
        const header = try std.fmt.allocPrint(allocator, "Found {d} match{s}\n\n", .{
            ctx.matched_lines,
            if (ctx.matched_lines == 1) "" else "es",
        });
        defer allocator.free(header);
        try out.insertSlice(allocator, 0, header);
    }

    if (ctx.truncated) {
        const notice = try std.fmt.allocPrint(allocator, "\n[Output truncated at 50.0KB. Refine the pattern or search a narrower path to see the rest.]", .{});
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    } else if (ctx.more) {
        const limit = ctx.limit;
        const notice = try std.fmt.allocPrint(allocator, "\n[{d} matches limit reached. Use limit={d} for more, or refine the pattern.]", .{ limit, limit * 2 });
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    }
    return .{ .content = try out.toOwnedSlice(allocator), .is_error = false };
}

// ── find ──

const FindArgs = struct {
    pattern: []const u8 = "",
    path: []const u8 = "",
    limit: i64 = 0,
};

const FindCtx = struct {
    allocator: Allocator,
    pattern: []const u8,
    limit: usize,
    out: *std.ArrayListUnmanaged([]u8),
    count: usize = 0,

    fn stop(self: *@This()) bool {
        return self.count >= self.limit;
    }

    fn onFile(self: *@This(), rel: []const u8, abs: []const u8) error{OutOfMemory}!void {
        _ = abs;
        if (!patternMatchesPath(self.pattern, rel)) return;
        const copy = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(copy);
        try self.out.append(self.allocator, copy);
        self.count += 1;
    }
};

fn toolFind(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(FindArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for find", .{});
    if (args.pattern.len == 0) return fail(allocator, "Missing required parameter: pattern", .{});

    const search_path = if (args.path.len > 0) args.path else ".";
    const abs = try resolvePath(allocator, cwd, search_path);
    defer allocator.free(abs);
    if (!isDir(io, abs)) {
        return fail(allocator, "Path is not a directory: {s}", .{search_path});
    }

    const limit: usize = if (args.limit > 0) @intCast(args.limit) else 1000;
    var hits = std.ArrayListUnmanaged([]u8).empty;
    defer {
        for (hits.items) |h| allocator.free(h);
        hits.deinit(allocator);
    }

    // 多收集 1 条用于准确判断"是否还有更多结果"
    var ctx = FindCtx{ .allocator = allocator, .pattern = args.pattern, .limit = limit + 1, .out = &hits };
    try walk(io, allocator, abs, "", 0, &ctx);

    if (hits.items.len == 0) {
        return ok(allocator, "No files found matching pattern", .{});
    }

    const has_more = hits.items.len > limit;
    const shown = @min(hits.items.len, limit);

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var written: usize = 0;
    var byte_capped = false;
    for (hits.items[0..shown]) |h| {
        if (out.items.len + h.len + 1 > cap_bytes) {
            byte_capped = true;
            break;
        }
        try out.appendSlice(allocator, h);
        try out.append(allocator, '\n');
        written += 1;
    }
    if (byte_capped) {
        const notice = try std.fmt.allocPrint(allocator, "\n[Output truncated at 50.0KB: showing {d} of {d} results. Refine the pattern or search a narrower path.]", .{ written, hits.items.len });
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    } else if (has_more) {
        const notice = try std.fmt.allocPrint(allocator, "\n[{d} results limit reached. Use limit={d} for more, or refine the pattern.]", .{ limit, limit * 2 });
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    }
    return .{ .content = try out.toOwnedSlice(allocator), .is_error = false };
}

// ── ls ──

const LsArgs = struct {
    path: []const u8 = "",
    limit: i64 = 0,
    /// 递归深度：0 = 只列当前层（默认，保持原行为）；N > 0 = 递归 N 层。
    depth: i64 = 0,
};

/// ls 递归：自包含的深度受限遍历（不依赖 walk，输出"相对路径（目录带 /）"）。
/// 复用 shouldSkipDir 跳过 .git 等目录。
fn lsRecurse(
    io: Io,
    allocator: Allocator,
    dir_abs: []const u8,
    rel_prefix: []const u8,
    remaining: u32,
    out: *std.ArrayListUnmanaged([]u8),
) error{OutOfMemory}!void {
    if (remaining == 0) return;
    var dir = Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const Named = struct { name: []u8, is_dir: bool };
    var entries = std.ArrayListUnmanaged(Named).empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }
    var it = dir.iterate();
    while (true) {
        const maybe = it.next(io) catch break;
        const entry = maybe orelse break;
        if (shouldSkipDir(entry.name)) continue;
        const name = try allocator.dupe(u8, entry.name);
        try entries.append(allocator, .{ .name = name, .is_dir = entry.kind == .directory });
    }
    std.mem.sort(Named, entries.items, {}, struct {
        fn lessThan(_: void, a: Named, b: Named) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lessThan);

    for (entries.items) |e| {
        const rel = if (rel_prefix.len > 0)
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, e.name })
        else
            try allocator.dupe(u8, e.name);
        if (e.is_dir) {
            defer allocator.free(rel);
            const line = try std.fmt.allocPrint(allocator, "{s}/", .{rel});
            errdefer allocator.free(line);
            try out.append(allocator, line);
            const child_abs = try joinPath(allocator, dir_abs, e.name);
            defer allocator.free(child_abs);
            try lsRecurse(io, allocator, child_abs, rel, remaining - 1, out);
        } else {
            errdefer allocator.free(rel);
            try out.append(allocator, rel);
        }
    }
}

fn toolLs(allocator: Allocator, io: Io, cwd: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
    var args_arena = std.heap.ArenaAllocator.init(allocator);
    defer args_arena.deinit();
    const args = parseArgs(LsArgs, args_arena.allocator(), args_json) orelse
        return fail(allocator, "Invalid arguments JSON for ls", .{});

    const list_path = if (args.path.len > 0) args.path else ".";
    const abs = try resolvePath(allocator, cwd, list_path);
    defer allocator.free(abs);

    if (!isDir(io, abs)) {
        if (fileExists(io, abs)) {
            return fail(allocator, "Not a directory: {s}", .{list_path});
        } else {
            return fail(allocator, "Path not found: {s}", .{list_path});
        }
    }

    // depth > 0：递归列出（相对路径，目录带 '/' 后缀）
    if (args.depth > 0) {
        const depth: u32 = @intCast(@min(args.depth, 32));
        var paths = std.ArrayListUnmanaged([]u8).empty;
        defer {
            for (paths.items) |p| allocator.free(p);
            paths.deinit(allocator);
        }
        try lsRecurse(io, allocator, abs, "", depth, &paths);
        if (paths.items.len == 0) return ok(allocator, "(empty directory)", .{});

        const limit: usize = if (args.limit > 0) @intCast(args.limit) else 500;
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(allocator);
        var shown: usize = 0;
        var byte_capped = false;
        for (paths.items) |p| {
            if (shown >= limit) break;
            if (out.items.len + p.len + 1 > cap_bytes) {
                byte_capped = true;
                break;
            }
            try out.appendSlice(allocator, p);
            try out.append(allocator, '\n');
            shown += 1;
        }
        if (byte_capped or paths.items.len > limit) {
            const notice = try std.fmt.allocPrint(allocator, "\n[Showing {d} of {d} entries. Use a narrower path or increase limit.]", .{ shown, paths.items.len });
            defer allocator.free(notice);
            try out.appendSlice(allocator, notice);
        }
        return .{ .content = try out.toOwnedSlice(allocator), .is_error = false };
    }

    var dir = Dir.openDirAbsolute(io, abs, .{ .iterate = true }) catch {
        return fail(allocator, "Cannot read directory: {s}", .{list_path});
    };
    defer dir.close(io);

    const Named = struct { name: []u8, is_dir: bool };
    var entries = std.ArrayListUnmanaged(Named).empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }

    var it = dir.iterate();
    while (true) {
        const maybe = it.next(io) catch break;
        const entry = maybe orelse break;
        const name = try allocator.dupe(u8, entry.name);
        try entries.append(allocator, .{ .name = name, .is_dir = entry.kind == .directory });
    }

    std.mem.sort(Named, entries.items, {}, struct {
        fn lessThan(_: void, a: Named, b: Named) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lessThan);

    if (entries.items.len == 0) {
        return ok(allocator, "(empty directory)", .{});
    }

    const limit: usize = if (args.limit > 0) @intCast(args.limit) else 500;
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(allocator);
    var shown: usize = 0;
    var byte_capped = false;
    for (entries.items) |e| {
        if (shown >= limit) break;
        const line_len = e.name.len + 1 + @as(usize, if (e.is_dir) 1 else 0);
        if (out.items.len + line_len > cap_bytes) {
            byte_capped = true;
            break;
        }
        try out.appendSlice(allocator, e.name);
        if (e.is_dir) try out.append(allocator, '/');
        try out.append(allocator, '\n');
        shown += 1;
    }
    if (byte_capped) {
        const notice = try std.fmt.allocPrint(allocator, "\n[Output truncated at 50.0KB: showing {d} of {d} entries.]", .{ shown, entries.items.len });
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    } else if (shown >= limit and entries.items.len > shown) {
        const notice = try std.fmt.allocPrint(allocator, "\n[{d} entries limit reached. Use limit={d} for more.]", .{ limit, limit * 2 });
        defer allocator.free(notice);
        try out.appendSlice(allocator, notice);
    }
    return .{ .content = try out.toOwnedSlice(allocator), .is_error = false };
}

// ── 测试 ──

const testing = std.testing;

fn testIo(threaded: *std.Io.Threaded) Io {
    threaded.* = .init(testing.allocator, .{});
    return threaded.io();
}

fn removeTree(io: Io, allocator: Allocator, abs: []const u8) void {
    var dir = Dir.openDirAbsolute(io, abs, .{ .iterate = true }) catch return;
    var it = dir.iterate();
    while (true) {
        const maybe = it.next(io) catch break;
        const entry = maybe orelse break;
        const child = std.fs.path.join(allocator, &.{ abs, entry.name }) catch return;
        defer allocator.free(child);
        switch (entry.kind) {
            .directory => removeTree(io, allocator, child),
            else => Dir.deleteFileAbsolute(io, child) catch {},
        }
    }
    dir.close(io);
    Dir.deleteDirAbsolute(io, abs) catch {};
}

test "tools: glob 匹配" {
    try testing.expect(globMatch("*.zig", "main.zig"));
    try testing.expect(!globMatch("*.zig", "main.zon"));
    try testing.expect(globMatch("**/*.zig", "src/a/b/main.zig"));
    try testing.expect(globMatch("src/**/*.zig", "src/a/b/main.zig"));
    try testing.expect(globMatch("src/**/*.zig", "src/main.zig"));
    try testing.expect(!globMatch("src/**/*.zig", "lib/main.zig"));
    try testing.expect(globMatch("a?c", "abc"));
    try testing.expect(!globMatch("a?c", "a/c"));
    try testing.expect(globMatch("[ab]x", "ax"));
    try testing.expect(globMatch("*.{zig}", "x.{zig}"));
}

test "tools: read/write/edit/ls/find/grep 基础流程" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_tools";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // write：自动建目录
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_tools/src/a.txt\",\"content\":\"hello\\nworld\\nfoo bar\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "Successfully wrote") != null);
    }

    // write：目标是已存在的目录 → 明确报错（而不是模糊的 IO 错误）
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_tools/src\",\"content\":\"x\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "directory, not a file") != null);
    }

    // read：offset/limit（附续读提示；行号前缀为绝对行号）
    {
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_tools/src/a.txt\",\"offset\":2,\"limit\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("2: world\n\n[Showing lines 2-2 of 3. Use offset=3 to continue.]", r.content);
    }

    // read：文件不存在 / 目录
    {
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_tools/nope.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "File not found") != null);
    }

    // edit：精确替换
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_tools/src/a.txt\",\"edits\":[{\"old_text\":\"world\",\"new_text\":\"Zig\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        const rd = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_tools/src/a.txt\"}");
        defer testing.allocator.free(rd.content);
        try testing.expect(std.mem.indexOf(u8, rd.content, "Zig") != null);
    }

    // edit：不唯一（edits[] 形式）
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_tools/src/a.txt\",\"edits\":[{\"old_text\":\"o\",\"new_text\":\"0\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "occurrences") != null);
    }

    // edit：单条成功（edits[] 一个元素）
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_tools/src/a.txt\",\"edits\":[{\"old_text\":\"foo bar\",\"new_text\":\"foo BAR\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "1 edit in") != null);
    }

    // edit：找不到
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_tools/src/a.txt\",\"edits\":[{\"old_text\":\"不存在的内容\",\"new_text\":\"x\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "could not find") != null);
    }

    // ls：目录后缀与排序
    {
        const r = try execute(testing.allocator, io, cwd, "ls", "{\"path\":\"skynet_test_tools\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("src/\n", r.content);
    }

    // find：glob
    {
        const r = try execute(testing.allocator, io, cwd, "find", "{\"pattern\":\"*.txt\",\"path\":\"skynet_test_tools\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("src/a.txt\n", r.content);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "find", "{\"pattern\":\"**/*.zig\",\"path\":\"skynet_test_tools\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "No files found") != null);
    }

    // 为 grep 的忽略大小写测试准备独立文件
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_tools/src/b.txt\",\"content\":\"Hello World\\nsecond line\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // find：结果数恰好等于 limit 时不应误报"limit reached"
    {
        const r = try execute(testing.allocator, io, cwd, "find", "{\"pattern\":\"*.txt\",\"path\":\"skynet_test_tools\",\"limit\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("src/a.txt\nsrc/b.txt\n", r.content);
    }
    // find：超过 limit 时正常提示并截断
    {
        const r = try execute(testing.allocator, io, cwd, "find", "{\"pattern\":\"*.txt\",\"path\":\"skynet_test_tools\",\"limit\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "limit reached") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "src/b.txt") == null);
    }

    // grep：正则与字面量
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"w[0-9]rld|Zig\",\"path\":\"skynet_test_tools\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "src/a.txt:") != null);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"hello\",\"path\":\"skynet_test_tools/src/b.txt\",\"literal\":true,\"ignore_case\":true}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Hello World") != null);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"hello\",\"path\":\"skynet_test_tools/src/b.txt\",\"literal\":true}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("No matches found", r.content);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"zzz_no_match\",\"path\":\"skynet_test_tools\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("No matches found", r.content);
    }

    // grep：context 行
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"Zig\",\"path\":\"skynet_test_tools\",\"context\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "  Line 1- hello") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "  Line 2: Zig") != null);
    }

    // grep：结果数恰好等于 limit 时不应误报
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"Hello\",\"path\":\"skynet_test_tools/src/b.txt\",\"limit\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Hello World") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "limit reached") == null);
    }
    // grep：超过 limit 时提示并截断
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"e\",\"path\":\"skynet_test_tools/src/b.txt\",\"literal\":true,\"limit\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "limit reached") != null);
    }
}

test "tools: edit 生成行号 diff 展示" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_diff";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_diff/a.txt\",\"content\":\"l1\\nl2\\nl3\\nl4\\nl5\\nl6\\nl7\\nl8\\nl9\\nl10\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        // 把 l5 换成两行（L5 / L5b）：删除 1 行、新增 2 行
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_diff/a.txt\",\"edits\":[{\"old_text\":\"l5\",\"new_text\":\"L5\\nL5b\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);

        const expected =
            "     …\n" ++
            "    2   l2\n" ++
            "    3   l3\n" ++
            "    4   l4\n" ++
            "    5 - l5\n" ++
            "    5 + L5\n" ++
            "    6 + L5b\n" ++
            "    7   l6\n" ++
            "    8   l7\n" ++
            "    9   l8\n" ++
            "     …";
        try testing.expectEqualStrings(expected, r.display.?);
    }
}

test "tools: edit 诊断——长行差异在 60 字符之后也应可见（差异居中窗口）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_edit_longdiff";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 造一条 130 字符的行：差异在第 ~90 字符处（远超旧实现的 60 字符截断点）
    //   文件：...@as(i32, @floatFromInt(...))   ← 内层是 floatFromInt
    //   old ：...@as(i32, @intFromFloat(...))   ← 内层是 intFromFloat（真实踩过的坑）
    {
        const real_line = "const x = foo(1234567890123456789012345678901234567890123456789012345678901234567890, @as(i32, @floatFromInt(v)), 42);";
        const content = try std.fmt.allocPrint(testing.allocator, "{s}\\n", .{real_line});
        defer testing.allocator.free(content);
        const payload = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}/a.txt\",\"content\":\"{s}\"}}", .{ root_name, content });
        defer testing.allocator.free(payload);
        const w = try execute(testing.allocator, io, cwd, "write", payload);
        defer testing.allocator.free(w.content);
        defer if (w.display) |d| testing.allocator.free(d);
        try testing.expect(!w.is_error);
    }

    // old_text 同长度但内层不同（差异在 ~90 字符处）
    const old_text = "const x = foo(1234567890123456789012345678901234567890123456789012345678901234567890, @as(i32, @intFromFloat(v)), 42);";
    const payload2 = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}/a.txt\",\"edits\":[{{\"old_text\":\"{s}\",\"new_text\":\"y\"}}]}}", .{ root_name, old_text });
    defer testing.allocator.free(payload2);
    const r = try execute(testing.allocator, io, cwd, "edit", payload2);
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);
    try testing.expect(r.is_error);

    // 关键断言：诊断里应能看到差异（intFromFloat vs floatFromInt）
    try testing.expect(std.mem.indexOf(u8, r.content, "intFromFloat") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "floatFromInt") != null);
    // 且有差异位置标注
    try testing.expect(std.mem.indexOf(u8, r.content, "(char ") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "file line 1 differs") != null);
}

test "tools: edit 宽松匹配（放宽链）与失败诊断" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_edit_diag";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/a.txt\",\"content\":\"alpha\\nbeta   \\ngamma\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // ── 放宽链：这些以前全部失败，现在应自动匹配成功并带短标记 ──

    {
        // 行尾空白差异（级别 1 trailing-whitespace）：文件 "beta   "，old "beta"
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/a.txt\",\"edits\":[{\"old_text\":\"beta\\ngamma\",\"new_text\":\"B\\nG\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "trailing-whitespace") != null);
    }
    {
        // 行首缩进差异（级别 4 indentation-flexible）：独立文件，文件行 "gamma"，old 行 "  gamma"
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/e.txt\",\"content\":\"alpha\\ngamma\\n\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
            try testing.expect(!w.is_error);
        }
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/e.txt\",\"edits\":[{\"old_text\":\"  gamma\",\"new_text\":\"GAMMA\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "indentation-flexible") != null);
    }
    {
        // 转义层数差异（级别 3 escape-normalized）：文件 2 个反斜杠，old 写 1 个
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/b.txt\",\"content\":\"row1\\\\\\\\row2\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
            try testing.expect(!w.is_error);
        }
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/b.txt\",\"edits\":[{\"old_text\":\"row1\\\\row2\",\"new_text\":\"row1\\\\ROW2\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "escape-normalized") != null);
    }
    {
        // 内部多空格（级别 2 whitespace-insensitive）：文件 "a  b"，old "a b"
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/c.txt\",\"content\":\"x  y\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
        }
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/c.txt\",\"edits\":[{\"old_text\":\"x y\",\"new_text\":\"X Y\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "whitespace-insensitive") != null);
    }

    {
        // 同一调用里两条编辑都走同一放宽级别 → 标记合并为 "namex2"（不重复占 token）
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/g.txt\",\"content\":\"p  q\\nr  s\\n\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
            try testing.expect(!w.is_error);
        }
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/g.txt\",\"edits\":[{\"old_text\":\"p q\",\"new_text\":\"P Q\"},{\"old_text\":\"r s\",\"new_text\":\"R S\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "whitespace-insensitivex2") != null);
    }

    // ── lineAnchored 纯函数单测（放宽匹配的行对齐保护） ──
    {
        const d1 = "    keep   indented();\n";
        // 命中 "indented();"（起点前有 "keep   " 非空白）→ 拒绝
        const s0 = std.mem.indexOf(u8, d1, "indented();").?;
        try testing.expect(!lineAnchored(d1, s0, s0 + "indented();".len));
        // 命中整行（两侧到边界只有空白）→ 通过
        try testing.expect(lineAnchored(d1, 0, d1.len - 1));
        // 命中行首缩进后的内容（起点前只有空白）→ 通过（"child();" 是 8 字符：8..16）
        try testing.expect(lineAnchored("        child();\n", 8, 16));
        // 行尾残留非空白 → 拒绝
        try testing.expect(!lineAnchored("abc TABLE x (", 0, 3));
        // 行中间到行尾（终点后无内容）→ 起点前非空白 → 拒绝
        try testing.expect(!lineAnchored("keep   indented();", 7, 18));
    }

    // ── 边界保护：标识符被切开 → 拒绝（不静默改坏） ──
    {
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/d.txt\",\"content\":\"value INTEGER\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
        }
        // old "value INT"（子串命中，尾部残留 "EGER" 会与新文本粘连）
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/d.txt\",\"edits\":[{\"old_text\":\"value INT\",\"new_text\":\"value BIG\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "splits an identifier") != null);
    }

    // ── 真失败：所有级别都不适用时，仍给逐行诊断 ──
    {
        // 首行存在（alpha）但后续行差异大且无法靠放宽链对齐 → 诊断（独立文件）
        {
            const w = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_diag/f.txt\",\"content\":\"alpha\\nbeta\\ngamma\\n\"}");
            defer testing.allocator.free(w.content);
            defer if (w.display) |d| testing.allocator.free(d);
        }
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/f.txt\",\"edits\":[{\"old_text\":\"alpha\\nZZZ_NOT_THERE\\nQQQ\",\"new_text\":\"x\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "differs") != null);
    }
    {
        // 完全无关：无 Hint，不崩
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_diag/f.txt\",\"edits\":[{\"old_text\":\"ZZZ_NOT_IN_FILE_AT_ALL\",\"new_text\":\"x\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "Hint:") == null);
    }
}

test "tools: edit edits[]——成功 / 重叠 / 不唯一 / 不匹配（全有或全无）/ 容错解析" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_edit_multi";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    const write = struct {
        fn call(a: std.mem.Allocator, io_: Io, cwd_: []const u8, body: []const u8) !void {
            const r = try execute(a, io_, cwd_, "write", body);
            defer a.free(r.content);
            defer if (r.display) |d| a.free(d);
            try testing.expect(!r.is_error);
        }
    }.call;

    const read = struct {
        fn call(a: std.mem.Allocator, io_: Io, cwd_: []const u8) ![]u8 {
            const r = try execute(a, io_, cwd_, "read", "{\"path\":\"skynet_test_edit_multi/f.txt\"}");
            defer if (r.display) |d| a.free(d);
            defer a.free(r.content);
            return a.dupe(u8, r.content);
        }
    }.call;

    // 成功：两处不相交替换，一次调用完成
    {
        try write(testing.allocator, io, cwd, "{\"path\":\"skynet_test_edit_multi/f.txt\",\"content\":\"alpha\\nbeta\\ngamma\\ndelta\\n\"}");
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_multi/f.txt\",\"edits\":[{\"old_text\":\"alpha\",\"new_text\":\"ALPHA\"},{\"old_text\":\"gamma\",\"new_text\":\"GAMMA\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "2 edits in") != null);
        const content = try read(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "ALPHA") != null);
        try testing.expect(std.mem.indexOf(u8, content, "GAMMA") != null);
        try testing.expect(std.mem.indexOf(u8, content, "beta") != null); // 未动的保留
    }

    // 重叠：报错并指出是哪两条（不写文件）
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_multi/f.txt\",\"edits\":[{\"old_text\":\"ALPHA\\nbeta\",\"new_text\":\"X\"},{\"old_text\":\"beta\\nGAMMA\",\"new_text\":\"Y\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "overlap") != null);
        const content = try read(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "ALPHA") != null); // 未被改动
    }

    // 不唯一：报错并给出出现次数
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_multi/f.txt\",\"edits\":[{\"old_text\":\"a\",\"new_text\":\"A\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "edits[0]") != null);
    }

    // 不匹配：报错（全有或全无——第一处成功、第二处失败 → 不写文件）
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_multi/f.txt\",\"edits\":[{\"old_text\":\"delta\",\"new_text\":\"DELTA\"},{\"old_text\":\"NOT_PRESENT\",\"new_text\":\"X\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "edits[1]") != null);
        const content = try read(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "DELTA") == null); // 第一处也未应用
    }

    // 容错：edits 传成单个对象（而非数组）也能解析
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_multi/f.txt\",\"edits\":{\"old_text\":\"delta\",\"new_text\":\"DELTA\"}}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        const content = try read(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "DELTA") != null);
    }
}

test "tools: edit replace_all——全量替换、数量回报、不唯一提示、与精确定位混用" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_edit_replace_all";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    const file_json = "skynet_test_edit_replace_all/f.txt";

    const readBack = struct {
        fn call(a: std.mem.Allocator, io_: Io, cwd_: []const u8) ![]u8 {
            const r = try execute(a, io_, cwd_, "read", "{\"path\":\"skynet_test_edit_replace_all/f.txt\"}");
            defer if (r.display) |d| a.free(d);
            defer a.free(r.content);
            return a.dupe(u8, r.content);
        }
    }.call;

    // 准备：4 处 foo（均为独立词，不会触发“切开标识符”拒绝）
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_replace_all/f.txt\",\"content\":\"foo = 1;\\ncall(foo);\\nbar(foo, foo);\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // replace_all：4 处全换，成功消息报数量
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_replace_all/f.txt\",\"edits\":[{\"old_text\":\"foo\",\"new_text\":\"quux\",\"replace_all\":true}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "4 occurrences") != null);
        const content = try readBack(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "quux = 1;") != null);
        try testing.expect(std.mem.indexOf(u8, content, "call(quux);") != null);
        try testing.expect(std.mem.indexOf(u8, content, "bar(quux, quux);") != null);
        try testing.expect(std.mem.indexOf(u8, content, "foo") == null);
    }

    // 未开 replace_all 的多处命中：报错并提示 replace_all=true
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_replace_all/f.txt\",\"edits\":[{\"old_text\":\"quux\",\"new_text\":\"foo\"}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "4 occurrences") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "replace_all=true") != null);
    }

    // 混用：一条精确定位 + 一条 replace_all
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_replace_all/f.txt\",\"edits\":[{\"old_text\":\"bar(\",\"new_text\":\"baz(\"},{\"old_text\":\"quux\",\"new_text\":\"x\",\"replace_all\":true}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "2 edits in") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "edits[1] -> 4 occurrences") != null);
        const content = try readBack(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "baz(x, x);") != null);
    }
    _ = file_json;
}

test "tools: edit replace_all——嵌入更长标识符的匹配被跳过并报告" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_edit_replace_skip";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    const readBack = struct {
        fn call(a: std.mem.Allocator, io_: Io, cwd_: []const u8) ![]u8 {
            const r = try execute(a, io_, cwd_, "read", "{\"path\":\"skynet_test_edit_replace_skip/f.txt\"}");
            defer if (r.display) |d| a.free(d);
            defer a.free(r.content);
            return a.dupe(u8, r.content);
        }
    }.call;

    // 混合局面：独立出现的 foo 被替换，foobar 内的 foo 跳过并报告
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_replace_skip/f.txt\",\"content\":\"foo(x)\\nfoobar = 2;\\ncall(foo);\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_replace_skip/f.txt\",\"edits\":[{\"old_text\":\"foo\",\"new_text\":\"baz\",\"replace_all\":true}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "Successfully replaced 2 occurrences") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Skipped 1 embedded occurrence") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "`foobar` line 2") != null);
        const content = try readBack(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "baz(x)") != null);
        try testing.expect(std.mem.indexOf(u8, content, "call(baz);") != null);
        try testing.expect(std.mem.indexOf(u8, content, "foobar = 2;") != null);
    }

    // 全嵌入：零个可替换 → 报错、不写文件、建议用完整标识符
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_edit_replace_skip/f.txt\",\"content\":\"foobar = 2;\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "edit", "{\"path\":\"skynet_test_edit_replace_skip/f.txt\",\"edits\":[{\"old_text\":\"foo\",\"new_text\":\"baz\",\"replace_all\":true}]}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "sits inside a longer identifier") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Nothing was changed") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Use the full identifier (e.g. `foobar`)") != null);
        const content = try readBack(testing.allocator, io, cwd);
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "foobar = 2;") != null);
    }
}

test "tools: read ranges——多窗口合并、绝对行号、越界提示" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_read_ranges";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_read_ranges/f.txt\",\"content\":\"l1\\nl2\\nl3\\nl4\\nl5\\nl6\\nl7\\nl8\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    const readCall = struct {
        fn call(a: std.mem.Allocator, io_: Io, cwd_: []const u8, args: []const u8) ![]u8 {
            const r = try execute(a, io_, cwd_, "read", args);
            defer if (r.display) |d| a.free(d);
            defer a.free(r.content);
            return a.dupe(u8, r.content);
        }
    }.call;

    // 两个窗口：绝对行号正确、窗口之间空行分隔、窗口外内容不出现
    {
        const content = try readCall(testing.allocator, io, cwd, "{\"path\":\"skynet_test_read_ranges/f.txt\",\"ranges\":[{\"offset\":2,\"limit\":2},{\"offset\":7,\"limit\":2}]}");
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "2: l2") != null);
        try testing.expect(std.mem.indexOf(u8, content, "3: l3") != null);
        try testing.expect(std.mem.indexOf(u8, content, "7: l7") != null);
        try testing.expect(std.mem.indexOf(u8, content, "8: l8") != null);
        try testing.expect(std.mem.indexOf(u8, content, "4: l4") == null);
        // 窗口 1（offset=2, limit=2）被 limit 截断 → 附续读提示；窗口 2 未必有（offset=7, limit=2 刚好到末尾）
        try testing.expect(std.mem.indexOf(u8, content, "[Showing lines 2-3 of 8. Use offset=4 to continue.]") != null);
    }

    // ranges 存在时 offset/limit 被忽略
    {
        const content = try readCall(testing.allocator, io, cwd, "{\"path\":\"skynet_test_read_ranges/f.txt\",\"offset\":5,\"limit\":1,\"ranges\":[{\"offset\":2,\"limit\":1}]}");
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "2: l2") != null);
        try testing.expect(std.mem.indexOf(u8, content, "5: l5") == null);
    }

    // 越界窗口：给出提示而不是报错
    {
        const content = try readCall(testing.allocator, io, cwd, "{\"path\":\"skynet_test_read_ranges/f.txt\",\"ranges\":[{\"offset\":99,\"limit\":1}]}");
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "beyond end of file") != null);
    }

    // 容错：ranges 传成单个对象（而非数组）也能解析（与 edit 的 edits 对称）
    {
        const content = try readCall(testing.allocator, io, cwd, "{\"path\":\"skynet_test_read_ranges/f.txt\",\"ranges\":{\"offset\":3,\"limit\":2}}");
        defer testing.allocator.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "3: l3") != null);
        try testing.expect(std.mem.indexOf(u8, content, "4: l4") != null);
        try testing.expect(std.mem.indexOf(u8, content, "5: l5") == null);
    }
}

test "tools: ls 递归（depth 参数、目录后缀、跳过规则、limit 提示）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_ls_depth";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 构造：a.txt / sub/b.txt / sub/deep/c.txt / .git/ignored
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_ls_depth/a.txt\",\"content\":\"a\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_ls_depth/sub/b.txt\",\"content\":\"b\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_ls_depth/sub/deep/c.txt\",\"content\":\"c\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_ls_depth/.git/ignored\",\"content\":\"x\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    {
        // depth=1：只列一层
        const r = try execute(testing.allocator, io, cwd, "ls", "{\"path\":\"skynet_test_ls_depth\",\"depth\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "a.txt") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub/") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub/b.txt") == null); // 未下钻
        try testing.expect(std.mem.indexOf(u8, r.content, ".git") == null); // 跳过
    }
    {
        // depth=2：下钻一层（相对路径、目录带 /）
        const r = try execute(testing.allocator, io, cwd, "ls", "{\"path\":\"skynet_test_ls_depth\",\"depth\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub/b.txt") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub/deep/") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub/deep/c.txt") == null); // 第三层不下钻
    }
    {
        // depth=0（默认）：只列当前层，与原行为一致
        const r = try execute(testing.allocator, io, cwd, "ls", "{\"path\":\"skynet_test_ls_depth\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "a.txt") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "sub") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "b.txt") == null); // 不递归
    }
}

test "tools: 大改动 diff 同时显示删除与新增行" {
    // 全部 60 行都发生改变，超过 diff_max_lines(40)：必须 `-` 与 `+` 都出现，
    // 不能只显示删除行（否则看起来像把内容删掉了）。
    var old_buf: [8192]u8 = undefined;
    var new_buf: [8192]u8 = undefined;
    var old_len: usize = 0;
    var new_len: usize = 0;
    var n: usize = 0;
    while (n < 60) : (n += 1) {
        old_len += (try std.fmt.bufPrint(old_buf[old_len..], "line {d} AAAA\n", .{n + 1})).len;
        new_len += (try std.fmt.bufPrint(new_buf[new_len..], "line {d} BBBB\n", .{n + 1})).len;
    }
    const diff = try buildEditDiff(testing.allocator, old_buf[0..old_len], new_buf[0..new_len]);
    defer testing.allocator.free(diff);

    try testing.expect(std.mem.indexOf(u8, diff, " - ") != null);
    try testing.expect(std.mem.indexOf(u8, diff, " + ") != null);
    try testing.expect(std.mem.indexOf(u8, diff, "     …") != null);
}

test "tools: bash 输出去除 ANSI 转义序列" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        // PowerShell 风格颜色码
        .{ .in = "\x1b[31;1m红色\x1b[0m normal", .want = "红色 normal" },
        // CSI 带私人参数 + 清行
        .{ .in = "a\x1b[?25lb\x1b[Kc", .want = "abc" },
        // OSC 标题（BEL 终止）
        .{ .in = "\x1b]0;title\x07text", .want = "text" },
        // OSC 标题（ST 终止）
        .{ .in = "\x1b]8;;http://x\x1b\\link", .want = "link" },
        // 无转义原样返回
        .{ .in = "plain text 中文", .want = "plain text 中文" },
        // 未终止的 CSI：丢弃到结尾
        .{ .in = "tail\x1b[38;5;", .want = "tail" },
    };
    for (cases) |case| {
        const out = try stripAnsiAlloc(testing.allocator, case.in);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(case.want, out);
    }
}

test "tools: bash 超时——timeout_ms 到点即杀，返回超时提示" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"Start-Sleep -Seconds 20\",\"timeout_ms\":1000}");
    const dt = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);

    // 1 秒超时立即返回（而不是等满 20 秒）；提示带“调大 timeout_ms 重试”引导
    try testing.expect(dt < 10_000);
    try testing.expect(std.mem.indexOf(u8, r.content, "timed out") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "larger timeout_ms") != null);
}

test "tools: bash Ctrl+Q——取消标志置位即杀树，长命令立即返回" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    var cancel = std.atomic.Value(bool).init(false);
    bash_cancel_flag = &cancel;
    defer bash_cancel_flag = null;

    const Canceller = struct {
        fn run(io2: Io, flag: *std.atomic.Value(bool)) void {
            Io.sleep(io2, Io.Duration.fromMilliseconds(300), .awake) catch {};
            flag.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Canceller.run, .{ io, &cancel });

    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"Start-Sleep -Seconds 20\",\"timeout_ms\":600000}");
    const dt = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    th.join();
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);

    // 取消置位后立即返回（而不是等满 20 秒或 10 分钟超时）
    try testing.expect(dt < 10_000);
    try testing.expect(std.mem.indexOf(u8, r.content, "cancelled by the user") != null);
}

test "tools: bash 输出与错误码" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    {
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"Write-Output hi\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expectEqualStrings("hi\n", r.content);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"exit 3\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "exited with code 3") != null);
    }
    // 中文 Windows 控制台代码页不是 UTF-8：pwsh 输出必须仍是 UTF-8
    {
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"Write-Output 测试中文\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expectEqualStrings("测试中文\n", r.content);
    }
    {
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"Write-Error 错误信息\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "错误信息") != null);
    }
}

test "tools: 行截断按字符数上限（不多截一个）" {
    var long: [600]u8 = @splat('a');
    try testing.expectEqual(@as(usize, 500), truncateLine(&long, 500).len);
    try testing.expectEqual(@as(usize, 600), truncateLine(&long, 600).len);
    try testing.expectEqual(@as(usize, 5), truncateLine("short", 500).len);
    try testing.expectEqualStrings("中文", truncateLine("中文abc", 2));
}

test "tools: capTail 保留前导空行且不误报截断" {
    // 输出以空行开头时，整段内容必须原样保留、且不得出现截断提示
    const cases = [_][]const u8{
        "\nx\ny\n",
        "\n\nx\ny\n",
        "\n",
        "\n\n",
        "\n\ny",
        "x\ny\n",
    };
    for (cases) |data| {
        const cap = try capTail(testing.allocator, data, 2000, 50 * 1024);
        defer testing.allocator.free(cap.text);
        defer if (cap.notice.len > 0) testing.allocator.free(cap.notice);
        try testing.expectEqualStrings(data, cap.text);
        try testing.expectEqual(@as(usize, 0), cap.notice.len);
    }

    // 真正的尾部截断仍应正确：保留最后 N 行并给出准确的起始行号
    {
        const cap = try capTail(testing.allocator, "a\nb\nc\nd\n", 2, 50 * 1024);
        defer testing.allocator.free(cap.text);
        defer testing.allocator.free(cap.notice);
        try testing.expectEqualStrings("c\nd\n", cap.text);
        try testing.expectEqualStrings("[Showing lines 3-4 of 4.]", cap.notice);
    }

    // 单行超字节上限的退化分支：起始行号应为其所在行（最后一行），而非 total+1
    {
        var huge: [8 * 1024]u8 = @splat('x');
        huge[0] = '\n'; // 前置空行也存在，确认不会把它算成额外行
        const cap = try capTail(testing.allocator, &huge, 2000, 1024);
        defer testing.allocator.free(cap.text);
        defer testing.allocator.free(cap.notice);
        try testing.expectEqualStrings("[Showing lines 2-2 of 2.]", cap.notice);
    }
}

test "tools: bash 截断时全文落临时文件（可用 read 续看，无需重跑）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    // 自建临时目录作为 TEMP，避免污染系统目录
    const tmp_dir = try std.fs.path.join(testing.allocator, &.{ cwd, "skynet_test_bash_tmp" });
    defer testing.allocator.free(tmp_dir);
    removeTree(io, testing.allocator, tmp_dir);
    defer removeTree(io, testing.allocator, tmp_dir);
    makeDirs(io, tmp_dir);

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("TEMP", tmp_dir);

    // 输出 100KB（超过 50KB 上限）→ 截断且给出全文路径
    const r = try executeWithEnv(
        testing.allocator,
        io,
        cwd,
        "bash",
        "{\"command\":\"Write-Output ('x' * 100000)\"}",
        .{ .plain = &env },
    );
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);
    try testing.expect(!r.is_error);
    const marker = "Full output saved to: ";
    const pos = std.mem.indexOf(u8, r.content, marker) orelse {
        // 非 Windows 环境（无 pwsh）时跳过：本测试依赖 pwsh 语法
        return error.SkipZigTest;
    };
    const path = std.mem.trimEnd(u8, r.content[pos + marker.len ..], " \r\n");
    try testing.expect(std.mem.indexOf(u8, path, "skynet-bash-") != null);

    // 临时文件应保存全文（100000 个 x + 换行），远大于截断后的可见部分
    const full = try readFile(io, testing.allocator, path, 1024 * 1024);
    defer testing.allocator.free(full);
    try testing.expect(full.len >= 100_000);
    try testing.expect(std.mem.indexOf(u8, full, "xxxx") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "[Showing lines") != null);

    // 无 TEMP/TMPDIR 环境变量时优雅降级：不写文件、提示保留
    {
        var empty_env = std.process.Environ.Map.init(testing.allocator);
        defer empty_env.deinit();
        const r2 = try executeWithEnv(
            testing.allocator,
            io,
            cwd,
            "bash",
            "{\"command\":\"Write-Output ('y' * 100000)\"}",
            .{ .plain = &empty_env },
        );
        defer testing.allocator.free(r2.content);
        defer if (r2.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r2.content, "[Showing lines") != null);
        try testing.expect(std.mem.indexOf(u8, r2.content, marker) == null);
    }
}

test "tools: 过期 bash 临时文件启动清理" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const tmp_dir = try std.fs.path.join(testing.allocator, &.{ cwd, "skynet_test_bash_cleanup" });
    defer testing.allocator.free(tmp_dir);
    removeTree(io, testing.allocator, tmp_dir);
    defer removeTree(io, testing.allocator, tmp_dir);
    makeDirs(io, tmp_dir);

    const now_real = std.Io.Timestamp.now(io, .real);
    const now_ms: i64 = @intCast(@divTrunc(now_real.nanoseconds, 1_000_000));
    const age: i64 = 7 * 24 * 60 * 60 * 1000; // 7 天
    const old_ns = (now_ms - age - 1_000) * 1_000_000;

    // 按 mtime 判定（文件名不再参与）：旧的一律删，新的留，非 skynet- 前缀留
    const old_files = [_][]const u8{ "skynet-bash-1-1.txt", "skynet-web-abc12345.md" };
    const fresh_files = [_][]const u8{ "skynet-bash-2-2.txt", "skynet-web-def67890.md" };
    const keep_name = "other-1.txt";
    {
        var d = try Dir.openDirAbsolute(io, tmp_dir, .{});
        defer d.close(io);
        for (old_files) |n| {
            var f = try d.createFile(io, n, .{});
            try f.setTimestamps(io, .{
                .access_timestamp = .{ .new = std.Io.Timestamp{ .nanoseconds = old_ns } },
                .modify_timestamp = .{ .new = std.Io.Timestamp{ .nanoseconds = old_ns } },
            });
            f.close(io);
        }
        for (fresh_files) |n| {
            var f = try d.createFile(io, n, .{});
            f.close(io);
        }
        var f = try d.createFile(io, keep_name, .{});
        try f.setTimestamps(io, .{
            .access_timestamp = .{ .new = std.Io.Timestamp{ .nanoseconds = old_ns } },
            .modify_timestamp = .{ .new = std.Io.Timestamp{ .nanoseconds = old_ns } },
        });
        f.close(io);
    }

    const removed = cleanupStaleTempFiles(io, tmp_dir, null, now_ms, age);
    try testing.expectEqual(old_files.len, removed);

    var d = try Dir.openDirAbsolute(io, tmp_dir, .{ .iterate = true });
    defer d.close(io);
    var kept_count: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        for (old_files) |n| try testing.expect(!std.mem.eql(u8, entry.name, n));
        kept_count += 1;
    }
    try testing.expectEqual(fresh_files.len + 1, kept_count);

    // 无目录且无 TEMP/TMPDIR → 不做任何事
    var empty_env = std.process.Environ.Map.init(testing.allocator);
    defer empty_env.deinit();
    try testing.expectEqual(@as(usize, 0), cleanupStaleTempFiles(io, null, &empty_env, now_ms, 0));
}

test "tools: grep 重叠上下文不重复输出，且不以换行结尾时不多出幽灵行" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_ctx";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_grep_ctx/a.txt\",\"content\":\"L1\\nmatchA\\nL3\\nmatchB\\nL5\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // 两个匹配点的上下文区间重叠：每行只能出现一次；匹配行统一用 ':' 标记；
    // 文件以 '\n' 结尾，不应多出一行空上下文（行号 6）。
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"match[AB]\",\"path\":\"skynet_test_grep_ctx\",\"context\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        const expected =
            "Found 2 matches\n" ++
            "\n" ++
            "a.txt:\n" ++
            "  Line 1- L1\n" ++
            "  Line 2: matchA\n" ++
            "  Line 3- L3\n" ++
            "  Line 4: matchB\n" ++
            "  Line 5- L5\n";
        try testing.expectEqualStrings(expected, r.content);
    }

    // context=0 时同样只输出匹配行。
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"match[AB]\",\"path\":\"skynet_test_grep_ctx/a.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings(
            "Found 2 matches\n" ++
                "\n" ++
                "skynet_test_grep_ctx/a.txt:\n" ++
                "  Line 2: matchA\n" ++
                "  Line 4: matchB\n",
            r.content,
        );
    }
}

test "tools: grep context 不设上限（超大值不溢出、不再钳制到 50）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_ctx_max";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 120 行文件，匹配在第 60 行；context=100 时若仍钳制到 50，首尾行不会出现
    {
        var content = std.ArrayListUnmanaged(u8).empty;
        defer content.deinit(testing.allocator);
        for (0..120) |i| {
            const line = try std.fmt.allocPrint(testing.allocator, "L{d}\\n", .{i + 1});
            defer testing.allocator.free(line);
            try content.appendSlice(testing.allocator, line);
        }
        const args = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"{s}/a.txt\",\"content\":\"{s}\"}}", .{ root_name, content.items });
        defer testing.allocator.free(args);
        const r = try execute(testing.allocator, io, cwd, "write", args);
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"L60\",\"path\":\"skynet_test_grep_ctx_max\",\"context\":100}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1- L1") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 60: L60") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 120- L120") != null);
    }

    // context 传 i64 上限：应视作“整个文件”，且不能因加法溢出崩溃
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"L60\",\"path\":\"skynet_test_grep_ctx_max\",\"context\":9223372036854775807}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1- L1") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 120- L120") != null);
    }
}

test "tools: grep before/after 非对称上下文（context 为对称别名）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_ba";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_grep_ba/a.txt\",\"content\":\"L1\\nL2\\nmatch\\nL4\\nL5\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // after=2：只看匹配行之后的 2 行
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"match\",\"path\":\"skynet_test_grep_ba\",\"after\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 3: match") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 4- L4") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 5- L5") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1- L1") == null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 2- L2") == null);
    }

    // before=2：只看匹配行之前的 2 行
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"match\",\"path\":\"skynet_test_grep_ba\",\"before\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1- L1") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 2- L2") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 4- L4") == null);
    }

    // 同时传 context 与 before/after：before/after 优先（context 被忽略）
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"match\",\"path\":\"skynet_test_grep_ba\",\"context\":2,\"before\":0,\"after\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 4- L4") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 5- L5") == null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 2- L2") == null);
    }
}

test "tools: webfetch 网络失败提示 use_proxy（按配置状态分级）" {
    // 直连失败 + 代理已允许且已配置 → 建议 use_proxy=true
    try testing.expect(std.mem.indexOf(u8, webfetchNetHint(error.TlsHandshakeFailed, false, true, true), "use_proxy=true") != null);
    // 直连失败 + 未允许 → 告知用户，不提 use_proxy=true
    try testing.expect(std.mem.indexOf(u8, webfetchNetHint(error.DnsFailed, false, false, true), "允许 AI 使用代理") != null);
    try testing.expect(std.mem.indexOf(u8, webfetchNetHint(error.DnsFailed, false, false, true), "use_proxy=true") == null);
    // 直连失败 + 已允许但未配置 → 提示配置
    try testing.expect(std.mem.indexOf(u8, webfetchNetHint(error.Timeout, false, true, false), "No proxy is configured") != null);
    // 已经走代理仍失败 → 建议改直连
    try testing.expect(std.mem.indexOf(u8, webfetchNetHint(error.Timeout, true, true, true), "use_proxy=false") != null);
    // HTTP 状态 / 证书错误不加网络提示
    try testing.expectEqualStrings("", webfetchNetHint(error.HttpStatus, false, true, true));
    try testing.expectEqualStrings("", webfetchNetHint(error.CertificateInvalid, false, true, true));

    // 整句拼接：直连 TLS 失败 + 未配置代理
    const r = try webfetchFail(testing.allocator, "https://www.google.com", 0, error.TlsHandshakeFailed, false, .{ .allow_tools = true, .with_proxy = null });
    defer testing.allocator.free(r.content);
    try testing.expect(r.is_error);
    try testing.expect(std.mem.indexOf(u8, r.content, "TLS handshake failed") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "No proxy is configured") != null);
}

test "tools: read 单行超字节上限时提示不再指向越界的 offset" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_oneline_big";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 单行 90KB（无换行），超过 50KB 字节上限；整份文件只有这一行。
    const content = try testing.allocator.alloc(u8, 90 * 1024);
    defer testing.allocator.free(content);
    @memset(content, 'x');

    const abs = try std.fs.path.join(testing.allocator, &.{ root, "big.txt" });
    defer testing.allocator.free(abs);
    try writeFileBytes(io, abs, content);

    const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_oneline_big/big.txt\"}");
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);
    try testing.expect(!r.is_error);
    // 应说明行被字节截断，且不得给出会越界的 offset 续读提示。
    try testing.expect(std.mem.indexOf(u8, r.content, "50.0KB") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "Use offset") == null);
    try testing.expect(std.mem.indexOf(u8, r.content, "No further lines") != null);

    // 按模型可能采取的下一步请求 offset=2，应当明确报越界（而不是静默返回空）。
    const r2 = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_oneline_big/big.txt\",\"offset\":2}");
    defer testing.allocator.free(r2.content);
    defer if (r2.display) |d| testing.allocator.free(d);
    try testing.expect(r2.is_error);
}

test "tools: read 行号前缀（绝对行号；offset/无尾换行/空文件边界）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_read_lines";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);
    makeDirs(io, root);

    // 整文件：每行 "N: 内容"，绝对行号从 1 起
    {
        const f = try std.fs.path.join(testing.allocator, &.{ root, "three.txt" });
        defer testing.allocator.free(f);
        try writeFileBytes(io, f, "alpha\nbeta\ngamma\n");
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/three.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("1: alpha\n2: beta\n3: gamma\n", r.content);
    }

    // offset=2 → 行号是文件绝对行号（2 起），不是从 1 重新计数
    {
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/three.txt\",\"offset\":2}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("2: beta\n3: gamma\n", r.content);
    }

    // 无尾换行的最后一行也要有行号且不丢内容
    {
        const f = try std.fs.path.join(testing.allocator, &.{ root, "noeol.txt" });
        defer testing.allocator.free(f);
        try writeFileBytes(io, f, "one\ntwo");
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/noeol.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("1: one\n2: two", r.content);
    }

    // 截断提示的行号与编号一致（limit=1 在 offset=2 处）
    {
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/three.txt\",\"offset\":2,\"limit\":1}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expectEqualStrings("2: beta\n\n[Showing lines 2-2 of 3. Use offset=3 to continue.]", r.content);
    }

    // 空文件：显式提示（避免与"读取失败"混淆）、不报错
    {
        const f = try std.fs.path.join(testing.allocator, &.{ root, "empty.txt" });
        defer testing.allocator.free(f);
        try writeFileBytes(io, f, "");
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/empty.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expectEqualStrings("(empty file: skynet_test_read_lines/empty.txt)", r.content);
    }

    // 二进制文件（含 NUL 字节）：不输出乱码，提示用 bash 兜底
    {
        const f = try std.fs.path.join(testing.allocator, &.{ root, "bin.dat" });
        defer testing.allocator.free(f);
        try writeFileBytes(io, f, "\x00\x01\x02ABC\xff\xfe\x00\x00");
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/bin.dat\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "binary") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "10 bytes") != null);
        // 不应包含原始乱码内容
        try testing.expect(std.mem.indexOf(u8, r.content, "ABC") == null);
    }

    // 单行大文件（首行超 50KB）：编号仍存在，字节截断提示保留
    {
        const f = try std.fs.path.join(testing.allocator, &.{ root, "big.txt" });
        defer testing.allocator.free(f);
        const huge = try testing.allocator.alloc(u8, 90 * 1024);
        defer testing.allocator.free(huge);
        @memset(huge, 'x');
        try writeFileBytes(io, f, huge);
        const r = try execute(testing.allocator, io, cwd, "read", "{\"path\":\"skynet_test_read_lines/big.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.startsWith(u8, r.content, "1: x"));
        try testing.expect(std.mem.indexOf(u8, r.content, "No further lines") != null);
    }
}

test "tools: grep 锚点与空行（零宽匹配）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_anchor";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_grep_anchor/a.txt\",\"content\":\"one\\n\\ntwo\\n\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }

    // ^$ 应匹配空行（第 2 行）
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"^$\",\"path\":\"skynet_test_grep_anchor/a.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 2:") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1:") == null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 3:") == null);
    }
    // ^ 应匹配每一行（3 行）
    {
        const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"^\",\"path\":\"skynet_test_grep_anchor/a.txt\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 1:") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 2:") != null);
        try testing.expect(std.mem.indexOf(u8, r.content, "Line 3:") != null);
    }
}

test "tools: grep 长行截断到 120 字符并附提示（阈值动态）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_linelen";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 一条 300 字符的长行（会被截断）+ 一条短行（不截断）
    // 用 Zig 构造 JSON（不在 JSON 字符串里写 Zig 表达式）
    {
        var long_line_buf: [340]u8 = undefined;
        @memset(long_line_buf[0..300], 'x');
        const tail = " LONG_TAIL_MARKER";
        @memcpy(long_line_buf[300 .. 300 + tail.len], tail);
        // 注意：JSON 字符串里的换行必须写成 \\n（两个字符），不能是字面换行
        const content = try std.fmt.allocPrint(testing.allocator, "SHORT line here\\n{s}\\n", .{long_line_buf[0 .. 300 + tail.len]});
        defer testing.allocator.free(content);
        const payload = try std.fmt.allocPrint(testing.allocator, "{{\"path\":\"skynet_test_grep_linelen/a.txt\",\"content\":\"{s}\"}}", .{content});
        defer testing.allocator.free(payload);
        const w = try execute(testing.allocator, io, cwd, "write", payload);
        defer testing.allocator.free(w.content);
        defer if (w.display) |d| testing.allocator.free(d);
        try testing.expect(!w.is_error);
    }

    const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"SHORT|LONG_TAIL\",\"path\":\"skynet_test_grep_linelen/a.txt\"}");
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);
    try testing.expect(!r.is_error);

    // 长行：被截断（尾部标记消失）+ 提示（阈值动态显示为 120）
    try testing.expect(std.mem.indexOf(u8, r.content, "LONG_TAIL_MARKER") == null);
    try testing.expect(std.mem.indexOf(u8, r.content, "[truncated at 120 chars; use read to see it in full]") != null);
    // 短行：不截断、无提示
    try testing.expect(std.mem.indexOf(u8, r.content, "SHORT line here") != null);
    // 提示只出现一次（短行不应附带）
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, r.content, idx, "truncated at 120 chars")) |pos| {
        count += 1;
        idx = pos + 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "tools: grep 因字节上限截断时提示不再误报为匹配数上限" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_grep_bytes";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // 需要足够的行数撞到 50KB 字节上限。
    // 注意：行长会被截断到 max_line_len(120)，每行实际输出约 120+40(提示)+16(前缀) ≈ 176 字节，
    // 因此需要 ~300 行才能超过 50KB。
    const nlines: usize = 400;
    const line_len: usize = 500;
    const content = try testing.allocator.alloc(u8, nlines * (line_len + 1));
    defer testing.allocator.free(content);
    var i: usize = 0;
    while (i < nlines) : (i += 1) {
        @memset(content[i * (line_len + 1) ..][0..line_len], 'z');
        content[i * (line_len + 1) + line_len] = '\n';
    }
    const abs = try std.fs.path.join(testing.allocator, &.{ root, "big.txt" });
    defer testing.allocator.free(abs);
    try writeFileBytes(io, abs, content);

    const r = try execute(testing.allocator, io, cwd, "grep", "{\"pattern\":\"z\",\"path\":\"skynet_test_grep_bytes/big.txt\",\"literal\":true,\"limit\":5000}");
    defer testing.allocator.free(r.content);
    defer if (r.display) |d| testing.allocator.free(d);
    try testing.expect(std.mem.indexOf(u8, r.content, "truncated at 50.0KB") != null);
    try testing.expect(std.mem.indexOf(u8, r.content, "matches limit reached") == null);
}

test "tools: 所有工具 schema 均为合法 JSON（编译期查不出的字符串错误）" {
    for (tool_defs) |def| {
        var parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, def.parameters, .{}) catch |e| {
            std.debug.print("工具 {s} 的 schema JSON 非法: {t}\n", .{ def.name, e });
            return e;
        };
        defer parsed.deinit();
    }
}

test "tools: 工具名（shell/glob）+ 旧名别名（bash/find）均可用" {
    // schema 只宣传新名，旧名不出现在工具列表里
    var has_shell = false;
    var has_glob = false;
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.name, "shell")) has_shell = true;
        if (std.mem.eql(u8, def.name, "glob")) has_glob = true;
        try testing.expect(!std.mem.eql(u8, def.name, "bash"));
        try testing.expect(!std.mem.eql(u8, def.name, "find"));
    }
    try testing.expect(has_shell and has_glob);

    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    const root_name = "skynet_test_tool_alias";
    const root = try std.fs.path.join(testing.allocator, &.{ cwd, root_name });
    defer testing.allocator.free(root);
    removeTree(io, testing.allocator, root);
    defer removeTree(io, testing.allocator, root);

    // shell 与旧名 bash 都能执行命令（echo 跨平台）
    for ([_][]const u8{ "shell", "bash" }) |name| {
        const r = try execute(testing.allocator, io, cwd, name, "{\"command\":\"echo alias-hit\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "alias-hit") != null);
    }

    // glob 与旧名 find 都能按模式找文件
    {
        const r = try execute(testing.allocator, io, cwd, "write", "{\"path\":\"skynet_test_tool_alias/a.zig\",\"content\":\"// a\"}");
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
    }
    for ([_][]const u8{ "glob", "find" }) |name| {
        const args = try std.fmt.allocPrint(testing.allocator, "{{\"pattern\":\"*.zig\",\"path\":\"{s}\"}}", .{root_name});
        defer testing.allocator.free(args);
        const r = try execute(testing.allocator, io, cwd, name, args);
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(!r.is_error);
        try testing.expect(std.mem.indexOf(u8, r.content, "a.zig") != null);
    }
}

test "tools(linux): 后台子进程握着管道时，超时/取消也能按时返回（2026-10 挂死回归）" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var threaded: std.Io.Threaded = undefined;
    threaded = .init(testing.allocator, .{});
    const io = threaded.io();
    defer threaded.deinit();
    const cwd = try std.process.currentPathAlloc(io, testing.allocator);
    defer testing.allocator.free(cwd);

    // ① 超时路径：sleep 5 继承 stdout 管道且不重定向，EOF 要等 5 秒——超时 300ms 必须立即截断
    {
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"sleep 5 & echo started\",\"timeout_ms\":300}");
        const dt = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(dt < 3000);
        try testing.expect(std.mem.indexOf(u8, r.content, "timed out") != null);
    }

    // ② 取消路径：同样的管道占用，Ctrl+Q 置位后也必须秒级返回
    {
        var cancel = std.atomic.Value(bool).init(false);
        bash_cancel_flag = &cancel;
        defer bash_cancel_flag = null;
        const Canceller = struct {
            fn run(io2: Io, flag: *std.atomic.Value(bool)) void {
                Io.sleep(io2, Io.Duration.fromMilliseconds(300), .awake) catch {};
                flag.store(true, .release);
            }
        };
        const th = try std.Thread.spawn(.{}, Canceller.run, .{ io, &cancel });
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const r = try execute(testing.allocator, io, cwd, "bash", "{\"command\":\"sleep 5 & echo x\",\"timeout_ms\":600000}");
        const dt = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
        th.join();
        defer testing.allocator.free(r.content);
        defer if (r.display) |d| testing.allocator.free(d);
        try testing.expect(dt < 3000);
        try testing.expect(std.mem.indexOf(u8, r.content, "cancelled by the user") != null);
    }
}

test "tools: 大纲提取（h1-h3、跳过代码围栏、行号、截断计数）" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        "# Foo API\n" ++
        "intro\n" ++
        "## Auth\n" ++
        "```\n" ++
        "# not a heading (inside fence)\n" ++
        "```\n" ++
        "### GET /users\n" ++
        "#### deep (ignored)\n" ++
        "#NotHeading\n" ++
        "## Tail\n";
    const o = try extractOutline(a, body);
    try testing.expectEqual(@as(usize, 4), o.count); // Foo API / Auth / GET /users / Tail
    try testing.expectEqual(@as(usize, 0), o.more);
    try testing.expectEqualStrings("Foo API", o.title.?);
    try testing.expect(std.mem.find(u8, o.text, "L1  # Foo API") != null);
    try testing.expect(std.mem.find(u8, o.text, "L3  ## Auth") != null);
    try testing.expect(std.mem.find(u8, o.text, "L7  ### GET /users") != null);
    try testing.expect(std.mem.find(u8, o.text, "not a heading") == null);
    try testing.expect(std.mem.find(u8, o.text, "deep") == null); // h4 忽略

    // 纯代码：无大纲
    const code = "int main() {\n  return 0;\n}\n";
    const o2 = try extractOutline(a, code);
    try testing.expectEqual(@as(usize, 0), o2.count);
    try testing.expect(o2.title == null);

    // 超限：条数与字节截断，more 计数
    var big: std.Io.Writer.Allocating = .init(a);
    var i: usize = 0;
    while (i < 60) : (i += 1) {
        try big.writer.print("## Section {d}\n", .{i});
    }
    const o3 = try extractOutline(a, big.written());
    try testing.expectEqual(@as(usize, 60), o3.count);
    try testing.expectEqual(@as(usize, 60 - webfetch_outline_max_entries), o3.more);
    try testing.expect(std.mem.find(u8, o3.text, "more headings") != null);
}

test "tools: 落盘回执的行号与文件内容对齐（出处注释偏移）" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = "https://example.com/x";
    // 模拟 saveWebfetchToTemp 组装的文件内容：注释 1 行 + 空行 + 正文
    const body = "intro\n## Section\n";
    var aw: std.Io.Writer.Allocating = .init(a);
    try aw.writer.print("<!-- source: {s} -->\n\n", .{url});
    try aw.writer.writeAll(body);
    const content = aw.written();
    const stub = try webfetchSavedStub(a, url, "/tmp/x.md", content, .markdown, false);
    // 文件里 "## Section" 位于第 4 行（1 注释 + 1 空行 + intro + 标题）
    try testing.expect(std.mem.find(u8, stub, "L4  ## Section") != null);
    try testing.expect(std.mem.find(u8, stub, "hint: use read (ranges=[{offset,limit}]) or grep") != null);
}
