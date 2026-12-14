//! weave suggest — いまの健康状態と事故の履歴から「次に打つコマンド」を提案する。**実行はしない**。
//!
//! 展示で「ログから原因を調べて、こういうコマンドを、と提案してくれるとよい」「自動で直すのは怖い。提案まで」
//! と言われたもの。判断は人がする。--json は AI や別のツールに渡すための同じ内容。
//!
//! 入力
//!   - 健康状態 (core.health.summary): 動いている WEAVE に Inspector と同じ口でつないで、最新値を 1 つ受け取る
//!   - 履歴 (.weave/history.jsonl): 直近 30 分に繰り返し止まっているもの、拒否が続いているラップしたツール
//!   - 承認の記録 (.weave/approved.json): プラグインの wasm の場所 (コマンドにそのまま書けるように)
const std = @import("std");
const approval = @import("security/approval.zig");
const journal = @import("core/journal.zig");

pub const Suggestion = struct {
    node: []const u8,
    /// なぜそうするか (配信の現場の言葉で)
    why: []const u8,
    /// 次に打つコマンド (順に)。空なら「待つ」「OBS 側で直す」など、コマンドではない対処
    commands: []const []const u8 = &.{},
};

const Health = struct {
    overall: []const u8 = "ok",
    nodes: []const struct { name: []const u8, kind: []const u8 = "", status: []const u8 = "" } = &.{},
    problems: []const struct { node: []const u8, status: []const u8, action: []const u8 = "" } = &.{},
    impacts: []const struct { node: []const u8, because: []const []const u8 = &.{} } = &.{},
    obs_problems: []const struct { plugin: []const u8, target: []const u8 = "", request: []const u8 = "", action: []const u8 = "" } = &.{},
    rate_warnings: []const struct { node: []const u8, reason: []const u8 = "", peak_per_sec: u32 = 0, limit_per_sec: u32 = 0 } = &.{},
};

const Entry = struct {
    ts: i64 = 0,
    kind: []const u8 = "",
    node: []const u8 = "",
    event: []const u8 = "",
    status: []const u8 = "",
    n: u32 = 1,
};

pub const Inputs = struct {
    /// core.health.summary の payload (WEAVE が動いていなければ null)
    health: ?[]const u8,
    /// 履歴の行 (古い順)
    history: []const []const u8 = &.{},
    now_ms: i64,
    /// 名前 → wasm の場所
    approvals: ?*const approval.Store = null,
    /// ラップしたツールがあるのに OBS をロックしていないときの文 (cli_quick.obsLockAdvice)
    lock_advice: ?[]const u8 = null,
    /// wasm-apps/<name>.wasm があるかを確かめる (テストでは差し替える)
    exists: *const fn ([]const u8) bool = fileExists,
};

fn fileExists(p: []const u8) bool {
    std.fs.cwd().access(p, .{}) catch return false;
    return true;
}

fn wasmPath(a: std.mem.Allocator, in: Inputs, name: []const u8) ![]const u8 {
    if (in.approvals) |s| if (s.find(name)) |e| if (e.path.len > 0) return e.path;
    const guess = try std.fmt.allocPrint(a, "wasm-apps/{s}.wasm", .{name});
    if (in.exists(guess)) return guess;
    return std.fmt.allocPrint(a, "<{s} の .wasm>", .{name});
}

fn isApproved(in: Inputs, name: []const u8) bool {
    if (in.approvals) |s| return s.find(name) != null;
    return false;
}

fn cmds(a: std.mem.Allocator, list: anytype) ![]const []const u8 {
    var out = std.ArrayListUnmanaged([]const u8){};
    inline for (list) |c| try out.append(a, c);
    return out.toOwnedSlice(a);
}

fn affectedOf(a: std.mem.Allocator, h: Health, node: []const u8) ![]const u8 {
    var buf = std.ArrayListUnmanaged(u8){};
    for (h.impacts) |im| for (im.because) |b| if (std.mem.eql(u8, b, node)) {
        if (buf.items.len > 0) try buf.appendSlice(a, ", ");
        try buf.appendSlice(a, im.node);
        break;
    };
    return buf.toOwnedSlice(a);
}

fn kindOf(h: Health, name: []const u8) []const u8 {
    for (h.nodes) |n| if (std.mem.eql(u8, n.name, name)) return n.kind;
    return "";
}

pub fn suggest(a: std.mem.Allocator, in: Inputs) ![]Suggestion {
    var out = std.ArrayListUnmanaged(Suggestion){};
    var seen = std.StringHashMapUnmanaged(void){};

    if (in.health) |payload| {
        const h = try std.json.parseFromSliceLeaky(Health, a, payload, .{ .ignore_unknown_fields = true });
        for (h.problems) |p| {
            const st = p.status;
            const aff = try affectedOf(a, h, p.node);
            const tail = if (aff.len > 0) try std.fmt.allocPrint(a, " (そのせいで {s} も止まっています)", .{aff}) else "";
            const eq = std.mem.eql;
            if (eq(u8, st, "approval_required")) {
                const path = try wasmPath(a, in, p.node);
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} は承認待ちで起動していません{s}。増えた権限 (★) を確かめて承認します", .{ p.node, tail }), .commands = try cmds(a, .{ try std.fmt.allocPrint(a, "weave add {s}", .{path}), "weave up" }) });
            } else if (eq(u8, st, "missing")) {
                const c: []const []const u8 = if (isApproved(in, p.node))
                    try cmds(a, .{"weave up"})
                else
                    try cmds(a, .{ try std.fmt.allocPrint(a, "weave add {s}", .{try wasmPath(a, in, p.node)}), "weave up" });
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} が起動していません{s}。{s}", .{ p.node, tail, if (isApproved(in, p.node)) "承認済みなので、プラグインを指定しない weave up で起動します" else "承認すると、次からプラグインを指定しない weave up で起動します" }), .commands = c });
            } else if (eq(u8, st, "quarantined") and eq(u8, kindOf(h, p.node), "wrapped")) {
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "ラップしたツール {s} を止めています: {s}。時間が過ぎれば自動で戻ります。止まり続けるなら宣言 (送ってよい操作と頻度) を確かめます", .{ p.node, p.action }), .commands = try cmds(a, .{ try std.fmt.allocPrint(a, "weave wrap show {s}", .{p.node}), "weave history --since 10m" }) });
            } else if (eq(u8, st, "quarantined")) {
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} は何度も落ちたので止めています{s}。直前に何が来たかを履歴で確かめてから起動し直します", .{ p.node, tail }), .commands = try cmds(a, .{ "weave history --since 10m", "weave up" }) });
            } else if (eq(u8, st, "disconnected")) {
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} がつながっていません{s}。OBS が起動しているか、つながるかを確かめます (戻れば自動でつながります)", .{ p.node, tail }), .commands = try cmds(a, .{"weave setup"}) });
            } else if (eq(u8, st, "restarting")) {
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} は自動で作り直しています。数秒で戻るので、待ちます", .{p.node}) });
            } else {
                try out.append(a, .{ .node = p.node, .why = try std.fmt.allocPrint(a, "{s} が止まっています ({s}){s}。{s}", .{ p.node, st, tail, p.action }), .commands = try cmds(a, .{"weave history --since 10m"}) });
            }
            try seen.put(a, p.node, {});
        }
        for (h.obs_problems) |o| {
            try out.append(a, .{ .node = o.plugin, .why = try std.fmt.allocPrint(a, "{s} の {s} を OBS が断っています。{s}", .{ o.plugin, o.request, o.action }) });
        }
        // 目安を超えたが、知らせるだけにしているラップしたツール (#85)。止めるか、その速さを許すかは人が決める
        for (h.rate_warnings) |r| {
            const allow = rateToAllow(r.peak_per_sec, r.limit_per_sec);
            try out.append(a, .{ .node = r.node, .why = try std.fmt.allocPrint(a, "{s} が OBS を目安より速く操作しています: {s}。暴走なら「目安を超えたら止める」に、演出で必要な速さなら目安を上げます", .{ r.node, r.reason }), .commands = try cmds(a, .{ try std.fmt.allocPrint(a, "weave wrap on-excess {s} pause", .{r.node}), try std.fmt.allocPrint(a, "weave wrap rate {s} {d}", .{ r.node, allow }) }) });
            try seen.put(a, r.node, {});
        }
    }

    // 履歴: 直近 30 分に 3 回以上止まった / 拒否が続いている (いまは動いていても)
    var downs = std.StringHashMapUnmanaged(u32){};
    var denies = std.StringHashMapUnmanaged(u32){};
    const since = in.now_ms - 30 * 60 * 1000;
    for (in.history) |line| {
        const e = std.json.parseFromSliceLeaky(Entry, a, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (e.ts < since or e.node.len == 0) continue;
        if (std.mem.eql(u8, e.kind, "down")) {
            // 起動していない・承認待ちは「落ちた」ではない (起動し直すたびに数えると、繰り返し落ちているように見える)
            if (std.mem.eql(u8, e.status, "missing") or std.mem.eql(u8, e.status, "approval_required")) continue;
            const g = try downs.getOrPut(a, e.node);
            g.value_ptr.* = if (g.found_existing) g.value_ptr.* + 1 else 1;
        } else if (std.mem.eql(u8, e.kind, "security") and std.mem.eql(u8, e.event, "limit_exceeded")) {
            // 上限で止めるたびに作り直している。作り直しは速いと down として残らないので、これも 1 回と数える
            const g = try downs.getOrPut(a, e.node);
            g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + e.n;
        } else if (std.mem.eql(u8, e.kind, "security") and std.mem.eql(u8, e.event, "acl_denied")) {
            const g = try denies.getOrPut(a, e.node);
            g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + e.n;
        }
    }
    var di = downs.iterator();
    while (di.next()) |kv| {
        if (kv.value_ptr.* < 3 or seen.contains(kv.key_ptr.*)) continue;
        try out.append(a, .{ .node = kv.key_ptr.*, .why = try std.fmt.allocPrint(a, "{s} はこの 30 分で {d} 回止まっています。いまは動いていても、同じ入力でまた止まるかもしれません。前後に何があったかを確かめます", .{ kv.key_ptr.*, kv.value_ptr.* }), .commands = try cmds(a, .{"weave history --since 30m"}) });
    }
    var ni = denies.iterator();
    while (ni.next()) |kv| {
        if (kv.value_ptr.* < 5 or seen.contains(kv.key_ptr.*)) continue;
        const wrapped = in.exists(try std.fmt.allocPrint(a, ".weave/wrap/{s}.json", .{kv.key_ptr.*}));
        const c: []const []const u8 = if (wrapped)
            try cmds(a, .{ try std.fmt.allocPrint(a, "weave wrap show {s}", .{kv.key_ptr.*}), "weave history --since 30m" })
        else
            try cmds(a, .{ "weave list", "weave history --since 30m" });
        try out.append(a, .{ .node = kv.key_ptr.*, .why = try std.fmt.allocPrint(a, "{s} が宣言にない操作をこの 30 分で {d} 回しようとして、拒否しました。乗っ取りか、宣言 (許した操作) が足りないかのどちらかです。どちらか確かめます", .{ kv.key_ptr.*, kv.value_ptr.* }), .commands = c });
    }

    if (in.lock_advice) |adv| try out.append(a, .{ .node = "OBS", .why = adv, .commands = try cmds(a, .{"weave setup --lock-obs"}) });
    return out.toOwnedSlice(a);
}

/// 「この速さを許す」ときの新しい目安: 見えた速さより 2 割多く (今の目安よりは必ず大きく)
pub fn rateToAllow(peak: u32, limit: u32) u32 {
    const want = (peak * 6 + 4) / 5;
    return @max(want, limit + 1);
}

pub fn print(out: *std.Io.Writer, running: bool, overall: []const u8, list: []const Suggestion) !void {
    if (!running) try out.print("WEAVE が動いていないので、履歴と設定だけから提案します (動いていれば、いまの状態も見ます)\n\n", .{});
    if (list.len == 0) {
        try out.print("いま直すものは見つかりませんでした{s}\n", .{if (running and std.mem.eql(u8, overall, "ok")) " (すべて動いています)" else ""});
        return;
    }
    try out.print("次にやること (提案です。WEAVE は実行しません)\n", .{});
    for (list, 1..) |s, i| {
        try out.print("\n  {d}. {s}\n", .{ i, s.why });
        for (s.commands) |c| try out.print("     $ {s}\n", .{c});
    }
}

pub fn printJson(out: *std.Io.Writer, running: bool, overall: []const u8, list: []const Suggestion) !void {
    try out.print("{f}\n", .{std.json.fmt(.{ .running = running, .overall = overall, .suggestions = list }, .{})});
}

pub const HealthMsg = struct { json: []const u8, overall: []const u8 };

/// つないだ直後の WebSocket から、健康状態の最新値を 1 つ読む (保持されているので、つないだらすぐ届く)。
/// 2 秒待って来なければ null
pub fn readHealth(a: std.mem.Allocator, s: std.net.Stream) ?HealthMsg {
    const ws = @import("transport/ws_proto.zig");
    const tv = std.posix.timeval{ .sec = 2, .usec = 0 };
    std.posix.setsockopt(s.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const f = ws.readMessage(s, a, 16 << 20) catch return null;
        if (f.opcode != .text) continue;
        const M = struct { topic: []const u8 = "", payload: std.json.Value = .null };
        const m = std.json.parseFromSliceLeaky(M, a, f.payload, .{ .ignore_unknown_fields = true }) catch continue;
        if (!std.mem.eql(u8, m.topic, "core.health.summary") or m.payload != .object) continue;
        const json = std.fmt.allocPrint(a, "{f}", .{std.json.fmt(m.payload, .{})}) catch return null;
        var overall: []const u8 = "unknown";
        if (m.payload.object.get("overall")) |o| if (o == .string) {
            overall = o.string;
        };
        return .{ .json = json, .overall = overall };
    }
    return null;
}

/// 履歴を古い順に読む (ローテーション済みのぶんも)
pub fn readHistory(a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var lines = std.ArrayListUnmanaged([]const u8){};
    for (try journal.generations(a, path)) |p| {
        const content = std.fs.cwd().readFileAlloc(a, p, 64 << 20) catch continue;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |l| if (l.len > 0) try lines.append(a, l);
    }
    return lines.toOwnedSlice(a);
}

// ============================================================
// テスト
// ============================================================

fn noFiles(_: []const u8) bool {
    return false;
}

fn onlyWrapFile(p: []const u8) bool {
    return std.mem.eql(u8, p, ".weave/wrap/hype_bot.json");
}

test "suggest: unapproved / missing / quarantined plugin / wrapped tool / disconnected OBS / OBS refusing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store = approval.Store{};
    try store.upsert(a, .{ .name = "score_tool", .digest = "x", .permissions = .{}, .path = "/home/me/p/score_tool.wasm" });
    const health =
        \\{"overall":"trouble","nodes":[{"name":"hype_bot","kind":"wrapped","status":"quarantined"},{"name":"loop","kind":"wasm","status":"quarantined"}],
        \\ "problems":[{"node":"countdown","status":"approval_required","action":""},{"node":"score_tool","status":"missing","action":""},
        \\   {"node":"loop","status":"quarantined","action":""},{"node":"hype_bot","status":"quarantined","action":"1 秒に 26 回"},
        \\   {"node":"ObsEgress","status":"disconnected","action":""},{"node":"tick","status":"restarting","action":""}],
        \\ "impacts":[{"node":"scoreboard","because":["score_tool"]}],
        \\ "obs_problems":[{"plugin":"subgoal","target":"Timr","request":"SetInputSettings","action":"もしかして「Timer」?"}]}
    ;
    const list = try suggest(a, .{ .health = health, .now_ms = 0, .approvals = &store, .exists = noFiles });
    try std.testing.expectEqual(@as(usize, 7), list.len);
    try std.testing.expectEqualStrings("weave add <countdown の .wasm>", list[0].commands[0]);
    // 承認済みで起動していないだけなら weave up だけ。影響も言う
    try std.testing.expectEqual(@as(usize, 1), list[1].commands.len);
    try std.testing.expectEqualStrings("weave up", list[1].commands[0]);
    try std.testing.expect(std.mem.indexOf(u8, list[1].why, "そのせいで scoreboard も止まっています") != null);
    try std.testing.expectEqualStrings("weave history --since 10m", list[2].commands[0]);
    try std.testing.expectEqualStrings("weave wrap show hype_bot", list[3].commands[0]);
    try std.testing.expectEqualStrings("weave setup", list[4].commands[0]);
    try std.testing.expectEqual(@as(usize, 0), list[5].commands.len); // 作り直し中: 待つ
    try std.testing.expect(std.mem.indexOf(u8, list[6].why, "もしかして「Timer」?") != null);
}

test "suggest: from history alone (WEAVE not running) — repeated stops, repeated denials, OBS lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now: i64 = 10_000_000;
    const hist = [_][]const u8{
        "{\"ts\":9000000,\"kind\":\"down\",\"node\":\"loop\",\"status\":\"restarting\"}",
        "{\"ts\":9100000,\"kind\":\"down\",\"node\":\"loop\",\"status\":\"restarting\"}",
        "{\"ts\":9200000,\"kind\":\"down\",\"node\":\"loop\",\"status\":\"quarantined\"}",
        "{\"ts\":1000,\"kind\":\"down\",\"node\":\"old\",\"status\":\"missing\"}", // 30 分より前
        "{\"ts\":1000,\"kind\":\"down\",\"node\":\"old\",\"status\":\"missing\"}",
        "{\"ts\":1000,\"kind\":\"down\",\"node\":\"old\",\"status\":\"missing\"}",
        "{\"ts\":9300000,\"kind\":\"security\",\"event\":\"acl_denied\",\"node\":\"hype_bot\",\"n\":12}",
        // 起動していない・承認待ちは、何度起動し直しても「落ちた」とは数えない
        "{\"ts\":9400000,\"kind\":\"down\",\"node\":\"tool\",\"status\":\"missing\"}",
        "{\"ts\":9500000,\"kind\":\"down\",\"node\":\"tool\",\"status\":\"missing\"}",
        "{\"ts\":9600000,\"kind\":\"down\",\"node\":\"tool\",\"status\":\"approval_required\"}",
    };
    const list = try suggest(a, .{ .health = null, .history = &hist, .now_ms = now, .lock_advice = "lock it", .exists = onlyWrapFile });
    try std.testing.expectEqual(@as(usize, 3), list.len);
    var saw_loop = false;
    var saw_bot = false;
    for (list) |s| {
        if (std.mem.eql(u8, s.node, "loop")) {
            saw_loop = true;
            try std.testing.expect(std.mem.indexOf(u8, s.why, "3 回止まっています") != null);
        }
        if (std.mem.eql(u8, s.node, "hype_bot")) {
            saw_bot = true;
            try std.testing.expectEqualStrings("weave wrap show hype_bot", s.commands[0]);
        }
    }
    try std.testing.expect(saw_loop and saw_bot);
    try std.testing.expectEqualStrings("weave setup --lock-obs", list[2].commands[0]);
}

test "suggest: a wrapped tool over its rate → stop at the limit, or allow that speed (#85)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const health =
        \\{"overall":"warn","nodes":[{"name":"hype_bot","kind":"wrapped","status":"active"}],"problems":[],"impacts":[],"obs_problems":[],
        \\ "rate_warnings":[{"node":"hype_bot","reason":"1 秒に 14 回の操作 (目安 10 回)","peak_per_sec":14,"limit_per_sec":10}]}
    ;
    const list = try suggest(a, .{ .health = health, .now_ms = 0, .exists = struct {
        fn f(_: []const u8) bool {
            return false;
        }
    }.f });
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expect(std.mem.indexOf(u8, list[0].why, "1 秒に 14 回の操作") != null);
    try std.testing.expectEqualStrings("weave wrap on-excess hype_bot pause", list[0].commands[0]);
    try std.testing.expectEqualStrings("weave wrap rate hype_bot 17", list[0].commands[1]);
    try std.testing.expectEqual(@as(u32, 11), rateToAllow(9, 10)); // 目安よりは必ず大きく
}
