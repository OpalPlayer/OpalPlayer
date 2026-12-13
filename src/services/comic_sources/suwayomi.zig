//! Suwayomi (a local Tachiyomi/Mihon extension server): browse or search one
//! installed extension source, and read a manga's first chapter through it.
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const suwayomi = @import("../manga_suwayomi_pure.zig");
const chapter_list = @import("../comic_chapter_list.zig");
const core = @import("../comics.zig");

/// The Suwayomi server base URL + the installed-source id to search, or null
/// when either is unconfigured (→ the engine stays inert). Both read fresh from
/// source_config, whose static table can be reloaded, so callers must copy the
/// bytes before the next reload().
pub fn suwayomiBase() ?[]const u8 {
    return @import("../../core/source_config.zig").get("suwayomi", "base");
}

pub fn suwayomiSourceId() ?[]const u8 {
    return @import("../../core/source_config.zig").get("suwayomi", "source");
}

/// Point the Comics grid at a specific installed Suwayomi source (a numeric
/// source id from an extension the user just installed via the Mihon panel):
/// persist it as suwayomi/source, select the Suwayomi source filter, close the
/// extension panel, and load that source's default listing. This is the bridge
/// from "installed an extension" to "browse its manga". Called by mihon.zig.
pub fn browseSuwayomiSource(source_id: []const u8) void {
    if (source_id.len == 0) return;
    const sc = @import("../../core/source_config.zig");
    // Merge into the existing suwayomi config (keep base), set/replace source.
    var body: [256]u8 = undefined;
    const base = suwayomiBase() orelse "";
    if (std.fmt.bufPrint(&body, "{{\"base\":\"{s}\",\"source\":\"{s}\"}}", .{ base, source_id })) |b| {
        _ = sc.install("suwayomi", b);
    } else |_| return;
    @import("../mihon.zig").close();
    // Kick a default listing for the newly selected source.
    core.queueComicSearch(core.DEFAULT_FEED_QUERY, .suwayomi);
}

/// Fetch + merge ONE Suwayomi source-search page (1-based `page`), writing rows
/// from slot `start`. Returns the number of new rows (0 when "suwayomi" isn't
/// configured / errored). Worker-thread only; JSON buffer is heap-allocated.
pub fn fetchSuwayomiPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    // Copy base + source id out of the reloadable source_config table.
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return 0; // inert (not configured)
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    var sid_buf: [24]u8 = undefined;
    const sid_raw = suwayomiSourceId() orelse return 0; // inert until a source is picked
    const sn = @min(sid_raw.len, sid_buf.len);
    @memcpy(sid_buf[0..sn], sid_raw[0..sn]);
    const source_id = sid_buf[0..sn];

    var url_buf: [1024]u8 = undefined;
    const url = suwayomi.buildSearchUrl(&url_buf, base, source_id, query, page) orelse return 0;

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    const n = core.fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseSuwayomiResults(json_buf[0..n], base, gen, start);
}

/// Parse a Suwayomi search response into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors parseMangadexResults: worker-thread
/// only, never frees textures/pixels (stamps `gen` + writes the cover URL,
/// leaving reclaimStaleCovers the sole owner). Cards store `suwayomi:<mangaId>`.
fn parseSuwayomiResults(json: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    var count: usize = start;
    var it = suwayomi.MangaIter{ .json = json };
    while (it.next()) |obj| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;
        var id_buf: [24]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        var thumb_buf: [512]u8 = undefined;
        const m = suwayomi.parseManga(obj, &id_buf, &title_buf, &thumb_buf) orelse continue;

        var url_buf: [40]u8 = undefined;
        const route = suwayomi.buildRouteUrl(&url_buf, m.id) orelse continue;
        if (route.len > core.sr_urls[count].len) continue;

        var t_safe: [256]u8 = undefined;
        const title = @import("../../core/text.zig").safeUtf8Buf(m.title[0..@min(m.title.len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected.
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

        // Cover (thumbnailUrl absolutized against the server base; may be absent).
        core.sr_cover_url_lens[count] = 0;
        if (m.thumb.len > 0) {
            var cov_buf: [640]u8 = undefined;
            if (suwayomi.absolutizeThumb(&cov_buf, base, m.thumb)) |cov| {
                if (cov.len < core.sr_cover_urls[count].len) {
                    @memcpy(core.sr_cover_urls[count][0..cov.len], cov);
                    core.sr_cover_url_lens[count] = cov.len;
                }
            }
        }
        core.sr_cover_gen[count] = gen;
        core.sr_cover_failed[count] = false;

        count += 1;
    }
    if (core.search_gen.load(.acquire) != gen) return 0;
    core.commitComicRows(gen, start, count);
    return count - start;
}

/// Resolve a Suwayomi manga id into a readable page list: chapters → earliest
/// chapter index → chapter meta (pageCount) → one page URL per page. Runs on the
/// The server's chapter list for a manga, into `list`.
fn collectChapters(base: []const u8, manga_id: []const u8, list: *chapter_list.Builder) bool {
    var ch_url_buf: [320]u8 = undefined;
    const ch_url = suwayomi.buildChaptersUrl(&ch_url_buf, base, manga_id) orelse return false;
    const ch_buf = alloc.alloc(u8, 1024 * 1024) catch return false;
    defer alloc.free(ch_buf);
    const ch_n = core.fetchUrl(ch_url, ch_buf);
    if (ch_n == 0 or workers.isQuitting()) return false;
    var it = suwayomi.MangaIter{ .json = ch_buf[0..ch_n] };
    while (it.next()) |obj| {
        var index_buf: [16]u8 = undefined;
        var name_buf: [160]u8 = undefined;
        var group_buf: [64]u8 = undefined;
        const ch = suwayomi.parseChapter(obj, &index_buf, &name_buf, &group_buf) orelse continue;
        list.add(.{ .key = ch.index, .title = if (ch.name.len > 0) ch.name else ch.index, .group = ch.scanlator, .number = ch.number });
    }
    return true;
}

/// A chapter's page image URLs, in reading order, for preloading the next
/// chapter (comic_prefetch). Returns how many of `urls` were filled.
pub fn chapterPageUrls(manga_id: []const u8, chapter_index: []const u8, urls: [][512]u8, lens: []usize) usize {
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return 0;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];
    var cm_url_buf: [320]u8 = undefined;
    const cm_url = suwayomi.buildChapterUrl(&cm_url_buf, base, manga_id, chapter_index) orelse return 0;
    const cm_buf = alloc.alloc(u8, 64 * 1024) catch return 0;
    defer alloc.free(cm_buf);
    const cm_n = core.fetchUrl(cm_url, cm_buf);
    if (cm_n == 0 or workers.isQuitting()) return 0;
    const pages = suwayomi.pageCount(cm_buf[0..cm_n]);
    var count: usize = 0;
    var p: u32 = 0;
    while (p < pages and count < urls.len) : (p += 1) {
        const url = suwayomi.buildPageUrl(&urls[count], base, manga_id, chapter_index, p) orelse continue;
        lens[count] = url.len;
        count += 1;
    }
    return count;
}

/// The series' chapter list alone (the Reading shelf's refresh).
pub fn fetchList(manga_id: []const u8, list: *chapter_list.Builder) bool {
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return false;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    return collectChapters(base_buf[0..bn], manga_id, list) and list.len() > 0;
}

/// fetchComicThread worker; all parsing via manga_suwayomi_pure.
pub fn loadSuwayomiPages(series_route: []const u8, manga_id: []const u8, requested: ?[]const u8) bool {
    var base_buf: [256]u8 = undefined;
    const base_raw = suwayomiBase() orelse return false;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    // 1. Chapter list: the one this series published a moment ago (stepping
    // to the next chapter), else the server's list for the manga.
    var list = chapter_list.cached(series_route) orelse chapter_list.Builder{};
    defer list.deinit();
    var open = list.pick(requested);
    if (open == null) {
        list.deinit();
        list = .{};
        if (!collectChapters(base, manga_id, &list)) return false;
        open = list.pick(requested);
    }
    const open_row = open orelse {
        logs.pushLog("warn", "comics", "Suwayomi: no chapters for this title", false);
        return false;
    };
    const row = &list.rows.items[open_row];
    var ci_store: [16]u8 = undefined;
    if (row.key_len > ci_store.len) return false;
    @memcpy(ci_store[0..row.key_len], row.keySlice());
    const chapter_index = ci_store[0..row.key_len];
    var chap_name_buf: [160]u8 = undefined;
    const chap_name_len = row.title_len;
    @memcpy(chap_name_buf[0..chap_name_len], row.titleSlice());

    // 2. Chapter metadata → pageCount.
    var cm_url_buf: [320]u8 = undefined;
    const cm_url = suwayomi.buildChapterUrl(&cm_url_buf, base, manga_id, chapter_index) orelse return false;
    const cm_buf = alloc.alloc(u8, 64 * 1024) catch return false;
    defer alloc.free(cm_buf);
    const cm_n = core.fetchUrl(cm_url, cm_buf);
    if (cm_n == 0 or workers.isQuitting()) return false;
    const pages = suwayomi.pageCount(cm_buf[0..cm_n]);
    if (pages == 0) return false;

    // 3. Stage one page URL per page (Suwayomi proxies + caches each page image).
    const max_pages = state.app.comic.page_urls.len;
    var count: usize = 0;
    var p: u32 = 0;
    while (p < pages and count < max_pages) : (p += 1) {
        var page_buf: [512]u8 = undefined;
        const page_url = suwayomi.buildPageUrl(&page_buf, base, manga_id, chapter_index, p) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) return false;
    state.app.comic.page_count = count;
    chapter_list.setReaderTitle(series_route, chap_name_buf[0..chap_name_len]);
    if (state.app.comic.title_len == 0) {
        const t = "Suwayomi";
        @memcpy(state.app.comic.title[0..t.len], t);
        state.app.comic.title_len = t.len;
    }
    chapter_list.publish(&list, series_route, open_row);
    return true;
}
