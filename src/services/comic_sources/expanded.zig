//! Expanded reading sources (expanded_reading_pure.zig): catalog search and
//! reading pages for the long tail of comic sites.
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const expanded = @import("../expanded_reading_pure.zig");
const comicfury = @import("../comicfury_pure.zig");
const madara = @import("../manga_madara_pure.zig");
const core = @import("../comics.zig");

pub fn fetchExpandedComicPage(query: []const u8, page: u32, gen: u32, start_hint: usize, id: []const u8) usize {
    const cfg = @import("../../core/source_config.zig");
    var base_buf: [512]u8 = undefined;
    const raw_base = cfg.copyValue(id, "base", &base_buf) orelse return 0;
    const base = base_buf[0..raw_base.len];
    var url_buf: [1600]u8 = undefined;
    const url = (if (std.mem.eql(u8, id, "comicfury")) comicfury.searchUrl(&url_buf, base, query, page) else expanded.comicSearchUrl(&url_buf, base, id, query, page)) orelse return 0;
    const body = alloc.alloc(u8, 2 * 1024 * 1024) catch return 0;
    defer alloc.free(body);
    const n = if (std.mem.eql(u8, id, "comicfury")) blk: {
        var headers: [2048]u8 = undefined;
        const result = @import("../source_request.zig").request(id, url, body, &headers, .{
            .base = base,
            .ttl_ms = 30_000,
            .validate = @import("webcomics.zig").validComicFuryListing,
            .transport = .{ .timeout_secs = 12, .cancel_epoch = .{ .epoch32 = .{ .value = &core.search_gen, .expected = gen } } },
        });
        break :blk if (result.ok()) result.body.len else 0;
    } else fetchExpandedReadingHtml(id, url, body);
    if (n == 0 or core.search_gen.load(.acquire) != gen) return 0;
    if (std.mem.eql(u8, id, "comicfury")) {
        const rows = alloc.alloc(comicfury.Item, core.MAX_SEARCH_RESULTS) catch return 0;
        defer alloc.free(rows);
        const result = comicfury.parseInto(body[0..n], base, rows);
        if (!result.valid) return 0;
        core.search_rows_mutex.lock();
        defer core.search_rows_mutex.unlock();
        if (core.search_gen.load(.acquire) != gen) return 0;
        const start = core.comicAppendStart(gen, start_hint);
        if (core.search_gen.load(.acquire) != gen) return 0;
        var count = start;
        for (rows[0..result.count]) |row| {
            if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;
            if (row.route_len > core.sr_urls[count].len) continue;
            var duplicate = false;
            for (0..count) |i| if (std.mem.eql(u8, core.sr_urls[i][0..core.sr_url_lens[i]], row.route[0..row.route_len])) {
                duplicate = true;
            };
            if (duplicate) continue;
            @memcpy(core.sr_urls[count][0..row.route_len], row.route[0..row.route_len]);
            core.sr_url_lens[count] = row.route_len;
            const title_len = @min(row.title_len, core.sr_titles[count].len);
            @memcpy(core.sr_titles[count][0..title_len], row.title[0..title_len]);
            core.sr_title_lens[count] = title_len;
            @memcpy(core.sr_cover_urls[count][0..row.cover_len], row.cover[0..row.cover_len]);
            core.sr_cover_url_lens[count] = row.cover_len;
            core.sr_cover_gen[count] = gen;
            core.sr_cover_failed[count] = false;
            count += 1;
        }
        core.commitComicRows(gen, start, count);
        return count - start;
    }
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    if (core.search_gen.load(.acquire) != gen) return 0;
    const cbp = std.mem.eql(u8, id, "comicbookplus");
    var it = expanded.html.AnchorIter{ .html = body[0..n], .path = if (cbp) "?dlid=" else if (std.mem.eql(u8, id, "comicfury")) "/comicprofile.php?url=" else "/series/" };
    var count = start;
    while (it.next()) |item| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE) or core.search_gen.load(.acquire) != gen) break;
        if (std.mem.startsWith(u8, item.title, "tiny ")) continue;
        var abs_buf: [1024]u8 = undefined;
        const abs = expanded.html.sourceUrl(&abs_buf, base, item.url) orelse continue;
        var route_buf: [1200]u8 = undefined;
        const route = std.fmt.bufPrint(&route_buf, "{s}:{s}", .{ id, abs }) catch continue;
        if (route.len > core.sr_urls[count].len) continue;
        var duplicate = false;
        for (0..count) |i| {
            if (std.mem.eql(u8, core.sr_urls[i][0..core.sr_url_lens[i]], route)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        var title_buf: [512]u8 = undefined;
        const tn = @import("../novels_pure.zig").htmlToText(item.title, &title_buf);
        var title = std.mem.trim(u8, title_buf[0..tn], " \r\n\t");
        if (std.mem.endsWith(u8, title, " cover")) title = title[0 .. title.len - 6];
        if (title.len == 0) continue;
        if (cbp and query.len > 0 and !containsIgnoreCase(title, query)) continue;
        @memcpy(core.sr_urls[count][0..route.len], route);
        core.sr_url_lens[count] = route.len;
        const tlen = @min(title.len, core.sr_titles[count].len);
        @memcpy(core.sr_titles[count][0..tlen], title[0..tlen]);
        core.sr_title_lens[count] = tlen;
        core.sr_cover_url_lens[count] = 0;
        if (item.cover.len > 0) {
            var cov_buf: [640]u8 = undefined;
            const cov = madara.resolveUrl(base, item.cover, &cov_buf);
            if (cov.len <= core.sr_cover_urls[count].len) {
                @memcpy(core.sr_cover_urls[count][0..cov.len], cov);
                core.sr_cover_url_lens[count] = cov.len;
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

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn fetchExpandedReadingHtml(id: []const u8, url: []const u8, out: []u8) usize {
    if (!std.mem.eql(u8, id, "comicbookplus")) return core.fetchMaybeUnblocked(url, out);
    // This publisher rejects the generic browser UA but serves the named app
    // client. Keep its status handling on the common fetch seam.
    var headers: [2048]u8 = undefined;
    @import("../../core/rate_limit.zig").acquireUrl(url, 2.0);
    const result = @import("../reliable_fetch.zig").request(url, out, &headers, .{
        .user_agent = @import("../../core/app_meta.zig").user_agent_with_url,
        .timeout_secs = 15,
        .cancel_epoch = core.browseEpoch(),
    });
    return if (result.ok()) result.body.len else 0;
}

pub fn loadExpandedComic(id: []const u8, raw_detail: []const u8, gen: u32) bool {
    const raw_base = @import("../../core/source_config.zig").get(id, "base") orelse return false;
    var base_buf: [512]u8 = undefined;
    if (raw_base.len > base_buf.len) return false;
    @memcpy(base_buf[0..raw_base.len], raw_base);
    const base = base_buf[0..raw_base.len];
    var detail_buf: [1024]u8 = undefined;
    const detail = expanded.html.sourceUrl(&detail_buf, base, raw_detail) orelse return false;
    const body = alloc.alloc(u8, 4 * 1024 * 1024) catch return false;
    defer alloc.free(body);
    var count: usize = 0;
    if (std.mem.eql(u8, id, "comicbookplus")) {
        const n = fetchExpandedReadingHtml(id, detail, body);
        const viewer = expanded.comicBookViewer(body[0..n]) orelse return false;
        const image_origin = viewer.image_origin orelse std.mem.trimEnd(u8, base, "/");
        const official_host = std.ascii.eqlIgnoreCase(image_origin, "https://box01.comicbookplus.com") or
            std.ascii.eqlIgnoreCase(image_origin, "https://comicbookplus.com");
        // The public viewer obtains a per-issue token for pages after the cover.
        // Unsigned requests can return a publisher placeholder with HTTP 200.
        const token = if (official_host and viewer.pages > 1) blk: {
            var endpoint_buf: [128]u8 = undefined;
            const endpoint = expanded.comicBookTokenUrl(&endpoint_buf, viewer.directory) orelse return false;
            @import("../../core/rate_limit.zig").acquireUrl(endpoint, 2.0);
            var response: [1024]u8 = undefined;
            const json = @import("../reliable_fetch.zig").fetch(endpoint, &response, .{
                .referer = detail,
                .user_agent = @import("../../core/app_meta.zig").user_agent_with_url,
                .timeout_secs = 15,
                .cancel_epoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } },
                .https_only = true,
            }) orelse return false;
            break :blk expanded.comicBookToken(alloc, json) orelse return false;
        } else null;
        if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
        for (0..@min(viewer.pages, state.app.comic.page_urls.len)) |i| {
            const image = expanded.comicBookPageUrl(&state.app.comic.page_urls[i], image_origin, viewer, i, token) orelse return false;
            state.app.comic.page_url_lens[i] = image.len;
            count += 1;
        }
        if (detail.len <= state.app.comic.referer.len) {
            @memcpy(state.app.comic.referer[0..detail.len], detail);
            state.app.comic.referer_len = detail.len;
        }
        if (viewer.pages > count) {
            logs.pushLog("warn", "comics", "Comic exceeds the reader's page limit", false);
            state.showToastTyped(std.fmt.comptimePrint("This issue exceeds the {d}-page reader limit", .{state.MAX_COMIC_PAGES}), .warning);
        }
    } else {
        var url_buf: [1200]u8 = undefined;
        const chapters_url = expanded.weebChapterList(&url_buf, base, detail) orelse return false;
        const n = core.fetchMaybeUnblocked(chapters_url, body);
        var it = expanded.html.AnchorIter{ .html = body[0..n], .path = "/chapters/" };
        // Site order is newest first; start reading at its oldest chapter.
        var chapter_buf: [1024]u8 = undefined;
        var chapter_len: usize = 0;
        while (it.next()) |chapter| {
            if (chapter.url.len > chapter_buf.len) continue;
            @memcpy(chapter_buf[0..chapter.url.len], chapter.url);
            chapter_len = chapter.url.len;
        }
        if (chapter_len == 0 or workers.isQuitting()) return false;
        const images_url = expanded.weebImages(&url_buf, base, chapter_buf[0..chapter_len]) orelse return false;
        const pn = core.fetchMaybeUnblocked(images_url, body);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, body[0..pn], pos, "<img")) |im| {
            if (count >= state.app.comic.page_urls.len) break;
            const gt = std.mem.indexOfScalarPos(u8, body[0..pn], im, '>') orelse break;
            pos = gt + 1;
            const src = expanded.html.attr(body[im..pos], "src") orelse continue;
            if (!std.mem.startsWith(u8, src, "https://") or src.len >= state.app.comic.page_urls[count].len) continue;
            @memcpy(state.app.comic.page_urls[count][0..src.len], src);
            state.app.comic.page_url_lens[count] = src.len;
            count += 1;
        }
    }
    state.app.comic.page_count = count;
    return count > 0;
}
