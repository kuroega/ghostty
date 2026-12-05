//! Process-tree helpers for Windows.
//!
//! ConPTY has no foreground process group (no `tcgetpgrp`), so the
//! "foreground" program of a terminal is approximated as the newest leaf
//! below the shell: from the shell, repeatedly step to its most recently
//! created child. `pwsh -> nvim` gives nvim; an idle shell gives itself.
const std = @import("std");
const builtin = @import("builtin");
const windows = @import("windows.zig");

const DWORD = windows.DWORD;
const BOOL = windows.BOOL;
const HANDLE = windows.HANDLE;

const TH32CS_SNAPPROCESS: DWORD = 0x00000002;
const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));

const PROCESSENTRY32W = extern struct {
    dwSize: DWORD,
    cntUsage: DWORD,
    th32ProcessID: DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: DWORD,
    cntThreads: DWORD,
    th32ParentProcessID: DWORD,
    pcPriClassBase: i32,
    dwFlags: DWORD,
    szExeFile: [260]u16,
};

const FILETIME = extern struct {
    dwLowDateTime: DWORD,
    dwHighDateTime: DWORD,
};

const k32 = struct {
    extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: DWORD, th32ProcessID: DWORD) callconv(.winapi) HANDLE;
    extern "kernel32" fn Process32FirstW(hSnapshot: HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) BOOL;
    extern "kernel32" fn Process32NextW(hSnapshot: HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) BOOL;
    extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn GetProcessTimes(hProcess: HANDLE, creation: *FILETIME, exit: *FILETIME, kernel: *FILETIME, user: *FILETIME) callconv(.winapi) BOOL;
    extern "kernel32" fn GetProcessId(Process: HANDLE) callconv(.winapi) DWORD;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
};

/// The process id behind a process handle, or null.
pub fn processId(handle: HANDLE) ?u64 {
    const pid = k32.GetProcessId(handle);
    return if (pid == 0) null else pid;
}

const Entry = struct {
    pid: DWORD,
    parent: DWORD,
    /// Creation time in 100ns ticks, 0 if it couldn't be read.
    created: u64,
};

/// The newest leaf process below `root` (or `root` itself when it has no
/// children). Console hosts that ConPTY starts are skipped.
pub fn foregroundDescendant(root: u64) u64 {
    if (comptime builtin.os.tag != .windows) return root;

    var buf: [1024]Entry = undefined;
    const entries = snapshot(&buf);

    var cur: DWORD = @intCast(root);
    var cur_created = creationTime(cur);
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        var best: ?Entry = null;
        for (entries) |e| {
            if (e.parent != cur or e.pid == cur) continue;
            // A child created before its "parent" is a stale parent id
            // that Windows reused; skip it.
            if (cur_created != 0 and e.created != 0 and e.created < cur_created) continue;
            if (best == null or e.created > best.?.created) best = e;
        }
        const next = best orelse break;
        cur = next.pid;
        cur_created = next.created;
    }
    return cur;
}

fn snapshot(buf: []Entry) []Entry {
    const snap = k32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return buf[0..0];
    defer _ = k32.CloseHandle(snap);

    var pe: PROCESSENTRY32W = undefined;
    pe.dwSize = @sizeOf(PROCESSENTRY32W);
    var n: usize = 0;
    var ok = k32.Process32FirstW(snap, &pe);
    while (ok.toBool() and n < buf.len) : (ok = k32.Process32NextW(snap, &pe)) {
        if (isConsoleHost(&pe.szExeFile)) continue;
        buf[n] = .{
            .pid = pe.th32ProcessID,
            .parent = pe.th32ParentProcessID,
            .created = 0,
        };
        n += 1;
    }

    // Only children of something are ever compared by time, but reading
    // every process's time is cheap enough at terminal-tab frequency and
    // keeps this simple.
    for (buf[0..n]) |*e| e.created = creationTime(e.pid);
    return buf[0..n];
}

fn creationTime(pid: DWORD) u64 {
    const h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, .FALSE, pid) orelse return 0;
    defer _ = k32.CloseHandle(h);
    var created: FILETIME = undefined;
    var exited: FILETIME = undefined;
    var kernel: FILETIME = undefined;
    var user: FILETIME = undefined;
    if (!k32.GetProcessTimes(h, &created, &exited, &kernel, &user).toBool()) return 0;
    return (@as(u64, created.dwHighDateTime) << 32) | created.dwLowDateTime;
}

fn isConsoleHost(exe: *const [260]u16) bool {
    const len = std.mem.indexOfScalar(u16, exe, 0) orelse exe.len;
    const name = exe[0..len];
    inline for (.{ "conhost.exe", "OpenConsole.exe" }) |host| {
        if (eqlIgnoreCaseAscii(name, host)) return true;
    }
    return false;
}

fn eqlIgnoreCaseAscii(wide: []const u16, ascii: []const u8) bool {
    if (wide.len != ascii.len) return false;
    for (wide, ascii) |w, a| {
        if (w > 0x7f) return false;
        if (std.ascii.toLower(@intCast(w)) != std.ascii.toLower(a)) return false;
    }
    return true;
}
