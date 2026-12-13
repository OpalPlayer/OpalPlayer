//! HeanCMS sites, now almost all on the Iken API: series search, the free-chapter
//! list, and chapter pages. Hosts come from the installed source config.
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const heancms = @import("../manga_heancms_pure.zig");
const chapter_list = @import("../comic_chapter_list.zig");
const core = @import("../comics.zig");

/// The HeanCms API host derived from the installed site base (`https://x.com` →
/// `https://api.x.com`). Null when the "heancms" source is not installed → the
/// engine stays INERT. Routes through the tested heancms.apiHostFromBase.
fn heancmsApiHost(out: []u8) ?[]const u8 {
    const base = @import("../../core/source_config.zig").get("heancms", "base") orelse return null;
    return heancms.apiHostFromBase(base, out);
}

/// Optional cover/page CDN base for relative thumbnail/image paths. Returns "" when
/// unconfigured — absolutizeCover then leaves absolute URLs alone (the common case
/// for HeanCms, which usually stores absolute image URLs) and drops relatives.
fn heancmsCdn(out: []u8) []const u8 {
    if (@import("../../core/source_config.zig").get("heancms", "cdn")) |c| {
        if (c.len > 0 and c.len < out.len) {
            @memcpy(out[0..c.len], c);
            return out[0..c.len];
        }
    }
    return "";
}

/// Resolve a HeanCms series slug into a readable page list, staging image URLs
/// into `state.app.comic.page_urls` for the shared downloadPages() pipeline.
/// Returns false if the series has no free chapter or the API errored.
///
/// Runs ON the fetchComicThread worker (never the UI thread). All JSON buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
///
/// Chain (all against the configured HeanCms API host):
///   1. /series/{slug}                              → the numeric series id + title
///   2. /chapter/query?series_id={id}&perPage=1000  → the first FREE chapter slug
///   3. /series/{slug}/{chapterSlug}                → one image URL per page
pub fn loadHeancmsPages(slug: []const u8, chapter_id: ?[]const u8, failure: *core.LoadFailure) bool {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse {
        logs.pushLog("warn", "comics", "HeanCms: source not installed (inert)", false);
        return false;
    };
    var cdn_buf: [512]u8 = undefined;
    const cdn = heancmsCdn(&cdn_buf);

    // Iken first — every catalog site that still answers moved to it (Nov 2026).
    // null ⇒ the host did not answer in the Iken shape → legacy HeanCms chain.
    if (loadIkenPages(api, cdn, slug, chapter_id, failure)) |ok| return ok;

    // Chapter-specific routes must never fall back to the legacy first chapter.
    if (chapter_id != null) return false;

    // ── 1. Series detail → numeric id (+ title) ──
    var detail_url_buf: [512]u8 = undefined;
    const detail_url = heancms.buildDetailUrl(&detail_url_buf, api, slug) orelse return false;

    const detail_buf = alloc.alloc(u8, 256 * 1024) catch return false;
    defer alloc.free(detail_buf);
    const detail_n = core.fetchUrl(detail_url, detail_buf);
    if (detail_n == 0 or workers.isQuitting()) return false;

    const series = heancms.parseSeriesDetail(detail_buf[0..detail_n]) orelse {
        logs.pushLog("warn", "comics", "HeanCms: series detail unparseable", false);
        return false;
    };
    if (series.id.len == 0) return false;
    // Copy id + title out of detail_buf before it is reused/freed.
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return false;
    @memcpy(id_buf[0..series.id.len], series.id);
    const series_id = id_buf[0..series.id.len];

    var series_title_buf: [256]u8 = undefined;
    var series_title_len: usize = 0;
    {
        var raw: [256]u8 = undefined;
        const rn = heancms.jsonUnescape(series.title, &raw);
        series_title_len = @min(rn, series_title_buf.len);
        @memcpy(series_title_buf[0..series_title_len], raw[0..series_title_len]);
    }

    // ── 2. Chapter list → first FREE chapter (paywalled ones skipped) ──
    var chap_url_buf: [512]u8 = undefined;
    const chap_url = heancms.buildChapterListUrl(&chap_url_buf, api, series_id, 1) orelse return false;

    const chap_buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(chap_buf);
    const chap_n = core.fetchUrl(chap_url, chap_buf);
    if (chap_n == 0 or workers.isQuitting()) return false;

    const chapter = heancms.firstFreeChapter(chap_buf[0..chap_n]) orelse {
        failure.* = .no_issues;
        logs.pushLog("warn", "comics", "HeanCms: no free chapter (all paywalled?)", false);
        return false;
    };
    var chap_slug_buf: [160]u8 = undefined;
    if (chapter.slug.len > chap_slug_buf.len) return false;
    @memcpy(chap_slug_buf[0..chapter.slug.len], chapter.slug);
    const chap_slug = chap_slug_buf[0..chapter.slug.len];

    var chap_name_buf: [64]u8 = undefined;
    var chap_name_len: usize = 0;
    if (chapter.name.len > 0) {
        var raw: [64]u8 = undefined;
        const rn = heancms.jsonUnescape(chapter.name, &raw);
        chap_name_len = @min(rn, chap_name_buf.len);
        @memcpy(chap_name_buf[0..chap_name_len], raw[0..chap_name_len]);
    }

    // ── 3. Page images (new chapter_data.images OR old data[] shape) ──
    var pages_url_buf: [512]u8 = undefined;
    const pages_url = heancms.buildPagesUrl(&pages_url_buf, api, slug, chap_slug) orelse return false;

    const pages_buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(pages_buf);
    const pages_n = core.fetchUrl(pages_url, pages_buf);
    if (pages_n == 0 or workers.isQuitting()) return false;

    const images = heancms.pagesNode(pages_buf[0..pages_n]) orelse {
        failure.* = .no_pages;
        logs.pushLog("warn", "comics", "HeanCms: chapter has no readable pages", false);
        return false;
    };

    const max_pages = state.app.comic.page_urls.len;
    var count: usize = 0;
    var it = heancms.StrIter{ .buf = images };
    while (it.next()) |raw_img| {
        if (count >= max_pages) break;
        // Images arrive JSON-escaped (\/ in URLs) — unescape, then absolutize.
        var un_buf: [640]u8 = undefined;
        const un = heancms.jsonUnescape(raw_img, &un_buf);
        var page_buf: [640]u8 = undefined;
        const page_url = heancms.absolutizeCover(cdn, un_buf[0..un], &page_buf) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) return false;
    state.app.comic.page_count = count;
    setHeancmsTitle(series_title_buf[0..series_title_len], chap_name_buf[0..chap_name_len]);
    return true;
}

/// Reader header: "Series · Chapter N". The card click already staged the
/// series title; prefer the fresh detail title so chapter changes do not append
/// their label to the previous chapter header.
fn setHeancmsTitle(series_title: []const u8, chapter_label: []const u8) void {
    var t_buf: [320]u8 = undefined;
    const existing = state.app.comic.title[0..state.app.comic.title_len];
    const base_title: []const u8 = if (series_title.len > 0)
        series_title
    else if (existing.len > 0)
        existing
    else
        "HeanCms";
    const t = heancms.readerTitle(&t_buf, base_title, chapter_label);
    const tl = @min(t.len, state.app.comic.title.len);
    // `t` may alias comic.title (base_title == existing) — copy is overlap-safe.
    std.mem.copyForwards(u8, state.app.comic.title[0..tl], t[0..tl]);
    state.app.comic.title_len = tl;
}

/// Add one `/api/chapters` page to `list`: key = chapter id, "Ch. N" titles,
/// locked chapters kept (flagged) so the list shows them. Returns how many
/// chapter objects the page held (paging), null when it is not Iken-shaped.
fn addIkenChapters(list: *chapter_list.Builder, json: []const u8) ?usize {
    const post = heancms.objField(json, "post") orelse return null;
    const items = heancms.objField(post, "chapters") orelse return null;
    if (items.len == 0 or items[0] != '[') return null;
    var it = heancms.ObjIter{ .buf = items };
    var count: usize = 0;
    while (it.next()) |obj| {
        count += 1;
        const ch = heancms.parseIkenChapter(obj) orelse continue;
        var title_buf: [64]u8 = undefined;
        const title = if (ch.number.len > 0)
            std.fmt.bufPrint(&title_buf, "Ch. {s}", .{ch.number}) catch continue
        else
            "Chapter";
        list.add(.{ .key = ch.id, .title = title, .locked = !ch.free, .number = if (ch.number.len > 0) ch.number else null });
    }
    return count;
}

/// Iken reader chain (the API the HeanCms sites migrated to), same contract as
/// loadHeancmsPages. Returns null when the host does not speak Iken (caller
/// falls back to the legacy chain), else whether pages were staged.
///   1. /api/post?postSlug={slug}                       → numeric post id + title
///   2. /api/chapters?postId={id}&skip=S&take=100&order=asc (paged) → the whole
///      chapter list, published to the shared list (drawer, next/previous by
///      number, read marks); kept for stepping chapter to chapter
///   3. /api/chapter?postId={id}&chapterId={cid}        → images[].url
/// An Iken (HeanCms) chapter's page image URLs, in reading order, for
/// preloading the next chapter (comic_prefetch).
pub fn chapterPageUrls(slug: []const u8, chap_id: []const u8, urls: [][512]u8, lens: []usize) usize {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse return 0;
    var cdn_buf: [512]u8 = undefined;
    const cdn = heancmsCdn(&cdn_buf);
    var url_buf: [512]u8 = undefined;
    const buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(buf);
    const post_url = heancms.buildIkenPostUrl(&url_buf, api, slug) orelse return 0;
    var n = core.fetchUrl(post_url, buf);
    if (n == 0 or workers.isQuitting() or !heancms.isIkenPost(buf[0..n])) return 0;
    const series = heancms.parseIkenDetail(buf[0..n]) orelse return 0;
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return 0;
    @memcpy(id_buf[0..series.id.len], series.id);
    const pages_url = heancms.buildIkenPagesUrl(&url_buf, api, id_buf[0..series.id.len], chap_id) orelse return 0;
    n = core.fetchUrl(pages_url, buf);
    if (n == 0 or workers.isQuitting()) return 0;
    var count: usize = 0;
    var it = heancms.IkenImageIter.init(buf[0..n]);
    while (it.next()) |raw_img| {
        if (count >= urls.len) break;
        var un_buf: [640]u8 = undefined;
        const un = heancms.jsonUnescape(raw_img, &un_buf);
        var page_buf: [640]u8 = undefined;
        const page_url = heancms.absolutizeCover(cdn, un_buf[0..un], &page_buf) orelse continue;
        if (page_url.len >= urls[count].len) continue;
        @memcpy(urls[count][0..page_url.len], page_url);
        lens[count] = page_url.len;
        count += 1;
    }
    return count;
}

/// An Iken (HeanCms) series' chapter list alone (the Reading shelf's refresh).
pub fn fetchList(slug: []const u8, list: *chapter_list.Builder) bool {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse return false;
    var url_buf: [512]u8 = undefined;
    const buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(buf);
    const post_url = heancms.buildIkenPostUrl(&url_buf, api, slug) orelse return false;
    var n = core.fetchUrl(post_url, buf);
    if (n == 0 or workers.isQuitting() or !heancms.isIkenPost(buf[0..n])) return false;
    const series = heancms.parseIkenDetail(buf[0..n]) orelse return false;
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return false;
    @memcpy(id_buf[0..series.id.len], series.id);
    const post_id = id_buf[0..series.id.len];
    var skip: usize = 0;
    while (true) {
        const chap_url = heancms.buildIkenChapterListPageUrl(&url_buf, api, post_id, skip) orelse return false;
        n = core.fetchUrl(chap_url, buf);
        if (n == 0 or workers.isQuitting()) return false;
        const count = addIkenChapters(list, buf[0..n]) orelse return false;
        skip = heancms.ikenNextSkip(skip, count, heancms.ikenTotalChapterCount(buf[0..n]), false) orelse break;
    }
    return list.rows.items.len > 0;
}

fn loadIkenPages(api: []const u8, cdn: []const u8, slug: []const u8, chapter_id: ?[]const u8, failure: *core.LoadFailure) ?bool {
    var url_buf: [512]u8 = undefined;
    const buf = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(buf);

    // ── 1. Post detail → numeric id (+ title) ──
    const post_url = heancms.buildIkenPostUrl(&url_buf, api, slug) orelse return null;
    var n = core.fetchUrl(post_url, buf);
    if (workers.isQuitting()) return false;
    if (n == 0 or !heancms.isIkenPost(buf[0..n])) return null;
    const series = heancms.parseIkenDetail(buf[0..n]) orelse {
        logs.pushLog("warn", "comics", "Iken: series is a novel or unparseable", false);
        return false;
    };
    // Copy id + title out before `buf` is reused.
    var id_buf: [24]u8 = undefined;
    if (series.id.len > id_buf.len) return false;
    @memcpy(id_buf[0..series.id.len], series.id);
    const post_id = id_buf[0..series.id.len];
    var title_buf: [256]u8 = undefined;
    const title_len = heancms.jsonUnescape(series.title, &title_buf);

    // The series' chapter list: reused while stepping chapter to chapter,
    // else every page of it (ikenNextSkip stops at the series total, a short
    // page, or IKEN_CHAPTER_CAP).
    var route_buf: [160]u8 = undefined;
    const series_route = heancms.buildRouteUrl(&route_buf, slug) orelse return false;
    var list = chapter_list.cached(series_route) orelse chapter_list.Builder{};
    defer list.deinit();
    var open = list.pick(chapter_id);
    if (open == null) {
        list.deinit();
        list = .{};
        var skip: usize = 0;
        while (true) {
            const chap_url = heancms.buildIkenChapterListPageUrl(&url_buf, api, post_id, skip) orelse return false;
            n = core.fetchUrl(chap_url, buf);
            if (n == 0 or workers.isQuitting()) return false;
            const count = addIkenChapters(&list, buf[0..n]) orelse return false;
            skip = heancms.ikenNextSkip(skip, count, heancms.ikenTotalChapterCount(buf[0..n]), false) orelse break;
        }
        open = list.pick(chapter_id);
    }
    const open_row = open orelse {
        failure.* = if (chapter_id == null) .no_issues else .missing_issue;
        logs.pushLog("warn", "comics", "Iken: requested chapter unavailable", false);
        return false;
    };
    if (list.rows.items[open_row].locked) {
        // Every chapter is locked (a series card), or the one asked for is.
        failure.* = if (chapter_id == null) .no_issues else .missing_issue;
        logs.pushLog("warn", "comics", "Iken: chapter is locked", false);
        return false;
    }
    var chap_id_buf: [64]u8 = undefined;
    const row_key = list.rows.items[open_row].keySlice();
    if (row_key.len > chap_id_buf.len) return false;
    @memcpy(chap_id_buf[0..row_key.len], row_key);
    const chap_id = chap_id_buf[0..row_key.len];
    var label_buf: [160]u8 = undefined;
    const label_src = list.rows.items[open_row].titleSlice();
    @memcpy(label_buf[0..label_src.len], label_src);
    const label = label_buf[0..label_src.len];

    // ── 3. Page images ──
    const pages_url = heancms.buildIkenPagesUrl(&url_buf, api, post_id, chap_id) orelse return false;
    n = core.fetchUrl(pages_url, buf);
    if (n == 0 or workers.isQuitting()) return false;

    const max_pages = state.app.comic.page_urls.len;
    var count: usize = 0;
    var it = heancms.IkenImageIter.init(buf[0..n]);
    while (it.next()) |raw_img| {
        if (count >= max_pages) break;
        var un_buf: [640]u8 = undefined;
        const un = heancms.jsonUnescape(raw_img, &un_buf);
        var page_buf: [640]u8 = undefined;
        const page_url = heancms.absolutizeCover(cdn, un_buf[0..un], &page_buf) orelse continue;
        if (page_url.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
        state.app.comic.page_url_lens[count] = page_url.len;
        count += 1;
    }
    if (count == 0) {
        failure.* = .no_pages;
        logs.pushLog("warn", "comics", "Iken: chapter has no readable pages", false);
        return false;
    }
    state.app.comic.page_count = count;
    // Header "Series · Ch. N": the API's series name on the first chapter,
    // then the same name for every chapter after it.
    if (title_len > 0) {
        const tl = @min(title_len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], title_buf[0..tl]);
        state.app.comic.title_len = tl;
    }
    chapter_list.setReaderTitle(series_route, label);
    chapter_list.publish(&list, series_route, open_row);
    return true;
}

/// Fetch + merge ONE HeanCms `/query` page (1-based `page`), writing from slot
/// `start`. Returns the number of new rows (0 when "heancms" is not installed /
/// errored). Worker-thread only; the JSON buffer is heap-allocated (a spawned
/// thread's stack is ~512KB — see CLAUDE.md).
pub fn fetchHeancmsPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    var api_buf: [256]u8 = undefined;
    const api = heancmsApiHost(&api_buf) orelse return 0; // inert (not installed)

    const json_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(json_buf);
    var url_buf: [1024]u8 = undefined;

    // Iken first — the catalog's sites moved to it and 404 the HeanCms /query.
    // An Iken-shaped body (even with zero hits) is final; anything else falls
    // through to the legacy endpoint.
    if (heancms.buildIkenQueryUrl(&url_buf, api, query, page)) |iken_url| {
        const in = core.fetchUrl(iken_url, json_buf);
        if (core.search_gen.load(.acquire) != gen) return 0;
        if (in > 0 and heancms.isIkenQuery(json_buf[0..in])) return parseHeancmsResults(json_buf[0..in], gen, start);
    }

    const url = heancms.buildQueryUrl(&url_buf, api, query, page, heancms.ORDER_POPULAR) orelse return 0;
    const n = core.fetchUrl(url, json_buf);
    if (n == 0) return 0;

    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseHeancmsResults(json_buf[0..n], gen, start);
}

/// Parse a HeanCms `/query` or Iken `/api/query` response into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors parseMangadexResults exactly: worker-
/// thread only, it NEVER frees textures/pixels — it stamps each slot with `gen`
/// and writes the cover URL, leaving reclaimStaleCovers() the sole texture owner.
///
/// Cards store a `heancms:<series_slug>` pseudo-URL; fetchComicThread routes on
/// that prefix into the JSON reader chain (loadHeancmsPages) not the scraper.
fn parseHeancmsResults(json: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    // Iken `posts[]` or HeanCms `data[]` — same card pipeline either way.
    const iken_posts = heancms.ikenPostsNode(json);
    const data = iken_posts orelse (heancms.findJsonNode(json, "\"data\"") orelse return 0);
    if (data.len == 0 or data[0] != '[') return 0;

    // Cover CDN resolved once for the whole page (absolute thumbnails ignore it).
    var cdn_buf: [512]u8 = undefined;
    const cdn = heancmsCdn(&cdn_buf);

    var count: usize = start;
    var it = heancms.ObjIter{ .buf = data };
    while (it.next()) |obj| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;
        const entry = (if (iken_posts != null) heancms.parseIkenPost(obj) else heancms.parseSeriesEntry(obj)) orelse continue;

        var url_buf: [160]u8 = undefined;
        const route = heancms.buildRouteUrl(&url_buf, entry.slug) orelse continue;
        if (route.len > core.sr_urls[count].len) continue;

        // Titles arrive JSON-escaped (\uXXXX for non-ASCII) — decode, then clamp
        // to a UTF-8 boundary so a truncated multi-byte char can't reach dvui.
        var t_raw: [512]u8 = undefined;
        const t_len = heancms.jsonUnescape(entry.title, &t_raw);
        var t_safe: [256]u8 = undefined;
        const title = @import("../../core/text.zig").safeUtf8Buf(t_raw[0..@min(t_len, 255)], &t_safe);
        if (title.len == 0) continue;

        // De-dupe against every row already collected (`all` concatenates sources,
        // and a paginated page can resurface a title).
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

        // Cover (thumbnail may be absolute or a CDN-relative path; may be absent).
        core.sr_cover_url_lens[count] = 0;
        if (entry.thumbnail.len > 0) {
            var raw_thumb: [640]u8 = undefined;
            const rn = heancms.jsonUnescape(entry.thumbnail, &raw_thumb);
            var cov_buf: [640]u8 = undefined;
            if (heancms.absolutizeCover(cdn, raw_thumb[0..rn], &cov_buf)) |cov| {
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
