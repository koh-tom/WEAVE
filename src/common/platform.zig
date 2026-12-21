//! OS ごとの違いをここに集める (Windows 版, #108)。
//!
//! - 止める合図: Linux は SIGINT / SIGTERM。Windows はコンソールの Ctrl+C (SetConsoleCtrlHandler) と、
//!   親 (パネル・supervisor) が標準入力のパイプを閉じること (WEAVE_STOP_ON_STDIN=1 のときだけ)。
//!   Windows には「別のプロセスに Ctrl+C を送る」ふつうの方法が無いので、親がパイプを閉じて伝える。
//!   パイプを持っているのは親だけなので、ほかのプロセスからは止められない
//! - 追記で開く: Linux は O_APPEND (並行して書いても行が混ざらない)。Windows は末尾に移ってから書く
//! - 子プロセスをまとめて片付ける: Windows はジョブ (Job Object) に入れて、親が消えたら子も消えるようにする
const std = @import("std");
const builtin = @import("builtin");

pub const is_windows = builtin.os.tag == .windows;
pub const is_linux = builtin.os.tag == .linux;

/// Core の実行ファイル名の元。Windows はファイル名の大文字・小文字を区別しないので、"WEAVE.exe" と
/// コマンドの "weave.exe" が同じファイルになってしまう。Windows では weave-core にする
pub const core_base = if (is_windows) "weave-core" else "WEAVE";

/// 実行ファイル名 (Windows は .exe が付く)。"WEAVE" は Core (Windows では weave-core.exe)
pub fn exeName(comptime base: []const u8) []const u8 {
    const b = if (comptime std.mem.eql(u8, base, "WEAVE")) core_base else base;
    return if (is_windows) b ++ ".exe" else b;
}

extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) BOOL;

/// 起動したらすぐ呼ぶ。Windows のコンソールは既定で UTF-8 ではなく、日本語の表示が化けるので UTF-8 にする
pub fn initConsole() void {
    if (is_windows) _ = SetConsoleOutputCP(65001);
}

/// 実行ファイルのあるフォルダ。Windows は GetModuleFileNameW で取る
/// (std.fs.selfExeDirPath は GetFinalPathNameByHandle を使い、環境によっては失敗する)
pub fn selfExeDir(buf: []u8) ![]const u8 {
    if (!is_windows) return std.fs.selfExeDirPath(buf);
    var wbuf: [std.os.windows.PATH_MAX_WIDE:0]u16 = undefined;
    const n = GetModuleFileNameW(null, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return error.FileNotFound;
    const len = std.unicode.wtf16LeToWtf8(buf, wbuf[0..n]);
    return std.fs.path.dirname(buf[0..len]) orelse error.FileNotFound;
}
pub fn selfExeDirAlloc(a: std.mem.Allocator) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return a.dupe(u8, try selfExeDir(&buf));
}
extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, name: [*]u16, size: u32) callconv(.winapi) u32;

/// 追記で開く (無ければ作る)
pub fn openAppend(path: []const u8) !std.fs.File {
    if (is_windows) {
        const f = try std.fs.cwd().createFile(path, .{ .truncate = false });
        errdefer f.close();
        try f.seekFromEnd(0);
        return f;
    }
    const fd = try std.posix.open(path, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, 0o644);
    return .{ .handle = fd };
}

// ------------------------------------------------------------------
// ソケットから読む。Windows の std.net.Stream.read は ReadFile を使い、Zig が作るソケット
// (WSA_FLAG_OVERLAPPED) では「パラメーターが間違っています」(87) で必ず失敗するので、recv で読む
// ------------------------------------------------------------------

pub fn sockRead(stream: std.net.Stream, buf: []u8) !usize {
    if (!is_windows) return stream.read(buf);
    const ws2 = std.os.windows.ws2_32;
    const len: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
    const rc = ws2.recv(stream.handle, buf.ptr, len, 0);
    if (rc != ws2.SOCKET_ERROR) return @intCast(rc);
    return switch (ws2.WSAGetLastError()) {
        .WSAECONNRESET, .WSAECONNABORTED, .WSAENETRESET => error.ConnectionResetByPeer,
        .WSAETIMEDOUT, .WSAEWOULDBLOCK => error.WouldBlock, // 受信の待ち時間切れ (Linux の EAGAIN と同じ扱い)
        .WSAENOTCONN, .WSAESHUTDOWN => error.SocketNotConnected,
        else => error.Unexpected,
    };
}

// ------------------------------------------------------------------
// ソケットの待ち時間 (Linux は timeval、Windows はミリ秒の DWORD。0 = 待ち時間なし)
// ------------------------------------------------------------------

pub fn setRecvTimeout(handle: std.posix.socket_t, ms: u32) void {
    setTimeout(handle, std.posix.SO.RCVTIMEO, ms);
}

pub fn setSendTimeout(handle: std.posix.socket_t, ms: u32) void {
    setTimeout(handle, std.posix.SO.SNDTIMEO, ms);
}

fn setTimeout(handle: std.posix.socket_t, opt: u32, ms: u32) void {
    if (is_windows) {
        const v: u32 = ms;
        std.posix.setsockopt(handle, std.posix.SOL.SOCKET, opt, std.mem.asBytes(&v)) catch {};
    } else {
        const tv = std.posix.timeval{ .sec = @intCast(ms / 1000), .usec = @intCast((ms % 1000) * 1000) };
        std.posix.setsockopt(handle, std.posix.SOL.SOCKET, opt, std.mem.asBytes(&tv)) catch {};
    }
}

// ------------------------------------------------------------------
// 止める合図
// ------------------------------------------------------------------

var stop_fn: ?*const fn () void = null;

fn posixHandler(_: i32) callconv(.c) void {
    if (stop_fn) |f| f();
}

const BOOL = std.os.windows.BOOL;
const DWORD = std.os.windows.DWORD;
const HANDLE = std.os.windows.HANDLE;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (DWORD) callconv(.winapi) BOOL, add: BOOL) callconv(.winapi) BOOL;

fn winCtrlHandler(ctrl: DWORD) callconv(.winapi) BOOL {
    // 0 = Ctrl+C, 1 = Ctrl+Break, 2 = コンソールを閉じた
    if (ctrl <= 2) {
        if (stop_fn) |f| f();
        return 1;
    }
    return 0;
}

/// Ctrl+C などで f を呼ぶ。f はシグナルハンドラ (Linux) / 別スレッド (Windows) から呼ばれるので、フラグを立てるだけにする
pub fn onStopRequest(f: *const fn () void) void {
    stop_fn = f;
    if (is_windows) {
        _ = SetConsoleCtrlHandler(winCtrlHandler, 1);
    } else {
        const act = std.posix.Sigaction{ .handler = .{ .handler = posixHandler }, .mask = std.mem.zeroes(std.posix.sigset_t), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
        std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    }
}

/// WEAVE_STOP_ON_STDIN=1 のとき、標準入力が閉じられたら f を呼ぶ (親が「止まって」と伝える方法)
pub fn watchStdinForStop(f: *const fn () void) void {
    const v = std.process.getEnvVarOwned(std.heap.page_allocator, "WEAVE_STOP_ON_STDIN") catch return;
    defer std.heap.page_allocator.free(v);
    if (!std.mem.eql(u8, v, "1")) return;
    const t = std.Thread.spawn(.{}, stdinLoop, .{f}) catch return;
    t.detach();
}

fn stdinLoop(f: *const fn () void) void {
    var buf: [256]u8 = undefined;
    const in = std.fs.File.stdin();
    while (true) {
        const n = in.read(&buf) catch break;
        if (n == 0) break;
    }
    f();
}

// ------------------------------------------------------------------
// 子プロセスをまとめて片付ける (Windows のジョブ)
// ------------------------------------------------------------------

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: DWORD = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: DWORD = 0,
        Affinity: usize = 0,
        PriorityClass: DWORD = 0,
        SchedulingClass: DWORD = 0,
    } = .{},
    IoInfo: [6]u64 = [_]u64{0} ** 6,
    ProcessMemoryLimit: usize = 0,
    JobMemoryLimit: usize = 0,
    PeakProcessMemoryUsed: usize = 0,
    PeakJobMemoryUsed: usize = 0,
};
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x2000;
const JobObjectExtendedLimitInformation: c_int = 9;
extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, len: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;

var kill_job: ?HANDLE = null;

/// この子 (と、その子が作る孫) を、自分が終わったら必ず終わらせる。Windows だけ (Linux は何もしない)
pub fn tieToParent(child: *const std.process.Child) void {
    if (!is_windows) return;
    if (kill_job == null) {
        const job = CreateJobObjectW(null, null) orelse return;
        var info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION{};
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) return;
        kill_job = job;
    }
    _ = AssignProcessToJobObject(kill_job.?, child.id);
}

test "exeName" {
    try std.testing.expectEqualStrings(if (is_windows) "weave-core.exe" else "WEAVE", exeName("WEAVE"));
    try std.testing.expectEqualStrings(if (is_windows) "weave.exe" else "weave", exeName("weave"));
}

test "openAppend appends" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &path_buf);
    const p = try std.fs.path.join(std.testing.allocator, &.{ dir, "a.log" });
    defer std.testing.allocator.free(p);
    for (0..2) |_| {
        const f = try openAppend(p);
        defer f.close();
        try f.writeAll("x\n");
    }
    const got = try std.fs.cwd().readFileAlloc(std.testing.allocator, p, 100);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("x\nx\n", got);
}
