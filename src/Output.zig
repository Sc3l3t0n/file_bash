//! Run information shared by the text and JSON renderers. Slices live in the run arena.
const std = @import("std");
const excerpt = @import("excerpt.zig");
const JsonString = @import("JsonString.zig");
const Lock = @import("lock.zig").Lock;
const Output = @This();

pub const Style = enum { text, json };

/// Output file names; each matches the `Output` field describing it.
pub const stream_names = [_][]const u8{ "stdout", "stderr" };

/// Holds the shell source exactly as passed to `fb run`.
pub const command_filename = "command";

/// Identifies one of the output files; the saved status stores it as the tag plus one.
pub const StreamType = enum(u8) { stdout, stderr };

/// Absolute run directory path, without a trailing separator.
path: []const u8,
/// Shell source as passed to `fb run`; null for runs saved before it was recorded.
command: ?[]const u8 = null,
stdout: Stream,
stderr: Stream,
/// Null while the command is still running.
exit_code: ?u8,
timed_out: bool = false,
/// The file whose size limit killed the command, if any.
oversized: ?StreamType = null,
/// Time from spawn until the command was reaped, or since the run started while it is running.
duration: std.Io.Duration = .zero,

pub const Stream = struct {
    size: u64 = 0,
    lines: excerpt.Excerpt = .{},
};

/// Saved as the exit code, the timeout flag, the oversized stream (zero for
/// none), and the duration in nanoseconds as a little-endian `u64`.
pub const Status = struct {
    exit_code: u8,
    timed_out: bool,
    oversized: ?StreamType = null,
    duration: std.Io.Duration = .zero,

    const filename = "status";
    const size = 3 + @sizeOf(u64);
    const stream_count = @typeInfo(StreamType).@"enum".field_names.len;

    /// Returns null when the status was cleared and the run has not finished.
    pub fn read(io: std.Io, directory: std.Io.Dir) !?Status {
        const file = try directory.openFile(io, filename, .{});
        defer file.close(io);

        var bytes: [size + 1]u8 = undefined;
        const length = try file.readPositionalAll(io, &bytes, 0);
        if (length == 0) return null;
        if (length != size or bytes[1] > 1 or bytes[2] > stream_count) return error.InvalidRunStatus;

        return .{
            .exit_code = bytes[0],
            .timed_out = bytes[1] == 1,
            .oversized = if (bytes[2] == 0) null else @fromBackingInt(@intCast(bytes[2] - 1)),
            .duration = .fromNanoseconds(std.mem.readInt(u64, bytes[3..size], .little)),
        };
    }

    pub fn save(status: Status, io: std.Io, directory: std.Io.Dir) !void {
        var file = try directory.createFileAtomic(io, filename, .{ .replace = true });
        defer file.deinit(io);

        var bytes: [size]u8 = undefined;
        bytes[0] = status.exit_code;
        bytes[1] = @intFromBool(status.timed_out);
        bytes[2] = if (status.oversized) |stream| @backingInt(stream) + 1 else 0;
        // A negative duration cannot occur with a monotonic clock; clamp defensively.
        const nanoseconds: u64 = @intCast(std.math.clamp(status.duration.toNanoseconds(), 0, std.math.maxInt(u64)));
        std.mem.writeInt(u64, bytes[3..size], nanoseconds, .little);
        try file.file.writeStreamingAll(io, &bytes);
        try file.replace(io);
    }

    /// Truncates any previous status so an interrupted run is not mistaken for a finished one.
    pub fn clear(io: std.Io, directory: std.Io.Dir) !void {
        const file = try directory.createFile(io, filename, .{});
        file.close(io);
    }
};

/// Rebuild the report from the run's files using this invocation's excerpt options.
/// A run without a saved status is running while its lock exists; otherwise it
/// stopped before finishing and `error.RunIncomplete` is returned.
pub fn read(
    io: std.Io,
    arena: std.mem.Allocator,
    directory: std.Io.Dir,
    path: []const u8,
    stdout_lines: excerpt.Excerpt,
    stderr_lines: excerpt.Excerpt,
) !Output {
    const command = directory.readFileAlloc(io, command_filename, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var output: Output = .{
        .path = path,
        .command = command,
        .stdout = .{ .lines = stdout_lines },
        .stderr = .{ .lines = stderr_lines },
        .exit_code = null,
    };
    // A run writes its lock before clearing its status and saves its status
    // before removing its lock. The lock is only read for an empty status, and
    // an empty status without a lock is read again, so a run that finishes in
    // between is not mistaken for an incomplete one.
    const status: ?Status = try Status.read(io, directory) orelse status: {
        if (try Lock.read(io, directory)) |lock| {
            output.duration = lock.elapsed(io);
            break :status null;
        }
        break :status try Status.read(io, directory) orelse return error.RunIncomplete;
    };
    if (status) |saved| {
        output.exit_code = saved.exit_code;
        output.timed_out = saved.timed_out;
        output.oversized = saved.oversized;
        output.duration = saved.duration;
    }

    inline for (stream_names) |name| {
        const file = try directory.openFile(io, name, .{});
        defer file.close(io);

        @field(output, name).size = (try file.stat(io)).size;
    }

    return output;
}

pub fn writePaths(path: []const u8, out: *std.Io.Writer) !void {
    inline for (stream_names) |name| {
        try out.print(name ++ ": {s}{c}" ++ name ++ "\n", .{ path, std.fs.path.sep });
    }
}

pub fn writeSize(size: u64, out: *std.Io.Writer) !void {
    if (size < 1024) return out.print("{d} B", .{size});

    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var unit_idx: usize = 0;
    var n = size;
    while (unit_idx + 1 < units.len and n >= 1024 * 1024) : (unit_idx += 1) {
        n /= 1024;
    }
    const rem = (n % 1024) * 10 / 1024;
    return out.print("{d}.{d} {s}", .{ n / 1024, rem, units[unit_idx] });
}

/// Writes a complete report. Early async paths are printed separately.
pub fn writeReport(output: Output, io: std.Io, directory: std.Io.Dir, style: Style, out: *std.Io.Writer) !void {
    switch (style) {
        .text => try output.writeText(io, directory, out),
        .json => try output.writeJson(io, directory, out),
    }
}

fn writeText(output: Output, io: std.Io, directory: std.Io.Dir, out: *std.Io.Writer) !void {
    if (output.exit_code) |code| {
        try out.print("[fb exit={d}", .{code});
    } else {
        try out.writeAll("[fb running");
    }
    if (output.timed_out) try out.writeAll(" timed_out");
    if (output.oversized) |stream| try out.print(" oversized={s}", .{@tagName(stream)});
    if (output.duration.toNanoseconds() > 0) {
        try out.print(" time={f}", .{output.duration});
    } else if (output.exit_code == null) {
        // The lock counts whole seconds, so a run in its first second shows 0s.
        try out.writeAll(" time=0s");
    }
    try out.writeAll("]\n");
    if (output.command) |command| {
        if (std.mem.indexOfAny(u8, command, "\r\n") == null) {
            try out.print("command: {s}\n", .{command});
        } else {
            // Multi-line source uses the excerpt markers so each line stays intact.
            try out.print(">>> command\n{s}", .{command});
            if (!std.mem.endsWith(u8, command, "\n")) try out.writeByte('\n');
            try out.writeAll("<<<\n");
        }
    }

    inline for (stream_names) |name| {
        const stream = @field(output, name);
        try out.print(name ++ " (", .{});
        try writeSize(stream.size, out);
        try out.print("): {s}{c}" ++ name ++ "\n", .{ output.path, std.fs.path.sep });
    }

    inline for (stream_names) |name| {
        const stream = @field(output, name);
        if (!stream.lines.isEmpty()) {
            const file = try directory.openFile(io, name, .{});
            defer file.close(io);

            try excerpt.write(io, file, stream.size, stream.lines, name, out);
        }
    }
}

fn writeJson(output: Output, io: std.Io, directory: std.Io.Dir, out: *std.Io.Writer) !void {
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();

    try json.objectField("command");
    if (output.command) |command| {
        try json.beginWriteRaw();
        try JsonString.write(command, out);
        json.endWriteRaw();
    } else {
        try json.write(null);
    }

    inline for (stream_names) |name| {
        const stream = @field(output, name);
        try json.objectField(name);
        try json.beginObject();

        try json.objectField("path");
        try json.beginWriteRaw();
        var path = try JsonString.begin(out);
        try path.writer.print("{s}{c}" ++ name, .{ output.path, std.fs.path.sep });
        try path.finish();
        json.endWriteRaw();

        try json.objectField("size");
        try json.write(stream.size);

        if (!stream.lines.isEmpty()) {
            const file = try directory.openFile(io, name, .{});
            defer file.close(io);

            var buffer: [excerpt.max_size]u8 = undefined;
            inline for (.{ "head", "tail" }) |kind| {
                if (@field(stream.lines, kind)) |count| {
                    const section: excerpt.Section = try @field(excerpt, kind)(io, file, stream.size, count, &buffer);
                    try json.objectField(kind);
                    try json.beginWriteRaw();
                    var escaped = try JsonString.begin(out);
                    try section.write(&escaped.writer);
                    try escaped.finish();
                    json.endWriteRaw();
                    if (section.omitted > 0) {
                        try json.objectField(kind ++ "_truncated");
                        try json.write(true);
                    }
                }
            }
        }

        try json.endObject();
    }

    try json.objectField("exit_code");
    try json.write(output.exit_code);
    try json.objectField("timed_out");
    try json.write(output.timed_out);
    try json.objectField("oversized");
    try json.write(if (output.oversized) |stream| @tagName(stream) else null);
    try json.objectField("duration_ns");
    try json.write(output.duration.toNanoseconds());
    try json.endObject();
    try out.writeByte('\n');
}

test "writeSize" {
    const t = std.testing;
    const cases = [_]struct { size: u64, expected: []const u8 }{
        .{ .size = 0, .expected = "0 B" },
        .{ .size = 1, .expected = "1 B" },
        .{ .size = 340, .expected = "340 B" },
        .{ .size = 1023, .expected = "1023 B" },
        .{ .size = 1024, .expected = "1.0 KB" },
        .{ .size = 1536, .expected = "1.5 KB" },
        .{ .size = 4520, .expected = "4.4 KB" },
        .{ .size = 1048575, .expected = "1023.9 KB" },
        .{ .size = 1048576, .expected = "1.0 MB" },
        .{ .size = 1572864, .expected = "1.5 MB" },
    };

    for (cases) |c| {
        var out: std.Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try writeSize(c.size, &out.writer);
        try t.expectEqualStrings(c.expected, out.written());
    }
}

test "writeText formatting" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "line 1\nline 2\nline 3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "warn 1\n" });

    const output: Output = .{
        .path = "/test/run",
        .command = "zig build test",
        .stdout = .{ .size = 21, .lines = .{ .tail = 2 } },
        .stderr = .{ .size = 7, .lines = .{ .tail = 1 } },
        .exit_code = 0,
        .timed_out = false,
        .duration = .fromNanoseconds(std.time.ns_per_s + 234 * std.time.ns_per_ms),
    };

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try output.writeText(io, tmp.dir, &out.writer);

    var expected_buf: [512]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf,
        \\[fb exit=0 time=1.234s]
        \\command: zig build test
        \\stdout (21 B): /test/run{c}stdout
        \\stderr (7 B): /test/run{c}stderr
        \\
        \\>>> stdout tail 2
        \\line 2
        \\line 3
        \\<<<
        \\
        \\>>> stderr tail 1
        \\warn 1
        \\<<<
        \\
    , .{ std.fs.path.sep, std.fs.path.sep });
    try t.expectEqualStrings(expected, out.written());
}

test "writeText with a multi-line command" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });

    const output: Output = .{
        .path = "/test/run",
        .command = "cd src\nzig build",
        .stdout = .{},
        .stderr = .{},
        .exit_code = 0,
    };

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try output.writeText(io, tmp.dir, &out.writer);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf,
        \\[fb exit=0]
        \\>>> command
        \\cd src
        \\zig build
        \\<<<
        \\stdout (0 B): /test/run{c}stdout
        \\stderr (0 B): /test/run{c}stderr
        \\
    , .{ std.fs.path.sep, std.fs.path.sep });
    try t.expectEqualStrings(expected, out.written());
}

test "writeText with timeout" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });

    const output: Output = .{
        .path = "/test/run",
        .stdout = .{ .size = 0 },
        .stderr = .{ .size = 0 },
        .exit_code = 124,
        .timed_out = true,
        .duration = .fromNanoseconds(30 * std.time.ns_per_s),
    };

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try output.writeText(io, tmp.dir, &out.writer);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf,
        \\[fb exit=124 timed_out time=30s]
        \\stdout (0 B): /test/run{c}stdout
        \\stderr (0 B): /test/run{c}stderr
        \\
    , .{ std.fs.path.sep, std.fs.path.sep });
    try t.expectEqualStrings(expected, out.written());
}

test {
    _ = excerpt;
    _ = JsonString;
}

test "writeText with oversized output" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });

    const output: Output = .{
        .path = "/test/run",
        .stdout = .{ .size = 268435457 },
        .stderr = .{ .size = 0 },
        .exit_code = 153,
        .oversized = .stdout,
        .duration = .fromNanoseconds(2 * std.time.ns_per_s),
    };

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try output.writeText(io, tmp.dir, &out.writer);

    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf,
        \\[fb exit=153 oversized=stdout time=2s]
        \\stdout (256.0 MB): /test/run{c}stdout
        \\stderr (0 B): /test/run{c}stderr
        \\
    , .{ std.fs.path.sep, std.fs.path.sep });
    try t.expectEqualStrings(expected, out.written());
}

test "status round-trips the oversized stream" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const cases = [_]?StreamType{ null, .stdout, .stderr };
    for (cases) |oversized| {
        const saved: Status = .{ .exit_code = 153, .timed_out = false, .oversized = oversized };
        try saved.save(io, tmp.dir);
        try t.expectEqual(saved, (try Status.read(io, tmp.dir)).?);
    }

    try Status.clear(io, tmp.dir);
    try t.expectEqual(null, try Status.read(io, tmp.dir));

    try tmp.dir.writeFile(io, .{ .sub_path = "status", .data = &([_]u8{ 0, 0, 3 } ++ @as([8]u8, @splat(0))) });
    try t.expectError(error.InvalidRunStatus, Status.read(io, tmp.dir));
}

test "read loads the saved command for the JSON report" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });
    try (Status{ .exit_code = 0, .timed_out = false }).save(io, tmp.dir);

    const missing = try read(io, arena, tmp.dir, "/test/run", .{}, .{});
    try t.expectEqual(null, missing.command);

    var missing_out: std.Io.Writer.Allocating = .init(arena);
    try missing.writeJson(io, tmp.dir, &missing_out.writer);
    const missing_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, missing_out.written(), .{});
    try t.expectEqual(.null, std.meta.activeTag(missing_json.object.get("command").?));

    try tmp.dir.writeFile(io, .{ .sub_path = command_filename, .data = "echo \"hi\" >&2\n" });
    const saved = try read(io, arena, tmp.dir, "/test/run", .{}, .{});

    var saved_out: std.Io.Writer.Allocating = .init(arena);
    try saved.writeJson(io, tmp.dir, &saved_out.writer);
    const saved_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, saved_out.written(), .{});
    try t.expectEqualStrings("echo \"hi\" >&2\n", saved_json.object.get("command").?.string);
}

test "read reports a running run from its lock and rejects an unfinished one without it" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "partial\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });
    try Status.clear(io, tmp.dir);
    try t.expectError(error.RunIncomplete, read(io, arena, tmp.dir, "/test/run", .{}, .{}));

    try Lock.write(io, tmp.dir);
    const running = try read(io, arena, tmp.dir, "/test/run", .{}, .{});
    try t.expectEqual(null, running.exit_code);
    try t.expectEqual(8, running.stdout.size);
    try t.expect(running.duration.toSeconds() < 60);

    try (Status{ .exit_code = 3, .timed_out = false }).save(io, tmp.dir);
    try t.expectEqual(3, (try read(io, arena, tmp.dir, "/test/run", .{}, .{})).exit_code);

    // A finished run ignores a leftover lock, even an unreadable one.
    try tmp.dir.writeFile(io, .{ .sub_path = "lock", .data = "garbage\n" });
    try t.expectEqual(3, (try read(io, arena, tmp.dir, "/test/run", .{}, .{})).exit_code);

    // A lock written in the future, for example after the clock moved back, reports no elapsed time.
    try Status.clear(io, tmp.dir);
    var future: [24]u8 = undefined;
    try tmp.dir.writeFile(io, .{
        .sub_path = "lock",
        .data = try std.fmt.bufPrint(&future, "{d}\n", .{std.Io.Clock.real.now(io).toSeconds() + 3600}),
    });
    const ahead = try read(io, arena, tmp.dir, "/test/run", .{}, .{});
    try t.expectEqual(null, ahead.exit_code);
    try t.expectEqual(0, ahead.duration.toNanoseconds());
}

test "excerpts of a running run end at the reported size" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "one\npart" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });
    try Status.clear(io, tmp.dir);
    try Lock.write(io, tmp.dir);
    const output = try read(io, arena, tmp.dir, "/test/run", .{ .head = 9, .tail = 1 }, .{});

    // The command keeps writing after the size was read.
    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "one\npartial\ntwo\n" });

    var text: std.Io.Writer.Allocating = .init(arena);
    try output.writeText(io, tmp.dir, &text.writer);
    try t.expect(std.mem.endsWith(u8, text.written(), "\n>>> stdout head 9\none\npart\n<<<\n\n>>> stdout tail 1\npart\n<<<\n"));

    var json: std.Io.Writer.Allocating = .init(arena);
    try output.writeJson(io, tmp.dir, &json.writer);
    const stdout = (try std.json.parseFromSliceLeaky(std.json.Value, arena, json.written(), .{})).object.get("stdout").?.object;
    try t.expectEqual(8, stdout.get("size").?.integer);
    try t.expectEqualStrings("one\npart\n", stdout.get("head").?.string);
    try t.expectEqualStrings("part\n", stdout.get("tail").?.string);
}

test "running report has no exit code" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "stdout", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stderr", .data = "" });

    const output: Output = .{
        .path = "/test/run",
        .stdout = .{},
        .stderr = .{},
        .exit_code = null,
        .duration = .fromSeconds(12),
    };

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try output.writeText(io, tmp.dir, &out.writer);
    try t.expect(std.mem.startsWith(u8, out.written(), "[fb running time=12s]\n"));

    out.clearRetainingCapacity();
    var started = output;
    started.duration = .zero;
    try started.writeText(io, tmp.dir, &out.writer);
    try t.expect(std.mem.startsWith(u8, out.written(), "[fb running time=0s]\n"));

    out.clearRetainingCapacity();
    try output.writeJson(io, tmp.dir, &out.writer);
    const json = try std.json.parseFromSlice(std.json.Value, t.allocator, out.written(), .{});
    defer json.deinit();
    try t.expect(json.value.object.get("exit_code").? == .null);
}
