//! すぐ使い始めるためのコマンド (weave CLI から呼ぶ)。
//!
//!   weave setup                  OBS の WebSocket 設定を読み取り、つながるか確かめて weave.json に書く (配信者向け)
//!   weave setup --lock-obs       OBS の WebSocket パスワードを WEAVE だけが知るものに変える (ツールが 4455 に直結するのをふさぐ)
//!   weave setup --unlock-obs     元のパスワードに戻す
//!   weave wrap add <name>        既存ツールを WEAVE の下に置く (OBS の接続先を 4456 に変えるだけ)
//!   weave wrap list / show / lock / remove
//!   weave dev <name>             プラグインをビルドして起動し、保存するたびに作り直す (開発者向け)

const std = @import("std");
const platform = @import("common/platform.zig");
const ws = @import("transport/ws_proto.zig");
const approval = @import("security/approval.zig");
const gate = @import("builtin/obs_gate.zig");
const ObsEgressNode = @import("builtin/obs.zig").ObsEgressNode;

const WRAP_DIR = ".weave/wrap";

fn stdoutWriter(buf: []u8) std.fs.File.Writer {
    return std.fs.File.stdout().writer(buf);
}

fn ask(out: *std.Io.Writer, question: []const u8) !bool {
    try out.print("{s} [y/N] ", .{question});
    try out.flush();
    var in_buf: [256]u8 = undefined;
    var in_r = std.fs.File.stdin().reader(&in_buf);
    const line = in_r.interface.takeDelimiterExclusive('\n') catch "";
    const ans = std.mem.trim(u8, line, " \t\r");
    return std.mem.eql(u8, ans, "y") or std.mem.eql(u8, ans, "Y") or std.mem.eql(u8, ans, "yes");
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 48) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
    return true;
}

fn randomPassword(buf: *[22]u8) []const u8 {
    var raw: [16]u8 = undefined;
    std.crypto.random.bytes(&raw);
    return std.base64.url_safe_no_pad.Encoder.encode(buf, &raw);
}

fn weight(w: approval.Weight) []const u8 {
    return switch (w) {
        .normal => "",
        .sensitive => "  (要注意)",
        .strong => "  (強い権限)",
    };
}

/// 許す操作 1 つ ("SetInputSettings" / "SetInputSettings:OverlayText") を、配信者の言葉にする
fn describeAllow(a: []const u8) struct { text: []const u8, target: ?[]const u8, weight: approval.Weight } {
    const colon = std.mem.indexOfScalar(u8, a, ':');
    const rt = if (colon) |c| a[0..c] else a;
    var tb: [160]u8 = undefined;
    const topic = std.fmt.bufPrint(&tb, "core.obs.request.{s}", .{rt}) catch rt;
    const d = if (std.mem.startsWith(u8, rt, "Get")) approval.Description{ .text = "OBS の状態を読む", .weight = .normal } else approval.describePublish(topic);
    return .{ .text = d.text, .target = if (colon) |c| a[c + 1 ..] else null, .weight = d.weight };
}

fn printAllow(out: *std.Io.Writer, allow: []const []const u8) !void {
    for (allow) |a| {
        const d = describeAllow(a);
        if (d.target) |t| {
            try out.print("    - {s} … 対象「{s}」だけ{s}\n", .{ d.text, t, weight(d.weight) });
        } else {
            try out.print("    - {s}  (どの対象でも){s}\n", .{ d.text, weight(d.weight) });
        }
    }
}

// ------------------------------------------------------------------ weave wrap

const SpecFile = struct {
    arena: std.heap.ArenaAllocator,
    spec: gate.Spec,
    path: []const u8,

    fn load(allocator: std.mem.Allocator, name: []const u8) !SpecFile {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ WRAP_DIR, name });
        const bytes = try std.fs.cwd().readFileAlloc(a, path, 1 << 20);
        const spec = try std.json.parseFromSliceLeaky(gate.Spec, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return .{ .arena = arena, .spec = spec, .path = path };
    }

    fn save(self: *SpecFile) !void {
        const out = try std.fmt.allocPrint(self.arena.allocator(), "{f}\n", .{std.json.fmt(self.spec, .{ .whitespace = .indent_2 })});
        try std.fs.cwd().makePath(WRAP_DIR);
        try std.fs.cwd().writeFile(.{ .sub_path = self.path, .data = out });
    }
};

fn printConnect(out: *std.Io.Writer, name: []const u8, password: []const u8) !void {
    try out.print(
        \\
        \\  {s} の「OBS の接続設定」を次のように変えてください (ツール自体は変えなくて大丈夫です):
        \\      サーバー (ホスト)  127.0.0.1
        \\      ポート             {d}      ← OBS の 4455 ではなく WEAVE
        \\      パスワード         {s}
        \\
        \\  WEAVE を起動し直すと有効になります (weave up)。
        \\
    , .{ name, gate.DEFAULT_PORT, password });
}

pub fn cmdWrap(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const sub = if (args.len >= 1) args[0] else "list";
    const rest = if (args.len >= 1) args[1..] else args;
    if (std.mem.eql(u8, sub, "add")) return wrapAdd(allocator, rest);
    if (std.mem.eql(u8, sub, "list")) return wrapList(allocator);
    if (std.mem.eql(u8, sub, "show")) return wrapShow(allocator, rest);
    if (std.mem.eql(u8, sub, "lock")) return wrapLock(allocator, rest);
    if (std.mem.eql(u8, sub, "remove")) return wrapRemove(rest);
    if (std.mem.eql(u8, sub, "rate")) return wrapRate(allocator, rest);
    if (std.mem.eql(u8, sub, "on-excess")) return wrapOnExcess(allocator, rest);
    wrapUsage();
}

fn wrapUsage() noreturn {
    std.debug.print(
        \\usage:
        \\  weave wrap add <name> [--allow SetSceneItemEnabled,Get*] [--rate 10] [--yes]
        \\                                   既存ツールを WEAVE の下に置く (--allow なしなら学習モード)
        \\  weave wrap list                  ラップしたツールの一覧
        \\  weave wrap show <name>           接続先とパスワードを表示
        \\  weave wrap lock <name>           学習モードで使った操作だけを許す宣言にする
        \\  weave wrap remove <name>         ラップをやめる
        \\  weave wrap rate <name> <回数>    1 秒あたりの操作の目安を変える (演出で必要な速さを許す)
        \\  weave wrap on-excess <name> warn|pause
        \\                                   目安を超えたとき: warn = 知らせるだけ (3 倍を超えたら止める) / pause = すぐ止める
        \\
    , .{});
    std.process.exit(2);
}

fn wrapAdd(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var name: ?[]const u8 = null;
    var allow = std.ArrayListUnmanaged([]const u8){};
    var rate: f64 = 10;
    var yes = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--allow") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.tokenizeScalar(u8, args[i], ',');
            while (it.next()) |x| try allow.append(allocator, std.mem.trim(u8, x, " "));
        } else if (std.mem.eql(u8, args[i], "--rate") and i + 1 < args.len) {
            i += 1;
            rate = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, args[i], "--yes") or std.mem.eql(u8, args[i], "-y")) {
            yes = true;
        } else name = args[i];
    }
    const n = name orelse wrapUsage();
    if (!validName(n)) {
        std.debug.print("weave wrap: name must be [A-Za-z0-9_-]\n", .{});
        std.process.exit(2);
    }
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ WRAP_DIR, n });
    if (std.fs.cwd().access(path, .{})) |_| {
        try out.print("'{s}' はもうラップしています (接続先: weave wrap show {s})\n", .{ n, n });
        return out.flush();
    } else |_| {}

    const learn = allow.items.len == 0;
    try out.print("\n既存ツール '{s}' を WEAVE の下に置きます\n", .{n});
    if (learn) {
        try out.print(
            \\  学習モード: しばらく普段どおりに使ってもらい、実際に使った操作を記録します。
            \\  (配信・録画の停止だけは学習モードでも通しません)
            \\  記録がたまったら weave wrap lock {s} で「その操作だけ」を許す宣言にします。
            \\
        , .{n});
    } else {
        try out.print("  このツールに許す OBS の操作:\n", .{});
        try printAllow(out, allow.items);
        try out.print("  それ以外の操作 (配信の停止など) は OBS に届きません。\n", .{});
    }
    try out.print("  操作の上限: 1 秒に {d} 回まで。超えたらこのツールだけを 10 秒止め、画面を元に戻します。\n\n", .{@as(u32, @intFromFloat(rate))});
    if (!yes and !try ask(out, "このツールをラップしますか?")) {
        try out.print("やめました (何も変えていません)\n", .{});
        return out.flush();
    }

    var pwb: [22]u8 = undefined;
    var sf = SpecFile{ .arena = std.heap.ArenaAllocator.init(allocator), .path = path, .spec = .{
        .name = n,
        .password = randomPassword(&pwb),
        .mode = if (learn) "learn" else "enforce",
        .allow = allow.items,
        .rate_per_sec = rate,
        .burst = rate * 2,
    } };
    defer sf.arena.deinit();
    try sf.save();
    try out.print("ラップしました → {s}\n", .{path});
    try printConnect(out, n, sf.spec.password);
    try out.flush();
}

fn wrapShow(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) wrapUsage();
    var sf = SpecFile.load(allocator, args[0]) catch {
        std.debug.print("weave wrap: '{s}' はラップしていません (weave wrap list)\n", .{args[0]});
        std.process.exit(1);
    };
    defer sf.arena.deinit();
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    try out.print("{s} ({s})\n", .{ sf.spec.name, if (std.mem.eql(u8, sf.spec.mode, "learn")) "学習モード" else "宣言どおりに通す" });
    if (sf.spec.allow.len > 0) {
        try out.print("  許す操作:\n", .{});
        try printAllow(out, sf.spec.allow);
    }
    if (sf.spec.learned.len > 0) {
        try out.print("  学習モードで使った操作:\n", .{});
        try printAllow(out, sf.spec.learned);
    }
    try printConnect(out, sf.spec.name, sf.spec.password);
    try out.flush();
}

fn wrapList(allocator: std.mem.Allocator) !void {
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    var dir = std.fs.cwd().openDir(WRAP_DIR, .{ .iterate = true }) catch {
        try out.print("ラップしたツールはありません (weave wrap add <name>)\n", .{});
        return out.flush();
    };
    defer dir.close();
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        var sf = SpecFile.load(allocator, e.name[0 .. e.name.len - 5]) catch continue;
        defer sf.arena.deinit();
        count += 1;
        const learn = std.mem.eql(u8, sf.spec.mode, "learn");
        try out.print("  {s:<20} {s}  許す操作 {d} 個{s}\n", .{ sf.spec.name, if (learn) "学習モード      " else "宣言どおりに通す", if (learn) sf.spec.learned.len else sf.spec.allow.len, if (learn) " (記録済み)" else "" });
    }
    if (count == 0) try out.print("ラップしたツールはありません (weave wrap add <name>)\n", .{});
    try out.flush();
}

/// ロックしたときに許す操作: 今の allow に、学習モードで使った操作を足したもの
fn lockedAllow(a: std.mem.Allocator, spec: gate.Spec) ![]const []const u8 {
    var merged = std.ArrayListUnmanaged([]const u8){};
    for (spec.allow) |x| try merged.append(a, x);
    for (spec.learned) |x| {
        if (!gate.matches(merged.items, x)) try merged.append(a, x);
    }
    return merged.toOwnedSlice(a);
}

/// パネルの「ラップしたツール」の 1 行 (#86)
pub const WrapInfo = struct {
    name: []const u8,
    learning: bool,
    /// 学習モードでつながった起動の回数
    learn_sessions: u32,
    /// ロックしたら許す操作 (学習モードなら、記録した操作。宣言どおりなら、今の allow)
    allow: []const []const u8,
    /// allow を配信者の言葉にしたもの (同じ順)
    allow_text: []const []const u8,
    rate_per_sec: f64,
    /// 十分に学習したのでロックを勧める
    ready: bool,
};

/// 学習モードで、この回数以上つながって記録があれば、ロックを勧める
pub const LEARN_SESSIONS_ENOUGH: u32 = 3;

/// .weave/wrap/*.json の一覧 (名前順)
pub fn listWraps(a: std.mem.Allocator) ![]WrapInfo {
    var out = std.ArrayListUnmanaged(WrapInfo){};
    var dir = std.fs.cwd().openDir(WRAP_DIR, .{ .iterate = true }) catch return out.toOwnedSlice(a);
    defer dir.close();
    var it = dir.iterate();
    while (try it.next()) |e| {
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const name = e.name[0 .. e.name.len - 5];
        if (!validName(name)) continue;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ WRAP_DIR, e.name });
        const bytes = std.fs.cwd().readFileAlloc(a, path, 1 << 20) catch continue;
        const spec = std.json.parseFromSliceLeaky(gate.Spec, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        const learning = std.mem.eql(u8, spec.mode, "learn");
        const allow = try lockedAllow(a, spec);
        const texts = try a.alloc([]const u8, allow.len);
        for (allow, 0..) |x, i| {
            const d = describeAllow(x);
            texts[i] = if (d.target) |t| try std.fmt.allocPrint(a, "{s} (「{s}」だけ)", .{ d.text, t }) else try std.fmt.allocPrint(a, "{s} (どの対象でも)", .{d.text});
        }
        try out.append(a, .{
            .name = spec.name,
            .learning = learning,
            .learn_sessions = spec.learn_sessions,
            .allow = allow,
            .allow_text = texts,
            .rate_per_sec = spec.rate_per_sec,
            .ready = learning and allow.len > 0 and spec.learn_sessions >= LEARN_SESSIONS_ENOUGH,
        });
    }
    std.mem.sort(WrapInfo, out.items, {}, struct {
        fn lt(_: void, x: WrapInfo, y: WrapInfo) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out.toOwnedSlice(a);
}

/// 学習モードで使った操作だけを許す宣言にする (weave wrap lock と同じ)。許すことになった操作の数を返す。
/// expect_count を渡すと、画面で見せた数と違えば (見せた後に記録が増えた) 書き換えない
pub fn lockWrap(allocator: std.mem.Allocator, name: []const u8, expect_count: ?usize) !usize {
    if (!validName(name)) return error.BadName;
    var sf = SpecFile.load(allocator, name) catch return error.NotWrapped;
    defer sf.arena.deinit();
    const allow = try lockedAllow(sf.arena.allocator(), sf.spec);
    if (allow.len == 0) return error.NothingLearned;
    if (expect_count) |n| if (n != allow.len) return error.Changed;
    sf.spec.allow = @constCast(allow);
    sf.spec.mode = "enforce";
    try sf.save();
    return allow.len;
}

fn wrapLock(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) wrapUsage();
    const yes = args.len >= 2 and (std.mem.eql(u8, args[1], "--yes") or std.mem.eql(u8, args[1], "-y"));
    var sf = SpecFile.load(allocator, args[0]) catch {
        std.debug.print("weave wrap: '{s}' はラップしていません\n", .{args[0]});
        std.process.exit(1);
    };
    defer sf.arena.deinit();
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    const a = sf.arena.allocator();
    var merged = std.ArrayListUnmanaged([]const u8){};
    try merged.appendSlice(a, try lockedAllow(a, sf.spec));
    if (merged.items.len == 0) {
        try out.print("まだ操作の記録がありません。WEAVE を起動して、{s} を普段どおりに使ってみてください\n", .{sf.spec.name});
        return out.flush();
    }
    try out.print("\n{s} に、これからは次の操作だけを許します:\n", .{sf.spec.name});
    try printAllow(out, merged.items);
    try out.print("  それ以外 (配信の停止など) は OBS に届きません。\n\n", .{});
    if (!yes and !try ask(out, "この宣言にしますか?")) {
        try out.print("やめました\n", .{});
        return out.flush();
    }
    sf.spec.allow = merged.items;
    sf.spec.mode = "enforce";
    try sf.save();
    try out.print("宣言にしました → {s}\n  起動中の WEAVE はすぐに読み直します (起動し直す必要はありません)\n", .{sf.path});
    try out.flush();
}

pub const WrapEditError = error{ BadName, NotWrapped, BadValue };

/// 1 秒あたりの操作の目安を変える (瞬間的な上限 burst は、その 2 倍より小さければ 2 倍にする)。
/// 起動中の WEAVE はファイルの更新に気づいて読み直す。パネルの「この速さを許す」からも呼ぶ
pub fn setWrapRate(allocator: std.mem.Allocator, name: []const u8, rate: u32) !void {
    if (!validName(name)) return error.BadName;
    if (rate == 0 or rate > 1000) return error.BadValue;
    var sf = SpecFile.load(allocator, name) catch return error.NotWrapped;
    defer sf.arena.deinit();
    sf.spec.rate_per_sec = @floatFromInt(rate);
    sf.spec.burst = @max(sf.spec.burst, @as(f64, @floatFromInt(rate)) * 2);
    try sf.save();
}

/// 目安を超えたときの扱いを変える ("warn" | "pause")。パネルの「超えたら止める」からも呼ぶ
pub fn setWrapOnExcess(allocator: std.mem.Allocator, name: []const u8, mode: []const u8) !void {
    if (!validName(name)) return error.BadName;
    if (!std.mem.eql(u8, mode, "warn") and !std.mem.eql(u8, mode, "pause")) return error.BadValue;
    var sf = SpecFile.load(allocator, name) catch return error.NotWrapped;
    defer sf.arena.deinit();
    sf.spec.on_excess = mode;
    try sf.save();
}

fn wrapEditFailed(name: []const u8, err: anyerror) noreturn {
    switch (err) {
        error.NotWrapped, error.BadName => std.debug.print("weave wrap: '{s}' はラップしていません (weave wrap list)\n", .{name}),
        else => std.debug.print("weave wrap: 書き換えられませんでした ({any})\n", .{err}),
    }
    std.process.exit(1);
}

fn wrapRate(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) wrapUsage();
    const rate = std.fmt.parseInt(u32, args[1], 10) catch wrapUsage();
    if (rate == 0 or rate > 1000) {
        std.debug.print("weave wrap rate: 回数は 1〜1000 で指定してください\n", .{});
        std.process.exit(2);
    }
    setWrapRate(allocator, args[0], rate) catch |err| wrapEditFailed(args[0], err);
    std.debug.print("{s}: 1 秒に {d} 回までを目安にしました。起動中の WEAVE はすぐに読み直します\n", .{ args[0], rate });
}

fn wrapOnExcess(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) wrapUsage();
    setWrapOnExcess(allocator, args[0], args[1]) catch |err| switch (err) {
        error.BadValue => {
            std.debug.print("weave wrap on-excess: warn か pause を指定してください\n", .{});
            std.process.exit(2);
        },
        else => wrapEditFailed(args[0], err),
    };
    std.debug.print("{s}: 目安を超えたら{s}。起動中の WEAVE はすぐに読み直します\n", .{ args[0], if (std.mem.eql(u8, args[1], "pause")) "すぐ止めます" else "まず知らせます (3 倍を超えたら止めます)" });
}

fn wrapRemove(args: []const []const u8) !void {
    if (args.len < 1 or !validName(args[0])) {
        std.debug.print("usage: weave wrap remove <name>\n", .{});
        std.process.exit(2);
    }
    var pb: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ WRAP_DIR, args[0] });
    std.fs.cwd().deleteFile(path) catch {
        std.debug.print("weave wrap: '{s}' はラップしていません\n", .{args[0]});
        std.process.exit(1);
    };
    std.debug.print("'{s}' のラップをやめました。ツールの接続先を OBS (4455) に戻してください\n", .{args[0]});
}

// ------------------------------------------------------------------ weave setup

const ObsWsConfig = struct {
    server_enabled: bool = false,
    server_port: u16 = 4455,
    auth_required: bool = false,
    server_password: []const u8 = "",
};

fn obsConfigPath(allocator: std.mem.Allocator) ?[]const u8 {
    const builtin = @import("builtin");
    const rel = "obs-studio/plugin_config/obs-websocket/config.json";
    if (builtin.os.tag == .windows) {
        const appdata = std.process.getEnvVarOwned(allocator, "APPDATA") catch return null;
        return std.fs.path.join(allocator, &.{ appdata, rel }) catch null;
    }
    const home = std.process.getEnvVarOwned(allocator, "HOME") catch return null;
    if (builtin.os.tag == .macos) return std.fs.path.join(allocator, &.{ home, "Library/Application Support", rel }) catch null;
    const xdg = std.process.getEnvVarOwned(allocator, "XDG_CONFIG_HOME") catch (std.fs.path.join(allocator, &.{ home, ".config" }) catch return null);
    return std.fs.path.join(allocator, &.{ xdg, rel }) catch null;
}

pub const SetupResult = struct {
    /// 見つけた OBS の WebSocket 設定ファイル (見つからなければ null)
    config_path: ?[]const u8 = null,
    server_enabled: bool = false,
    port: u16 = 4455,
    auth: bool = false,
    connected: bool = false,
    scenes: usize = 0,
    /// つながらなかった理由 (人の言葉で)
    problem: ?[]const u8 = null,
};

/// weave setup の中身 (パネルの「OBS とつなぐ」も使う, #112): OBS の WebSocket 設定を読み、つながるかを確かめ、
/// weave.json に接続先を書く (ほかの設定は残す)。つながらなくても書く (OBS を後から起動すればつながる)
pub fn obsSetup(allocator: std.mem.Allocator) !SetupResult {
    var r = SetupResult{};
    var cfg = ObsWsConfig{};
    if (obsConfigPath(allocator)) |p| {
        if (std.fs.cwd().readFileAlloc(allocator, p, 1 << 20)) |bytes| {
            if (std.json.parseFromSliceLeaky(ObsWsConfig, allocator, bytes, .{ .ignore_unknown_fields = true })) |c| {
                cfg = c;
                r.config_path = p;
            } else |_| {}
        } else |_| {}
    }
    r.server_enabled = cfg.server_enabled;
    r.port = cfg.server_port;
    r.auth = cfg.auth_required;
    const password: ?[]const u8 = if (cfg.auth_required) cfg.server_password else null;

    if (probeObs(allocator, cfg.server_port, password)) |scenes| {
        r.connected = true;
        r.scenes = scenes;
    } else |err| {
        r.problem = switch (err) {
            error.ConnectionRefused => if (r.config_path == null)
                "OBS の設定が見つからず、OBS にもつながりません。OBS を一度起動して「ツール → WebSocket サーバー設定」を開いてください"
            else if (!r.server_enabled)
                "OBS の WebSocket サーバーが無効です。OBS の「ツール → WebSocket サーバー設定」で「WebSocket サーバーを有効にする」にチェックを入れてください"
            else
                "OBS が起動していません。OBS を起動すれば、WEAVE は自動でつながります",
            error.AuthenticationFailed, error.PasswordRequired => "パスワードが合いません。OBS の「ツール → WebSocket サーバー設定」を確かめてください",
            else => @errorName(err),
        };
    }

    var root = std.json.ObjectMap.init(allocator);
    if (std.fs.cwd().readFileAlloc(allocator, "weave.json", 1 << 20)) |bytes| {
        if (std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{})) |v| {
            if (v == .object) root = v.object;
        } else |_| {}
    } else |_| {}
    try root.put("obs_host", .{ .string = "127.0.0.1" });
    try root.put("obs_port", .{ .integer = cfg.server_port });
    try root.put("obs_password", .{ .string = if (password) |p| p else "" });
    const text = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 })});
    try std.fs.cwd().writeFile(.{ .sub_path = "weave.json", .data = text });
    return r;
}

/// weave.json に OBS の接続先が書いてあるか (パネルが「OBS とつなぐ」を勧めるかどうかに使う)
pub fn obsConfigured(allocator: std.mem.Allocator) bool {
    const bytes = std.fs.cwd().readFileAlloc(allocator, "weave.json", 1 << 20) catch return false;
    defer allocator.free(bytes);
    const v = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return false;
    defer v.deinit();
    return v.value == .object and v.value.object.get("obs_port") != null;
}

/// OBS に実際につないで、シーンの数を返す
fn probeObs(allocator: std.mem.Allocator, port: u16, password: ?[]const u8) !usize {
    const addr = try std.net.Address.parseIp("127.0.0.1", port);
    const s = try std.net.tcpConnectToAddress(addr);
    defer s.close();
    try ws.clientHandshake(s, "127.0.0.1", port, "/", "");
    const hello = try ws.readMessage(s, allocator, 1 << 20);
    var hp = try std.json.parseFromSlice(std.json.Value, allocator, hello.payload, .{});
    defer hp.deinit();
    const d = hp.value.object.get("d") orelse return error.BadHello;
    var buf: [512]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    if (d.object.get("authentication")) |au| {
        const pw = password orelse return error.PasswordRequired;
        const secret = ObsEgressNode.authString(pw, au.object.get("salt").?.string, au.object.get("challenge").?.string);
        try w.print("{f}", .{std.json.fmt(.{ .op = 1, .d = .{ .rpcVersion = 1, .authentication = secret[0..], .eventSubscriptions = 0 } }, .{})});
    } else try w.print("{{\"op\":1,\"d\":{{\"rpcVersion\":1,\"eventSubscriptions\":0}}}}", .{});
    try ws.writeFrame(s, .text, w.buffered(), true);
    // 認証に失敗すると OBS は閉じる (close フレームを送らずに切ることもある)
    const ident = ws.readMessage(s, allocator, 1 << 20) catch return error.AuthenticationFailed;
    if (ident.opcode == .close) return error.AuthenticationFailed;
    try ws.writeFrame(s, .text, "{\"op\":6,\"d\":{\"requestType\":\"GetSceneList\",\"requestId\":\"setup\"}}", true);
    const res = try ws.readMessage(s, allocator, 4 << 20);
    var rp = try std.json.parseFromSlice(std.json.Value, allocator, res.payload, .{});
    defer rp.deinit();
    const rd = (rp.value.object.get("d") orelse return 0).object.get("responseData") orelse return 0;
    const scenes = rd.object.get("scenes") orelse return 0;
    return if (scenes == .array) scenes.array.items.len else 0;
}

pub fn cmdSetup(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var assume_yes = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "-y")) assume_yes = true;
    }
    for (args) |a| {
        if (std.mem.eql(u8, a, "--lock-obs")) return lockObs(allocator, assume_yes, true);
        if (std.mem.eql(u8, a, "--unlock-obs")) return lockObs(allocator, assume_yes, false);
    }
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    try out.print("WEAVE のセットアップ\n\n", .{});

    const r = try obsSetup(allocator);
    if (r.config_path) |p| {
        try out.print("  [ok] OBS の WebSocket 設定を見つけました ({s})\n", .{p});
    } else {
        try out.print(
            \\  [!] OBS の WebSocket 設定が見つかりません。
            \\      OBS を一度起動し、メニューの「ツール → WebSocket サーバー設定」を開いてください。
            \\
        , .{});
    }
    if (r.config_path != null and !r.server_enabled) {
        try out.print(
            \\  [!] OBS の WebSocket サーバーが無効です。
            \\      OBS の「ツール → WebSocket サーバー設定」で「WebSocket サーバーを有効にする」にチェックを入れてください。
            \\
        , .{});
    }
    if (r.connected) {
        try out.print("  [ok] OBS につながりました (ポート {d}、シーン {d} 個)\n", .{ r.port, r.scenes });
    } else {
        try out.print("  [!] OBS につながりませんでした: {s}\n      (設定は書いておくので、OBS を起動してから weave up で大丈夫です)\n", .{r.problem orelse "?"});
    }
    try out.print("  [ok] weave.json に OBS の接続先を書きました (パスワードを含むので人に渡さないでください)\n", .{});

    try out.print(
        \\
        \\準備ができました。
        \\  weave up                     WEAVE を起動 (OBS に自動でつながります。落ちてもすぐ戻ります)
        \\  http://127.0.0.1:3030        Inspector: 何がつながっていて、どこで何が起きたかを見る
        \\  weave wrap add <ツール名>    いま使っている OBS 連携ツールを WEAVE の下に置く (接続先を変えるだけ)
        \\  weave add <plugin.wasm>      プラグインを入れる (できることを確かめて承認)
        \\
    , .{});
    try out.flush();
}

// ------------------------------------------------------------------ weave setup --lock-obs / --unlock-obs
//
// ラップした既存ツール (ObsGate の下) は、接続先を 4455 (OBS 本体) に戻せば WEAVE を素通りできる (脅威モデル T14)。
// OBS の WebSocket パスワードを WEAVE だけが知る値に変え、ツールには 4456 とツールごとのパスワードだけを渡す。
// 限界: OBS の設定ファイルは同じユーザーなら読めるので、設定ファイルを読みにいく悪意あるツールまでは防げない。
//       防げるのは「前のパスワードのまま直接つなぐ」ツール (設定し直し忘れ・接続先を戻すだけの乗っ取り)。

const LOCK_BACKUP = ".weave/obs-websocket.before-lock.json";

/// OBS が WebSocket で応答しているか (動いている間に設定ファイルを書いても、OBS が終了時に上書きしてしまう)
fn obsListening(port: u16) bool {
    const addr = std.net.Address.parseIp("127.0.0.1", port) catch return false;
    const s = std.net.tcpConnectToAddress(addr) catch return false;
    s.close();
    return true;
}

/// JSON のオブジェクトを、ほかのフィールドを残したまま書き換えて、一時ファイル → rename で書く
fn writeJsonAtomic(allocator: std.mem.Allocator, path: []const u8, root: std.json.ObjectMap) !void {
    const text = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 })});
    const tmp = try std.fmt.allocPrint(allocator, "{s}.weave-tmp", .{path});
    try std.fs.cwd().writeFile(.{ .sub_path = tmp, .data = text });
    try std.fs.cwd().rename(tmp, path);
}

fn readObject(allocator: std.mem.Allocator, path: []const u8) !std.json.ObjectMap {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 1 << 20);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    if (v != .object) return error.InvalidConfig;
    return v.object;
}

fn setWeavePassword(allocator: std.mem.Allocator, password: []const u8, locked: bool) !void {
    var root = readObject(allocator, "weave.json") catch std.json.ObjectMap.init(allocator);
    try root.put("obs_password", .{ .string = password });
    try root.put("obs_locked", .{ .bool = locked });
    try writeJsonAtomic(allocator, "weave.json", root);
}

/// weave doctor 用: ラップしたツールがあるのに OBS をロックしていなければ、直結できることを知らせる文を返す
pub fn obsLockAdvice(allocator: std.mem.Allocator) ?[]const u8 {
    var wrapped: usize = 0;
    if (std.fs.cwd().openDir(WRAP_DIR, .{ .iterate = true })) |d| {
        var dir = d;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (e.kind == .file and std.mem.endsWith(u8, e.name, ".json")) wrapped += 1;
        }
    } else |_| {}
    if (wrapped == 0) return null;
    if (std.fs.cwd().access(LOCK_BACKUP, .{})) |_| return null else |_| {}
    return std.fmt.allocPrint(allocator, "ラップしたツールが {d} 個ありますが、OBS (4455) のパスワードはツールも知っている値のままです。接続先を 4455 に戻せば WEAVE を素通りできます → OBS を閉じて weave setup --lock-obs", .{wrapped}) catch null;
}

pub const LockPlan = struct {
    cfg_path: []const u8,
    cfg: std.json.ObjectMap,
    /// アンロックのとき: ロックする前の値
    backup: ?std.json.ObjectMap = null,
};

pub const LockCheck = union(enum) {
    ok: LockPlan,
    /// 変えない理由 (人に見せる文)
    refused: []const u8,
};

/// ロック / アンロックできるかを確かめる (まだ何も変えない)。CLI とパネル (weave gui) で共有する
pub fn checkObsLock(allocator: std.mem.Allocator, lock: bool) !LockCheck {
    const cfg_path = obsConfigPath(allocator) orelse return .{ .refused = "OBS の設定の場所が分かりません (HOME が設定されていません)" };
    const cfg = readObject(allocator, cfg_path) catch {
        return .{ .refused = try std.fmt.allocPrint(allocator, "OBS の WebSocket 設定が見つかりません ({s})。OBS を一度起動し、「ツール → WebSocket サーバー設定」を開いてから、OBS を閉じてやり直してください", .{cfg_path}) };
    };
    const port: u16 = if (cfg.get("server_port")) |v| (if (v == .integer) @intCast(v.integer) else 4455) else 4455;
    if (obsListening(port)) {
        return .{ .refused = try std.fmt.allocPrint(allocator, "OBS が動いています (ポート {d})。OBS を閉じてからやり直してください (動いている間に変えると、OBS が終了するときに元に戻してしまいます)", .{port}) };
    }
    const locked = if (std.fs.cwd().access(LOCK_BACKUP, .{})) |_| true else |_| false;
    if (lock) {
        if (locked) return .{ .refused = "もうロックしています。パスワードを作り直すなら、先に weave setup --unlock-obs で戻してください" };
        return .{ .ok = .{ .cfg_path = cfg_path, .cfg = cfg } };
    }
    const backup = readObject(allocator, LOCK_BACKUP) catch return .{ .refused = "ロックしていません (" ++ LOCK_BACKUP ++ " がありません)" };
    return .{ .ok = .{ .cfg_path = cfg_path, .cfg = cfg, .backup = backup } };
}

/// いまロックしているか (元の値の控えがあるか)
pub fn obsLocked() bool {
    std.fs.cwd().access(LOCK_BACKUP, .{}) catch return false;
    return true;
}

/// checkObsLock が ok を返した後に、実際に書き換える
pub fn applyObsLock(allocator: std.mem.Allocator, plan: LockPlan, lock: bool) !void {
    var cfg = plan.cfg;
    if (lock) {
        // 元の値を控える (認証の有無とパスワードだけ。ほかのフィールドは OBS の設定にそのまま残る)
        var backup = std.json.ObjectMap.init(allocator);
        try backup.put("auth_required", cfg.get("auth_required") orelse .{ .bool = false });
        try backup.put("server_password", cfg.get("server_password") orelse .{ .string = "" });
        try backup.put("config_path", .{ .string = plan.cfg_path });
        std.fs.cwd().makePath(".weave") catch {};
        try writeJsonAtomic(allocator, LOCK_BACKUP, backup);

        var raw: [24]u8 = undefined;
        std.crypto.random.bytes(&raw);
        var pw_buf: [32]u8 = undefined;
        const pw = std.base64.url_safe_no_pad.Encoder.encode(&pw_buf, &raw);
        try cfg.put("auth_required", .{ .bool = true });
        try cfg.put("server_password", .{ .string = pw });
        try writeJsonAtomic(allocator, plan.cfg_path, cfg);
        try setWeavePassword(allocator, pw, true);
    } else {
        const backup = plan.backup orelse return error.NotLocked;
        try cfg.put("auth_required", backup.get("auth_required") orelse .{ .bool = false });
        try cfg.put("server_password", backup.get("server_password") orelse .{ .string = "" });
        try writeJsonAtomic(allocator, plan.cfg_path, cfg);
        const old = if (backup.get("server_password")) |v| (if (v == .string) v.string else "") else "";
        const auth = if (backup.get("auth_required")) |v| (v == .bool and v.bool) else false;
        try setWeavePassword(allocator, if (auth) old else "", false);
        std.fs.cwd().deleteFile(LOCK_BACKUP) catch {};
    }
}

fn lockObs(allocator: std.mem.Allocator, assume_yes: bool, lock: bool) !void {
    var buf: [4096]u8 = undefined;
    var w = stdoutWriter(&buf);
    const out = &w.interface;
    defer out.flush() catch {};

    const plan = switch (try checkObsLock(allocator, lock)) {
        .ok => |p| p,
        .refused => |why| {
            try out.print("{s}\n", .{why});
            out.flush() catch {};
            std.process.exit(1);
        },
    };
    if (lock) {
        try out.print(
            \\OBS の WebSocket パスワードを、WEAVE だけが知る新しい値に変えます。
            \\  - これ以降、OBS (4455) に直接つなげるのは WEAVE だけになります
            \\  - いま OBS に直接つないでいるツールは、つながらなくなります。weave wrap add <名前> で 4456 につなぎ直してください
            \\  - 元のパスワードは {s} に控えておき、weave setup --unlock-obs で戻せます
            \\  - 限界: OBS の設定ファイルを読みにいくツールまでは防げません (同じユーザーなら読めるため)
            \\
        , .{LOCK_BACKUP});
        if (!assume_yes and !try ask(out, "変えますか?")) {
            try out.print("変えませんでした\n", .{});
            return;
        }
        try applyObsLock(allocator, plan, true);
        try out.print(
            \\[ok] OBS のパスワードを変えました ({s})。weave.json にも書きました (人に渡さないでください)
            \\  次: OBS を起動 → weave up。ツールは weave wrap add <名前> で 4456 につなぎます
            \\  元に戻す: OBS を閉じてから weave setup --unlock-obs
            \\
        , .{plan.cfg_path});
    } else {
        if (!assume_yes and !try ask(out, "OBS の WebSocket パスワードを、ロックする前の値に戻しますか?")) {
            try out.print("戻しませんでした\n", .{});
            return;
        }
        try applyObsLock(allocator, plan, false);
        try out.print("[ok] OBS のパスワードをロックする前の値に戻しました。OBS を起動し直すと効きます\n", .{});
    }
}

// ------------------------------------------------------------------ weave dev

fn repoRoot(allocator: std.mem.Allocator) ![]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_dir = try platform.selfExeDir(&dir_buf);
    // zig-out/bin → リポジトリ
    return std.fs.path.resolve(allocator, &.{ exe_dir, "..", ".." });
}

fn mtime(path: []const u8) i128 {
    const st = std.fs.cwd().statFile(path) catch return 0;
    return st.mtime;
}

fn buildPlugins(allocator: std.mem.Allocator, root: []const u8) bool {
    var child = std.process.Child.init(&.{ "zig", "build", "wasm" }, allocator);
    child.cwd = root;
    const term = child.spawnAndWait() catch return false;
    return term == .Exited and term.Exited == 0;
}

pub fn cmdDev(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1 or !validName(args[0])) {
        std.debug.print("usage: weave dev <name>   (wasm-apps/<name>.zig をビルドして起動し、保存するたびに作り直して差し替える)\n", .{});
        std.process.exit(2);
    }
    const name = args[0];
    const root = try repoRoot(allocator);
    const src = try std.fmt.allocPrint(allocator, "{s}/wasm-apps/{s}.zig", .{ root, name });
    const manifest = try std.fmt.allocPrint(allocator, "{s}/wasm-apps/{s}.json", .{ root, name });
    const wasm = try std.fmt.allocPrint(allocator, "{s}/wasm-apps/{s}.wasm", .{ root, name });
    if (mtime(src) == 0) {
        std.debug.print("weave dev: {s} がありません。先に weave init {s} でひな形を作ってください\n", .{ src, name });
        std.process.exit(1);
    }
    const exe = try std.fmt.allocPrint(allocator, "{s}/zig-out/bin/{s}", .{ root, platform.exeName("WEAVE") });
    const real_obs = if (std.fs.cwd().access("weave.json", .{})) |_| true else |_| false;

    std.debug.print(
        \\weave dev {s}
        \\  保存するたびに作り直し、動いている WEAVE のプラグインを差し替えます (Ctrl+C で終了)
        \\  (manifest を変えたときだけ、権限が変わりうるので WEAVE ごと起動し直します)
        \\  OBS: {s}
        \\  Inspector: http://127.0.0.1:3030  (左の「テスト用チャット」から試せます)
        \\
    , .{ name, if (real_obs) "weave.json の OBS につなぎます" else "OBS なし (送った操作を mock_obs_received.jsonl に記録)" });

    // WEAVE は --watch-plugins で動かし、ソースを変えたらビルドだけする (WEAVE が新しい .wasm を見つけて差し替える。
    // OBS とのつながり・Inspector・プラグインの状態はそのまま)。manifest を変えたときは権限が変わりうるので起動し直す (#33)
    var child: ?std.process.Child = null;
    var last_src: i128 = -1;
    var last_manifest: i128 = -1;
    while (true) {
        const src_m = mtime(src);
        const man_m = mtime(manifest);
        if (src_m != last_src or man_m != last_manifest) {
            const manifest_changed = man_m != last_manifest;
            last_src = src_m;
            last_manifest = man_m;
            std.debug.print("\n[dev] ビルドしています...\n", .{});
            if (!buildPlugins(allocator, root)) {
                std.debug.print("[dev] ビルドに失敗しました。直して保存すると、もう一度試します (動いているものはそのまま)\n", .{});
            } else if (child != null and !manifest_changed) {
                std.debug.print("[dev] ビルドしました。WEAVE が新しいコードに差し替えます (ログの「差し替えました」を見てください)\n", .{});
            } else {
                if (child) |*c| {
                    _ = c.kill() catch {};
                    child = null;
                }
                child = startDevWeave(allocator, exe, root, wasm, real_obs);
            }
        }
        std.Thread.sleep(400 * std.time.ns_per_ms);
    }
}

fn startDevWeave(allocator: std.mem.Allocator, exe: []const u8, root: []const u8, wasm: []const u8, real_obs: bool) ?std.process.Child {
    var argv = std.ArrayListUnmanaged([]const u8){};
    defer argv.deinit(allocator);
    argv.appendSlice(allocator, &.{ exe, "--no-twitch", "--approval-mode", "off", "--watch-plugins" }) catch return null;
    if (!real_obs) argv.append(allocator, "--mock-obs") catch return null;
    argv.append(allocator, wasm) catch return null;
    var c = std.process.Child.init(argv.items, allocator);
    c.cwd = root;
    c.spawn() catch |err| {
        std.debug.print("[dev] 起動できません: {any}\n", .{err});
        return null;
    };
    std.debug.print("[dev] 起動しました: {s}\n", .{wasm});
    return c;
}
