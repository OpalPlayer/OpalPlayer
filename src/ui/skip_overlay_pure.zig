const std = @import("std");

/// Leave a stable subtitle lane even between cues. Moving a pointer toward
/// the button reveals the transport and must not move the target away.
pub fn bottomInset(height: f32, mobile: bool, controls: bool) ?f32 {
    const reserve: f32 = if (mobile) 64 else 94;
    const usable = height - 100; // Top controls and the button itself.
    if (usable < reserve) {
        // In a short cell, use the More menu while the controls are open.
        if (controls or height < 64) return null;
        return 12;
    }
    return std.math.clamp(height * 0.16, reserve, 160);
}

test "transport reveal keeps a stable skip target above the subtitle lane" {
    for ([_]f32{ 220, 480, 720, 1080, 2160 }) |height| {
        const inset = bottomInset(height, false, false).?;
        try std.testing.expect(inset >= 94 and inset <= 160);
        try std.testing.expectEqual(inset, bottomInset(height, false, true).?);
    }
}

test "short landscape and compact playback avoid controls" {
    try std.testing.expectEqual(@as(f32, 64), bottomInset(180, true, true).?);
    try std.testing.expect(bottomInset(180, false, true) == null);
    try std.testing.expect(bottomInset(180, false, false) != null);
    try std.testing.expect(bottomInset(50, true, false) == null);
}
