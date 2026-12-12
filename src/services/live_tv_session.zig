//! Live TV session — channel zapping on top of the shared player.
//!
//! A session starts whenever iptv.playRecord tunes a channel (from the grid,
//! the guide, favourites, recents or the remote API) and stays active for as
//! long as the active player is still playing a `.live` load. While active:
//!
//!   PageUp / PageDown   next / previous channel (dead channels skipped)
//!   0-9 (+ numpad)      type a channel number; tunes after a pause or Enter
//!   Backspace           previous channel (clears pending digits first)
//!   L                   jump back to the live edge
//!   Tab                 show the channel banner
//!
//! Zapping walks a SNAPSHOT of the list the channel was started from (the
//! grid with its filters, favourites or recents), so a background re-search or
//! Recent reordering itself after every tune cannot shuffle channels under the
//! viewer. The decisions themselves (wrap, skip, digits, lag) live in
//! live_tv_session_pure.zig and are unit-tested. UI-THREAD ONLY.

const std = @import("std");
const c = @import("../core/c.zig");
const state = @import("../core/state.zig");
const io = @import("../core/io_global.zig");
const alloc = @import("../core/alloc.zig").allocator;
const ipure = @import("iptv_pure.zig");
const iptv_store = @import("iptv_store.zig");
pub const pure = @import("live_tv_session_pure.zig");

const Channel = ipure.IptvChannel;

/// Zap list snapshot (owned). Empty until the first tune.
var list: []Channel = &.{};
/// Index of the playing channel in `list`; null when it is not in it.
var current: ?usize = null;
/// The channel on air (always set once tuned, even when not in `list`).
var playing: Channel = .{};
var tuned = false;
/// Last channel before the current one, for Backspace.
var previous: Channel = .{};
var has_previous = false;

var digits: pure.DigitEntry = .{};
var banner_shown_ms: i64 = 0;
/// Dead channels skipped by the last zap (shown on the banner).
var last_skipped: usize = 0;
pub var lag: pure.LagTracker = .{};

/// Set while a zap re-enters iptv.playRecord: keep the list, land on `pending`.
var zapping = false;
var pending: ?usize = null;

// ══════════════════════════════════════════════════════════
// State queries
// ══════════════════════════════════════════════════════════

/// True while the active player is playing the Live TV channel we tuned.
pub fn active() bool {
    if (!tuned) return false;
    const idx = state.app.active_player_idx;
    if (idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[idx];
    return p.provider == .mpv and p.playback_origin == .live;
}

/// Keys belong to the session only where the video is on screen; on the Live
/// TV grid PageUp/PageDown must still scroll and digits still pick cells.
pub fn ownsKeys() bool {
    if (!active()) return false;
    if (!state.app.page_shell_enabled) return true;
    return state.app.router.current == .player;
}

pub fn playingChannel() ?*const Channel {
    return if (tuned) &playing else null;
}

/// 1-based number of the playing channel in the zap list (0 = not listed).
pub fn channelNumber() usize {
    return if (current) |i| i + 1 else 0;
}

pub fn listLen() usize {
    return list.len;
}

pub fn digitEntry() *const pure.DigitEntry {
    return &digits;
}

pub fn skippedOnLastZap() usize {
    return last_skipped;
}

pub fn bannerAlpha(now_ms: i64) f32 {
    // Typed digits keep the banner up until they commit.
    if (digits.pending()) return 1;
    return pure.bannerAlpha(banner_shown_ms, now_ms);
}

pub fn showBanner() void {
    banner_shown_ms = io.milliTimestamp();
    state.wakeUi();
}

// ══════════════════════════════════════════════════════════
// Tune bookkeeping (called by iptv.playRecord after a successful handoff)
// ══════════════════════════════════════════════════════════

pub fn onTuned(ch: *const Channel) void {
    const url = urlOf(ch);
    if (tuned and !std.mem.eql(u8, urlOf(&playing), url)) {
        previous = playing;
        has_previous = true;
    }
    playing = ch.*;
    tuned = true;
    lag.reset();
    digits.clear();

    if (zapping) {
        current = pending;
    } else {
        last_skipped = 0;
        adoptListFor(ch);
    }
    showBanner();
}

/// Pick the zap list for a channel tuned from outside a zap: the grid as it
/// is on screen if the channel is in it, else the list we already have, else
/// favourites, else recents, else just this one channel.
fn adoptListFor(ch: *const Channel) void {
    const url = urlOf(ch);
    const grid = state.app.iptv.results[0..@min(state.app.iptv.result_count, state.app.iptv.results.len)];
    if (indexOf(grid, url)) |i| {
        if (replaceList(grid)) {
            current = i;
            return;
        }
    }
    if (indexOf(list, url)) |i| {
        current = i;
        return;
    }
    const scratch = alloc.alloc(Channel, ipure.RENDER_WINDOW) catch {
        current = null;
        return;
    };
    defer alloc.free(scratch);
    for ([_]iptv_store.Kind{ .fav, .recent }) |kind| {
        const n = iptv_store.loadInto(kind, scratch);
        if (indexOf(scratch[0..n], url)) |i| {
            if (replaceList(scratch[0..n])) {
                current = i;
                return;
            }
        }
    }
    if (replaceList(ch[0..1])) current = 0 else current = null;
}

fn replaceList(src: []const Channel) bool {
    const fresh = alloc.alloc(Channel, src.len) catch return false;
    @memcpy(fresh, src);
    if (list.len > 0) alloc.free(list);
    list = fresh;
    return true;
}

fn indexOf(channels: []const Channel, url: []const u8) ?usize {
    for (channels, 0..) |*ch, i| {
        if (std.mem.eql(u8, urlOf(ch), url)) return i;
    }
    return null;
}

fn urlOf(ch: *const Channel) []const u8 {
    return ch.url[0..@min(ch.url_len, ch.url.len)];
}

/// Offline UI fixture seam (ui/media_native_test.zig): tune `channels[idx]`
/// without a player handoff so the banner can be captured.
pub fn setFixtureForTest(channels: []const Channel, idx: usize) void {
    if (!replaceList(channels)) return;
    current = idx;
    playing = channels[idx];
    tuned = true;
    banner_shown_ms = io.milliTimestamp();
}

/// Free the snapshot (app shutdown, so the leak-checking allocator is happy).
pub fn deinit() void {
    if (list.len > 0) alloc.free(list);
    list = &.{};
    current = null;
    tuned = false;
}

// ══════════════════════════════════════════════════════════
// Actions
// ══════════════════════════════════════════════════════════

const HealthCtx = struct {
    channels: []const Channel,
    pub fn dead(self: @This(), i: usize) bool {
        return @import("iptv.zig").channelHealth(urlOf(&self.channels[i])) == .dead;
    }
};

pub fn zap(dir: pure.Dir) void {
    if (!active()) return;
    digits.clear();
    const s = pure.step(list.len, current, dir, HealthCtx{ .channels = list }) orelse {
        state.showToast(if (list.len <= 1) "No other channels in this list" else "No other channels are online");
        showBanner();
        return;
    };
    last_skipped = s.skipped;
    tuneIndex(s.index);
}

fn tuneIndex(i: usize) void {
    if (i >= list.len) return;
    const ch = list[i];
    zapping = true;
    pending = i;
    defer {
        zapping = false;
        pending = null;
    }
    @import("iptv.zig").playRecord(ch);
    resumeIfPaused();
}

/// Tune the typed channel number.
fn commitDigits() void {
    const n = digits.number() orelse return;
    digits.clear();
    const i = pure.indexForNumber(n, list.len) orelse {
        var buf: [48]u8 = undefined;
        state.showToast(std.fmt.bufPrint(&buf, "No channel {d}", .{n}) catch "No such channel");
        showBanner();
        return;
    };
    if (current != null and current.? == i) {
        showBanner();
        return;
    }
    last_skipped = 0;
    tuneIndex(i);
}

pub fn back() void {
    if (!active() or !has_previous) {
        state.showToast("No previous channel");
        return;
    }
    const prev = previous;
    last_skipped = 0;
    if (indexOf(list, urlOf(&prev))) |i| return tuneIndex(i);
    // Previous channel came from another list: tune it and adopt its list.
    @import("iptv.zig").playRecord(prev);
    resumeIfPaused();
}

/// Seek to the live edge and resume.
pub fn goLive() void {
    if (!active()) return;
    const p = state.app.players.items[state.app.active_player_idx];
    var cache_end: f64 = 0;
    if (c.mpv.mpv_get_property(p.mpv_ctx, "demuxer-cache-time", c.mpv.MPV_FORMAT_DOUBLE, &cache_end) >= 0 and cache_end > 0) {
        var cmd: [64]u8 = undefined;
        if (@import("opal-fmt").bufPrintZ(&cmd, "seek {d:.3} absolute", .{lag.liveTarget(cache_end)})) |z| {
            _ = c.mpv.mpv_command_string(p.mpv_ctx, z.ptr);
        } else |_| {}
    }
    _ = c.mpv.mpv_command_string(p.mpv_ctx, "set pause no");
    lag.behind = 0;
    showBanner();
}

/// mpv carries `pause` across loadfile — a zap while paused would otherwise
/// land on a frozen channel.
fn resumeIfPaused() void {
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    _ = c.mpv.mpv_command_string(p.mpv_ctx, "set pause no");
}

/// Per-frame upkeep from the OSD: commit typed digits after the pause.
pub fn tick(now_ms: i64) void {
    if (digits.due(now_ms)) {
        if (active()) commitDigits() else digits.clear();
    }
}

/// Throttled live-edge sample (twice a second is plenty for a seconds readout).
pub fn sampleLag(now_ms: i64) void {
    const S = struct {
        var last_ms: i64 = 0;
    };
    if (now_ms - S.last_ms < 500) return;
    S.last_ms = now_ms;
    if (!active()) return;
    const p = state.app.players.items[state.app.active_player_idx];
    var pos: f64 = -1;
    var cache_end: f64 = 0;
    if (c.mpv.mpv_get_property(p.mpv_ctx, "time-pos", c.mpv.MPV_FORMAT_DOUBLE, &pos) < 0) return;
    if (c.mpv.mpv_get_property(p.mpv_ctx, "demuxer-cache-time", c.mpv.MPV_FORMAT_DOUBLE, &cache_end) < 0) return;
    _ = lag.sample(pos, cache_end);
}

// ══════════════════════════════════════════════════════════
// Keyboard (ui/input.zig calls this before the player shortcuts)
// ══════════════════════════════════════════════════════════

/// Live TV keys, translated from the toolkit's key codes by ui/input.zig so
/// this service does not depend on presentation types.
pub const Key = union(enum) { digit: u8, page_up, page_down, enter, backspace, l, tab };

/// Returns true when the key was a Live TV key and has been consumed. The
/// caller has already excluded Ctrl/Alt/Command chords.
pub fn handleKey(key: Key, shift: bool) bool {
    if (!ownsKeys()) return false;
    const now_ms = io.milliTimestamp();
    if (key == .digit) {
        if (shift) return false; // Shift+3 = cycle audio, etc.
        digits.push(key.digit, now_ms);
        state.wakeUi();
        return true;
    }
    if (shift) return false;
    switch (key) {
        .page_up => zap(.next),
        .page_down => zap(.prev),
        .enter => {
            if (!digits.pending()) return false;
            commitDigits();
        },
        .backspace => {
            if (digits.pending()) {
                digits.clear();
                state.wakeUi();
            } else back();
        },
        .l => goLive(),
        .tab => showBanner(),
        .digit => unreachable,
    }
    return true;
}
