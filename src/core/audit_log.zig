const std = @import("std");
const event_bus = @import("event_bus.zig");
const journal = @import("journal.zig");

/// 監査ログ: core.security.* イベントを JSON Lines でファイルに追記する。
/// 「セキュリティが効いた証跡」を残し、Dashboard/CLI から後追いできるようにする。
/// 上限サイズ (既定 5 MB) を超えたら audit.log.1 .2 .3 に世代を回す (journal.RotatingFile)。
pub const AuditLog = struct {
    allocator: std.mem.Allocator,
    file: journal.RotatingFile,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) AuditLog {
        return .{ .allocator = allocator, .file = .{ .path = path } };
    }

    pub fn initMax(allocator: std.mem.Allocator, path: []const u8, max_bytes: u64) AuditLog {
        return .{ .allocator = allocator, .file = .{ .path = path, .max_bytes = max_bytes } };
    }

    /// core.security.# を購読して以後のセキュリティイベントを記録する。
    pub fn subscribeBus(self: *AuditLog, bus: *event_bus.EventBus) !void {
        // ファイル書き込みが他の配送を待たせないよう observe セルのタップとして受ける
        const observe = bus.getCell("observe") orelse try bus.createCell("observe", .{ .trust = .core });
        try bus.subscribeEx("core.security.#", 97, callback, self, .{ .cell = observe, .record_graph = false });
    }

    fn callback(ctx: ?*anyopaque, msg: *const event_bus.EventMessage) void {
        const self: *AuditLog = @ptrCast(@alignCast(ctx orelse return));
        self.append(msg.topic, msg.payload) catch {};
    }

    pub fn append(self: *AuditLog, topic: []const u8, payload: []const u8) !void {
        const ts = std.time.milliTimestamp();
        var line = std.ArrayList(u8){};
        defer line.deinit(self.allocator);
        const pl = if (payload.len > 0) payload else "{}";
        try line.writer(self.allocator).print("{{\"ts\":{},\"topic\":\"{s}\",\"payload\":{s}}}\n", .{ ts, topic, pl });

        try self.file.append(line.items);
        _ = @atomicRmw(usize, &self.count, .Add, 1, .monotonic);
    }
};

test "AuditLog: appends JSON lines" {
    const allocator = std.testing.allocator;
    const path = "test_audit_tmp.jsonl";
    std.fs.cwd().deleteFile(path) catch {};
    defer std.fs.cwd().deleteFile(path) catch {};

    var al = AuditLog.init(allocator, path);
    try al.append("core.security.acl_denied", "{\"node_id\":100,\"action\":\"publish\"}");
    try al.append("core.security.rate_limited", "{\"node_id\":100}");
    try std.testing.expectEqual(@as(usize, 2), al.count);

    const content = try std.fs.cwd().readFileAlloc(allocator, path, 1 << 20);
    defer allocator.free(content);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        lines += 1;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, l, .{}); // 各行が正しい JSON
        parsed.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), lines);
    try std.testing.expect(std.mem.indexOf(u8, content, "acl_denied") != null);
}
