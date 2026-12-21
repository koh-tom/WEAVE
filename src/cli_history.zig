//! weave history — 事故の履歴 (.weave/history.jsonl) を時系列で読む。配信が終わった後の振り返り用。
//!
//!   weave history                 直近 50 件
//!   weave history --since 30m     30 分前から (s / m / h / d)
//!   weave history --last 200      直近 200 件
//!   weave history --json          記録そのまま (AI や別のツールに渡すとき)
//!   weave history --file <path>   別の履歴ファイル (既定は weave.json の history_path か .weave/history.jsonl)
//!
//! 古い世代 (.3 .2 .1) から順に読むので、ローテーション済みのぶんも 1 本の時系列として出る。
const std = @import("std");
const journal = @import("core/journal.zig");

pub const Entry = struct {
    ts: i64 = 0,
    kind: []const u8 = "",
    node: []const u8 = "",
    status: []const u8 = "",
    from: []const u8 = "",
    was: []const u8 = "",
    action: ?[]const u8 = null,
    affected: []const []const u8 = &.{},
    down_ms: i64 = 0,
    target: []const u8 = "",
    request: []const u8 = "",
    state: []const u8 = "",
    reason: ?[]const u8 = null,
    event: []const u8 = "",
    topic: ?[]const u8 = null,
    n: u32 = 1,
};

pub fn cmdHistory(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var path: ?[]const u8 = null;
    var last: usize = 50;
    var since_ms: ?i64 = null;
    var as_json = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, a, "--file") and i + 1 < args.len) {
            i += 1;
            path = args[i];
        } else if (std.mem.eql(u8, a, "--last") and i + 1 < args.len) {
            i += 1;
            last = std.fmt.parseInt(usize, args[i], 10) catch return usageErr("--last には件数を書きます (例: --last 200)");
        } else if (std.mem.eql(u8, a, "--since") and i + 1 < args.len) {
            i += 1;
            since_ms = parseDuration(args[i]) orelse return usageErr("--since は 30s / 10m / 2h / 1d の形で書きます");
        } else {
            return usageErr("使い方: weave history [--since 10m] [--last N] [--json] [--file <path>]");
        }
    }
    const file_path = path orelse configuredPath(allocator) orelse ".weave/history.jsonl";

    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // 古い世代から全部読んで、条件に合う行だけ残す
    var lines = std.ArrayListUnmanaged([]const u8){};
    var any_file = false;
    const cutoff: ?i64 = if (since_ms) |d| std.time.milliTimestamp() - d else null;
    for (try journal.generations(arena, file_path)) |p| {
        const content = std.fs.cwd().readFileAlloc(arena, p, 64 << 20) catch continue;
        any_file = true;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |l| {
            if (l.len == 0) continue;
            if (cutoff) |c| {
                const e = std.json.parseFromSliceLeaky(Entry, arena, l, .{ .ignore_unknown_fields = true }) catch continue;
                if (e.ts < c) continue;
            }
            try lines.append(arena, l);
        }
    }

    var out_buf: [8192]u8 = undefined;
    var out_w = std.fs.File.stdout().writer(&out_buf);
    const out = &out_w.interface;
    defer out.flush() catch {};

    if (!any_file) {
        try out.print("履歴はまだありません ({s})。weave up / weave run で起動すると、止まった・戻った・止めた理由がここに残ります\n", .{file_path});
        return;
    }
    const start = if (lines.items.len > last) lines.items.len - last else 0;
    const shown = lines.items[start..];
    if (as_json) {
        for (shown) |l| try out.print("{s}\n", .{l});
        return;
    }
    if (shown.len == 0) {
        try out.print("この期間の履歴はありません ({s})\n", .{file_path});
        return;
    }
    const tz = localOffsetSeconds(arena);
    var entries = std.ArrayListUnmanaged(Entry){};
    for (shown) |l| {
        const e = std.json.parseFromSliceLeaky(Entry, arena, l, .{ .ignore_unknown_fields = true }) catch continue;
        try entries.append(arena, e);
    }
    try printAll(out, entries.items, tz);
    try out.print("\n{d} 件", .{shown.len});
    if (start > 0) try out.print(" (全 {d} 件のうち新しいもの。--last で増やせます)", .{lines.items.len});
    try out.print("  {s}\n", .{file_path});
}

fn usageErr(msg: []const u8) !void {
    std.debug.print("{s}\n", .{msg});
    std.process.exit(2);
}

/// 30s / 10m / 2h / 1d → ミリ秒
pub fn parseDuration(s: []const u8) ?i64 {
    if (s.len < 2) return null;
    const n = std.fmt.parseInt(i64, s[0 .. s.len - 1], 10) catch return null;
    const unit: i64 = switch (s[s.len - 1]) {
        's' => 1000,
        'm' => 60 * 1000,
        'h' => 60 * 60 * 1000,
        'd' => 24 * 60 * 60 * 1000,
        else => return null,
    };
    return n * unit;
}

/// weave.json に history_path があればそれを使う
pub fn configuredPath(allocator: std.mem.Allocator) ?[]const u8 {
    const content = std.fs.cwd().readFileAlloc(allocator, "weave.json", 1 << 20) catch return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, content, .{}) catch return null;
    if (parsed != .object) return null;
    const v = parsed.object.get("history_path") orelse return null;
    return if (v == .string) v.string else null;
}

pub fn statusLabel(s: []const u8) []const u8 {
    const map = .{
        .{ "missing", "起動していない" },
        .{ "approval_required", "承認待ち" },
        .{ "restarting", "作り直し中" },
        .{ "quarantined", "何度も落ちたので止めている" },
        .{ "disconnected", "つながっていない" },
        .{ "stopped", "止まった" },
        .{ "degraded", "一部の入力が来ない" },
        .{ "active", "動いている" },
    };
    inline for (map) |p| if (std.mem.eql(u8, s, p[0])) return p[1];
    return s;
}

const INDENT = "                          ";

/// 自動で作り直して数秒以内に戻ったもの (down restarting の直後に同じノードの up) は 1 行にまとめる。
/// 暴走 → 1 ms で復帰 を 2 行ずつ並べると、本当に止まっていたものが埋もれるため
pub fn printAll(out: *std.Io.Writer, entries: []const Entry, tz: i64) !void {
    var i: usize = 0;
    while (i < entries.len) : (i += 1) {
        const e = entries[i];
        if (std.mem.eql(u8, e.kind, "down") and std.mem.eql(u8, e.status, "restarting")) {
            const next: ?Entry = blk: {
                var j = i + 1;
                while (j < entries.len) : (j += 1) {
                    const n = entries[j];
                    if (!std.mem.eql(u8, n.node, e.node)) continue;
                    if (std.mem.eql(u8, n.kind, "up") and std.mem.eql(u8, n.was, "restarting")) {
                        // 間にある他のノードの行はそのまま出したいので、すぐ隣のときだけまとめる
                        if (j == i + 1) break :blk n;
                    }
                    break;
                }
                break :blk null;
            };
            if (next) |n| {
                var tb: [32]u8 = undefined;
                try out.print("{s}  自動復帰  {s}  作り直して ", .{ formatTime(&tb, e.ts, tz), e.node });
                try printDuration(out, n.down_ms);
                try out.print("で戻った\n", .{});
                i += 1;
                continue;
            }
        }
        try printEntry(out, e, tz);
    }
}

fn securityLabel(event: []const u8) []const u8 {
    const map = .{
        .{ "acl_denied", "宣言にない操作を拒否" },
        .{ "rate_limited", "送りすぎを間引き" },
        .{ "limit_exceeded", "上限で止めた" },
        .{ "signature_invalid", "署名が正しくない" },
        .{ "approval_required", "承認されていない" },
    };
    inline for (map) |p| if (std.mem.eql(u8, event, p[0])) return p[1];
    return event;
}

fn limitLabel(limit: []const u8) []const u8 {
    const map = .{
        .{ "max_instructions", "命令数 (無限ループ)" },
        .{ "memory", "メモリ" },
        .{ "fuel", "命令数" },
    };
    inline for (map) |p| if (std.mem.eql(u8, limit, p[0])) return p[1];
    return limit;
}

pub fn printEntry(out: *std.Io.Writer, e: Entry, tz: i64) !void {
    var tb: [32]u8 = undefined;
    const t = formatTime(&tb, e.ts, tz);
    const k = e.kind;
    if (std.mem.eql(u8, k, "start")) {
        try out.print("{s}  起動      WEAVE を起動しました\n", .{t});
    } else if (std.mem.eql(u8, k, "down")) {
        try out.print("{s}  停止      {s}  {s}\n", .{ t, e.node, statusLabel(e.status) });
        if (e.affected.len > 0) {
            try out.print("{s}そのせいで止まったもの: ", .{INDENT});
            for (e.affected, 0..) |a, j| try out.print("{s}{s}", .{ if (j > 0) ", " else "", a });
            try out.print("\n", .{});
        }
        if (e.action) |a| if (a.len > 0) try out.print("{s}直し方: {s}\n", .{ INDENT, a });
    } else if (std.mem.eql(u8, k, "status")) {
        try out.print("{s}  状態      {s}  {s} → {s}\n", .{ t, e.node, statusLabel(e.from), statusLabel(e.status) });
        if (e.action) |a| if (a.len > 0) try out.print("{s}直し方: {s}\n", .{ INDENT, a });
    } else if (std.mem.eql(u8, k, "up")) {
        try out.print("{s}  復帰      {s}  ", .{ t, e.node });
        try printDuration(out, e.down_ms);
        try out.print("止まっていた ({s})\n", .{statusLabel(e.was)});
    } else if (std.mem.eql(u8, k, "obs_problem")) {
        try out.print("{s}  OBS 拒否  {s}  「{s}」への {s}\n", .{ t, e.node, e.target, e.request });
        if (e.action) |a| if (a.len > 0) try out.print("{s}{s}\n", .{ INDENT, a });
    } else if (std.mem.eql(u8, k, "obs_ok")) {
        try out.print("{s}  OBS 回復  {s}  「{s}」への要求が通るようになった\n", .{ t, e.node, e.target });
    } else if (std.mem.eql(u8, k, "wrap")) {
        const what = if (std.mem.eql(u8, e.state, "quarantined")) "止めた" else "通す";
        try out.print("{s}  ラップ    {s}  {s}\n", .{ t, e.node, what });
        if (e.reason) |r| if (r.len > 0) try out.print("{s}{s}\n", .{ INDENT, r });
    } else if (std.mem.eql(u8, k, "security")) {
        const is_limit = std.mem.eql(u8, e.event, "limit_exceeded");
        try out.print("{s}  {s}  {s}  {s}", .{ t, if (is_limit) "上限    " else "拒否    ", if (e.node.len > 0) e.node else "?", securityLabel(e.event) });
        if (e.action) |a| try out.print(": {s}", .{if (is_limit) limitLabel(a) else a});
        if (e.topic) |tp| try out.print(" {s}", .{tp});
        if (e.n > 1) try out.print("  (この 1 秒ほどで {d} 回)", .{e.n});
        try out.print("\n", .{});
    } else {
        try out.print("{s}  {s}  {s}\n", .{ t, k, e.node });
    }
}

fn printDuration(out: *std.Io.Writer, ms: i64) !void {
    if (ms < 1000) return out.print("{d} ms ", .{ms});
    if (ms < 60_000) return out.print("{d}.{d} 秒", .{ @divTrunc(ms, 1000), @divTrunc(@mod(ms, 1000), 100) });
    return out.print("{d} 分 {d} 秒", .{ @divTrunc(ms, 60_000), @divTrunc(@mod(ms, 60_000), 1000) });
}

/// "11-14 10:23:17" (ローカル時刻)
pub fn formatTime(buf: []u8, ts_ms: i64, tz: i64) []const u8 {
    const secs: u64 = @intCast(@max(@divTrunc(ts_ms, 1000) + tz, 0));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const md = es.getEpochDay().calculateYearDay().calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch "";
}

/// ローカル時刻のずれ (秒)。TZ が "UTC" などの POSIX 形式ならそれを、無ければ /etc/localtime の末尾の
/// POSIX TZ 文字列 (例: "JST-9") の標準時を使う。夏時間は扱わない (分からなければ UTC)
pub fn localOffsetSeconds(allocator: std.mem.Allocator) i64 {
    if (@import("builtin").os.tag == .windows) return windowsOffsetSeconds();
    if (std.posix.getenv("TZ")) |tz| {
        if (parsePosixOffset(tz)) |o| return o;
        const p = std.fmt.allocPrint(allocator, "/usr/share/zoneinfo/{s}", .{std.mem.trimLeft(u8, tz, ":")}) catch return 0;
        if (offsetFromTzif(allocator, p)) |o| return o;
    }
    return offsetFromTzif(allocator, "/etc/localtime") orelse 0;
}

/// Windows: いまのローカル時刻と UTC の差 (Bias は「UTC = ローカル + Bias 分」)
const TIME_ZONE_INFORMATION = extern struct { Bias: i32, StandardName: [32]u16, StandardDate: [8]u16, StandardBias: i32, DaylightName: [32]u16, DaylightDate: [8]u16, DaylightBias: i32 };
extern "kernel32" fn GetTimeZoneInformation(tz: *TIME_ZONE_INFORMATION) callconv(.winapi) u32;
fn windowsOffsetSeconds() i64 {
    var tz: TIME_ZONE_INFORMATION = undefined;
    const r = GetTimeZoneInformation(&tz);
    if (r == 0xFFFFFFFF) return 0;
    const bias: i64 = tz.Bias + (if (r == 2) tz.DaylightBias else tz.StandardBias);
    return -bias * 60;
}

fn offsetFromTzif(allocator: std.mem.Allocator, path: []const u8) ?i64 {
    const data = std.fs.cwd().readFileAlloc(allocator, path, 1 << 20) catch return null;
    const trimmed = std.mem.trimRight(u8, data, "\n");
    const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return null;
    return parsePosixOffset(trimmed[nl + 1 ..]);
}

/// "JST-9" → +9 時間, "UTC0" → 0, "EST5EDT,M3.2.0,M11.1.0" → -5 時間 (標準時だけ)
pub fn parsePosixOffset(s: []const u8) ?i64 {
    var i: usize = 0;
    if (i < s.len and s[i] == '<') {
        i = (std.mem.indexOfScalarPos(u8, s, i, '>') orelse return null) + 1;
    } else {
        while (i < s.len and std.ascii.isAlphabetic(s[i])) : (i += 1) {}
        if (i < 3) return null;
    }
    if (i >= s.len) return null;
    var sign: i64 = 1;
    if (s[i] == '+' or s[i] == '-') {
        if (s[i] == '-') sign = -1;
        i += 1;
    }
    var j = i;
    while (j < s.len and (std.ascii.isDigit(s[j]) or s[j] == ':')) : (j += 1) {}
    if (j == i) return null;
    var parts = std.mem.splitScalar(u8, s[i..j], ':');
    const h = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const m = if (parts.next()) |x| std.fmt.parseInt(i64, x, 10) catch 0 else 0;
    // POSIX TZ は「UTC からローカルを引いた値」なので符号を反転する
    return -sign * (h * 3600 + m * 60);
}

test "parseDuration" {
    try std.testing.expectEqual(@as(?i64, 30_000), parseDuration("30s"));
    try std.testing.expectEqual(@as(?i64, 600_000), parseDuration("10m"));
    try std.testing.expectEqual(@as(?i64, 7_200_000), parseDuration("2h"));
    try std.testing.expectEqual(@as(?i64, null), parseDuration("10x"));
}

test "parsePosixOffset" {
    try std.testing.expectEqual(@as(?i64, 9 * 3600), parsePosixOffset("JST-9"));
    try std.testing.expectEqual(@as(?i64, 0), parsePosixOffset("UTC0"));
    try std.testing.expectEqual(@as(?i64, -5 * 3600), parsePosixOffset("EST5EDT,M3.2.0,M11.1.0"));
    try std.testing.expectEqual(@as(?i64, 5 * 3600 + 1800), parsePosixOffset("<+0530>-5:30"));
}

test "printAll: a quick automatic restart is one line" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const es = [_]Entry{
        .{ .ts = 1000, .kind = "down", .node = "loop_node", .status = "restarting" },
        .{ .ts = 1008, .kind = "up", .node = "loop_node", .was = "restarting", .down_ms = 8 },
        .{ .ts = 2000, .kind = "down", .node = "loop_node", .status = "quarantined" },
    };
    try printAll(&w, &es, 0);
    const s = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s, "自動復帰  loop_node  作り直して 8 ms で戻った") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "\n"));
}

test "printEntry: down with impacts and fix, then up with duration" {
    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const ts: i64 = 1_763_000_000_000;
    try printEntry(&w, .{ .ts = ts, .kind = "down", .node = "score_tool", .status = "missing", .action = "score_tool を起動コマンドに入れてください", .affected = &.{"scoreboard"} }, 0);
    try printEntry(&w, .{ .ts = ts, .kind = "up", .node = "score_tool", .was = "missing", .down_ms = 23_100 }, 0);
    const s = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, s, "停止      score_tool  起動していない") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "そのせいで止まったもの: scoreboard") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "直し方: score_tool を起動コマンドに入れてください") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "復帰      score_tool  23.1 秒止まっていた (起動していない)") != null);
}
