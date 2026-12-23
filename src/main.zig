const std = @import("std");
const build_options = @import("build_options");
const command = @import("command.zig");
const dir = @import("dir.zig");
const shell = @import("shell.zig");
const run = @import("run.zig");
const last = @import("last.zig");
const print = @import("print.zig");
const clean = @import("clean.zig");
const instruction = @import("instruction.zig");

const usage =
    \\Usage: fb [run] [options] '<command>'
    \\       fb last [options]
    \\       fb print [options] <id>
    \\       fb clean
    \\       fb install|init|uninstall [agents|claude|codex|antigravity|custom <path>]
    \\       fb install|init --print
    \\
    \\Commands:
    \\  run        run a shell command and save stdout and stderr to files (default)
    \\  last       print saved output again without rerunning the command
    \\  print      print a saved run by ID without rerunning the command
    \\  clean      remove all saved output from the fb output directory
    \\  install    install fb instructions into a global agent file (alias: init);
    \\             --print writes them to stdout instead
    \\  uninstall  remove fb instructions from a global agent file
    \\
    \\Options:
    \\  -h, --help     show this help
    \\  -v, --version  print the version
    \\
    \\Use 'fb run --help' for run options and examples.
    \\
;

pub fn main(init: std.process.Init) void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const arena = init.arena.allocator();

    const code = dispatch(init.io, arena, init.minimal.args, init.environ_map, stdout, stderr) catch |err| {
        writeError(err, arena, init.environ_map, stderr) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };

    stdout.flush() catch |err| {
        stderr.print("failed to write command results to stdout: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };
    stderr.flush() catch {
        std.process.exit(1);
    };

    std.process.exit(code);
}

/// Explains a setup problem; any other error is an internal failure of fb, not of the user's command.
fn writeError(
    err: anyerror,
    arena: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    stderr: *std.Io.Writer,
) !void {
    switch (err) {
        error.UnknownShell, error.UnsupportedShell => |shell_error| try shell.writeError(shell_error, environ, stderr),
        error.TemporaryDirectoryMustBeAbsolute,
        error.TemporaryDirectoryNotFound,
        error.OutputDirectoryNotDirectory,
        error.OutputDirectoryNotAccessible,
        error.OutputDirectoryNotOwned,
        error.OutputDirectoryNotPrivate,
        error.HomeDirectoryNotFound,
        error.HomeDirectoryMustBeAbsolute,
        => |setup_error| try dir.writeSetupError(setup_error, arena, environ, stderr),
        else => try stderr.print("fb failed with an unexpected error: {s}\n", .{@errorName(err)}),
    }
}

fn dispatch(
    io: std.Io,
    arena: std.mem.Allocator,
    process_args: std.process.Args,
    environ: *const std.process.Environ.Map,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = command.parse((try process_args.toSlice(arena))[1..]) orelse {
        try stdout.writeAll(usage);
        return 0;
    };

    if (parsed.option) |option| {
        if (parsed.args.len > 0) {
            try stderr.writeAll(usage);
            return 2;
        }
        switch (option) {
            .help => try stdout.writeAll(usage),
            .version => try stdout.print("{s}\n", .{build_options.version}),
        }
        return 0;
    }

    return switch (parsed.command) {
        .run => run.execute(io, arena, parsed.args, environ, stdout, stderr),
        .last => last.execute(io, arena, parsed.args, environ, stdout, stderr),
        .print => print.execute(io, arena, parsed.args, environ, stdout, stderr),
        .clean => clean.execute(io, arena, parsed.args, environ, stdout, stderr),
        .install => instruction.execute(io, arena, .install, parsed.args, environ, stdout, stderr),
        .uninstall => instruction.execute(io, arena, .uninstall, parsed.args, environ, stdout, stderr),
    };
}

test {
    _ = run;
    _ = command;
    _ = clean;
    _ = last;
    _ = print;
    _ = instruction;
}
