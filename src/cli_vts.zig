//! weave vts — VTube Studio を操作するツールを WEAVE を通して使う (#82)。
//!
//!   weave vts add <name> --plugin "<プラグイン名>" [--allow HotkeyTriggerRequest:Wave,...] [--yes]
//!   weave vts list
//!   weave vts lock <name> [--yes]     学習モードで使った操作だけを許す宣言にする
//!   weave vts remove <name>
//!
//! 宣言は .weave/vts/<name>.json。プラグイン名は、ツールが VTube Studio の「プラグインを許可しますか」に出す名前
const std = @import("std");
const gate = @import("builtin/vts_gate.zig");
const obs_gate = @import("builtin/obs_gate.zig");

const DIR = ".weave/vts";

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 48) return false;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-')) return false;
    return true;
}

fn usage() noreturn {
    std.debug.print(
        \\usage:
        \\  weave vts add <name> --plugin "<プラグイン名>" [--allow HotkeyTriggerRequest:Wave,...] [--yes]
        \\                                   VTube Studio を操作するツールを WEAVE の下に置く (--allow なしなら学習モード)
        \\  weave vts list                   一覧
        \\  weave vts lock <name> [--yes]    学習モードで使った操作だけを許す宣言にする
        \\  weave vts remove <name>          やめる
        \\
    , .{});
    std.process.exit(2);
}

const SpecFile = struct {
    arena: std.heap.ArenaAllocator,
    spec: gate.Spec,
    path: []const u8,

    fn load(allocator: std.mem.Allocator, name: []const u8) !SpecFile {
        if (!validName(name)) return error.BadName;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ DIR, name });
        const bytes = try std.fs.cwd().readFileAlloc(a, path, 1 << 20);
        const spec = try std.json.parseFromSliceLeaky(gate.Spec, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return .{ .arena = arena, .spec = spec, .path = path };
    }

    fn save(self: *SpecFile) !void {
        const out = try std.fmt.allocPrint(self.arena.allocator(), "{f}\n", .{std.json.fmt(self.spec, .{ .whitespace = .indent_2 })});
        try std.fs.cwd().makePath(DIR);
        try std.fs.cwd().writeFile(.{ .sub_path = self.path, .data = out });
    }
};

fn ask(out: *std.Io.Writer, question: []const u8) !bool {
    try out.print("{s} [y/N] ", .{question});
    try out.flush();
    var in_buf: [256]u8 = undefined;
    var in_r = std.fs.File.stdin().reader(&in_buf);
    const line = in_r.interface.takeDelimiterExclusive('\n') catch "";
    const ans = std.mem.trim(u8, line, " \t\r");
    return std.mem.eql(u8, ans, "y") or std.mem.eql(u8, ans, "Y") or std.mem.eql(u8, ans, "yes");
}

/// 操作 1 つを配信者の言葉にする
fn describe(key: []const u8) []const u8 {
    const mt = if (std.mem.indexOfScalar(u8, key, ':')) |c| key[0..c] else key;
    const eq = std.mem.eql;
    if (eq(u8, mt, "HotkeyTriggerRequest")) return "ホットキーを押す (動き・表情・小物の切り替えなど)";
    if (eq(u8, mt, "ExpressionActivationRequest")) return "表情を付ける / 外す";
    if (eq(u8, mt, "InjectParameterDataRequest")) return "顔や体の動きを送る";
    if (eq(u8, mt, "MoveModelRequest")) return "アバターの位置・大きさ・向きを変える";
    if (eq(u8, mt, "ItemLoadRequest")) return "アイテム (画像など) を出す";
    if (eq(u8, mt, "ItemUnloadRequest")) return "アイテムを消す";
    if (eq(u8, mt, "ColorTintRequest")) return "アバターの色を変える";
    if (eq(u8, mt, "ModelLoadRequest")) return "モデルを切り替える (強い権限)";
    return mt;
}

fn printAllow(out: *std.Io.Writer, allow: []const []const u8) !void {
    for (allow) |k| {
        if (std.mem.indexOfScalar(u8, k, ':')) |c|
            try out.print("    - {s} … 対象「{s}」だけ\n", .{ describe(k), k[c + 1 ..] })
        else
            try out.print("    - {s}  (どの対象でも)\n", .{describe(k)});
    }
}

pub fn cmdVts(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const sub = if (args.len >= 1) args[0] else "list";
    const rest = if (args.len >= 1) args[1..] else args;
    if (std.mem.eql(u8, sub, "add")) return add(allocator, rest);
    if (std.mem.eql(u8, sub, "list")) return list(allocator);
    if (std.mem.eql(u8, sub, "lock")) return lock(allocator, rest);
    if (std.mem.eql(u8, sub, "remove")) return remove(rest);
    usage();
}

fn add(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var name: ?[]const u8 = null;
    var plugin: ?[]const u8 = null;
    var allow_csv: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--plugin") and i + 1 < args.len) {
            i += 1;
            plugin = args[i];
        } else if (std.mem.eql(u8, a, "--allow") and i + 1 < args.len) {
            i += 1;
            allow_csv = args[i];
        } else if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "-y")) {
            // 確かめることが無いので、受け取るだけ
        } else if (name == null) name = a else usage();
    }
    const n = name orelse usage();
    const pn = plugin orelse {
        std.debug.print("weave vts add: --plugin \"<プラグイン名>\" が要ります (ツールが VTube Studio の「プラグインを許可しますか」に出す名前)\n", .{});
        std.process.exit(2);
    };
    if (!validName(n)) {
        std.debug.print("weave vts add: 名前は英数字と - _ だけで、48 文字までにしてください\n", .{});
        std.process.exit(2);
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ DIR, n });
    if (std.fs.cwd().access(path, .{})) |_| {
        std.debug.print("'{s}' はもう登録しています ({s})\n", .{ n, path });
        std.process.exit(1);
    } else |_| {}
    var allow = std.ArrayListUnmanaged([]const u8){};
    if (allow_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |x| {
            const t = std.mem.trim(u8, x, " ");
            if (t.len > 0) try allow.append(a, t);
        }
    }
    var sf = SpecFile{ .arena = arena, .spec = .{ .name = n, .plugin_name = pn, .mode = if (allow.items.len > 0) "enforce" else "learn", .allow = @constCast(allow.items) }, .path = path };
    try sf.save();
    var buf: [2048]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    const out = &w.interface;
    try out.print(
        \\{s} を WEAVE の下に置きました ({s})
        \\
        \\  {s} の「VTube Studio の接続先」のポートを 8001 から {d} (WEAVE) に変えてください。
        \\  VTube Studio の「プラグインを許可しますか」は、今まで通り VTube Studio に出ます。
        \\
    , .{ n, path, pn, gate.DEFAULT_PORT });
    if (allow.items.len == 0) try out.print("  最初は学習モードです。いつもどおり使ってから weave vts lock {s} で、使った操作だけを許します。\n", .{n});
    try out.print("  WEAVE を起動し直すと有効になります (weave up)。\n", .{});
    try out.flush();
}

fn list(allocator: std.mem.Allocator) !void {
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    const out = &w.interface;
    var dir = std.fs.cwd().openDir(DIR, .{ .iterate = true }) catch {
        try out.print("VTube Studio のツールはありません (weave vts add <name> --plugin \"<プラグイン名>\")\n", .{});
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
        try out.print("  {s:<20} 「{s}」  {s}  許す操作 {d} 個\n", .{ sf.spec.name, sf.spec.plugin_name, if (learn) "学習モード      " else "宣言どおりに通す", if (learn) sf.spec.learned.len else sf.spec.allow.len });
    }
    if (count == 0) try out.print("VTube Studio のツールはありません\n", .{});
    try out.flush();
}

fn lock(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) usage();
    const yes = args.len >= 2 and (std.mem.eql(u8, args[1], "--yes") or std.mem.eql(u8, args[1], "-y"));
    var sf = SpecFile.load(allocator, args[0]) catch {
        std.debug.print("weave vts: '{s}' は登録していません (weave vts list)\n", .{args[0]});
        std.process.exit(1);
    };
    defer sf.arena.deinit();
    const a = sf.arena.allocator();
    var merged = std.ArrayListUnmanaged([]const u8){};
    for (sf.spec.allow) |x| try merged.append(a, x);
    for (sf.spec.learned) |x| if (!obs_gate.matches(merged.items, x)) try merged.append(a, x);
    var buf: [4096]u8 = undefined;
    var w = std.fs.File.stdout().writer(&buf);
    const out = &w.interface;
    if (merged.items.len == 0) {
        try out.print("まだ操作の記録がありません。WEAVE を起動して、{s} を普段どおりに使ってみてください\n", .{sf.spec.name});
        return out.flush();
    }
    try out.print("\n{s} に、これからは次の操作だけを許します:\n", .{sf.spec.name});
    try printAllow(out, merged.items);
    try out.print("  それ以外 (モデルの切り替えなど) は VTube Studio に届きません。\n\n", .{});
    if (!yes and !try ask(out, "この宣言にしますか?")) {
        try out.print("やめました\n", .{});
        return out.flush();
    }
    sf.spec.allow = merged.items;
    sf.spec.mode = "enforce";
    try sf.save();
    try out.print("宣言にしました → {s}\n  WEAVE を起動し直すと有効になります\n", .{sf.path});
    try out.flush();
}

fn remove(args: []const []const u8) !void {
    if (args.len < 1 or !validName(args[0])) usage();
    var pb: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}/{s}.json", .{ DIR, args[0] });
    std.fs.cwd().deleteFile(path) catch {
        std.debug.print("weave vts: '{s}' は登録していません\n", .{args[0]});
        std.process.exit(1);
    };
    std.debug.print("'{s}' をやめました。ツールの接続先を VTube Studio (8001) に戻してください\n", .{args[0]});
}
