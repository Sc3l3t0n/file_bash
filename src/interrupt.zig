//! Records the signals that ask fb to stop, so a run can end its command, save
//! its status, and release its lock before fb exits. Windows has no such
//! signals; there nothing is ever recorded and closing the job ends the command.
const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

const supported = builtin.os.tag != .windows;

/// The recorded signals with the numbers Linux and macOS share.
pub const Signal = enum(u5) {
    SIGHUP = 1,
    SIGINT = 2,
    SIGTERM = 15,

    /// Matches the code a shell reports for a command killed by the signal.
    pub fn exitCode(signal: Signal) u8 {
        return 128 + @as(u8, @backingInt(signal));
    }

    pub fn toPosix(signal: Signal) posix.SIG {
        return @fromBackingInt(@backingInt(signal));
    }

    fn mask(signal: Signal) u32 {
        return @as(u32, 1) << @backingInt(signal);
    }
};

/// How often `wait` looks for a recorded signal.
const poll_interval: std.Io.Duration = .fromMilliseconds(20);

/// One bit per signal received and not yet returned by `take`.
var received: std.atomic.Value(u32) = .init(0);

/// Records signals from now on instead of letting them end fb. A signal that
/// was ignored when fb started, as under `nohup`, stays ignored. Commands
/// started later get the default action back because `exec` resets handlers.
pub fn install() void {
    if (supported) setHandler(record);
}

/// Lets signals end fb again.
pub fn uninstall() void {
    if (supported) setHandler(posix.SIG.DFL);
}

/// Returns once a signal is recorded; at once when canceled or on Windows.
pub fn wait(io: std.Io) void {
    if (!supported) return;

    while (received.load(.monotonic) == 0) io.sleep(poll_interval, .awake) catch return;
}

/// Removes and returns a recorded signal.
pub fn take() ?Signal {
    for (std.enums.values(Signal)) |signal| {
        if (received.fetchAnd(~signal.mask(), .monotonic) & signal.mask() != 0) return signal;
    }
    return null;
}

fn setHandler(handler: ?posix.Sigaction.handler_fn) void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    for (std.enums.values(Signal)) |recorded| {
        const signal = recorded.toPosix();
        var current: posix.Sigaction = undefined;
        posix.sigaction(signal, null, &current);
        if (current.handler.handler != posix.SIG.IGN) posix.sigaction(signal, &action, null);
    }
}

fn record(signal: posix.SIG) callconv(.c) void {
    _ = received.fetchOr(@as(Signal, @fromBackingInt(@intCast(@backingInt(signal)))).mask(), .monotonic);
}
