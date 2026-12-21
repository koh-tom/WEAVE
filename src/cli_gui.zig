//! `weave gui` — コマンドを打たずにポチポチで使う「WEAVE パネル」。
//!
//! ブラウザで開く 1 枚のページ (src/gui/panel.html を埋め込む) と、それが叩く小さな HTTP API。
//! 起動・停止、いまの状態、次の一手 (weave suggest と同じ)、プラグインの承認 (権限を外す)、履歴、OBS のロックを 1 画面で行う。
//! WEAVE が止まっていても開ける (起動するのもこのパネルから)。
//!
//! いまの状態は、動いている WEAVE の Inspector WebSocket に 1 本だけつなぎっぱなしにして、
//! 保持されている core.health.summary を受け取る (ページを開いている間ずっとつなぎ直さない)。
//!
//! セキュリティ:
//! - 127.0.0.1 だけで待ち受ける (外には開かない)
//! - API は起動ごとのランダムなトークンが必要 (URL の # の後ろで渡すので、サーバのログや Referer に残らない)
//! - Host が 127.0.0.1:<port> / localhost:<port> 以外は断る (DNS rebinding で別サイトから読まれないように)
//! - 書き込み (POST) は Origin が自分以外なら断り、Content-Type は application/json だけ (CSRF 対策)
//! - 承認は、画面で見たときの digest と一致するときだけ (見た後で差し替えられたものは承認しない)
//! - 提案は表示だけ。ボタンを押すのは人 (WEAVE が勝手に直すことはしない)

const std = @import("std");
const platform = @import("common/platform.zig");
const posix = std.posix;
const ws = @import("transport/ws_proto.zig");
const approval = @import("security/approval.zig");
const plugin = @import("cli_plugin.zig");
const quick = @import("cli_quick.zig");
const history = @import("cli_history.zig");
const suggest_mod = @import("cli_suggest.zig");

const PANEL_HTML = @embedFile("gui/panel.html");
const LOG_PATH = ".weave/gui-weave.log";
const PLUGIN_DIRS = [_][]const u8{ "wasm-apps", "plugins", "." };

pub const Options = struct {
    port: u16 = 3040,
    open_browser: bool = true,
    /// 動いている WEAVE の Inspector WebSocket
    core_host: []const u8 = "127.0.0.1",
    core_port: u16 = 3030,
    core_path: []const u8 = "/ws",
    core_token: ?[]const u8 = null,
    approvals_path: []const u8 = approval.DEFAULT_PATH,
    trust_keys: []const u8 = ".weave/trusted_keys",
    history_path: []const u8 = ".weave/history.jsonl",
};

const Panel = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    token: [32]u8,
    /// パネルから起動した WEAVE に渡すトークン (その WEAVE が動いている間だけ使う)
    child_token: [32]u8,

    mutex: std.Thread.Mutex = .{},
    /// 最新の core.health.summary (gpa で確保)
    health: ?[]u8 = null,
    connected: bool = false,
    /// パネルから起動した WEAVE (supervisor) の pid (Windows はプロセスのハンドル)。0 = 起動していない
    child_pid: i64 = 0,
    /// Windows: その WEAVE の標準入力のパイプ。閉じると WEAVE が静かに止まる (0 = 無い)
    child_stdin: usize = 0,
    /// 最後に止まったときの様子 (人に見せる文)
    last_exit: ?[]u8 = null,
};

fn hexToken(out: *[32]u8) void {
    var raw: [16]u8 = undefined;
    std.crypto.random.bytes(&raw);
    _ = std.fmt.bufPrint(out, "{x}", .{raw}) catch unreachable;
}

pub fn run(gpa: std.mem.Allocator, opts: Options) !void {
    var panel = Panel{ .gpa = gpa, .opts = opts, .token = undefined, .child_token = undefined };
    hexToken(&panel.token);
    hexToken(&panel.child_token);

    const addr = try std.net.Address.parseIp("127.0.0.1", opts.port);
    var server = ws.listenExclusive(addr) catch |err| {
        if (err == error.AddressInUse) {
            std.debug.print("weave gui: ポート {d} は使われています。もうパネルを開いていませんか? 別のポートなら --port 3041\n", .{opts.port});
            std.process.exit(1);
        }
        return err;
    };
    defer server.deinit();

    const watcher = try std.Thread.spawn(.{}, watchCore, .{&panel});
    watcher.detach();

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/#t={s}", .{ opts.port, panel.token });
    std.debug.print(
        \\WEAVE パネルを開きました: {s}
        \\  ブラウザが開かなければ、この URL を開いてください (URL は人に渡さないでください)
        \\  終わるときは Ctrl+C (パネルから起動した WEAVE も止まります)
        \\
    , .{url});
    if (opts.open_browser) openBrowser(gpa, url);

    while (true) {
        const conn = server.accept() catch continue;
        const t = std.Thread.spawn(.{}, handleConn, .{ &panel, conn }) catch {
            conn.stream.close();
            continue;
        };
        t.detach();
    }
}

fn openBrowser(gpa: std.mem.Allocator, url: []const u8) void {
    const T = struct {
        fn go(a: std.mem.Allocator, u: []u8) void {
            defer a.free(u);
            // Windows は既定のブラウザで開く (cmd の start は & などを解釈するので使わない)
            const argv: []const []const u8 = if (platform.is_windows) &.{ "rundll32", "url.dll,FileProtocolHandler", u } else &.{ "xdg-open", u };
            var child = std.process.Child.init(argv, a);
            child.stdin_behavior = .Ignore;
            child.stdout_behavior = .Ignore;
            child.stderr_behavior = .Ignore;
            _ = child.spawnAndWait() catch {};
        }
    };
    const copy = gpa.dupe(u8, url) catch return;
    const t = std.Thread.spawn(.{}, T.go, .{ gpa, copy }) catch return gpa.free(copy);
    t.detach();
}

// ------------------------------------------------------------------
// 動いている WEAVE の状態を受け取り続ける
// ------------------------------------------------------------------

fn watchCore(p: *Panel) void {
    while (true) {
        watchOnce(p) catch {};
        p.mutex.lock();
        p.connected = false;
        if (p.health) |h| p.gpa.free(h);
        p.health = null;
        p.mutex.unlock();
        std.Thread.sleep(700 * std.time.ns_per_ms);
    }
}

fn watchOnce(p: *Panel) !void {
    const addr = try std.net.Address.resolveIp(p.opts.core_host, p.opts.core_port);
    const s = try std.net.tcpConnectToAddress(addr);
    defer s.close();
    p.mutex.lock();
    const use_child = p.child_pid != 0;
    p.mutex.unlock();
    var extra: [128]u8 = undefined;
    const tok: ?[]const u8 = if (use_child) &p.child_token else p.opts.core_token;
    const hdr = if (tok) |t| try std.fmt.bufPrint(&extra, "X-WEAVE-Token: {s}\r\n", .{t}) else "";
    try ws.clientHandshake(s, p.opts.core_host, p.opts.core_port, p.opts.core_path, hdr);
    p.mutex.lock();
    p.connected = true;
    p.mutex.unlock();
    while (true) {
        if (!try ws.waitReadable(s, 1000)) continue;
        const f = try ws.readMessage(s, p.gpa, 16 << 20);
        defer p.gpa.free(f.payload);
        switch (f.opcode) {
            .close => return,
            .ping => ws.writeFrame(s, .pong, f.payload, true) catch return,
            .text => {
                // 全イベントが流れてくるので、トピックだけ先に見て、健康状態以外は捨てる
                if (std.mem.indexOf(u8, f.payload[0..@min(f.payload.len, 80)], "\"core.health.summary\"") == null) continue;
                var arena = std.heap.ArenaAllocator.init(p.gpa);
                defer arena.deinit();
                const M = struct { topic: []const u8 = "", payload: std.json.Value = .null };
                const m = std.json.parseFromSliceLeaky(M, arena.allocator(), f.payload, .{ .ignore_unknown_fields = true }) catch continue;
                if (!std.mem.eql(u8, m.topic, "core.health.summary") or m.payload != .object) continue;
                const json = std.fmt.allocPrint(p.gpa, "{f}", .{std.json.fmt(m.payload, .{})}) catch continue;
                p.mutex.lock();
                if (p.health) |h| p.gpa.free(h);
                p.health = json;
                p.mutex.unlock();
            },
            else => {},
        }
    }
}

// ------------------------------------------------------------------
// HTTP
// ------------------------------------------------------------------

const Req = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    host: []const u8 = "",
    origin: ?[]const u8 = null,
    token: ?[]const u8 = null,
    content_type: []const u8 = "",
    body: []const u8 = "",

    fn param(self: Req, a: std.mem.Allocator, name: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, self.query, '&');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (std.mem.eql(u8, kv[0..eq], name)) return percentDecode(a, kv[eq + 1 ..]) catch null;
        }
        return null;
    }
};

fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = try a.alloc(u8, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len + 0 and i + 2 <= s.len - 1) {
            out[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadEscape;
            i += 3;
        } else {
            out[n] = if (s[i] == '+') ' ' else s[i];
            i += 1;
        }
    }
    return out[0..n];
}

fn headerValue(line: []const u8, name: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) return null;
    return std.mem.trim(u8, line[colon + 1 ..], " \t");
}

const MAX_BODY = 64 * 1024;

fn readReq(a: std.mem.Allocator, stream: std.net.Stream) !Req {
    var buf = try a.alloc(u8, 16 * 1024);
    var len: usize = 0;
    const head_end = while (true) {
        if (len >= buf.len) return error.HeaderTooLarge;
        const n = try platform.sockRead(stream, buf[len..]);
        if (n == 0) return error.EndOfStream;
        len += n;
        if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |e| break e;
    };
    var lines = std.mem.splitSequence(u8, buf[0..head_end], "\r\n");
    var parts = std.mem.splitScalar(u8, lines.next() orelse return error.BadRequest, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const target = parts.next() orelse return error.BadRequest;
    const q = std.mem.indexOfScalar(u8, target, '?');
    var req = Req{ .method = method, .path = if (q) |i| target[0..i] else target, .query = if (q) |i| target[i + 1 ..] else "" };
    var content_length: usize = 0;
    while (lines.next()) |line| {
        if (headerValue(line, "Host")) |v| req.host = v;
        if (headerValue(line, "Origin")) |v| req.origin = v;
        if (headerValue(line, "X-WEAVE-Token")) |v| req.token = v;
        if (headerValue(line, "Content-Type")) |v| req.content_type = v;
        if (headerValue(line, "Content-Length")) |v| content_length = std.fmt.parseInt(usize, v, 10) catch return error.BadRequest;
    }
    if (content_length > MAX_BODY) return error.BodyTooLarge;
    const body = try a.alloc(u8, content_length);
    const have = @min(len - (head_end + 4), content_length);
    @memcpy(body[0..have], buf[head_end + 4 .. head_end + 4 + have]);
    var got = have;
    while (got < content_length) {
        const n = try platform.sockRead(stream, body[got..]);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    req.body = body;
    return req;
}

const SEC_HEADERS = "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n" ++
    "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n";

fn respond(stream: std.net.Stream, code: u16, reason: []const u8, ctype: []const u8, body: []const u8) void {
    var hb: [1024]u8 = undefined;
    const h = std.fmt.bufPrint(&hb, "HTTP/1.1 {d} {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n" ++ SEC_HEADERS ++ "Connection: close\r\n\r\n", .{ code, reason, ctype, body.len }) catch return;
    stream.writeAll(h) catch return;
    stream.writeAll(body) catch {};
}

fn respondJson(a: std.mem.Allocator, stream: std.net.Stream, value: anytype) void {
    const body = std.fmt.allocPrint(a, "{f}", .{std.json.fmt(value, .{})}) catch return respond(stream, 500, "Internal Server Error", "text/plain", "error");
    respond(stream, 200, "OK", "application/json", body);
}

fn fail(a: std.mem.Allocator, stream: std.net.Stream, msg: []const u8) void {
    respondJson(a, stream, .{ .ok = false, .@"error" = msg });
}

/// Host / Origin が自分自身か (127.0.0.1:<port> か localhost:<port>)
pub fn isSelf(value: []const u8, port: u16, with_scheme: bool) bool {
    var v = value;
    if (with_scheme) {
        if (!std.mem.startsWith(u8, v, "http://")) return false;
        v = v["http://".len..];
    }
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "127.0.0.1", "localhost" }) |h| {
        const want = std.fmt.bufPrint(&buf, "{s}:{d}", .{ h, port }) catch return false;
        if (std.ascii.eqlIgnoreCase(v, want)) return true;
    }
    return false;
}

pub const Verdict = enum { ok, bad_host, bad_origin, bad_token, bad_content_type };

/// リクエストを通してよいか。ページ自体 (/) はトークンなしで返す (中身はなく、API を叩くにはトークンが要る)
pub fn admit(req: Req, port: u16, token: []const u8) Verdict {
    if (!isSelf(req.host, port, false)) return .bad_host;
    if (!std.mem.startsWith(u8, req.path, "/api/")) return .ok;
    const t = req.token orelse return .bad_token;
    if (!ws.constantTimeEql(t, token)) return .bad_token;
    if (!std.mem.eql(u8, req.method, "GET")) {
        if (req.origin) |o| if (!isSelf(o, port, true)) return .bad_origin;
        if (!std.mem.startsWith(u8, req.content_type, "application/json")) return .bad_content_type;
    }
    return .ok;
}

fn handleConn(p: *Panel, conn: std.net.Server.Connection) void {
    defer conn.stream.close();
    var arena = std.heap.ArenaAllocator.init(p.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const req = readReq(a, conn.stream) catch return respond(conn.stream, 400, "Bad Request", "text/plain", "bad request");
    switch (admit(req, p.opts.port, &p.token)) {
        .ok => {},
        .bad_host => return respond(conn.stream, 403, "Forbidden", "text/plain", "forbidden host"),
        .bad_origin => return respond(conn.stream, 403, "Forbidden", "text/plain", "forbidden origin"),
        .bad_token => return respond(conn.stream, 401, "Unauthorized", "text/plain", "token required (open the URL printed by weave gui)"),
        .bad_content_type => return respond(conn.stream, 415, "Unsupported Media Type", "text/plain", "application/json only"),
    }
    const eq = std.mem.eql;
    const get = eq(u8, req.method, "GET");
    const post = eq(u8, req.method, "POST");
    if (get and (eq(u8, req.path, "/") or eq(u8, req.path, "/index.html"))) return respond(conn.stream, 200, "OK", "text/html; charset=utf-8", PANEL_HTML);
    if (get and eq(u8, req.path, "/api/state")) return apiState(p, a, conn.stream) catch fail(a, conn.stream, "状態を読めませんでした");
    if (get and eq(u8, req.path, "/api/plugin")) return apiPlugin(p, a, conn.stream, req);
    if (post and eq(u8, req.path, "/api/approve")) return apiApprove(p, a, conn.stream, req);
    if (post and eq(u8, req.path, "/api/remove")) return apiRemove(p, a, conn.stream, req);
    if (post and eq(u8, req.path, "/api/start")) return apiStart(p, a, conn.stream);
    if (post and eq(u8, req.path, "/api/stop")) return apiStop(p, a, conn.stream);
    if (post and eq(u8, req.path, "/api/obs")) return apiObs(a, conn.stream, req);
    if (post and eq(u8, req.path, "/api/obs/setup")) return apiObsSetup(a, conn.stream);
    if (post and eq(u8, req.path, "/api/wrap")) return apiWrap(a, conn.stream, req);
    if (post and eq(u8, req.path, "/api/wrap/lock")) return apiWrapLock(a, conn.stream, req);
    respond(conn.stream, 404, "Not Found", "text/plain", "not found");
}

// ------------------------------------------------------------------
// API
// ------------------------------------------------------------------

const PluginRow = struct {
    name: []const u8,
    version: []const u8,
    path: []const u8,
    state: []const u8,
    denied: []const []const u8,
    strong: usize,
};

const Candidate = struct { name: []const u8, path: []const u8 };

/// 「プラグインを入れる」に並べるもの (#106): manifest に title があるものだけ。テスト用のものは出さない
const CatalogItem = struct {
    name: []const u8,
    title: []const u8,
    summary: []const u8,
    needs: []const []const u8,
    path: []const u8,
    installed: bool,
};

/// プラグインを探す場所: 今のフォルダの wasm-apps / plugins / . と、WEAVE の実行ファイルの隣の wasm-apps
/// (配布物を展開した場所以外から起動しても、同梱のプラグインが見つかるように)
fn pluginDirs(a: std.mem.Allocator) ![]const []const u8 {
    var dirs = std.ArrayListUnmanaged([]const u8){};
    for (PLUGIN_DIRS) |d| try dirs.append(a, d);
    const exe_dir = platform.selfExeDirAlloc(a) catch return dirs.items;
    const beside = try std.fs.path.join(a, &.{ exe_dir, "wasm-apps" });
    const here = std.fs.cwd().realpathAlloc(a, "wasm-apps") catch "";
    const there = std.fs.cwd().realpathAlloc(a, beside) catch return dirs.items;
    if (!std.mem.eql(u8, here, there)) try dirs.append(a, beside);
    return dirs.items;
}

fn findCatalog(a: std.mem.Allocator, store: *const approval.Store) ![]CatalogItem {
    var out = std.ArrayListUnmanaged(CatalogItem){};
    for (try pluginDirs(a)) |dname| {
        var dir = std.fs.cwd().openDir(dname, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".wasm")) continue;
            const rel = if (std.mem.eql(u8, dname, ".")) try a.dupe(u8, e.name) else try std.fs.path.join(a, &.{ dname, e.name });
            const mp = try std.fmt.allocPrint(a, "{s}.json", .{rel[0 .. rel.len - 5]});
            const bytes = std.fs.cwd().readFileAlloc(a, mp, 1 << 20) catch continue;
            const m = approval.parseManifest(a, bytes) catch continue;
            if (m.title.len == 0) continue;
            var dup = false;
            for (out.items) |x| if (std.mem.eql(u8, x.name, m.name)) {
                dup = true;
            };
            if (dup) continue;
            try out.append(a, .{ .name = m.name, .title = m.title, .summary = m.summary, .needs = m.needs, .path = rel, .installed = store.find(m.name) != null });
            if (out.items.len >= 60) break;
        }
    }
    std.mem.sort(CatalogItem, out.items, {}, struct {
        fn lt(_: void, x: CatalogItem, y: CatalogItem) bool {
            return std.mem.lessThan(u8, x.title, y.title);
        }
    }.lt);
    return out.items;
}

fn apiState(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream) !void {
    p.mutex.lock();
    const health: ?[]const u8 = if (p.health) |h| try a.dupe(u8, h) else null;
    const connected = p.connected;
    const managed = p.child_pid != 0;
    const last_exit: ?[]const u8 = if (p.last_exit) |e| try a.dupe(u8, e) else null;
    p.mutex.unlock();

    const store = approval.Store.load(a, p.opts.approvals_path) catch approval.Store{};
    const hist_lines = suggest_mod.readHistory(a, p.opts.history_path) catch &.{};
    const list = try suggest_mod.suggest(a, .{
        .health = health,
        .history = hist_lines,
        .now_ms = std.time.milliTimestamp(),
        .approvals = &store,
        .lock_advice = quick.obsLockAdvice(a),
    });

    var rows = std.ArrayListUnmanaged(PluginRow){};
    for (store.entries.items) |e| {
        // 外した権限は人の言葉で (トピック名では配信者に伝わらない)
        var denied = std.ArrayListUnmanaged([]const u8){};
        for (e.denied.subscribe) |t| try denied.append(a, approval.describeSubscribe(t).text);
        for (e.denied.publish) |t| try denied.append(a, approval.describePublish(t).text);
        for (e.denied.data_access) |t| try denied.append(a, approval.describeDataAccess(t).text);
        var strong: usize = 0;
        for (e.permissions.publish) |t| if (approval.describePublish(t).weight == .strong) {
            strong += 1;
        };
        try rows.append(a, .{ .name = e.name, .version = e.version, .path = e.path, .state = plugin.fileState(a, &store, e), .denied = denied.items, .strong = strong });
    }

    const candidates = try findCandidates(a, &store);

    // 履歴: 直近 40 件を weave history と同じ形で
    var entries = std.ArrayListUnmanaged(history.Entry){};
    const from = if (hist_lines.len > 40) hist_lines.len - 40 else 0;
    for (hist_lines[from..]) |l| {
        const e = std.json.parseFromSliceLeaky(history.Entry, a, l, .{ .ignore_unknown_fields = true }) catch continue;
        try entries.append(a, e);
    }
    var hw = std.Io.Writer.Allocating.init(a);
    history.printAll(&hw.writer, entries.items, history.localOffsetSeconds(a)) catch {};

    const health_value: std.json.Value = if (health) |h| (std.json.parseFromSliceLeaky(std.json.Value, a, h, .{}) catch .null) else .null;
    respondJson(a, stream, .{
        .ok = true,
        .running = connected and health != null,
        .connected = connected,
        .managed = managed,
        .last_exit = last_exit,
        .health = health_value,
        .suggestions = list,
        .plugins = rows.items,
        .candidates = candidates,
        .catalog = try findCatalog(a, &store),
        .history = hw.written(),
        .obs = .{ .locked = quick.obsLocked(), .advice = quick.obsLockAdvice(a), .configured = quick.obsConfigured(a) },
        .wraps = quick.listWraps(a) catch &.{},
        .log = tailLog(a),
        .cwd = std.fs.cwd().realpathAlloc(a, ".") catch ".",
    });
}

fn findCandidates(a: std.mem.Allocator, store: *const approval.Store) ![]Candidate {
    var out = std.ArrayListUnmanaged(Candidate){};
    for (try pluginDirs(a)) |dname| {
        var dir = std.fs.cwd().openDir(dname, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".wasm")) continue;
            const rel = if (std.mem.eql(u8, dname, ".")) try a.dupe(u8, e.name) else try std.fs.path.join(a, &.{ dname, e.name });
            const mp = try std.fmt.allocPrint(a, "{s}.json", .{rel[0 .. rel.len - 5]});
            const bytes = std.fs.cwd().readFileAlloc(a, mp, 1 << 20) catch continue;
            const m = approval.parseManifest(a, bytes) catch continue;
            if (store.find(m.name) != null) continue;
            if (m.title.len > 0) continue; // 説明のあるものは「プラグインを入れる」に出す
            try out.append(a, .{ .name = m.name, .path = rel });
            if (out.items.len >= 60) return out.items;
        }
    }
    std.mem.sort(Candidate, out.items, {}, struct {
        fn lt(_: void, x: Candidate, y: Candidate) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out.items;
}

fn tailLog(a: std.mem.Allocator) []const u8 {
    const f = std.fs.cwd().openFile(LOG_PATH, .{}) catch return "";
    defer f.close();
    const size = f.getEndPos() catch return "";
    const n: usize = @intCast(@min(size, 6000));
    f.seekTo(size - n) catch return "";
    const buf = a.alloc(u8, n) catch return "";
    const got = f.readAll(buf) catch return "";
    return buf[0..got];
}

fn apiPlugin(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const path = req.param(a, "path") orelse return fail(a, stream, "path がありません");
    const store = approval.Store.load(a, p.opts.approvals_path) catch approval.Store{};
    const info = plugin.inspect(a, path, &store, p.opts.trust_keys) catch |err| return fail(a, stream, plugin.errorText(err));
    respondJson(a, stream, .{ .ok = true, .plugin = info });
}

fn apiApprove(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const B = struct { path: []const u8, deny: []const []const u8 = &.{}, digest: []const u8 };
    const b = std.json.parseFromSliceLeaky(B, a, req.body, .{ .ignore_unknown_fields = true }) catch return fail(a, stream, "形式が違います");
    const e = plugin.approve(a, p.opts.approvals_path, b.path, b.deny, b.digest) catch |err| return fail(a, stream, plugin.errorText(err));
    std.debug.print("weave gui: '{s}' を承認しました (外した権限 {d} 件)\n", .{ e.name, b.deny.len });
    respondJson(a, stream, .{ .ok = true, .name = e.name, .denied = b.deny.len });
}

fn apiRemove(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const B = struct { name: []const u8 };
    const b = std.json.parseFromSliceLeaky(B, a, req.body, .{ .ignore_unknown_fields = true }) catch return fail(a, stream, "形式が違います");
    var store = approval.Store.load(a, p.opts.approvals_path) catch return fail(a, stream, "承認の記録が読めません");
    if (!store.remove(b.name)) return fail(a, stream, "承認の記録にありません");
    store.save(a, p.opts.approvals_path) catch return fail(a, stream, "承認の記録を書けませんでした");
    std.debug.print("weave gui: '{s}' の承認を取り消しました\n", .{b.name});
    respondJson(a, stream, .{ .ok = true });
}

fn apiObs(a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const B = struct { lock: bool };
    const b = std.json.parseFromSliceLeaky(B, a, req.body, .{ .ignore_unknown_fields = true }) catch return fail(a, stream, "形式が違います");
    const plan = switch (quick.checkObsLock(a, b.lock) catch return fail(a, stream, "OBS の設定を確かめられませんでした")) {
        .ok => |pl| pl,
        .refused => |why| return fail(a, stream, why),
    };
    quick.applyObsLock(a, plan, b.lock) catch return fail(a, stream, "OBS の設定を書けませんでした");
    std.debug.print("weave gui: OBS を{s}しました\n", .{if (b.lock) "ロック" else "ロック解除"});
    respondJson(a, stream, .{ .ok = true, .locked = b.lock });
}

/// OBS とつなぐ (weave setup と同じ, #112): OBS の WebSocket 設定を読み、つながるか確かめ、weave.json に書く。
/// パスワードは画面に返さない
fn apiObsSetup(a: std.mem.Allocator, stream: std.net.Stream) void {
    const r = quick.obsSetup(a) catch return fail(a, stream, "weave.json を書けませんでした");
    std.debug.print("weave gui: OBS の接続先を weave.json に書きました ({s})\n", .{if (r.connected) "つながりました" else r.problem orelse "?"});
    respondJson(a, stream, .{
        .ok = true,
        .found = r.config_path != null,
        .enabled = r.server_enabled,
        .port = r.port,
        .auth = r.auth,
        .connected = r.connected,
        .scenes = r.scenes,
        .problem = r.problem,
    });
}

/// ラップしたツールの宣言を変える (#85): {name, on_excess: "warn"|"pause"} か {name, rate: 回数}。
/// 起動中の WEAVE はファイルの更新に気づいて読み直すので、起動し直さなくてよい
fn apiWrap(a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const B = struct { name: []const u8, on_excess: ?[]const u8 = null, rate: ?u32 = null };
    const b = std.json.parseFromSliceLeaky(B, a, req.body, .{ .ignore_unknown_fields = true }) catch return fail(a, stream, "形式が違います");
    const res = if (b.on_excess) |m| quick.setWrapOnExcess(a, b.name, m) else if (b.rate) |r| quick.setWrapRate(a, b.name, r) else return fail(a, stream, "形式が違います");
    res catch |err| return fail(a, stream, switch (err) {
        error.BadName, error.NotWrapped => "ラップしたツールにありません",
        error.BadValue => "値が違います",
        else => "宣言を書けませんでした",
    });
    std.debug.print("weave gui: '{s}' の宣言を変えました ({s})\n", .{ b.name, req.body });
    respondJson(a, stream, .{ .ok = true });
}

/// 学習モードのツールを「記録した操作だけを許す」宣言にする (weave wrap lock と同じ、#86)。
/// count は画面で見せた操作の数。見せた後に記録が増えていたら書き換えない (見ていないものを許さない)
fn apiWrapLock(a: std.mem.Allocator, stream: std.net.Stream, req: Req) void {
    const B = struct { name: []const u8, count: usize };
    const b = std.json.parseFromSliceLeaky(B, a, req.body, .{ .ignore_unknown_fields = true }) catch return fail(a, stream, "形式が違います");
    const n = quick.lockWrap(a, b.name, b.count) catch |err| return fail(a, stream, switch (err) {
        error.BadName, error.NotWrapped => "ラップしたツールにありません",
        error.NothingLearned => "まだ操作の記録がありません",
        error.Changed => "表示した後に記録が増えました。もう一度見てから押してください",
        else => "宣言を書けませんでした",
    });
    std.debug.print("weave gui: '{s}' をロックしました (許す操作 {d} 個)\n", .{ b.name, n });
    respondJson(a, stream, .{ .ok = true, .count = n });
}

// ------------------------------------------------------------------
// WEAVE の起動・停止 (weave up と同じ: supervisor つきで、承認したプラグインを起動する)
// ------------------------------------------------------------------

fn apiStart(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream) void {
    p.mutex.lock();
    const busy = p.child_pid != 0 or p.connected;
    p.mutex.unlock();
    if (busy) return fail(a, stream, "WEAVE はもう動いています");
    if (platform.is_windows) return apiStartWindows(p, a, stream);
    const pid = spawnWeave(p, a) catch return fail(a, stream, "WEAVE を起動できませんでした (zig build で WEAVE を作ってありますか?)");
    p.mutex.lock();
    p.child_pid = pid;
    if (p.last_exit) |e| p.gpa.free(e);
    p.last_exit = null;
    p.mutex.unlock();
    const t = std.Thread.spawn(.{}, reap, .{ p, @as(posix.pid_t, @intCast(pid)) }) catch null;
    if (t) |th| th.detach();
    std.debug.print("weave gui: WEAVE を起動しました (pid {d}, ログ {s})\n", .{ pid, LOG_PATH });
    respondJson(a, stream, .{ .ok = true, .pid = pid });
}

fn spawnWeave(p: *Panel, a: std.mem.Allocator) !posix.pid_t {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try platform.selfExeDir(&dir_buf);
    const exe = try std.fs.path.joinZ(a, &.{ dir, "WEAVE" });
    try std.fs.cwd().access(exe, .{});
    const argv = try a.allocSentinel(?[*:0]const u8, 2, null);
    argv[0] = exe.ptr;
    argv[1] = "--supervise";
    var env = try std.process.getEnvMap(a);
    // パネルが状態を読むためのトークン。自分で決めたものがあればそれを使う
    if (p.opts.core_token == null) try env.put("WEAVE_DASHBOARD_TOKEN", &p.child_token);
    const envp = try std.process.createNullDelimitedEnvMap(a, &env);

    std.fs.cwd().makePath(".weave") catch {};
    const log_fd = try posix.open(LOG_PATH, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    defer posix.close(log_fd);
    const null_fd = try posix.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    defer posix.close(null_fd);

    const pid = try posix.fork();
    if (pid == 0) {
        posix.dup2(null_fd, 0) catch std.os.linux.exit(127);
        posix.dup2(log_fd, 1) catch std.os.linux.exit(127);
        posix.dup2(log_fd, 2) catch std.os.linux.exit(127);
        _ = posix.execveZ(exe, argv, envp) catch {};
        std.os.linux.exit(127);
    }
    return pid;
}

// ---- Windows: fork が無いので std.process.Child で起動し、出力はスレッドでログに書く ----

fn apiStartWindows(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream) void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = platform.selfExeDir(&dir_buf) catch return fail(a, stream, "WEAVE を起動できませんでした");
    const exe = std.fs.path.join(p.gpa, &.{ dir, platform.exeName("WEAVE") }) catch return fail(a, stream, "WEAVE を起動できませんでした");
    defer p.gpa.free(exe);
    std.fs.cwd().access(exe, .{}) catch return fail(a, stream, "weave-core.exe が見つかりません (weave.exe と同じフォルダに置いてください)");
    var env = std.process.getEnvMap(a) catch return fail(a, stream, "WEAVE を起動できませんでした");
    if (p.opts.core_token == null) env.put("WEAVE_DASHBOARD_TOKEN", &p.child_token) catch {};
    env.put("WEAVE_STOP_ON_STDIN", "1") catch {};
    std.fs.cwd().makePath(".weave") catch {};
    const log_file = std.fs.cwd().createFile(LOG_PATH, .{}) catch return fail(a, stream, "ログを書けませんでした");

    var child = std.process.Child.init(&.{ exe, "--supervise" }, p.gpa);
    child.env_map = &env;
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.spawn() catch {
        log_file.close();
        return fail(a, stream, "WEAVE を起動できませんでした");
    };
    platform.tieToParent(&child); // パネルが終わったら WEAVE も必ず終わる
    const out = child.stdout.?;
    const err = child.stderr.?;
    const in = child.stdin.?;
    child.stdout = null;
    child.stderr = null;
    child.stdin = null;
    const sink = p.gpa.create(LogSink) catch unreachable;
    sink.* = .{ .file = log_file, .open = 2 };
    for ([_]std.fs.File{ out, err }) |src| {
        const t = std.Thread.spawn(.{}, LogSink.pump, .{ sink, p.gpa, src }) catch {
            src.close();
            sink.done(p.gpa);
            continue;
        };
        t.detach();
    }
    p.mutex.lock();
    p.child_pid = @intCast(@intFromPtr(child.id));
    p.child_stdin = @intFromPtr(in.handle);
    if (p.last_exit) |e| p.gpa.free(e);
    p.last_exit = null;
    p.mutex.unlock();
    const t = std.Thread.spawn(.{}, reapWindows, .{ p, child }) catch null;
    if (t) |th| th.detach();
    std.debug.print("weave gui: WEAVE を起動しました (ログ {s})\n", .{LOG_PATH});
    respondJson(a, stream, .{ .ok = true });
}

/// 子の標準出力・標準エラーをログに書く。両方が閉じたらログを閉じる
const LogSink = struct {
    file: std.fs.File,
    mutex: std.Thread.Mutex = .{},
    open: u8,

    fn pump(self: *LogSink, gpa: std.mem.Allocator, src: std.fs.File) void {
        defer self.done(gpa);
        defer src.close();
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = src.read(&buf) catch break;
            if (n == 0) break;
            self.mutex.lock();
            self.file.writeAll(buf[0..n]) catch {};
            self.mutex.unlock();
        }
    }
    fn done(self: *LogSink, gpa: std.mem.Allocator) void {
        self.mutex.lock();
        self.open -= 1;
        const last = self.open == 0;
        self.mutex.unlock();
        if (!last) return;
        self.file.close();
        gpa.destroy(self);
    }
};

fn reapWindows(p: *Panel, child_in: std.process.Child) void {
    var child = child_in;
    const id: i64 = @intCast(@intFromPtr(child.id));
    const term = child.wait() catch std.process.Child.Term{ .Unknown = 0 };
    var buf: [128]u8 = undefined;
    const why: []const u8 = switch (term) {
        .Exited => |c| if (c == 0) "止めました" else std.fmt.bufPrint(&buf, "終了しました (終了コード {d})。下のログを確かめてください", .{c}) catch "終了しました",
        else => "止まりました",
    };
    p.mutex.lock();
    defer p.mutex.unlock();
    if (p.child_pid == id) {
        p.child_pid = 0;
        if (p.child_stdin != 0) std.os.windows.CloseHandle(@ptrFromInt(p.child_stdin));
        p.child_stdin = 0;
    }
    if (p.last_exit) |e| p.gpa.free(e);
    p.last_exit = p.gpa.dupe(u8, why) catch null;
}

fn reap(p: *Panel, pid: posix.pid_t) void {
    const r = posix.waitpid(pid, 0);
    const st = r.status;
    var buf: [128]u8 = undefined;
    const why: []const u8 = if (posix.W.IFEXITED(st)) switch (posix.W.EXITSTATUS(st)) {
        0 => "止めました",
        127 => "起動できませんでした (WEAVE が見つからない)",
        else => |c| std.fmt.bufPrint(&buf, "終了しました (終了コード {d})。下のログを確かめてください", .{c}) catch "終了しました",
    } else if (posix.W.IFSIGNALED(st))
        std.fmt.bufPrint(&buf, "シグナル {d} で止まりました", .{posix.W.TERMSIG(st)}) catch "止まりました"
    else
        "止まりました";
    p.mutex.lock();
    defer p.mutex.unlock();
    if (p.child_pid == pid) p.child_pid = 0;
    if (p.last_exit) |e| p.gpa.free(e);
    p.last_exit = p.gpa.dupe(u8, why) catch null;
}

fn apiStop(p: *Panel, a: std.mem.Allocator, stream: std.net.Stream) void {
    p.mutex.lock();
    const pid = p.child_pid;
    const connected = p.connected;
    p.mutex.unlock();
    if (pid == 0) {
        if (connected) return fail(a, stream, "この WEAVE はパネルの外で起動しています。起動したターミナルで Ctrl+C で止めてください");
        return fail(a, stream, "WEAVE は動いていません");
    }
    if (platform.is_windows) {
        // 標準入力を閉じて伝える (WEAVE は受け取ったら静かに止まる)
        p.mutex.lock();
        const h = p.child_stdin;
        p.child_stdin = 0;
        p.mutex.unlock();
        if (h != 0) std.os.windows.CloseHandle(@ptrFromInt(h));
    } else posix.kill(@intCast(pid), posix.SIG.INT) catch {};
    // 止まるまで最大 5 秒待つ。止まらなければ強制終了
    var waited: usize = 0;
    while (waited < 100) : (waited += 1) {
        std.Thread.sleep(50 * std.time.ns_per_ms);
        p.mutex.lock();
        const gone = p.child_pid != pid;
        p.mutex.unlock();
        if (gone) return respondJson(a, stream, .{ .ok = true });
    }
    if (platform.is_windows) {
        std.os.windows.TerminateProcess(@ptrFromInt(@as(usize, @intCast(pid))), 1) catch {};
    } else posix.kill(@intCast(pid), posix.SIG.KILL) catch {};
    respondJson(a, stream, .{ .ok = true, .forced = true });
}

// ------------------------------------------------------------------
// テスト
// ------------------------------------------------------------------

test "admit: only our own Host, a token for the API, our own Origin and JSON for writes" {
    const tok = "0123456789abcdef0123456789abcdef";
    const base = Req{ .method = "GET", .path = "/api/state", .query = "", .host = "127.0.0.1:3040", .token = tok };
    try std.testing.expectEqual(Verdict.ok, admit(base, 3040, tok));

    var r = base;
    r.host = "evil.example:3040"; // DNS rebinding
    try std.testing.expectEqual(Verdict.bad_host, admit(r, 3040, tok));
    r = base;
    r.host = "localhost:3040";
    try std.testing.expectEqual(Verdict.ok, admit(r, 3040, tok));

    r = base;
    r.token = null;
    try std.testing.expectEqual(Verdict.bad_token, admit(r, 3040, tok));
    r.token = "wrong";
    try std.testing.expectEqual(Verdict.bad_token, admit(r, 3040, tok));
    // ページ自体はトークンなしで返す
    r.path = "/";
    try std.testing.expectEqual(Verdict.ok, admit(r, 3040, tok));

    r = base;
    r.method = "POST";
    r.path = "/api/approve";
    r.content_type = "application/json";
    r.origin = "http://127.0.0.1:3040";
    try std.testing.expectEqual(Verdict.ok, admit(r, 3040, tok));
    r.origin = "https://evil.example";
    try std.testing.expectEqual(Verdict.bad_origin, admit(r, 3040, tok));
    r.origin = null;
    r.content_type = "text/plain"; // フォームの送信 (CORS の事前確認が要らない形) は受けない
    try std.testing.expectEqual(Verdict.bad_content_type, admit(r, 3040, tok));
}

test "percentDecode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("wasm-apps/a b.wasm", try percentDecode(arena.allocator(), "wasm-apps%2Fa%20b.wasm"));
    try std.testing.expectError(error.BadEscape, percentDecode(arena.allocator(), "%zz"));
}
