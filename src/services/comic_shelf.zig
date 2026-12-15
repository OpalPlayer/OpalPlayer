//! The Reading shelf: series read recently (comic_library), and a background
//! refresh of their chapter lists so new chapters show without opening each
//! series. MangaDex, Suwayomi, Madara, MangaThemesia and HeanCms (Iken) lists
//! are fetched on their own; other sources update when the series is opened.
const std = @import("std");
const alloc = @import("../core/alloc.zig").allocator;
const io = @import("../core/io_global.zig");
const workers = @import("../core/workers.zig");
const library = @import("comic_library.zig");
const chapter_list = @import("comic_chapter_list.zig");
const pure = @import("comics_pure.zig");
const suwayomi = @import("manga_suwayomi_pure.zig");
const mangadex_source = @import("comic_sources/mangadex.zig");
const suwayomi_source = @import("comic_sources/suwayomi.zig");
const wp_manga_source = @import("comic_sources/wp_manga.zig");
const heancms_source = @import("comic_sources/heancms.zig");
const weeb_source = @import("comic_sources/expanded.zig");
const madara = @import("manga_madara_pure.zig");
const mt = @import("manga_themesia_pure.zig");
const heancms = @import("manga_heancms_pure.zig");

/// Series the shelf shows.
pub const SHELF_MAX = 24;
/// A list older than this is fetched again when the shelf shows.
pub const STALE_MS: i64 = 6 * 60 * 60 * 1000;
/// How often showing the shelf may start a refresh.
const AUTO_EVERY_MS: i64 = 30 * 60 * 1000;
/// Series fetched per run: MangaDex rate-limits its feed.
const REFRESH_MAX = 12;

var running = std.atomic.Value(bool).init(false);
var last_auto_ms: i64 = 0;

/// The series' source can list its chapters without opening one.
pub fn refreshable(route: []const u8) bool {
    return pure.mangaIdFromRoute(route) != null or suwayomi.mangaIdFromRoute(route) != null or
        madara.mangaUrlFromRoute(route) != null or std.mem.startsWith(u8, route, mt.SCHEME) or
        heancms.slugFromRoute(route) != null or std.mem.startsWith(u8, route, weeb_source.WEEB_SCHEME);
}

pub fn refreshing() bool {
    return running.load(.acquire);
}

/// Fetch the chapter lists of shelf series not fetched for STALE_MS (all of
/// them when `force`). One run at a time: false when one is already running.
pub fn refresh(force: bool) bool {
    if (running.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
    workers.spawn(refreshWorker, .{force}) catch {
        running.store(false, .release);
        return false;
    };
    return true;
}

/// UI thread, while the shelf is on screen: refresh stale lists, at most
/// every AUTO_EVERY_MS.
pub fn autoRefresh() void {
    const now = io.monotonicMilliTimestamp();
    if (last_auto_ms != 0 and now - last_auto_ms < AUTO_EVERY_MS) return;
    last_auto_ms = now;
    _ = refresh(false);
}

fn refreshWorker(force: bool) void {
    defer running.store(false, .release);
    const items = alloc.alloc(library.ShelfItem, SHELF_MAX) catch return;
    defer alloc.free(items);
    const n = library.loadShelf(items);
    const now = io.milliTimestamp();
    var fetched: usize = 0;
    for (items[0..n]) |*item| {
        if (fetched >= REFRESH_MAX or workers.isQuitting()) break;
        if (!force and item.listed_ms > 0 and now - item.listed_ms < STALE_MS) continue;
        const route = item.routeSlice();
        if (!refreshable(route)) continue;
        var list = chapter_list.Builder{};
        fetched += 1;
        const ok = if (pure.mangaIdFromRoute(route)) |id|
            mangadex_source.fetchList(id, &list)
        else if (suwayomi.mangaIdFromRoute(route)) |id|
            suwayomi_source.fetchList(id, &list)
        else if (madara.mangaUrlFromRoute(route)) |manga_url|
            wp_manga_source.fetchMadaraList(manga_url, &list)
        else if (std.mem.startsWith(u8, route, mt.SCHEME))
            wp_manga_source.fetchThemesiaList(route[mt.SCHEME.len..], &list)
        else if (heancms.slugFromRoute(route)) |slug|
            heancms_source.fetchList(slug, &list)
        else if (std.mem.startsWith(u8, route, weeb_source.WEEB_SCHEME))
            weeb_source.fetchWeebList(route[weeb_source.WEEB_SCHEME.len..], &list)
        else
            false;
        if (!ok) {
            list.deinit();
            continue;
        }
        chapter_list.noteRefreshed(&list, route);
    }
}

/// The line under a shelf card: where the reading stands. `unread_count`:
/// chapters listed after the one read last.
pub fn caption(out: []u8, last_title: []const u8, last_finished: bool, unread_count: u32) []const u8 {
    if (last_finished and unread_count == 0) return "Caught up";
    if (last_title.len == 0) return if (last_finished) "Read" else "Reading";
    return std.fmt.bufPrint(out, "{s} {s}", .{ if (last_finished) "Read" else "On", last_title }) catch last_title;
}

/// The card's corner badge: chapters the source added since the last read.
pub fn newBadge(out: []u8, new_count: u32) ?[]const u8 {
    if (new_count == 0) return null;
    return std.fmt.bufPrint(out, "{d} new", .{new_count}) catch null;
}

test "Comic shelf: the caption says where the reading stands" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Caught up", caption(&buf, "Ch. 9", true, 0));
    try std.testing.expectEqualStrings("Read Ch. 9", caption(&buf, "Ch. 9", true, 3));
    try std.testing.expectEqualStrings("On Ch. 4", caption(&buf, "Ch. 4", false, 5));
    try std.testing.expectEqualStrings("Reading", caption(&buf, "", false, 0));
    try std.testing.expectEqualStrings("3 new", newBadge(&buf, 3).?);
    try std.testing.expect(newBadge(&buf, 0) == null);
}

test "Comic shelf: only sources that list chapters on their own refresh" {
    try std.testing.expect(refreshable("mangadex:a96676e5-8ae2-425e-b549-7f15dd34a6d8"));
    try std.testing.expect(refreshable("suwayomi:42"));
    try std.testing.expect(refreshable("madara:https://x.test/manga/s/"));
    try std.testing.expect(!refreshable("https://readallcomics.example/series"));
}
