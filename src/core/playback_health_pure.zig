//! iPhone playback decisions. No network, clock or player access.
const std = @import("std");
const Thermal = @import("power_policy_pure.zig").Thermal;

pub const Adaptation = struct {
    last_switch: ?i64 = null,
    stalled: ?i64 = null,
    healthy: ?i64 = null,

    /// Only select a published rendition. Never change an audio-only stream.
    pub fn choose(self: *Adaptation, now: i64, thermal: Thermal, low: bool, buffering: bool, height: u16, available: [3]bool) ?usize {
        if (height == 0) return null;
        if (buffering) {
            if (self.stalled == null) self.stalled = now;
        } else self.stalled = null;
        const cool = thermal == .nominal and !low and !buffering;
        if (!cool) self.healthy = null else if (self.healthy == null) {
            self.healthy = now;
        }
        const emergency = thermal == .critical;
        if (self.last_switch) |last| {
            if (now - last < (if (emergency) @as(i64, 8000) else 45000)) return null;
        }
        const congested = if (self.stalled) |since| now - since >= 5000 else false;
        const tier: usize = if (height > 1080) 2 else if (height > 720) 1 else 0;
        var target: usize = tier;
        if (low or thermal == .serious or emergency) {
            target = 0;
        } else if (congested or (thermal == .fair and tier == 2)) {
            target -|= 1;
        } else if (tier == 0 and self.healthy != null and now - self.healthy.? >= 90000) {
            target = 1;
        }
        while (target != 0 and !available[target]) target -= 1;
        if (target == tier or !available[target]) return null;
        self.* = .{ .last_switch = now };
        return target;
    }
};

pub const History = struct {
    // One sample every two seconds while diagnostics are visible.
    drops: [30]u64 = @splat(0),
    cursor: usize = 0,
    count: usize = 0,
    last: ?u64 = null,
    at: i64 = 0,

    pub fn record(self: *History, now: i64, total: u64) void {
        if (self.last == null or self.last.? > total or now - self.at > 5000) {
            self.* = .{ .last = total, .at = now };
            return;
        }
        if (now - self.at < 2000) return;
        self.drops[self.cursor] = total - self.last.?;
        self.cursor = (self.cursor + 1) % self.drops.len;
        self.count = @min(self.count + 1, self.drops.len);
        self.last = total;
        self.at = now;
    }
    pub fn recent(self: *const History) u64 {
        var sum: u64 = 0;
        for (self.drops) |n| sum +|= n;
        return sum;
    }
};

test "brief buffering cannot trigger a reload, recovery needs sustained headroom" {
    var a: Adaptation = .{};
    const tiers = [3]bool{ true, true, true };
    try std.testing.expect(a.choose(0, .nominal, false, true, 1080, tiers) == null);
    try std.testing.expect(a.choose(4999, .nominal, false, true, 1080, tiers) == null);
    try std.testing.expectEqual(@as(?usize, 0), a.choose(5000, .nominal, false, true, 1080, tiers));
    try std.testing.expect(a.choose(6000, .nominal, false, false, 720, tiers) == null);
    try std.testing.expect(a.choose(95999, .nominal, false, false, 720, tiers) == null);
    try std.testing.expectEqual(@as(?usize, 1), a.choose(96000, .nominal, false, false, 720, tiers));
    try std.testing.expect(a.choose(96001, .serious, true, false, 1080, tiers) == null);
    try std.testing.expectEqual(@as(?usize, 0), a.choose(104000, .critical, false, false, 1080, tiers));
}
test "thermal and battery limits respect missing streams" {
    var a: Adaptation = .{};
    try std.testing.expect(a.choose(0, .critical, true, false, 1080, .{ false, true, false }) == null);
    try std.testing.expect(a.choose(0, .critical, true, false, 0, .{ true, true, true }) == null);
    try std.testing.expectEqual(@as(?usize, 0), a.choose(0, .nominal, true, false, 1080, .{ true, true, false }));
}
test "drop history expires old samples and resets on seek or reopening" {
    var h: History = .{};
    h.record(0, 15);
    h.record(2000, 19);
    try std.testing.expectEqual(@as(u64, 4), h.recent());
    for (2..32) |i| h.record(@intCast(i * 2000), 19);
    try std.testing.expectEqual(@as(u64, 0), h.recent());
    h.record(64000, 1);
    try std.testing.expectEqual(@as(usize, 0), h.count);
    h.record(70000, 40);
    try std.testing.expectEqual(@as(u64, 0), h.recent());
}
