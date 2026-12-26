//! Some subtitle providers return MicroDVD frame pairs under an SRT filename.
//! Use the declared frame rate only. Never guess a rate for a different release.
const std = @import("std");

fn time(w: *std.Io.Writer, frame: u32, fps: f64) !void {
    const ms: u64 = @intFromFloat(@round(@as(f64, @floatFromInt(frame)) * 1000 / fps));
    try w.print("{d:0>2}:{d:0>2}:{d:0>2},{d:0>3}", .{ ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000 });
}

pub fn convert(data: []const u8, w: *std.Io.Writer) !bool {
    var lines = std.mem.tokenizeAny(u8, if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data, "\r\n");
    const header = lines.next() orelse return false;
    if (!std.mem.startsWith(u8, header, "{1}{1}") and !std.mem.startsWith(u8, header, "{0}{0}")) return false;
    const fps = std.fmt.parseFloat(f64, std.mem.trim(u8, header[6..], " \t")) catch return false;
    if (!std.math.isFinite(fps) or fps < 1 or fps > 240) return false;
    var count: usize = 0;
    while (lines.next()) |line| {
        if (line[0] != '{') continue;
        const mid = std.mem.indexOf(u8, line, "}{") orelse continue;
        const end = std.mem.indexOfScalarPos(u8, line, mid + 2, '}') orelse continue;
        const start = std.fmt.parseInt(u32, line[1..mid], 10) catch continue;
        const stop = std.fmt.parseInt(u32, line[mid + 2 .. end], 10) catch continue;
        if (stop <= start or end + 1 == line.len) continue;
        count += 1;
        try w.print("{d}\n", .{count});
        try time(w, start, fps);
        try w.writeAll(" --> ");
        try time(w, stop, fps);
        try w.writeByte('\n');
        for (line[end + 1 ..]) |ch| try w.writeByte(if (ch == '|') '\n' else ch);
        try w.writeAll("\n\n");
    }
    return count > 0;
}

test "frame times at fractional fps and multiline captions" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try std.testing.expect(try convert("\xef\xbb\xbf{1}{1}23.976\r\n{24}{48}first|second\r\n", &w));
    try std.testing.expectEqualStrings("1\n00:00:01,001 --> 00:00:02,002\nfirst\nsecond\n\n", w.buffered());
}
test "leave SubRip and malformed headers alone" {
    var w = std.Io.Writer.fixed(&.{});
    for ([_][]const u8{ "1\n00:00:01,000", "{1}{1}nan\n{2}{4}a", "{0}{0}0", "{1}{1}25\n{9}{1}b" }) |s| try std.testing.expect(!try convert(s, &w));
}
