const std = @import("std");
const dir = @import("dir.zig");
const shell = @import("shell.zig");
const Child = @import("Child.zig");
const Output = @import("Output.zig");
const command = @import("command.zig");
const interrupt = @import("interrupt.zig");
const last = @import("last.zig");
const limit = @import("limit.zig");
const Lock = @import("lock.zig").Lock;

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

    // From here a signal must not end fb before the lock is removed.
    interrupt.install();
    defer interrupt.uninstall();

    // A leftover lock means the previous run of this name has not finished.
    if (parsed.name != null and !parsed.overwrite) {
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
            .acquired => {},
            .conflict => |held| {
                try held.writeConflict(io, name, stderr);
                return 1;
            },
        }
    } else try Lock.write(io, output_dir);
    defer Lock.remove(io, output_dir) catch {};

    try Output.Status.clear(io, output_dir);
    try output_dir.writeFile(io, .{ .sub_path = Output.command_filename, .data = parsed.source });
    const stdout_file = try output_dir.createFile(io, "stdout", .{});
    defer stdout_file.close(io);
    const stderr_file = try output_dir.createFile(io, "stderr", .{});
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

    last.remember(io, parent_dir, name) catch |err| {
        // The shell has started; reap it even if saving the pointer fails.
        _ = child.wait(io) catch {};
        return err;
    };

    const status = try child.wait(io);
    if (status.timed_out) {
        try stderr.print("command timed out after {f} and was killed\n", .{parsed.timeout.?});
    }
    if (status.oversized) |stream| {
        try stderr.print("{s} exceeded the ", .{@tagName(stream)});
        try Output.writeSize(max_size.?, stderr);
        try stderr.print(" size limit and the command was killed; raise {s} or pass --unlimited\n", .{limit.key});
    }
    if (status.interrupted) |signal| {
        try stderr.print("command was stopped because fb received {s}\n", .{@tagName(signal)});
    }

    try (Output.Status{
        .exit_code = status.code,
        .timed_out = status.timed_out,
        .oversized = status.oversized,
        .duration = status.duration,
    }).save(io, output_dir);

    // Writing the report blocks while nothing reads it, so a signal has to end fb.
    var exit_on_signal = try io.concurrent(exitOnSignal, .{ io, output_dir });
    defer exit_on_signal.cancel(io);

    const output = try Output.read(io, arena, output_dir, output_path, parsed.stdout, parsed.stderr);
    output.writeReport(io, output_dir, parsed.style, stdout) catch |err| {
        if (status.interrupted == null) return err;
    };

    if (status.interrupted) |signal| {
        // Ctrl-C or a closed terminal may also end whatever reads the report;
        // the exit code still names the signal.
        stdout.flush() catch {};
        stderr.flush() catch {};
        exit_on_signal.cancel(io);
        exitForSignal(io, output_dir, signal);
    }

    return status.code;
}

/// Ends fb once it receives a signal; returns when canceled.
fn exitOnSignal(io: std.Io, output_dir: std.Io.Dir) void {
    interrupt.wait(io);
    const signal = interrupt.take() orelse return;
    // The run may end at the same time and cancel this task.
    _ = io.swapCancelProtection(.blocked);
    exitForSignal(io, output_dir, signal);
}

/// Removes the lock and exits with the code for the signal.
fn exitForSignal(io: std.Io, output_dir: std.Io.Dir, signal: interrupt.Signal) noreturn {
    Lock.remove(io, output_dir) catch {};
    std.process.exit(signal.exitCode());
}

test {
    _ = Child;
    _ = dir;
    _ = shell;
    _ = limit;
    _ = @import("lock.zig");
}
