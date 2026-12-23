const std = @import("std");
const dir = @import("dir.zig");
const lock = @import("lock.zig");
const Status = @import("Output.zig").Status;

const nothing_to_clean = "fb outputs already cleaned up\n";

const usage =
    \\Usage: fb clean [options]
    \\
    \\Remove saved runs from your fb output directory, keeping the directory.
    \\A run that holds a lock and has not finished is kept, and the number of
    \\kept runs is reported. A run whose fb was killed also looks unfinished.
    \\Uses the same temporary directory as fb run. Missing output is harmless.
    \\
    \\Options:
    \\  --force     also remove unfinished runs, even while their command runs;
    \\              use only once you are sure they are stale
    \\  -h, --help  show this help
    \\
;

pub fn execute(
    io: std.Io,
    arena: std.mem.Allocator,
    args: []const [:0]const u8,
    environ: *const std.process.Environ.Map,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var force = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.writeAll(usage);
            return 0;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            force = true;
            continue;
        }
        try stderr.print("Unexpected argument '{s}'\n", .{arg});
        try stderr.writeAll(usage);
        return 2;
    }

    const outputs = try dir.openOutputs(io, arena, environ, .open) orelse {
        try stdout.writeAll(nothing_to_clean);
        return 0;
    };
    const output_dir = outputs.parent;
    defer output_dir.close(io);

    const setup_lock = try dir.lockSetup(io, output_dir, .exclusive);
    defer setup_lock.close(io);

    var children = output_dir.iterate();
    var deleted: usize = 0;
    var kept: usize = 0;
    while (try children.next(io)) |child| {
        if (std.mem.eql(u8, child.name, dir.setup_lock_filename)) continue;
        // Decided below, once it is known which runs remain.
        if (std.mem.eql(u8, child.name, dir.last_filename)) continue;

        if (!force and try isActive(io, output_dir, child.name)) {
            kept += 1;
            continue;
        }
        try output_dir.deleteTree(io, child.name);
        deleted += 1;
    }
    if (try deleteStaleLast(io, output_dir)) deleted += 1;

    if (deleted == 0 and kept == 0) try stdout.writeAll(nothing_to_clean);
    if (deleted > 0) try stdout.print("cleaned up {d} fb outputs\n", .{deleted});
    if (kept > 0) try stdout.print(
        "kept {d} unfinished runs; pass --force only once you are sure they are stale (fb was killed or the process is gone)\n",
        .{kept},
    );

    return 0;
}

/// A run is active while it holds a lock and has not saved its status. Its lock
/// content is irrelevant, and an unreadable status does not prove it finished.
fn isActive(io: std.Io, output_dir: std.Io.Dir, name: []const u8) !bool {
    var run_dir = output_dir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.NotDir, error.SymLinkLoop => return false,
        else => return err,
    };
    defer run_dir.close(io);

    run_dir.access(io, lock.filename, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    const status = Status.read(io, run_dir) catch |err| switch (err) {
        // A new run writes its lock before its status.
        error.FileNotFound, error.InvalidRunStatus => return true,
        else => return err,
    };
    return status == null;
}

/// Deletes the last pointer unless the run it names is still there.
fn deleteStaleLast(io: std.Io, output_dir: std.Io.Dir) !bool {
    // One byte more than the longest run name, so a longer value stays invalid.
    var buffer: [65]u8 = undefined;
    const id = output_dir.readFile(io, dir.last_filename, &buffer) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (dir.validRunName(id)) {
        if (output_dir.access(io, id, .{})) |_| return false else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    try output_dir.deleteFile(io, dir.last_filename);
    return true;
}

test "clean waits for a starting run to lock its directory" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TMPDIR", path);
    try environ.put("TMP", path);

    const parent = (try dir.openOutputs(io, arena, &environ, .create)).?.parent;
    defer parent.close(io);
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);

    const setup_lock = try dir.lockSetup(io, parent, .shared);
    var starting = try parent.createDirPathOpen(io, "starting", .{});
    defer starting.close(io);

    var cleaning = cleaning: {
        // Released on every path, so a failure cannot leave clean waiting.
        defer setup_lock.close(io);
        var clean_future = try io.concurrent(execute, .{ io, arena, &.{}, &environ, &out.writer, &err.writer });
        errdefer _ = clean_future.cancel(io) catch {};
        // Gives a clean that does not wait the time to delete the directory.
        try io.sleep(.fromMilliseconds(100), .awake);
        try lock.Lock.write(io, starting);
        break :cleaning clean_future;
    };
    try t.expectEqual(0, try cleaning.await(io));

    try parent.access(io, "starting", .{});
    try t.expect(std.mem.startsWith(u8, out.written(), "kept 1 unfinished runs; "));
}
