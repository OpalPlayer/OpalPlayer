//! An in-memory snapshot keeps Up Next stable while the user browses elsewhere.
//! Store provider rows, never authenticated server stream URLs.
const std = @import("std");
const music = @import("music_subsonic.zig");
const pure = @import("music_subsonic_pure.zig");
const playlist = @import("../player/playlist_pure.zig");
const Player = @import("../player/player.zig").MediaPlayer;
const state = @import("../core/state.zig");

var rows: [200]pure.MusicSong = undefined;
pub var count: usize = 0;
var selected: u8 = 0;
var current: usize = 0;
var identity: u64 = 0;
var advancing = false;

pub fn isAdvancing() bool {
    return advancing;
}
pub var shuffled = false;
pub var repeat: playlist.RepeatMode = .off;
var order: [rows.len]u32 = undefined;

pub fn capture(song: *const pure.MusicSong, source: u8, url: []const u8) void {
    if (!state.onPlayOwnerThread()) return;
    identity = std.hash.Wyhash.hash(0, url);
    if (advancing) return;
    const snapshot = music.copyResultSnapshot(&rows);
    selected = snapshot.source;
    count = snapshot.count;
    current = for (rows[0..count], 0..) |*row, i| {
        if (music.rowSource(row, selected) == source and pure.sameTrack(row, song)) break i;
    } else blk: {
        rows[0] = song.*;
        selected = source;
        count = 1;
        break :blk 0;
    };
    if (shuffled) randomize();
}

pub fn matches(p: *const Player) bool {
    return count > 0 and p.audio_only_intent and p.current_url_len > 0 and identity == std.hash.Wyhash.hash(0, p.current_url[0..p.current_url_len]);
}

fn randomize() void {
    playlist.buildShuffleOrder(order[0..count], @intCast(@import("../core/io_global.zig").milliTimestamp()));
    for (order[0..count], 0..) |idx, i| if (idx == current) {
        std.mem.swap(u32, &order[0], &order[i]);
        break;
    };
}
pub fn toggleShuffle() void {
    shuffled = !shuffled;
    if (shuffled) randomize();
}
pub fn rowAt(i: usize) *const pure.MusicSong {
    return &rows[if (shuffled) order[i] else i];
}
pub fn selectedAt(i: usize) bool {
    return rowAt(i) == &rows[current];
}
pub fn choose(i: usize) void {
    if (i < count) play(if (shuffled) order[i] else i);
}
fn play(idx: usize) void {
    advancing = true;
    defer advancing = false;
    current = idx;
    const row = &rows[idx];
    music.playCopiedSong(row.*, music.rowSource(row, selected));
}
pub fn replay() void {
    play(current);
}
pub fn step(dir: i32, automatic: bool) void {
    if (count == 0) return;
    const mode: playlist.RepeatMode = if (automatic) repeat else .all;
    const sequence = if (shuffled) order[0..count] else null;
    const target = if (dir < 0) playlist.prevIndex(current, count, mode, sequence) else playlist.nextIndex(current, count, mode, sequence);
    if (target) |idx| play(idx);
}
