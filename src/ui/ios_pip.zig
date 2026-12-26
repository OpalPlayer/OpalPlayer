//! iOS Picture in Picture mirrors the existing mpv software renderer.
//! Only the render worker reads owner off the main thread. Native code copies
//! the frame before returning and never holds a Zig buffer or player pointer.
const std = @import("std");
const state = @import("../core/state.zig");
const Player = @import("../player/player.zig").MediaPlayer;
const mpv = @import("../core/c.zig").mpv;

extern fn opal_pip_supported() bool;
extern fn opal_pip_begin(position: f64, duration: f64, rate: f64) bool;
extern fn opal_pip_stop() void;
extern fn opal_pip_frame(pixels: *const anyopaque, width: u32, height: u32, bgr: bool) void;
extern fn opal_pip_state(position: f64, duration: f64, rate: f64) void;

var owner = std.atomic.Value(usize).init(0);
var serial: u64 = 0;

pub fn active(p: *const Player) bool {
    return owner.load(.acquire) == @intFromPtr(p) and p.load_serial == serial;
}

pub fn available(p: *const Player) bool {
    return active(p) or (p.provider == .mpv and !p.is_loading and !p.cached_vid_no and
        !p.audio_only_intent and p.texture != null and p.gpu == null and opal_pip_supported());
}

fn current() ?*Player {
    if (state.app.active_player_idx >= state.app.players.items.len) return null;
    const p = state.app.players.items[state.app.active_player_idx];
    return if (active(p) and p.provider == .mpv) p else null;
}

fn duration(p: *const Player) f64 {
    return if (p.playback_origin == .live or !std.math.isFinite(p.cached_duration)) 0 else @max(0, p.cached_duration);
}

pub fn toggle(p: *Player) void {
    if (active(p)) return shutdown();
    if (!available(p)) return;
    shutdown();
    const snap = p.playbackSnapshot();
    if (!opal_pip_begin(snap.time_pos, duration(p), if (snap.paused) 0 else snap.speed)) {
        state.showToast("Picture in Picture unavailable");
        return;
    }
    serial = p.load_serial;
    // A paused movie may never publish another frame. Seed the native layer
    // with the current front buffer before accepting frames from the worker.
    p.frame_mutex.lock();
    defer p.frame_mutex.unlock();
    if (p.frame_w > 0 and p.frame_h > 0 and @as(usize, p.frame_w) * p.frame_h <= p.pixels.len) {
        opal_pip_frame(p.pixels.ptr, p.frame_w, p.frame_h, p.frame_fmt == .bgra_32 or p.frame_fmt == .bgrx_32);
    }
    owner.store(@intFromPtr(p), .release);
}

pub fn publish(p: *const Player, pixels: *const anyopaque, w: u32, h: u32, bgr: bool) void {
    if (owner.load(.acquire) == @intFromPtr(p)) opal_pip_frame(pixels, w, h, bgr);
}

pub fn tick() void {
    if (owner.load(.acquire) == 0) return;
    const p = current() orelse return shutdown();
    if (p.cached_vid_no or p.load_error_len > 0 or p.audio_only_intent) return shutdown();
    const snap = p.playbackSnapshot();
    opal_pip_state(snap.time_pos, duration(p), if (snap.paused or snap.paused_for_cache) 0 else snap.speed);
}

pub fn detach(p: *const Player) void {
    if (owner.cmpxchgStrong(@intFromPtr(p), 0, .acq_rel, .acquire) == null) opal_pip_stop();
}

pub fn shutdown() void {
    if (owner.swap(0, .acq_rel) != 0) opal_pip_stop();
}

// AVKit delivers its commands on the main queue, even while SDL is asleep.
export fn opal_pip_command(command: c_int, seconds: f64) callconv(.c) bool {
    const p = current() orelse return false;
    switch (command) {
        0, 1 => {
            var paused: c_int = @intFromBool(command == 0);
            if (mpv.mpv_set_property_async(p.mpv_ctx, 0, "pause", mpv.MPV_FORMAT_FLAG, &paused) < 0) return false;
        },
        2 => {
            if (duration(p) <= 0 or !std.math.isFinite(seconds)) return false;
            var buf: [48]u8 = undefined;
            const offset = @import("opal-fmt").bufPrintZ(&buf, "{d:.3}", .{seconds}) catch return false;
            var args = [_][*c]const u8{ "seek", offset.ptr, "relative", null };
            if (mpv.mpv_command_async(p.mpv_ctx, 0, &args) < 0) return false;
        },
        3 => state.app.router.navigate(.player),
        else => return false,
    }
    state.wakeUi();
    return true;
}

export fn opal_pip_closed(background: bool, failed: bool) callconv(.c) void {
    if (owner.swap(0, .acq_rel) == 0) return;
    if (failed) state.showToast("Picture in Picture unavailable");
    if (background) @import("../core/power.zig").suspendBackgroundVideo();
    state.wakeUi();
}
