//! Webcomics: ComicFury profiles and the verified public webcomic catalog
//! (webcomic_sources.zig), read strip by strip with previous/next links.
const std = @import("std");
const state = @import("../../core/state.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const workers = @import("../../core/workers.zig");
const comicfury = @import("../comicfury_pure.zig");
const core = @import("../comics.zig");

pub fn loadComicFury(profile: []const u8, gen: u32, failure: *core.LoadFailure) bool {
    var base_buf: [512]u8 = undefined;
    const configured = @import("../../core/source_config.zig").copyValue("comicfury", "base", &base_buf) orelse return false;
    const base = base_buf[0..configured.len];
    var url_buf: [1024]u8 = undefined;
    const author_allowed = std.mem.eql(u8, std.mem.trimEnd(u8, base, "/"), "https://comicfury.com");
    var author = if (author_allowed) comicfury.authorOrigin(profile) else null;
    var page_url = if (author != null) profile else comicfury.firstPageUrl(&url_buf, base, profile) orelse return false;
    const body = alloc.alloc(u8, 2 * 1024 * 1024) catch return false;
    defer alloc.free(body);
    var headers: [2048]u8 = undefined;
    const epoch: @import("../../core/bounded_process.zig").CancelEpoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } };
    @import("../../core/rate_limit.zig").acquireUrl(page_url, 2.0);
    var response = @import("../reliable_fetch.zig").request(page_url, body, &headers, .{ .timeout_secs = 12, .cancel_epoch = epoch, .https_only = true, .follow_redirects = author == null });

    var author_buf: [512]u8 = undefined;
    if (author == null and author_allowed and (response.status == 404 or response.ok())) {
        if (comicfury.authorHome(&author_buf, page_url, response.body)) |home| {
            page_url = home;
            author = comicfury.authorOrigin(home);
            @import("../../core/rate_limit.zig").acquireUrl(home, 2.0);
            response = @import("../reliable_fetch.zig").request(home, body, &headers, .{ .timeout_secs = 12, .cancel_epoch = epoch, .https_only = true, .follow_redirects = false });
        }
    }
    if (!response.ok() or workers.isQuitting() or state.app.comic.dl_gen.load(.acquire) != gen) return false;
    if (std.mem.indexOf(u8, response.body, "<title>Content Warning - Comic Fury") != null) {
        failure.* = .creator_warning;
        return false;
    }
    var it = comicfury.ImageIter{ .body = response.body };
    var count: usize = 0;
    while (it.next()) |image| {
        if (count >= state.app.comic.page_urls.len) break;
        if (image.len > state.app.comic.page_urls[count].len) continue;
        if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
        @memcpy(state.app.comic.page_urls[count][0..image.len], image);
        state.app.comic.page_url_lens[count] = image.len;
        count += 1;
    }
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
    if (author) |origin| {
        if (page_url.len <= state.app.comic.referer.len) {
            @memcpy(state.app.comic.referer[0..page_url.len], page_url);
            state.app.comic.referer_len = page_url.len;
        }
        if (comicfury.authorAdjacent(&state.app.comic.next_url, origin, response.body, "next")) |next| state.app.comic.next_url_len = next.len;
        if (comicfury.authorAdjacent(&state.app.comic.prev_url, origin, response.body, "prev")) |previous| state.app.comic.prev_url_len = previous.len;
    } else {
        if (comicfury.adjacentRoute(&state.app.comic.next_url, base, page_url, response.body, true)) |next| state.app.comic.next_url_len = next.len;
        if (comicfury.adjacentRoute(&state.app.comic.prev_url, base, page_url, response.body, false)) |previous| state.app.comic.prev_url_len = previous.len;
    }
    state.app.comic.page_count = count;
    return count > 0;
}

pub fn validComicFuryListing(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "webcomic-results") != null;
}

pub fn loadPublicWebcomic(provider: @import("../webcomic_sources.zig").Provider, route: []const u8, gen: u32) bool {
    var base_buf: [512]u8 = undefined;
    const base = @import("../../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse return false;
    const row = @import("../webcomic_sources.zig").load(provider, base, route, .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } }) orelse return false;
    if (workers.isQuitting() or state.app.comic.dl_gen.load(.acquire) != gen) return false;
    @memcpy(state.app.comic.page_urls[0][0..row.image_len], row.image[0..row.image_len]);
    state.app.comic.page_url_lens[0] = row.image_len;
    state.app.comic.page_count = 1;
    const title_len = @min(row.title_len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..title_len], row.title[0..title_len]);
    state.app.comic.title_len = title_len;
    return true;
}

pub fn fetchPublicWebcomicSearch(query: []const u8, gen: u32, start_hint: usize, provider: @import("../webcomic_sources.zig").Provider) usize {
    const module = @import("../webcomic_sources.zig");
    var base_buf: [512]u8 = undefined;
    const base = @import("../../core/source_config.zig").copyValue(@tagName(provider), "base", &base_buf) orelse return 0;
    const rows = alloc.alloc(module.Item, 6) catch return 0;
    defer alloc.free(rows);
    const result = module.searchInto(provider, base, query, rows, .{ .epoch32 = .{ .value = &core.search_gen, .expected = gen } });
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, start_hint);
    if (core.search_gen.load(.acquire) != gen) return 0;
    var count = start;
    for (rows[0..result.count]) |row| {
        if (count >= @min(core.MAX_SEARCH_RESULTS, start + core.RESULTS_PER_PAGE)) break;
        if (row.route_len > core.sr_urls[count].len or row.image_len > core.sr_cover_urls[count].len) continue;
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
        @memcpy(core.sr_cover_urls[count][0..row.image_len], row.image[0..row.image_len]);
        core.sr_cover_url_lens[count] = row.image_len;
        core.sr_cover_gen[count] = gen;
        core.sr_cover_failed[count] = false;
        count += 1;
    }
    core.commitComicRows(gen, start, count);
    return count - start;
}
