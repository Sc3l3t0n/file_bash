const std = @import("std");
const dir = @import("dir.zig");
const shell = @import("shell.zig");
const Child = @import("Child.zig");
const Output = @import("Output.zig");
const command = @import("command.zig");
const last = @import("last.zig");
const limit = @import("limit.zig");
const Lock = @import("lock.zig").Lock;
const append_file = @import("append_file.zig");
const executable = @import("executable.zig");

const usage =
    \\Usage: fb [run] [options] '<command>'
    \\
    \\Save stdout and stderr to files; report paths, sizes, and exit code on completion.
    \\
    \\Options:
    \\  -n, --name <name>         save under this name, overwriting previous output
    \\  --overwrite               replace a named run whose lock is known to be stale (use with care)
    \\  --json                    print results as JSON (cannot be used with --async)
    \\  -a, --async               print the output paths before the command starts
    \\  -C <dir>                  working directory (default: FILE_BASH_CWD or current directory)
    \\  -t, --timeout <duration>  kill the command after the duration (30s, 5m, 2h)
    \\  -u, --unlimited           never kill the command for oversized output
    \\                            (default limit per file: FILE_BASH_MAX_SIZE or 256M)
    \\  -d, --head <n>            print the first n lines of stdout and stderr afterwards
    \\  -l, --tail <n>            print the last n lines of stdout and stderr afterwards
    \\  -o:d, --out:head <n>      first n lines of stdout only
    \\  -o:l, --out:tail <n>      last n lines of stdout only
    \\  -e:d, --err:head <n>      first n lines of stderr only
    \\  -e:l, --err:tail <n>      last n lines of stderr only
    \\  -h, --help                show this help
    \\
    \\Examples:
    \\  fb 'echo hello'
    \\  fb run --tail 20 'zig build test'
    \\  fb run --timeout 30s 'zig build'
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
    if (args.len == 0) {
        try stdout.writeAll(usage);
        return 0;
    }

    var diagnostic: command.Run.Diagnostic = .{};
    const parsed = command.Run.parse(.run, args, .{ .diagnostic = &diagnostic }) catch |err| {
        try diagnostic.write(err, stderr);
        switch (err) {
            error.MissingCommand, error.UnknownFlag => try stderr.writeAll(usage),
            else => {},
        }
        return 2;
    };
    if (parsed.help) {
        try stdout.writeAll(usage);
        return 0;
    }

    var cwd: ?std.Io.Dir = null;
    if (dir.workingPath(parsed.cwd, environ)) |path| {
        cwd = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| {
            try stderr.print("working directory '{s}' from '{s}': {s}\n", .{
                path,
                if (parsed.cwd != null) "-C" else "FILE_BASH_CWD",
                if (err == error.FileNotFound) "does not exist" else @errorName(err),
            });
            return 1;
        };
    }
    defer if (cwd) |opened| opened.close(io);

    // Resolved before any file is touched so an invalid limit or shell never overwrites a named run.
    const max_size: ?u64 = if (parsed.unlimited) null else limit.maxSize(environ) catch {
        try stderr.print(
            "invalid {s} '{s}'; use a positive integer with an optional K, M, or G suffix (for example, 256M)\n",
            .{ limit.key, environ.get(limit.key).? },
        );
        return 1;
    };
    const shell_argv = try shell.command(environ, parsed.source);
    const shell_name = shell_argv.slice()[0];
    if (!try executable.isAvailable(io, arena, environ, cwd orelse .cwd(), shell_name)) {
        try stderr.print(
            "shell '{s}' was not found on PATH; install it or set FILE_BASH_SHELL to an available shell\n",
            .{shell_name},
        );
        return 1;
    }

    // Keep each run's files together and leave them available after exit.
    var random_name: [32]u8 = undefined;
    const name = parsed.name orelse name: {
        var random: [16]u8 = undefined;
        io.random(&random);
        random_name = std.fmt.bytesToHex(random, .lower);
        break :name &random_name;
    };

    // All runs share one parent directory; it may already exist from earlier runs.
    const outputs = (try dir.openOutputs(io, arena, environ, .create)).?;
    const parent_dir = outputs.parent;
    defer parent_dir.close(io);

    // A named run reuses its directory; a random name must be fresh.
    parent_dir.createDir(io, name, dir.private_permissions) catch |err| {
        if (err != error.PathAlreadyExists or parsed.name == null) return err;
    };
    var output_dir = try parent_dir.openDir(io, name, .{ .follow_symlinks = false });
    defer output_dir.close(io);

    // A leftover lock means the previous run of this name has not finished.
    const lock = if (parsed.name != null and !parsed.overwrite) lock: {
        const acquisition = Lock.acquire(io, output_dir) catch |err| switch (err) {
            error.InvalidRunLock => {
                try stderr.print(
                    "run '{s}' has an unreadable lock file and may still be running; wait for it to finish, or pass --overwrite only once you are sure the lock is stale (fb was killed or the process is gone)\n",
                    .{name},
                );
                return 1;
            },
            else => return err,
        };
        switch (acquisition) {
            .acquired => |lock| break :lock lock,
            .conflict => |held| {
                try held.writeConflict(io, name, stderr);
                return 1;
            },
        }
    } else try Lock.write(io, output_dir);
    defer lock.remove(io, output_dir) catch {};

    try Output.Status.clear(io, output_dir);
    try output_dir.writeFile(io, .{ .sub_path = Output.command_filename, .data = parsed.source });
    const stdout_file = try append_file.create(io, output_dir, "stdout");
    defer stdout_file.close(io);
    const stderr_file = try append_file.create(io, output_dir, "stderr");
    defer stderr_file.close(io);

    const output_path = try std.fs.path.join(arena, &.{ outputs.path, name });

    // With --async the paths are reported before spawning so a caller can follow
    // the output while the command is still running.
    if (parsed.async) {
        try Output.writePaths(output_path, stdout);
        try stdout.flush();
    }

    var child = try Child.spawn(io, arena, .{
        .argv = shell_argv.slice(),
        .cwd = cwd,
        .environ = environ,
        .stdout = stdout_file,
        .stderr = stderr_file,
        .timeout = parsed.timeout,
        .max_size = max_size,
    });

    // The command has started, so from here on its exit code is returned even
    // when fb cannot save or print something.
    last.remember(io, parent_dir, name) catch |err| {
        stderr.print("failed to save the run ID for 'fb last': {s}\n", .{@errorName(err)}) catch {};
    };

    const status = try child.wait(io);
    if (status.timed_out) {
        stderr.print("command timed out after {f} and was killed\n", .{parsed.timeout.?}) catch {};
    }
    if (status.oversized) |stream| writeOversized(stream, max_size.?, stderr) catch {};

    saveAndReport(io, arena, .{
        .lock = lock,
        .status = status,
        .directory = output_dir,
        .path = output_path,
        .name = name,
        .options = parsed,
    }, stdout, stderr) catch |err| {
        stderr.print("failed to print the report: {s}\n", .{@errorName(err)}) catch {};
    };

    // Output that cannot be written is dropped so the final flush in main
    // does not replace the command's exit code.
    stdout.flush() catch {};
    _ = stdout.consumeAll();
    stderr.flush() catch {};
    _ = stderr.consumeAll();

    return status.code;
}

fn writeOversized(stream: Output.StreamType, max_size: u64, stderr: *std.Io.Writer) !void {
    try stderr.print("{s} exceeded the ", .{@tagName(stream)});
    try Output.writeSize(max_size, stderr);
    try stderr.print(" size limit and the command was killed; raise {s} or pass --unlimited\n", .{limit.key});
}

const CompletedRun = struct {
    lock: Lock,
    status: Child.Status,
    directory: std.Io.Dir,
    path: []const u8,
    name: []const u8,
    options: command.Run,
};

/// Saves the status and prints the report. When another run has replaced this
/// one, the files belong to that run, so they are neither changed nor reported.
fn saveAndReport(io: std.Io, arena: std.mem.Allocator, run: CompletedRun, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !void {
    if (!try run.lock.isHeld(io, run.directory)) {
        try stderr.print("run '{s}' was replaced or removed while its command ran; its results were not saved\n", .{run.name});
        return;
    }

    (Output.Status{
        .exit_code = run.status.code,
        .timed_out = run.status.timed_out,
        .oversized = run.status.oversized,
        .duration = run.status.duration,
    }).save(io, run.directory) catch |err| {
        try stderr.print("failed to save the command's results: {s}\n", .{@errorName(err)});
        return;
    };
    const output = try Output.read(io, arena, run.directory, run.path, run.options.stdout, run.options.stderr);
    try output.writeReport(io, run.directory, run.options.style, stdout);
    try stdout.flush();
}

test {
    _ = Child;
    _ = dir;
    _ = shell;
    _ = limit;
    _ = @import("lock.zig");
    _ = append_file;
    _ = executable;
}
