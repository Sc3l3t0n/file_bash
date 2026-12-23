//! Creates output files whose writes always go to the end on Linux and macOS,
//! so a command that truncates or extends its own output file by path leaves no
//! gap in it.
const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

/// Creates `name` in `directory`, or empties it, and opens it for appending.
/// Windows opens it for plain writing: only a handle without the right to write
/// elsewhere appends there, and Git Bash treats such a handle as read-only and
/// loses all output.
pub fn create(io: std.Io, directory: std.Io.Dir, name: []const u8) !std.Io.File {
    const file = try directory.createFile(io, name, .{});
    if (builtin.os.tag == .windows) return file;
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

test "writes follow the end of a file that was changed by path" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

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
}
