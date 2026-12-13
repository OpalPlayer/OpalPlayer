//! ReadAllComics and the generic HTML issue-page scraper: search results, page
//! images marked by the configured mirror, and previous/next issue links.
const std = @import("std");
const state = @import("../../core/state.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const reader_pure = @import("../reader_pure.zig");
const core = @import("../comics.zig");

pub fn parseTitle(html: []const u8) void {
    // Look for: <title>...<title> or series name in <h1>
    if (core.findBetween(html, "<title>", "</title>")) |title| {
        const clean = std.mem.trimEnd(u8, title, " \t\r\n");
        const len = @min(clean.len, 255);
        @memcpy(state.app.comic.title[0..len], clean[0..len]);
        state.app.comic.title_len = len;
    }
}

fn isReadAllComicsImage(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null or uri.password != null) return false;
    const host = (uri.host orelse return false).percent_encoded;
    return std.ascii.eqlIgnoreCase(host, "blogger.googleusercontent.com") or
        std.ascii.endsWithIgnoreCase(host, ".bp.blogspot.com");
}

pub fn parseImageUrls(html: []const u8, issue: []const u8) void {
    const markup = @import("../content_html_pure.zig");
    var base_buf: [512]u8 = undefined;
    var issue_buf: [512]u8 = undefined;
    const configured = @import("../../core/source_config.zig").copyValue("readallcomics", "base", &base_buf);
    const mirror = if (configured) |base|
        if (markup.sourceUrl(&issue_buf, base, issue) != null) base else null
    else
        null;
    stageLegacyPageUrls(html, mirror);
}

fn stageLegacyPageUrls(html: []const u8, mirror: ?[]const u8) void {
    const markup = @import("../content_html_pure.zig");
    var count: usize = 0;
    var pos: usize = 0;

    while (count < state.app.comic.page_urls.len) {
        const at = std.mem.indexOfScalarPos(u8, html, pos, '<') orelse break;
        const end = std.mem.indexOfScalarPos(u8, html, at, '>') orelse break;
        const tag = html[at .. end + 1];
        pos = end + 1;
        if (std.mem.startsWith(u8, tag, "<script") or std.mem.startsWith(u8, tag, "<style")) {
            const close = if (std.mem.startsWith(u8, tag, "<script")) "</script>" else "</style>";
            pos = (std.mem.indexOfPos(u8, html, pos, close) orelse break) + close.len;
            continue;
        }
        if (tag.len <= 4 or !std.mem.startsWith(u8, tag, "<img") or !std.ascii.isWhitespace(tag[4])) continue;
        const src = markup.attr(tag, "data-src") orelse markup.attr(tag, "data-original") orelse markup.attr(tag, "src") orelse continue;
        var resolved: [512]u8 = undefined;
        const url = if (isReadAllComicsImage(src)) src else blk: {
            const base = mirror orelse continue;
            // A compatible mirror can serve its own files. Restrict these to
            // explicitly marked pages on the configured site.
            var classes = std.mem.tokenizeAny(u8, markup.attr(tag, "class") orelse continue, " \t\r\n");
            while (classes.next()) |class| {
                if (std.mem.eql(u8, class, "comic-page")) break;
            } else continue;
            break :blk markup.sourceUrl(&resolved, base, src) orelse continue;
        };
        if (url.len >= state.app.comic.page_urls[count].len or !reader_pure.isSafeLink(url)) continue;
        @memcpy(state.app.comic.page_urls[count][0..url.len], url);
        state.app.comic.page_url_lens[count] = url.len;
        count += 1;
    }
    state.app.comic.page_count = count;
}

test "Browse regression configured ReadAllComics mirror accepts only its marked pages and the original CDN" {
    const comic = &state.app.comic;
    const saved_count = comic.page_count;
    const saved_urls = comic.page_urls;
    const saved_lens = comic.page_url_lens;
    defer {
        comic.page_count = saved_count;
        comic.page_urls = saved_urls;
        comic.page_url_lens = saved_lens;
    }
    const body =
        "<img src='/banner.png'>" ++
        "<script>let bad = \"<img class='comic-page' src='/script.png'>\"</script>" ++
        "<img class='lazy comic-page' data-src='/pages/001.png'>" ++
        "<img class='comic-page' src='//foreign.example/002.png'>" ++
        "<img src='https://other.example/blogger.googleusercontent.com/003.jpg'>" ++
        "<img src='https://blogger.googleusercontent.com/img/004.jpg'>";
    stageLegacyPageUrls(body, "https://mirror.example");
    try std.testing.expectEqual(@as(usize, 2), comic.page_count);
    try std.testing.expectEqualStrings("https://mirror.example/pages/001.png", comic.page_urls[0][0..comic.page_url_lens[0]]);
    try std.testing.expectEqualStrings("https://blogger.googleusercontent.com/img/004.jpg", comic.page_urls[1][0..comic.page_url_lens[1]]);
    stageLegacyPageUrls(body, null);
    try std.testing.expectEqual(@as(usize, 1), comic.page_count);
}

pub fn parseNavLinks(html: []const u8) void {
    state.app.comic.next_url_len = 0;
    state.app.comic.prev_url_len = 0;

    // Look for: href="...">...Next...
    // Scraped hrefs are untrusted: only plain http(s) links become nav targets.
    if (core.findLinkWithText(html, "Next")) |next_url| {
        if (reader_pure.isSafeLink(next_url)) {
            const len = @min(next_url.len, 511);
            @memcpy(state.app.comic.next_url[0..len], next_url[0..len]);
            state.app.comic.next_url_len = len;
        }
    }

    if (core.findLinkWithText(html, "Prev")) |prev_url| {
        if (reader_pure.isSafeLink(prev_url)) {
            const len = @min(prev_url.len, 511);
            @memcpy(state.app.comic.prev_url[0..len], prev_url[0..len]);
            state.app.comic.prev_url_len = len;
        }
    }
}

/// Build the readallcomics search URL for `query` at WordPress page `paged`
/// (1-based). `paged=1` omits the param (the bare URL is page 1). This is the
/// single source-specific URL seam — adding a source means adding one builder.
fn buildSearchUrl(out: []u8, base: []const u8, query: []const u8, paged: u32) ?[:0]const u8 {
    var encoded_query: [512]u8 = undefined;
    const enc_len = core.percentEncode(query, &encoded_query);
    const eq = encoded_query[0..enc_len];
    if (paged <= 1) {
        return @import("opal-fmt").bufPrintZ(out, "{s}/?story={s}&s=&type=comic", .{ base, eq }) catch null;
    }
    return @import("opal-fmt").bufPrintZ(out, "{s}/?story={s}&s=&type=comic&paged={d}", .{ base, eq, paged }) catch null;
}

/// curl a search-results page into `dst`; returns bytes read (0 on failure).
/// Shared by the initial search and the infinite-scroll appender.
fn fetchSearchHtml(url: [:0]const u8, dst: []u8) usize {
    return core.fetchMaybeUnblocked(url, dst);
}

// The failed listing belongs to the search that queried the configured site.
var readallcomics_failure: std.atomic.Value(u64) = .init(0);

pub fn readAllComicsUnavailable() bool {
    return core.active_source.load(.acquire) == .readallcomics and
        readallcomics_failure.load(.acquire) == @as(u64, core.search_gen.load(.acquire)) + 1;
}

pub fn fetchReadAllComicsPage(query: []const u8, paged: u32, gen: u32, start: usize) usize {
    var base_buf: [512]u8 = undefined;
    const configured = @import("../../core/source_config.zig").copyValue("readallcomics", "base", &base_buf) orelse return 0;
    const base = std.mem.trimEnd(u8, configured, "/");
    var url_buf: [640]u8 = undefined;
    const url = buildSearchUrl(&url_buf, base, query, paged) orelse return 0;

    const html_buf = alloc.alloc(u8, 512 * 1024) catch return 0;
    defer alloc.free(html_buf);
    const n = fetchSearchHtml(url, html_buf);
    if (n == 0) {
        if (core.search_gen.load(.acquire) == gen) readallcomics_failure.store(@as(u64, gen) + 1, .release);
        return 0;
    }

    // A newer search superseded us while curl was running — drop these results.
    if (core.search_gen.load(.acquire) != gen) return 0;
    return parseSearchResults(html_buf[0..n], base, gen, start);
}

/// Parse the readallcomics search page. Each result is a `class="book-link"`
/// block carrying:
///   • a `title="…"` attribute        → display title
///   • a `<img … class="book-cover">`  → cover art URL
///   • a following `class="latest-chapter"` anchor → the loadable issue URL
/// We anchor on `book-link`, then grab the cover + the latest-chapter href that
/// follow it (bounded by the next book-link so blocks never bleed together).
/// Parse a search page, writing results into sr_* starting at slot `start`.
/// Returns the number of NEW rows appended. With start==0 it (re)populates the
/// listing; with start==sr_count it appends a paginated page (deduped by URL).
fn parseSearchResults(html: []const u8, base: []const u8, gen: u32, start_hint: usize) usize {
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    // NOTE: we do NOT free textures/pixels here (worker thread). We only stamp
    // each result slot with `gen` and write its cover URL; the render thread's
    // reclaimStaleCovers() drops the previous search's art. This keeps the
    // render thread the sole owner of GPU textures + cover pixel buffers.
    var count: usize = start;
    var pos: usize = 0;
    const block_needle = "class=\"book-link\"";

    while (pos < html.len and count < @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) {
        const b = core.findSubstring(html[pos..], block_needle) orelse break;
        const block_at = pos + b;
        // The book-link anchor opens before the class attr — back up to find the
        // enclosing <a … title="…"> for this block.
        const a_open = std.mem.lastIndexOf(u8, html[0..block_at], "<a ") orelse {
            pos = block_at + block_needle.len;
            continue;
        };

        // Where the next result begins — bounds this block's cover/issue search.
        const next_rel = core.findSubstring(html[block_at + block_needle.len ..], block_needle);
        const block_end = if (next_rel) |nr| block_at + block_needle.len + nr else html.len;
        pos = block_end;

        const block = html[a_open..block_end];

        // ── Title: prefer the title="…" attribute on the book-link anchor. ──
        // (`title=` follows the href in the opening tag, so the window must clear
        // a long category URL — keep it generous but still tag-local.)
        var title_raw: []const u8 = "";
        if (core.attrValue(block, "title=", 600)) |t| title_raw = t;

        // ── Loadable URL: the latest-chapter anchor's href. ──
        var link_buf: [255]u8 = undefined;
        var link: []const u8 = "";
        if (core.findSubstring(block, "class=\"latest-chapter\"")) |lc| {
            // href appears just before the class on the same anchor — scan back
            // to the anchor open, then read its href forward.
            const lc_abs = lc;
            const a2 = std.mem.lastIndexOf(u8, block[0..lc_abs], "<a ") orelse lc_abs;
            if (core.attrValue(block[a2..], "href=", 256)) |h| {
                if (std.mem.indexOf(u8, h, "/category/") == null) {
                    link = @import("../content_html_pure.zig").sourceUrl(&link_buf, base, h) orelse "";
                }
            }
        }
        // Fallback: if no clean issue link, use the category page (still loads —
        // loadComic will parse its first issue's images, and at worst the user
        // sees the series landing). Better than dropping the result entirely.
        if (link.len == 0) {
            const href = core.attrValue(block, "href=", 256) orelse continue;
            link = @import("../content_html_pure.zig").sourceUrl(&link_buf, base, href) orelse continue;
        }

        // Title fallback: derive from the link slug.
        var title_buf: [320]u8 = undefined;
        var title: []const u8 = undefined;
        if (title_raw.len > 0) {
            title = title_buf[0..core.decodeEntities(title_raw, &title_buf)];
        } else {
            title = std.mem.trim(u8, link[base.len..], "/");
        }
        title = std.mem.trim(u8, title, " \t\r\n");
        if (title.len == 0) continue;

        // De-dupe against EVERY row already collected (paginated pages can
        // resurface a series, and the same series may appear twice on a page).
        {
            var dup = false;
            var d: usize = 0;
            while (d < count) : (d += 1) {
                if (std.mem.eql(u8, core.sr_urls[d][0..core.sr_url_lens[d]], link)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
        }

        const ulen = @min(link.len, 255);
        @memcpy(core.sr_urls[count][0..ulen], link[0..ulen]);
        core.sr_url_lens[count] = ulen;
        const tlen = @min(title.len, 159);
        @memcpy(core.sr_titles[count][0..tlen], title[0..tlen]);
        core.sr_title_lens[count] = tlen;

        // ── Cover URL: the book-cover img src within this block. ──
        core.sr_cover_url_lens[count] = 0;
        if (core.findSubstring(block, "class=\"book-cover\"")) |bc| {
            // <img src="…" … class="book-cover"> — src is before the class.
            const img_at = std.mem.lastIndexOf(u8, block[0..bc], "<img") orelse bc;
            if (core.attrValue(block[img_at..], "src=", 1024)) |src| {
                if (std.mem.startsWith(u8, src, "http") and src.len < 512 and src.len > 16) {
                    const clen = @min(src.len, 511);
                    @memcpy(core.sr_cover_urls[count][0..clen], src[0..clen]);
                    core.sr_cover_url_lens[count] = clen;
                }
            }
        }
        // Stamp this slot with the live generation so the render thread reclaims
        // the previous occupant's texture/pixels (it owns those) on next frame.
        core.sr_cover_gen[count] = gen;
        // Fresh URL in this slot → clear any stale failure latch so the new cover
        // gets a fetch attempt (a re-stamped slot keeps its gen, so
        // reclaimStaleCovers won't reset it for us).
        core.sr_cover_failed[count] = false;

        count += 1;
    }

    // Re-check generation before committing — a fresher search may have started
    // while we were parsing. (If so, our slot stamps are already < the live gen,
    // so the render thread reclaims whatever we wrote; nothing leaks.)
    if (core.search_gen.load(.acquire) != gen) return 0;

    core.commitComicRows(gen, start, count);
    return count - start;
}
