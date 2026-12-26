//! Pure display logic for the Home console — no io, no dvui.

const std = @import("std");

/// Reserve enough space for two calendar columns. A long queue keeps
/// the full-width horizontal rail instead of hiding most of its covers.
pub fn continuePane(width: f32, count: usize) ?struct { width: f32, poster: f32 } {
    if (width < 1380 or count == 0 or count > 6) return null;
    const slots: f32 = @floatFromInt(count);
    const pane = @min(width - 740, @max(400, slots * 192 + 12));
    const poster = (pane - 12) / slots - 8;
    if (poster < 132) return null;
    return .{ .width = pane, .poster = @min(184, poster) };
}

test "Continue leaves space for calendar and keeps long queues stacked" {
    try std.testing.expect(continuePane(1100, 4) == null);
    try std.testing.expect(continuePane(2200, 0) == null);
    try std.testing.expect(continuePane(2200, 7) == null);
    const pane = continuePane(2280, 4).?;
    try std.testing.expect(pane.poster == 184 and pane.width + 740 <= 2280);
}

pub fn episodeCaption(text: []const u8) bool {
    if (text.len < 4 or text[0] != 'S') return false;
    var i: usize = 1;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == 1) return false;
    if (i < text.len and text[i] == ' ') i += 1;
    return i + 1 < text.len and text[i] == 'E' and std.ascii.isDigit(text[i + 1]);
}

test "season and episode captions distinguish TV from film" {
    try std.testing.expect(episodeCaption("S1 E5"));
    try std.testing.expect(episodeCaption("S04E10"));
    try std.testing.expect(!episodeCaption("39m left"));
    try std.testing.expect(!episodeCaption("Special Edition"));
}

pub fn historyFraction(percent: f64) f32 {
    if (!std.math.isFinite(percent)) return 0;
    return @floatCast(std.math.clamp(percent / 100.0, 0, 1));
}

test "history percentages are not normalized fractions" {
    try std.testing.expectEqual(@as(f32, 0.42), historyFraction(42));
    try std.testing.expectEqual(@as(f32, 1), historyFraction(100));
    try std.testing.expectEqual(@as(f32, 0), historyFraction(std.math.nan(f64)));
    try std.testing.expectEqual(@as(f32, 0), historyFraction(-5));
}

/// True for bare content-hash names ("8248045d177933fc") that watch history
/// records for torrent streams. The Home console shows those as a friendly
/// "Torrent stream" label instead of raw hex.
pub fn looksLikeHexHash(name: []const u8) bool {
    if (name.len < 12) return false;
    for (name) |ch| {
        const hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F');
        if (!hex) return false;
    }
    return true;
}

test "looksLikeHexHash flags bare content hashes only" {
    try std.testing.expect(looksLikeHexHash("8248045d177933fc"));
    try std.testing.expect(looksLikeHexHash("DEADBEEFDEADBEEFDEADBEEFDEADBEEFDEADBEEF")); // 40-char infohash
    try std.testing.expect(!looksLikeHexHash("Dune Part Two"));
    try std.testing.expect(!looksLikeHexHash("deadbeef")); // too short — could be a word
    try std.testing.expect(!looksLikeHexHash("8248045d177933fc mkv")); // space → cleaned filename
    try std.testing.expect(!looksLikeHexHash(""));
}

/// Hero headline: "tonight" after dark, "today" otherwise.
pub fn headlineForHour(hour: u8) []const u8 {
    if (hour >= 18 or hour < 5) return "What are we watching tonight?";
    return "What are we watching today?";
}

/// Copy `name` into `out` clipped to `max_bytes` on a UTF-8 boundary,
/// appending an ellipsis when clipped. `out` must hold max_bytes + 3.
pub fn clipLabel(out: []u8, name: []const u8, max_bytes: usize) []const u8 {
    if (name.len <= max_bytes) {
        @memcpy(out[0..name.len], name);
        return out[0..name.len];
    }
    var end = max_bytes;
    // Back off UTF-8 continuation bytes so we never cut mid-codepoint.
    while (end > 0 and (name[end] & 0xC0) == 0x80) end -= 1;
    @memcpy(out[0..end], name[0..end]);
    @memcpy(out[end..][0..3], "\xe2\x80\xa6"); // …
    return out[0 .. end + 3];
}

test "headline covers the day" {
    // The hero greeting eyebrow ("Late night session" / "Good morning" …) was
    // removed; the headline still swings on the hour.
    try std.testing.expectEqualStrings("What are we watching tonight?", headlineForHour(22));
    try std.testing.expectEqualStrings("What are we watching tonight?", headlineForHour(2));
    try std.testing.expectEqualStrings("What are we watching today?", headlineForHour(10));
}

test "clipLabel clips on UTF-8 boundaries with ellipsis" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("short", clipLabel(&buf, "short", 10));
    try std.testing.expectEqualStrings("exactlyten", clipLabel(&buf, "exactlyten", 10));
    try std.testing.expectEqualStrings("longer nam\xe2\x80\xa6", clipLabel(&buf, "longer name here", 10));
    // 2-byte é straddles the cut — must back off, not split.
    try std.testing.expectEqualStrings("caf\xe2\x80\xa6", clipLabel(&buf, "caf\xc3\xa9 society", 4));
}

/// If `link` points at the local filesystem, return the plain fs path
/// (strips a file:// scheme); null for streams/magnets/http — those can't
/// be existence-checked and are always shown.
pub fn localFsPath(link: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, link, "file://")) return link[7..];
    if (link.len > 0 and link[0] == '/') return link;
    return null;
}

test "localFsPath: local files verifiable, streams passed through" {
    try std.testing.expectEqualStrings("/a/b.mkv", localFsPath("/a/b.mkv").?);
    try std.testing.expectEqualStrings("/a/b.mkv", localFsPath("file:///a/b.mkv").?);
    try std.testing.expect(localFsPath("magnet:?xt=urn:btih:abc") == null);
    try std.testing.expect(localFsPath("https://x.test/v.m3u8") == null);
    try std.testing.expect(localFsPath("") == null);
}

/// A history entry with no stored link can never be resumed — the click
/// handler only fires `resumePlayback` when `link_len > 0` — so "Jump back
/// in" must filter these out before even reaching the (I/O) file-existence
/// check, rather than showing a card that does nothing when clicked.
/// Regression: torrent-streamed rows used to be saved with an empty link
/// (see player.zig's periodic watch-history autosave), which made every
/// "Jump back in" card for a torrent-played title silently unclickable.
pub fn hasResumableLink(link: []const u8) bool {
    return link.len > 0;
}

test "hasResumableLink rejects the empty link that made cards unclickable" {
    try std.testing.expect(!hasResumableLink(""));
    try std.testing.expect(hasResumableLink("magnet:?xt=urn:btih:abc"));
    try std.testing.expect(hasResumableLink("/a/b.mkv"));
}

test "phone Home fits full posters inside portrait and landscape safe areas" {
    for ([_]f32{ 282, 350, 368, 392, 512, 720, 768 }) |width| {
        const pitch = phonePosterWidth(width, 4) + 8;
        const count = @round(width / pitch);
        try std.testing.expect(count >= 3 and pitch >= 90 and pitch <= 148);
        try std.testing.expect(count * pitch <= width and width - count * pitch < count);
    }
}

pub fn phonePosterWidth(inner: f32, margin: f32) f32 {
    const columns = @max(3, @round(inner / (if (inner > 500) @as(f32, 106) else 120)));
    return @max(1, @floor(inner / columns) - margin * 2);
}

/// A pair of single-item shelves can share one row. Reserve each shelf's
/// own scroll padding and its poster's margin, just as in a full-width row.
pub fn pairedShelfWidth(width: f32, favorites: usize, library: usize, inset: f32) ?f32 {
    if (favorites != 1 or library != 1 or !std.math.isFinite(width) or width < 330 or width > 520) return null;
    return @floor(width / 2) - 2 * inset;
}

test "two single saved posters share the width without clipping or taking over landscape" {
    try std.testing.expect(pairedShelfWidth(320, 1, 1, 8) == null);
    try std.testing.expect(pairedShelfWidth(720, 1, 1, 8) == null);
    try std.testing.expect(pairedShelfWidth(375, 1, 0, 8) == null);
    try std.testing.expect(pairedShelfWidth(375, 2, 1, 8) == null);
    try std.testing.expect(pairedShelfWidth(375, 1, 2, 8) == null);
    try std.testing.expectEqual(@as(f32, 171), pairedShelfWidth(375, 1, 1, 8).?);
}
