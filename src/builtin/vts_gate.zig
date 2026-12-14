//! VtsGate — VTube Studio を操作する既存ツールを、WEAVE を通して使う (#82)。
//!
//! ツールは VTube Studio の接続先を 8001 から WEAVE の 8002 に変えるだけ (VTube Studio のプラグインは
//! ポートを変えられるように作ることになっている)。WEAVE は VTube Studio のふりをして間に入り、
//! 要求を 1 つずつ確かめてから本物の VTube Studio に渡す (ObsGate の VTube Studio 版)。
//!
//! ツールの見分け方: VTube Studio にはパスワードが無く、プラグインは認証の要求に自分の名前 (pluginName) を
//! 載せる。.weave/vts/<name>.json の plugin_name と一致したものを、そのツールとして扱う。
//! 認証そのもの (VTube Studio の「このプラグインを許可しますか」) は今まで通り VTube Studio が行う。
//!
//! - 学習モード: 全部通して、使った操作と対象 (ホットキー名・表情ファイルなど) を記録する
//! - 宣言どおり: allow にある操作だけを通す。ほかは APIError で断り、VTube Studio に届かない
//! - モデルの切り替え・NDI の設定は、学習モードでも通さない (配信中に勝手に変わると事故になる)
//! - 頻度の上限を超えたら、そのツールだけを一定時間止める。ただし顔の動きを送る
//!   InjectParameterDataRequest は毎秒何十回も来るのが普通なので、頻度には数えない
//! - 影響範囲: VTube Studio を「VtsEgress」(実世界のシンク) としてグラフに載せる
const std = @import("std");
const ws = @import("../transport/ws_proto.zig");
const event_bus = @import("../core/event_bus.zig");
const obs_gate = @import("obs_gate.zig");
const log = @import("../common/log.zig");

pub const DEFAULT_PORT: u16 = 8002;
pub const VTS_PORT: u16 = 8001;
pub const EGRESS_NAME = "VtsEgress";
const EGRESS_NODE_ID: u32 = 399;
const FIRST_NODE_ID: u32 = 400;
const MAX_FRAME = 16 * 1024 * 1024;

/// WEAVE が返すエラーの番号 (VTube Studio の番号と重ならないように大きくする)
pub const ERR_UNKNOWN_TOOL: i64 = 9100;
pub const ERR_DENIED: i64 = 9101;
pub const ERR_PAUSED: i64 = 9102;
pub const ERR_NOT_AUTHENTICATED: i64 = 9103;

/// .weave/vts/<name>.json
pub const Spec = struct {
    name: []const u8,
    /// ツールが VTube Studio に名乗る名前 (AuthenticationTokenRequest の pluginName)
    plugin_name: []const u8,
    description: []const u8 = "",
    /// "enforce" (宣言どおり) | "learn" (全部通して、使った操作を記録する)
    mode: []const u8 = "learn",
    /// 許す操作。"HotkeyTriggerRequest" (どの対象でも) / "HotkeyTriggerRequest:Wave" (そのホットキーだけ) /
    /// "ExpressionActivationRequest:smile.exp3.json" / "Item*" (前方一致)。読むだけの要求は常に通す
    allow: [][]const u8 = &.{},
    learned: [][]const u8 = &.{},
    rate_per_sec: f64 = 20,
    burst: f64 = 40,
    quarantine_secs: u32 = 10,
};

/// 学習モードでも通さない (配信中に勝手に変わると事故になる)
pub const ALWAYS_ASK = [_][]const u8{ "ModelLoadRequest", "NDIConfigRequest" };

/// 認証の前でも通す要求
fn isPreAuth(mt: []const u8) bool {
    const eq = std.mem.eql;
    return eq(u8, mt, "APIStateRequest") or eq(u8, mt, "AuthenticationTokenRequest") or eq(u8, mt, "AuthenticationRequest");
}

/// 状態を読むだけの要求 (VTube Studio の公開 API の一覧から)。常に通す
pub fn isRead(mt: []const u8) bool {
    const reads = [_][]const u8{
        "APIStateRequest",               "StatisticsRequest",            "VTSFolderInfoRequest",   "CurrentModelRequest",
        "AvailableModelsRequest",        "HotkeysInCurrentModelRequest", "ExpressionStateRequest", "ArtMeshListRequest",
        "FaceFoundRequest",              "InputParameterListRequest",    "ParameterValueRequest",  "Live2DParameterListRequest",
        "GetCurrentModelPhysicsRequest", "SceneColorOverlayInfoRequest", "ItemListRequest",        "PostProcessingListRequest",
        "EventSubscriptionRequest",      "AuthenticationTokenRequest",   "AuthenticationRequest",
    };
    for (reads) |r| if (std.mem.eql(u8, r, mt)) return true;
    return false;
}

fn isAlwaysAsk(mt: []const u8) bool {
    for (ALWAYS_ASK) |x| if (std.mem.eql(u8, x, mt)) return true;
    return false;
}

/// 顔の動きなど、毎秒何十回も来るのが普通の要求 (頻度の上限に数えない)
fn isStream(mt: []const u8) bool {
    return std.mem.eql(u8, mt, "InjectParameterDataRequest");
}

/// 要求の対象 (宣言の "<要求>:<対象>" の対象)。対象を持たない要求は null
pub fn targetOf(mt: []const u8, data: std.json.Value) ?[]const u8 {
    if (data != .object) return null;
    const field: []const u8 = if (std.mem.eql(u8, mt, "HotkeyTriggerRequest"))
        "hotkeyID"
    else if (std.mem.eql(u8, mt, "ExpressionActivationRequest"))
        "expressionFile"
    else if (std.mem.eql(u8, mt, "ModelLoadRequest"))
        "modelID"
    else if (std.mem.eql(u8, mt, "ItemLoadRequest"))
        "fileName"
    else if (std.mem.eql(u8, mt, "ParameterCreationRequest") or std.mem.eql(u8, mt, "ParameterDeletionRequest"))
        "parameterName"
    else
        return null;
    const v = data.object.get(field) orelse return null;
    return if (v == .string) v.string else null;
}

/// InjectParameterDataRequest で書き換えるパラメータの名前 (宣言の対象はパラメータごと)
fn paramIds(data: std.json.Value, out: [][]const u8) usize {
    if (data != .object) return 0;
    const pv = data.object.get("parameterValues") orelse return 0;
    if (pv != .array) return 0;
    var n: usize = 0;
    for (pv.array.items) |p| {
        if (n >= out.len) break;
        if (p != .object) continue;
        const id = p.object.get("id") orelse continue;
        if (id != .string) continue;
        out[n] = id.string;
        n += 1;
    }
    return n;
}

const Tool = struct {
    spec_path: []const u8,
    parsed: std.json.Parsed(Spec),
    node_id: u32,
    mutex: std.Thread.Mutex = .{},
    tokens: f64,
    last_refill_ms: i64,
    quarantine_until_ms: i64 = 0,
    learned: std.StringArrayHashMapUnmanaged(void) = .{},
    forwarded: u64 = 0,
    denied: u64 = 0,
    last_deny_emit_ms: i64 = 0,
    registered: bool = false,

    fn spec(self: *const Tool) Spec {
        return self.parsed.value;
    }
    fn name(self: *const Tool) []const u8 {
        return self.parsed.value.name;
    }
    fn learning(self: *const Tool) bool {
        return std.mem.eql(u8, self.parsed.value.mode, "learn");
    }
    fn take(self: *Tool, now: i64) bool {
        const s = self.spec();
        const dt = @as(f64, @floatFromInt(@max(0, now - self.last_refill_ms))) / 1000.0;
        self.tokens = @min(s.burst, self.tokens + dt * s.rate_per_sec);
        self.last_refill_ms = now;
        if (self.tokens < 1) return false;
        self.tokens -= 1;
        return true;
    }
    fn deinit(self: *Tool, a: std.mem.Allocator) void {
        for (self.learned.keys()) |k| a.free(k);
        self.learned.deinit(a);
        self.parsed.deinit();
        a.free(self.spec_path);
    }
};

pub const Options = struct {
    bind: []const u8 = "127.0.0.1",
    port: u16 = DEFAULT_PORT,
    upstream_host: []const u8 = "127.0.0.1",
    upstream_port: u16 = VTS_PORT,
    dir: []const u8 = ".weave/vts",
};

pub const VtsGate = struct {
    allocator: std.mem.Allocator,
    bus: *event_bus.EventBus,
    opts: Options,
    tools: std.ArrayListUnmanaged(*Tool) = .{},
    server: ?std.net.Server = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accept_thread: ?std.Thread = null,
    conns_mutex: std.Thread.Mutex = .{},
    conns: std.ArrayListUnmanaged(*Conn) = .{},

    /// .weave/vts/*.json を読む。1 つも無ければ null (待ち受けない)
    pub fn init(allocator: std.mem.Allocator, bus: *event_bus.EventBus, opts: Options) !?*VtsGate {
        const self = try allocator.create(VtsGate);
        self.* = .{ .allocator = allocator, .bus = bus, .opts = opts };
        var dir = std.fs.cwd().openDir(opts.dir, .{ .iterate = true }) catch {
            allocator.destroy(self);
            return null;
        };
        defer dir.close();
        var it = dir.iterate();
        var next_id = FIRST_NODE_ID;
        const now = std.time.milliTimestamp();
        while (try it.next()) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
            const path = try std.fs.path.join(allocator, &.{ opts.dir, e.name });
            const bytes = dir.readFileAlloc(allocator, e.name, 1 << 20) catch {
                allocator.free(path);
                continue;
            };
            defer allocator.free(bytes);
            const parsed = std.json.parseFromSlice(Spec, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
                log.warn("VtsGate: invalid spec {s}: {any}", .{ path, err });
                allocator.free(path);
                continue;
            };
            const t = try allocator.create(Tool);
            t.* = .{ .spec_path = path, .parsed = parsed, .node_id = next_id, .tokens = parsed.value.burst, .last_refill_ms = now };
            for (parsed.value.learned) |l| try t.learned.put(allocator, try allocator.dupe(u8, l), {});
            next_id += 1;
            try self.tools.append(allocator, t);
        }
        if (self.tools.items.len == 0) {
            self.deinit();
            return null;
        }
        return self;
    }

    pub fn deinit(self: *VtsGate) void {
        self.stop();
        for (self.tools.items) |t| {
            t.deinit(self.allocator);
            self.allocator.destroy(t);
        }
        self.tools.deinit(self.allocator);
        self.conns.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn start(self: *VtsGate) !void {
        const addr = try std.net.Address.parseIp(self.opts.bind, self.opts.port);
        self.server = try ws.listenExclusive(addr);
        self.running.store(true, .release);
        if (self.bus.graph) |g| {
            // VTube Studio 自体を、実世界を動かすシンクとして載せる (影響範囲に出る)
            g.registerNodeIn(EGRESS_NODE_ID, EGRESS_NAME, .native, "egress") catch {};
            g.updateSubscription(EGRESS_NODE_ID, "core.vts.request.*") catch {};
            g.updateNodeStatus(EGRESS_NODE_ID, .active);
        }
        for (self.tools.items) |t| self.register(t);
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        log.info("VtsGate: listening on ws://{s}:{d} for {d} tool(s) → VTube Studio {s}:{d}", .{ self.opts.bind, self.opts.port, self.tools.items.len, self.opts.upstream_host, self.opts.upstream_port });
    }

    pub fn stop(self: *VtsGate) void {
        if (!self.running.swap(false, .acq_rel)) return;
        if (self.server) |s| {
            var wake = s.listen_address;
            if (wake.any.family == std.posix.AF.INET and wake.in.sa.addr == 0) wake = std.net.Address.parseIp("127.0.0.1", wake.getPort()) catch wake;
            if (std.net.tcpConnectToAddress(wake)) |c| c.close() else |_| {}
        }
        self.conns_mutex.lock();
        for (self.conns.items) |c| c.shutdown();
        self.conns_mutex.unlock();
        if (self.accept_thread) |t| t.join();
        var waited: u32 = 0;
        while (waited < 100) : (waited += 1) {
            self.conns_mutex.lock();
            const n = self.conns.items.len;
            self.conns_mutex.unlock();
            if (n == 0) break;
            std.Thread.sleep(20 * std.time.ns_per_ms);
        }
        if (self.server) |*s| s.deinit();
        self.server = null;
    }

    fn register(self: *VtsGate, t: *Tool) void {
        const g = self.bus.graph orelse return;
        if (!t.registered) {
            g.registerNodeIn(t.node_id, t.name(), .wrapped, "vts") catch return;
            t.registered = true;
            for (t.spec().allow) |a| self.recordUse(t, a);
            for (t.learned.keys()) |a| self.recordUse(t, a);
        }
        g.updateNodeStatus(t.node_id, .starting);
    }

    /// 使う操作を「出すもの」としてグラフに載せる (影響範囲で VtsEgress につながる)
    fn recordUse(self: *VtsGate, t: *Tool, key: []const u8) void {
        const g = self.bus.graph orelse return;
        const mt = if (std.mem.indexOfScalar(u8, key, ':')) |c| key[0..c] else key;
        if (isRead(mt)) return;
        var buf: [160]u8 = undefined;
        const topic = std.fmt.bufPrint(&buf, "core.vts.request.{s}", .{mt}) catch return;
        g.recordPublish(t.node_id, topic) catch {};
    }

    fn findTool(self: *VtsGate, plugin_name: []const u8) ?*Tool {
        for (self.tools.items) |t| if (std.mem.eql(u8, t.spec().plugin_name, plugin_name)) return t;
        return null;
    }

    fn isConnected(self: *VtsGate, t: *Tool) bool {
        self.conns_mutex.lock();
        defer self.conns_mutex.unlock();
        for (self.conns.items) |c| if (c.tool == t) return true;
        return false;
    }

    fn publishStatus(self: *VtsGate, t: *Tool, state: []const u8, reason: []const u8) void {
        var buf: [1024]u8 = undefined;
        var w = std.io.Writer.fixed(&buf);
        w.print("{f}", .{std.json.fmt(.{ .node_id = t.node_id, .name = t.name(), .state = state, .reason = reason, .forwarded = t.forwarded, .denied = t.denied }, .{})}) catch return;
        self.bus.publish(obs_gate.STATUS_TOPIC, w.buffered(), .BestEffort, 0) catch {};
    }

    fn saveLearned(self: *VtsGate, t: *Tool) void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var v = t.spec();
        v.learned = t.learned.keys();
        const out = std.fmt.allocPrint(arena.allocator(), "{f}\n", .{std.json.fmt(v, .{ .whitespace = .indent_2 })}) catch return;
        std.fs.cwd().writeFile(.{ .sub_path = t.spec_path, .data = out }) catch |err| log.warn("VtsGate: cannot save {s}: {any}", .{ t.spec_path, err });
    }

    fn acceptLoop(self: *VtsGate) void {
        while (self.running.load(.acquire)) {
            const conn = (self.server orelse return).accept() catch |err| {
                if (!self.running.load(.acquire)) return;
                log.warn("VtsGate: accept failed: {any}", .{err});
                std.Thread.sleep(50 * std.time.ns_per_ms);
                continue;
            };
            if (!self.running.load(.acquire)) {
                conn.stream.close();
                return;
            }
            const c = self.allocator.create(Conn) catch {
                conn.stream.close();
                continue;
            };
            c.* = .{ .gate = self, .client = conn.stream };
            self.conns_mutex.lock();
            self.conns.append(self.allocator, c) catch {
                self.conns_mutex.unlock();
                conn.stream.close();
                self.allocator.destroy(c);
                continue;
            };
            self.conns_mutex.unlock();
            const th = std.Thread.spawn(.{}, Conn.run, .{c}) catch {
                self.dropConn(c);
                conn.stream.close();
                continue;
            };
            th.detach();
        }
    }

    fn dropConn(self: *VtsGate, c: *Conn) void {
        self.conns_mutex.lock();
        for (self.conns.items, 0..) |x, i| if (x == c) {
            _ = self.conns.swapRemove(i);
            break;
        };
        self.conns_mutex.unlock();
        self.allocator.destroy(c);
    }
};

const Conn = struct {
    gate: *VtsGate,
    client: std.net.Stream,
    upstream: ?std.net.Stream = null,
    tool: ?*Tool = null,
    client_mutex: std.Thread.Mutex = .{},
    up_mutex: std.Thread.Mutex = .{},
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn shutdown(self: *Conn) void {
        std.posix.shutdown(self.client.handle, .both) catch {};
        if (self.upstream) |u| std.posix.shutdown(u.handle, .both) catch {};
    }

    fn sendClient(self: *Conn, data: []const u8) !void {
        self.client_mutex.lock();
        defer self.client_mutex.unlock();
        try ws.writeFrame(self.client, .text, data, false);
    }

    fn sendUp(self: *Conn, data: []const u8) !void {
        self.up_mutex.lock();
        defer self.up_mutex.unlock();
        try ws.writeFrame(self.upstream.?, .text, data, true);
    }

    /// VTube Studio と同じ形のエラーを返す
    fn replyError(self: *Conn, rid: []const u8, id: i64, message: []const u8) !void {
        var buf: [2048]u8 = undefined;
        var w = std.io.Writer.fixed(&buf);
        try w.print("{f}", .{std.json.fmt(.{
            .apiName = "VTubeStudioPublicAPI",
            .apiVersion = "1.0",
            .timestamp = std.time.milliTimestamp(),
            .requestID = rid,
            .messageType = "APIError",
            .data = .{ .errorID = id, .message = message },
        }, .{})});
        try self.sendClient(w.buffered());
    }

    fn run(self: *Conn) void {
        const gate = self.gate;
        const a = gate.allocator;
        defer {
            self.closed.store(true, .release);
            self.client.close();
            if (self.upstream) |u| u.close();
            const t = self.tool;
            self.tool = null;
            if (t) |tt| {
                if (!gate.isConnected(tt)) if (gate.bus.graph) |g| g.updateNodeStatus(tt.node_id, .starting);
                log.info("VtsGate: {s} disconnected", .{tt.name()});
            }
            gate.dropConn(self);
        }
        // ツールとの WebSocket
        var head_buf: [ws.MAX_HEADER_BYTES]u8 = undefined;
        const head = ws.readHead(self.client, &head_buf) catch return;
        const req = ws.parseRequest(head) catch return;
        ws.writeUpgrade(self.client, req.ws_key orelse return) catch return;
        // 本物の VTube Studio へ
        const addr = std.net.Address.resolveIp(gate.opts.upstream_host, gate.opts.upstream_port) catch return;
        const up = std.net.tcpConnectToAddress(addr) catch |err| {
            log.warn("VtsGate: cannot reach VTube Studio at {s}:{d}: {any}", .{ gate.opts.upstream_host, gate.opts.upstream_port, err });
            return;
        };
        self.upstream = up;
        ws.clientHandshake(up, gate.opts.upstream_host, gate.opts.upstream_port, "/", "") catch return;
        const reader = std.Thread.spawn(.{}, upstreamLoop, .{self}) catch return;
        defer {
            std.posix.shutdown(up.handle, .both) catch {};
            reader.join();
        }

        while (gate.running.load(.acquire)) {
            const frame = ws.readMessage(self.client, a, MAX_FRAME) catch return;
            defer a.free(frame.payload);
            switch (frame.opcode) {
                .close => return,
                .ping => {
                    self.client_mutex.lock();
                    ws.writeFrame(self.client, .pong, frame.payload, false) catch {};
                    self.client_mutex.unlock();
                    continue;
                },
                .text, .binary => {},
                else => continue,
            }
            self.onMessage(frame.payload) catch return;
        }
    }

    fn onMessage(self: *Conn, raw: []const u8) !void {
        const gate = self.gate;
        const a = gate.allocator;
        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return self.replyError("", ERR_DENIED, "WEAVE: JSON ではありません");
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const o = parsed.value.object;
        const rid: []const u8 = if (o.get("requestID")) |v| (if (v == .string) v.string else "") else "";
        const mt_v = o.get("messageType") orelse return self.replyError(rid, ERR_DENIED, "WEAVE: messageType がありません");
        if (mt_v != .string) return;
        const mt = mt_v.string;
        const data = o.get("data") orelse .null;
        var msg_buf: [512]u8 = undefined;

        // 名乗り: 認証の要求の pluginName で、どのツールかを決める
        if (std.mem.eql(u8, mt, "AuthenticationTokenRequest") or std.mem.eql(u8, mt, "AuthenticationRequest")) {
            const pn: []const u8 = if (data == .object) (if (data.object.get("pluginName")) |v| (if (v == .string) v.string else "") else "") else "";
            const t = gate.findTool(pn) orelse {
                log.warn("VtsGate: unknown plugin '{s}' (not in {s}/*.json)", .{ pn, gate.opts.dir });
                const m = std.fmt.bufPrint(&msg_buf, "WEAVE: 「{s}」は WEAVE に登録されていません (weave vts add <名前> --plugin \"{s}\")", .{ pn, pn }) catch "WEAVE: unknown plugin";
                return self.replyError(rid, ERR_UNKNOWN_TOOL, m);
            };
            if (self.tool) |cur| if (cur != t) return self.replyError(rid, ERR_DENIED, "WEAVE: 1 つの接続で別のプラグインとして名乗り直すことはできません");
            if (self.tool == null) {
                self.tool = t;
                if (gate.bus.graph) |g| if (t.quarantine_until_ms == 0) g.updateNodeStatus(t.node_id, .active);
                log.info("VtsGate: {s} connected ({s})", .{ t.name(), if (t.learning()) "learn" else "enforce" });
                gate.publishStatus(t, "active", if (t.learning()) "学習中: 使った操作を記録しています" else "接続しました");
            }
            return self.sendUp(raw);
        }
        const t = self.tool orelse {
            if (isPreAuth(mt)) return self.sendUp(raw);
            return self.replyError(rid, ERR_NOT_AUTHENTICATED, "WEAVE: 先に AuthenticationRequest で名乗ってください");
        };

        var ids: [64][]const u8 = undefined;
        var keys_buf: [64][]const u8 = undefined;
        var kb: [64][160]u8 = undefined;
        var nkeys: usize = 0;
        if (isStream(mt)) {
            const n = paramIds(data, &ids);
            for (ids[0..n]) |id| {
                keys_buf[nkeys] = std.fmt.bufPrint(&kb[nkeys], "{s}:{s}", .{ mt, id }) catch mt;
                nkeys += 1;
            }
            if (n == 0) {
                keys_buf[0] = mt;
                nkeys = 1;
            }
        } else {
            keys_buf[0] = if (targetOf(mt, data)) |tg| (std.fmt.bufPrint(&kb[0], "{s}:{s}", .{ mt, tg }) catch mt) else mt;
            nkeys = 1;
        }
        const keys = keys_buf[0..nkeys];

        const now = std.time.milliTimestamp();
        t.mutex.lock();
        const verdict = self.judge(t, mt, keys, now, &msg_buf);
        t.mutex.unlock();
        switch (verdict) {
            .denied => |m| return self.replyError(rid, ERR_DENIED, m),
            .paused => |m| return self.replyError(rid, ERR_PAUSED, m),
            .ok => {},
        }
        try self.sendUp(raw);
        t.mutex.lock();
        t.forwarded += 1;
        t.mutex.unlock();
        if (!isRead(mt)) gate.recordUse(t, mt);
    }

    const Verdict = union(enum) { ok, denied: []const u8, paused: []const u8 };

    fn judge(self: *Conn, t: *Tool, mt: []const u8, keys: []const []const u8, now: i64, msg_buf: []u8) Verdict {
        const gate = self.gate;
        const s = t.spec();
        if (isRead(mt)) return .ok;
        if (t.quarantine_until_ms > now) {
            const left = @divFloor(t.quarantine_until_ms - now + 999, 1000);
            return .{ .paused = std.fmt.bufPrint(msg_buf, "WEAVE: {s} は操作が多すぎたため一時停止中です (あと {d} 秒)", .{ s.name, left }) catch "WEAVE: paused" };
        }
        for (keys) |key| {
            const allowed = if (t.learning()) !isAlwaysAsk(mt) else obs_gate.matches(s.allow, key);
            if (allowed) continue;
            t.denied += 1;
            if (now - t.last_deny_emit_ms >= 1000) {
                var tb: [320]u8 = undefined;
                const topic = std.fmt.bufPrint(&tb, "core.vts.request.{s}", .{key}) catch mt;
                emitSecurity(gate.bus, "acl_denied", t.node_id, s.name, "vts_request", topic);
                t.last_deny_emit_ms = now;
            }
            return .{ .denied = std.fmt.bufPrint(msg_buf, "WEAVE: {s} には {s} の権限がありません ({s}/{s}.json の allow に無い操作)", .{ s.name, key, gate.opts.dir, s.name }) catch "WEAVE: denied" };
        }
        if (!isStream(mt) and !t.take(now)) {
            t.quarantine_until_ms = now + @as(i64, s.quarantine_secs) * 1000;
            t.denied += 1;
            var rb: [256]u8 = undefined;
            const reason = std.fmt.bufPrint(&rb, "1 秒に {d} 回を超える操作。{s} から VTube Studio への操作だけを {d} 秒止めました", .{ @as(u32, @intFromFloat(s.rate_per_sec)), s.name, s.quarantine_secs }) catch "too many requests";
            emitSecurity(gate.bus, "limit_exceeded", t.node_id, s.name, "vts_rate", reason);
            if (gate.bus.graph) |g| g.updateNodeStatus(t.node_id, .quarantined);
            gate.publishStatus(t, "quarantined", reason);
            log.warn("VtsGate: {s} paused: {s}", .{ s.name, reason });
            return .{ .paused = std.fmt.bufPrint(msg_buf, "WEAVE: {s}", .{reason}) catch "WEAVE: paused" };
        }
        if (t.learning()) {
            var changed = false;
            for (keys) |key| {
                if (t.learned.contains(key)) continue;
                const k = gate.allocator.dupe(u8, key) catch continue;
                t.learned.put(gate.allocator, k, {}) catch {
                    gate.allocator.free(k);
                    continue;
                };
                changed = true;
            }
            if (changed) gate.saveLearned(t);
        }
        return .ok;
    }

    /// 本物の VTube Studio → ツール (そのまま返す)
    fn upstreamLoop(self: *Conn) void {
        const a = self.gate.allocator;
        const up = self.upstream orelse return;
        while (!self.closed.load(.acquire)) {
            const frame = ws.readMessage(up, a, MAX_FRAME) catch break;
            defer a.free(frame.payload);
            switch (frame.opcode) {
                .close => break,
                .ping => {
                    self.up_mutex.lock();
                    ws.writeFrame(up, .pong, frame.payload, true) catch {};
                    self.up_mutex.unlock();
                    continue;
                },
                .text, .binary => {},
                else => continue,
            }
            self.sendClient(frame.payload) catch break;
        }
        std.posix.shutdown(self.client.handle, .both) catch {};
    }
};

fn emitSecurity(bus: *event_bus.EventBus, subtopic: []const u8, node_id: u32, name: []const u8, action: []const u8, topic: []const u8) void {
    var tb: [96]u8 = undefined;
    const t = std.fmt.bufPrint(&tb, "core.security.{s}", .{subtopic}) catch return;
    var buf: [1024]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    w.print("{f}", .{std.json.fmt(.{ .node_id = node_id, .name = name, .action = action, .topic = topic }, .{})}) catch return;
    bus.publish(t, w.buffered(), .Transient, 0) catch {};
}

test "VTS の要求の対象: ホットキー・表情・モデル・アイテム" {
    const a = std.testing.allocator;
    var p = try std.json.parseFromSlice(std.json.Value, a, "{\"hotkeyID\":\"Wave\"}", .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("Wave", targetOf("HotkeyTriggerRequest", p.value).?);
    var p2 = try std.json.parseFromSlice(std.json.Value, a, "{\"expressionFile\":\"smile.exp3.json\",\"active\":true}", .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("smile.exp3.json", targetOf("ExpressionActivationRequest", p2.value).?);
    try std.testing.expect(targetOf("MoveModelRequest", p2.value) == null);
    var p3 = try std.json.parseFromSlice(std.json.Value, a, "{\"parameterValues\":[{\"id\":\"FaceAngleX\",\"value\":1},{\"id\":\"MouthOpen\",\"value\":0}]}", .{});
    defer p3.deinit();
    var ids: [4][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), paramIds(p3.value, &ids));
    try std.testing.expectEqualStrings("MouthOpen", ids[1]);
}

test "VTS: 読むだけの要求は常に通し、モデルの切り替えは学習モードでも通さない" {
    try std.testing.expect(isRead("HotkeysInCurrentModelRequest"));
    try std.testing.expect(!isRead("HotkeyTriggerRequest"));
    try std.testing.expect(isAlwaysAsk("ModelLoadRequest"));
    try std.testing.expect(isStream("InjectParameterDataRequest"));
}
