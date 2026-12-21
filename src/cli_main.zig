//! `weave` — WEAVE の統合 CLI
//!
//!   weave run [options] [plugin.wasm ...]    Core を起動 (WEAVE と同じ引数)
//!   weave up  [options] [plugin.wasm ...]    Supervisor 付きで起動 (落ちても即再起動)
//!   weave audit [node | --failure node]      影響範囲の監査 (weave-audit)
//!   weave key <generate|sign|verify> ...     署名 (weave-key)
//!   weave obs-sim [options]                  OBS WebSocket v5 シミュレータ (weave-obs-sim)
//!   weave topic pub <topic> <payload>        Inspector 経由で publish (ext.* のみ)
//!   weave topic echo [pattern]               イベントを表示 (Ctrl+C で終了)
//!   weave node ls                            ノード一覧 (セル・状態)
//!   weave doctor                             環境の自己診断
//!   weave add <plugin.wasm> [--yes]         プラグインの権限を人の言葉で見て承認する (.weave/approved.json)
//!   weave list / weave remove <name>         承認したプラグインの一覧 (今の状態つき) / 承認の取り消し
//!   weave init <name>                        プラグインのひな形 (wasm-apps/<name>.zig/.json)
//!   weave demo [name] [args]                 デモ台本 (demo/run_<name>_demo.sh) を実行。名前なしで一覧
//!
//! 接続先: --url ws://127.0.0.1:3030/ws (既定)  トークン: --token / WEAVE_DASHBOARD_TOKEN

const std = @import("std");
const platform = @import("common/platform.zig");
const ws = @import("transport/ws_proto.zig");
const pattern = @import("core/pattern.zig");
const Manifest = @import("core/manifest.zig").Manifest;
const approval = @import("security/approval.zig");
const signing = @import("security/signing.zig");
const blast = @import("audit/blast.zig");
const quick = @import("cli_quick.zig");
const history = @import("cli_history.zig");
const suggest_mod = @import("cli_suggest.zig");
const plugin = @import("cli_plugin.zig");
const gui = @import("cli_gui.zig");
const sinkLabel = plugin.sinkLabel;
const declared = plugin.declared;
const signatureStatus = plugin.signatureStatus;

const Conn = struct { host: []const u8, port: u16, path: []const u8, token: ?[]const u8 };

fn usage() void {
    std.debug.print(
        \\weave — WEAVE CLI
        \\
        \\  はじめに:
        \\  weave setup                             OBS の設定を読んでつながるか確かめる (配信者向け・最初に 1 回)
        \\  weave setup --lock-obs | --unlock-obs  OBS のパスワードを WEAVE だけが知る値にする (ツールの直結をふさぐ) / 戻す
        \\  weave wrap add <name>                   いま使っている OBS 連携ツールを WEAVE の下に置く (接続先を変えるだけ)
        \\  weave vts add <name> --plugin "<名前>"  VTube Studio を操作するツールを WEAVE の下に置く (ポートを 8002 に変えるだけ)
        \\  weave dev <name>                        プラグインをビルドして起動し、保存するたびに作り直す (開発者向け)
        \\
        \\  weave run [options] [plugin.wasm ...]   Core を起動
        \\  weave up  [options] [plugin.wasm ...]   Supervisor 付きで起動 (落ちても即再起動)
        \\  weave audit [node | --failure node]     影響範囲の監査
        \\  weave key <generate|sign|verify> ...    プラグイン署名
        \\  weave obs-sim [--port N] [--password P] OBS WebSocket v5 シミュレータ
        \\  weave topic pub <topic> <payload>       publish (Inspector の権限: ext.*)
        \\  weave topic echo [pattern]              イベントを表示
        \\  weave node ls                           ノード一覧
        \\  weave doctor                            自己診断
        \\  weave add <plugin.wasm> [--yes]         権限を確かめて承認する (承認したものは weave run だけで起動)
        \\    --deny <権限>                         その権限だけ外して承認する (宣言にあっても使わせない)
        \\    --edit                                承認済みのプラグインの、外す権限を選び直す
        \\  weave list                              承認したプラグインと今の状態
        \\  weave remove <name>                     承認を取り消す
        \\  weave init <name> [--lang zig|as]      プラグインのひな形を作る (as = AssemblyScript)
        \\  weave demo [name] [args]                デモ台本を実行 (名前なしで一覧)
        \\  weave record <file>                     全イベントを JSONL に記録 (weave run --replay <file> で再生)
        \\  weave history [--since 10m] [--last N]  止まった・戻った・止めた理由を時系列で (配信の後の振り返り)
        \\  weave gui [--port 3040] [--no-open]    コマンドなしで使う WEAVE パネルをブラウザで開く (起動・状態・承認・履歴)
        \\  weave suggest [--json]                  いまの状態と履歴から、次に打つコマンドを提案 (実行はしない)
        \\
        \\  共通: --url ws://127.0.0.1:3030/ws  --token <t> (または WEAVE_DASHBOARD_TOKEN)
        \\
    , .{});
}

fn execSibling(allocator: std.mem.Allocator, name: []const u8, rest: []const []const u8, extra_first: ?[]const u8) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try platform.selfExeDir(&dir_buf);
    const exe = if (@import("builtin").os.tag == .windows) try std.fmt.allocPrint(allocator, "{s}.exe", .{name}) else name;
    const path = try std.fs.path.join(allocator, &.{ dir, exe });
    var argv: std.ArrayListUnmanaged([]const u8) = .{};
    try argv.append(allocator, path);
    if (extra_first) |e| try argv.append(allocator, e);
    try argv.appendSlice(allocator, rest);
    if (@import("builtin").os.tag == .windows) {
        // Windows には exec が無いので、子として起動して終わるのを待ち、同じ終了コードで終わる
        var child = std.process.Child.init(argv.items, allocator);
        const term = child.spawnAndWait() catch |err| {
            std.debug.print("weave: failed to start {s}: {any}\n", .{ path, err });
            return err;
        };
        std.process.exit(switch (term) {
            .Exited => |c| c,
            else => 1,
        });
    }
    const err = std.process.execv(allocator, argv.items);
    std.debug.print("weave: failed to exec {s}: {any}\n", .{ path, err });
    return err;
}

fn parseConn(allocator: std.mem.Allocator, args: []const []const u8, rest: *std.ArrayListUnmanaged([]const u8)) !Conn {
    var url: []const u8 = "ws://127.0.0.1:3030/ws";
    var token: ?[]const u8 = std.process.getEnvVarOwned(allocator, "WEAVE_DASHBOARD_TOKEN") catch null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--url") and i + 1 < args.len) {
            i += 1;
            url = args[i];
        } else if (std.mem.eql(u8, args[i], "--token") and i + 1 < args.len) {
            i += 1;
            token = args[i];
        } else try rest.append(allocator, args[i]);
    }
    if (!std.mem.startsWith(u8, url, "ws://")) return error.UnsupportedUrl;
    const after = url["ws://".len..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    const hostport = after[0..slash];
    const path = if (slash < after.len) after[slash..] else "/ws";
    const colon = std.mem.lastIndexOfScalar(u8, hostport, ':') orelse return error.MissingPort;
    return .{ .host = hostport[0..colon], .port = try std.fmt.parseInt(u16, hostport[colon + 1 ..], 10), .path = path, .token = token };
}

fn connect(allocator: std.mem.Allocator, c: Conn) !std.net.Stream {
    const addr = try std.net.Address.resolveIp(c.host, c.port);
    const s = try std.net.tcpConnectToAddress(addr);
    errdefer s.close();
    var extra: [256]u8 = undefined;
    const hdr = if (c.token) |t| try std.fmt.bufPrint(&extra, "X-WEAVE-Token: {s}\r\n", .{t}) else "";
    ws.clientHandshake(s, c.host, c.port, c.path, hdr) catch |err| {
        if (err == error.HandshakeRejected) std.debug.print("weave: connection rejected (token required? use --token or WEAVE_DASHBOARD_TOKEN)\n", .{});
        return err;
    };
    _ = allocator;
    return s;
}

fn cmdTopicPub(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    const c = try parseConn(allocator, args, &rest);
    if (rest.items.len < 2) return usage();
    const topic = rest.items[0];
    const payload_raw = rest.items[1];
    if (!pattern.validTopic(topic)) {
        std.debug.print("weave: invalid topic '{s}'\n", .{topic});
        std.process.exit(2);
    }
    const s = try connect(allocator, c);
    defer s.close();
    var out: std.ArrayListUnmanaged(u8) = .{};
    const w = out.writer(allocator);
    try w.print("{{\"topic\":{f},\"payload\":", .{std.json.fmt(topic, .{})});
    if (std.json.validate(allocator, payload_raw) catch false) try w.writeAll(payload_raw) else try w.print("{f}", .{std.json.fmt(payload_raw, .{})});
    try w.writeAll("}");
    try ws.writeFrame(s, .text, out.items, true);
    std.Thread.sleep(100 * std.time.ns_per_ms);
    try ws.writeFrame(s, .close, "", true);
    std.debug.print("published {s}\n", .{topic});
}

fn cmdTopicEcho(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    const c = try parseConn(allocator, args, &rest);
    const filter: []const u8 = if (rest.items.len > 0) rest.items[0] else "#";
    const s = try connect(allocator, c);
    defer s.close();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&stdout_buf);
    while (true) {
        const f = ws.readMessage(s, allocator, 16 << 20) catch break;
        defer allocator.free(f.payload);
        if (f.opcode != .text) continue;
        const parsed = std.json.parseFromSlice(struct { topic: []const u8 = "" }, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (!pattern.isMatch(filter, parsed.value.topic)) continue;
        try stdout.interface.print("{s}\n", .{f.payload});
        try stdout.interface.flush();
    }
}

/// `weave suggest` — いまの健康状態 (動いていれば) と履歴から、次に打つコマンドを提案する。実行はしない
fn cmdSuggest(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    const c = try parseConn(a, args, &rest);
    var as_json = false;
    var hist_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.items.len) : (i += 1) {
        if (std.mem.eql(u8, rest.items[i], "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, rest.items[i], "--history") and i + 1 < rest.items.len) {
            i += 1;
            hist_path = rest.items[i];
        } else return usage();
    }

    // 動いている WEAVE から、健康状態の最新値を 1 つもらう (保持されているので、つないだらすぐ届く)
    var health: ?[]const u8 = null;
    var overall: []const u8 = "unknown";
    if (connect(a, c)) |s| {
        defer s.close();
        if (suggest_mod.readHealth(a, s)) |h| {
            health = h.json;
            overall = h.overall;
        }
    } else |_| {}

    const hp = hist_path orelse history.configuredPath(a) orelse ".weave/history.jsonl";
    const store = approval.Store.load(a, approval.DEFAULT_PATH) catch approval.Store{};
    const list = try suggest_mod.suggest(a, .{
        .health = health,
        .history = try suggest_mod.readHistory(a, hp),
        .now_ms = std.time.milliTimestamp(),
        .approvals = &store,
        .lock_advice = quick.obsLockAdvice(a),
    });
    var out_buf: [8192]u8 = undefined;
    var out_w = std.fs.File.stdout().writer(&out_buf);
    const out = &out_w.interface;
    if (as_json) try suggest_mod.printJson(out, health != null, overall, list) else try suggest_mod.print(out, health != null, overall, list);
    try out.flush();
}

/// `weave gui` — コマンドを打たずにポチポチで使う WEAVE パネル (ブラウザで開く)
fn cmdGui(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    var has_url = false;
    for (args) |x| if (std.mem.eql(u8, x, "--url")) {
        has_url = true;
    };
    const c = try parseConn(allocator, args, &rest);
    var opts = gui.Options{ .core_host = c.host, .core_port = c.port, .core_path = c.path, .core_token = c.token };
    // --url がなければ、weave.json の dashboard_port に合わせる
    if (!has_url) if (std.fs.cwd().readFileAlloc(allocator, "weave.json", 1 << 20)) |bytes| {
        const J = struct { dashboard_port: ?u16 = null };
        if (std.json.parseFromSliceLeaky(J, allocator, bytes, .{ .ignore_unknown_fields = true })) |j| {
            if (j.dashboard_port) |dp| opts.core_port = dp;
        } else |_| {}
    } else |_| {};
    if (history.configuredPath(allocator)) |hp| opts.history_path = hp;
    var i: usize = 0;
    while (i < rest.items.len) : (i += 1) {
        const x = rest.items[i];
        if (std.mem.eql(u8, x, "--no-open")) {
            opts.open_browser = false;
        } else if (std.mem.eql(u8, x, "--port") and i + 1 < rest.items.len) {
            i += 1;
            opts.port = try std.fmt.parseInt(u16, rest.items[i], 10);
        } else if (std.mem.eql(u8, x, "--approvals") and i + 1 < rest.items.len) {
            i += 1;
            opts.approvals_path = rest.items[i];
        } else if (std.mem.eql(u8, x, "--history") and i + 1 < rest.items.len) {
            i += 1;
            opts.history_path = rest.items[i];
        } else {
            std.debug.print("usage: weave gui [--port 3040] [--no-open] [--url ws://127.0.0.1:3030/ws] [--token <t>]\n", .{});
            std.process.exit(2);
        }
    }
    return gui.run(std.heap.smp_allocator, opts);
}

/// 全イベントを JSONL に記録する。後で `weave run --replay <file>` で外部入力を再生できる。
/// 再生には payload が要るので、観測レベルを contents に上げてから記録する (Inspector を見ている人にも中身が見える)
fn cmdRecord(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    const c = try parseConn(allocator, args, &rest);
    if (rest.items.len < 1) return usage();
    const path = rest.items[0];
    const s = try connect(allocator, c);
    defer s.close();
    try ws.writeFrame(s, .text, "{\"topic\":\"core.system.introspection\",\"payload\":\"contents\"}", true);
    const file = try std.fs.cwd().createFile(path, .{ .truncate = true, .mode = 0o600 });
    defer file.close();
    std.debug.print("recording all events to {s} (observation level set to contents). Ctrl+C to stop.\n", .{path});
    var n: usize = 0;
    while (true) {
        const f = ws.readMessage(s, allocator, 16 << 20) catch break;
        defer allocator.free(f.payload);
        if (f.opcode != .text) continue;
        try file.writeAll(f.payload);
        try file.writeAll("\n");
        n += 1;
    }
    std.debug.print("recorded {d} event(s)\n", .{n});
}

fn cmdNodeLs(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest: std.ArrayListUnmanaged([]const u8) = .{};
    const c = try parseConn(allocator, args, &rest);
    const s = try connect(allocator, c);
    defer s.close();
    const Graph = struct {
        payload: struct {
            nodes: []struct { id: u32, name: []const u8, type: []const u8, cell: []const u8 = "", status: []const u8 = "" },
        },
    };
    const deadline = std.time.milliTimestamp() + 3000;
    while (std.time.milliTimestamp() < deadline) {
        const f = ws.readMessage(s, allocator, 16 << 20) catch break;
        defer allocator.free(f.payload);
        if (std.mem.indexOf(u8, f.payload, "\"core.system.graph.full\"") == null) continue;
        const g = std.json.parseFromSlice(Graph, allocator, f.payload, .{ .ignore_unknown_fields = true }) catch continue;
        defer g.deinit();
        std.debug.print("{s: <6} {s: <22} {s: <8} {s: <24} {s}\n", .{ "ID", "NAME", "TYPE", "CELL", "STATUS" });
        for (g.value.payload.nodes) |n| {
            std.debug.print("{d: <6} {s: <22} {s: <8} {s: <24} {s}\n", .{ n.id, n.name, n.type, n.cell, n.status });
        }
        return;
    }
    std.debug.print("weave: no topology received\n", .{});
    std.process.exit(1);
}

fn check(ok: bool, what: []const u8, hint: []const u8) bool {
    if (ok) {
        std.debug.print("  \x1b[32mOK\x1b[0m   {s}\n", .{what});
    } else {
        std.debug.print("  \x1b[31mNG\x1b[0m   {s}\n       -> {s}\n", .{ what, hint });
    }
    return ok;
}

fn portFree(port: u16) bool {
    const addr = std.net.Address.parseIp("127.0.0.1", port) catch return false;
    var srv = ws.listenExclusive(addr) catch return false;
    srv.deinit();
    return true;
}

fn cmdDoctor(allocator: std.mem.Allocator) !void {
    std.debug.print("weave doctor\n\n", .{});
    var all = true;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try platform.selfExeDir(&dir_buf);
    for ([_][]const u8{ platform.core_base, "weave-audit", "weave-key", "weave-obs-sim" }) |b| {
        const name = if (platform.is_windows) try std.fmt.allocPrint(allocator, "{s}.exe", .{b}) else b;
        const p = try std.fs.path.join(allocator, &.{ dir, name });
        const ok = if (std.fs.cwd().access(p, .{})) |_| true else |_| false;
        all = check(ok, b, "run: zig build") and all;
    }
    const dist_ok = if (std.fs.cwd().access("dashboard/dist/index.html", .{})) |_| true else |_| false;
    all = check(dist_ok, "Inspector (dashboard/dist)", "cd dashboard && bun install && bun run build") and all;
    for ([_]struct { u16, []const u8 }{ .{ 3030, "dashboard" }, .{ 8081, "node ws" } }) |pp| {
        var buf: [64]u8 = undefined;
        const what = try std.fmt.bufPrint(&buf, "port {d} ({s}) is free", .{ pp[0], pp[1] });
        _ = check(portFree(pp[0]), what, "another WEAVE may be running (or pass --dash-port / --node-port)");
    }
    const obs_up = !portFree(4455);
    _ = check(obs_up, "OBS WebSocket (127.0.0.1:4455) is listening", "start OBS with WebSocket enabled, or use --mock-obs / weave obs-sim");
    if (quick.obsLockAdvice(allocator)) |msg| _ = check(false, "wrapped tools cannot bypass WEAVE (OBS password locked)", msg);
    const trust = std.fs.cwd().readFileAlloc(allocator, ".weave/trusted_keys", 1 << 20) catch null;
    _ = check(trust != null and std.mem.trim(u8, trust.?, " \n\r\t").len > 0, "trusted keys (.weave/trusted_keys)", "weave key generate .weave/devkey && cp .weave/devkey.pub .weave/trusted_keys (strict mode rejects everything otherwise)");

    // manifest の検証
    var wdir = std.fs.cwd().openDir("wasm-apps", .{ .iterate = true }) catch null;
    if (wdir) |*d| {
        defer d.close();
        var it = d.iterate();
        while (try it.next()) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const bytes = try d.readFileAlloc(allocator, e.name, 1 << 20);
            var buf: [128]u8 = undefined;
            const what = try std.fmt.bufPrint(&buf, "manifest wasm-apps/{s}", .{e.name});
            if (Manifest.parse(allocator, bytes)) |m| {
                m.deinit();
                all = check(true, what, "") and all;
            } else |err| {
                all = check(false, what, @errorName(err)) and all;
            }
        }
    }
    std.debug.print("\n{s}\n", .{if (all) "all required checks passed" else "some required checks failed"});
    if (!all) std.process.exit(1);
}

fn cmdInit(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) return usage();
    const name = args[0];
    var lang: []const u8 = "zig";
    if (args.len >= 3 and std.mem.eql(u8, args[1], "--lang")) lang = args[2];
    if (!std.mem.eql(u8, lang, "zig") and !std.mem.eql(u8, lang, "as")) {
        std.debug.print("weave init: --lang must be zig or as (AssemblyScript)\n", .{});
        std.process.exit(2);
    }
    for (name) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) {
            std.debug.print("weave init: name must be [A-Za-z0-9_]\n", .{});
            std.process.exit(2);
        }
    }
    const json_path = try std.fmt.allocPrint(allocator, "wasm-apps/{s}.json", .{name});
    if (std.mem.eql(u8, lang, "as")) return initAssemblyScript(allocator, name, json_path);
    const zig_path = try std.fmt.allocPrint(allocator, "wasm-apps/{s}.zig", .{name});
    if (std.fs.cwd().access(zig_path, .{})) |_| {
        std.debug.print("weave init: {s} already exists\n", .{zig_path});
        std.process.exit(1);
    } else |_| {}
    const src = try std.fmt.allocPrint(allocator,
        \\const std = @import("std");
        \\const sdk = @import("plugin_sdk");
        \\
        \\pub const panic = sdk.panic;
        \\
        \\// {s}: チャットに "!hello" が来たら ext.{s}.greeting を発行する最小のプラグイン
        \\const Chat = struct {{ user: []const u8, message: []const u8 }};
        \\
        \\export fn on_init() i32 {{
        \\    sdk.log(1, "[{s}] started");
        \\    return 0;
        \\}}
        \\
        \\export fn on_message(topic_ptr: u32, topic_len: u32, payload_ptr: u32, payload_len: u32) void {{
        \\    const topic = @as([*]const u8, @ptrFromInt(topic_ptr))[0..topic_len];
        \\    const payload = @as([*]const u8, @ptrFromInt(payload_ptr))[0..payload_len];
        \\    if (!std.mem.eql(u8, topic, "ext.twitch.chat.message")) return;
        \\    const chat = sdk.parseJson(Chat, payload) catch return;
        \\    defer chat.deinit();
        \\    if (std.mem.startsWith(u8, chat.value.message, "!hello")) {{
        \\        _ = sdk.publishJson("ext.{s}.greeting", .{{ .to = chat.value.user }}, .BestEffort) catch {{}};
        \\    }}
        \\}}
        \\
    , .{ name, name, name, name });
    const manifest = try std.fmt.allocPrint(allocator,
        \\{{
        \\    "abi_version": 1,
        \\    "name": "{s}",
        \\    "version": "0.1.0",
        \\    "permissions": {{
        \\        "publish": ["ext.{s}.greeting"],
        \\        "subscribe": ["ext.twitch.chat.message"],
        \\        "data_access": ["pii"]
        \\    }},
        \\    "rate_limit_eps": 20
        \\}}
        \\
    , .{ name, name });
    try std.fs.cwd().writeFile(.{ .sub_path = zig_path, .data = src });
    try std.fs.cwd().writeFile(.{ .sub_path = json_path, .data = manifest });
    std.debug.print(
        \\created {s} and {s}
        \\
        \\next:
        \\  zig build                                  # wasm-apps/{s}.wasm ができる
        \\  weave audit {s}                           # 乗っ取られたら何ができるかを確認
        \\  weave run --mock-obs wasm-apps/{s}.wasm   # 起動して Inspector で確認
        \\
    , .{ zig_path, json_path, name, name, name });
}

fn initManifest(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{
        \\    "abi_version": 1,
        \\    "name": "{s}",
        \\    "version": "0.1.0",
        \\    "permissions": {{
        \\        "publish": ["ext.{s}.greeting"],
        \\        "subscribe": ["ext.twitch.chat.message"],
        \\        "data_access": ["pii"]
        \\    }},
        \\    "rate_limit_eps": 20
        \\}}
        \\
    , .{ name, name });
}

fn initAssemblyScript(allocator: std.mem.Allocator, name: []const u8, json_path: []const u8) !void {
    const ts_path = try std.fmt.allocPrint(allocator, "sdk/assemblyscript/plugins/{s}.ts", .{name});
    if (std.fs.cwd().access(ts_path, .{})) |_| {
        std.debug.print("weave init: {s} already exists\n", .{ts_path});
        std.process.exit(1);
    } else |_| {}
    std.fs.cwd().access("sdk/assemblyscript/assembly/weave.ts", .{}) catch {
        std.debug.print("weave init: run this in the WEAVE checkout (sdk/assemblyscript が見つからない)\n", .{});
        std.process.exit(1);
    };
    try std.fs.cwd().makePath("sdk/assemblyscript/plugins");
    const src = try std.fmt.allocPrint(allocator,
        \\// {s}: チャットに "!hello" が来たら ext.{s}.greeting を発行する最小のプラグイン (AssemblyScript)
        \\import {{ publish, log, text, Level, QoS }} from "../assembly/weave";
        \\export {{ os_alloc, os_reset_heap, os_api_get_heap_usage }} from "../assembly/weave";
        \\
        \\export function on_init(): i32 {{
        \\  log(Level.Info, "[{s}] started");
        \\  return 0;
        \\}}
        \\
        \\export function on_message(topic_ptr: usize, topic_len: u32, payload_ptr: usize, payload_len: u32): void {{
        \\  if (text(topic_ptr, topic_len) != "ext.twitch.chat.message") return;
        \\  const payload = text(payload_ptr, payload_len);
        \\  if (payload.includes('"message":"!hello')) {{
        \\    publish("ext.{s}.greeting", '{{"hello":true}}', QoS.BestEffort);
        \\  }}
        \\}}
        \\
    , .{ name, name, name, name });
    try std.fs.cwd().writeFile(.{ .sub_path = ts_path, .data = src });
    try std.fs.cwd().writeFile(.{ .sub_path = json_path, .data = try initManifest(allocator, name) });
    std.debug.print(
        \\created {s} and {s}
        \\
        \\next:
        \\  sdk/assemblyscript/build.sh {s}         # wasm-apps/{s}.wasm ができる (bun が必要)
        \\  weave audit {s}                           # 乗っ取られたら何ができるかを確認
        \\  weave run --mock-obs wasm-apps/{s}.wasm   # 起動して Inspector で確認
        \\
    , .{ ts_path, json_path, ts_path, name, name, name });
}

pub fn main() void {
    realMain() catch |err| {
        const hint: []const u8 = switch (err) {
            error.ConnectionRefused => " (WEAVE は起動していますか? --url でポートを指定できます)",
            error.HandshakeRejected => " (トークンが必要です: --token または WEAVE_DASHBOARD_TOKEN)",
            else => "",
        };
        std.debug.print("weave: {s}{s}\n", .{ @errorName(err), hint });
        std.process.exit(1);
    };
}

/// demo/run_<name>_demo.sh を実行する。リポジトリの位置は実行ファイル (zig-out/bin/weave) から辿る
fn cmdDemo(allocator: std.mem.Allocator, rest: []const []const u8) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const bin_dir = try platform.selfExeDir(&dir_buf);
    const demo_dir = try std.fs.path.join(allocator, &.{ bin_dir, "..", "..", "demo" });
    if (rest.len == 0) {
        var dir = std.fs.cwd().openDir(demo_dir, .{ .iterate = true }) catch {
            std.debug.print("weave demo: {s} not found (run from a source checkout)\n", .{demo_dir});
            return error.DemoDirNotFound;
        };
        defer dir.close();
        var names: std.ArrayListUnmanaged([]const u8) = .{};
        var it = dir.iterate();
        while (try it.next()) |e| {
            if (e.kind != .file or !std.mem.startsWith(u8, e.name, "run_") or !std.mem.endsWith(u8, e.name, "_demo.sh")) continue;
            try names.append(allocator, try allocator.dupe(u8, e.name["run_".len .. e.name.len - "_demo.sh".len]));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        std.debug.print("demos (weave demo <name>):\n", .{});
        for (names.items) |n| std.debug.print("  {s}\n", .{n});
        return;
    }
    const name = rest[0];
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return error.InvalidDemoName;
    const script = try std.fmt.allocPrint(allocator, "{s}/run_{s}_demo.sh", .{ demo_dir, name });
    std.fs.cwd().access(script, .{}) catch {
        std.debug.print("weave demo: no demo named '{s}' (weave demo で一覧)\n", .{name});
        std.process.exit(2);
    };
    var argv: std.ArrayListUnmanaged([]const u8) = .{};
    if (@import("builtin").os.tag == .windows) {
        std.debug.print("weave demo: デモの台本は bash で書いてあるので、Windows では動きません (WSL か Linux で)\n", .{});
        std.process.exit(2);
    }
    try argv.appendSlice(allocator, &.{ "bash", script });
    try argv.appendSlice(allocator, rest[1..]);
    const err = std.process.execv(allocator, argv.items);
    std.debug.print("weave demo: failed to exec {s}: {any}\n", .{ script, err });
    return err;
}

/// `weave add` — 入れる前に「このプラグインが何をできるか」を人の言葉で見せて、承認を記録する。
///   既に承認済みなら、増えた権限だけを見せて再承認を求める (スマホアプリの権限と同じ考え方)。
fn cmdAdd(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var wasm_path: ?[]const u8 = null;
    var assume_yes = false;
    var path: []const u8 = approval.DEFAULT_PATH;
    var trust_keys: []const u8 = ".weave/trusted_keys";
    var deny_args = std.ArrayListUnmanaged([]const u8){};
    var edit_mode = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--yes") or std.mem.eql(u8, args[i], "-y")) {
            assume_yes = true;
        } else if (std.mem.eql(u8, args[i], "--edit")) {
            edit_mode = true;
        } else if (std.mem.eql(u8, args[i], "--deny") and i + 1 < args.len) {
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |d| if (d.len > 0) try deny_args.append(allocator, std.mem.trim(u8, d, " "));
        } else if (std.mem.eql(u8, args[i], "--approvals") and i + 1 < args.len) {
            i += 1;
            path = args[i];
        } else if (std.mem.eql(u8, args[i], "--trust-keys") and i + 1 < args.len) {
            i += 1;
            trust_keys = args[i];
        } else wasm_path = args[i];
    }
    const wp = wasm_path orelse {
        std.debug.print("usage: weave add <plugin.wasm> [--deny <権限>[,<権限>...]] [--edit] [--yes] [--approvals .weave/approved.json]\n", .{});
        std.process.exit(2);
    };
    if (!std.mem.endsWith(u8, wp, ".wasm")) {
        std.debug.print("weave add: expected a .wasm file (its manifest is the .json next to it)\n", .{});
        std.process.exit(2);
    }
    const mp = try std.fmt.allocPrint(allocator, "{s}.json", .{wp[0 .. wp.len - 5]});
    const wasm = std.fs.cwd().readFileAlloc(allocator, wp, 16 * 1024 * 1024) catch |err| {
        std.debug.print("weave add: cannot read {s}: {any}\n", .{ wp, err });
        std.process.exit(1);
    };
    const manifest = std.fs.cwd().readFileAlloc(allocator, mp, 1024 * 1024) catch |err| {
        std.debug.print("weave add: cannot read manifest {s}: {any}\n", .{ mp, err });
        std.process.exit(1);
    };
    const m = approval.parseManifest(allocator, manifest) catch |err| {
        std.debug.print("weave add: invalid manifest {s}: {any}\n", .{ mp, err });
        std.process.exit(1);
    };
    const digest = try approval.digestHex(allocator, wasm, manifest);
    var store = try approval.Store.load(allocator, path);
    const verdict = try approval.check(allocator, &store, m, digest);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.fs.File.stdout().writer(&out_buf);
    const out = &out_w.interface;

    // 前に外した権限は、宣言に残っている限り外したままにする (更新で黙って許すことにならないように)
    var deny_names = std.ArrayListUnmanaged([]const u8){};
    if (store.find(m.name)) |prev| {
        inline for (.{ "publish", "subscribe", "data_access" }) |f| {
            for (@field(prev.denied, f)) |t| if (declared(m.permissions, t)) try deny_names.append(allocator, t);
        }
    }
    for (deny_args.items) |d| {
        if (!declared(m.permissions, d)) {
            std.debug.print("weave add: '{s}' は {s} の宣言にありません (外せるのは宣言されている権限だけです)\n", .{ d, m.name });
            std.process.exit(2);
        }
        try deny_names.append(allocator, d);
    }

    if (verdict == .approved and deny_args.items.len == 0 and !edit_mode) {
        try out.print("'{s}' は承認済みです (変更なし)。外す権限を変えるなら: weave add {s} --edit\n", .{ m.name, wp });
        return out.flush();
    }

    try out.print("\nプラグイン '{s}' {s}\n", .{ m.name, m.version });
    switch (verdict) {
        .not_approved => try out.print("  はじめて入れます。このプラグインができること:\n", .{}),
        .updated => try out.print("  コードが更新されました。権限は増えていません:\n", .{}),
        .permissions_increased => try out.print("  更新で権限が増えました。★ が新しく求められている権限です:\n", .{}),
        .approved => try out.print("  承認済みです。外す権限を変えます:\n", .{}),
    }
    const added: ?approval.Added = if (verdict == .permissions_increased) verdict.permissions_increased else null;
    // 番号は「外す権限」を選ぶときに使う (受け取る → 出す → 触れるデータ の順)
    var numbered = std.ArrayListUnmanaged([]const u8){};
    try printPerms(out, "受け取る", m.permissions.subscribe, if (added) |a| a.subscribe else &.{}, deny_names.items, &numbered, allocator, approval.describeSubscribe);
    try printPerms(out, "出す", m.permissions.publish, if (added) |a| a.publish else &.{}, deny_names.items, &numbered, allocator, approval.describePublish);
    try printPerms(out, "触れるデータ", m.permissions.data_access, if (added) |a| a.data_access else &.{}, deny_names.items, &numbered, allocator, approval.describeDataAccess);

    // 影響範囲: 乗っ取られたとき最悪どこまで届くか (manifest の宣言だけから計算)
    var nodes = std.ArrayListUnmanaged(blast.Node){};
    try nodes.appendSlice(allocator, try blast.builtinNodes(allocator));
    try nodes.append(allocator, try blast.loadManifestNode(allocator, mp));
    const report = try blast.computeBlast(allocator, nodes.items, m.name);
    try out.print("\n  乗っ取られた場合に届く外部の出口: ", .{});
    if (report.reachable_sinks.len == 0) {
        try out.print("なし (配信や外部には影響しない)\n", .{});
    } else {
        for (report.reachable_sinks, 0..) |r, k| try out.print("{s}{s}", .{ if (k == 0) "" else ", ", sinkLabel(r.node_name) });
        try out.print("\n", .{});
    }

    // 署名: 誰が作ったか (トラストアンカー Stage 1)
    try out.print("  署名: {s}\n\n", .{signatureStatus(allocator, wp, wasm, manifest, trust_keys)});

    if (!assume_yes) {
        // 1 つの質問で: y = 承認 / n (または Enter) = やめる / 番号 = その権限を外す (もう一度選ぶと戻す) → また聞く
        var in_buf: [256]u8 = undefined;
        var in_r = std.fs.File.stdin().reader(&in_buf);
        var ans: []const u8 = "";
        while (true) {
            if (deny_names.items.len > 0) {
                try out.print("  外す権限 (宣言にあっても使わせません):\n", .{});
                for (deny_names.items) |t| try out.print("    ✕ {s}\n", .{t});
            }
            try out.print("承認しますか? [y/N]  (権限を外すなら番号。例: 3 または 2,3。もう一度選ぶと戻す) ", .{});
            try out.flush();
            // Inclusive: 区切りの改行まで読み進める (Exclusive だと改行が残り、次の読み取りが空になる)
            var eof = false;
            const line = in_r.interface.takeDelimiterInclusive('\n') catch blk: {
                eof = true; // 改行なしで入力が終わった: 残りを最後の答えとして扱い、もう読まない
                break :blk in_r.interface.buffered();
            };
            ans = std.mem.trim(u8, line, " \t\r\n");
            if (ans.len == 0 or !std.ascii.isDigit(ans[0])) break;
            if (eof) {
                ans = "";
                break;
            }
            var nums = std.mem.tokenizeAny(u8, ans, ", ");
            while (nums.next()) |tok| {
                const n = std.fmt.parseInt(usize, tok, 10) catch 0;
                if (n == 0 or n > numbered.items.len) {
                    try out.print("  {s} 番はありません\n", .{tok});
                    continue;
                }
                const t = numbered.items[n - 1];
                var found: ?usize = null;
                for (deny_names.items, 0..) |x, k| if (std.mem.eql(u8, x, t)) {
                    found = k;
                };
                if (found) |k| _ = deny_names.orderedRemove(k) else try deny_names.append(allocator, t);
            }
        }
        if (!(std.mem.eql(u8, ans, "y") or std.mem.eql(u8, ans, "Y") or std.mem.eql(u8, ans, "yes"))) {
            try out.print("承認しませんでした (記録は変えていません)\n", .{});
            try out.flush();
            std.process.exit(1);
        }
    }
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.fs.cwd().realpath(wp, &real_buf) catch wp;
    try store.upsert(allocator, .{
        .name = m.name,
        .version = m.version,
        .path = try allocator.dupe(u8, real),
        .digest = digest,
        .permissions = m.permissions,
        .denied = try approval.resolveDenied(allocator, m.permissions, deny_names.items),
        .approved_at = std.time.timestamp(),
    });
    try store.save(allocator, path);
    try out.print("承認しました → {s}\n", .{path});
    if (deny_names.items.len > 0) try out.print("  外した権限 {d} 件は、宣言にあっても使わせません (使おうとすると拒否して記録します)\n", .{deny_names.items.len});
    try out.print("  次からは weave run だけで起動します (一覧: weave list)\n", .{});
    try out.flush();
}

fn approvalsPathArg(args: []const []const u8, rest: *std.ArrayListUnmanaged([]const u8), allocator: std.mem.Allocator) ![]const u8 {
    var path: []const u8 = approval.DEFAULT_PATH;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--approvals") and i + 1 < args.len) {
            i += 1;
            path = args[i];
        } else try rest.append(allocator, args[i]);
    }
    return path;
}

/// `weave list` — 承認したプラグインと、今のファイルがその承認のままか
fn cmdList(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest = std.ArrayListUnmanaged([]const u8){};
    const path = try approvalsPathArg(args, &rest, allocator);
    const store = try approval.Store.load(allocator, path);
    var out_buf: [4096]u8 = undefined;
    var out_w = std.fs.File.stdout().writer(&out_buf);
    const out = &out_w.interface;
    if (store.entries.items.len == 0) {
        try out.print("承認したプラグインはまだありません。weave add <plugin.wasm> で追加します\n", .{});
        return out.flush();
    }
    try out.print("weave add で承認したプラグイン ({s})\n", .{path});
    for (store.entries.items) |e| {
        const day = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(e.approved_at, 0)) };
        const yd = day.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        try out.print("\n  {s} {s}   承認 {d}-{d:0>2}-{d:0>2}\n", .{ e.name, e.version, yd.year, md.month.numeric(), md.day_index + 1 });

        // できることのうち、注意が要るものだけを短く
        var shown: usize = 0;
        var others: usize = 0;
        try out.print("    ", .{});
        inline for (.{ .{ "subscribe", approval.describeSubscribe }, .{ "publish", approval.describePublish }, .{ "data_access", approval.describeDataAccess } }) |pair| {
            for (@field(e.permissions, pair[0])) |t| {
                const d = pair[1](t);
                if (d.weight == .normal) {
                    others += 1;
                } else {
                    try out.print("{s}{s}{s}", .{ if (shown == 0) "" else " / ", d.text, if (d.weight == .strong) " ⚠" else "" });
                    shown += 1;
                }
            }
        }
        if (shown == 0) try out.print("注意が要る権限はありません", .{});
        if (others > 0) try out.print("  (ほか {d} 件)", .{others});
        if (!approval.isEmpty(e.denied)) {
            try out.print("\n    外している:", .{});
            inline for (.{ "subscribe", "publish", "data_access" }) |f| {
                for (@field(e.denied, f)) |t| try out.print(" ✕ {s}", .{t});
            }
        }
        try out.print("\n    {s}\n    状態: {s}\n", .{ e.path, try currentState(allocator, &store, e) });
    }
    try out.print("\nweave run (プラグインの指定なし) で、ファイルがあるものをすべて起動します\n", .{});
    try out.flush();
}

fn currentState(allocator: std.mem.Allocator, store: *const approval.Store, e: approval.Entry) ![]const u8 {
    if (e.path.len == 0) return "場所の記録がありません (weave add し直すと記録されます)";
    const wasm = std.fs.cwd().readFileAlloc(allocator, e.path, 16 * 1024 * 1024) catch return "ファイルがありません (weave remove で承認を消せます)";
    if (!std.mem.endsWith(u8, e.path, ".wasm")) return "OK";
    const mp = try std.fmt.allocPrint(allocator, "{s}.json", .{e.path[0 .. e.path.len - 5]});
    const manifest = std.fs.cwd().readFileAlloc(allocator, mp, 1024 * 1024) catch return "manifest がありません";
    const m = approval.parseManifest(allocator, manifest) catch return "manifest が読めません";
    const v = try approval.check(allocator, store, m, try approval.digestHex(allocator, wasm, manifest));
    return switch (v) {
        .approved => "OK (承認したときのまま)",
        .updated => "更新されています (権限は増えていないので、そのまま起動します)",
        .permissions_increased => try std.fmt.allocPrint(allocator, "⚠ 更新で権限が増えています。起動しません → weave add {s} で確認", .{e.path}),
        .not_approved => "OK",
    };
}

/// `weave remove <name>` — 承認を取り消す (strict では次から起動しない)
fn cmdRemove(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var rest = std.ArrayListUnmanaged([]const u8){};
    const path = try approvalsPathArg(args, &rest, allocator);
    if (rest.items.len != 1) {
        std.debug.print("usage: weave remove <name> [--approvals .weave/approved.json]   (名前は weave list で確認)\n", .{});
        std.process.exit(2);
    }
    var store = try approval.Store.load(allocator, path);
    if (!store.remove(rest.items[0])) {
        std.debug.print("weave remove: '{s}' は承認の記録にありません (weave list で確認)\n", .{rest.items[0]});
        std.process.exit(1);
    }
    try store.save(allocator, path);
    std.debug.print("'{s}' の承認を取り消しました。次の weave run からは起動しません\n", .{rest.items[0]});
}

fn printPerms(out: *std.Io.Writer, label: []const u8, items: []const []const u8, added: []const []const u8, denied: []const []const u8, numbered: *std.ArrayListUnmanaged([]const u8), allocator: std.mem.Allocator, describe: fn ([]const u8) approval.Description) !void {
    if (items.len == 0) return;
    try out.print("\n  [{s}]\n", .{label});
    for (items) |t| {
        try numbered.append(allocator, t);
        var is_denied = false;
        for (denied) |x| {
            if (std.mem.eql(u8, x, t)) is_denied = true;
        }
        const d = describe(t);
        var is_new = false;
        for (added) |a| {
            if (std.mem.eql(u8, a, t)) is_new = true;
        }
        const mark: []const u8 = switch (d.weight) {
            .strong => "  ⚠ 強い権限",
            .sensitive => "  (要注意)",
            .normal => "",
        };
        try out.print("  {d:>2}. {s} {s}{s}{s}\n      {s}\n", .{ numbered.items.len, if (is_denied) "✕" else if (is_new) "★" else "-", d.text, mark, if (is_denied) "  (外している)" else "", t });
    }
}

fn realMain() !void {
    var arena_inst = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_inst.deinit();
    const allocator = arena_inst.allocator();
    platform.initConsole();
    const argv = try std.process.argsAlloc(allocator);
    // Windows でダブルクリックしたとき (引数なし) は、パネルを開く。配信者がコマンドを打たなくて済むように
    if (argv.len < 2 and platform.is_windows) return cmdGui(allocator, &.{});
    if (argv.len < 2) return usage();
    const cmd = argv[1];
    const rest = argv[2..];

    if (std.mem.eql(u8, cmd, "run")) return execSibling(allocator, platform.core_base, rest, null);
    if (std.mem.eql(u8, cmd, "up")) return execSibling(allocator, platform.core_base, rest, "--supervise");
    if (std.mem.eql(u8, cmd, "audit")) return execSibling(allocator, "weave-audit", rest, null);
    if (std.mem.eql(u8, cmd, "key")) return execSibling(allocator, "weave-key", rest, null);
    if (std.mem.eql(u8, cmd, "obs-sim")) return execSibling(allocator, "weave-obs-sim", rest, null);
    if (std.mem.eql(u8, cmd, "doctor")) return cmdDoctor(allocator);
    if (std.mem.eql(u8, cmd, "setup")) return quick.cmdSetup(allocator, rest);
    if (std.mem.eql(u8, cmd, "wrap")) return quick.cmdWrap(allocator, rest);
    if (std.mem.eql(u8, cmd, "vts")) return @import("cli_vts.zig").cmdVts(allocator, rest);
    if (std.mem.eql(u8, cmd, "dev")) return quick.cmdDev(allocator, rest);
    if (std.mem.eql(u8, cmd, "init")) return cmdInit(allocator, rest);
    if (std.mem.eql(u8, cmd, "add")) return cmdAdd(allocator, rest);
    if (std.mem.eql(u8, cmd, "list")) return cmdList(allocator, rest);
    if (std.mem.eql(u8, cmd, "remove")) return cmdRemove(allocator, rest);
    if (std.mem.eql(u8, cmd, "demo")) return cmdDemo(allocator, rest);
    if (std.mem.eql(u8, cmd, "record")) return cmdRecord(allocator, rest);
    if (std.mem.eql(u8, cmd, "history")) return history.cmdHistory(allocator, rest);
    if (std.mem.eql(u8, cmd, "suggest")) return cmdSuggest(allocator, rest);
    if (std.mem.eql(u8, cmd, "gui")) return cmdGui(allocator, rest);
    if (std.mem.eql(u8, cmd, "topic") and rest.len >= 1) {
        if (std.mem.eql(u8, rest[0], "pub")) return cmdTopicPub(allocator, rest[1..]);
        if (std.mem.eql(u8, rest[0], "echo")) return cmdTopicEcho(allocator, rest[1..]);
    }
    if (std.mem.eql(u8, cmd, "node") and rest.len >= 1 and std.mem.eql(u8, rest[0], "ls")) return cmdNodeLs(allocator, rest[1..]);
    usage();
    std.process.exit(2);
}
