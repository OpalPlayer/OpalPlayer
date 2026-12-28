//! Runtime half of power_policy_pure.zig. Hosts report Low Power Mode and
//! thermal state from any thread (atomics); the UI frame evaluates the policy
//! once (`update`, after input on mobile) and render code reads the
//! cached result. iOS additionally applies the frame range to its display link.
const std = @import("std");
const pure = @import("power_policy_pure.zig");
const platform = @import("platform_pure.zig");

var low_power: std.atomic.Value(bool) = .init(false);
var thermal_raw: std.atomic.Value(i32) = .init(0);
var on_battery: std.atomic.Value(bool) = .init(false);

// Published results. theme.motionDuration may be called off the UI thread.
var reduce_motion: std.atomic.Value(bool) = .init(false);
var anim_floor_us: std.atomic.Value(i32) = .init(if (platform.mobile) 33_333 else 16_667);
var previews: std.atomic.Value(bool) = .init(!platform.mobile);

// UI thread only.
var last_input_ms: i64 = 0;
var meter: pure.FpsMeter = .{};
var meter_player: usize = 0;
var battery_check_at: i64 = 0;
var current: pure.Policy = .{};

/// Any thread. `thermal` is the raw NSProcessInfoThermalState.
pub fn setDeviceState(lpm: bool, thermal: i32) void {
    low_power.store(lpm, .release);
    thermal_raw.store(thermal, .release);
}

/// Real touch/pointer input (not dvui's synthesized position events).
pub fn noteInput(now_ms: i64) void {
    last_input_ms = now_ms;
}

pub fn reduceMotion() bool {
    return reduce_motion.load(.acquire);
}

pub fn minAnimIntervalUs() i32 {
    return anim_floor_us.load(.acquire);
}

pub fn previewsAllowed() bool {
    return previews.load(.acquire);
}

pub fn policy() pure.Policy {
    return current;
}

/// Once per UI frame. Cheap: a few atomics, one player read, no syscalls
/// except the minute-level battery probe on desktop.
/// UI thread: when the policy should be evaluated again, for the frame owner
/// to arm a timer. Only written on iOS.
pub var recheck_ms: ?i32 = null;

pub fn update() pure.Policy {
    const state = @import("state.zig");
    const now = @import("io_global.zig").monotonicMilliTimestamp();
    pollBattery(now);

    var playing = false;
    var uhd = false;
    var fps: f32 = 0;
    var last_publish: i64 = 0;
    if (state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        const id = @intFromPtr(p);
        if (id != meter_player) {
            meter_player = id;
            meter = .{};
        }
        meter.sample(now, p.published_frames.load(.acquire));
        last_publish = p.last_frame_publish_ms.load(.acquire);
        playing = pure.playingVideo(now, last_publish, p.cached_paused);
        fps = meter.fps;
        uhd = @max(p.cached_video_width, p.cached_video_height) >= 3840;
    } else meter_player = 0;

    current = pure.evaluate(.{
        .mobile = platform.mobile,
        .low_power_mode = low_power.load(.acquire),
        .thermal = pure.Thermal.fromRaw(thermal_raw.load(.acquire)),
        .playing_video = playing,
        .video_fps = fps,
        .uhd = uhd,
        .on_battery = on_battery.load(.acquire),
        .interacting = pure.interacting(now, last_input_ms),
    });
    if (comptime @import("builtin").os.tag == .ios) {
        // DVUI may stop drawing immediately after a touch or the last frame
        // of a stalled stream. Recheck once when the boost expires.
        recheck_ms = pure.recheckMs(now, last_input_ms, if (playing) last_publish else 0);
    }
    logDeviceChange();
    reduce_motion.store(current.reduceMotion(), .release);
    anim_floor_us.store(current.min_anim_interval_us, .release);
    previews.store(current.channel_previews, .release);
    return current;
}

// Diagnostics: one line whenever Low Power Mode or thermal state changes, so
// device runs show heat transitions and what the policy did about them.
var logged_lpm: ?bool = null;
var logged_thermal: i32 = -1;
fn logDeviceChange() void {
    const lpm = low_power.load(.acquire);
    const th = thermal_raw.load(.acquire);
    if (logged_lpm == lpm and logged_thermal == th) return;
    logged_lpm = lpm;
    logged_thermal = th;
    const names = [_][]const u8{ "nominal", "fair", "serious", "critical" };
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "thermal={s} low_power={} ui_max={d}Hz previews={}", .{
        if (th >= 0 and th < names.len) names[@intCast(th)] else "unknown",
        lpm,
        current.frames.max,
        current.channel_previews,
    }) catch return;
    @import("logs.zig").pushLog("info", "power", line, false);
    if (comptime platform.mobile) std.debug.print("OPAL_POWER {s}\n", .{line});
}

fn pollBattery(now: i64) void {
    // Phones are always on battery; the policy keys on thermal/LPM there.
    if (comptime platform.mobile or @import("build_options").headless) return;
    if (now < battery_check_at) return;
    battery_check_at = now + 60_000;
    const sdl = @import("c.zig").sdl;
    on_battery.store(sdl.SDL_GetPowerInfo(null, null) == sdl.SDL_POWERSTATE_ON_BATTERY, .release);
}

// ── iOS background playback ──
// With the app backgrounded (UIBackgroundModes=audio) mpv keeps decoding and
// the render worker keeps software-scaling every video frame nobody can see.
// Deselect the video track while backgrounded; restore the exact track id on
// return. UIKit posts both notifications on the main (UI) thread.

const MAX_SUSPENDED = 8;
const Suspended = struct { player: usize = 0, serial: u64 = 0, vid: [16]u8 = @splat(0) };
var suspended: [MAX_SUSPENDED]Suspended = @splat(.{});

/// Set by the iOS frame owner: a player whose video is still on screen while
/// the app is in the background (Picture in Picture).
pub var keeps_video: ?*const fn (*const @import("../player/player.zig").MediaPlayer) bool = null;

pub fn suspendBackgroundVideo() void {
    const state = @import("state.zig");
    const mpv = @import("c.zig").mpv;
    for (state.app.players.items) |p| {
        if (comptime @import("builtin").os.tag == .ios) {
            if (keeps_video) |keep| if (keep(p)) continue;
        }
        // A paused video can be resumed from Control Center while locked.
        if (p.cached_vid_no or p.provider != .mpv) continue;
        if (p.current_url_len == 0 and p.current_torrent_id < 0) continue;
        const slot = for (&suspended) |*s| {
            if (s.player == 0) break s;
        } else return;
        const raw = mpv.mpv_get_property_string(p.mpv_ctx, "vid");
        if (raw == null) continue;
        defer mpv.mpv_free(@ptrCast(raw));
        const vid = std.mem.span(raw);
        if (vid.len == 0 or vid.len >= slot.vid.len or std.mem.eql(u8, vid, "no")) continue;
        @memcpy(slot.vid[0..vid.len], vid);
        slot.vid[vid.len] = 0;
        slot.player = @intFromPtr(p);
        slot.serial = p.load_serial;
        var off: [*c]const u8 = "no";
        _ = mpv.mpv_set_property_async(p.mpv_ctx, 0, "vid", mpv.MPV_FORMAT_STRING, @ptrCast(&off));
    }
}

pub fn resumeBackgroundVideo() void {
    const state = @import("state.zig");
    const mpv = @import("c.zig").mpv;
    for (&suspended) |*s| {
        if (s.player == 0) continue;
        defer s.* = .{};
        // The player may have been closed while backgrounded.
        for (state.app.players.items) |p| {
            if (@intFromPtr(p) != s.player or p.load_serial != s.serial) continue;
            var value: [*c]const u8 = @ptrCast(&s.vid);
            _ = mpv.mpv_set_property_async(p.mpv_ctx, 0, "vid", mpv.MPV_FORMAT_STRING, @ptrCast(&value));
            break;
        }
    }
    state.wakeUi();
}

pub fn thermalState() pure.Thermal {
    return pure.Thermal.fromRaw(thermal_raw.load(.acquire));
}

pub fn lowPowerMode() bool {
    return low_power.load(.acquire);
}
