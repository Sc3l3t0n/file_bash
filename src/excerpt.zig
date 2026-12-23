//! Prints the first or last lines of an output file, up to a fixed size.
const std = @import("std");

pub const Excerpt = struct {
    head: ?u32 = null,
    tail: ?u32 = null,

    pub fn isEmpty(excerpt: Excerpt) bool {
        return excerpt.head == null and excerpt.tail == null;
    }
};

/// Cap on the content of one head or tail; the output file holds the rest.
pub const max_size = 32 * 1024;

/// The part of the requested lines that fits the cap.
pub const Section = struct {
    /// Points into the buffer passed to `head` or `tail`.
    bytes: []const u8,
    /// How many bytes of the requested lines were cut off.
    omitted: u64,

    /// Writes the content, ending it with a newline unless it is empty.
    pub fn write(section: Section, out: *std.Io.Writer) !void {
        try out.writeAll(section.bytes);
        if (section.bytes.len > 0 and section.bytes[section.bytes.len - 1] != '\n') try out.writeByte('\n');
    }
};

/// Writes the requested head and tail of the first `size` bytes of `file`,
/// each under a labeled marker.
pub fn write(io: std.Io, file: std.Io.File, size: u64, excerpt: Excerpt, label: []const u8, out: *std.Io.Writer) !void {
    var buffer: [max_size]u8 = undefined;
    inline for (.{ "head", "tail" }) |kind| {
        if (@field(excerpt, kind)) |count| {
            const section: Section = try @field(@This(), kind)(io, file, size, count, &buffer);
            try out.print("\n>>> {s} " ++ kind ++ " {d}", .{ label, count });
            if (section.omitted > 0) try out.print(" (truncated, {d} bytes omitted)", .{section.omitted});
            try out.writeByte('\n');
            try section.write(out);
            try out.writeAll("<<<\n");
        }
    }
}

/// Reads the first `count` lines, keeping their first bytes if they exceed the cap.
pub fn head(io: std.Io, file: std.Io.File, size: u64, count: u32, buffer: *[max_size]u8) !Section {
    var end: u64 = 0;
    var remaining = count;
    scan: while (end < size) {
        const read = try file.readPositionalAll(io, buffer[0..@intCast(@min(size - end, max_size))], end);
        if (read == 0) break;

        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buffer[0..read], index, '\n')) |newline| {
            index = newline + 1;
            remaining -= 1;
            if (remaining == 0) {
                end += index;
                break :scan;
            }
        }
        end += read;
    }

    const read = try file.readPositionalAll(io, buffer[0..@intCast(@min(end, max_size))], 0);
    // A short read means a running command truncated the file and nothing follows.
    if (end <= max_size or read < max_size) return .{ .bytes = buffer[0..read], .omitted = 0 };

    const bytes = withoutPartialLastCharacter(buffer[0..read]);
    return .{ .bytes = bytes, .omitted = end - bytes.len };
}

/// Reads the last `count` lines, keeping their last bytes if they exceed the cap.
pub fn tail(io: std.Io, file: std.Io.File, size: u64, count: u32, buffer: *[max_size]u8) !Section {
    // Scan backwards for the newline preceding the last `count` lines. A final
    // newline only terminates the last line and is not counted.
    var end = size;
    var offset = size;
    var remaining = count;
    var start: u64 = 0;
    scan: while (offset > 0) {
        const length: usize = @intCast(@min(offset, max_size));
        offset -= length;
        const read = try file.readPositionalAll(io, buffer[0..length], offset);
        if (read < length) {
            // A running command truncated the file, so its lines end here instead.
            end = offset + read;
            remaining = count;
        }

        var index = read;
        while (index > 0) {
            index -= 1;
            if (buffer[index] != '\n') continue;
            if (offset + index + 1 == end) continue;
            remaining -= 1;
            if (remaining == 0) {
                start = offset + index + 1;
                break :scan;
            }
        }
    }

    const cut = @max(start, end -| max_size);
    const read = try file.readPositionalAll(io, buffer[0..@intCast(end - cut)], cut);
    if (cut == start) return .{ .bytes = buffer[0..read], .omitted = 0 };

    const bytes = withoutPartialFirstCharacter(buffer[0..read]);
    return .{ .bytes = bytes, .omitted = cut - start + (read - bytes.len) };
}

/// Drops a UTF-8 character at the end of `bytes` whose remaining bytes were cut off.
fn withoutPartialLastCharacter(bytes: []const u8) []const u8 {
    for (1..4) |length| {
        if (length > bytes.len) break;
        const start = bytes.len - length;
        if (isContinuation(bytes[start])) continue;
        const expected = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return bytes;
        return if (expected > length) bytes[0..start] else bytes;
    }
    return bytes;
}

/// Drops the bytes at the start of `bytes` that continue a character cut off before them.
fn withoutPartialFirstCharacter(bytes: []const u8) []const u8 {
    var start: usize = 0;
    while (start < @min(bytes.len, 3) and isContinuation(bytes[start])) start += 1;
    return bytes[start..];
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    return comptime std.mem.asBytes(&@as([count][text.len]u8, @splat(text[0..text.len].*)));
}

fn expect(data: []const u8, excerpt: Excerpt, expected: []const u8) !void {
    try expectAtSize(data, data.len, excerpt, expected);
}

/// `size` differs from the data's length when the command changed the file
/// after its size was read.
fn expectAtSize(data: []const u8, size: u64, excerpt: Excerpt, expected: []const u8) !void {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = data });
    const file = try tmp.dir.openFile(io, "f", .{});
    defer file.close(io);

    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try write(io, file, size, excerpt, "x", &out.writer);
    try t.expectEqualStrings(expected, out.written());
}

test "head" {
    try expect("a\nb\nc\n", .{ .head = 2 }, "\n>>> x head 2\na\nb\n<<<\n");
    try expect("a\nb\nc\n", .{ .head = 5 }, "\n>>> x head 5\na\nb\nc\n<<<\n");
    try expect("a\nb", .{ .head = 5 }, "\n>>> x head 5\na\nb\n<<<\n");
    try expect("", .{ .head = 1 }, "\n>>> x head 1\n<<<\n");
}

test "tail" {
    try expect("a\nb\nc\n", .{ .tail = 2 }, "\n>>> x tail 2\nb\nc\n<<<\n");
    try expect("a\nb\nc", .{ .tail = 2 }, "\n>>> x tail 2\nb\nc\n<<<\n");
    try expect("a\nb\nc\n", .{ .tail = 5 }, "\n>>> x tail 5\na\nb\nc\n<<<\n");
    try expect("", .{ .tail = 1 }, "\n>>> x tail 1\n<<<\n");
    try expect("a\nb\nc\n", .{ .head = 1, .tail = 1 }, "\n>>> x head 1\na\n<<<\n\n>>> x tail 1\nc\n<<<\n");
}

test "lines across reads" {
    const line = comptime repeat("0123456789", 1000) ++ "\n";
    try expect(repeat(line, 10), .{ .tail = 3 }, "\n>>> x tail 3\n" ++ repeat(line, 3) ++ "<<<\n");
    try expect("a\n" ++ repeat(line, 10), .{ .tail = 11, .head = 3 }, "\n>>> x head 3\na\n" ++ repeat(line, 2) ++
        "<<<\n\n>>> x tail 11 (truncated, 67244 bytes omitted)\n" ++ repeat(line, 4)[line.len * 4 - max_size ..] ++ "<<<\n");
}

test "an excerpt of exactly the cap is complete" {
    const line = comptime repeat("x", max_size - 1) ++ "\n";
    try expect("a\n" ++ line, .{ .tail = 1 }, "\n>>> x tail 1\n" ++ line ++ "<<<\n");
    try expect(line ++ "a\n", .{ .head = 1 }, "\n>>> x head 1\n" ++ line ++ "<<<\n");
    try expect("x" ++ line, .{ .head = 1 }, "\n>>> x head 1 (truncated, 1 bytes omitted)\n" ++ repeat("x", max_size) ++ "\n<<<\n");
}

test "the cut does not split a UTF-8 character" {
    const filler = comptime repeat("x", max_size - 2);
    // Two of the bytes in the middle fit the cap: a split character is left
    // out, while a complete one and bytes that are not UTF-8 are kept.
    try expect(filler ++ "é😀", .{ .head = 1 }, "\n>>> x head 1 (truncated, 4 bytes omitted)\n" ++ filler ++ "é\n<<<\n");
    try expect(filler ++ "😀", .{ .head = 1 }, "\n>>> x head 1 (truncated, 4 bytes omitted)\n" ++ filler ++ "\n<<<\n");
    try expect(filler ++ "\xff\xff\xff", .{ .head = 1 }, "\n>>> x head 1 (truncated, 1 bytes omitted)\n" ++ filler ++ "\xff\xff\n<<<\n");

    try expect("😀é" ++ filler, .{ .tail = 1 }, "\n>>> x tail 1 (truncated, 4 bytes omitted)\né" ++ filler ++ "\n<<<\n");
    try expect("😀" ++ filler, .{ .tail = 1 }, "\n>>> x tail 1 (truncated, 4 bytes omitted)\n" ++ filler ++ "\n<<<\n");
    try expect("\xff\xff\xff" ++ filler, .{ .tail = 1 }, "\n>>> x tail 1 (truncated, 1 bytes omitted)\n\xff\xff" ++ filler ++ "\n<<<\n");
}

test "a file truncated after its size was read" {
    const both: Excerpt = .{ .head = 5, .tail = 2 };
    for ([_]u64{ 7, max_size, 3 * max_size + 5 }) |size| {
        try expectAtSize("a\nb\nc\n", size, both, "\n>>> x head 5\na\nb\nc\n<<<\n\n>>> x tail 2\nb\nc\n<<<\n");
        try expectAtSize("", size, both, "\n>>> x head 5\n<<<\n\n>>> x tail 2\n<<<\n");
    }
}
