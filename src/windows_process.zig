//! Starting and reaping a Windows process where `std.process` falls short.
const std = @import("std");

const windows = std.os.windows;

/// Functions that `std.os.windows` does not declare.
const kernel32 = struct {
    extern "kernel32" fn DuplicateHandle(
        hSourceProcessHandle: windows.HANDLE,
        hSourceHandle: windows.HANDLE,
        hTargetProcessHandle: windows.HANDLE,
        lpTargetHandle: *windows.HANDLE,
        dwDesiredAccess: windows.DWORD,
        bInheritHandle: windows.BOOL,
        dwOptions: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetExitCodeProcess(
        hProcess: windows.HANDLE,
        lpExitCode: *windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetSystemDirectoryW(
        lpBuffer: [*]u16,
        uSize: windows.UINT,
    ) callconv(.winapi) windows.UINT;
};

/// Returns the absolute path of the system directory, usually `C:\Windows\System32`.
pub fn systemDirectory(arena: std.mem.Allocator) ![]const u8 {
    var buffer: [windows.MAX_PATH]u16 = undefined;
    const len = kernel32.GetSystemDirectoryW(&buffer, buffer.len);
    if (len == 0 or len > buffer.len) return windows.unexpectedError(windows.GetLastError());

    return std.unicode.wtf16LeToWtf8Alloc(arena, buffer[0..len]);
}

/// Starts `argv[0]`, an absolute path or a name found on `PATH`. `verbatim`
/// passes the other arguments joined by spaces instead of quoting them.
pub fn spawn(
    io: std.Io,
    arena: std.mem.Allocator,
    options: std.process.SpawnOptions,
    verbatim: bool,
) !std.process.Child {
    if (verbatim) return spawnVerbatim(io, arena, options);
    if (std.fs.path.isAbsolute(options.argv[0])) return std.process.spawn(io, options);

    // std would search the child's working directory first, which may be an
    // untrusted checkout.
    const argv = try arena.dupe([]const u8, options.argv);
    argv[0] = try findOnPath(io, arena, options.environ_map.?, options.argv[0]) orelse return error.FileNotFound;
    var absolute_options = options;
    absolute_options.argv = argv;
    return std.process.spawn(io, absolute_options);
}

/// Extensions of the programs std can start, in the order Windows tries them.
const program_extensions = [_][]const u8{ ".com", ".exe", ".bat", ".cmd" };

/// Returns the absolute path of the first program called `name` in the
/// absolute `PATH` entries; unusable entries are skipped.
fn findOnPath(
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    name: []const u8,
) !?[]const u8 {
    var entries = std.mem.tokenizeScalar(u8, environ.get("PATH") orelse "", std.fs.path.delimiter);
    while (entries.next()) |entry| {
        if (!std.fs.path.isAbsolute(entry)) continue;
        var directory = std.Io.Dir.openDirAbsolute(io, entry, .{}) catch continue;
        defer directory.close(io);

        for (program_extensions) |extension| {
            const filename = try std.mem.concat(arena, u8, &.{ name, extension });
            // Programs from the Microsoft Store are links that only
            // `CreateProcessW` can follow.
            const stat = directory.statFile(io, filename, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .directory) return try std.fs.path.join(arena, &.{ entry, filename });
        }
    }

    return null;
}

/// Runs the absolute path `argv[0]` through `CreateProcessW`, because std
/// escapes `"` as `\"`, which `cmd.exe` does not understand. The output files
/// become inheritable; standard input is always the null device.
fn spawnVerbatim(
    io: std.Io,
    arena: std.mem.Allocator,
    options: std.process.SpawnOptions,
) !std.process.Child {
    const application = try std.unicode.wtf8ToWtf16LeAllocZ(arena, options.argv[0]);
    const arguments = try std.mem.join(arena, " ", options.argv[1..]);
    const command_line = try std.fmt.allocPrint(arena, "\"{s}\" {s}", .{ options.argv[0], arguments });
    const command_line_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena, command_line);
    const cwd = switch (options.cwd) {
        .inherit => null,
        .path => |path| try std.unicode.wtf8ToWtf16LeAllocZ(arena, path),
        .dir => unreachable,
    };
    const environ_block = try options.environ_map.?.createWindowsBlock(arena, .{
        .zig_progress_handle = windows.INVALID_HANDLE_VALUE,
    });

    const stdin = try std.Io.Dir.openFileAbsolute(io, "\\\\.\\NUL", .{});
    defer stdin.close(io);
    const stdout = options.stdout.file;
    const stderr = options.stderr.file;
    for ([_]std.Io.File{ stdin, stdout, stderr }) |file| try makeInheritable(file.handle);

    var startup_info = std.mem.zeroInit(windows.STARTUPINFOW, .{
        .cb = @sizeOf(windows.STARTUPINFOW),
        .dwFlags = windows.STARTF_USESTDHANDLES,
        .hStdInput = stdin.handle,
        .hStdOutput = stdout.handle,
        .hStdError = stderr.handle,
    });
    var process_information: windows.PROCESS.INFORMATION = undefined;
    if (!windows.kernel32.CreateProcessW(
        application,
        command_line_w,
        null,
        null,
        .TRUE,
        .{ .create_suspended = options.start_suspended, .create_unicode_environment = true },
        environ_block.slice.ptr,
        if (cwd) |path| path.ptr else null,
        &startup_info,
        &process_information,
    ).toBool()) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .DIRECTORY => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .FILENAME_EXCED_RANGE => error.NameTooLong,
        else => |err| windows.unexpectedError(err),
    };

    return .{
        .id = process_information.hProcess,
        .thread_handle = process_information.hThread,
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}

fn makeInheritable(handle: windows.HANDLE) !void {
    switch (windows.ntdll.NtSetInformationObject(
        handle,
        .HandleFlag,
        &windows.OBJECT.HANDLE_FLAG{ .INHERIT = true },
        @sizeOf(windows.OBJECT.HANDLE_FLAG),
    )) {
        .SUCCESS => {},
        else => |status| return windows.unexpectedStatus(status),
    }
}

/// Reaps the process and reports exit codes above 255 as 255. std keeps only
/// the low 8 bits, which turns 256 into success.
pub fn wait(io: std.Io, process: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    // std closes its handle when it reaps the process.
    var handle: windows.HANDLE = undefined;
    const current_process = windows.GetCurrentProcess();
    if (!kernel32.DuplicateHandle(
        current_process,
        process.id.?,
        current_process,
        &handle,
        0,
        .FALSE,
        windows.DUPLICATE_SAME_ACCESS,
    ).toBool()) return windows.unexpectedError(windows.GetLastError());
    defer windows.CloseHandle(handle);

    _ = try process.wait(io);

    var code: windows.DWORD = undefined;
    if (!kernel32.GetExitCodeProcess(handle, &code).toBool()) {
        return windows.unexpectedError(windows.GetLastError());
    }
    return .{ .exited = @intCast(@min(code, std.math.maxInt(u8))) };
}
