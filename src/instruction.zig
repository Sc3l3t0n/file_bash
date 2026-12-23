const std = @import("std");
const builtin = @import("builtin");
const dir = @import("dir.zig");

const usage =
    \\Usage: fb install|init|uninstall [agents|claude|codex|antigravity|custom <path>]
    \\       fb install|init --print
    \\
    \\Install fb instructions into a global agent file, or remove them again.
    \\The target defaults to agents.
    \\
    \\Targets:
    \\  agents         ~/.agents/AGENTS.md
    \\  claude         ~/.claude/CLAUDE.md
    \\  codex          ~/.codex/AGENTS.md
    \\  antigravity    ~/.gemini/GEMINI.md
    \\  custom <path>  the given file
    \\
    \\Options:
    \\  --print     write the instructions to stdout instead of a file (install only)
    \\  -h, --help  show this help
    \\
;

const Named = enum {
    agents,
    claude,
    codex,
    antigravity,

    /// Instruction file relative to the home directory.
    fn relative(named: Named) []const u8 {
        const sep = std.fs.path.sep_str;
        return switch (named) {
            .agents => ".agents" ++ sep ++ "AGENTS.md",
            .claude => ".claude" ++ sep ++ "CLAUDE.md",
            .codex => ".codex" ++ sep ++ "AGENTS.md",
            .antigravity => ".gemini" ++ sep ++ "GEMINI.md",
        };
    }
};

const Target = union(enum) {
    named: Named,
    /// Borrowed path to the instruction file, resolved relative to the working directory.
    custom: []const u8,

    fn parse(args: []const [:0]const u8) ?Target {
        return switch (args.len) {
            0 => .{ .named = .agents },
            1 => .{ .named = std.meta.stringToEnum(Named, args[0]) orelse return null },
            2 => if (std.mem.eql(u8, args[0], "custom") and args[1].len > 0) .{ .custom = args[1] } else null,
            else => null,
        };
    }

    /// Whether `name` selects a target, regardless of the arguments after it.
    fn isName(name: []const u8) bool {
        return std.meta.stringToEnum(Named, name) != null or std.mem.eql(u8, name, "custom");
    }

    /// Returns the instruction file path; borrows the custom path and allocates named ones.
    fn path(target: Target, arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
        return switch (target) {
            .named => |named| std.fs.path.join(arena, &.{ try dir.homePath(environ), named.relative() }),
            .custom => |custom| custom,
        };
    }
};

pub const Action = enum { install, uninstall };

const Result = enum { added, updated, removed, unchanged };

const start = "<!-- fb:begin -->";
const end = "<!-- fb:end -->";
const content =
    \\Run noisy or long shell commands (builds, tests, logs) as `fb run [options] '<command>'`.
    \\Put all fb options before the single-quoted shell command, for example
    \\`fb run -l 20 -t 30s 'zig build'`. fb writes stdout and stderr to files and prints their
    \\paths, sizes, and the exit code; read the files with grep, head, or tail instead of dumping them.
    \\Add `-l <n>` to print the last n lines of each file inline, `-t <duration>` (30s, 5m) to
    \\kill a hanging command (exit 124), `-a` to print the paths before the command starts so
    \\the files can be followed while it runs, and `--json` for a machine-readable report.
    \\A command whose stdout or stderr file exceeds 256M is killed (exit 153); pass `-u` when
    \\huge output is expected and must not be interrupted.
    \\`fb last [options]` and `fb print [options] <id>` re-report a saved run without rerunning it;
    \\`-n <name>` gives a run a stable ID and path. Run `fb run --help`, `fb last --help`, or
    \\`fb print --help` for all options.
;

const block = start ++ "\n" ++ content ++ "\n" ++ end;

/// The fb section with its markers and final newline, as install writes it into a new file.
const section_with_markers = block ++ "\n";

pub fn execute(
    io: std.Io,
    arena: std.mem.Allocator,
    action: Action,
    args: []const [:0]const u8,
    environ: *const std.process.Environ.Map,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    if (args.len > 0 and
        (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")))
    {
        try stdout.writeAll(usage);
        return 0;
    }

    const print_requested = action == .install and args.len > 0 and std.mem.eql(u8, args[0], "--print");
    if (print_requested and args.len == 1) {
        try stdout.writeAll(section_with_markers);
        return 0;
    }

    const target = Target.parse(args) orelse {
        // The first argument can also be valid and the rest wrong; the usage covers that.
        if (!print_requested and !Target.isName(args[0])) {
            const kind = if (std.mem.startsWith(u8, args[0], "-")) "option" else "target";
            try stderr.print("unknown {s} {s} '{s}'\n", .{ @tagName(action), kind, args[0] });
        }
        try stderr.writeAll(usage);
        return 2;
    };

    const path = try target.path(arena, environ);
    const result = update(io, arena, path, action == .install) catch |err| {
        switch (err) {
            error.InvalidInstructionMarkers => try stderr.print(
                "instruction file '{s}' has broken fb markers; keep one '" ++ start ++ "' followed by one '" ++ end ++
                    "', or remove all of them, then try again\n",
                .{path},
            ),
            error.DanglingInstructionLink => try stderr.print(
                "instruction file '{s}' is a symbolic link to a missing file; create the file it points to or remove the link\n",
                .{path},
            ),
            else => try stderr.print("cannot {s} fb instructions in '{s}': {s}\n", .{ @tagName(action), path, @errorName(err) }),
        }
        return 1;
    };

    const message = switch (result) {
        .added => "Added fb instructions to",
        .updated => "Updated fb instructions in",
        .removed => "Removed fb instructions from",
        .unchanged => "No changes to fb instructions in",
    };
    try stdout.print("{s} {s}\n", .{ message, path });

    return 0;
}

const Section = struct { start: usize, end: usize };

fn section(text: []const u8) !?Section {
    const first = std.mem.indexOf(u8, text, start);
    const last = std.mem.indexOf(u8, text, end);

    if (first == null and last == null) return null;

    const begin = first orelse return error.InvalidInstructionMarkers;
    const finish = last orelse return error.InvalidInstructionMarkers;

    if (finish < begin + start.len or
        std.mem.indexOfPos(u8, text, begin + start.len, start) != null or
        std.mem.indexOfPos(u8, text, finish + end.len, end) != null)
        return error.InvalidInstructionMarkers;

    return .{ .start = begin, .end = finish + end.len };
}

/// Returns the file a symbolic link at `path` finally points to, so replacing
/// that file keeps the link; any other path is returned as it is.
fn linkTarget(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return path,
        else => return err,
    };
    if (stat.kind != .sym_link) return path;

    return cwd.realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.FileNotFound => error.DanglingInstructionLink,
        else => err,
    };
}

fn update(
    io: std.Io,
    arena: std.mem.Allocator,
    instruction_path: []const u8,
    install: bool,
) !Result {
    const cwd = std.Io.Dir.cwd();
    const path = try linkTarget(io, arena, instruction_path);
    const text = cwd.readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => if (install) "" else return .unchanged,
        else => return err,
    };

    const existing = try section(text);
    if (!install and existing == null) return .unchanged;
    if (install) if (existing) |range| {
        if (std.mem.eql(u8, text[range.start..range.end], block)) return .unchanged;
    };

    const existing_stat: ?std.Io.File.Stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };

    var file = try cwd.createFileAtomic(io, path, .{ .replace = true, .make_path = install });
    defer file.deinit(io);

    // Unlike the creation mode, setPermissions is not masked by the umask.
    if (existing_stat) |stat| try file.file.setPermissions(io, stat.permissions);

    var buffer: [1024]u8 = undefined;
    var writer_instance = file.file.writer(io, &buffer);
    const writer = &writer_instance.interface;

    if (existing) |range| {
        var removed_range = range;
        if (!install) {
            // Remove the one LF install added: after the section, else before a section at EOF.
            if (std.mem.startsWith(u8, text[removed_range.end..], "\n")) {
                removed_range.end += 1;
            } else if (removed_range.end == text.len and std.mem.endsWith(u8, text[0..removed_range.start], "\n")) {
                removed_range.start -= 1;
            }
        }
        try writer.writeAll(text[0..removed_range.start]);
        if (install) try writer.writeAll(block);
        try writer.writeAll(text[removed_range.end..]);
    } else {
        try writer.writeAll(text);
        if (text.len == 0 or text[text.len - 1] == '\n') {
            try writer.writeAll(section_with_markers);
        } else {
            try writer.writeAll("\n" ++ block);
        }
    }

    try writer.flush();
    try file.replace(io);

    return if (!install) .removed else if (existing != null) .updated else .added;
}

test "instruction markers delimit only fb content and reject malformed sections" {
    const t = std.testing;
    const text = "before\n" ++ block ++ "\nafter";
    const range = (try section(text)).?;
    try t.expectEqualStrings(block, text[range.start..range.end]);
    try t.expectEqual(null, try section("unrelated instructions"));

    for ([_][]const u8{ start, end, end ++ start, block ++ block, start ++ start ++ end }) |invalid| {
        try t.expectError(error.InvalidInstructionMarkers, section(invalid));
    }
}

test "install then uninstall restores the original bytes" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = buffer[0..try tmp.dir.realPath(io, &buffer)];

    const cases = [_]struct { original: []const u8, installed: []const u8 }{
        .{ .original = "", .installed = block ++ "\n" },
        .{ .original = "original", .installed = "original\n" ++ block },
        .{ .original = "original\n", .installed = "original\n" ++ block ++ "\n" },
        .{ .original = "a\r\nb\r\n", .installed = "a\r\nb\r\n" ++ block ++ "\n" },
        .{ .original = "a\n\n", .installed = "a\n\n" ++ block ++ "\n" },
    };
    for (cases, 0..) |case, index| {
        const name = try std.fmt.allocPrint(arena, "case{d}.md", .{index});
        const path = try std.fs.path.join(arena, &.{ directory, name });
        if (case.original.len > 0) try tmp.dir.writeFile(io, .{ .sub_path = name, .data = case.original });

        for (0..2) |_| {
            try t.expectEqual(Result.added, try update(io, arena, path, true));
            try t.expectEqualStrings(case.installed, try tmp.dir.readFileAlloc(io, name, arena, .unlimited));
            try t.expectEqual(Result.unchanged, try update(io, arena, path, true));
            try t.expectEqual(Result.removed, try update(io, arena, path, false));
            try t.expectEqualStrings(case.original, try tmp.dir.readFileAlloc(io, name, arena, .unlimited));
            try t.expectEqual(Result.unchanged, try update(io, arena, path, false));
        }
    }

    const middle = try std.fs.path.join(arena, &.{ directory, "middle.md" });
    try tmp.dir.writeFile(io, .{ .sub_path = "middle.md", .data = "before\n" ++ block ++ "\nafter" });
    try t.expectEqual(Result.removed, try update(io, arena, middle, false));
    try t.expectEqualStrings("before\nafter", try tmp.dir.readFileAlloc(io, "middle.md", arena, .unlimited));

    const released = try std.fs.path.join(arena, &.{ directory, "released.md" });
    try tmp.dir.writeFile(io, .{ .sub_path = "released.md", .data = "original\n" ++ block ++ "\n" });
    try t.expectEqual(Result.removed, try update(io, arena, released, false));
    try t.expectEqualStrings("original\n", try tmp.dir.readFileAlloc(io, "released.md", arena, .unlimited));

    const appended = try std.fs.path.join(arena, &.{ directory, "appended.md" });
    try tmp.dir.writeFile(io, .{ .sub_path = "appended.md", .data = "a\n" });
    try t.expectEqual(Result.added, try update(io, arena, appended, true));
    const appended_installed = try tmp.dir.readFileAlloc(io, "appended.md", arena, .unlimited);
    try t.expectEqualStrings("a\n" ++ block ++ "\n", appended_installed);
    try tmp.dir.writeFile(io, .{ .sub_path = "appended.md", .data = try std.mem.concat(arena, u8, &.{ appended_installed, "x\n" }) });
    try t.expectEqual(Result.removed, try update(io, arena, appended, false));
    try t.expectEqualStrings("a\nx\n", try tmp.dir.readFileAlloc(io, "appended.md", arena, .unlimited));
}

test "malformed markers fail without modifying the file" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = "malformed.md";
    const malformed_text = "a\n" ++ block ++ "\n" ++ end ++ "\n";
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = malformed_text });
    const path = try tmp.dir.realPathFileAlloc(io, name, arena);

    for ([_]bool{ true, false }) |install| {
        try t.expectError(error.InvalidInstructionMarkers, update(io, arena, path, install));
        try t.expectEqualStrings(malformed_text, try tmp.dir.readFileAlloc(io, name, arena, .unlimited));
    }
}

test "target parsing accepts named targets and a custom path" {
    const t = std.testing;
    try t.expectEqual(Named.agents, Target.parse(&.{}).?.named);

    inline for (.{ "agents", "claude", "codex", "antigravity" }) |name| {
        try t.expectEqual(std.meta.stringToEnum(Named, name).?, Target.parse(&.{name}).?.named);
    }

    try t.expectEqualStrings("notes/RULES.md", Target.parse(&.{ "custom", "notes/RULES.md" }).?.custom);

    try t.expectEqual(null, Target.parse(&.{"gemini"}));
    try t.expectEqual(null, Target.parse(&.{"custom"}));
    try t.expectEqual(null, Target.parse(&.{ "custom", "" }));
    try t.expectEqual(null, Target.parse(&.{ "claude", "extra" }));
    try t.expectEqual(null, Target.parse(&.{ "custom", "a", "b" }));
}

test "named targets resolve under the home directory" {
    const t = std.testing;
    var environ: std.process.Environ.Map = .init(t.allocator);
    defer environ.deinit();

    const key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
    const home = if (builtin.os.tag == .windows) "C:\\Users\\me" else "/home/me";
    try environ.put(key, home);

    const expected = try std.fs.path.join(t.allocator, &.{ home, ".gemini", "GEMINI.md" });
    defer t.allocator.free(expected);

    const resolved = try (Target{ .named = .antigravity }).path(t.allocator, &environ);
    defer t.allocator.free(resolved);
    try t.expectEqualStrings(expected, resolved);

    try t.expectEqualStrings("x/y.md", try (Target{ .custom = "x/y.md" }).path(t.allocator, &environ));
}

test "update keeps the permissions of an existing instruction file" {
    const t = std.testing;
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = t.io;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const name = "AGENTS.md";
    try tmp.dir.writeFile(io, .{
        .sub_path = name,
        .data = "own rules\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    const path = try tmp.dir.realPathFileAlloc(io, name, arena);

    // Asserts the private mode and whether the current fb section is present;
    // exact surrounding newlines are left to the newline handling tests.
    const expectPrivateFileWithSection = struct {
        fn check(directory: std.Io.Dir, expect_section: bool) !void {
            const stat = try directory.statFile(io, name, .{});
            try t.expectEqual(0o600, stat.permissions.toMode() & 0o777);

            var buffer: [2048]u8 = undefined;
            const text = try directory.readFile(io, name, &buffer);
            try t.expect(std.mem.startsWith(u8, text, "own rules\n"));
            try t.expectEqual(expect_section, std.mem.indexOf(u8, text, block) != null);
            try t.expect(std.mem.indexOf(u8, text, "stale") == null);
        }
    }.check;

    try t.expectEqual(Result.added, try update(io, arena, path, true));
    try expectPrivateFileWithSection(tmp.dir, true);

    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "own rules\n" ++ start ++ "\nstale\n" ++ end ++ "\n" });
    try t.expectEqual(Result.updated, try update(io, arena, path, true));
    try expectPrivateFileWithSection(tmp.dir, true);

    try t.expectEqual(Result.removed, try update(io, arena, path, false));
    try expectPrivateFileWithSection(tmp.dir, false);
}
