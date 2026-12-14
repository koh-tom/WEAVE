//! プラグインの承認まわりで、CLI (weave add / list) とパネル (weave gui) が共有するもの。
//! 承認の中身 (読む → digest → 前回と比べる → 影響範囲・署名 → 記録) はここに置き、表示だけを呼び出し側に任せる。

const std = @import("std");
const approval = @import("security/approval.zig");
const signing = @import("security/signing.zig");
const blast = @import("audit/blast.zig");

pub fn sinkLabel(node: []const u8) []const u8 {
    if (std.mem.eql(u8, node, "ObsEgress")) return "OBS (配信画面)";
    if (std.mem.eql(u8, node, "TwitchAdapter")) return "Twitch (チャット)";
    if (std.mem.eql(u8, node, "VtsEgress")) return "VTube Studio (アバター)";
    return node;
}

pub fn declared(p: approval.Permissions, t: []const u8) bool {
    inline for (.{ "publish", "subscribe", "data_access" }) |f| {
        for (@field(p, f)) |x| if (std.mem.eql(u8, x, t)) return true;
    }
    return false;
}

pub fn signatureStatus(allocator: std.mem.Allocator, wasm_path: []const u8, wasm: []const u8, manifest: []const u8, trust_keys: []const u8) []const u8 {
    const sig_path = std.fmt.allocPrint(allocator, "{s}.sig", .{wasm_path}) catch return "確認できません";
    const sig_hex = std.fs.cwd().readFileAlloc(allocator, sig_path, 4096) catch return "なし (作者を確かめられません)";
    const sig = signing.fromHex(64, std.mem.trim(u8, sig_hex, " \t\r\n")) orelse return "形式が不正です";
    var store = signing.TrustStore.loadFile(allocator, trust_keys) catch return "あり (信頼する鍵が未設定のため作者は未確認)";
    if (store.verifyAny(sig, wasm, manifest)) return "信頼している作者の署名 (wasm と manifest は改ざんされていない)";
    return "検証できません (改ざん、または信頼していない作者)";
}

/// 承認の画面に出す 1 つの権限
pub const Perm = struct {
    /// subscribe / publish / data_access
    kind: []const u8,
    /// 受け取る / 出す / 触れるデータ
    group: []const u8,
    topic: []const u8,
    /// 人の言葉での説明
    text: []const u8,
    /// normal / sensitive / strong
    weight: []const u8,
    /// 更新で新しく求められた (★)
    new: bool,
    /// 外している (前回外したもの)
    denied: bool,
};

pub const Info = struct {
    name: []const u8,
    version: []const u8,
    path: []const u8,
    /// not_approved / updated / permissions_increased / approved
    verdict: []const u8,
    /// 画面を見た後でファイルが差し替わっていないかを、承認のときに確かめるための値
    digest: []const u8,
    perms: []const Perm,
    /// 乗っ取られたとき届く外部の出口 (人の言葉)
    sinks: []const []const u8,
    signature: []const u8,
};

pub const Error = error{ NotWasm, CannotRead, NoManifest, InvalidManifest, Changed, NotDeclared };

pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.NotWasm => ".wasm のファイルを選んでください (権限の宣言は隣の .json です)",
        error.CannotRead => "ファイルが読めません",
        error.NoManifest => "隣に権限の宣言 (.json) がありません",
        error.InvalidManifest => "権限の宣言 (.json) が読めません",
        error.Changed => "画面を開いた後でプラグインのファイルが変わりました。もう一度開いて確かめてください",
        error.NotDeclared => "宣言にない権限は外せません",
        else => "承認できませんでした",
    };
}

const Loaded = struct { wasm: []const u8, manifest: []const u8, manifest_path: []const u8, m: approval.ManifestView, digest: []const u8 };

fn load(a: std.mem.Allocator, wasm_path: []const u8) !Loaded {
    if (!std.mem.endsWith(u8, wasm_path, ".wasm")) return error.NotWasm;
    const mp = try std.fmt.allocPrint(a, "{s}.json", .{wasm_path[0 .. wasm_path.len - 5]});
    const wasm = std.fs.cwd().readFileAlloc(a, wasm_path, 16 * 1024 * 1024) catch return error.CannotRead;
    const manifest = std.fs.cwd().readFileAlloc(a, mp, 1024 * 1024) catch return error.NoManifest;
    const m = approval.parseManifest(a, manifest) catch return error.InvalidManifest;
    return .{ .wasm = wasm, .manifest = manifest, .manifest_path = mp, .m = m, .digest = try approval.digestHex(a, wasm, manifest) };
}

/// 承認の画面に出す内容。前に外した権限は、宣言に残っている限り外したままで出す
pub fn inspect(a: std.mem.Allocator, wasm_path: []const u8, store: *const approval.Store, trust_keys: []const u8) !Info {
    const l = try load(a, wasm_path);
    const verdict = try approval.check(a, store, l.m, l.digest);
    const added: ?approval.Added = if (verdict == .permissions_increased) verdict.permissions_increased else null;
    const prev_denied: approval.Permissions = if (store.find(l.m.name)) |p| p.denied else .{};

    var perms = std.ArrayListUnmanaged(Perm){};
    const groups = .{
        .{ "subscribe", "受け取る", approval.describeSubscribe },
        .{ "publish", "出す", approval.describePublish },
        .{ "data_access", "触れるデータ", approval.describeDataAccess },
    };
    inline for (groups) |g| {
        for (@field(l.m.permissions, g[0])) |t| {
            const d = g[2](t);
            var is_new = false;
            if (added) |ad| for (@field(ad, g[0])) |x| {
                if (std.mem.eql(u8, x, t)) is_new = true;
            };
            var is_denied = false;
            for (@field(prev_denied, g[0])) |x| if (std.mem.eql(u8, x, t)) {
                is_denied = true;
            };
            try perms.append(a, .{ .kind = g[0], .group = g[1], .topic = t, .text = d.text, .weight = @tagName(d.weight), .new = is_new, .denied = is_denied });
        }
    }

    var nodes = std.ArrayListUnmanaged(blast.Node){};
    try nodes.appendSlice(a, try blast.builtinNodes(a));
    try nodes.append(a, try blast.loadManifestNode(a, l.manifest_path));
    const report = try blast.computeBlast(a, nodes.items, l.m.name);
    var sinks = std.ArrayListUnmanaged([]const u8){};
    for (report.reachable_sinks) |r| try sinks.append(a, sinkLabel(r.node_name));

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.fs.cwd().realpath(wasm_path, &real_buf) catch wasm_path;
    return .{
        .name = l.m.name,
        .version = l.m.version,
        .path = try a.dupe(u8, real),
        .verdict = @tagName(verdict),
        .digest = l.digest,
        .perms = try perms.toOwnedSlice(a),
        .sinks = try sinks.toOwnedSlice(a),
        .signature = signatureStatus(a, wasm_path, l.wasm, l.manifest, trust_keys),
    };
}

/// 承認して記録する。deny は「外す権限」の全体 (前回の分も含めて、画面で選ばれた最終の状態)。
/// expect_digest を渡すと、画面を見た後でファイルが変わっていたら承認しない
pub fn approve(a: std.mem.Allocator, store_path: []const u8, wasm_path: []const u8, deny: []const []const u8, expect_digest: ?[]const u8) !approval.Entry {
    const l = try load(a, wasm_path);
    if (expect_digest) |d| if (!std.mem.eql(u8, d, l.digest)) return error.Changed;
    for (deny) |d| if (!declared(l.m.permissions, d)) return error.NotDeclared;
    var store = try approval.Store.load(a, store_path);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.fs.cwd().realpath(wasm_path, &real_buf) catch wasm_path;
    const e = approval.Entry{
        .name = l.m.name,
        .version = l.m.version,
        .path = try a.dupe(u8, real),
        .digest = l.digest,
        .permissions = l.m.permissions,
        .denied = try approval.resolveDenied(a, l.m.permissions, deny),
        .approved_at = std.time.timestamp(),
    };
    try store.upsert(a, e);
    if (std.fs.path.dirname(store_path)) |dir| std.fs.cwd().makePath(dir) catch {};
    try store.save(a, store_path);
    return e;
}

/// 承認したプラグインの今のファイルが、承認のときのままか。
/// ok / updated (権限は増えていない) / permissions_increased / missing_file / no_path / bad_manifest
pub fn fileState(a: std.mem.Allocator, store: *const approval.Store, e: approval.Entry) []const u8 {
    if (e.path.len == 0) return "no_path";
    std.fs.cwd().access(e.path, .{}) catch return "missing_file";
    if (!std.mem.endsWith(u8, e.path, ".wasm")) return "ok";
    const l = load(a, e.path) catch |err| return if (err == error.CannotRead) "missing_file" else "bad_manifest";
    const v = approval.check(a, store, l.m, l.digest) catch return "bad_manifest";
    return switch (v) {
        .approved, .not_approved => "ok",
        .updated => "updated",
        .permissions_increased => "permissions_increased",
    };
}

test "inspect + approve:denied permissions are kept, a changed file is refused" {
    const a0 = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a0);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "p.wasm", .data = "\x00asm\x01\x00\x00\x00" });
    try tmp.dir.writeFile(.{ .sub_path = "p.json", .data = 
        \\{"name":"p","version":"1.0.0","permissions":{"subscribe":["ext.twitch.chat.message"],"publish":["core.obs.request.SetCurrentProgramScene","core.obs.request.StopStream"]}}
    });
    const dir = try tmp.dir.realpathAlloc(a, ".");
    const wp = try std.fs.path.join(a, &.{ dir, "p.wasm" });
    const sp = try std.fs.path.join(a, &.{ dir, "approved.json" });

    var store = approval.Store{};
    const info = try inspect(a, wp, &store, "/nonexistent");
    try std.testing.expectEqualStrings("not_approved", info.verdict);
    try std.testing.expectEqual(@as(usize, 3), info.perms.len);

    try std.testing.expectError(error.NotDeclared, approve(a, sp, wp, &.{"core.obs.request.DeleteEverything"}, info.digest));
    try std.testing.expectError(error.Changed, approve(a, sp, wp, &.{}, "0000"));
    _ = try approve(a, sp, wp, &.{"core.obs.request.StopStream"}, info.digest);

    store = try approval.Store.load(a, sp);
    const again = try inspect(a, wp, &store, "/nonexistent");
    try std.testing.expectEqualStrings("approved", again.verdict);
    for (again.perms) |p| try std.testing.expectEqual(std.mem.eql(u8, p.topic, "core.obs.request.StopStream"), p.denied);
}
