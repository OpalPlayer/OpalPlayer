//! Live TV session logic — the pure, unit-tested half of channel zapping.
//!
//! services/live_tv_session.zig owns the impure half (the zap-list snapshot,
//! mpv reads, the player handoff). Everything that decides *which* channel a
//! key press lands on, *when* typed digits commit, and *how far behind live*
//! the viewer is lives here so it can be tested without dvui or libmpv.

const std = @import("std");

pub const Dir = enum { prev, next };

/// How long typed channel digits wait for another digit before tuning.
pub const DIGIT_COMMIT_MS: i64 = 1500;
/// Most digits a channel number can have (the zap list is capped at 1200).
pub const MAX_DIGITS: usize = 4;
/// How long the channel details stay up after Tab, fade included.
pub const BANNER_MS: i64 = 3500;
/// Fade-out tail at the end of BANNER_MS.
pub const BANNER_FADE_MS: i64 = 600;
/// Seconds behind the live edge before the LIVE badge becomes "Go live".
pub const BEHIND_THRESHOLD_SECS: f64 = 8.0;

pub const Step = struct {
    index: usize,
    /// Dead channels passed over on the way.
    skipped: usize,
};

/// Next/previous channel from `current`, wrapping around and skipping entries
/// `ctx.dead(i)` reports as offline. Null when the list is empty or every
/// other channel is dead (staying put beats looping forever). `current` may be
/// null (the playing channel is not in the list) — next then starts at the
/// top, prev at the bottom.
pub fn step(len: usize, current: ?usize, dir: Dir, ctx: anytype) ?Step {
    if (len == 0) return null;
    var skipped: usize = 0;
    var i: usize = if (current) |cur| @min(cur, len - 1) else switch (dir) {
        .next => len - 1,
        .prev => 0,
    };
    var tries: usize = 0;
    // A null `current` may land on any entry (len tries); a real one must not
    // return to itself (len - 1 tries).
    const max_tries = if (current == null) len else len - 1;
    while (tries < max_tries) : (tries += 1) {
        i = switch (dir) {
            .next => (i + 1) % len,
            .prev => (i + len - 1) % len,
        };
        if (!ctx.dead(i)) return .{ .index = i, .skipped = skipped };
        skipped += 1;
    }
    return null;
}

/// Channel number typed on the keyboard ("1", "4", "2" → 142).
pub const DigitEntry = struct {
    digits: [MAX_DIGITS]u8 = @splat(0),
    len: usize = 0,
    last_ms: i64 = 0,

    pub fn push(self: *DigitEntry, digit: u8, now_ms: i64) void {
        std.debug.assert(digit <= 9);
        // A fifth digit starts a fresh number rather than being dropped — the
        // viewer is clearly typing something new.
        if (self.len >= MAX_DIGITS) self.len = 0;
        // A leading zero carries no information; ignore it so "07" == "7".
        if (self.len == 0 and digit == 0) {
            self.last_ms = now_ms;
            return;
        }
        self.digits[self.len] = digit;
        self.len += 1;
        self.last_ms = now_ms;
    }

    pub fn number(self: *const DigitEntry) ?u32 {
        if (self.len == 0) return null;
        var n: u32 = 0;
        for (self.digits[0..self.len]) |d| n = n * 10 + d;
        return n;
    }

    /// True once the viewer has paused long enough for the number to tune.
    pub fn due(self: *const DigitEntry, now_ms: i64) bool {
        return self.len > 0 and now_ms - self.last_ms >= DIGIT_COMMIT_MS;
    }

    pub fn pending(self: *const DigitEntry) bool {
        return self.len > 0;
    }

    pub fn clear(self: *DigitEntry) void {
        self.len = 0;
    }

    /// "14_" style text for the compact channel number while typing.
    pub fn display(self: *const DigitEntry, buf: []u8) []const u8 {
        var n: usize = 0;
        for (self.digits[0..self.len]) |d| {
            if (n >= buf.len) break;
            buf[n] = '0' + d;
            n += 1;
        }
        if (n < buf.len and self.len < MAX_DIGITS) {
            buf[n] = '_';
            n += 1;
        }
        return buf[0..n];
    }
};

/// 1-based channel number → zap-list index, or null when out of range.
pub fn indexForNumber(n: u32, len: usize) ?usize {
    if (n == 0 or n > len) return null;
    return n - 1;
}

/// Tracks how far playback trails the live edge.
///
/// mpv reports the end of what it has downloaded (`demuxer-cache-time`) and
/// where it is playing (`time-pos`). Their gap is never zero on HLS — a live
/// playlist starts a few segments back — so the smallest gap seen since the
/// tune is the stream's natural "at live" distance, and only lag beyond that
/// counts as being behind (after a pause or a seek back).
pub const LagTracker = struct {
    baseline: ?f64 = null,
    behind: f64 = 0,

    pub fn reset(self: *LagTracker) void {
        self.* = .{};
    }

    /// Feed one sample; returns seconds behind live (>= 0). Ignores samples
    /// mpv cannot answer yet (negative or non-finite values).
    pub fn sample(self: *LagTracker, time_pos: f64, cache_end: f64) f64 {
        if (!std.math.isFinite(time_pos) or !std.math.isFinite(cache_end) or time_pos < 0 or cache_end <= 0) return self.behind;
        const gap = @max(cache_end - time_pos, 0);
        self.baseline = if (self.baseline) |b| @min(b, gap) else gap;
        self.behind = gap - self.baseline.?;
        return self.behind;
    }

    pub fn isBehind(self: *const LagTracker) bool {
        return self.behind >= BEHIND_THRESHOLD_SECS;
    }

    /// Absolute time-pos that puts playback back at the live edge.
    pub fn liveTarget(self: *const LagTracker, cache_end: f64) f64 {
        return @max(cache_end - (self.baseline orelse 0), 0);
    }
};

/// "-0:42" / "-1:05:09" for the Go-live pill.
pub fn formatBehind(secs: f64, buf: []u8) []const u8 {
    const total: u64 = if (std.math.isFinite(secs) and secs > 0) @intFromFloat(secs) else 0;
    const h = total / 3600;
    const m = (total % 3600) / 60;
    const s = total % 60;
    return (if (h > 0)
        std.fmt.bufPrint(buf, "-{d}:{d:0>2}:{d:0>2}", .{ h, m, s })
    else
        std.fmt.bufPrint(buf, "-{d}:{d:0>2}", .{ m, s })) catch buf[0..0];
}

/// Banner opacity 0..1 for `now_ms` given when it was last shown; 0 = hidden.
pub fn bannerAlpha(shown_ms: i64, now_ms: i64) f32 {
    if (shown_ms <= 0) return 0;
    const age = now_ms - shown_ms;
    if (age < 0 or age >= BANNER_MS) return 0;
    const fade_start = BANNER_MS - BANNER_FADE_MS;
    if (age <= fade_start) return 1;
    return @as(f32, @floatFromInt(BANNER_MS - age)) / @as(f32, @floatFromInt(BANNER_FADE_MS));
}

// ══════════════════════════════════════════════════════════
// Tests
// ══════════════════════════════════════════════════════════

const DeadSet = struct {
    dead_mask: u64 = 0,
    pub fn dead(self: @This(), i: usize) bool {
        return (self.dead_mask >> @intCast(i)) & 1 == 1;
    }
};

test "step wraps in both directions" {
    const none: DeadSet = .{};
    try std.testing.expectEqual(@as(usize, 1), step(3, 0, .next, none).?.index);
    try std.testing.expectEqual(@as(usize, 0), step(3, 2, .next, none).?.index);
    try std.testing.expectEqual(@as(usize, 2), step(3, 0, .prev, none).?.index);
    try std.testing.expectEqual(@as(usize, 1), step(3, 2, .prev, none).?.index);
}

test "step skips dead channels and counts them" {
    const ctx: DeadSet = .{ .dead_mask = 0b0110 };
    const s = step(4, 0, .next, ctx).?;
    try std.testing.expectEqual(@as(usize, 3), s.index);
    try std.testing.expectEqual(@as(usize, 2), s.skipped);
    const back = step(4, 3, .prev, ctx).?;
    try std.testing.expectEqual(@as(usize, 0), back.index);
}

test "step returns null when nothing else is alive" {
    try std.testing.expect(step(0, null, .next, DeadSet{}) == null);
    try std.testing.expect(step(1, 0, .next, DeadSet{}) == null);
    try std.testing.expect(step(3, 1, .next, DeadSet{ .dead_mask = 0b101 }) == null);
}

test "step from outside the list starts at the ends" {
    const none: DeadSet = .{};
    try std.testing.expectEqual(@as(usize, 0), step(5, null, .next, none).?.index);
    try std.testing.expectEqual(@as(usize, 4), step(5, null, .prev, none).?.index);
    // Single-entry list reachable from outside it.
    try std.testing.expectEqual(@as(usize, 0), step(1, null, .next, none).?.index);
}

test "digit entry builds numbers, drops leading zeros, restarts after four" {
    var d: DigitEntry = .{};
    try std.testing.expect(d.number() == null);
    d.push(0, 10);
    try std.testing.expect(!d.pending());
    d.push(4, 20);
    d.push(2, 30);
    try std.testing.expectEqual(@as(u32, 42), d.number().?);
    d.push(1, 40);
    d.push(9, 50);
    try std.testing.expectEqual(@as(u32, 4219), d.number().?);
    d.push(7, 60);
    try std.testing.expectEqual(@as(u32, 7), d.number().?);
}

test "digit entry commits after the pause" {
    var d: DigitEntry = .{};
    d.push(5, 1000);
    try std.testing.expect(!d.due(1000 + DIGIT_COMMIT_MS - 1));
    try std.testing.expect(d.due(1000 + DIGIT_COMMIT_MS));
    d.clear();
    try std.testing.expect(!d.due(99999));
}

test "digit entry display shows a cursor" {
    var d: DigitEntry = .{};
    var buf: [8]u8 = undefined;
    d.push(1, 0);
    d.push(4, 0);
    try std.testing.expectEqualStrings("14_", d.display(&buf));
    d.push(2, 0);
    d.push(3, 0);
    try std.testing.expectEqualStrings("1423", d.display(&buf));
}

test "channel numbers are 1-based and bounded" {
    try std.testing.expect(indexForNumber(0, 10) == null);
    try std.testing.expectEqual(@as(usize, 0), indexForNumber(1, 10).?);
    try std.testing.expectEqual(@as(usize, 9), indexForNumber(10, 10).?);
    try std.testing.expect(indexForNumber(11, 10) == null);
}

test "lag tracker treats the smallest gap as live" {
    var t: LagTracker = .{};
    try std.testing.expectEqual(@as(f64, 0), t.sample(100, 118));
    try std.testing.expectEqual(@as(f64, 0), t.sample(101, 118)); // gap shrank → new baseline 17
    try std.testing.expect(!t.isBehind());
    // Paused while the cache kept filling.
    try std.testing.expectEqual(@as(f64, 30), t.sample(101, 148));
    try std.testing.expect(t.isBehind());
    try std.testing.expectEqual(@as(f64, 131), t.liveTarget(148));
}

test "lag tracker ignores unanswered samples" {
    var t: LagTracker = .{};
    try std.testing.expectEqual(@as(f64, 0), t.sample(-1, 10));
    try std.testing.expectEqual(@as(f64, 0), t.sample(std.math.nan(f64), 10));
    try std.testing.expectEqual(@as(f64, 0), t.sample(5, 0));
    try std.testing.expect(t.baseline == null);
    t.reset();
    try std.testing.expectEqual(@as(f64, 0), t.liveTarget(0));
}

test "behind formatting" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-0:42", formatBehind(42.7, &buf));
    try std.testing.expectEqualStrings("-2:05", formatBehind(125, &buf));
    try std.testing.expectEqualStrings("-1:00:09", formatBehind(3609, &buf));
    try std.testing.expectEqualStrings("-0:00", formatBehind(-3, &buf));
}

test "banner fades at the end of its window" {
    try std.testing.expectEqual(@as(f32, 0), bannerAlpha(0, 500));
    try std.testing.expectEqual(@as(f32, 1), bannerAlpha(1000, 1000));
    try std.testing.expectEqual(@as(f32, 1), bannerAlpha(1000, 1000 + BANNER_MS - BANNER_FADE_MS));
    const mid = bannerAlpha(1000, 1000 + BANNER_MS - BANNER_FADE_MS / 2);
    try std.testing.expect(mid > 0.45 and mid < 0.55);
    try std.testing.expectEqual(@as(f32, 0), bannerAlpha(1000, 1000 + BANNER_MS));
}
