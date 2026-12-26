//! Apple Now Playing + hardware media keys — Zig side of
//! src/macos/media_remote.m (MPNowPlayingInfoCenter / MPRemoteCommandCenter).
//!
//! The ObjC command handlers never call into Zig: they enqueue {cmd, arg}
//! records into a mutex-protected ring inside the .m file, and the UI
//! thread drains it on macOS frames or iOS main-queue delivery. All module state below
//! is therefore UI-thread-only (frameTick from appFrame, clear from
//! appDeinit — same thread), so no atomics are needed HERE; the cross-thread
//! boundary is the pthread mutex in media_remote.m.
//!
//! Compiles to a no-op on non-Apple: every pub fn starts with a comptime-
//! known os check, so the externs are never referenced in emitted code.

const std = @import("std");
const builtin = @import("builtin");
const state = @import("../core/state.zig");
const c = @import("../core/c.zig");
const logs = @import("../core/logs.zig");
const pure = @import("media_remote_pure.zig");

/// macOS or iOS AND not headless. The server build stops compiling media_remote.m
/// (build.zig Phase S1) so it links no Cocoa/Foundation — and a headless server
/// has no Now Playing card to publish and no media keys to receive. Comptime, so
/// the externs below are never referenced in the emitted server binary.
const enabled = (builtin.os.tag == .macos or builtin.os.tag == .ios) and !@import("build_options").headless;

extern fn opal_music_metadata(u64, bool, bool, [*]const u8, usize) void;
extern fn opal_ios_activity(title: ?[*:0]const u8, playing: bool, elapsed: f64, duration: f64) void;
extern fn opal_media_remote_init() void;
extern fn opal_media_remote_poll(arg_out: *f64) c_int;
extern fn opal_nowplaying_update(
    title: [*c]const u8,
    artist: [*c]const u8,
    duration_s: f64,
    position_s: f64,
    rate: f64,
) void;
extern fn opal_nowplaying_clear() void;

var inited: bool = false; // remote-command handlers registered
var activity_private = false;
var np_active: bool = false; // a Now Playing card is currently published
var last_push_ms: i64 = 0;
var last_player: usize = 0;
var last_serial: u64 = 0;
var last_speed: f64 = 0;
var last_position: f64 = 0;
var last_paused: bool = true;

/// Per-frame tick from appFrame(): drain pending hardware media-key commands
/// onto the active player, then refresh the system Now Playing card
/// (immediately on play/pause flips, periodically while playing).
pub fn frameTick() void {
    if (!enabled) return;
    if (builtin.os.tag != .ios) pollCommands();
    updateNowPlaying(false);
}

/// Main-queue delivery also works while iOS has suspended the display link.
/// The frame-owned mirrors may be stale until the next foreground frame.
pub fn handleRemoteEvent() void {
    if (!enabled) return;
    if (!np_active) {
        var unused: f64 = 0;
        for (0..16) |_| {
            if (opal_media_remote_poll(&unused) == 0) break;
        }
        return;
    }
    pollCommands();
    updateNowPlaying(true);
    state.wakeUi();
}

/// App shutdown (appDeinit) / explicit teardown: drop the Now Playing card.
/// Player-close is handled by frameTick noticing there is no active player.
pub fn clear() void {
    if (!enabled) return;
    clearIfActive();
}

fn clearIfActive() void {
    if (!np_active) return;
    np_active = false;
    if (comptime builtin.os.tag == .ios) opal_ios_activity(null, false, 0, 0);
    opal_nowplaying_clear();
}

fn pollCommands() void {
    // Drain a bounded number per frame so a wedged queue can't stall a frame.
    var budget: u8 = 8;
    while (budget > 0) : (budget -= 1) {
        var arg: f64 = 0;
        const cmd = pure.decode(opal_media_remote_poll(&arg));
        if (cmd == .none) return; // queue empty (or garbage code — dropped)

        // Guard the active-player index (players can close between frames);
        // still consume the command so it doesn't fire on a future player.
        if (state.app.active_player_idx >= state.app.players.items.len) continue;
        const p = state.app.players.items[state.app.active_player_idx];

        if (p.provider != .mpv or p.current_url_len == 0) continue;
        switch (cmd) {
            .none => unreachable,
            .play => _ = c.mpv.mpv_set_property_string(p.mpv_ctx, "pause", "no"),
            .pause => _ = c.mpv.mpv_set_property_string(p.mpv_ctx, "pause", "yes"),
            .toggle => p.togglePause(),
            .next, .previous => if (comptime builtin.os.tag == .ios) {
                const queue = @import("../services/music_queue_ios.zig");
                if (queue.matches(p)) queue.step(if (cmd == .next) 1 else -1, false);
            },
            .seek_absolute => {
                var dur: f64 = 0;
                _ = c.mpv.mpv_get_property(p.mpv_ctx, "duration", c.mpv.MPV_FORMAT_DOUBLE, &dur);
                const target = pure.clampSeekTarget(arg, dur);
                var buf: [64]u8 = undefined;
                const seek_cmd = @import("opal-fmt").bufPrintZ(&buf, "seek {d:.2} absolute", .{target}) catch continue;
                _ = c.mpv.mpv_command_string(p.mpv_ctx, seek_cmd.ptr);
            },
            .seek_relative => {
                if (std.math.isNan(arg)) continue;
                var buf: [64]u8 = undefined;
                const seek_cmd = @import("opal-fmt").bufPrintZ(&buf, "seek {d:.1}", .{arg}) catch continue;
                _ = c.mpv.mpv_command_string(p.mpv_ctx, seek_cmd.ptr);
            },
        }
    }
}

fn updateNowPlaying(remote: bool) void {
    if (state.app.active_player_idx >= state.app.players.items.len) {
        clearIfActive();
        return;
    }
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.provider != .mpv or p.current_url_len == 0) {
        clearIfActive();
        return;
    }

    const now = @import("../core/io_global.zig").monotonicMilliTimestamp();
    var paused = p.cached_paused;
    var position = p.last_seen_pos;
    if (remote) {
        var flag: c_int = @intFromBool(paused);
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "pause", c.mpv.MPV_FORMAT_FLAG, &flag);
        paused = flag != 0;
        _ = c.mpv.mpv_get_property(p.mpv_ctx, "time-pos", c.mpv.MPV_FORMAT_DOUBLE, &position);
    }
    const rate = pure.playbackRate(paused) * p.cached_speed;
    const privacy_changed = builtin.os.tag == .ios and state.app.incognito_mode != activity_private;
    if (privacy_changed) {
        activity_private = state.app.incognito_mode;
        if (builtin.os.tag == .ios and activity_private) opal_ios_activity(null, false, 0, 0);
    }
    if (!privacy_changed and !remote and np_active and last_player == @intFromPtr(p) and last_serial == p.load_serial and
        paused == last_paused and rate == last_speed and
        !pure.refreshDue(now - last_push_ms, position, last_position, rate)) return;

    var title_buf: [257]u8 = undefined;
    const tlen = if (builtin.os.tag == .ios and p.np_title_len != 0) blk: {
        const n = @min(256, p.np_title_len);
        @memcpy(title_buf[0..n], p.np_title[0..n]);
        break :blk n;
    } else p.getMediaTitle(title_buf[0..256]);
    if (tlen == 0) return; // nothing named yet — don't publish an empty card
    title_buf[tlen] = 0;

    // Podcast episode / radio station subtitle doubles as the artist line.
    var artist_buf: [193]u8 = undefined;
    const alen = @min(p.np_subtitle_len, 192);
    @memcpy(artist_buf[0..alen], p.np_subtitle[0..alen]);
    artist_buf[alen] = 0;

    const dur = if (p.playback_origin == .live) 0 else p.cached_duration;

    // Register the media-key handlers only once real playback exists — macOS
    // routes media keys to us from the first playbackState set, and an app
    // with nothing playing shouldn't sit in the media-key routing chain.
    if (!inited) {
        inited = true;
        opal_media_remote_init();
        logs.pushLog("info", "player", "Now Playing + media keys active", false);
    }
    if (comptime builtin.os.tag == .ios) {
        const safe_title = title_buf[0..tlen];
        const hide = state.app.incognito_mode or std.mem.indexOf(u8, safe_title, "://") != null or std.mem.startsWith(u8, safe_title, "/") or std.mem.startsWith(u8, safe_title, "magnet:");
        opal_ios_activity(if (hide) null else @ptrCast(&title_buf), !paused, position, dur);
        if (!np_active or p.load_serial != last_serial)
            opal_music_metadata(p.load_serial, @import("../services/music_queue_ios.zig").matches(p), p.playback_origin == .live, &p.np_art_url, p.np_art_url_len);
    }
    opal_nowplaying_update(&title_buf, &artist_buf, dur, position, rate);
    last_push_ms = now;
    last_position = position;
    last_speed = rate;
    last_player = @intFromPtr(p);
    last_serial = p.load_serial;
    np_active = true;
    last_paused = paused;
}
