const std = @import("std");
const builtin = @import("builtin");
const Output = @import("Output.zig");
const interrupt = @import("interrupt.zig");

const windows = std.os.windows;

const Child = @This();

process: std.process.Child,
/// Job holding a bounded command and its descendants on Windows, so a kill
/// reaches the whole command tree; null for an unbounded run.
job: Job,
/// Whether the command has a timeout or a size limit and so its own process
/// group or job.
bounded: bool,
timeout: ?std.Io.Duration,
max_size: ?u64,
/// Borrowed file receiving the command's stdout; measured while the command runs.
stdout: std.Io.File,
/// Borrowed file receiving the command's stderr; measured while the command runs.
stderr: std.Io.File,
/// Monotonic time taken right after the process started.
started: std.Io.Timestamp,

pub const Options = struct {
    argv: []const []const u8,
    /// Borrowed directory handle; the caller retains ownership.
    cwd: ?std.Io.Dir = null,
    /// Inherited by the child after the non-interactive overrides are applied.
    environ: *const std.process.Environ.Map,
    stdout: std.Io.File,
    stderr: std.Io.File,
    /// Kills the command once the duration elapses; unbounded when null.
    timeout: ?std.Io.Duration,
    /// Kills the command once either output file exceeds this many bytes; unbounded when null.
    max_size: ?u64,
};

/// Spawns the command with its output streams redirected to the given files.
/// The child environment is allocated in `arena`.
pub fn spawn(io: std.Io, arena: std.mem.Allocator, options: Options) !Child {
    var environ = try nonInteractive(arena, options.environ);
    const bounded = options.timeout != null or options.max_size != null;
    const job: Job = if (builtin.os.tag == .windows and bounded) try createJob() else null;
    errdefer closeJob(job);
    // Ends the command when fb is stopped, because that closes the job.
    if (job) |handle| try setKillOnClose(handle, true);

    var process = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = if (options.cwd) |cwd| .{ .dir = cwd } else .inherit,
        .environ_map = &environ,
        .stdout = .{ .file = options.stdout },
        .stderr = .{ .file = options.stderr },
        // The null device gives commands that read stdin end-of-file.
        .stdin = .ignore,
        // A bounded run leads its own process group so a kill reaches the
        // whole command tree; without a bound, the terminal's signals keep
        // reaching the child.
        .pgid = if (builtin.os.tag == .windows or !bounded) null else 0,
        // On Windows the command joins its job before it can start descendants.
        .start_suspended = job != null,
    });
    if (job) |handle| try joinJob(io, handle, &process);

    return .{
        .process = process,
        .job = job,
        .bounded = bounded,
        .timeout = options.timeout,
        .max_size = options.max_size,
        .stdout = options.stdout,
        .stderr = options.stderr,
        .started = clock.now(io),
    };
}

/// Measures how long the command ran; unaffected by wall-clock adjustments.
const clock: std.Io.Clock = .awake;

/// How often the output files are measured against the size limit.
const poll_interval: std.Io.Duration = .fromMilliseconds(20);

pub const Status = struct {
    code: u8,
    timed_out: bool = false,
    /// The stream whose file outgrew the size limit, when the command was killed for it.
    oversized: ?Output.StreamType = null,
    /// The signal to fb that ended the command.
    interrupted: ?interrupt.Signal = null,
    /// Time from spawn until the child was reaped.
    duration: std.Io.Duration = .zero,

    /// Exit codes reported when fb kills the command.
    pub const KillCode = enum(u8) {
        /// Matches the exit code `timeout(1)` reports for an expired command.
        timeout = 124,
        /// Matches the code a shell reports for `SIGXFSZ`, the file size limit signal.
        oversized = 153,
    };

    fn fromTerm(term: std.process.Child.Term) Status {
        return .{
            .code = switch (term) {
                .exited => |code| code,
                .signal, .stopped => |signal| @intCast(@min(255, 128 + @as(u32, @backingInt(signal)))),
                .unknown => 1,
            },
        };
    }

    fn fromStop(reason: StopReason) Status {
        return switch (reason) {
            .timeout => .{ .code = @backingInt(KillCode.timeout), .timed_out = true },
            .oversized => |stream| .{ .code = @backingInt(KillCode.oversized), .oversized = stream },
            .interrupted => |signal| .{ .code = signal.exitCode(), .interrupted = signal },
        };
    }
};

/// Why fb ended the command, or asked an unbounded one to end.
const StopReason = union(enum) {
    timeout,
    oversized: Output.StreamType,
    interrupted: interrupt.Signal,
};

/// Waits for the command, terminating it when its timeout elapses, an output
/// file outgrows the size limit, or fb receives a signal first. The child is
/// reaped in any case. An unbounded command shares fb's process group, so the
/// terminal's SIGINT reaches it directly; SIGHUP and SIGTERM are passed on to
/// it, and it decides when to end. Call once per spawned child.
pub fn wait(child: *Child, io: std.Io) !Status {
    defer closeJob(child.job);

    var status = try child.waitForEnd(io);
    status.duration = child.started.durationTo(clock.now(io));
    // Background processes may outlive a command that finished.
    if (child.job) |job| try setKillOnClose(job, false);

    return status;
}

const Waited = std.process.Child.WaitError!std.process.Child.Term;

const Event = union(enum) {
    finished: Waited,
    expired: std.Io.Cancelable!void,
    oversized: std.Io.File.LengthError!?Output.StreamType,
    interrupted: void,
};

fn waitProcess(io: std.Io, process: *std.process.Child) Waited {
    return process.wait(io);
}

fn expire(io: std.Io, timeout: std.Io.Duration) std.Io.Cancelable!void {
    return io.sleep(timeout, .awake);
}

/// Polls both files until one exceeds `max_size` and names it. Cancellation
/// ends here with null; it only happens once the select no longer awaits.
fn watchSize(
    io: std.Io,
    stdout: std.Io.File,
    stderr: std.Io.File,
    max_size: u64,
) std.Io.File.LengthError!?Output.StreamType {
    const files = [_]std.Io.File{ stdout, stderr };
    const names = [_]Output.StreamType{ .stdout, .stderr };

    while (true) {
        io.sleep(poll_interval, .awake) catch return null;
        for (files, names) |file, name| {
            // The files are write-only; on Windows a full stat needs read access.
            if (try file.length(io) > max_size) return name;
        }
    }
}

/// What `terminate` kills: the process group of a bounded command, the process
/// of an unbounded one, or the job on Windows, where an unbounded command has
/// none. Only valid until the child is waited on, which clears its identifier.
fn killTarget(child: *const Child) ?std.process.Child.Id {
    if (builtin.os.tag == .windows) return child.job;

    const id = child.process.id.?;
    return if (child.bounded) -id else id;
}

fn waitForEnd(child: *Child, io: std.Io) !Status {
    // Taken before the wait starts, because only the pending wait may reap the child.
    const target = child.killTarget();

    var events: [4]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &events);
    defer select.cancelDiscard();
    // A command left running after an error would outlive fb and keep its
    // inherited output handles open.
    errdefer if (target) |id| terminate(id) catch {};

    try select.concurrent(.finished, waitProcess, .{ io, &child.process });
    // Asynchronous tasks may run inline and would block here for the whole timeout.
    if (child.timeout) |timeout| try select.concurrent(.expired, expire, .{ io, timeout });
    if (child.max_size) |max_size| {
        try select.concurrent(.oversized, watchSize, .{ io, child.stdout, child.stderr, max_size });
    }
    try select.concurrent(.interrupted, interrupt.wait, .{io});

    // Several reasons may arise before the reap completes; only the first one counts.
    var first: ?StopReason = null;
    while (true) {
        const reason: StopReason = switch (try select.await()) {
            .finished => |result| {
                const term = try result;
                // A signal received just before the command ended counts too.
                if (first == null) if (interrupt.take()) |signal| {
                    first = .{ .interrupted = signal };
                };
                const stop = first orelse return .fromTerm(term);
                return if (stop != .interrupted and endedItself(term)) .fromTerm(term) else .fromStop(stop);
            },
            .expired => |result| expired: {
                try result;
                break :expired .timeout;
            },
            .oversized => |result| .{ .oversized = (try result) orelse continue },
            .interrupted => .{ .interrupted = interrupt.take() orelse continue },
        };

        if (!child.bounded) {
            try forward(target.?, reason.interrupted);
            // Later signals reach the command too.
            try select.concurrent(.interrupted, interrupt.wait, .{io});
        } else if (first == null) try terminate(target.?);
        if (first == null) first = reason;
    }
}

/// Whether the command exited before the kill reached it. Windows does not
/// tell how a process ended.
fn endedItself(term: std.process.Child.Term) bool {
    if (builtin.os.tag == .windows) return false;

    return switch (term) {
        .signal => |signal| signal != .KILL,
        else => true,
    };
}

const Override = struct { key: []const u8, value: []const u8 };

/// Nothing is attached to a terminal and no prompt can be answered, so tell
/// commands that up front instead of letting them wait for input or emit
/// escape sequences into the output files.
const shared_overrides = [_]Override{
    .{ .key = "NO_COLOR", .value = "1" },
    .{ .key = "CLICOLOR", .value = "0" },
    .{ .key = "GIT_TERMINAL_PROMPT", .value = "0" },
};

const unix_overrides = shared_overrides ++ [_]Override{
    .{ .key = "TERM", .value = "dumb" },
    .{ .key = "PAGER", .value = "cat" },
    .{ .key = "GIT_PAGER", .value = "cat" },
};

const linux_overrides = unix_overrides ++ [_]Override{
    .{ .key = "DEBIAN_FRONTEND", .value = "noninteractive" },
};

const overrides: []const Override = switch (builtin.os.tag) {
    .linux => &linux_overrides,
    .macos => &unix_overrides,
    // `cmd.exe` and PowerShell have no `TERM` or pager conventions.
    .windows => &shared_overrides,
    else => &shared_overrides,
};

/// Copies `parent` and applies the overrides, which always win over inherited
/// values.
fn nonInteractive(
    arena: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var map = try parent.clone(arena);
    for (overrides) |override| try map.put(override.key, override.value);

    return map;
}

/// Exit code reported for a command that fb terminated on Windows.
const terminated_exit_code: windows.UINT = 1;

/// Requests immediate termination of a `killTarget` without reaping the child.
/// A process group or job takes the child's descendants with it.
fn terminate(target: std.process.Child.Id) !void {
    if (builtin.os.tag != .windows) return sendSignal(target, .KILL);

    if (!job_api.TerminateJobObject(target, terminated_exit_code).toBool()) {
        return windows.unexpectedError(windows.GetLastError());
    }
}

/// Passes a signal fb received on to an unbounded command. The terminal sends
/// SIGINT to the command as well, and many tools abort their cleanup when they
/// get a second one, so SIGINT is not sent again.
fn forward(target: std.process.Child.Id, signal: interrupt.Signal) !void {
    if (builtin.os.tag == .windows) unreachable; // Nothing is recorded there.

    if (signal != .SIGINT) try sendSignal(target, signal.toPosix());
}

/// Signals a process or group; one that already ended is not an error.
fn sendSignal(target: std.posix.pid_t, signal: std.posix.SIG) !void {
    std.posix.kill(target, signal) catch |err| switch (err) {
        // The child was reaped after exiting on its own.
        error.ProcessNotFound => {},
        // macOS reports this for a group whose processes have all exited but
        // are not all reaped. Elsewhere the command really cannot be signalled.
        error.PermissionDenied => if (builtin.os.tag != .macos) return err,
        else => return err,
    };
}

const Job = ?windows.HANDLE;

/// Job object functions that `std.os.windows` does not declare.
const job_api = struct {
    extern "kernel32" fn CreateJobObjectW(
        lpJobAttributes: ?*windows.SECURITY_ATTRIBUTES,
        lpName: ?[*:0]const u16,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(
        hJob: windows.HANDLE,
        hProcess: windows.HANDLE,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(
        hJob: windows.HANDLE,
        uExitCode: windows.UINT,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetInformationJobObject(
        hJob: windows.HANDLE,
        JobObjectInformationClass: c_int,
        lpJobObjectInformation: *const anyopaque,
        cbJobObjectInformationLength: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;

    /// Information class of `ExtendedLimitInformation`.
    const extended_limit_information: c_int = 9;
    /// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`
    const kill_on_job_close: windows.DWORD = 0x2000;

    /// `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`
    const ExtendedLimitInformation = extern struct {
        BasicLimitInformation: extern struct {
            PerProcessUserTimeLimit: windows.LARGE_INTEGER,
            PerJobUserTimeLimit: windows.LARGE_INTEGER,
            LimitFlags: windows.DWORD,
            MinimumWorkingSetSize: windows.SIZE_T,
            MaximumWorkingSetSize: windows.SIZE_T,
            ActiveProcessLimit: windows.DWORD,
            Affinity: windows.ULONG_PTR,
            PriorityClass: windows.DWORD,
            SchedulingClass: windows.DWORD,
        },
        /// `IO_COUNTERS`
        IoInfo: [6]windows.ULONGLONG,
        ProcessMemoryLimit: windows.SIZE_T,
        JobMemoryLimit: windows.SIZE_T,
        PeakProcessMemoryUsed: windows.SIZE_T,
        PeakJobMemoryUsed: windows.SIZE_T,
    };
};

fn createJob() !windows.HANDLE {
    return job_api.CreateJobObjectW(null, null) orelse windows.unexpectedError(windows.GetLastError());
}

/// Sets whether closing the last job handle, which also happens when fb ends,
/// kills the processes in the job. The job has no other limits.
fn setKillOnClose(job: windows.HANDLE, kill_on_close: bool) !void {
    if (builtin.os.tag != .windows) return;

    var limits = std.mem.zeroes(job_api.ExtendedLimitInformation);
    if (kill_on_close) limits.BasicLimitInformation.LimitFlags = job_api.kill_on_job_close;

    if (!job_api.SetInformationJobObject(
        job,
        job_api.extended_limit_information,
        &limits,
        @sizeOf(job_api.ExtendedLimitInformation),
    ).toBool()) return windows.unexpectedError(windows.GetLastError());
}

/// Assigns the suspended process to the job and resumes it. A process that
/// cannot join is killed and reaped, because fb could not stop its descendants.
fn joinJob(io: std.Io, job: windows.HANDLE, process: *std.process.Child) !void {
    if (!job_api.AssignProcessToJobObject(job, process.id.?).toBool()) {
        const err = windows.GetLastError();
        process.kill(io);
        return windows.unexpectedError(err);
    }
    switch (windows.ntdll.NtResumeThread(process.thread_handle, null)) {
        .SUCCESS => {},
        else => |status| {
            process.kill(io);
            return windows.unexpectedStatus(status);
        },
    }
}

fn closeJob(job: Job) void {
    if (builtin.os.tag != .windows) return;
    if (job) |handle| windows.CloseHandle(handle);
}

test "child environment is non-interactive" {
    const t = std.testing;
    var parent: std.process.Environ.Map = .init(t.allocator);
    defer parent.deinit();

    try parent.put("PATH", "/usr/bin");
    try parent.put("NO_COLOR", "0");

    var child_environ = try nonInteractive(t.allocator, &parent);
    defer child_environ.deinit();

    try t.expectEqualStrings("/usr/bin", child_environ.get("PATH").?);
    // Only `PATH` is inherited; `NO_COLOR` is replaced rather than duplicated.
    try t.expectEqual(overrides.len + 1, child_environ.count());
    for (overrides) |override| {
        try t.expectEqualStrings(override.value, child_environ.get(override.key).?);
    }
}

test "child reads end-of-file from standard input" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stdout = try tmp.dir.createFile(io, "stdout", .{});
    defer stdout.close(io);
    const stderr = try tmp.dir.createFile(io, "stderr", .{});
    defer stderr.close(io);
    const environ: std.process.Environ.Map = .init(arena);

    // `read` reports a bad descriptor on stderr when stdin is closed.
    var child = try spawn(io, arena, .{
        .argv = &.{ "/bin/sh", "-c", "read -r line" },
        .environ = &environ,
        .stdout = stdout,
        .stderr = stderr,
        .timeout = null,
        .max_size = null,
    });
    const status = try child.wait(io);

    try t.expectEqual(1, status.code);
    try t.expectEqual(0, (try stderr.stat(io)).size);
}

/// Runs `source` with `sh` in the POSIX tests, discarding its output.
fn spawnForTest(io: std.Io, arena: std.mem.Allocator, directory: std.Io.Dir, source: []const u8, timeout: std.Io.Duration) !Child {
    const output = try directory.createFile(io, "output", .{});
    const environ: std.process.Environ.Map = .init(arena);

    return spawn(io, arena, .{
        .argv = &.{ "/bin/sh", "-c", source },
        .environ = &environ,
        .stdout = output,
        .stderr = output,
        .timeout = timeout,
        .max_size = null,
    });
}

test "a finished command does not wait for its timeout without spare CPUs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();

    // The limit a machine with one CPU gets.
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    var child = try spawnForTest(io, arena_state.allocator(), tmp.dir, "exit 3", .fromSeconds(5));
    defer child.stdout.close(io);
    const status = try child.wait(io);

    try t.expectEqual(3, status.code);
    try t.expect(!status.timed_out);
    try t.expect(status.duration.toSeconds() < 5);
}

test "terminating a command that was already reaped succeeds" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();

    var child = try spawnForTest(io, arena_state.allocator(), tmp.dir, "exit 3", .fromSeconds(5));
    defer child.stdout.close(io);
    const target = child.killTarget().?;
    try t.expectEqual(3, (try child.wait(io)).code);

    try terminate(target);
}
