//! HistoryLog — 事故の履歴を残す (.weave/history.jsonl)。配信が終わった後に `weave history` で振り返る。
//!
//! 健康状態 (core.health.summary) は最新値しか持たず、Core が起動し直すと消える。ここでは、その**変化だけ**を
//! 1 行 1 件の JSON で追記する。
//!   start        Core が起動した (Supervisor による起動し直しを含む)
//!   down         止まった。状態・直し方・そのせいで止まったもの (affected)
//!   status       止まっている間に状態が変わった (restarting → quarantined など)
//!   up           戻った。止まっていた時間 (down_ms)
//!   obs_problem  OBS に断られ始めた要求 / obs_ok 断られなくなった
//!   wrap         ラップした既存ツールを止めた / 戻した (core.wrap.status の state が変わったときだけ)
//!   security     core.security.* (同じトピック × 同じ送り主は 1 秒に 1 件。間に捨てた件数を n に足す)
//! 遅延 (latency) の数字や件数の揺れでは書かない。中身 (チャットの本文など) は書かない: 名前・状態・トピック名だけ。
const std = @import("std");
const event_bus = @import("event_bus.zig");
const journal = @import("journal.zig");
const log = @import("../common/log.zig");

pub const HistoryLog = struct {
    allocator: std.mem.Allocator,
    file: journal.RotatingFile,
    mutex: std.Thread.Mutex = .{},
    /// 止まっているノード → 状態と、止まり始めた時刻
    down: std.StringHashMapUnmanaged(Down) = .{},
    /// OBS に断られている要求 ("plugin\x00target")
    obs: std.StringHashMapUnmanaged(void) = .{},
    /// ラップしたツールの最後の state
    wrap: std.StringHashMapUnmanaged([]const u8) = .{},
    /// セキュリティの出来事の間引き: "topic\x00name" → 最後に書いた時刻と、その後に捨てた件数
    sec: std.StringHashMapUnmanaged(Throttle) = .{},
    count: usize = 0,

    const Down = struct { status: []const u8, since: i64 };
    const Throttle = struct { last_ms: i64, dropped: u32 };
    pub const SECURITY_INTERVAL_MS: i64 = 1000;

    pub fn init(allocator: std.mem.Allocator, path: []const u8, max_bytes: u64) HistoryLog {
        return .{ .allocator = allocator, .file = .{ .path = path, .max_bytes = max_bytes } };
    }

    pub fn deinit(self: *HistoryLog) void {
        var it = self.down.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.status);
        }
        self.down.deinit(self.allocator);
        var oi = self.obs.keyIterator();
        while (oi.next()) |k| self.allocator.free(k.*);
        self.obs.deinit(self.allocator);
        var wi = self.wrap.iterator();
        while (wi.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.*);
        }
        self.wrap.deinit(self.allocator);
        var si = self.sec.keyIterator();
        while (si.next()) |k| self.allocator.free(k.*);
        self.sec.deinit(self.allocator);
    }

    /// 起動を記録し、健康状態・ラップ・セキュリティの出来事を購読する
    pub fn subscribeBus(self: *HistoryLog, bus: *event_bus.EventBus) !void {
        self.writeEntry(std.time.milliTimestamp(), .{ .kind = "start" });
        // ファイル書き込みが他の配送を待たせないよう observe セルのタップとして受ける
        const observe = bus.getCell("observe") orelse try bus.createCell("observe", .{ .trust = .core });
        const opts: event_bus.EventBus.SubscribeOptions = .{ .cell = observe, .record_graph = false };
        try bus.subscribeEx("core.health.summary", 96, onBus, self, opts);
        try bus.subscribeEx("core.wrap.status", 96, onBus, self, opts);
        try bus.subscribeEx("core.security.#", 96, onBus, self, opts);
    }

    fn onBus(ctx: ?*anyopaque, msg: *const event_bus.EventMessage) void {
        const self: *HistoryLog = @ptrCast(@alignCast(ctx orelse return));
        const now = std.time.milliTimestamp();
        if (std.mem.eql(u8, msg.topic, "core.health.summary")) {
            self.noteHealth(now, msg.payload) catch |err| log.warn("History: health: {any}", .{err});
        } else if (std.mem.eql(u8, msg.topic, "core.wrap.status")) {
            self.noteWrap(now, msg.payload) catch |err| log.warn("History: wrap: {any}", .{err});
        } else if (std.mem.startsWith(u8, msg.topic, "core.security.")) {
            self.noteSecurity(now, msg.topic, msg.payload) catch |err| log.warn("History: security: {any}", .{err});
        }
    }

    fn writeEntry(self: *HistoryLog, ts: i64, entry: anytype) void {
        var buf = std.ArrayListUnmanaged(u8){};
        defer buf.deinit(self.allocator);
        // {"ts":..,  + entry のフィールド
        buf.writer(self.allocator).print("{{\"ts\":{d},", .{ts}) catch return;
        var body = std.ArrayListUnmanaged(u8){};
        defer body.deinit(self.allocator);
        body.writer(self.allocator).print("{f}", .{std.json.fmt(entry, .{ .emit_null_optional_fields = false })}) catch return;
        buf.appendSlice(self.allocator, body.items[1..]) catch return;
        buf.append(self.allocator, '\n') catch return;
        self.file.append(buf.items) catch |err| {
            log.warn("History: write failed: {any}", .{err});
            return;
        };
        _ = @atomicRmw(usize, &self.count, .Add, 1, .monotonic);
    }

    // ------------------------------------------------------------------ 健康状態
    const Summary = struct {
        problems: []const struct { node: []const u8, status: []const u8, since: ?i64 = null, action: []const u8 = "" } = &.{},
        impacts: []const struct { node: []const u8, effect: []const u8 = "", because: []const []const u8 = &.{} } = &.{},
        obs_problems: []const struct { plugin: []const u8, target: []const u8, request: []const u8 = "", action: []const u8 = "" } = &.{},
    };

    pub fn noteHealth(self: *HistoryLog, now: i64, payload: []const u8) !void {
        const parsed = try std.json.parseFromSlice(Summary, self.allocator, payload, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const s = parsed.value;
        var arena_inst = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        self.mutex.lock();
        defer self.mutex.unlock();

        // 止まった / 状態が変わった
        for (s.problems) |p| {
            if (self.down.getPtr(p.node)) |d| {
                if (!std.mem.eql(u8, d.status, p.status)) {
                    self.writeEntry(now, .{ .kind = "status", .node = p.node, .from = d.status, .status = p.status, .action = p.action });
                    self.allocator.free(d.status);
                    d.status = try self.allocator.dupe(u8, p.status);
                }
                continue;
            }
            var affected = std.ArrayListUnmanaged([]const u8){};
            for (s.impacts) |im| {
                for (im.because) |b| if (std.mem.eql(u8, b, p.node)) {
                    try affected.append(arena, im.node);
                    break;
                };
            }
            self.writeEntry(now, .{ .kind = "down", .node = p.node, .status = p.status, .action = p.action, .affected = affected.items });
            try self.down.put(self.allocator, try self.allocator.dupe(u8, p.node), .{ .status = try self.allocator.dupe(u8, p.status), .since = p.since orelse now });
        }
        // 戻った
        var gone = std.ArrayListUnmanaged([]const u8){};
        var it = self.down.iterator();
        while (it.next()) |e| {
            const still = for (s.problems) |p| {
                if (std.mem.eql(u8, p.node, e.key_ptr.*)) break true;
            } else false;
            if (!still) try gone.append(arena, e.key_ptr.*);
        }
        for (gone.items) |name| {
            const kv = self.down.fetchRemove(name).?;
            self.writeEntry(now, .{ .kind = "up", .node = kv.key, .was = kv.value.status, .down_ms = @max(now - kv.value.since, 0) });
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.status);
        }

        // OBS に断られている要求
        var seen = std.StringHashMapUnmanaged(void){};
        for (s.obs_problems) |o| {
            const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ o.plugin, o.target });
            try seen.put(arena, key, {});
            if (self.obs.contains(key)) continue;
            self.writeEntry(now, .{ .kind = "obs_problem", .node = o.plugin, .target = o.target, .request = o.request, .action = o.action });
            try self.obs.put(self.allocator, try self.allocator.dupe(u8, key), {});
        }
        var ogone = std.ArrayListUnmanaged([]const u8){};
        var oi = self.obs.keyIterator();
        while (oi.next()) |k| if (!seen.contains(k.*)) try ogone.append(arena, k.*);
        for (ogone.items) |k| {
            const kv = self.obs.fetchRemove(k).?;
            const sep = std.mem.indexOfScalar(u8, kv.key, 0) orelse kv.key.len;
            self.writeEntry(now, .{ .kind = "obs_ok", .node = kv.key[0..sep], .target = if (sep < kv.key.len) kv.key[sep + 1 ..] else "" });
            self.allocator.free(kv.key);
        }
    }

    // ------------------------------------------------------------------ ラップしたツール
    pub fn noteWrap(self: *HistoryLog, now: i64, payload: []const u8) !void {
        const W = struct { name: []const u8, state: []const u8, reason: ?[]const u8 = null };
        const parsed = try std.json.parseFromSlice(W, self.allocator, payload, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const w = parsed.value;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.wrap.getPtr(w.name)) |last| {
            if (std.mem.eql(u8, last.*, w.state)) return;
            self.allocator.free(last.*);
            last.* = try self.allocator.dupe(u8, w.state);
        } else {
            try self.wrap.put(self.allocator, try self.allocator.dupe(u8, w.name), try self.allocator.dupe(u8, w.state));
        }
        self.writeEntry(now, .{ .kind = "wrap", .node = w.name, .state = w.state, .reason = w.reason });
    }

    // ------------------------------------------------------------------ セキュリティ
    pub fn noteSecurity(self: *HistoryLog, now: i64, topic: []const u8, payload: []const u8) !void {
        const S = struct { name: ?[]const u8 = null, action: ?[]const u8 = null, limit: ?[]const u8 = null, topic: ?[]const u8 = null, reason: ?[]const u8 = null };
        const parsed = std.json.parseFromSlice(S, self.allocator, payload, .{ .ignore_unknown_fields = true }) catch null;
        defer if (parsed) |p| p.deinit();
        const v: S = if (parsed) |p| p.value else .{};
        const event = topic["core.security.".len..];
        const name = v.name orelse "";

        self.mutex.lock();
        defer self.mutex.unlock();
        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}", .{ event, name }) catch event;
        var dropped: u32 = 0;
        if (self.sec.getPtr(key)) |t| {
            if (now - t.last_ms < SECURITY_INTERVAL_MS) {
                t.dropped += 1;
                return;
            }
            dropped = t.dropped;
            t.* = .{ .last_ms = now, .dropped = 0 };
        } else {
            try self.sec.put(self.allocator, try self.allocator.dupe(u8, key), .{ .last_ms = now, .dropped = 0 });
        }
        self.writeEntry(now, .{ .kind = "security", .event = event, .node = name, .action = v.action orelse v.limit, .topic = v.topic, .reason = v.reason, .n = dropped + 1 });
    }
};

// ============================================================
// テスト
// ============================================================

fn readAll(dir: std.fs.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(std.testing.allocator, name, 1 << 20);
}

fn tmpPath(tmp: *std.testing.TmpDir, buf: []u8, name: []const u8) ![]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name });
}

test "HistoryLog: a missing plugin is recorded as down (with what it stopped) and later as up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var h = HistoryLog.init(std.testing.allocator, try tmpPath(&tmp, &pb, "h.jsonl"), 0);
    defer h.deinit();

    const down =
        \\{"updated":1,"overall":"trouble","problems":[{"node":"score_tool","status":"missing","since":1000,"expected":true,"action":"score_tool が起動していません"}],
        \\ "impacts":[{"node":"scoreboard","effect":"stalled","because":["score_tool"],"lost":["ext.score.update"]}],"obs_problems":[],"latency":{"p50_ms":0.4}}
    ;
    try h.noteHealth(1000, down);
    // 遅延だけ変わった: 書かない
    const jitter = try std.mem.replaceOwned(u8, std.testing.allocator, down, "0.4", "0.9");
    defer std.testing.allocator.free(jitter);
    try h.noteHealth(1500, jitter);
    try h.noteHealth(24_100, "{\"updated\":2,\"overall\":\"ok\",\"problems\":[],\"impacts\":[],\"obs_problems\":[]}");

    const c = try readAll(tmp.dir, "h.jsonl");
    defer std.testing.allocator.free(c);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, c, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"down\",\"node\":\"score_tool\",\"status\":\"missing\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"affected\":[\"scoreboard\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"up\",\"node\":\"score_tool\",\"was\":\"missing\",\"down_ms\":23100") != null);
}

test "HistoryLog: status changes while down, wrap state changes, OBS problems" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var h = HistoryLog.init(std.testing.allocator, try tmpPath(&tmp, &pb, "h.jsonl"), 0);
    defer h.deinit();

    try h.noteHealth(1, "{\"problems\":[{\"node\":\"loop\",\"status\":\"restarting\",\"action\":\"a\"}]}");
    try h.noteHealth(2, "{\"problems\":[{\"node\":\"loop\",\"status\":\"quarantined\",\"action\":\"b\"}]}");
    try h.noteWrap(3, "{\"node_id\":7,\"name\":\"hype_bot\",\"state\":\"paused\",\"reason\":\"1 秒に 26 回\",\"forwarded\":3}");
    try h.noteWrap(4, "{\"node_id\":7,\"name\":\"hype_bot\",\"state\":\"paused\",\"reason\":\"1 秒に 26 回\",\"forwarded\":9}"); // 件数だけ: 書かない
    try h.noteWrap(5, "{\"node_id\":7,\"name\":\"hype_bot\",\"state\":\"active\",\"forwarded\":9}");
    try h.noteHealth(6, "{\"problems\":[],\"obs_problems\":[{\"plugin\":\"subgoal\",\"target\":\"Timr\",\"request\":\"SetInputSettings\",\"action\":\"もしかして Timer?\"}]}");
    try h.noteHealth(7, "{\"problems\":[],\"obs_problems\":[]}");

    const c = try readAll(tmp.dir, "h.jsonl");
    defer std.testing.allocator.free(c);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"status\",\"node\":\"loop\",\"from\":\"restarting\",\"status\":\"quarantined\"") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, c, "\"kind\":\"wrap\""));
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"obs_problem\",\"node\":\"subgoal\",\"target\":\"Timr\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"obs_ok\",\"node\":\"subgoal\",\"target\":\"Timr\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"kind\":\"up\",\"node\":\"loop\",\"was\":\"quarantined\"") != null);
}

test "HistoryLog: security events are throttled per topic and sender, with the dropped count carried over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    var h = HistoryLog.init(std.testing.allocator, try tmpPath(&tmp, &pb, "h.jsonl"), 0);
    defer h.deinit();

    const p = "{\"node_id\":100,\"name\":\"bad_node\",\"action\":\"publish\",\"topic\":\"core.obs.request.StopStream\"}";
    var t: i64 = 0;
    while (t < 50) : (t += 1) try h.noteSecurity(10_000 + t * 10, "core.security.acl_denied", p); // 0.5 秒で 50 件
    try h.noteSecurity(11_200, "core.security.acl_denied", p);
    try h.noteSecurity(11_210, "core.security.limit_exceeded", "{\"node_id\":100,\"name\":\"bad_node\",\"limit\":\"fuel\",\"topic\":\"ext.x\"}");

    const c = try readAll(tmp.dir, "h.jsonl");
    defer std.testing.allocator.free(c);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, c, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, c, "\"event\":\"acl_denied\",\"node\":\"bad_node\",\"action\":\"publish\",\"topic\":\"core.obs.request.StopStream\",\"n\":50") != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "\"event\":\"limit_exceeded\",\"node\":\"bad_node\",\"action\":\"fuel\"") != null);
}
