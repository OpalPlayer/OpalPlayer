//! Offline YouTube feed performance fixtures. Hidden SDL window, no HTTP, no
//! yt-dlp, no user config: rows, decoded thumbnails and the InnerTube payload
//! are generated here, and thumbnail requests are counted instead of fetched.
//! Prints p50/p95 frame times and SWR-refresh artwork churn so before/after
//! numbers are comparable (`zig build test-youtube-performance`).
const std = @import("std");
const dvui = @import("dvui");
const io = @import("../core/io_global.zig");
const workers = @import("../core/workers.zig");
const state = @import("../core/state.zig");
const youtube = @import("youtube.zig");
const alloc = youtube.alloc;

const THUMB_W: u32 = 320; // mqdefault.jpg, what the grid requests
const THUMB_H: u32 = 180;

const words = [_][]const u8{ "lofi", "beats", "to", "study", "and", "relax", "official", "music", "video", "live", "session", "the", "best", "of", "2026", "highlights", "full", "album", "remastered", "documentary", "how", "build", "a", "synth", "from", "scratch", "jazz", "piano", "night", "drive" };

fn field(buffer: []u8, length: *usize, value: []const u8) void {
    length.* = @min(buffer.len, value.len);
    @memcpy(buffer[0..length.*], value[0..length.*]);
}

fn videoId(index: usize, out: *[11]u8) []const u8 {
    _ = std.fmt.bufPrint(out, "fx{d:0>9}", .{index}) catch unreachable;
    return out;
}

fn titleFor(index: usize, out: []u8) []const u8 {
    var w: usize = 0;
    const n = 4 + (index * 7) % 11;
    for (0..n) |k| {
        const word = words[(index * 13 + k * 5) % words.len];
        if (w + word.len + 1 >= out.len) break;
        if (k > 0) {
            out[w] = ' ';
            w += 1;
        }
        @memcpy(out[w..][0..word.len], word);
        w += word.len;
    }
    return out[0..w];
}

fn fixtureItem(index: usize) state.YtItem {
    var item: state.YtItem = .{ .duration = @intCast(61 + (index * 97) % 7200), .views = @intCast(1000 + index * 123_457) };
    var id: [11]u8 = undefined;
    field(&item.video_id, &item.video_id_len, videoId(index, &id));
    var tbuf: [128]u8 = undefined;
    field(&item.title, &item.title_len, titleFor(index, &tbuf));
    var ubuf: [64]u8 = undefined;
    field(&item.uploader, &item.uploader_len, std.fmt.bufPrint(&ubuf, "Fixture channel {d}", .{index % 17}) catch "Fixture");
    field(&item.channel_id, &item.channel_id_len, "UCfixturechannel000000");
    return item;
}

fn thumbPixels(index: usize) ![]u8 {
    const pixels = try alloc.alloc(u8, THUMB_W * THUMB_H * 4);
    for (0..THUMB_W * THUMB_H) |p| {
        pixels[p * 4] = @intCast(30 + (index * 23) % 200);
        pixels[p * 4 + 1] = @intCast((p / THUMB_W) % 256);
        pixels[p * 4 + 2] = @intCast(90 + (index * 11) % 150);
        pixels[p * 4 + 3] = 255;
    }
    return pixels;
}

fn thumbTexture(index: usize) !dvui.Texture {
    const pixels = try thumbPixels(index);
    defer alloc.free(pixels);
    return try dvui.Texture.fromImageSource(.{ .pixels = .{ .rgba = pixels, .width = THUMB_W, .height = THUMB_H, .interpolation = .linear } });
}

const Seed = enum { textured, decoded, bare };

fn seedRows(count: usize, seed: Seed) !void {
    for (0..count) |i| {
        var item = fixtureItem(i);
        switch (seed) {
            .textured => {
                item.thumb_tex = try thumbTexture(i);
                item.thumb_w = THUMB_W;
                item.thumb_h = THUMB_H;
            },
            .decoded => {
                item.thumb_pixels = try thumbPixels(i);
                item.thumb_w = THUMB_W;
                item.thumb_h = THUMB_H;
            },
            .bare => {},
        }
        var ymd: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&ymd, "2026{d:0>2}{d:0>2}", .{ 1 + i % 11, 1 + i % 27 }) catch unreachable;
        youtube.appendFixtureRowForTest(item, &ymd);
    }
}

/// A search response in the real `videoRenderer` shape, padded to the
/// ~37 KB-per-row volume of a live payload (menus, overlays, tracking).
fn innerTubeFixture(count: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"contents\":{\"itemSectionRenderer\":{\"contents\":[");
    const pad = try alloc.alloc(u8, 36 * 1024);
    defer alloc.free(pad);
    @memset(pad, 'x');
    for (0..count) |i| {
        var id: [11]u8 = undefined;
        var tbuf: [128]u8 = undefined;
        if (i > 0) try out.append(alloc, ',');
        const row = try std.fmt.allocPrint(alloc,
            \\{{"videoRenderer":{{"videoId":"{s}","thumbnail":{{"thumbnails":[{{"url":"https://i.ytimg.com/vi/{s}/hq720.jpg"}}]}},"title":{{"runs":[{{"text":"{s}"}}]}},"longBylineText":{{"runs":[{{"text":"Fixture channel {d}","navigationEndpoint":{{"browseEndpoint":{{"browseId":"UCfixturechannel000000"}}}}}}]}},"publishedTimeText":{{"simpleText":"{d} weeks ago"}},"lengthText":{{"simpleText":"{d}:{d:0>2}"}},"viewCountText":{{"simpleText":"{d} views"}},"trackingParams":"{s}"}}}}
        , .{ videoId(i, &id), videoId(i, &id), titleFor(i, &tbuf), i % 17, 1 + i % 30, 1 + i % 59, i % 60, 1000 + i * 123_457, pad });
        defer alloc.free(row);
        try out.appendSlice(alloc, row);
    }
    try out.appendSlice(alloc, "]}}}");
    return out.toOwnedSlice(alloc);
}

const Harness = struct {
    backend: dvui.backend,
    window: dvui.Window,
    frame: usize = 0,
    /// Rows to seed inside the first frame (textures need a live window).
    pending_seed: ?struct { count: usize, seed: Seed } = null,
    /// Milliseconds spent inside youtube.renderContent on the last frame.
    build_ms: f64 = 0,
    /// One pointer move delivered inside the next frame.
    pointer: ?dvui.Point.Physical = null,

    fn init(self: *Harness, width: u32, height: u32) !void {
        self.backend = try dvui.backend.initWindow(.{ .io = io.io(), .org = "debpalash", .app = "Opal-fixture", .persist_window_geometry = false, .size = .{ .w = @floatFromInt(width), .h = @floatFromInt(height) }, .vsync = false, .title = "Opal YouTube feed benchmark", .hidden = true });
        self.window = try dvui.Window.init(@src(), alloc, self.backend.backend(), .{});
        self.frame = 0;
        self.pending_seed = null;
        self.pointer = null;
        @import("../ui/theme.zig").markUiThread();
    }

    fn deinit(self: *Harness) void {
        self.window.deinit();
        self.backend.deinit();
    }

    /// One full frame of the feed; returns wall milliseconds.
    fn draw(self: *Harness, wheel: f32, last: bool) !f64 {
        const started = std.Io.Clock.awake.now(io.io()).toNanoseconds();
        self.frame += 1;
        try self.window.begin(@as(i128, @intCast(self.frame)) * 16_666_667);
        if (self.pending_seed) |p| {
            self.pending_seed = null;
            try seedRows(p.count, p.seed);
        }
        if (self.pointer) |pt| {
            self.pointer = null;
            _ = try self.window.addEventMouseMotion(.{ .pt = pt });
        }
        if (wheel != 0) {
            const r = dvui.windowRectPixels();
            _ = try self.window.addEventMouseMotion(.{ .pt = .{ .x = r.w / 2, .y = r.h / 2 } });
            _ = try self.window.addEventMouseWheel(wheel, .vertical, null);
        }
        @import("../ui/components.zig").beginFrame();
        @import("../ui/theme.zig").setTheme();
        const build_start = std.Io.Clock.awake.now(io.io()).toNanoseconds();
        youtube.renderContent();
        self.build_ms = @as(f64, @floatFromInt(std.Io.Clock.awake.now(io.io()).toNanoseconds() - build_start)) / 1_000_000;
        self.window.endRendering(.{});
        if (last) youtube.clearFeedFixtureForTest();
        _ = try self.window.end(.{});
        return @as(f64, @floatFromInt(std.Io.Clock.awake.now(io.io()).toNanoseconds() - started)) / 1_000_000;
    }
};

fn percentile(sorted: []const f64, p: f64) f64 {
    const idx: usize = @intFromFloat(@floor(p * @as(f64, @floatFromInt(sorted.len - 1))));
    return sorted[idx];
}

fn setup() void {
    state.app.content_cache_enabled = false;
    state.app.reduce_motion = false;
    state.app.ui_scale = 1;
    youtube.setFeedFixtureForTest(true);
}

test "Native YouTube feed performance offline warmed scroll frames" {
    for ([_][2]u32{ .{ 1360, 1000 }, .{ 640, 800 } }) |size| {
        workers.init();
        defer workers.finishShutdown();
        var h: Harness = undefined;
        try h.init(size[0], size[1]);
        defer h.deinit();
        setup();
        h.pending_seed = .{ .count = 200, .seed = .textured };
        // Warm: layout, glyph atlas, text-size caches.
        for (0..8) |_| _ = try h.draw(0, false);
        var timings: [120]f64 = undefined;
        var builds: [120]f64 = undefined;
        for (&timings, &builds, 0..) |*t, *b, i| {
            t.* = try h.draw(if (i % 60 < 30) -120 else 120, false);
            b.* = h.build_ms;
        }
        _ = try h.draw(0, true);
        workers.beginShutdownAndDrain(800);
        std.mem.sort(f64, &timings, {}, std.sort.asc(f64));
        std.mem.sort(f64, &builds, {}, std.sort.asc(f64));
        std.debug.print("YouTube feed scroll {d}x{d}, 200 textured rows, 120 warmed frames: frame p50={d:.3}ms p95={d:.3}ms max={d:.3}ms; feed build p50={d:.3}ms p95={d:.3}ms\n", .{ size[0], size[1], percentile(&timings, 0.5), percentile(&timings, 0.95), timings[timings.len - 1], percentile(&builds, 0.5), percentile(&builds, 0.95) });
        try std.testing.expectEqual(@as(usize, 0), youtube.fixtureThumbRequestsForTest());
    }
}

test "Native YouTube feed performance offline thumbnail burst while scrolling" {
    workers.init();
    defer workers.finishShutdown();
    var h: Harness = undefined;
    try h.init(1360, 1000);
    defer h.deinit();
    setup();
    // Every row's JPEG has just been decoded by a worker: the UI thread now
    // owns the upload, while the user keeps scrolling.
    h.pending_seed = .{ .count = 200, .seed = .decoded };
    // Seeding frame: fixture pixel generation makes it untimed, but it renders
    // (and uploads) like any other, so it counts toward completion.
    _ = try h.draw(0, false);
    var first_full: ?usize = null;
    var missing_frames: usize = 0;
    var missing_cards: usize = 0;
    {
        const v = youtube.fixtureVisibleForTest();
        if (v.missing > 0) {
            missing_frames += 1;
            missing_cards += v.missing;
        } else first_full = 1;
    }
    var timings: [90]f64 = undefined;
    for (&timings, 0..) |*t, i| {
        t.* = try h.draw(if (i >= 10) -120 else 0, false);
        const v = youtube.fixtureVisibleForTest();
        if (v.missing > 0) {
            missing_frames += 1;
            missing_cards += v.missing;
        } else if (first_full == null and v.rows > 0) first_full = i + 2;
    }
    _ = try h.draw(0, true);
    workers.beginShutdownAndDrain(800);
    std.mem.sort(f64, &timings, {}, std.sort.asc(f64));
    std.debug.print("YouTube feed thumbnail burst 1360x1000, 200 decoded rows, 90 frames: first-viewport-complete frame={?d} frames-with-placeholders={d} placeholder-card-frames={d} p50={d:.3}ms p95={d:.3}ms max={d:.3}ms\n", .{ first_full, missing_frames, missing_cards, percentile(&timings, 0.5), percentile(&timings, 0.95), timings[timings.len - 1] });
}

test "Native YouTube feed performance offline stale-while-revalidate refresh" {
    workers.init();
    defer workers.finishShutdown();
    var h: Harness = undefined;
    try h.init(1360, 1000);
    defer h.deinit();
    setup();
    const json = try innerTubeFixture(20);
    defer alloc.free(json);
    youtube.setInnerTubeFixtureForTest(json);
    // The grid already shows the previous (cached) feed with artwork.
    h.pending_seed = .{ .count = 20, .seed = .textured };
    for (0..4) |_| _ = try h.draw(0, false);
    try std.testing.expectEqual(@as(usize, 0), youtube.fixtureVisibleForTest().missing);

    // Background revalidation of the same feed (TTL expiry / tab re-entry).
    const started = std.Io.Clock.awake.now(io.io()).toNanoseconds();
    youtube.fetchYoutube("trending music");
    var placeholder_frames: usize = 0;
    var placeholder_cards: usize = 0;
    var min_rows: usize = std.math.maxInt(usize);
    var frames: usize = 0;
    var done_ms: f64 = 0;
    var timings: [60]f64 = undefined;
    // At least 60 frames, and until the worker settles on a loaded machine.
    while (frames < timings.len or (state.app.yt.is_loading.load(.acquire) and frames < 2000)) {
        const ms = try h.draw(0, false);
        if (frames < timings.len) timings[frames] = ms;
        frames += 1;
        min_rows = @min(min_rows, youtube.resultCount());
        const v = youtube.fixtureVisibleForTest();
        if (v.missing > 0) {
            placeholder_frames += 1;
            placeholder_cards += v.missing;
        }
        if (done_ms == 0 and !state.app.yt.is_loading.load(.acquire)) done_ms = @as(f64, @floatFromInt(std.Io.Clock.awake.now(io.io()).toNanoseconds() - started)) / 1_000_000;
        // Let the worker run between frames like a real 60 Hz loop would.
        io.sleep(2 * std.time.ns_per_ms);
    }
    const requests = youtube.fixtureThumbRequestsForTest();
    try std.testing.expect(!state.app.yt.is_loading.load(.acquire));
    try std.testing.expectEqual(@as(usize, 20), youtube.resultCount());
    // The live rows replaced the seeded ones (only live rows carry a URL)...
    for (0..20) |i| try std.testing.expect(youtube.resultRow(i).?.thumbnail_url_len > 0);
    // ...without the grid ever shrinking, blanking artwork, or refetching it.
    try std.testing.expectEqual(@as(usize, 20), min_rows);
    try std.testing.expectEqual(@as(usize, 0), placeholder_frames);
    try std.testing.expectEqual(@as(usize, 0), requests);
    _ = try h.draw(0, true);
    workers.beginShutdownAndDrain(800);
    std.mem.sort(f64, &timings, {}, std.sort.asc(f64));
    std.debug.print("YouTube feed SWR refresh 1360x1000, 20 rows (~{d} KB payload): worker done={d:.2}ms min-rows-during-swap={d} frames-with-placeholders={d} placeholder-card-frames={d} thumbnail-refetches={d} p50={d:.3}ms max={d:.3}ms\n", .{ json.len / 1024, done_ms, min_rows, placeholder_frames, placeholder_cards, requests, percentile(&timings, 0.5), timings[timings.len - 1] });
}

test "Native YouTube feed performance offline hover dwell prefetch" {
    workers.init();
    defer workers.finishShutdown();
    var h: Harness = undefined;
    try h.init(1360, 1000);
    defer h.deinit();
    setup();
    h.pending_seed = .{ .count = 40, .seed = .textured };
    for (0..3) |_| _ = try h.draw(0, false);
    // Rest the pointer on the first card's artwork (no wheel): a short pass
    // must not prefetch, a ~200 ms dwell prefetches exactly once.
    h.pointer = .{ .x = 120, .y = 160 };
    var timings: [40]f64 = undefined;
    var prefetch_at_ms: ?i64 = null;
    const started = io.monotonicMilliTimestamp();
    for (&timings) |*t| {
        t.* = try h.draw(0, false);
        if (prefetch_at_ms == null and youtube.fixturePrefetchesForTest() > 0) prefetch_at_ms = io.monotonicMilliTimestamp() - started;
        io.sleep(10 * std.time.ns_per_ms);
    }
    const hovered_len = youtube.fixtureHoveredForTest().len;
    const prefetches = youtube.fixturePrefetchesForTest();
    _ = try h.draw(0, true);
    workers.beginShutdownAndDrain(800);
    std.mem.sort(f64, &timings, {}, std.sort.asc(f64));
    std.debug.print("YouTube feed hover dwell 1360x1000: hovered-id-len={d} prefetches={d} first-prefetch-after={?d}ms p50={d:.3}ms max={d:.3}ms\n", .{ hovered_len, prefetches, prefetch_at_ms, percentile(&timings, 0.5), timings[timings.len - 1] });
    try std.testing.expectEqual(@as(usize, 11), hovered_len);
    try std.testing.expectEqual(@as(usize, 1), prefetches);
    try std.testing.expect(prefetch_at_ms.? >= 150);
}
