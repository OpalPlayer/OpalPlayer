//! Touch scroll momentum for the iOS build. scripts/ios-device.py copies this
//! file into a patched copy of the pinned dvui, whose own version treats one
//! touch event's distance as the speed: flicks coasted at a fraction of the
//! finger's speed, and a list flew off after the finger had stopped.
//! Speeds here are real points per second.
const std = @import("std");

/// UIScrollView's "normal" deceleration: 0.998 per millisecond.
const DECAY_PER_S: f32 = 2.002;
/// Below this a list is visually still.
pub const STOP: f32 = 12;
/// Finger speed is averaged over roughly this long, so one uneven frame does
/// not decide the flick and a pause before lifting cancels it.
const TRACK_S: f32 = 0.035;

/// Finger speed after a frame in which it moved the content by `moved`.
pub fn track(speed: f32, moved: f32, dt: f32) f32 {
    if (!(dt > 0)) return speed;
    return speed + (moved / dt - speed) * (1 - @exp(-dt / TRACK_S));
}

/// `track`, except that lifting the finger is not a sample: that frame normally
/// has no movement in it and would cost the flick a third of its speed. Only a
/// long gap means the finger rested first, because nothing is drawn meanwhile.
pub fn follow(speed: f32, moved: f32, dt: f32, down: bool) f32 {
    if (!down and moved == 0 and dt < 0.05) return speed;
    return track(speed, moved, dt);
}

pub const Step = struct { moved: f32, speed: f32 };

/// Exact integral over the frame: the distance does not depend on frame rate.
pub fn coast(speed: f32, dt: f32) Step {
    if (!(dt > 0)) return .{ .moved = 0, .speed = speed };
    const next = speed * @exp(-DECAY_PER_S * dt);
    return .{ .moved = (speed - next) / DECAY_PER_S, .speed = if (@abs(next) < STOP) 0 else next };
}

fn flick(hz: f32, finger: f32) f32 {
    var speed: f32 = 0;
    for (0..@as(usize, @trunc(hz * 0.2))) |_| speed = follow(speed, finger / hz, 1 / hz, true);
    return follow(speed, 0, 1 / hz, false);
}

test "regression: a flick leaves at the finger's speed at 60 and 120 Hz" {
    for ([_]f32{ 60, 120 }) |hz| try std.testing.expectApproxEqRel(@as(f32, 1800), flick(hz, 1800), 0.02);
}

test "regression: stopping the finger before lifting does not fling the list" {
    // Nothing is drawn while the finger rests, so the release is one long frame.
    try std.testing.expect(@abs(follow(flick(120, 1800), 0, 0.25, false)) < STOP);
    // While something else keeps drawing, the resting frames count one by one.
    var speed = flick(120, 1800);
    for (0..30) |_| speed = follow(speed, 0, 1.0 / 120.0, true);
    try std.testing.expect(@abs(follow(speed, 0, 1.0 / 120.0, false)) < STOP);
}

test "coasting distance is independent of frame rate and always ends" {
    var travelled: [2]f32 = .{ 0, 0 };
    for ([_]f32{ 60, 120 }, &travelled) |hz, *total| {
        var speed: f32 = -1800;
        var frames: usize = 0;
        while (speed != 0) : (frames += 1) {
            const step = coast(speed, 1 / hz);
            total.* += step.moved;
            speed = step.speed;
            try std.testing.expect(frames < 2000);
        }
    }
    try std.testing.expectApproxEqRel(travelled[0], travelled[1], 0.02);
    try std.testing.expect(travelled[0] < -800);
}
