//! プラグインの差し替え (#33): 読み込んだプラグインの .wasm / manifest / .sig を見張り、
//! 書き換わったら Core.reloadPlugin で差し替える。`--watch-plugins` のときだけ動く (開発向け)。
//!
//! inotify ではなく、更新時刻と大きさを 0.5 秒ごとに見る (Windows でも同じに動くように)。
//! 書き込みの途中で読まないよう、変わった後に 2 回続けて同じ値だったら差し替える。
//! 差し替えに失敗しても同じ中身で何度も試さない (次に書き換わるまで待つ)。

const std = @import("std");
const Core = @import("core.zig").Core;

pub const Stamp = struct {
    wasm: Part = .{},
    manifest: Part = .{},
    sig: Part = .{},

    pub const Part = struct { mtime: i128 = 0, size: u64 = 0, present: bool = false };

    pub fn eql(a: Stamp, b: Stamp) bool {
        return std.meta.eql(a, b);
    }
};

fn part(path: []const u8) Stamp.Part {
    const st = std.fs.cwd().statFile(path) catch return .{};
    return .{ .mtime = st.mtime, .size = st.size, .present = true };
}

pub fn stampOf(wasm_path: []const u8, manifest_path: []const u8) Stamp {
    var sig_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sig_path = std.fmt.bufPrint(&sig_buf, "{s}.sig", .{wasm_path}) catch wasm_path;
    return .{ .wasm = part(wasm_path), .manifest = part(manifest_path), .sig = part(sig_path) };
}

/// 1 つのプラグインの見張り。変化を見つけて、落ち着いたら true を返す (純粋な判定。テストしやすいように分けてある)
pub const Tracker = struct {
    applied: Stamp,
    seen: Stamp,

    pub fn init(s: Stamp) Tracker {
        return .{ .applied = s, .seen = s };
    }

    /// 今の値を渡す。差し替えるべきときに true
    pub fn observe(self: *Tracker, now: Stamp) bool {
        defer self.seen = now;
        if (now.eql(self.applied)) return false; // 変わっていない
        if (!now.wasm.present or !now.manifest.present) return false; // 消えている・書き換えの途中
        if (!now.eql(self.seen)) return false; // まだ変わり続けている
        self.applied = now;
        return true;
    }
};

const Entry = struct { node_id: u32, wasm_path: []const u8, manifest_path: []const u8, tracker: Tracker };

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    core: *Core,
    entries: std.ArrayListUnmanaged(Entry) = .{},
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    thread: ?std.Thread = null,
    interval_ms: u64 = 500,

    /// 読み込み済みのプラグイン (同じプロセスで動くもの) を見張りの対象にする
    pub fn init(allocator: std.mem.Allocator, core: *Core) !*Watcher {
        const self = try allocator.create(Watcher);
        self.* = .{ .allocator = allocator, .core = core };
        errdefer self.deinit();
        core.pm.plugins_mutex.lock();
        defer core.pm.plugins_mutex.unlock();
        var it = core.pm.plugins.valueIterator();
        while (it.next()) |m| {
            const meta = m.*;
            const wp = try allocator.dupe(u8, meta.wasm_path);
            errdefer allocator.free(wp);
            const mp = try allocator.dupe(u8, meta.manifest_path);
            errdefer allocator.free(mp);
            try self.entries.append(allocator, .{ .node_id = meta.node_id, .wasm_path = wp, .manifest_path = mp, .tracker = Tracker.init(stampOf(wp, mp)) });
        }
        return self;
    }

    pub fn start(self: *Watcher) !void {
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
    }

    fn loop(self: *Watcher) void {
        while (self.running.load(.acquire)) {
            var slept: u64 = 0;
            while (slept < self.interval_ms and self.running.load(.acquire)) : (slept += 50) std.Thread.sleep(50 * std.time.ns_per_ms);
            if (!self.running.load(.acquire)) break;
            for (self.entries.items) |*e| {
                if (e.tracker.observe(stampOf(e.wasm_path, e.manifest_path))) self.core.reloadPlugin(e.node_id);
            }
        }
    }

    pub fn count(self: *const Watcher) usize {
        return self.entries.items.len;
    }

    pub fn deinit(self: *Watcher) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
        for (self.entries.items) |e| {
            self.allocator.free(e.wasm_path);
            self.allocator.free(e.manifest_path);
        }
        self.entries.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

fn mk(mtime: i128, size: u64) Stamp {
    return .{ .wasm = .{ .mtime = mtime, .size = size, .present = true }, .manifest = .{ .mtime = 1, .size = 1, .present = true } };
}

test "tracker: reloads once after the change settles, not while it is still being written" {
    var t = Tracker.init(mk(1, 100));
    try std.testing.expect(!t.observe(mk(1, 100))); // 変わっていない
    try std.testing.expect(!t.observe(mk(2, 50))); // 書き込み中 (1 回目に見えた値)
    try std.testing.expect(!t.observe(mk(3, 120))); // まだ変わっている
    try std.testing.expect(t.observe(mk(3, 120))); // 落ち着いた → 差し替える
    try std.testing.expect(!t.observe(mk(3, 120))); // 同じ中身でもう一度はしない
}

test "tracker: a missing file does not trigger a reload" {
    var t = Tracker.init(mk(1, 100));
    var gone = mk(1, 100);
    gone.wasm.present = false;
    try std.testing.expect(!t.observe(gone));
    try std.testing.expect(!t.observe(gone));
    try std.testing.expect(!t.observe(mk(5, 100)));
    try std.testing.expect(t.observe(mk(5, 100)));
}

test "tracker: a new signature file alone triggers a reload" {
    var t = Tracker.init(mk(1, 100));
    var signed = mk(1, 100);
    signed.sig = .{ .mtime = 9, .size = 128, .present = true };
    try std.testing.expect(!t.observe(signed));
    try std.testing.expect(t.observe(signed));
}
