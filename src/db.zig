const std = @import("std");
const fr = @import("fridge");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Log = @import("log.zig");
const db_query = @import("db_query.zig");

test {
    _ = db_query;
}

pub const MessageRow = struct {
    id: i64 = 0,
    session_id: i64 = 0,
    role: []const u8 = "",
    content: []const u8 = "",
    model: []const u8 = "",
    provider: []const u8 = "",
    created_at: i64 = 0,
    /// 思考过程（推理模型的 reasoning，可为空）
    reasoning: []const u8 = "",
    /// 思考耗时（毫秒）
    reasoning_ms: i64 = 0,
    /// 助手消息发起的工具调用（JSON 数组文本，可为空）
    tool_calls: []const u8 = "",
    /// 工具结果对应的调用 id（role = "tool" 时）
    tool_call_id: []const u8 = "",
    /// 工具名（role = "tool" 时；用于重启后重建工具块）
    tool_name: []const u8 = "",
    /// 工具块正文（edit 的行号 diff 等；shell 类工具为空，正文即 content）
    tool_display: []const u8 = "",
    /// 工具是否执行失败（0/1）
    is_error: i64 = 0,
    /// token 用量（assistant 消息；压缩基线与统计用）
    input_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    output_tokens: i64 = 0,
    /// 该工具结果已对 AI 折叠（1 = 发给模型时用 stub；content 仍是全文）
    folded: i64 = 0,
    /// 显示元数据（schema v9；懒加载显示用，由 insertMessage 统一计算）：
    /// 0=文本 1=调用行 2=shell 块 3=diff 块
    disp_kind: i64 = 0,
    /// 显示正文字节数（块=截断前正文；文本=content；调用行=0）
    disp_bytes: i64 = 0,
    /// 显示正文逻辑行数（换行数 + 1；空为 0）
    disp_lines: i64 = 0,
    /// 是否有思考内容（1/0；估算思考块行数用）
    has_reasoning: i64 = 0,
};

/// insertMessage 参数（字段较多，用具名结构）
pub const NewMessage = struct {
    session_id: i64 = 0,
    role: []const u8,
    content: []const u8 = "",
    model: []const u8 = "",
    provider: []const u8 = "",
    reasoning: []const u8 = "",
    reasoning_ms: i64 = 0,
    tool_calls: []const u8 = "",
    tool_call_id: []const u8 = "",
    /// 工具名（role = "tool" 时）
    tool_name: []const u8 = "",
    /// 工具块渲染正文（edit diff 等）
    tool_display: []const u8 = "",
    /// 工具是否执行失败（0/1）
    is_error: i64 = 0,
    /// token 用量（assistant 消息；压缩基线与统计用）
    input_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    output_tokens: i64 = 0,
    /// 该工具结果已对 AI 折叠（1 = 发给模型时用 stub；content 仍是全文）
    folded: i64 = 0,
};

pub const SessionInfo = struct {
    id: i64 = 0,
    title: []const u8 = "",
    created_at: i64 = 0,
    last_active_at: i64 = 0,
    /// 会话工作目录（空 = 用程序启动目录）。工具的 cwd 基准。
    work_dir: []const u8 = "",
};

pub const SessionListRow = struct {
    id: i64 = 0,
    title: []const u8 = "",
    created_at: i64 = 0,
    last_active_at: i64 = 0,
    msg_count: i64 = 0,
};

/// 压缩 checkpoint：summary 之前的消息不再进入模型上下文
pub const CompactionRow = struct {
    id: i64 = 0,
    session_id: i64 = 0,
    created_at: i64 = 0,
    /// 摘要正文（降级副本：仅摘要消息行落库失败时写入；正常为空、以消息行为准）
    summary: []const u8 = "",
    /// 摘要消息行 id（role='summary'；0 = 消息行落库失败，回退到 summary 字段）
    summary_message_id: i64 = 0,
    /// 保留区起始消息 id（含）：id >= tail_start_id 的消息仍完整发送
    tail_start_id: i64 = 0,
    /// 压缩前的估算 token（展示用）
    tokens_before: i64 = 0,
    model: []const u8 = "",
};

/// 懒加载显示的“骨架行”：只含渲染定位需要的元数据（不含正文/思考原文）。
/// 由覆盖索引 idx_message_meta 扫描（不触碰内容页；15.8k 行实测 ~24ms）。
/// 内容在消息滚入视口时按 id 物化（见 main.zig 的 reloadMessage / 懒加载路径）。
pub const DisplayMetaRow = struct {
    id: i64 = 0,
    role: []const u8 = "",
    /// 0=文本 1=调用行 2=shell 块 3=diff 块
    disp_kind: i64 = 0,
    is_error: i64 = 0,
    reasoning_ms: i64 = 0,
    /// 显示正文字节数（块=截断前正文；文本=content；调用行=0）
    disp_bytes: i64 = 0,
    /// 显示正文逻辑行数（换行数 + 1；空为 0）
    disp_lines: i64 = 0,
    /// 是否有思考内容（1/0）
    has_reasoning: i64 = 0,
};

/// 打开数据库时发现的版本不匹配信息（供上层决定：拒绝打开后如何处理）
pub const VersionMismatch = struct {
    /// 库文件中的 schema 用户版本号（> 0）
    db_version: i64 = 0,
    /// 本程序编译时的 schema 版本号
    program_version: i64 = 0,

    /// true = 库比程序旧（升级场景，可提供"重命名旧库并新建"选项）
    pub fn dbIsOlder(self: VersionMismatch) bool {
        return self.db_version < self.program_version;
    }
};

/// 只读探测数据库的 schema 版本（不打开 SQLite、不产生任何副作用：直接读文件头的
/// user_version 字段——SQLite 格式第 60 字节起 4 字节大端）。文件缺失/非 SQLite/版本 0 返回 null。
/// 用于在 openFile 因版本不符失败后，取出版本号供启动闸门展示。
pub fn probeVersionMismatch(allocator: Allocator, io: Io, filename: [:0]const u8) ?VersionMismatch {
    _ = allocator;
    const dir = Io.Dir.cwd();
    // 打开失败（含不存在）：非版本问题
    const file = dir.openFile(io, filename, .{}) catch return null;
    defer file.close(io);
    var header: [100]u8 = undefined;
    const n = file.readPositionalAll(io, &header, 0) catch return null;
    if (n < 64) return null;
    if (!std.mem.eql(u8, header[0..16], "SQLite format 3\x00")) return null;
    const ver = std.mem.readInt(u32, header[60..64], .big);
    if (ver == 0) return null; // 全新库：非"版本不符"
    return .{ .db_version = @intCast(ver), .program_version = Db.schema_version };
}

/// 选择旧库备份名：`<base>.old.db` → `<base>.old.2.db` → …（取第一个未被占用的名字；
/// 只做存在性检查，不创建任何文件）。备份与库**同目录**（filename 可能带目录/
/// 绝对路径，如数据目录内 skynet.db；否则备份会落到 cwd）。用于弹窗展示与实际重命名。
pub fn pickLegacyBackupName(allocator: Allocator, io: Io, filename: [:0]const u8) ![]u8 {
    const dir = Io.Dir.cwd();
    const base = std.fs.path.basename(filename);
    const parent = std.fs.path.dirname(filename);
    var n: usize = 0;
    while (n < 100) : (n += 1) {
        var candidate: []u8 = if (n == 0)
            try std.fmt.allocPrint(allocator, "{s}.old.db", .{base})
        else
            try std.fmt.allocPrint(allocator, "{s}.old.{d}.db", .{ base, n + 1 });
        if (parent) |p| {
            const joined = std.fs.path.join(allocator, &.{ p, candidate }) catch |e| {
                allocator.free(candidate);
                return e;
            };
            allocator.free(candidate);
            candidate = joined;
        }
        const taken = blk: {
            dir.access(io, candidate, .{}) catch break :blk false;
            break :blk true;
        };
        if (!taken) return candidate;
        allocator.free(candidate);
    }
    return error.TooManyBackups;
}

/// 把旧版本数据库（含 -wal / -shm / -journal 侧车文件）重命名为备份名，
/// 供用户确认后在"新建空库继续"前调用。成功返回实际使用的备份路径（调用者负责释放）。
///
/// 顺序与回滚：
///  1. 先重命名主文件（失败 = 什么都没动，直接报错返回）；
///  2. 侧车文件逐个重命名（存在才动）；任一失败则尽力把已搬走的改回原名后报错。
/// 全程只做"重命名"，不写入、不删除任何文件内容——失败时文件保持原位。
pub fn renameLegacyDbFiles(allocator: Allocator, io: Io, filename: [:0]const u8) ![]u8 {
    const dir = Io.Dir.cwd();
    // 备份与库同目录（target 为完整路径；rename(abs, abs) / rename(rel, rel) 均可用）
    const target = try pickLegacyBackupName(allocator, io, filename);
    errdefer allocator.free(target);

    dir.rename(filename, dir, target, io) catch return error.RenameFailed;

    // 侧车文件跟随主文件搬迁（未 checkpoint 的 WAL 数据必须一起走，迁移才完整）
    const suffixes = [_][]const u8{ "-wal", "-shm", "-journal" };
    var moved: usize = 0;
    for (suffixes) |suf| {
        var src_buf: [4096]u8 = undefined;
        const src = std.fmt.bufPrint(&src_buf, "{s}{s}", .{ filename, suf }) catch continue;
        dir.access(io, src, .{}) catch continue; // 不存在：跳过
        var dst_buf: [4096]u8 = undefined;
        const dst = std.fmt.bufPrint(&dst_buf, "{s}{s}", .{ target, suf }) catch continue;
        dir.rename(src, dir, dst, io) catch {
            // 回滚：把已搬迁的侧车与主文件改回原名（尽力而为）
            var k: usize = moved;
            while (k > 0) {
                k -= 1;
                var rb_src_buf: [4096]u8 = undefined;
                const rb_src = std.fmt.bufPrint(&rb_src_buf, "{s}{s}", .{ target, suffixes[k] }) catch break;
                var rb_dst_buf: [4096]u8 = undefined;
                const rb_dst = std.fmt.bufPrint(&rb_dst_buf, "{s}{s}", .{ filename, suffixes[k] }) catch break;
                dir.rename(rb_src, dir, rb_dst, io) catch {};
            }
            dir.rename(target, dir, filename, io) catch {};
            return error.RenameFailed;
        };
        moved += 1;
    }

    Log.info(.db, "旧库已重命名为备份：{s}（数据原样保留）", .{target});
    return target;
}

pub const Db = struct {
    sess: fr.Session,
    io: Io,
    allocator: Allocator,
    /// 打开时的库路径（worker 需要自建连接时用）
    path: [:0]const u8 = "",

    const schema =
        \\CREATE TABLE IF NOT EXISTS "session" (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  title TEXT NOT NULL DEFAULT '',
        \\  created_at INTEGER NOT NULL,
        \\  last_active_at INTEGER NOT NULL,
        \\  work_dir TEXT NOT NULL DEFAULT ''
        \\);
        \\CREATE TABLE IF NOT EXISTS "message" (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  session_id INTEGER NOT NULL REFERENCES "session"(id) ON DELETE CASCADE,
        \\  role TEXT NOT NULL,
        \\  content TEXT NOT NULL,
        \\  model TEXT NOT NULL DEFAULT '',
        \\  provider TEXT NOT NULL DEFAULT '',
        \\  created_at INTEGER NOT NULL,
        \\  reasoning TEXT NOT NULL DEFAULT '',
        \\  reasoning_ms INTEGER NOT NULL DEFAULT 0,
        \\  tool_calls TEXT NOT NULL DEFAULT '',
        \\  tool_call_id TEXT NOT NULL DEFAULT '',
        \\  tool_name TEXT NOT NULL DEFAULT '',
        \\  tool_display TEXT NOT NULL DEFAULT '',
        \\  is_error INTEGER NOT NULL DEFAULT 0,
        \\  input_tokens INTEGER NOT NULL DEFAULT 0,
        \\  cached_tokens INTEGER NOT NULL DEFAULT 0,
        \\  output_tokens INTEGER NOT NULL DEFAULT 0,
        \\  folded INTEGER NOT NULL DEFAULT 0,
        \\  disp_kind INTEGER NOT NULL DEFAULT 0,
        \\  disp_bytes INTEGER NOT NULL DEFAULT 0,
        \\  disp_lines INTEGER NOT NULL DEFAULT 0,
        \\  has_reasoning INTEGER NOT NULL DEFAULT 0
        \\);
        \\CREATE TABLE IF NOT EXISTS "compaction" (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  session_id INTEGER NOT NULL REFERENCES "session"(id) ON DELETE CASCADE,
        \\  created_at INTEGER NOT NULL,
        \\  summary TEXT NOT NULL,
        \\  summary_message_id INTEGER NOT NULL DEFAULT 0,
        \\  tail_start_id INTEGER NOT NULL,
        \\  tokens_before INTEGER NOT NULL DEFAULT 0,
        \\  model TEXT NOT NULL DEFAULT ''
        \\);
        \\CREATE INDEX IF NOT EXISTS "idx_compaction_session" ON "compaction"(session_id, id);
        \\CREATE INDEX IF NOT EXISTS "idx_message_session" ON "message"(session_id, id);
        \\CREATE INDEX IF NOT EXISTS "idx_message_meta" ON "message"(session_id, id, role, disp_kind, is_error, reasoning_ms, disp_bytes, disp_lines, has_reasoning);
        \\CREATE VIRTUAL TABLE IF NOT EXISTS "message_fts" USING fts5(content, content='message', content_rowid='id', tokenize='trigram');
        \\CREATE TRIGGER IF NOT EXISTS "message_ai" AFTER INSERT ON "message" BEGIN
        \\  INSERT INTO "message_fts"(rowid, content) VALUES (new.id, new.content);
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS "message_ad" AFTER DELETE ON "message" BEGIN
        \\  INSERT INTO "message_fts"("message_fts", rowid, content) VALUES ('delete', old.id, old.content);
        \\END;
        \\CREATE TRIGGER IF NOT EXISTS "message_au" AFTER UPDATE ON "message" BEGIN
        \\  INSERT INTO "message_fts"("message_fts", rowid, content) VALUES ('delete', old.id, old.content);
        \\  INSERT INTO "message_fts"(rowid, content) VALUES (new.id, new.content);
        \\END;
    ;

    /// 库结构版本：打开时校验。旧库（v < 当前）由 migrateIfNeeded 逐级升级；
    /// 过旧无迁移路径（v < migration_min_version）或库比程序新 → 拒绝打开，
    /// 由 TUI 启动闸门提示用户（见 main.zig）。
    ///
    /// 版本历史：
    /// - v8：`message.folded`——工具输出折叠仅面向 AI（content 始终存全文）
    /// - v9：`message.disp_*` / `has_reasoning`——懒加载显示的元数据 + 覆盖索引
    /// - v10：`session.work_dir`——会话工作目录（工具 cwd 基准；空 = 启动目录）
    pub const schema_version: i64 = 10;

    /// 有迁移路径的最低旧版本：低于它一律拒绝（闸门提示备份后新建）。
    /// 目前有 v7→v8→v9 两步；将来每加一步迁移函数就把这里前移。
    pub const migration_min_version: i64 = 7;

    /// 打开数据库。注意：不提供"默认路径"的便利函数——那会让调用方（曾导致
    /// TUI 忽略 `-db` 的 bug）忘记传路径。所有调用方都显式给出 filename。
    ///
    /// 版本处理（见 migrateIfNeeded）：
    /// - 全新库（current == 0）：直接建最新 schema；
    /// - 旧库且有迁移路径（migration_min_version ≤ current < schema_version）：
    ///   **先备份**，再逐级升级；
    /// - 过旧（current < migration_min_version）或库比程序新：拒绝打开
    ///   （`error.SchemaVersionMismatch`），由启动闸门提示用户。
    pub fn openFile(allocator: Allocator, io: Io, filename: [:0]const u8) !Db {
        // 版本校验安排在打开 SQLite 之前（纯读文件头）：被拒绝的库连 WAL 恢复都不触发，
        // 真正做到"一个字节都不被改动"。current == 0 = 全新库（无 schema）。
        var current: i64 = 0;
        if (probeVersionMismatch(allocator, io, filename)) |mm| current = mm.db_version;
        if (current != 0 and (current < migration_min_version or current > schema_version)) {
            Log.err(.db, "schema 版本不符（库 {d} ∉ [{d}, {d}]）: 拒绝打开 {s}（不迁移、不删除）", .{
                current,
                migration_min_version,
                schema_version,
                filename,
            });
            return error.SchemaVersionMismatch;
        }

        var sess = try fr.Session.open(fr.SQLite3, allocator, io, .{
            .filename = filename,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        errdefer sess.deinit();
        const path_copy = try allocator.dupeSentinel(u8, filename, 0);
        errdefer allocator.free(path_copy);

        try sess.conn.execAll("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;");

        // 旧库升级：先备份，再逐级迁移（任一步失败则回滚事务并报错，备份保留）
        if (current != 0 and current < schema_version) {
            g_migrating = true;
            defer g_migrating = false;
            migrateIfNeeded(allocator, io, &sess, filename, current) catch |e| {
                Log.err(.db, "数据库迁移失败（v{d} → v{d}）: {s}（备份保留：{s}）", .{
                    current,
                    schema_version,
                    filename,
                    lastMigrateBackup(),
                });
                return e;
            };
        } else {
            try sess.conn.execAll(schema);
        }
        try sess.conn.execAll(std.fmt.comptimePrint("PRAGMA user_version = {d};", .{schema_version}));

        Log.info(.db, "数据库就绪 {s} schema={d}（原 {d}）", .{ filename, schema_version, current });

        return .{ .sess = sess, .io = io, .allocator = allocator, .path = path_copy };
    }

    /// 单步迁移函数签名：把库从 v{n-1} 升到 v{n}（在事务中执行）。
    const MigrationFn = *const fn (sess: *fr.Session) anyerror!void;

    /// 迁移表：下标 i 的函数把 v(i + migration_min_version) 升到下一版。
    /// 新增版本时：① schema_version +1；② 在此追加一个函数；
    /// ③ migration_min_version 保持不变（除非故意放弃对最旧版本的支持）。
    const migrations = [_]struct { from: i64, run: MigrationFn }{
        .{ .from = 7, .run = migrateV7ToV8 },
        .{ .from = 8, .run = migrateV8ToV9 },
        .{ .from = 9, .run = migrateV9ToV10 },
    };

    /// 备份 + 逐级迁移（v{current} → v{schema_version}）。
    ///
    /// 顺序：① 先做**整库备份**（`<base>.v{old}.bak.db` + 侧车文件，用 copyFile——
    /// 只读源文件、不修改原库）；② 每步迁移在**独立事务**中执行并立即提交，
    /// 全部成功后才写入新 user_version。任一步失败：已提交的步骤不回滚（SQLite DDL
    /// 事务限制），但备份始终保留——用户可手动回退，日志里有完整记录。
    fn migrateIfNeeded(
        allocator: Allocator,
        io: Io,
        sess: *fr.Session,
        filename: [:0]const u8,
        current: i64,
    ) !void {
        const backup = try backupBeforeMigrate(allocator, io, filename, current);
        defer allocator.free(backup);
        Log.info(.db, "迁移前已备份 {s}", .{backup});
        recordLastBackup(backup); // 供 UI 在失败时提示用户从哪里恢复

        var v = current;
        while (v < schema_version) {
            var step: ?MigrationFn = null;
            for (migrations) |m| {
                if (m.from == v) {
                    step = m.run;
                    break;
                }
            }
            const run = step orelse return error.NoMigrationPath;
            // 每步一个事务：schema 改动与 user_version 一起提交（原子）。
            // 这样多步迁移中途失败时，库停在「一致的中间版本」——
            // 既不会出现「schema 已升、版本号未升」导致的重复迁移卡死，
            // 也能在下次启动时从断点继续。
            try sess.conn.execAll("BEGIN IMMEDIATE;");
            run(sess) catch |e| {
                sess.conn.execAll("ROLLBACK;") catch {};
                return e;
            };
            var uv_buf: [64]u8 = undefined;
            const uv_sql = std.fmt.bufPrint(&uv_buf, "PRAGMA user_version = {d};", .{v + 1}) catch {
                sess.conn.execAll("ROLLBACK;") catch {};
                return error.OutOfMemory;
            };
            sess.conn.execAll(uv_sql) catch |e| {
                sess.conn.execAll("ROLLBACK;") catch {};
                return e;
            };
            try sess.conn.execAll("COMMIT;");
            Log.info(.db, "迁移步骤 v{d} → v{d} 完成", .{ v, v + 1 });
            v += 1;
        }

        // 迁移后补齐缺失的索引/触发器（用 IF NOT EXISTS 的 schema 语句，幂等）
        try sess.conn.execAll(schema);

        // 回收迁移（尤其是 DROP COLUMN）留下的空闲页；VACUUM 不能在事务内执行，
        // 因此放在所有步骤提交之后。代价：一次全库重写（一次性成本，可接受）。
        sess.conn.execAll("VACUUM;") catch |e| {
            // VACUUM 失败不影响迁移正确性（只是文件偏大）
            Log.warn(.db, "迁移后 VACUUM 失败（不影响数据）: {s}", .{@errorName(e)});
        };
    }

    /// 最近一次迁移备份的路径（供启动失败时向用户展示"从哪恢复"）。
    var g_last_backup: struct { buf: [512]u8 = undefined, len: usize = 0 } = .{};

    fn recordLastBackup(path: []const u8) void {
        const n = @min(path.len, g_last_backup.buf.len);
        @memcpy(g_last_backup.buf[0..n], path[0..n]);
        g_last_backup.len = n;
    }

    /// 迁移失败时用于提示的备份路径（无则空串）
    pub fn lastMigrateBackup() []const u8 {
        return g_last_backup.buf[0..g_last_backup.len];
    }

    /// 迁移类错误（含备份保留语义）：供 UI 区分"迁移失败"与"其他打开失败"。
    /// 说明：迁移内部的任意 SQL 错误也会原样返回（isMigrationError 判断的是一组
    /// 可识别的迁移错误 + 标志位，而不是穷举 SQL 错误）。
    var g_migrating: bool = false;

    pub fn isMigrationError(e: anyerror) bool {
        return switch (e) {
            error.NoMigrationPath, error.BackupFailed, error.TooManyBackups, error.RenameFailed => true,
            else => g_migrating, // 迁移过程中抛出的其他错误（如 SQL 错误）
        };
    }

    /// 迁移前整库备份：`<base>.v{old}.bak.db`（冲突时加序号）；
    /// 侧车（-wal/-shm）一并复制（WAL 里可能有未 checkpoint 的数据）。
    /// 只复制、不移动——原库原地不动，失败也不影响它。
    fn backupBeforeMigrate(
        allocator: Allocator,
        io: Io,
        filename: [:0]const u8,
        old_version: i64,
    ) ![]u8 {
        const dir = Io.Dir.cwd();
        // 备份放在数据库所在目录（filename 可能带目录，如 `-db data/skynet.db`）；
        // 用完整路径拼接，避免备份意外落到 cwd。
        var target: []u8 = undefined;
        var n: usize = 0;
        while (n < 100) : (n += 1) {
            const candidate = if (n == 0)
                try std.fmt.allocPrint(allocator, "{s}.v{d}.bak.db", .{ filename, old_version })
            else
                try std.fmt.allocPrint(allocator, "{s}.v{d}.bak.{d}.db", .{ filename, old_version, n + 1 });
            const taken = blk: {
                dir.access(io, candidate, .{}) catch break :blk false;
                break :blk true;
            };
            if (!taken) {
                target = candidate;
                break;
            }
            allocator.free(candidate);
        } else return error.TooManyBackups;
        errdefer allocator.free(target);

        dir.copyFile(filename, dir, target, io, .{}) catch return error.BackupFailed;
        const suffixes = [_][]const u8{ "-wal", "-shm" };
        for (suffixes) |suf| {
            var src_buf: [4096]u8 = undefined;
            const src = std.fmt.bufPrint(&src_buf, "{s}{s}", .{ filename, suf }) catch continue;
            dir.access(io, src, .{}) catch continue;
            var dst_buf: [4096]u8 = undefined;
            const dst = std.fmt.bufPrint(&dst_buf, "{s}{s}", .{ target, suf }) catch continue;
            dir.copyFile(src, dir, dst, io, .{}) catch {};
        }
        return target;
    }

    /// v7 → v8：加 `message.folded`（工具输出折叠仅面向 AI），并**彻底移除** `tool_full` 列。
    /// 存量已折叠行（content=stub、tool_full=全文）：先把全文还原回 content、置 folded=1，
    /// 再 DROP 列——不留任何冗余副本（DB 里工具输出只存一份）。
    fn migrateV7ToV8(sess: *fr.Session) !void {
        try sess.conn.execAll("ALTER TABLE \"message\" ADD COLUMN folded INTEGER NOT NULL DEFAULT 0;");
        try sess.conn.execAll(
            "UPDATE \"message\" SET content = tool_full, folded = 1 WHERE tool_full <> '' AND role = 'tool';",
        );
        // SQLite 3.35+ 支持 DROP COLUMN（本仓库捆绑 3.53）。
        // 注意：DROP COLUMN 留下的空闲页由 migrateIfNeeded 在事务外 VACUUM 回收。
        try sess.conn.execAll("ALTER TABLE \"message\" DROP COLUMN tool_full;");
    }

    /// v8 → v9：加懒加载显示的元数据列（disp_kind/disp_bytes/disp_lines/has_reasoning）。
    ///
    /// 回填策略：
    /// - 先 DROP FTS 的 UPDATE 触发器——否则 16k 行 UPDATE 会逐行重索引 content
    ///   （content 并未改变，FTS 无需更新；迁移结束后由 schema 语句重建触发器）；
    /// - 纯 SQL 回填：
    ///   disp_kind：tool 行按 tool_name（bash/edit→块、其余→调用行），其他行=文本；
    ///   disp_bytes/disp_lines：显示正文（tool 错误=content、tool_display 非空用它、否则 content）；
    ///   has_reasoning：reasoning 非空。
    /// - 覆盖索引 idx_message_meta 由 migrateIfNeeded 尾部的 schema 语句创建。
    fn migrateV8ToV9(sess: *fr.Session) !void {
        try sess.conn.execAll(
            "ALTER TABLE \"message\" ADD COLUMN disp_kind INTEGER NOT NULL DEFAULT 0;" ++
                "ALTER TABLE \"message\" ADD COLUMN disp_bytes INTEGER NOT NULL DEFAULT 0;" ++
                "ALTER TABLE \"message\" ADD COLUMN disp_lines INTEGER NOT NULL DEFAULT 0;" ++
                "ALTER TABLE \"message\" ADD COLUMN has_reasoning INTEGER NOT NULL DEFAULT 0;",
        );
        try sess.conn.execAll("DROP TRIGGER IF EXISTS \"message_au\";");
        // 注意：LENGTH() 对 TEXT 返回字符数；字节数需 CAST AS BLOB（与 Zig 侧 body.len 一致）
        try sess.conn.execAll(
            \\UPDATE "message" SET
            \\  disp_kind = CASE
            \\    WHEN role = 'tool' AND tool_name IN ('bash','edit') THEN CASE tool_name WHEN 'bash' THEN 2 ELSE 3 END
            \\    WHEN role = 'tool' THEN 1
            \\    ELSE 0 END,
            \\  has_reasoning = CASE WHEN LENGTH(reasoning) > 0 THEN 1 ELSE 0 END;
        );
        try sess.conn.execAll(
            \\UPDATE "message" SET
            \\  disp_bytes = LENGTH(CAST(CASE WHEN role = 'tool' AND is_error = 0 AND tool_display <> '' THEN tool_display ELSE content END AS BLOB)),
            \\  disp_lines = CASE WHEN LENGTH(CASE WHEN role = 'tool' AND is_error = 0 AND tool_display <> '' THEN tool_display ELSE content END) = 0
            \\    THEN 0
            \\    ELSE LENGTH(CASE WHEN role = 'tool' AND is_error = 0 AND tool_display <> '' THEN tool_display ELSE content END) -
            \\         LENGTH(REPLACE(CASE WHEN role = 'tool' AND is_error = 0 AND tool_display <> '' THEN tool_display ELSE content END, char(10), '')) + 1
            \\    END;
        );
    }

    pub fn deinit(self: *Db) void {
        if (self.path.len > 0) self.allocator.free(self.path);
        self.sess.deinit();
    }

    /// v9 → v10：会话工作目录列（工具 cwd 基准；空 = 程序启动目录）。
    /// 纯加列，无需回填（空串即默认语义）。
    fn migrateV9ToV10(sess: *fr.Session) !void {
        try sess.conn.execAll(
            "ALTER TABLE \"session\" ADD COLUMN work_dir TEXT NOT NULL DEFAULT '';",
        );
    }

    fn now(self: *Db) i64 {
        return std.Io.Timestamp.now(self.io, .real).toSeconds();
    }

    /// 创建新会话，返回自增 id
    pub fn createSession(self: *Db, title: []const u8) !i64 {
        const ts = self.now();
        try self.sess.exec(
            "INSERT INTO \"session\" (title, created_at, last_active_at) VALUES (?, ?, ?)",
            .{ title, ts, ts },
        );
        return try self.sess.conn.lastInsertRowId();
    }

    /// 最近一次活跃的会话（按 last_active_at；不能按 id 最大——CLI/测试新建的
    /// 会话 id 更大但可能很久未用，会导致启动时恢复错会话）
    pub fn latestSession(self: *Db) !?SessionInfo {
        const rows = try self.sess.raw(
            "SELECT id, title, created_at, last_active_at, work_dir FROM \"session\"",
            .{},
        ).orderBy("last_active_at DESC, id DESC").limit(1).fetchAll(SessionInfo);
        if (rows.len == 0) return null;
        return rows[0];
    }

    /// 标记会话为"最近访问"（打开/切换会话时调用；错开同秒创建时的排序）
    pub fn touchSession(self: *Db, session_id: i64) !void {
        try self.sess.exec("UPDATE \"session\" SET last_active_at = ? WHERE id = ?", .{ self.now(), session_id });
    }

    /// 会话是否存在
    pub fn sessionExists(self: *Db, session_id: i64) !bool {
        const Count = struct { n: i64 = 0 };
        const rows = try self.sess.raw(
            "SELECT COUNT(*) AS n FROM \"session\" WHERE id = ?",
            .{session_id},
        ).fetchAll(Count);
        return rows.len > 0 and rows[0].n > 0;
    }

    /// 单个会话信息（不存在返回 null）
    pub fn sessionInfo(self: *Db, session_id: i64) !?SessionInfo {
        const rows = try self.sess.raw(
            "SELECT id, title, created_at, last_active_at, work_dir FROM \"session\" WHERE id = ?",
            .{session_id},
        ).fetchAll(SessionInfo);
        if (rows.len == 0) return null;
        return rows[0];
    }

    /// 最后一条带真实 usage 的 assistant 行（上下文占用播种用；
    /// 走 db_query 临时 arena，加载时调用一次，结果由调用方在 history 里按 db_id 定位）。
    /// 返回 model/provider：锚点新鲜度键用（模型切换后旧锚点口径不可比）。
    /// 返回 null = 该会话从未有过真实 usage（新建/全部被压缩出历史）。
    pub fn lastUsageRow(self: *Db, allocator: Allocator, session_id: i64) !?struct { db_id: i64, input_tokens: i64, cached_tokens: i64, output_tokens: i64, model: []const u8, provider: []const u8 } {
        const Row = struct { id: i64 = 0, input_tokens: i64 = 0, cached_tokens: i64 = 0, output_tokens: i64 = 0, model: []const u8 = "", provider: []const u8 = "" };
        const rows = try db_query.queryAll1(
            &self.sess,
            allocator,
            Row,
            "SELECT id, input_tokens, cached_tokens, output_tokens, model, provider FROM \"message\" " ++
                "WHERE session_id = ? AND role = 'assistant' AND input_tokens > 0 ORDER BY id DESC LIMIT 1",
            session_id,
        );
        if (rows.len == 0) return null;
        return .{
            .db_id = rows[0].id,
            .input_tokens = rows[0].input_tokens,
            .cached_tokens = rows[0].cached_tokens,
            .output_tokens = rows[0].output_tokens,
            .model = rows[0].model,
            .provider = rows[0].provider,
        };
    }

    /// SQLite data_version：其他连接提交后会变化（用于发现外部写入）
    pub fn dataVersion(self: *Db) !i64 {
        // 走 db_query 路径（临时 arena）：本函数被主循环每 500ms 轮询一次，
        // 若走 fridge 的 session arena 会持续泄漏（实测 ~2.9KB/次）
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const Row = struct { data_version: i64 = 0 };
        const rows = try db_query.queryAll0(&self.sess, scratch.allocator(), Row, "SELECT data_version FROM pragma_data_version");
        return if (rows.len > 0) rows[0].data_version else 0;
    }

    /// 消息行的完整列清单（多处查询共用，避免改动时遗漏）
    const message_cols = "id, session_id, role, content, model, provider, created_at, reasoning, reasoning_ms, tool_calls, tool_call_id, tool_name, tool_display, is_error, input_tokens, cached_tokens, output_tokens, folded, disp_kind, disp_bytes, disp_lines, has_reasoning";

    /// 显示元数据（insertMessage 内部计算；schema v9）。
    const DisplayMeta = struct {
        kind: i64 = 0,
        bytes: i64 = 0,
        lines: i64 = 0,
        has_reasoning: i64 = 0,
    };

    /// 根据行内容计算显示元数据（懒加载显示的行高估算用）。
    /// 定义必须与 main.zig 的物化/reloadMessage 一致：
    /// - tool 行：错误 → content；有 tool_display（edit diff）→ 用它；否则 content
    /// - 其他行：content
    /// 行数 = 换行数 + 1（空内容为 0），字节数按 UTF-8 字节数。
    fn computeDisplayMeta(msg: NewMessage) DisplayMeta {
        var kind: i64 = 0;
        if (std.mem.eql(u8, msg.role, "tool")) {
            if (std.mem.eql(u8, msg.tool_name, "shell") or std.mem.eql(u8, msg.tool_name, "bash")) {
                kind = 2;
            } else if (std.mem.eql(u8, msg.tool_name, "edit")) {
                kind = 3;
            } else {
                kind = 1;
            }
        }
        const body: []const u8 = if (kind != 0 and msg.is_error == 0 and msg.tool_display.len > 0)
            msg.tool_display
        else
            msg.content;
        return .{
            .kind = kind,
            .bytes = @intCast(body.len),
            .lines = if (body.len == 0) 0 else countLines(body),
            .has_reasoning = if (msg.reasoning.len > 0) 1 else 0,
        };
    }

    fn countLines(s: []const u8) i64 {
        var n: i64 = 1;
        for (s) |c| {
            if (c == '\n') n += 1;
        }
        return n;
    }

    pub fn loadMessagesAfter(self: *Db, session_id: i64, after_id: i64) ![]const MessageRow {
        return try self.sess.raw(
            "SELECT " ++ message_cols ++ " FROM \"message\"",
            .{},
        ).where("session_id = ? AND id > ?", .{ session_id, after_id }).orderBy("id").fetchAll(MessageRow);
    }

    /// 同 `loadMessagesAfter`，但结果与参数都分配在调用者的 allocator
    /// （临时 arena 用完即释放；不走 fridge 的 session arena，避免长驻进程累积）
    pub fn loadMessagesAfterWith(self: *Db, allocator: Allocator, session_id: i64, after_id: i64) ![]const MessageRow {
        return db_query.queryAll2(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? AND id > ? ORDER BY id",
            session_id,
            after_id,
        );
    }

    /// 加载 id 严格大于 after_id 的最近 limit 条消息（按 id **升序**）。
    /// 窗口裁剪后向下滚动时按需回拉更晚的历史（尾部）。
    /// 实现：降序取 limit 条再在调用方反转，或直接子查询；这里用子查询保持升序。
    pub fn loadMessagesAfterLimited(self: *Db, allocator: Allocator, session_id: i64, after_id: i64, limit: usize) ![]const MessageRow {
        return db_query.queryAll3(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? AND id > ? ORDER BY id LIMIT ?",
            session_id,
            after_id,
            @as(i64, @intCast(limit)),
        );
    }

    /// 写入一条压缩 checkpoint（summary_message_id 指向 role='summary' 的消息行）
    pub fn insertCompaction(
        self: *Db,
        session_id: i64,
        summary: []const u8,
        summary_message_id: i64,
        tail_start_id: i64,
        tokens_before: i64,
        model: []const u8,
    ) !i64 {
        try self.sess.exec(
            "INSERT INTO \"compaction\" (session_id, created_at, summary, summary_message_id, tail_start_id, tokens_before, model) VALUES (?, ?, ?, ?, ?, ?, ?)",
            .{ session_id, self.now(), summary, summary_message_id, tail_start_id, tokens_before, model },
        );
        return try self.sess.conn.lastInsertRowId();
    }

    /// 最近一次压缩 checkpoint（无则 null）
    pub fn latestCompaction(self: *Db, session_id: i64) !?CompactionRow {
        const rows = try self.sess.raw(
            "SELECT id, session_id, created_at, summary, summary_message_id, tail_start_id, tokens_before, model FROM \"compaction\"",
            .{},
        ).where("session_id = ?", .{session_id}).orderBy("id DESC").limit(1).fetchAll(CompactionRow);
        if (rows.len == 0) return null;
        return rows[0];
    }

    /// 列出会话的全部压缩 checkpoint（按 id 升序；结果归属调用者 allocator）。
    /// 重载显示用：每条摘要行按各自的压缩元数据（tokens_before 等）渲染。
    pub fn listCompactions(self: *Db, allocator: Allocator, session_id: i64) ![]const CompactionRow {
        return db_query.queryAll1(
            &self.sess,
            allocator,
            CompactionRow,
            "SELECT id, session_id, created_at, summary, summary_message_id, tail_start_id, tokens_before, model FROM \"compaction\" WHERE session_id = ? ORDER BY id",
            session_id,
        );
    }

    /// 会话列表（按最近活跃排序，含消息数）
    pub fn listSessions(self: *Db) ![]const SessionListRow {
        return try self.sess.raw(
            "SELECT s.id, s.title, s.created_at, s.last_active_at, COUNT(m.id) AS msg_count " ++
                "FROM \"session\" s LEFT JOIN \"message\" m ON m.session_id = s.id " ++
                "GROUP BY s.id",
            .{},
        ).orderBy("s.last_active_at DESC, s.id DESC").fetchAll(SessionListRow);
    }

    /// 删除会话及其全部消息（显式先删消息，保证 FTS 索引由触发器正确清理）
    pub fn deleteSession(self: *Db, session_id: i64) !void {
        try self.sess.exec("DELETE FROM \"message\" WHERE session_id = ?", .{session_id});
        try self.sess.exec("DELETE FROM \"session\" WHERE id = ?", .{session_id});
    }

    /// 插入一条消息，返回消息 id。
    /// 显示元数据（disp_*）由本函数根据行内容**统一计算**（schema v9；懒加载显示用），
    /// 调用方无需（也不应）手工传入——避免各处格式漂移。
    pub fn insertMessage(self: *Db, msg: NewMessage) !i64 {
        const ts = self.now();
        const disp = computeDisplayMeta(msg);
        try self.sess.exec(
            "INSERT INTO \"message\" (session_id, role, content, model, provider, created_at, reasoning, reasoning_ms, tool_calls, tool_call_id, tool_name, tool_display, is_error, input_tokens, cached_tokens, output_tokens, folded, disp_kind, disp_bytes, disp_lines, has_reasoning) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            .{
                msg.session_id,
                msg.role,
                msg.content,
                msg.model,
                msg.provider,
                ts,
                msg.reasoning,
                msg.reasoning_ms,
                msg.tool_calls,
                msg.tool_call_id,
                msg.tool_name,
                msg.tool_display,
                msg.is_error,
                msg.input_tokens,
                msg.cached_tokens,
                msg.output_tokens,
                msg.folded,
                disp.kind,
                disp.bytes,
                disp.lines,
                disp.has_reasoning,
            },
        );
        const id = try self.sess.conn.lastInsertRowId();
        try self.sess.exec("UPDATE \"session\" SET last_active_at = ? WHERE id = ?", .{ ts, msg.session_id });
        return id;
    }

    /// 折叠一条工具结果（**仅面向 AI**）：置 folded = 1，content 保持全文不动。
    /// 已折叠过（folded 非空）时不覆盖。发给模型时由调用方生成 stub。
    pub fn foldToolMessage(self: *Db, id: i64) !void {
        try self.sess.exec(
            "UPDATE \"message\" SET folded = 1 WHERE id = ? AND folded = 0",
            .{id},
        );
    }

    /// 加载指定会话的全部消息（按时间顺序）
    pub fn loadMessages(self: *Db, session_id: i64) ![]const MessageRow {
        return try self.sess.raw(
            "SELECT " ++ message_cols ++ " FROM \"message\"",
            .{},
        ).where("session_id = ?", .{session_id}).orderBy("id").fetchAll(MessageRow);
    }

    /// 同上，但结果与参数都分配在调用者提供的 allocator（而非 session arena）。
    /// 调用方可用临时 arena 承接大结果集并在处理完后整体释放，
    /// 避免大批消息永久滞留在 session arena（长会话内存治理）。
    pub fn loadMessagesWith(self: *Db, allocator: Allocator, session_id: i64) ![]const MessageRow {
        return db_query.queryAll1(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? ORDER BY id",
            session_id,
        );
    }

    /// 加载 id 落在 [lo, hi] 区间（含端点）的消息，按 id 升序。
    /// 窗口化加载用：按滚动位置加载一段，而不是整个会话。
    pub fn loadMessagesRange(self: *Db, allocator: Allocator, session_id: i64, lo_id: i64, hi_id: i64) ![]const MessageRow {
        return db_query.queryAll3(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? AND id >= ? AND id <= ? ORDER BY id",
            session_id,
            lo_id,
            hi_id,
        );
    }

    /// 按主键加载单条消息（校验 session_id 归属）。走主键索引，不扫表。
    pub fn loadMessageById(self: *Db, allocator: Allocator, session_id: i64, id: i64) !?MessageRow {
        const rows = try db_query.queryAll2(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE id = ? AND session_id = ? LIMIT 1",
            id,
            session_id,
        );
        if (rows.len == 0) return null;
        return rows[0];
    }

    /// 加载某会话的全部 role='summary' 消息行（摘要行在压缩区；通常 0~几条）。
    /// 走 compaction 表取 summary_message_id 后按主键取行，避免按 role 扫全会话消息
    /// （曾因 `WHERE session_id=? AND role='summary'` 无索引导致 83k 行全表回表）。
    pub fn loadSummaryRows(self: *Db, allocator: Allocator, session_id: i64) ![]const MessageRow {
        return db_query.queryAll2(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? AND id IN " ++
                "(SELECT summary_message_id FROM \"compaction\" WHERE session_id = ? AND summary_message_id <> 0) ORDER BY id",
            session_id,
            session_id,
        );
    }

    /// 会话消息总数（走覆盖索引，不碰内容页；用于加载时估算 trimmed_above）。
    pub fn countMessages(self: *Db, allocator: Allocator, session_id: i64) !i64 {
        const Row = struct { n: i64 = 0 };
        const rows = try db_query.queryAll1(
            &self.sess,
            allocator,
            Row,
            "SELECT COUNT(*) AS n FROM \"message\" WHERE session_id = ?",
            session_id,
        );
        return if (rows.len > 0) rows[0].n else 0;
    }

    /// 尾部最近 limit 条显示元数据（升序返回）。加载时只读尾部，
    /// 其余由滚动回拉（真正与会话规模无关）。
    pub fn loadDisplayMetaTail(self: *Db, allocator: Allocator, session_id: i64, limit: usize) ![]const DisplayMetaRow {
        const rows = try db_query.queryAll2(
            &self.sess,
            allocator,
            DisplayMetaRow,
            "SELECT id, role, disp_kind, is_error, reasoning_ms, disp_bytes, disp_lines, has_reasoning " ++
                "FROM \"message\" WHERE session_id = ? ORDER BY id DESC LIMIT ?",
            session_id,
            @as(i64, @intCast(limit)),
        );
        std.mem.reverse(DisplayMetaRow, @constCast(rows));
        return rows;
    }

    /// 加载 id 严格小于 before_id 的最近 limit 条消息（按 id **降序**，调用方通常再反转）。
    /// 窗口裁剪后向上滚动时按需回拉更早的历史。
    pub fn loadMessagesBefore(self: *Db, allocator: Allocator, session_id: i64, before_id: i64, limit: usize) ![]const MessageRow {
        return db_query.queryAll3(
            &self.sess,
            allocator,
            MessageRow,
            "SELECT " ++ message_cols ++ " FROM \"message\" WHERE session_id = ? AND id < ? ORDER BY id DESC LIMIT ?",
            session_id,
            before_id,
            @as(i64, @intCast(limit)),
        );
    }

    /// 按 summary_message_id 查压缩记录（回拉摘要行时重建黄色标题用）
    pub fn findCompactionBySummary(self: *Db, allocator: Allocator, session_id: i64, summary_message_id: i64) !?CompactionRow {
        const rows = try db_query.queryAll2(
            &self.sess,
            allocator,
            CompactionRow,
            "SELECT id, session_id, created_at, summary, summary_message_id, tail_start_id, tokens_before, model " ++
                "FROM \"compaction\" WHERE session_id = ? AND summary_message_id = ? LIMIT 1",
            session_id,
            summary_message_id,
        );
        if (rows.len == 0) return null;
        return rows[0];
    }

    /// id < before_id 的消息条数（压缩标题的"已摘要 N 条"用）
    pub fn countMessagesBefore(self: *Db, allocator: Allocator, session_id: i64, before_id: i64) !i64 {
        const Row = struct { n: i64 = 0 };
        const rows = try db_query.queryAll2(
            &self.sess,
            allocator,
            Row,
            "SELECT COUNT(*) AS n FROM \"message\" WHERE session_id = ? AND id < ?",
            session_id,
            before_id,
        );
        return if (rows.len > 0) rows[0].n else 0;
    }

    /// 从 from_id 起（含）向前（id 递减）找最近的、带 tool_calls 的 assistant 行。
    /// 懒加载物化工具行时反查调用参数（生成块标题/调用行）用；通常 1~5 行内命中。
    /// 返回 null 表示没有（数据异常/裁剪）。结果归属 allocator。
    pub fn findPrevAssistantToolCalls(self: *Db, allocator: Allocator, session_id: i64, from_id: i64) !?struct { id: i64, tool_calls: []const u8 } {
        const Row = struct { id: i64 = 0, tool_calls: []const u8 = "" };
        const rows = try db_query.queryAll2(
            &self.sess,
            allocator,
            Row,
            "SELECT id, tool_calls FROM \"message\" WHERE session_id = ? AND id <= ? AND role = 'assistant' AND tool_calls <> '' ORDER BY id DESC LIMIT 1",
            session_id,
            from_id,
        );
        if (rows.len == 0) return null;
        return .{ .id = rows[0].id, .tool_calls = rows[0].tool_calls };
    }

    /// 会话标题为空时，用首条用户消息设置标题
    pub fn maybeSetSessionTitle(self: *Db, session_id: i64, content: []const u8) !void {
        const title = titleFromContent(content);
        if (title.len == 0) return;
        try self.sess.exec(
            "UPDATE \"session\" SET title = ? WHERE id = ? AND title = ''",
            .{ title, session_id },
        );
    }

    /// 重命名会话（直接覆盖标题，不做空标题保护；空标题由 UI 层决定是否允许）
    pub fn setSessionTitle(self: *Db, session_id: i64, title: []const u8) !void {
        try self.sess.exec(
            "UPDATE \"session\" SET title = ? WHERE id = ?",
            .{ title, session_id },
        );
    }

    /// 设置会话工作目录（空串 = 回到启动目录语义）
    pub fn setSessionWorkDir(self: *Db, session_id: i64, work_dir: []const u8) !void {
        try self.sess.exec(
            "UPDATE \"session\" SET work_dir = ? WHERE id = ?",
            .{ work_dir, session_id },
        );
    }
};

/// 从消息内容截取会话标题（最多 30 个字符，遇换行截止）
pub fn titleFromContent(content: []const u8) []const u8 {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < content.len and chars < 30) {
        if (content[i] == '\n') break;
        const len = std.unicode.utf8ByteSequenceLength(content[i]) catch 1;
        if (i + len > content.len) break;
        i += len;
        chars += 1;
    }
    return content[0..i];
}

// ── 测试 ──

const testing = std.testing;

fn testIo(threaded: *std.Io.Threaded) Io {
    threaded.* = .init(testing.allocator, .{});
    return threaded.io();
}

test "titleFromContent: 截断、换行、中文" {
    try testing.expectEqualStrings("hello", titleFromContent("hello\nworld"));
    try testing.expectEqualStrings("", titleFromContent("\n"));
    try testing.expectEqualStrings("hello", titleFromContent("hello"));

    // 超过 30 字符截断（ASCII）
    const long = "0123456789012345678901234567890123456789";
    try testing.expectEqualStrings("012345678901234567890123456789", titleFromContent(long));

    // 中文按字符数截断（每字 3 字节）
    const cjk = "中文中文中文中文中文中文中文中文中文中文中文中文中文中文中文中文";
    try testing.expectEqual(@as(usize, 30 * 3), titleFromContent(cjk).len);
}

test "db: 会话与消息生命周期" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    var db = try Db.openFile(testing.allocator, io, ":memory:");
    defer db.deinit();

    // 空库
    try testing.expect((try db.latestSession()) == null);

    // 建会话 + 消息
    const sid = try db.createSession("");
    _ = try db.insertMessage(.{ .session_id = sid, .role = "user", .content = "You are helpful" });
    _ = try db.insertMessage(.{ .session_id = sid, .role = "user", .content = "帮我写个 Zig 函数" });
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "好的，这是示例",
        .model = "test-model",
        .provider = "test-provider",
        .reasoning = "先想一下再回答",
        .reasoning_ms = 1500,
    });
    // 工具交互：assistant 带 tool_calls + tool 结果
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "assistant",
        .content = "",
        .tool_calls = "[{\"id\":\"call_1\",\"name\":\"ls\",\"arguments\":\"{\\\"path\\\":\\\".\\\"}\"}]",
    });
    _ = try db.insertMessage(.{
        .session_id = sid,
        .role = "tool",
        .content = "src/\n",
        .tool_call_id = "call_1",
        .tool_name = "edit",
        .tool_display = "    1 - old\n    1 + new",
        .is_error = 1,
    });
    try db.maybeSetSessionTitle(sid, "帮我写个 Zig 函数");

    // 最近会话与标题
    const s = (try db.latestSession()).?;
    try testing.expectEqual(sid, s.id);
    try testing.expectEqualStrings("帮我写个 Zig 函数", s.title);

    // 消息顺序与字段
    const msgs = try db.loadMessages(sid);
    try testing.expectEqual(@as(usize, 5), msgs.len);
    try testing.expectEqualStrings("user", msgs[1].role);
    try testing.expectEqualStrings("test-model", msgs[2].model);
    try testing.expectEqualStrings("test-provider", msgs[2].provider);
    try testing.expectEqualStrings("先想一下再回答", msgs[2].reasoning);
    try testing.expectEqual(@as(i64, 1500), msgs[2].reasoning_ms);
    try testing.expectEqualStrings("", msgs[1].reasoning);
    try testing.expectEqual(@as(i64, 0), msgs[1].reasoning_ms);

    // 工具交互字段
    try testing.expectEqualStrings("assistant", msgs[3].role);
    try testing.expect(std.mem.indexOf(u8, msgs[3].tool_calls, "\"name\":\"ls\"") != null);
    try testing.expectEqualStrings("tool", msgs[4].role);
    try testing.expectEqualStrings("call_1", msgs[4].tool_call_id);
    try testing.expectEqualStrings("", msgs[3].tool_call_id);
    // 工具渲染字段往返
    try testing.expectEqualStrings("edit", msgs[4].tool_name);
    try testing.expectEqualStrings("    1 - old\n    1 + new", msgs[4].tool_display);
    try testing.expectEqual(@as(i64, 1), msgs[4].is_error);
    try testing.expectEqualStrings("", msgs[3].tool_name);

    // 标题只在为空时设置
    try db.maybeSetSessionTitle(sid, "不应覆盖");
    const s2 = (try db.latestSession()).?;
    try testing.expectEqualStrings("帮我写个 Zig 函数", s2.title);

    // 列表与消息计数
    const rows = try db.listSessions();
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(@as(i64, 5), rows[0].msg_count);
}

test "db: 删除会话清理消息与 FTS 索引" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    var db = try Db.openFile(testing.allocator, io, ":memory:");
    defer db.deinit();

    const s1 = try db.createSession("");
    _ = try db.insertMessage(.{ .session_id = s1, .role = "user", .content = "被删除会话关键词：苹果香蕉" });
    const s2 = try db.createSession("");
    _ = try db.insertMessage(.{ .session_id = s2, .role = "user", .content = "保留会话关键词：橘子西瓜" });

    try db.deleteSession(s1);

    // 会话与消息移除
    try testing.expectEqual(@as(usize, 0), (try db.loadMessages(s1)).len);
    const rows = try db.listSessions();
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(s2, rows[0].id);

    // FTS 外部内容索引完整性
    try db.sess.exec("INSERT INTO \"message_fts\"(\"message_fts\") VALUES('integrity-check')", .{});

    const Hit = struct { id: i64 };
    const old_hits = try db.sess.raw(
        "SELECT m.id FROM \"message_fts\" f JOIN \"message\" m ON m.id = f.rowid",
        .{},
    ).where("f.content LIKE ?", .{"%苹果香蕉%"}).fetchAll(Hit);
    try testing.expectEqual(@as(usize, 0), old_hits.len);

    const new_hits = try db.sess.raw(
        "SELECT m.id FROM \"message_fts\" f JOIN \"message\" m ON m.id = f.rowid",
        .{},
    ).where("f.content LIKE ?", .{"%橘子西瓜%"}).fetchAll(Hit);
    try testing.expectEqual(@as(usize, 1), new_hits.len);
}

test "db: 文件持久化（重开恢复）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path = "skynet_test.db";
    dir.deleteFile(io, path) catch {};
    dir.deleteFile(io, "skynet_test.db-wal") catch {};
    dir.deleteFile(io, "skynet_test.db-shm") catch {};
    defer {
        dir.deleteFile(io, path) catch {};
        dir.deleteFile(io, "skynet_test.db-wal") catch {};
        dir.deleteFile(io, "skynet_test.db-shm") catch {};
    }

    var sid: i64 = 0;
    {
        var db = try Db.openFile(testing.allocator, io, path);
        defer db.deinit();
        sid = try db.createSession("");
        _ = try db.insertMessage(.{ .session_id = sid, .role = "user", .content = "持久化测试" });
    }
    {
        var db = try Db.openFile(testing.allocator, io, path);
        defer db.deinit();
        const s = (try db.latestSession()).?;
        try testing.expectEqual(sid, s.id);
        try testing.expectEqual(@as(usize, 1), (try db.loadMessages(sid)).len);
    }
}

test "db: latestSession 按最近活跃（而非最大 id），touchSession 可改写排序" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path = "skynet_test_latest_session.db";
    dir.deleteFile(io, path) catch {};
    dir.deleteFile(io, "skynet_test_latest_session.db-wal") catch {};
    dir.deleteFile(io, "skynet_test_latest_session.db-shm") catch {};
    defer {
        dir.deleteFile(io, path) catch {};
        dir.deleteFile(io, "skynet_test_latest_session.db-wal") catch {};
        dir.deleteFile(io, "skynet_test_latest_session.db-shm") catch {};
    }

    var db = try Db.openFile(testing.allocator, io, path);
    defer db.deinit();

    // B 的 id 更大，但 A 更近活跃 → 应选中 A（旧实现按 id 最大会错误选中 B）
    const sid_a = try db.createSession("旧会话");
    const sid_b = try db.createSession("新但久未用");
    try db.sess.exec("UPDATE \"session\" SET last_active_at = ? WHERE id = ?", .{ 2000, sid_a });
    try db.sess.exec("UPDATE \"session\" SET last_active_at = ? WHERE id = ?", .{ 1000, sid_b });
    try testing.expectEqual(sid_a, (try db.latestSession()).?.id);

    // touch 后 B 变为最近访问（真实时间戳远大于测试值）
    try db.touchSession(sid_b);
    try testing.expectEqual(sid_b, (try db.latestSession()).?.id);

    // 访问会话列表的首位与 latestSession 一致
    try testing.expectEqual(sid_b, (try db.listSessions())[0].id);
}

test "db: 版本不一致时拒绝打开（不迁移、不重建；数据原样保留）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path = "skynet_test_v2.db";
    dir.deleteFile(io, path) catch {};
    dir.deleteFile(io, "skynet_test_v2.db-wal") catch {};
    dir.deleteFile(io, "skynet_test_v2.db-shm") catch {};
    defer {
        dir.deleteFile(io, path) catch {};
        dir.deleteFile(io, "skynet_test_v2.db-wal") catch {};
        dir.deleteFile(io, "skynet_test_v2.db-shm") catch {};
    }

    // 手工构造旧版本库（带数据）
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        try sess.conn.execAll(
            \\CREATE TABLE "session" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  title TEXT NOT NULL DEFAULT '',
            \\  created_at INTEGER NOT NULL,
            \\  last_active_at INTEGER NOT NULL
            \\);
            \\CREATE TABLE "message" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  session_id INTEGER NOT NULL,
            \\  role TEXT NOT NULL,
            \\  content TEXT NOT NULL,
            \\  created_at INTEGER NOT NULL
            \\);
            \\PRAGMA user_version = 1;
        );
        try sess.exec("INSERT INTO \"session\" (title, created_at, last_active_at) VALUES ('旧会话', 1, 1)", .{});
        try sess.exec("INSERT INTO \"message\" (session_id, role, content, created_at) VALUES (1, 'user', '旧消息', 1)", .{});
    }

    // 打开被拒绝：明确报错（不是静默重建）
    try testing.expectError(error.SchemaVersionMismatch, Db.openFile(testing.allocator, io, path));

    // 文件原样保留：版本号与数据一个字节都没动
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        const Msg = struct { content: []const u8 = "" };
        const msgs = try sess.raw("SELECT content FROM \"message\" WHERE id = 1", .{}).fetchAll(Msg);
        try testing.expectEqual(@as(usize, 1), msgs.len);
        try testing.expectEqualStrings("旧消息", msgs[0].content);
        const Ver = struct { user_version: i64 = 0 };
        const ver = try sess.raw("SELECT user_version FROM pragma_user_version", .{}).fetchAll(Ver);
        try testing.expectEqual(@as(i64, 1), ver[0].user_version);
    }
}

test "db: v7 → v8 迁移（加 folded 列 + 还原 stub 为全文 + 备份）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path: [:0]const u8 = "skynet_test_migrate_v8.db";
    const cleanup = [_][]const u8{
        "skynet_test_migrate_v8.db",
        "skynet_test_migrate_v8.db-wal",
        "skynet_test_migrate_v8.db-shm",
        "skynet_test_migrate_v8.db.v7.bak.db",
        "skynet_test_migrate_v8.db.v7.bak.db-wal",
        "skynet_test_migrate_v8.db.v7.bak.db-shm",
    };
    for (cleanup) |f| dir.deleteFile(io, f) catch {};
    defer for (cleanup) |f| dir.deleteFile(io, f) catch {};

    // 手工构造 v7 库：无 folded 列；一条已折叠行（content=stub、tool_full=全文）
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        try sess.conn.execAll(
            \\CREATE TABLE "session" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  title TEXT NOT NULL DEFAULT '',
            \\  created_at INTEGER NOT NULL,
            \\  last_active_at INTEGER NOT NULL
            \\);
            \\CREATE TABLE "message" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  session_id INTEGER NOT NULL,
            \\  role TEXT NOT NULL,
            \\  content TEXT NOT NULL,
            \\  model TEXT NOT NULL DEFAULT '',
            \\  provider TEXT NOT NULL DEFAULT '',
            \\  created_at INTEGER NOT NULL,
            \\  reasoning TEXT NOT NULL DEFAULT '',
            \\  reasoning_ms INTEGER NOT NULL DEFAULT 0,
            \\  tool_calls TEXT NOT NULL DEFAULT '',
            \\  tool_call_id TEXT NOT NULL DEFAULT '',
            \\  tool_name TEXT NOT NULL DEFAULT '',
            \\  tool_display TEXT NOT NULL DEFAULT '',
            \\  tool_full TEXT NOT NULL DEFAULT '',
            \\  is_error INTEGER NOT NULL DEFAULT 0,
            \\  input_tokens INTEGER NOT NULL DEFAULT 0,
            \\  cached_tokens INTEGER NOT NULL DEFAULT 0,
            \\  output_tokens INTEGER NOT NULL DEFAULT 0
            \\);
            \\PRAGMA user_version = 7;
        );
        try sess.exec("INSERT INTO \"session\" (title, created_at, last_active_at) VALUES ('旧会话', 1, 1)", .{});
        // 已折叠行（旧语义：content = stub，tool_full = 全文）
        try sess.exec("INSERT INTO \"message\" (session_id, role, content, tool_call_id, tool_name, tool_full, created_at) VALUES (1, 'tool', '[工具输出已折叠：bash 输出 7 字符。如需内容请重新调用该工具]', 'c1', 'bash', '真正全文内容', 1)", .{});
        // 未折叠行
        try sess.exec("INSERT INTO \"message\" (session_id, role, content, tool_call_id, tool_name, created_at) VALUES (1, 'tool', '未折叠全文', 'c2', 'read', 1)", .{});
    }

    // 打开：自动迁移（备份 + 加列 + 还原全文）
    {
        var db = try Db.openFile(testing.allocator, io, path);
        defer db.deinit();
        // 版本号与 schema 同事务写入：迁移链 v7 → v8 → v9 → v10
        {
            const Ver = struct { user_version: i64 = 0 };
            const ver = try db.sess.raw("SELECT user_version FROM pragma_user_version", .{}).fetchAll(Ver);
            try testing.expectEqual(@as(i64, 10), ver[0].user_version);
        }
        // v10：session.work_dir 列已添加（默认空串）
        {
            const Col = struct { name: []const u8 = "" };
            const cols = try db.sess.raw("SELECT name FROM pragma_table_info('session')", .{}).fetchAll(Col);
            var has_work_dir = false;
            for (cols) |c| {
                if (std.mem.eql(u8, c.name, "work_dir")) has_work_dir = true;
            }
            try testing.expect(has_work_dir);
        }
        // tool_full 列已被彻底移除（不留冗余副本）
        {
            const Col = struct { name: []const u8 = "" };
            const cols = try db.sess.raw("SELECT name FROM pragma_table_info('message')", .{}).fetchAll(Col);
            var has_tool_full = false;
            var has_folded = false;
            for (cols) |c| {
                if (std.mem.eql(u8, c.name, "tool_full")) has_tool_full = true;
                if (std.mem.eql(u8, c.name, "folded")) has_folded = true;
            }
            try testing.expect(!has_tool_full);
            try testing.expect(has_folded);
        }
        const rows = try db.loadMessages(1);
        try testing.expectEqual(@as(usize, 2), rows.len);
        // 已折叠行：content 还原为全文，folded = 1
        try testing.expectEqualStrings("真正全文内容", rows[0].content);
        try testing.expectEqual(@as(i64, 1), rows[0].folded);
        // 未折叠行：folded = 0
        try testing.expectEqualStrings("未折叠全文", rows[1].content);
        try testing.expectEqual(@as(i64, 0), rows[1].folded);
        // v9：显示元数据已回填（bash 块 = kind 2，read 调用行 = kind 1）
        try testing.expectEqual(@as(i64, 2), rows[0].disp_kind);
        try testing.expectEqual(@as(i64, 1), rows[1].disp_kind);
        try testing.expectEqual(@as(i64, 6 * 3), rows[0].disp_bytes); // “真正全文内容” 6 字
        try testing.expectEqual(@as(i64, 1), rows[0].disp_lines);
        try testing.expectEqual(@as(i64, 0), rows[0].has_reasoning);
    }

    // 备份文件存在且内容为迁移前状态（含旧 stub）
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = "skynet_test_migrate_v8.db.v7.bak.db",
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        const Msg = struct { content: []const u8 = "" };
        const msgs = try sess.raw("SELECT content FROM \"message\" WHERE id = 1", .{}).fetchAll(Msg);
        try testing.expectEqualStrings("[工具输出已折叠：bash 输出 7 字符。如需内容请重新调用该工具]", msgs[0].content);
        const Ver = struct { user_version: i64 = 0 };
        const ver = try sess.raw("SELECT user_version FROM pragma_user_version", .{}).fetchAll(Ver);
        try testing.expectEqual(@as(i64, 7), ver[0].user_version); // 备份保持旧版本
    }
}

test "db: 迁移步骤失败时不写版本号（原子性；可重试）" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path: [:0]const u8 = "skynet_test_migrate_atomic.db";
    const cleanup = [_][]const u8{
        "skynet_test_migrate_atomic.db",
        "skynet_test_migrate_atomic.db-wal",
        "skynet_test_migrate_atomic.db-shm",
        "skynet_test_migrate_atomic.db.v7.bak.db",
        "skynet_test_migrate_atomic.db.v7.bak.db-wal",
        "skynet_test_migrate_atomic.db.v7.bak.db-shm",
    };
    for (cleanup) |f| dir.deleteFile(io, f) catch {};
    defer for (cleanup) |f| dir.deleteFile(io, f) catch {};

    // 构造 v7 库，但**故意让迁移步骤失败**：预先创建 folded 列，
    // 使 migrateV7ToV8 的 ALTER TABLE 报 "duplicate column name"。
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        try sess.conn.execAll(
            \\CREATE TABLE "session" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  title TEXT NOT NULL DEFAULT '',
            \\  created_at INTEGER NOT NULL,
            \\  last_active_at INTEGER NOT NULL
            \\);
            \\CREATE TABLE "message" (
            \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\  session_id INTEGER NOT NULL,
            \\  role TEXT NOT NULL,
            \\  content TEXT NOT NULL,
            \\  created_at INTEGER NOT NULL,
            \\  folded INTEGER NOT NULL DEFAULT 0
            \\);
            \\PRAGMA user_version = 7;
        );
        try sess.exec("INSERT INTO \"session\" (title, created_at, last_active_at) VALUES ('旧会话', 1, 1)", .{});
    }

    // 打开应失败（迁移步骤报错），且**版本号保持 7**（未假装成功）
    try testing.expectError(error.DbError, Db.openFile(testing.allocator, io, path));

    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        const Ver = struct { user_version: i64 = 0 };
        const ver = try sess.raw("SELECT user_version FROM pragma_user_version", .{}).fetchAll(Ver);
        try testing.expectEqual(@as(i64, 7), ver[0].user_version); // 未被写成 8
        const Msg = struct { n: i64 = 0 };
        const n = try sess.raw("SELECT COUNT(*) AS n FROM \"session\"", .{}).fetchAll(Msg);
        try testing.expectEqual(@as(i64, 1), n[0].n); // 数据未丢
    }
    // 备份存在（失败后仍可手动恢复）
    dir.access(io, "skynet_test_migrate_atomic.db.v7.bak.db", .{}) catch {
        return error.TestUnexpectedResult;
    };
}

test "db: 旧库重命名（侧车搬迁、冲突编号、失败不变更）与只读版本探测" {
    var threaded: std.Io.Threaded = undefined;
    const io = testIo(&threaded);
    defer threaded.deinit();

    const dir = Io.Dir.cwd();
    const path: [:0]const u8 = "skynet_test_rename.db";
    const cleanup = [_][]const u8{
        "skynet_test_rename.db",
        "skynet_test_rename.db-wal",
        "skynet_test_rename.db-shm",
        "skynet_test_rename.db.old.db",
        "skynet_test_rename.db.old.db-wal",
        "skynet_test_rename.db.old.2.db",
    };
    for (cleanup) |f| dir.deleteFile(io, f) catch {};
    defer for (cleanup) |f| dir.deleteFile(io, f) catch {};

    // 构造旧库（user_version = 1）
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        try sess.conn.execAll("PRAGMA user_version = 1;");
    }

    // 只读探测：拿到版本号且与程序版本对比正确
    const mm = probeVersionMismatch(testing.allocator, io, path) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i64, 1), mm.db_version);
    try testing.expectEqual(Db.schema_version, mm.program_version);
    try testing.expect(mm.dbIsOlder());
    // 探测不修改文件：仍是 v1 且数据完好
    try testing.expectEqual(@as(i64, 1), probeVersionMismatch(testing.allocator, io, path).?.db_version);

    // 手写一个假 -wal 侧车（必须在所有 SQLite 打开之后写：合法 SQLite 会清掉非法 WAL）
    {
        const f = try dir.createFile(io, "skynet_test_rename.db-wal", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "OLD-DB-WAL-DATA");
    }

    // 重命名：主文件与侧车一起搬走，原名不再存在
    const backup = try renameLegacyDbFiles(testing.allocator, io, path);
    defer testing.allocator.free(backup);
    try testing.expectEqualStrings("skynet_test_rename.db.old.db", backup);
    try testing.expectError(error.FileNotFound, dir.access(io, path, .{}));
    {
        const data = try dir.readFileAlloc(io, backup, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(data);
        try testing.expect(data.len >= 16);
        try testing.expectEqualStrings("SQLite format 3", data[0..15]);
    }
    {
        const wal = try dir.readFileAlloc(io, "skynet_test_rename.db.old.db-wal", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(wal);
        try testing.expectEqualStrings("OLD-DB-WAL-DATA", wal);
    }

    // 冲突编号：备份名已存在时改用 .old.2.db
    {
        var sess = try fr.Session.open(fr.SQLite3, testing.allocator, io, .{
            .filename = path,
            .busy_timeout = 5000,
            .foreign_keys = .on,
        });
        defer sess.deinit();
        try sess.conn.execAll("PRAGMA user_version = 1;");
    }
    const backup2 = try renameLegacyDbFiles(testing.allocator, io, path);
    defer testing.allocator.free(backup2);
    try testing.expectEqualStrings("skynet_test_rename.db.old.2.db", backup2);

    // 失败路径：源文件不存在 → RenameFailed（不产生新备份文件）
    try testing.expectError(error.RenameFailed, renameLegacyDbFiles(testing.allocator, io, path));
    try testing.expectError(error.FileNotFound, dir.access(io, "skynet_test_rename.db.old.3.db", .{}));
}
