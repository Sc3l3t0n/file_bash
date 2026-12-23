const std = @import("std");
const dir = @import("dir.zig");
const shell = @import("shell.zig");
const Child = @import("Child.zig");
const Output = @import("Output.zig");
const command = @import("command.zig");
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

    const cwd = dir.workingPath(parsed.cwd, environ);

    // The shell, working directory, and limit are checked before any file is
    // touched so an invalid one never overwrites a named run.
    const shell_command = shell.command(io, arena, environ, parsed.source, cwd) catch |err| switch (err) {
        error.MultiLineCmdCommand => {
            try stderr.writeAll("cmd.exe runs only the first line of a multi-line command; join the lines with && or set FILE_BASH_SHELL=pwsh\n");
            return 1;
        },
        error.UnsupportedCmdDirectory => {
            try stderr.print(
                "cmd.exe cannot run in the working directory '{s}'; use a path with a drive letter or set FILE_BASH_SHELL=pwsh\n",
                .{cwd orelse try std.process.currentPathAlloc(io, arena)},
            );
            return 1;
        },
        else => return err,
    };
    if (cwd) |path| {
        const opened = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| {
            try stderr.print("working directory '{s}' from '{s}': {s}\n", .{
                path,
                if (parsed.cwd != null) "-C" else "FILE_BASH_CWD",
                if (err == error.FileNotFound) "does not exist" else @errorName(err),
            });
            return 1;
        };
        opened.close(io);
    }
    const max_size: ?u64 = if (parsed.unlimited) null else limit.maxSize(environ) catch {
        try stderr.print(
            "invalid {s} '{s}'; use a positive integer with an optional K, M, or G suffix (for example, 256M)\n",
            .{ limit.key, environ.get(limit.key).? },
        );
        return 1;
    };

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
        .command = shell_command,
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

    try (Output.Status{
        .exit_code = status.code,
        .timed_out = status.timed_out,
        .oversized = status.oversized,
        .duration = status.duration,
    }).save(io, output_dir);
    const output = try Output.read(io, arena, output_dir, output_path, parsed.stdout, parsed.stderr);
    try output.writeReport(io, output_dir, parsed.style, stdout);

    return status.code;
}

test {
    _ = Child;
    _ = dir;
    _ = shell;
    _ = limit;
    _ = @import("lock.zig");
}
