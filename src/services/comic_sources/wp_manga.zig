//! WordPress manga themes: MangaThemesia and Madara sites (most of the source
//! catalog). Search listings, the chapter list on a series page, and chapter pages.
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const pure = @import("../comics_pure.zig");
const mt = @import("../manga_themesia_pure.zig");
const madara = @import("../manga_madara_pure.zig");
const chapters = @import("../comic_chapters_pure.zig");
const chapter_list = @import("../comic_chapter_list.zig");
const core = @import("../comics.zig");

/// The MangaThemesia base URL for a site, or null when the source is not
/// installed (→ inert). Read fresh each call; the slice points into the
/// source_config static table so it must be copied before the next reload().
fn themesiaBase() ?[]const u8 {
    return @import("../../core/source_config.zig").get("mangathemesia", "base");
}

/// The site's `mangaUrlDirectory` (default "/manga" when the plugin omits it).
fn themesiaDir() []const u8 {
    return @import("../../core/source_config.zig").get("mangathemesia", "dir") orelse mt.DEFAULT_DIR;
}

/// Resolve a MangaThemesia manga-detail URL into a readable page list, staging
/// the image URLs into `state.app.comic.page_urls` for the shared downloadPages()
/// pipeline. Returns false when the manga has no chapters or the fetch errored.
///
/// Runs ON the fetchComicThread worker (never the UI thread). All HTML buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
///
/// Chain:
///   1. GET {detail_url}                → parse chapter list (earliest = last)
///   2. GET {earliest chapter url}      → parse page images
///   3. stage page URLs + set Referer   → downloadPages() fetches each page
pub fn loadThemesiaPages(series_route: []const u8, detail_url: []const u8, requested: ?[]const u8) bool {
    if (detail_url.len == 0 or detail_url.len > 1024) return false;
    if (!std.mem.startsWith(u8, detail_url, "http")) return false;

    // Base for resolving relative page/chapter URLs. Prefer the installed base;
    // fall back to the detail URL's own origin so a paste still resolves.
    var base_buf: [256]u8 = undefined;
    const base = blk: {
        if (themesiaBase()) |b| {
            const n = @min(b.len, base_buf.len);
            @memcpy(base_buf[0..n], b[0..n]);
            break :blk base_buf[0..n];
        }
        break :blk detail_url;
    };

    // ── 1. Chapter list: the series page, or the list this series published
    // a moment ago when stepping to the next chapter ──
    var list = chapter_list.cached(series_route) orelse chapter_list.Builder{};
    defer list.deinit();
    var open = list.pick(requested);
    if (open == null) {
        list.deinit();
        list = .{};
        const detail_html = alloc.alloc(u8, 512 * 1024) catch return false;
        defer alloc.free(detail_html);
        const dn = core.fetchMaybeUnblocked(detail_url, detail_html);
        if (dn == 0 or workers.isQuitting()) return false;
        // The series name, as Madara stages it: never another series' name.
        const details = mt.parseDetails(detail_html[0..dn]);
        if (details.title.len > 0) {
            var name_buf: [256]u8 = undefined;
            const name = std.mem.trim(u8, name_buf[0..core.decodeEntities(details.title, &name_buf)], " \t\r\n");
            const tl = @min(name.len, state.app.comic.title.len);
            @memcpy(state.app.comic.title[0..tl], name[0..tl]);
            state.app.comic.title_len = tl;
        }
        var it = mt.chapterIter(detail_html[0..dn]);
        while (it.next()) |ch| {
            var abs_buf: [512]u8 = undefined;
            const abs = mt.resolveUrl(base, ch.url, &abs_buf);
            if (abs.len == 0) continue;
            list.add(.{ .key = chapters.chapterKey(abs), .title = ch.name });
        }
        open = list.pick(requested);
    }
    const open_row = open orelse {
        logs.pushLog("warn", "comics", "MangaThemesia: no chapters found for this title", false);
        return false;
    };
    const row = &list.rows.items[open_row];
    // Own copy: resolveUrl may hand back the key itself, and the rows move
    // into the published list below.
    var chap_url_buf: [512]u8 = undefined;
    const resolved = mt.resolveUrl(base, row.keySlice(), &chap_url_buf);
    if (resolved.len == 0 or resolved.len > chap_url_buf.len) return false;
    if (resolved.ptr != &chap_url_buf) std.mem.copyForwards(u8, chap_url_buf[0..resolved.len], resolved);
    const chap_url = chap_url_buf[0..resolved.len];
    var chap_name_buf: [160]u8 = undefined;
    const chap_name_len = row.title_len;
    @memcpy(chap_name_buf[0..chap_name_len], row.titleSlice());

    // ── 2. Chapter HTML → page images ──
    const chap_html = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(chap_html);
    const cn = core.fetchMaybeUnblocked(chap_url, chap_html);
    if (cn == 0 or workers.isQuitting()) return false;

    const count = mt.parsePages(
        chap_html[0..cn],
        base,
        &state.app.comic.page_urls,
        &state.app.comic.page_url_lens,
    );
    if (count == 0) return false;
    state.app.comic.page_count = count;

    // Header reads "One Piece · Chapter 1"; next/previous come from the list.
    chapter_list.setReaderTitle(series_route, chap_name_buf[0..chap_name_len]);
    chapter_list.publish(&list, series_route, open_row);

    // MangaThemesia image CDNs 403 without the chapter URL as Referer — stash it
    // so downloadSinglePage adds `Referer:` + a browser-style `Accept:` header.
    const rl = @min(chap_url.len, state.app.comic.referer.len);
    @memcpy(state.app.comic.referer[0..rl], chap_url[0..rl]);
    state.app.comic.referer_len = rl;
    return true;
}

/// POST `body` to `url` with the AJAX marker header, reading the response into
/// `dst`; returns bytes read (0 on failure). Used by the Madara chapter-list
/// fallbacks (admin-ajax.php + the newer `{mangaUrl}ajax/chapters`), both of
/// which WordPress only answers to an `X-Requested-With: XMLHttpRequest` POST.
fn fetchPost(url: []const u8, body: []const u8, dst: []u8) usize {
    @import("../../core/rate_limit.zig").acquireUrl(url, 2.0);
    const resp = @import("../reliable_fetch.zig").fetch(url, dst, .{
        .keep_head_on_overflow = true, // pre-seam behaviour: parse the head of an oversized body
        .user_agent = pure.userAgentFor(url, @import("../../core/app_meta.zig").user_agent_with_url),
        .headers = &.{.{ .name = "X-Requested-With", .value = "XMLHttpRequest" }},
        .post_body = body,
        .timeout_secs = 15,
    }) orelse return 0;
    return resp.len;
}

/// Resolve a Madara `madara:<mangaUrl>` route into a readable page list, staging
/// the image URLs into `state.app.comic.page_urls` for the shared downloadPages()
/// pipeline. Returns false when the source isn't installed, the manga has no
/// chapter, or the chapter is AES-protected (v1 skips those).
///
/// Runs ON the fetchComicThread worker (never the UI thread). All HTML buffers
/// are heap-allocated — a spawned thread's stack is only ~512KB (see CLAUDE.md).
/// ALL parsing goes through the tested `manga_madara_pure` module.
///
/// Chain:
///   1. GET  {mangaUrl}                         → details (title + chapter list)
///   2. (if no inline chapters) POST admin-ajax → chapter list; else POST
///      {mangaUrl}ajax/chapters                 → chapter list
///   3. GET  {chapterUrl}                        → page images (Referer required)
pub fn loadMadaraPages(series_route: []const u8, manga_url: []const u8, requested: ?[]const u8) bool {
    const base = madaraBase() orelse return false;
    // Copy the base out of the source_config static table (it can be reloaded).
    var base_buf: [256]u8 = undefined;
    if (base.len > base_buf.len) return false;
    @memcpy(base_buf[0..base.len], base);
    const b = base_buf[0..base.len];

    // ── 1. Chapter list: reuse the list this series published a moment ago
    // (stepping to the next chapter), else read the series page ──
    var list = chapter_list.cached(series_route) orelse chapter_list.Builder{};
    defer list.deinit();
    var open = list.pick(requested);
    if (open == null) {
        list.deinit();
        list = .{};
        if (!collectMadaraChapters(b, manga_url, &list)) return false;
        open = list.pick(requested);
    }
    const open_row = open orelse {
        logs.pushLog("warn", "comics", "Madara: no chapters found for this title", false);
        return false;
    };
    const row = &list.rows.items[open_row];

    // Resolve the chosen chapter to absolute (own copy: resolveUrl may return
    // its input, and the rows move into the published list), and stash it as
    // the Referer the page-image fetches send (many Madara CDNs 403 without it).
    var chap_abs_buf: [640]u8 = undefined;
    const resolved = madara.resolveUrl(b, row.keySlice(), &chap_abs_buf);
    if (resolved.len == 0 or resolved.len > chap_abs_buf.len) return false;
    if (resolved.ptr != &chap_abs_buf) std.mem.copyForwards(u8, chap_abs_buf[0..resolved.len], resolved);
    const chapter_url = chap_abs_buf[0..resolved.len];
    if (!std.mem.startsWith(u8, chapter_url, "http")) return false;
    var chap_name_buf: [160]u8 = undefined;
    const chap_name_len = row.title_len;
    @memcpy(chap_name_buf[0..chap_name_len], row.titleSlice());
    const rl = @min(chapter_url.len, state.app.comic.referer.len);
    @memcpy(state.app.comic.referer[0..rl], chapter_url[0..rl]);
    state.app.comic.referer_len = rl;

    // ── 3. Chapter page images ──
    // Long series repeat the full chapter selector on every reader page.
    const chap_buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer alloc.free(chap_buf);
    const cn = core.fetchMaybeUnblocked(chapter_url, chap_buf);
    if (cn == 0 or workers.isQuitting()) return false;
    const chapter_html = chap_buf[0..cn];

    // v1 skip: AES "chapter-protector" encrypted images (rare) — surface a toast
    // instead of implementing OpenSSL AES now.
    if (madara.isProtected(chapter_html)) {
        logs.pushLog("warn", "comics", "Madara: chapter is AES-protected (skipped)", false);
        state.showToastTyped("This chapter is protected and can't be read yet", .warning);
        return false;
    }

    const max_pages = state.app.comic.page_urls.len;
    var count: usize = 0;
    var pit = madara.PageIter.init(chapter_html);
    while (pit.next()) |raw| {
        if (count >= max_pages) break;
        var pbuf: [700]u8 = undefined;
        const abs = madara.resolveUrl(b, raw, &pbuf);
        if (abs.len == 0 or abs.len >= state.app.comic.page_urls[count].len) continue;
        @memcpy(state.app.comic.page_urls[count][0..abs.len], abs);
        state.app.comic.page_url_lens[count] = abs.len;
        count += 1;
    }
    if (count == 0) {
        logs.pushLog("warn", "comics", "Madara: chapter had no readable pages", false);
        return false;
    }
    state.app.comic.page_count = count;
    chapter_list.setReaderTitle(series_route, chap_name_buf[0..chap_name_len]);
    chapter_list.publish(&list, series_route, open_row);
    return true;
}

/// The series page's chapter list into `list`: the inline list, else the
/// WordPress admin-ajax endpoint (data-id form), else the newer
/// `{mangaUrl}ajax/chapters` endpoint. Also stages the series title.
/// A Madara or MangaThemesia chapter's page image URLs, in reading order, for
/// preloading the next chapter (comic_prefetch). `series` is the series
/// route, `key` the chapter's route key. The chapter's address goes in
/// `referer`: their image servers refuse requests without it.
pub fn chapterPageUrls(series: []const u8, key: []const u8, urls: [][512]u8, lens: []usize, referer: *[512]u8, referer_len: *usize) usize {
    const themesia = std.mem.startsWith(u8, series, mt.SCHEME);
    var base_buf: [256]u8 = undefined;
    const base = blk: {
        const b = (if (themesia) themesiaBase() else madaraBase()) orelse
            (if (themesia) series[mt.SCHEME.len..] else return 0);
        const n = @min(b.len, base_buf.len);
        @memcpy(base_buf[0..n], b[0..n]);
        break :blk base_buf[0..n];
    };
    var chap_buf: [640]u8 = undefined;
    const resolved = if (themesia) mt.resolveUrl(base, key, chap_buf[0..512]) else madara.resolveUrl(base, key, &chap_buf);
    if (resolved.len == 0 or resolved.len > referer.len or !std.mem.startsWith(u8, resolved, "http")) return 0;
    std.mem.copyForwards(u8, referer[0..resolved.len], resolved);
    referer_len.* = resolved.len;
    const chapter_url = referer[0..resolved.len];
    const html = alloc.alloc(u8, 2 * 1024 * 1024) catch return 0;
    defer alloc.free(html);
    const n = core.fetchMaybeUnblocked(chapter_url, html);
    if (n == 0 or workers.isQuitting()) return 0;
    if (themesia) return mt.parsePages(html[0..n], base, urls, lens);
    if (madara.isProtected(html[0..n])) return 0;
    var count: usize = 0;
    var pit = madara.PageIter.init(html[0..n]);
    while (pit.next()) |raw| {
        if (count >= urls.len) break;
        var pbuf: [700]u8 = undefined;
        const abs = madara.resolveUrl(base, raw, &pbuf);
        if (abs.len == 0 or abs.len >= urls[count].len) continue;
        @memcpy(urls[count][0..abs.len], abs);
        lens[count] = abs.len;
        count += 1;
    }
    return count;
}

/// A MangaThemesia series' chapter list alone (the Reading shelf's refresh).
pub fn fetchThemesiaList(detail_url: []const u8, list: *chapter_list.Builder) bool {
    if (!std.mem.startsWith(u8, detail_url, "http")) return false;
    var base_buf: [256]u8 = undefined;
    const base = if (themesiaBase()) |b| blk: {
        const n = @min(b.len, base_buf.len);
        @memcpy(base_buf[0..n], b[0..n]);
        break :blk base_buf[0..n];
    } else detail_url;
    const html = alloc.alloc(u8, 512 * 1024) catch return false;
    defer alloc.free(html);
    const n = core.fetchMaybeUnblocked(detail_url, html);
    if (n == 0 or workers.isQuitting()) return false;
    var it = mt.chapterIter(html[0..n]);
    while (it.next()) |ch| {
        var abs_buf: [512]u8 = undefined;
        const abs = mt.resolveUrl(base, ch.url, &abs_buf);
        if (abs.len == 0) continue;
        list.add(.{ .key = chapters.chapterKey(abs), .title = ch.name });
    }
    return list.rows.items.len > 0;
}

/// A Madara series' chapter list alone (the Reading shelf's refresh).
pub fn fetchMadaraList(manga_url: []const u8, list: *chapter_list.Builder) bool {
    const base = madaraBase() orelse return false;
    var base_buf: [256]u8 = undefined;
    if (base.len > base_buf.len) return false;
    @memcpy(base_buf[0..base.len], base);
    return collectMadaraChapters(base_buf[0..base.len], manga_url, list) and list.rows.items.len > 0;
}

fn collectMadaraChapters(base: []const u8, manga_url: []const u8, list: *chapter_list.Builder) bool {
    // A long-running series lists 1000+ inline chapters: ~750 KB observed,
    // which overflowed 512 KB into a failed fetch.
    const details_buf = alloc.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer alloc.free(details_buf);
    const dn = core.fetchMaybeUnblocked(manga_url, details_buf);
    if (dn == 0 or workers.isQuitting()) return false;
    const details_html = details_buf[0..dn];

    const details = madara.parseDetails(details_html);
    if (details.title.len > 0) {
        // The series name, never a previous chapter's "Series · Chapter".
        const tl = @min(details.title.len, state.app.comic.title.len);
        @memcpy(state.app.comic.title[0..tl], details.title[0..tl]);
        state.app.comic.title_len = tl;
    } else if (state.app.comic.title_len == 0) {
        const t = "Manga";
        @memcpy(state.app.comic.title[0..t.len], t);
        state.app.comic.title_len = t.len;
    }

    const collect = struct {
        fn run(html: []const u8, into: *chapter_list.Builder) void {
            var it = madara.ChapterIter{ .html = html };
            while (it.next()) |ch| {
                if (ch.url.len == 0) continue;
                into.add(.{ .key = chapters.chapterKey(ch.url), .title = ch.name });
            }
        }
    }.run;
    collect(details_html, list);

    // Fallback A: the WordPress admin-ajax.php chapter endpoint (data-id form).
    const ajax = alloc.alloc(u8, 256 * 1024) catch return list.len() > 0;
    defer alloc.free(ajax);
    if (list.len() == 0) {
        if (madara.dataIdFromHolder(details_html)) |data_id| {
            var url_buf: [320]u8 = undefined;
            var body_buf: [128]u8 = undefined;
            if (madara.buildAjaxUrl(&url_buf, base)) |ajax_url| {
                if (madara.buildAjaxBody(&body_buf, data_id)) |body| {
                    const an = fetchPost(ajax_url, body, ajax);
                    if (an > 0 and !workers.isQuitting()) collect(ajax[0..an], list);
                }
            }
        }
    }
    // Fallback B: the newer `{mangaUrl}ajax/chapters` endpoint (empty body).
    if (list.len() == 0) {
        var url_buf: [320]u8 = undefined;
        const dir = std.mem.trimEnd(u8, manga_url, "/");
        if (std.fmt.bufPrint(&url_buf, "{s}/ajax/chapters", .{dir})) |ajax2_url| {
            const an = fetchPost(ajax2_url, "", ajax);
            if (an > 0 and !workers.isQuitting()) collect(ajax[0..an], list);
        } else |_| {}
    }
    return list.len() > 0;
}

/// The configured Madara base URL, or null when no Madara source is installed
/// (→ the engine stays inert, exactly like readallcomics). Optional
/// `mangaSubString` defaults to "manga".
pub fn madaraBase() ?[]const u8 {
    return @import("../../core/source_config.zig").get("madara", "base");
}

fn madaraSub() []const u8 {
    return @import("../../core/source_config.zig").get("madara", "mangaSubString") orelse "manga";
}

/// Fetch + merge ONE MangaThemesia browse page, writing rows from slot `start`.
/// Returns the number of new rows (0 if the source is not installed / errored).
/// Worker-thread only; the HTML buffer is heap allocated (a spawned thread's
/// stack is ~512KB — see CLAUDE.md).
pub fn fetchThemesiaPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    // INERT until a plugin supplies the base — mirrors readallcomics.
    var base_buf: [256]u8 = undefined;
    const base_raw = themesiaBase() orelse return 0;
    const bn = @min(base_raw.len, base_buf.len);
    @memcpy(base_buf[0..bn], base_raw[0..bn]);
    const base = base_buf[0..bn];

    // Popular/latest/A-Z all share this endpoint; text search uses the default
    // order so the `title` filter applies.
    var url_buf: [768]u8 = undefined;
    const url = mt.buildBrowseUrl(base, themesiaDir(), query, page, "", &url_buf) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    const n = core.fetchUrl(url, html_buf);
    if (n == 0) return 0;
    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseThemesiaResults(html_buf[0..n], base, gen, start);
}

/// Fetch + merge ONE Madara search page, writing rows from slot `start`. Returns
/// the number of new rows (0 if no Madara source is installed / errored). The
/// HTML buffer is heap allocated (worker-thread only — see CLAUDE.md). Routes all
/// parsing through the tested `manga_madara_pure` module.
pub fn fetchMadaraPage(query: []const u8, page: u32, gen: u32, start: usize) usize {
    const base = madaraBase() orelse return 0; // inert (not installed)
    var url_buf: [768]u8 = undefined;
    // Search with a query; the most-viewed listing fills the default feed.
    const url = madara.buildListingUrl(&url_buf, base, madaraSub(), query, page) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    // buildListingUrl returns a plain slice; fetchUrl takes one too.
    const n = core.fetchUrl(url, html_buf);
    if (n == 0) return 0;

    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseMadaraResults(html_buf[0..n], gen, start);
}

const ListingItem = struct {
    route: []const u8,
    title: []const u8,
};

fn themesiaListingItem(item: mt.SearchItem, base: []const u8, route_out: []u8, title_out: []u8) ?ListingItem {
    // Absolute manga-detail URL, wrapped in the `themesia:` scheme so the card
    // routes to loadThemesiaPages rather than the generic HTML scraper.
    var abs_buf: [512]u8 = undefined;
    const abs = mt.resolveUrl(base, item.url, &abs_buf);
    if (abs.len == 0) return null;
    const route = std.fmt.bufPrint(route_out, "{s}{s}", .{ mt.SCHEME, abs }) catch return null;

    // Title: the `title="…"` attr, else derive from the URL slug.
    var title_buf: [256]u8 = undefined;
    var title: []const u8 = "";
    if (item.title.len > 0) {
        const raw = core.decodeEntities(item.title, title_buf[0..]);
        title = std.mem.trim(u8, title_buf[0..raw], " \t\r\n");
    }
    if (title.len == 0) {
        // Slug fallback: the last non-empty path segment of the detail URL.
        const trimmed = std.mem.trimEnd(u8, abs, "/");
        const slug = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |s| trimmed[s + 1 ..] else trimmed;
        title = slug;
    }
    title = @import("../../core/text.zig").safeUtf8Buf(title[0..@min(title.len, 255)], title_out);
    if (title.len == 0) return null;
    return .{ .route = route, .title = title };
}

fn madaraListingItem(item: madara.SearchItem, b: []const u8, route_out: []u8, title_out: []u8) ?ListingItem {
    // Resolve the manga URL to absolute, then wrap it in the madara: route.
    var murl_buf: [512]u8 = undefined;
    const manga_url = madara.resolveUrl(b, item.url, &murl_buf);
    if (manga_url.len == 0) return null;
    const route = madara.buildRouteUrl(route_out, manga_url) orelse return null;

    // Title: decode the handful of HTML entities Madara emits, then clamp to a
    // UTF-8 boundary so a truncated multi-byte char can't reach dvui.
    var t_dec: [320]u8 = undefined;
    const t_len = core.decodeEntities(item.title, &t_dec);
    const title = @import("../../core/text.zig").safeUtf8Buf(t_dec[0..@min(t_len, 255)], title_out);
    if (title.len == 0) return null;
    return .{ .route = route, .title = title };
}

pub const Framework = enum { madara, mangathemesia };

/// Count the cards that fit on an empty first page, using the same item rules
/// as Browse without touching its results or caches.
pub fn countFrameworkListing(framework: Framework, html: []const u8, base: []const u8) usize {
    return switch (framework) {
        .madara => countListingItems(madara.SearchIter{ .html = html }, base, madaraListingItem),
        .mangathemesia => countListingItems(mt.SearchIter{ .html = html }, base, themesiaListingItem),
    };
}

fn countListingItems(items: anytype, base: []const u8, comptime normalize: anytype) usize {
    var iter = items;
    var routes: [core.RESULTS_PER_PAGE][core.listing_route_bytes]u8 = undefined;
    var lengths: [core.RESULTS_PER_PAGE]usize = undefined;
    var count: usize = 0;
    while (count < routes.len) {
        const item = iter.next() orelse break;
        var title: [256]u8 = undefined;
        const row = normalize(item, base, &routes[count], &title) orelse continue;
        for (routes[0..count], lengths[0..count]) |*previous, len| {
            if (std.mem.eql(u8, previous[0..len], row.route)) break;
        } else {
            lengths[count] = row.route.len;
            count += 1;
        }
    }
    return count;
}

/// Parse a MangaThemesia browse/search page into sr_* from slot `start`.
/// Returns the number of NEW rows appended. Mirrors parseMangadexResults exactly:
/// worker-thread only, it NEVER frees textures/pixels — it just stamps each slot
/// with `gen` and writes the cover URL, leaving the render thread's
/// reclaimStaleCovers() as the sole owner of GPU textures + pixel buffers.
///
/// Cards store a `themesia:<manga-detail-url>` pseudo-URL; fetchComicThread routes
/// on that prefix into loadThemesiaPages (details→chapters→pages) instead of the
/// generic scraper. All parsing goes through the tested manga_themesia_pure.
fn parseThemesiaResults(html: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    var count: usize = start;
    var it = mt.SearchIter{ .html = html };
    while (it.next()) |item| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;

        var route_buf: [core.listing_route_bytes]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        const row = themesiaListingItem(item, base, &route_buf, &title_buf) orelse continue;
        const route = row.route;
        const title = row.title;

        // De-dupe against every row already collected (paginated pages can
        // resurface a title, and `all` concatenates the sources).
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
        if (item.img_tag.len > 0) {
            var cov_buf: [512]u8 = undefined;
            if (mt.pickImageAttr(item.img_tag, base, &cov_buf)) |cov| {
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

/// Parse a Madara search-grid HTML page into sr_* from slot `start`. Returns the
/// number of NEW rows appended. Mirrors the other parsers exactly: worker-thread
/// only, it NEVER frees textures/pixels — it stamps each slot with `gen` and
/// writes the cover URL, leaving the render thread's reclaimStaleCovers() the sole
/// owner of GPU textures + pixel buffers.
///
/// Cards store a `madara:<absolute mangaUrl>` pseudo-URL; fetchComicThread routes
/// on that prefix into the Madara reader chain (loadMadaraPages) instead of the
/// generic scraper. ALL parsing goes through the tested `manga_madara_pure`.
fn parseMadaraResults(html: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    const base = madaraBase() orelse return 0;
    var base_buf: [256]u8 = undefined;
    if (base.len > base_buf.len) return 0;
    @memcpy(base_buf[0..base.len], base);
    const b = base_buf[0..base.len];

    var count: usize = start;
    var it = madara.SearchIter{ .html = html };
    while (it.next()) |item| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;

        var route_buf: [core.listing_route_bytes]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        const row = madaraListingItem(item, b, &route_buf, &title_buf) orelse continue;
        const route = row.route;
        const title = row.title;

        // De-dupe against every row already collected (paginated pages / `all`).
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

        // Cover: resolve the raw image-attr url to absolute (may be absent).
        core.sr_cover_url_lens[count] = 0;
        if (item.cover.len > 0) {
            var cov_buf: [512]u8 = undefined;
            const cov = madara.resolveUrl(b, item.cover, &cov_buf);
            if (cov.len > 16 and cov.len < core.sr_cover_urls[count].len and std.mem.startsWith(u8, cov, "http")) {
                @memcpy(core.sr_cover_urls[count][0..cov.len], cov);
                core.sr_cover_url_lens[count] = cov.len;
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
