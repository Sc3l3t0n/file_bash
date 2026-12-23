const std = @import("std");
const builtin = @import("builtin");

pub const Shell = enum {
    sh,
    bash,
    zsh,
    fish,
    nu,
    cmd,
    powershell,
    pwsh,
};

/// The shell process that runs a command source.
pub const Command = struct {
    argv: Argv,
    /// Join the arguments unquoted; `cmd.exe` does not follow the quoting rules
    /// other Windows programs share.
    verbatim: bool = false,
};

const environment_name = "FILE_BASH_SHELL";
const default_shell: Shell = if (builtin.os.tag == .windows) .cmd else .sh;

const Argv = union(enum) {
    three: [3][]const u8,
    four: [4][]const u8,
    five: [5][]const u8,

    pub fn slice(self: *const Argv) []const []const u8 {
        return switch (self.*) {
            inline else => |*argv| argv,
        };
    }
};

pub const Error = error{
    UnknownShell,
    UnsupportedShell,
    /// `cmd.exe` would silently drop every line but the first.
    MultiLineCmdCommand,
    /// `cmd.exe` would silently run in the Windows directory instead.
    UncCmdDirectory,
} || std.mem.Allocator.Error || std.process.CurrentPathAllocError;

/// Prepares the configured shell to run `source` in `cwd`, or in fb's own
/// working directory when null. Windows shells that ship with the system use
/// absolute paths, so a program of the same name is never run instead.
pub fn command(
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    source: []const u8,
    cwd: ?[]const u8,
) Error!Command {
    const configured = environ.get(environment_name) orelse "";
    const selected: Shell = if (configured.len == 0)
        default_shell
    else
        std.meta.stringToEnum(Shell, configured) orelse return error.UnknownShell;

    return switch (selected) {
        inline .sh, .bash, .zsh, .fish, .nu => |shell| .{ .argv = .{ .three = .{ @tagName(shell), "-c", source } } },
        .cmd => if (builtin.os.tag == .windows) {
            const lines = std.mem.trimEnd(u8, source, "\r\n");
            if (std.mem.findScalar(u8, lines, '\n') != null) return error.MultiLineCmdCommand;
            if (try isUnc(io, arena, cwd)) return error.UncCmdDirectory;

            const quoted = try std.fmt.allocPrint(arena, "\"{s}\"", .{source});
            return .{
                .argv = .{ .five = .{ try systemPath(arena, "cmd.exe"), "/d", "/s", "/c", quoted } },
                .verbatim = true,
            };
        } else error.UnsupportedShell,
        .powershell => if (builtin.os.tag == .windows) .{ .argv = .{ .four = .{
            try systemPath(arena, "WindowsPowerShell\\v1.0\\powershell.exe"),
            "-NoProfile",
            "-Command",
            source,
        } } } else error.UnsupportedShell,
        .pwsh => .{ .argv = .{ .four = .{ "pwsh", "-NoProfile", "-Command", source } } },
    };
}

/// Resolves a program in the Windows system directory, usually `C:\Windows\System32`.
fn systemPath(arena: std.mem.Allocator, sub_path: []const u8) ![]const u8 {
    const directory = try std.unicode.wtf16LeToWtf8Alloc(arena, std.os.windows.getSystemDirectoryWtf16Le());
    return std.fs.path.join(arena, &.{ directory, sub_path });
}

/// Whether the working directory starts with two separators. `cmd.exe` runs in
/// the Windows directory instead of such a path.
fn isUnc(io: std.Io, arena: std.mem.Allocator, cwd: ?[]const u8) !bool {
    const current = try std.process.currentPathAlloc(io, arena);
    const absolute = try std.fs.path.resolve(arena, &.{ current, cwd orelse "." });
    return std.mem.startsWith(u8, absolute, "\\\\");
}

test "configured shell command lines" {
    const t = std.testing;
    var environ: std.process.Environ.Map = .init(t.allocator);
    defer environ.deinit();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = .{
        .{ "pwsh", &.{ "pwsh", "-NoProfile", "-Command", "echo hello" } },
        .{ "sh", &.{ "sh", "-c", "echo hello" } },
        .{ "bash", &.{ "bash", "-c", "echo hello" } },
        .{ "zsh", &.{ "zsh", "-c", "echo hello" } },
        .{ "fish", &.{ "fish", "-c", "echo hello" } },
        .{ "nu", &.{ "nu", "-c", "echo hello" } },
    };
    inline for (cases) |case| {
        try environ.put(environment_name, case[0]);
        const shell_command = try command(t.io, arena, &environ, "echo hello", null);
        const expected: []const []const u8 = case[1];
        try t.expectEqualDeep(expected, shell_command.argv.slice());
    }

    if (builtin.os.tag != .windows) for ([_][]const u8{ "cmd", "powershell" }) |windows_shell| {
        try environ.put(environment_name, windows_shell);
        try t.expectError(error.UnsupportedShell, command(t.io, arena, &environ, "echo hello", null));
    };

    try environ.put(environment_name, "unknown");
    try t.expectError(error.UnknownShell, command(t.io, arena, &environ, "echo hello", null));
}
