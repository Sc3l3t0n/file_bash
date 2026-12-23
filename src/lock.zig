//! Marks a run directory as in use while its command runs, so a named rerun
//! can warn before it overwrites output that may still be written to.
const std = @import("std");

pub const filename = "lock";

/// Wall-clock start time; the first line of the lock file stores it as decimal Unix seconds.
const clock: std.Io.Clock = .real;

/// Written when a run starts and removed when it finishes. A lock left behind
/// means the command is still running or `fb` was killed before it could finish.
pub const Lock = struct {
    /// Unix seconds when the run started.
    started: i64,
    /// Random value on the second line that tells this run from one that
    /// replaced it; null for locks written before fb stored it.
    token: ?u128 = null,

    /// Fits the longest start time, a token in hexadecimal, and two CRLF line endings.
    const max_size = 20 + 32 + 4;

    fn init(io: std.Io) Lock {
        var token: [16]u8 = undefined;
        io.random(&token);
        return .{ .started = clock.now(io).toSeconds(), .token = @bitCast(token) };
    }

    /// Returns the lock in `directory`, or null when no run holds it.
    pub fn read(io: std.Io, directory: std.Io.Dir) !?Lock {
        const file = directory.openFile(io, filename, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(io);

        var bytes: [max_size + 1]u8 = undefined;
        const length = try file.readPositionalAll(io, &bytes, 0);
        if (length > max_size) return error.InvalidRunLock;

        const text = std.mem.trimEnd(u8, bytes[0..length], "\r\n");
        const started, const token = std.mem.cutScalar(u8, text, '\n') orelse .{ text, null };

        return .{
            .started = std.fmt.parseInt(i64, std.mem.trimEnd(u8, started, "\r"), 10) catch return error.InvalidRunLock,
            .token = if (token) |digits| std.fmt.parseInt(u128, digits, 16) catch return error.InvalidRunLock else null,
        };
    }

    /// Reports whether `directory` still holds this lock, rather than none or
    /// that of a run which replaced this one.
    pub fn isHeld(lock: Lock, io: std.Io, directory: std.Io.Dir) !bool {
        const current = read(io, directory) catch |err| switch (err) {
            error.InvalidRunLock => return false,
            else => return err,
        } orelse return false;

        return std.meta.eql(lock, current);
    }

    /// Time since the run started; zero when the lock was written in the future.
    pub fn elapsed(lock: Lock, io: std.Io) std.Io.Duration {
        return .fromSeconds(@max(clock.now(io).toSeconds() - lock.started, 0));
    }

    /// Locks `directory` for a new run; replaces any stale lock.
    pub fn write(io: std.Io, directory: std.Io.Dir) !Lock {
        const lock: Lock = .init(io);
        var file = try directory.createFileAtomic(io, filename, .{ .replace = true });
        defer file.deinit(io);

        try lock.writeTo(io, file.file);
        try file.replace(io);

        return lock;
    }

    pub const Acquisition = union(enum) {
        acquired: Lock,
        /// Another run holds the lock; it was left in place.
        conflict: Lock,
    };

    /// Locks `directory` for a new run unless another run holds the lock.
    /// The lock appears with its content in one step and never replaces an
    /// existing one, so exactly one of several concurrent runs acquires it.
    pub fn acquire(io: std.Io, directory: std.Io.Dir) !Acquisition {
        const lock: Lock = .init(io);
        var file = try directory.createFileAtomic(io, filename, .{ .replace = false });
        defer file.deinit(io);

        try lock.writeTo(io, file.file);
        while (true) {
            file.link(io) catch |err| switch (err) {
                // A lock removed before it could be read belonged to a run
                // that has finished, so try again.
                error.PathAlreadyExists => if (try read(io, directory)) |held| return .{ .conflict = held } else continue,
                else => return err,
            };
            return .{ .acquired = lock };
        }
    }

    fn writeTo(lock: Lock, io: std.Io, file: std.Io.File) !void {
        var bytes: [max_size]u8 = undefined;
        const text = try std.fmt.bufPrint(&bytes, "{d}\n{x:0>32}\n", .{ lock.started, lock.token.? });
        try file.writeStreamingAll(io, text);
    }

    /// Removes the lock unless another run has replaced it.
    pub fn remove(lock: Lock, io: std.Io, directory: std.Io.Dir) !void {
        if (!try lock.isHeld(io, directory)) return;
        directory.deleteFile(io, filename) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// Explains why the named run was refused and how to force it.
    pub fn writeConflict(lock: Lock, io: std.Io, name: []const u8, out: *std.Io.Writer) !void {
        try lock.writeConflictAt(clock.now(io).toSeconds(), name, out);
    }

    fn writeConflictAt(lock: Lock, now: i64, name: []const u8, out: *std.Io.Writer) !void {
        try out.print("run '{s}' may still be running; its lock file was written ", .{name});
        if (now == lock.started) {
            try out.writeAll("less than a second ago");
        } else if (now > lock.started) {
            try out.print("{f} ago", .{std.Io.Duration.fromSeconds(now - lock.started)});
        } else {
            try out.print("{f} in the future", .{std.Io.Duration.fromSeconds(lock.started - now)});
        }
        try out.writeAll(" (");
        try writeUtc(lock.started, out);
        try out.writeAll(")\n");
        try out.writeAll("wait for it to finish, or pass --overwrite only once you are sure the lock is stale (fb was killed or the process is gone)\n");
    }
};

/// Writes `YYYY-MM-DD HH:MM:SS UTC`; times before 1970 print the raw Unix seconds.
fn writeUtc(seconds: i64, out: *std.Io.Writer) !void {
    if (seconds < 0) return out.print("Unix {d}", .{seconds});

    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();

    try out.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

test "lock round trip, removal, and invalid content" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try t.expectEqual(null, try Lock.read(io, tmp.dir));

    const lock = try Lock.write(io, tmp.dir);
    try t.expectEqual(lock, (try Lock.read(io, tmp.dir)).?);
    try t.expect(try lock.isHeld(io, tmp.dir));
    const now = clock.now(io).toSeconds();
    try t.expect(lock.started <= now and lock.started + 60 > now);

    try lock.remove(io, tmp.dir);
    try t.expectEqual(null, try Lock.read(io, tmp.dir));
    try t.expect(!try lock.isHeld(io, tmp.dir));
    try lock.remove(io, tmp.dir);

    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "soon\n" });
    try t.expectError(error.InvalidRunLock, Lock.read(io, tmp.dir));

    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "1700000000\r\n" });
    try t.expectEqual(Lock{ .started = 1700000000 }, (try Lock.read(io, tmp.dir)).?);

    for ([_][]const u8{ "1700000000\nsoon\n", "1700000000\n\n1\n", "1700000000\n000000000000000000000000000000000000000000000000000000000001\n" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = data });
        try t.expectError(error.InvalidRunLock, Lock.read(io, tmp.dir));
    }
}

test "a replaced lock is no longer held and stays in place" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const replaced = try Lock.write(io, tmp.dir);
    const current = try Lock.write(io, tmp.dir);
    try t.expect(!try replaced.isHeld(io, tmp.dir));
    try replaced.remove(io, tmp.dir);
    try t.expect(try current.isHeld(io, tmp.dir));

    // An older fb replaced the lock within the same second.
    var bytes: [24]u8 = undefined;
    const old_format = try std.fmt.bufPrint(&bytes, "{d}\n", .{current.started});
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = old_format });
    try t.expect(!try current.isHeld(io, tmp.dir));
}

test "acquire takes a free lock and leaves a held one unchanged" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const lock = (try Lock.acquire(io, tmp.dir)).acquired;
    try t.expectEqual(lock, (try Lock.read(io, tmp.dir)).?);
    const now = clock.now(io).toSeconds();
    try t.expect(lock.started <= now and lock.started + 60 > now);

    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "1700000000\n" });
    try t.expectEqual(Lock.Acquisition{ .conflict = .{ .started = 1700000000 } }, try Lock.acquire(io, tmp.dir));
    var bytes: [24]u8 = undefined;
    try t.expectEqualStrings("1700000000\n", try tmp.dir.readFile(io, filename, &bytes));

    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "soon\n" });
    try t.expectError(error.InvalidRunLock, Lock.acquire(io, tmp.dir));
    try t.expectEqualStrings("soon\n", try tmp.dir.readFile(io, filename, &bytes));
}

test "conflict message reports elapsed time, UTC date, and the overwrite flag" {
    const t = std.testing;
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    const lock: Lock = .{ .started = 1757584800 };
    try lock.writeConflictAt(1757584800 + 133, "build", &out.writer);
    try t.expectEqualStrings(
        "run 'build' may still be running; its lock file was written 2m13s ago (2025-09-11 10:00:00 UTC)\n" ++
            "wait for it to finish, or pass --overwrite only once you are sure the lock is stale (fb was killed or the process is gone)\n",
        out.written(),
    );

    out.clearRetainingCapacity();
    try lock.writeConflictAt(1757584800, "build", &out.writer);
    try t.expect(std.mem.startsWith(u8, out.written(), "run 'build' may still be running; its lock file was written less than a second ago ("));

    out.clearRetainingCapacity();
    try lock.writeConflictAt(1757584800 - 5, "build", &out.writer);
    try t.expect(std.mem.indexOf(u8, out.written(), "5s in the future") != null);
}
