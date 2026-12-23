//! Checks that a program can be started before a run replaces saved output.
const std = @import("std");
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

/// Extensions that starting a process adds to a bare name on Windows.
const extensions: []const []const u8 = if (windows) &.{ "", ".exe", ".com", ".cmd", ".bat" } else &.{""};

/// Reports whether starting `name` can find a program. Looks where spawning
/// looks: an absolute path as it is, otherwise the directories on `PATH`, with
/// relative ones resolved from `cwd`. Windows also searches `cwd` itself.
pub fn isAvailable(
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    cwd: std.Io.Dir,
    name: []const u8,
) !bool {
    if (windows or std.fs.path.isAbsolute(name)) {
        if (try isProgram(io, arena, cwd, "", name)) return true;
    }
    if (std.fs.path.isAbsolute(name)) return false;

    const path = environ.get("PATH") orelse if (windows) "" else std.Io.Threaded.default_PATH;
    var directories = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
    while (directories.next()) |directory| {
        if (try isProgram(io, arena, cwd, directory, name)) return true;
    }

    return false;
}

fn isProgram(io: std.Io, arena: std.mem.Allocator, cwd: std.Io.Dir, directory: []const u8, name: []const u8) !bool {
    const base = try std.fs.path.join(arena, &.{ directory, name });
    for (extensions) |extension| {
        const candidate = try std.mem.concat(arena, u8, &.{ base, extension });
        const stat = cwd.statFile(io, candidate, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => continue,
            // Windows starts store app aliases such as pwsh.exe but cannot open them.
            else => if (windows) return true else continue,
        };
        if (stat.kind == .directory) continue;
        cwd.access(io, candidate, .{ .execute = true }) catch continue;

        return true;
    }

    return false;
}

test "a program is found through PATH, an absolute path, and nowhere else" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];

    try tmp.dir.createDirPath(io, "bin/directory");
    const program = if (windows) "bin/tool.exe" else "bin/tool";
    try tmp.dir.writeFile(io, .{ .sub_path = program, .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/text", .data = "" });

    var environ: std.process.Environ.Map = .init(arena);
    const bin = try std.fs.path.join(arena, &.{ root, "bin" });
    const missing = try std.fs.path.join(arena, &.{ root, "missing" });

    try environ.put("PATH", try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ missing, std.fs.path.delimiter, bin }));
    try t.expect(try isAvailable(io, arena, &environ, tmp.dir, "tool"));
    try t.expect(!try isAvailable(io, arena, &environ, tmp.dir, "directory"));
    try t.expect(!try isAvailable(io, arena, &environ, tmp.dir, "absent"));
    if (!windows) try t.expect(!try isAvailable(io, arena, &environ, tmp.dir, "text"));

    // A relative entry resolves from the command's working directory.
    try environ.put("PATH", "bin");
    try t.expect(try isAvailable(io, arena, &environ, tmp.dir, "tool"));

    try environ.put("PATH", missing);
    try t.expect(!try isAvailable(io, arena, &environ, tmp.dir, "tool"));
    try t.expect(try isAvailable(io, arena, &environ, tmp.dir, try std.fs.path.join(arena, &.{ root, program })));
    try t.expect(!try isAvailable(io, arena, &environ, tmp.dir, try std.fs.path.join(arena, &.{ bin, "absent" })));
}
