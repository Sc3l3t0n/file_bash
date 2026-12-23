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

    // The new file has no other status flag that this call could clear.
    const append: u32 = @bitCast(posix.O{ .APPEND = true });
    return switch (posix.errno(posix.system.fcntl(file.handle, posix.F.SETFL, @as(usize, append)))) {
        .SUCCESS => file,
        else => |err| posix.unexpectedErrno(err),
    };
}
