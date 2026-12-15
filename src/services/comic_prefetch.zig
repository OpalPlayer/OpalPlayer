//! The next chapter's pages, fetched while the current one is read, so
//! "Read next chapter" opens without waiting. Once the open chapter has every
//! page, its next chapter's page addresses are found (MangaDex, Suwayomi,
//! Madara, MangaThemesia, HeanCms) and the images downloaded into memory.
//! Opening that chapter takes the pages from here instead of the network.
//! One chapter is held at a time, up to MAX_BYTES.
const std = @import("std");
const alloc = @import("../core/alloc.zig").allocator;
const workers = @import("../core/workers.zig");
const state = @import("../core/state.zig");
const chapters = @import("comic_chapters_pure.zig");
const pure = @import("comics_pure.zig");
const suwayomi = @import("manga_suwayomi_pure.zig");
const madara = @import("manga_madara_pure.zig");
const mt = @import("manga_themesia_pure.zig");
const heancms = @import("manga_heancms_pure.zig");

/// Encoded page bytes held for the next chapter.
pub const MAX_BYTES: usize = 48 * 1024 * 1024;
/// Pages fetched at once: a quiet second stream beside reading.
const WORKERS = 2;

var mutex: @import("../core/sync.zig").Mutex = .{};
var route_buf: [512]u8 = undefined;
var route_len: usize = 0;
var pages: [state.MAX_COMIC_PAGES]?[]u8 = @splat(null);
var page_count: usize = 0;
var held_bytes: usize = 0;
/// Bumped for each new chapter, so a superseded worker stops.
var generation = std.atomic.Value(u32).init(0);

/// The next chapter's route, when its source can be preloaded.
pub fn preloadable(route: []const u8) bool {
    const split = chapters.splitRoute(route);
    if (split.chapter == null) return false;
    return pure.mangaIdFromRoute(split.series) != null or suwayomi.mangaIdFromRoute(split.series) != null or
        madara.mangaUrlFromRoute(split.series) != null or std.mem.startsWith(u8, split.series, mt.SCHEME) or
        heancms.slugFromRoute(split.series) != null or std.mem.startsWith(u8, split.series, "weebcentral:");
}

/// Start preloading `route` (the open chapter's next). Nothing when it is
/// already held or on its way, or its source cannot be preloaded.
pub fn start(route: []const u8) void {
    if (route.len == 0 or route.len > route_buf.len or !preloadable(route)) return;
    mutex.lock();
    if (route_len == route.len and std.mem.eql(u8, route_buf[0..route_len], route)) {
        mutex.unlock();
        return;
    }
    clearLocked();
    @memcpy(route_buf[0..route.len], route);
    route_len = route.len;
    const gen = generation.fetchAdd(1, .acq_rel) +% 1;
    mutex.unlock();
    var job: Job = .{ .gen = gen };
    @memcpy(job.route[0..route.len], route);
    job.route_len = route.len;
    workers.spawn(preloadWorker, .{job}) catch {};
}

/// Page `i` of `route` if it was preloaded; the caller owns the bytes. Only
/// when the chapter opened has the page count the preload found, so a page
/// can never land in the wrong place.
pub fn take(route: []const u8, i: usize, count: usize) ?[]u8 {
    mutex.lock();
    defer mutex.unlock();
    if (route_len != route.len or !std.mem.eql(u8, route_buf[0..route_len], route)) return null;
    if (count != page_count or i >= page_count) return null;
    const bytes = pages[i] orelse return null;
    pages[i] = null;
    held_bytes -= bytes.len;
    return bytes;
}

/// How many pages of `route` are held (tests, the API).
pub fn heldPages(route: []const u8) usize {
    mutex.lock();
    defer mutex.unlock();
    if (route_len != route.len or !std.mem.eql(u8, route_buf[0..route_len], route)) return 0;
    var n: usize = 0;
    for (pages[0..page_count]) |p| if (p != null) {
        n += 1;
    };
    return n;
}

/// Drop everything held (shutdown).
pub fn clear() void {
    mutex.lock();
    defer mutex.unlock();
    clearLocked();
    route_len = 0;
    _ = generation.fetchAdd(1, .acq_rel);
}

fn clearLocked() void {
    for (&pages) |*p| if (p.*) |bytes| {
        alloc.free(bytes);
        p.* = null;
    };
    page_count = 0;
    held_bytes = 0;
}

const Job = struct { gen: u32, route: [512]u8 = undefined, route_len: usize = 0 };

const Urls = struct {
    urls: [state.MAX_COMIC_PAGES][512]u8 = undefined,
    lens: [state.MAX_COMIC_PAGES]usize = @splat(0),
    count: usize = 0,
    /// The chapter's address, for image servers that want it (Madara,
    /// MangaThemesia), as the reader sends it.
    referer: [512]u8 = undefined,
    referer_len: usize = 0,
    next: std.atomic.Value(usize) = .init(0),
};

fn current(gen: u32) bool {
    return generation.load(.acquire) == gen and !workers.isQuitting();
}

fn preloadWorker(job: Job) void {
    const route = job.route[0..job.route_len];
    const split = chapters.splitRoute(route);
    const key = split.chapter orelse return;
    const urls = alloc.create(Urls) catch return;
    defer alloc.destroy(urls);
    urls.* = .{};
    urls.count = if (pure.mangaIdFromRoute(split.series) != null)
        @import("comic_sources/mangadex.zig").chapterPageUrls(key, &urls.urls, &urls.lens)
    else if (suwayomi.mangaIdFromRoute(split.series)) |manga_id|
        @import("comic_sources/suwayomi.zig").chapterPageUrls(manga_id, key, &urls.urls, &urls.lens)
    else if (heancms.slugFromRoute(split.series)) |slug|
        @import("comic_sources/heancms.zig").chapterPageUrls(slug, key, &urls.urls, &urls.lens)
    else if (std.mem.startsWith(u8, split.series, "weebcentral:"))
        @import("comic_sources/expanded.zig").weebPageUrls(key, &urls.urls, &urls.lens)
    else if (madara.mangaUrlFromRoute(split.series) != null or std.mem.startsWith(u8, split.series, mt.SCHEME))
        @import("comic_sources/wp_manga.zig").chapterPageUrls(split.series, key, &urls.urls, &urls.lens, &urls.referer, &urls.referer_len)
    else
        0;
    if (urls.count == 0 or !current(job.gen)) return;
    {
        mutex.lock();
        defer mutex.unlock();
        if (generation.load(.acquire) != job.gen) return;
        page_count = urls.count;
    }
    var threads: [WORKERS]?std.Thread = @splat(null);
    for (&threads) |*t| t.* = workers.spawnLegacy(fetchPages, .{ urls, job.gen }) catch null;
    for (&threads) |*t| if (t.*) |th| {
        th.join();
        t.* = null;
    };
}

fn fetchPages(urls: *Urls, gen: u32) void {
    workers.enter();
    defer workers.leave();
    const buf = alloc.alloc(u8, 5 * 1024 * 1024) catch return;
    defer alloc.free(buf);
    while (current(gen)) {
        const i = urls.next.fetchAdd(1, .acq_rel);
        if (i >= urls.count) return;
        const url = urls.urls[i][0..urls.lens[i]];
        // The reader's per-host page bucket (comics_pure.pageRate), shared.
        if (pure.pageRate(url)) |rate| {
            var key_buf: [48]u8 = undefined;
            if (pure.pageRateKey(url, &key_buf)) |key| @import("../core/rate_limit.zig").acquire(key, rate);
        }
        const referer = urls.referer[0..urls.referer_len];
        const accept = [_]@import("reliable_fetch.zig").Header{.{ .name = "Accept", .value = "image/avif,image/webp,image/png,image/jpeg,*/*" }};
        const body = @import("reliable_fetch.zig").fetch(url, buf, .{
            .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
            .referer = if (referer.len > 0) referer else null,
            .headers = if (referer.len > 0) &accept else &.{},
            .timeout_secs = 15,
            .cancel_epoch = .{ .epoch32 = .{ .value = &generation, .expected = gen } },
        }) orelse continue;
        if (!pure.acceptsPageBody(body)) continue;
        mutex.lock();
        defer mutex.unlock();
        if (generation.load(.acquire) != gen) return;
        // Over budget: stop; the rest download as usual when it opens.
        if (held_bytes + body.len > MAX_BYTES) return;
        const owned = alloc.dupe(u8, body) catch return;
        pages[i] = owned;
        held_bytes += owned.len;
    }
}

test "Comic prefetch: only a named chapter of a source that lists its pages" {
    try std.testing.expect(preloadable("suwayomi:7#ch=3"));
    try std.testing.expect(preloadable("mangadex:a96676e5-8ae2-425e-b549-7f15dd34a6d8#ch=0b1c4f2e-1111-2222-3333-444455556666"));
    try std.testing.expect(!preloadable("suwayomi:7"));
    try std.testing.expect(preloadable("madara:https://x.test/manga/s/#ch=/s/ch-2/"));
    try std.testing.expect(!preloadable("https://readallcomics.example/issue-2/"));
}

test "Comic prefetch: pages are taken only for the chapter and page count held" {
    clear();
    defer clear();
    mutex.lock();
    @memcpy(route_buf[0..15], "suwayomi:7#ch=3");
    route_len = 15;
    page_count = 2;
    pages[1] = try alloc.dupe(u8, "page-two");
    held_bytes = 8;
    mutex.unlock();
    try std.testing.expect(take("suwayomi:7#ch=4", 1, 2) == null);
    try std.testing.expect(take("suwayomi:7#ch=3", 1, 3) == null);
    try std.testing.expect(take("suwayomi:7#ch=3", 0, 2) == null);
    const got = take("suwayomi:7#ch=3", 1, 2).?;
    defer alloc.free(got);
    try std.testing.expectEqualStrings("page-two", got);
    try std.testing.expect(take("suwayomi:7#ch=3", 1, 2) == null);
}
