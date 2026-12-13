//! MangaDex: keyless JSON API. Search, the English chapter feed, and page lists
//! from the at-home server (data-saver images first).
const std = @import("std");
const state = @import("../../core/state.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const pure = @import("../comics_pure.zig");
const chapter_list = @import("../comic_chapter_list.zig");
const core = @import("../comics.zig");

// The alternative URLs belong to the chapter generation that staged them.
pub var manga_dex_saver_urls: [state.MAX_COMIC_PAGES][512]u8 = undefined;

pub var manga_dex_saver_lens: [state.MAX_COMIC_PAGES]usize = @splat(0);

pub var manga_dex_saver_gen: std.atomic.Value(u32) = .init(0);

/// Feed rows fetched per request (MangaDex's maximum) and the most releases a
/// series list holds (a 1000-chapter series with a few groups each fits).
const FEED_PAGE: u32 = 500;
const FEED_MAX_PAGES: u32 = 8;

const FeedResult = enum { listed, empty, failed };

/// Read the English feed into `list`: every release, with its number, volume
/// and scanlation group, in MangaDex's order (volume, then chapter). `.empty`
/// means MangaDex answered with no chapters it hosts: popular licensed series
/// list only links to the official publisher, which the feed leaves out.
fn collectFeed(manga_id: []const u8, list: *chapter_list.Builder) FeedResult {
    const ok = collectFeedRows(manga_id, list) orelse return .failed;
    return if (ok) .listed else .empty;
}

/// True when rows were added, false when MangaDex listed none, null when the
/// first feed page could not be read.
fn collectFeedRows(manga_id: []const u8, list: *chapter_list.Builder) ?bool {
    const feed_buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return null;
    defer alloc.free(feed_buf);
    var offset: u32 = 0;
    var pages: u32 = 0;
    while (pages < FEED_MAX_PAGES) : (pages += 1) {
        var feed_url_buf: [384]u8 = undefined;
        const feed_url = pure.buildFeedUrl(&feed_url_buf, manga_id, FEED_PAGE, offset) orelse return null;
        const feed_n = core.fetchUrl(feed_url, feed_buf);
        if (feed_n == 0 or workers.isQuitting()) return partial(list);
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, feed_buf[0..feed_n], .{ .ignore_unknown_fields = true }) catch return partial(list);
        defer parsed.deinit();
        if (parsed.value != .object) return partial(list);
        const data = parsed.value.object.get("data") orelse return partial(list);
        if (data != .array) return partial(list);
        for (data.array.items) |entry| {
            const c = pure.parseFeedChapter(entry) orelse continue;
            var label_buf: [160]u8 = undefined;
            list.add(.{ .key = c.id, .title = pure.feedChapterLabel(&label_buf, c), .group = c.group, .number = c.chapter });
        }
        const total_value = parsed.value.object.get("total");
        const total: u32 = if (total_value != null and total_value.? == .integer and total_value.?.integer > 0)
            @intCast(@min(total_value.?.integer, 100_000))
        else
            0;
        offset += @intCast(data.array.items.len);
        if (data.array.items.len == 0 or offset >= total) break;
    }
    return list.len() > 0;
}

/// A chapter's page image URLs, in reading order, for preloading the next
/// chapter (comic_prefetch). Returns how many of `urls` were filled.
pub fn chapterPageUrls(chap_id: []const u8, urls: [][512]u8, lens: []usize) usize {
    var ah_url_buf: [160]u8 = undefined;
    const ah_url = pure.buildAtHomeUrl(&ah_url_buf, chap_id) orelse return 0;
    const ah_buf = alloc.alloc(u8, 128 * 1024) catch return 0;
    defer alloc.free(ah_buf);
    const ah_n = core.fetchUrl(ah_url, ah_buf);
    if (ah_n == 0 or workers.isQuitting()) return 0;
    var base_buf: [256]u8 = undefined;
    const at_home = pure.parseAtHome(ah_buf[0..ah_n], &base_buf) orelse return 0;
    var count: usize = 0;
    var it = pure.StrIter{ .buf = at_home.files };
    while (it.next()) |file| {
        if (count >= urls.len) break;
        const url = pure.buildPageUrl(&urls[count], at_home.base_url, at_home.hash, file) orelse continue;
        lens[count] = url.len;
        count += 1;
    }
    return count;
}

/// The series' chapter list alone (the Reading shelf's refresh). False when
/// the feed could not be read or lists nothing MangaDex hosts.
pub fn fetchList(manga_id: []const u8, list: *chapter_list.Builder) bool {
    return collectFeed(manga_id, list) == .listed;
}

/// A later feed page failing keeps the chapters already read; a first page
/// failing is a failed load, not an empty series.
fn partial(list: *const chapter_list.Builder) ?bool {
    return if (list.len() > 0) true else null;
}

/// Open one chapter of a MangaDex series. `requested` is a chapter id from a
/// `#ch=` route; `legacy_offset` a feed row from an older `:N` route (saved
/// Continue rows), read against the same feed order; neither opens the first
/// chapter of the reading chain.
pub fn loadMangadexPages(series_route: []const u8, manga_id: []const u8, requested: ?[]const u8, legacy_offset: ?u32, gen: u32, failure: *core.LoadFailure) bool {
    var list = chapter_list.cached(series_route) orelse chapter_list.Builder{};
    defer list.deinit();
    var open: ?usize = if (legacy_offset) |n| (if (n < list.len()) n else null) else list.pick(requested);
    if (open == null) {
        list.deinit();
        list = .{};
        switch (collectFeed(manga_id, &list)) {
            .listed => {},
            .empty => {
                failure.* = .publisher_only;
                return false;
            },
            .failed => return false,
        }
        open = if (legacy_offset) |n| (if (n < list.len()) n else null) else list.pick(requested);
    }
    const open_row = open orelse {
        failure.* = .missing_issue;
        return false;
    };
    const row = &list.rows.items[open_row];
    var chap_id_buf: [64]u8 = undefined;
    if (row.key_len > chap_id_buf.len) return false;
    @memcpy(chap_id_buf[0..row.key_len], row.keySlice());
    const chap_id = chap_id_buf[0..row.key_len];
    var chap_name_buf: [160]u8 = undefined;
    const chap_name_len = row.title_len;
    @memcpy(chap_name_buf[0..chap_name_len], row.titleSlice());

    // ── 2. The @Home node serving that chapter's images ──
    var ah_url_buf: [160]u8 = undefined;
    const ah_url = pure.buildAtHomeUrl(&ah_url_buf, chap_id) orelse return false;

    const ah_buf = alloc.alloc(u8, 128 * 1024) catch return false;
    defer alloc.free(ah_buf);
    const ah_n = core.fetchUrl(ah_url, ah_buf);
    if (ah_n == 0 or workers.isQuitting()) return false;

    var base_buf: [256]u8 = undefined;
    const at_home = pure.parseAtHome(ah_buf[0..ah_n], &base_buf) orelse return false;
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;

    // ── 3. Stage one page URL per image ──
    const max_pages = state.app.comic.page_urls.len;
    var count: usize = 0;
    var it = pure.StrIter{ .buf = at_home.files };
    var saver = pure.StrIter{ .buf = at_home.data_saver_files };
    while (it.next()) |file| {
        if (count >= max_pages) break;
        const saver_file = saver.next();
        var page_buf: [512]u8 = undefined;
        const page_url = pure.buildPageUrl(&page_buf, at_home.base_url, at_home.hash, file) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        manga_dex_saver_lens[count] = if (saver_file) |name|
            if (pure.buildDataSaverPageUrl(&manga_dex_saver_urls[count], at_home.base_url, at_home.hash, name)) |url| url.len else 0
        else
            0;
        count += 1;
    }
    if (count == 0) {
        failure.* = .no_pages;
        return false;
    }
    manga_dex_saver_gen.store(gen, .release);
    state.app.comic.page_count = count;
    // Header "Berserk · Vol. 1 Ch. 1"; next/previous follow chapter numbers,
    // preferring the group being read when several translated a chapter.
    chapter_list.setReaderTitle(series_route, chap_name_buf[0..chap_name_len]);
    chapter_list.publish(&list, series_route, open_row);

    // MangaDex's CDN serves images without a Referer requirement, so leave
    // state.app.comic.referer empty — downloadSinglePage derives it per-origin.
    return true;
}

// ── HeanCms/Iken source config → derived hosts ──

/// Fetch + merge ONE MangaDex page (`offset` rows in), writing from slot `start`.
/// Returns the number of new rows. Worker-thread only; the JSON buffer is heap
/// allocated (a spawned thread's stack is ~512KB — see CLAUDE.md).
pub fn fetchMangadexPage(query: []const u8, offset: u32, gen: u32, start: usize) usize {
    var url_buf: [768]u8 = undefined;
    const url = pure.buildSearchUrl(&url_buf, query, core.RESULTS_PER_PAGE, offset) orelse return 0;

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    const n = core.fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseMangadexResults(json_buf[0..n], gen, start);
}

/// Parse a MangaDex `/manga` search response into sr_* from slot `start`.
/// Returns the number of NEW rows appended. Mirrors parseSearchResults exactly:
/// worker-thread only, it NEVER frees textures/pixels — it just stamps each slot
/// with `gen` and writes the cover URL, leaving the render thread's
/// reclaimStaleCovers() as the sole owner of GPU textures + pixel buffers.
///
/// Cards store a `mangadex:<uuid>` pseudo-URL; fetchComicThread routes on that
/// prefix into the JSON reader chain (loadMangadexPages) instead of the scraper.
fn parseMangadexResults(json: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    const data = pure.findJsonNode(json, "\"data\"") orelse return 0;

    var count: usize = start;
    var it = pure.ObjIter{ .buf = data };
    while (it.next()) |obj| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;
        const entry = pure.parseMangaEntry(obj) orelse continue;

        var url_buf: [64]u8 = undefined;
        const route = pure.buildRouteUrl(&url_buf, entry.id) orelse continue;
        if (route.len > core.sr_urls[count].len) continue;

        // Titles arrive JSON-escaped (\uXXXX for non-ASCII) — decode, then clamp
        // to a UTF-8 boundary so a truncated multi-byte char can't reach dvui.
        var t_raw: [512]u8 = undefined;
        const t_len = pure.jsonUnescape(entry.title, &t_raw);
        var t_safe: [256]u8 = undefined;
        const title = @import("../../core/text.zig").safeUtf8Buf(t_raw[0..@min(t_len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (a paginated page can
        // resurface a title, and `all` concatenates two sources).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, core.sr_urls[d][0..core.sr_url_lens[d]], route)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        @memcpy(core.sr_urls[count][0..route.len], route);
        core.sr_url_lens[count] = route.len;
        const tlen = @min(title.len, core.sr_titles[count].len);
        @memcpy(core.sr_titles[count][0..tlen], title[0..tlen]);
        core.sr_title_lens[count] = tlen;

        // Cover (may be absent — the card falls back to a gradient placeholder).
        core.sr_cover_url_lens[count] = 0;
        if (entry.cover_file.len > 0) {
            var cov_buf: [320]u8 = undefined;
            if (pure.buildCoverUrl(&cov_buf, entry.id, entry.cover_file)) |cov| {
                if (cov.len < core.sr_cover_urls[count].len) {
                    @memcpy(core.sr_cover_urls[count][0..cov.len], cov);
                    core.sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        core.sr_cover_gen[count] = gen;
        core.sr_cover_failed[count] = false; // fresh URL → let the cover retry

        count += 1;
    }

    if (core.search_gen.load(.acquire) != gen) return 0;
    core.commitComicRows(gen, start, count);
    return count - start;
}
