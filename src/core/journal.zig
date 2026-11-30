//! RotatingFile — 1 行ずつ追記し、上限サイズを超えたら世代を回すファイル (監査ログ・履歴で共通)。
//!
//! path → path.1 → path.2 → path.3 と古くなり、path.3 より古いものは消える (current + KEEP 世代)。
//! 配信 1 回 (数時間) ぶんは十分に残り、ディスクを食いつぶさない。
const std = @import("std");

pub const KEEP: usize = 3;
pub const DEFAULT_MAX_BYTES: u64 = 5 * 1024 * 1024;

pub const RotatingFile = struct {
    path: []const u8,
    max_bytes: u64 = DEFAULT_MAX_BYTES,
    mutex: std.Thread.Mutex = .{},

    /// 1 行を追記する (末尾の改行は呼び出し側が付ける)。書いた後で上限を超えていたら世代を回す
    pub fn append(self: *RotatingFile, line: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (std.fs.path.dirname(self.path)) |dir| std.fs.cwd().makePath(dir) catch {};
        const flags = std.posix.O{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true };
        const fd = try std.posix.open(self.path, flags, 0o644);
        defer std.posix.close(fd);
        _ = try std.posix.write(fd, line);
        const st = try std.posix.fstat(fd);
        if (self.max_bytes > 0 and @as(u64, @intCast(st.size)) > self.max_bytes) self.rotateLocked();
    }

    fn rotateLocked(self: *RotatingFile) void {
        var a: [std.fs.max_path_bytes]u8 = undefined;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        var i: usize = KEEP;
        while (i >= 1) : (i -= 1) {
            const to = std.fmt.bufPrint(&a, "{s}.{d}", .{ self.path, i }) catch return;
            const from = if (i == 1) self.path else std.fmt.bufPrint(&b, "{s}.{d}", .{ self.path, i - 1 }) catch return;
            std.fs.cwd().rename(from, to) catch {};
        }
    }
};

/// 古い世代から順に (path.3, path.2, path.1, path) のパスを返す。読み出し用
pub fn generations(allocator: std.mem.Allocator, path: []const u8) ![][]const u8 {
    var out = std.ArrayListUnmanaged([]const u8){};
    var i: usize = KEEP;
    while (i >= 1) : (i -= 1) try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}.{d}", .{ path, i }));
    try out.append(allocator, try allocator.dupe(u8, path));
    return out.toOwnedSlice(allocator);
}

test "RotatingFile: rotates past max_bytes and keeps at most KEEP old generations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var p_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&p_buf, "{s}/log.jsonl", .{dir});

    var f = RotatingFile{ .path = path, .max_bytes = 100 };
    const line = "{\"x\":\"0123456789012345678901234567890123456789\"}\n"; // 51 バイト
    var n: usize = 0;
    while (n < 20) : (n += 1) try f.append(line);

    // current + .1 .2 .3 があり、.4 は無い
    try tmp.dir.access("log.jsonl", .{});
    try tmp.dir.access("log.jsonl.1", .{});
    try tmp.dir.access("log.jsonl.3", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("log.jsonl.4", .{}));
    // どの世代も上限 + 1 行を超えない
    for ([_][]const u8{ "log.jsonl", "log.jsonl.1", "log.jsonl.2", "log.jsonl.3" }) |name| {
        const st = try tmp.dir.statFile(name);
        try std.testing.expect(st.size <= 100 + line.len);
    }
}

test "RotatingFile: concurrent appends do not crash or lose lines" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var p_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&p_buf, "{s}/c.jsonl", .{dir});

    var f = RotatingFile{ .path = path, .max_bytes = 0 }; // 回さない
    const T = struct {
        fn run(file: *RotatingFile) void {
            var k: usize = 0;
            while (k < 100) : (k += 1) file.append("{\"a\":1}\n") catch {};
        }
    };
    var threads: [10]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, T.run, .{&f});
    for (threads) |t| t.join();

    const content = try tmp.dir.readFileAlloc(std.testing.allocator, "c.jsonl", 1 << 20);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqual(@as(usize, 1000), std.mem.count(u8, content, "\n"));
}
