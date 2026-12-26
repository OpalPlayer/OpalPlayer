//! UIKit owns text shaping, the scrolling lyrics and transport touches. The
//! shared player remains the only playback clock and owner of mpv commands.
const std = @import("std");
const state = @import("../core/state.zig");
const queue = @import("../services/music_queue_ios.zig");
const lyrics = @import("../services/lyrics.zig");
const Player = @import("../player/player.zig").MediaPlayer;
const mpv = @import("../core/c.zig").mpv;
extern fn opal_audio_open(u64, [*]const u8, usize, [*]const u8, usize, [*]const u8, usize, bool, bool) void;
extern fn opal_audio_list_reset(bool, c_int) void;
extern fn opal_audio_list_item([*]const u8, usize, [*]const u8, usize, bool) void;
extern fn opal_audio_hide() void;
extern fn opal_audio_line([*]const u8, usize, u32) void;
extern fn opal_audio_loaded() void;
extern fn opal_audio_tick(f64, f64, bool, bool, bool, c_int, *f64) c_int;

var serial: ?u64 = null;
var sent_lines = false;
var catalog = false;

fn hide() bool {
    if (serial != null) opal_audio_hide();
    serial = null;
    return false;
}

pub fn render() bool {
    if (state.app.router.current != .player or state.app.active_player_idx >= state.app.players.items.len) return hide();
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.provider != .mpv or (!p.audio_only_intent and !(p.cached_vid_no and p.texture == null and !p.is_loading and p.current_url_len > 0))) return hide();
    const title = p.np_title[0..p.np_title_len];
    const artist = p.np_subtitle[0..p.np_subtitle_len];
    if (serial != p.load_serial) {
        serial = p.load_serial;
        sent_lines = false;
        catalog = queue.matches(p);
        var buf: [512]u8 = undefined;
        const name = if (title.len > 0) title else p.playbackDisplayTitle(&buf);
        opal_audio_open(p.load_serial, name.ptr, name.len, artist.ptr, artist.len, &p.np_art_url, p.np_art_url_len, catalog or p.playback_origin == .queue, p.playback_origin == .live);
        updateList();
    }
    if (!sent_lines and lyrics.hasLyricsFor(artist, title)) {
        // This snapshot is about 400 KiB. Only allocate it when a new track
        // publishes lyrics, never in the call stack shared by all iOS views.
        const snap = @import("dvui").currentWindow().arena().alloc(lyrics.LyricLine, 400) catch return true;
        const n = lyrics.snapshot(snap);
        for (snap[0..n]) |*line| opal_audio_line(line.slice().ptr, line.slice().len, line.ms);
        opal_audio_loaded();
        sent_lines = true;
    }
    const pos = if (std.math.isFinite(p.last_seen_pos)) @max(0, p.last_seen_pos) else 0;
    const dur = if (p.playback_origin != .live and std.math.isFinite(p.cached_duration)) @max(0, p.cached_duration) else 0;
    const index = if (sent_lines) lyrics.currentIndex(@intFromFloat(@min(pos * 1000, std.math.maxInt(u32)))) else null;
    var seek: f64 = 0;
    const failed = p.load_error_len > 0;
    switch (opal_audio_tick(pos, dur, p.cached_paused, p.is_loading or p.cached_paused_for_cache, failed, if (index) |i| @intCast(i) else -1, &seek)) {
        1 => state.app.router.leavePlayer(),
        2 => if (failed) {
            if (catalog) queue.replay() else _ = mpv.mpv_command_string(p.mpv_ctx, "playlist-play-index current");
        } else p.togglePause(),
        3 => relative(p, -1),
        4 => relative(p, 1),
        5 => {
            var cmd: [64]u8 = undefined;
            const str = @import("opal-fmt").bufPrintZ(&cmd, "seek {d:.2} absolute", .{seek}) catch return true;
            _ = mpv.mpv_command_string(p.mpv_ctx, str.ptr);
        },
        8 => {
            queue.toggleShuffle();
            updateList();
        },
        9 => {
            queue.repeat = queue.repeat.cycled();
            updateList();
        },
        100...299 => |tag| if (catalog) queue.choose(@intCast(tag - 100)),
        else => {},
    }
    return true;
}

fn updateList() void {
    opal_audio_list_reset(queue.shuffled, @backingInt(queue.repeat));
    if (!catalog) return;
    for (0..queue.count) |i| {
        const row = queue.rowAt(i);
        opal_audio_list_item(&row.title, row.title_len, &row.artist, row.artist_len, queue.selectedAt(i));
    }
}

fn relative(p: *Player, dir: i32) void {
    if (p.playback_origin == .queue) {
        _ = @import("../services/queue.zig").playRelative(p, dir);
    } else if (catalog) {
        queue.step(dir, false);
    } else {
        _ = mpv.mpv_command_string(p.mpv_ctx, if (dir < 0) "seek -15 relative" else "seek 15 relative");
    }
}
