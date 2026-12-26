//! Resolve provider pages off the UI thread. Only the active load may consume
//! its short-lived audio URL. The player's durable identity stays the song page.
const std = @import("std");
const state = @import("../core/state.zig");
const workers = @import("../core/workers.zig");
const alloc = @import("../core/alloc.zig").allocator;
const js = @import("music_jiosaavn_pure.zig");
const fetch = @import("reliable_fetch.zig").fetch;

const Job = struct {
    serial: u64,
    request: [512]u8 = undefined,
    len: usize = 0,
};
const Result = struct {
    serial: u64,
    url: [4096]u8 = undefined,
    len: usize = 0,
};
var latest = std.atomic.Value(u64).init(0);
var mutex: @import("../core/sync.zig").Mutex = .{};
var result: ?Result = null;

pub fn start(page: []const u8, player: *@import("../player/player.zig").MediaPlayer) void {
    var job: Job = .{ .serial = player.load_serial };
    latest.store(job.serial, .release);
    job.len = (js.songRequest(page, &job.request) orelse return player.setLoadError("Invalid JioSaavn song link")).len;
    workers.spawn(worker, .{job}) catch player.setLoadError("Unable to start music playback");
}

fn worker(job: Job) void {
    var resolved: Result = .{ .serial = job.serial };
    resolved.len = resolve(job, &resolved.url) orelse 0;
    if (workers.isQuitting()) return;
    mutex.lock();
    defer mutex.unlock();
    if (latest.load(.acquire) != job.serial) return;
    result = resolved;
    state.wakeUi();
}

fn resolve(job: Job, out: []u8) ?usize {
    const cancel = @import("../core/bounded_process.zig").CancelEpoch{ .epoch64 = .{ .value = &latest, .expected = job.serial } };
    const buffer = alloc.alloc(u8, 512 * 1024) catch return null;
    defer alloc.free(buffer);
    var form: [3200]u8 = undefined;
    const post = blk: {
        const page = fetch(job.request[0..job.len], buffer, .{ .timeout_secs = 8, .cancel_epoch = cancel, .impersonate = false }) orelse return null;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, page, .{}) catch return null;
        defer parsed.deinit();
        break :blk js.authForm(parsed.value, &form) orelse return null;
    };
    const body = fetch(js.API, buffer, .{
        .secret_post_body = post,
        .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .timeout_secs = 8,
        .cancel_epoch = cancel,
        .impersonate = false,
    }) orelse return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return null;
    defer parsed.deinit();
    const url = js.audioUrl(parsed.value) orelse return null;
    if (url.len > out.len) return null;
    @memcpy(out[0..url.len], url);
    return url.len;
}

pub fn drainResolved() void {
    mutex.lock();
    const pending = result;
    result = null;
    mutex.unlock();
    const ready = pending orelse return;
    if (ready.serial != latest.load(.acquire)) return;
    for (state.app.players.items) |player| {
        if (player.load_serial != ready.serial) continue;
        if (ready.len == 0) return player.setLoadError("Couldn't get audio from JioSaavn. Try another track.");
        player.commitPlayback(.{ .url = ready.url[0..ready.len] });
        return;
    }
}
