//! Creates output files whose writes always go to the end, so a command that
//! truncates or extends its own output file by path leaves no gap in it.
const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const windows = std.os.windows;

/// Creates `name` in `directory`, or empties it, and opens it for appending.
pub fn create(io: std.Io, directory: std.Io.Dir, comptime name: []const u8) !std.Io.File {
    const file = try directory.createFile(io, name, .{});
    if (builtin.os.tag == .windows) {
        defer file.close(io);
        return openWindows(directory, name);
    }
    errdefer file.close(io);

    const flags = try fcntl(file, posix.F.GETFL, 0);
    _ = try fcntl(file, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .APPEND = true })));

    return file;
}

fn fcntl(file: std.Io.File, command: i32, argument: usize) !usize {
    const result = posix.system.fcntl(file.handle, command, argument);
    return switch (posix.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| posix.unexpectedErrno(err),
    };
}

/// Windows appends every write through a handle that may append but not write
/// elsewhere, also when a child process inherits the handle.
fn openWindows(directory: std.Io.Dir, comptime name: []const u8) !std.Io.File {
    var name_w = std.unicode.utf8ToUtf16LeStringLiteral(name).*;
    const attributes: windows.OBJECT.ATTRIBUTES = .{
        .RootDirectory = directory.handle,
        .ObjectName = @constCast(&windows.UNICODE_STRING.init(&name_w)),
    };
    var handle: windows.HANDLE = undefined;
    var io_status_block: windows.IO_STATUS_BLOCK = undefined;

    return switch (windows.ntdll.NtCreateFile(
        &handle,
        .{
            .STANDARD = .{ .RIGHTS = .WRITE, .SYNCHRONIZE = true },
            .SPECIFIC = .{ .FILE = .{
                .APPEND_DATA = true,
                .READ_ATTRIBUTES = true,
                .WRITE_ATTRIBUTES = true,
                .WRITE_EA = true,
            } },
        },
        &attributes,
        &io_status_block,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => .{ .handle = handle, .flags = .{ .nonblocking = false } },
        else => |status| windows.unexpectedStatus(status),
    };
}

test "writes follow the end of a file that was changed by path" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "previous run\n" });

    const file = try create(io, tmp.dir, "stdout");
    defer file.close(io);
    try file.writeStreamingAll(io, "first\n");
    var bytes: [32]u8 = undefined;
    try t.expectEqualStrings("first\n", try tmp.dir.readFile(io, "stdout", &bytes));

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "2\n" });
    try file.writeStreamingAll(io, "third\n");
    try t.expectEqualStrings("2\nthird\n", try tmp.dir.readFile(io, "stdout", &bytes));
    try t.expectEqual(8, try file.length(io));
}
