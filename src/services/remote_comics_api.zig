//! Comics catalog and reader HTTP adapters; shared wire helpers, owner-thread actions.
const std = @import("std");
const state = @import("../core/state.zig");
const txt = @import("../core/text.zig");
const wire = @import("remote_http.zig");
const getQueryParam = wire.queryParam;
const urlDecode = wire.urlDecode;
const sendJson = wire.sendJson;
const sendJsonStatus = wire.sendJsonStatus;
const escJsonWrite = wire.writeJsonString;

pub fn apiComics(stream: std.Io.net.Stream, api_path: []const u8, query: []const u8) void {
    if (std.mem.eql(u8, api_path, "/comics/more")) {
        @import("comics.zig").loadMoreResults();
        sendJson(stream, "{\"ok\":true}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/load")) {
        if (getQueryParam(query, "url")) |url| {
            var decoded: [512]u8 = undefined;
            const comic_url = urlDecode(url, &decoded) orelse url;
            // A remote client must not make the host open its own files: local
            // archive routes (cbz:/file:/absolute paths) are desktop-only.
            if (@import("reader_pure.zig").localArchivePath(comic_url) != null) {
                sendJsonStatus(stream, "403 Forbidden", "{\"error\":\"local archives open in the desktop app\"}");
                return;
            }
            const comics_svc = @import("comics.zig");
            // `continue=1` (a series card): open the chapter read last, as a
            // desktop card does. Without it the route opens as given.
            var continue_buf: [512]u8 = undefined;
            const wants_continue = std.mem.eql(u8, getQueryParam(query, "continue") orelse "", "1");
            const route = if (wants_continue) comics_svc.cardRoute(comic_url, &continue_buf) else comic_url;
            // The card's title names the series, as a desktop card click does.
            var title_buf: [256]u8 = undefined;
            const raw_title = getQueryParam(query, "title") orelse "";
            const title = urlDecode(raw_title, &title_buf) orelse raw_title;
            // And its cover, for the Reading shelf.
            var cover_buf: [512]u8 = undefined;
            const raw_cover = getQueryParam(query, "cover") orelse "";
            const cover = urlDecode(raw_cover, &cover_buf) orelse "";
            // Defer to the UI thread: loadComic frees textures via dvui (UI-only).
            comics_svc.requestLoadTitled(route, txt.safeUtf8(title), cover);
        }
        sendJson(stream, "{\"ok\":true,\"action\":\"load_comic\"}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/search")) {
        const q = getQueryParam(query, "q") orelse "";
        var decoded: [256]u8 = undefined;
        const term = txt.safeUtf8(urlDecode(q, &decoded) orelse q);
        const comics_svc = @import("comics.zig");
        if (getQueryParam(query, "source")) |source| {
            if (!comics_svc.searchComicsFrom(term, source)) {
                sendJsonStatus(stream, "400 Bad Request", "{\"error\":\"comic source is unknown or not installed\"}");
                return;
            }
        } else comics_svc.searchComics(term);
        sendJson(stream, "{\"ok\":true,\"action\":\"comic_search\"}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/results")) {
        const comics_svc = @import("comics.zig");
        const comics_pure = @import("comics_pure.zig");
        comics_svc.loadPopularOnce();
        const a = @import("../core/alloc.zig").allocator;
        const rows = a.alloc(comics_svc.OwnedSearchRow, comics_svc.MAX_SEARCH_RESULTS) catch {
            sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"comic snapshot unavailable\"}");
            return;
        };
        defer a.free(rows);
        const count = comics_svc.copySearchSnapshot(rows);
        var field_bytes: usize = 0;
        for (rows[0..count]) |row| field_bytes += row.title_len + row.url_len + row.cover_len;
        const json_buf = a.alloc(u8, comics_pure.catalogJsonCapacity(count, field_bytes)) catch {
            sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"comic response unavailable\"}");
            return;
        };
        defer a.free(json_buf);
        var w = std.Io.Writer.fixed(json_buf);
        w.print("{{\"loading_more\":{s},\"has_more\":{s},\"loading\":{s},\"source\":\"{s}\",\"xkcd_installed\":{s},\"smbc_installed\":{s},\"poorlydrawnlines_installed\":{s},\"latestcomics_installed\":{s},\"ysk_installed\":{s},\"xoxo_installed\":{s},\"imagecomics_installed\":{s},\"globalcomix_installed\":{s},\"results\":", .{
            if (comics_svc.loadingMoreResults()) "true" else "false",
            if (comics_svc.hasMoreResults()) "true" else "false",
            if (comics_svc.searching()) "true" else "false",
            comics_svc.selectedSourceName(),
            if (@import("../core/source_config.zig").has("xkcd")) "true" else "false",
            if (@import("../core/source_config.zig").has("smbc")) "true" else "false",
            if (@import("../core/source_config.zig").has("poorlydrawnlines")) "true" else "false",
            if (@import("../core/source_config.zig").has("latestcomics")) "true" else "false",
            if (@import("../core/source_config.zig").has("ysk")) "true" else "false",
            if (@import("../core/source_config.zig").has("xoxo")) "true" else "false",
            if (@import("../core/source_config.zig").has("imagecomics")) "true" else "false",
            if (@import("../core/source_config.zig").has("globalcomix")) "true" else "false",
        }) catch {
            sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"comic serialization failed\"}");
            return;
        };
        comics_pure.writeCatalogRows(&w, rows[0..count]) catch {
            sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"comic serialization failed\"}");
            return;
        };
        finishComicCatalog(&w) catch {
            sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"comic serialization failed\"}");
            return;
        };
        sendJson(stream, json_buf[0..w.end]);
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/progress")) {
        // The page a remote reader is on, for the comic it has open (`url`).
        // The owner loop applies and persists it, so reading in the web UI
        // resumes where it stopped, the same as reading on the desktop.
        var decoded: [512]u8 = undefined;
        const raw = getQueryParam(query, "url") orelse "";
        const route = urlDecode(raw, &decoded) orelse raw;
        const page = std.fmt.parseInt(usize, getQueryParam(query, "page") orelse "", 10) catch {
            sendJsonStatus(stream, "400 Bad Request", "{\"error\":\"page must be a number\"}");
            return;
        };
        if (!@import("comics.zig").requestPage(page, route)) {
            sendJsonStatus(stream, "409 Conflict", "{\"error\":\"that comic is not the one open\"}");
            return;
        }
        sendJson(stream, "{\"ok\":true,\"action\":\"comic_progress\"}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/find")) {
        // Search every source for the series being read; opening it from the
        // results goes to `chapter` (default: the chapter open or that failed).
        const comics_svc = @import("comics.zig");
        var name_buf: [256]u8 = undefined;
        const name = comics_svc.openSeriesName(&name_buf);
        if (name.len == 0) {
            sendJsonStatus(stream, "409 Conflict", "{\"error\":\"no series is open\"}");
            return;
        }
        const chapter: ?u32 = if (getQueryParam(query, "chapter")) |text|
            @import("comic_chapters_pure.zig").parseNumber(text)
        else
            comics_svc.openChapterNumber();
        comics_svc.requestFindElsewhere(chapter);
        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeAll("{\"ok\":true,\"action\":\"comic_find\",\"query\":\"") catch return;
        escJsonWrite(&w, txt.safeUtf8(name));
        w.writeAll("\"") catch return;
        if (chapter) |n| w.print(",\"chapter\":{d}", .{n / 1000}) catch return;
        w.writeAll("}") catch return;
        sendJson(stream, buf[0..w.end]);
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/info")) {
        sendSeriesInfo(stream);
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/shelf")) {
        sendShelf(stream);
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/shelf/refresh")) {
        // Fetch every shelf series' chapter list now (MangaDex, Suwayomi).
        const started = @import("comic_shelf.zig").refresh(true);
        sendJson(stream, if (started) "{\"ok\":true,\"action\":\"shelf_refresh\"}" else "{\"ok\":true,\"action\":\"shelf_refresh\",\"already\":true}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/shelf/hide")) {
        var decoded: [512]u8 = undefined;
        const raw = getQueryParam(query, "url") orelse "";
        const route = urlDecode(raw, &decoded) orelse raw;
        if (route.len == 0) {
            sendJsonStatus(stream, "400 Bad Request", "{\"error\":\"url is required\"}");
            return;
        }
        @import("comic_library.zig").hideFromShelf(route);
        sendJson(stream, "{\"ok\":true,\"action\":\"shelf_hide\"}");
        return;
    }
    if (std.mem.eql(u8, api_path, "/comics/close")) {
        // closeComic frees dvui textures → UI thread only; requestClose defers.
        @import("comics.zig").requestClose();
        sendJson(stream, "{\"ok\":true,\"action\":\"close_comic\"}");
        return;
    }
    // Return current state. `downloaded` vs `pages` is what the reader polls to
    // know which /api/comics/page?i= indices will answer 200 rather than 404.
    const cm = &state.app.comic;
    const reader_loading = cm.is_loading.load(.acquire) or cm.pending_load.load(.acquire) or cm.pending_close.load(.acquire);
    const a = @import("../core/alloc.zig").allocator;
    const comics_for_size = @import("comics.zig");
    const western_for_size = @import("western_comics_pure.zig").splitRoute(cm.url_buf[0..@min(cm.url_len, cm.url_buf.len)]) != null;
    // Each chapter row is at most ~1.5 KB escaped (512-byte route, 160-byte
    // title); the page list and header fit in the base. A long series must
    // not overflow the buffer and leave the request unanswered.
    const rows_for_size = if (reader_loading) 0 else comics_for_size.readerChapterCount(western_for_size);
    const json_buf = a.alloc(u8, 64 * 1024 + rows_for_size * 1600) catch return;
    defer a.free(json_buf);
    var w = std.Io.Writer.fixed(json_buf);
    w.print("{{\"loading\":{s},\"pages\":{d},\"downloaded\":{d},\"current\":{d},\"has_next\":{s},\"has_prev\":{s},\"title\":\"", .{
        if (reader_loading) "true" else "false",
        cm.page_count,
        cm.dl_progress.load(.acquire),
        @import("comics.zig").readingPage(),
        if (cm.next_url_len > 0) "true" else "false",
        if (cm.prev_url_len > 0) "true" else "false",
    }) catch return;
    escJsonWrite(&w, txt.safeUtf8(cm.title[0..@min(cm.title_len, cm.title.len)]));
    w.writeAll("\",\"url\":\"") catch return;
    escJsonWrite(&w, cm.url_buf[0..cm.url_len]);
    w.writeAll("\",\"next_url\":\"") catch return;
    escJsonWrite(&w, cm.next_url[0..@min(cm.next_url_len, cm.next_url.len)]);
    // Pages of the next chapter already downloaded (comic_prefetch).
    w.print("\",\"next_ready\":{d},\"prev_url\":\"", .{@import("comic_prefetch.zig").heldPages(cm.next_url[0..@min(cm.next_url_len, cm.next_url.len)])}) catch return;
    escJsonWrite(&w, cm.prev_url[0..@min(cm.prev_url_len, cm.prev_url.len)]);
    const comics_svc = @import("comics.zig");
    if (!reader_loading) if (comics_svc.loadFailure()) |failure| {
        w.writeAll("\",\"load_message\":\"") catch return;
        escJsonWrite(&w, failure.message());
        if (failure == .age_confirmation or failure == .creator_warning) {
            var publisher_buf: [512]u8 = undefined;
            if (comics_svc.publisherConfirmationUrl(cm.url_buf[0..@min(cm.url_len, cm.url_buf.len)], &publisher_buf)) |url| {
                w.writeAll("\",\"publisher_url\":\"") catch return;
                escJsonWrite(&w, url);
            }
        }
    };
    w.writeAll("\",\"chapters\":[") catch return;
    // Every source with a chapter list (MangaDex, western issues, Madara,
    // MangaThemesia, Suwayomi), the same rows as the desktop drawer.
    if (comics_svc.hasChapterList() and !reader_loading) {
        const western_reader = @import("western_comics_pure.zig").splitRoute(cm.url_buf[0..@min(cm.url_len, cm.url_buf.len)]) != null;
        var i: usize = 0;
        while (comics_svc.readerChapterRow(i, western_reader)) |row| : (i += 1) {
            if (i > 0) w.writeAll(",") catch return;
            w.writeAll("{\"title\":\"") catch return;
            escJsonWrite(&w, txt.safeUtf8(row.title()));
            w.writeAll("\",\"url\":\"") catch return;
            escJsonWrite(&w, row.route());
            w.print("\",\"selected\":{s},\"read\":\"{s}\",\"page\":{d},\"page_count\":{d}}}", .{
                if (row.selected) "true" else "false",
                switch (row.read.mark) {
                    .unread => "",
                    .started => "started",
                    .finished => "finished",
                },
                row.read.page,
                row.read.pages,
            }) catch return;
        }
    }
    w.writeAll("]") catch return;
    // Series totals and the chapter to continue with (series chapter lists).
    var progress: comics_svc.SeriesProgress = .{};
    if (!reader_loading and comics_svc.seriesProgress(&progress)) {
        w.print(",\"series\":{{\"chapters\":{d},\"read\":{d},\"missing\":{d}", .{ progress.summary.total, progress.summary.read, progress.summary.missing }) catch return;
        if (progress.summary.position) |p| w.print(",\"position\":{d}", .{p}) catch return;
        w.writeAll(",\"continue_url\":\"") catch return;
        escJsonWrite(&w, progress.continue_route[0..progress.continue_len]);
        w.writeAll("\"") catch return;
        // The end of the open chapter: the next chapter's name and the
        // chapters this source skips before it.
        var end: @import("comic_chapter_list.zig").EndOfChapter = .{};
        if (comics_svc.openEndOfChapter(&end)) {
            w.writeAll(",\"chapter_title\":\"") catch return;
            escJsonWrite(&w, txt.safeUtf8(end.titleSlice()));
            w.writeAll("\",\"next_title\":\"") catch return;
            escJsonWrite(&w, txt.safeUtf8(end.nextTitleSlice()));
            w.writeAll("\"") catch return;
            if (end.gap) |gap| w.print(",\"gap_from\":{d},\"gap_to\":{d}", .{ gap.from, gap.to }) catch return;
            // The chapter to look for on other sources (skipped, or newer).
            if (@import("comic_chapters_pure.zig").findTarget(end.gap, end.has_next, comics_svc.openChapterNumber())) |wanted|
                w.print(",\"find_chapter\":{d}", .{wanted / 1000}) catch return;
        }
        w.writeAll("}") catch return;
    }
    w.writeAll(",\"ready_pages\":[") catch return;
    var ready_count: usize = 0;
    for (0..@min(cm.page_count, cm.page_pixels.len)) |idx| {
        if (!comics_svc.pageReady(idx)) continue;
        if (ready_count > 0) w.writeAll(",") catch return;
        w.print("{d}", .{idx}) catch return;
        ready_count += 1;
    }
    w.writeAll("]}") catch return;
    sendJson(stream, json_buf[0..w.end]);
}

/// "About this series" for the series being read (AniList). The first call
/// starts the lookup; poll until `status` is no longer "loading".
fn sendSeriesInfo(stream: std.Io.net.Stream) void {
    const comics_svc = @import("comics.zig");
    const comic_info = @import("comic_info.zig");
    var name_buf: [256]u8 = undefined;
    const name = comics_svc.openSeriesName(&name_buf);
    if (name.len == 0) {
        sendJson(stream, "{\"status\":\"none\"}");
        return;
    }
    comic_info.ensure(name, @import("comic_info_pure.zig").mangaRoute(state.app.comic.url_buf[0..state.app.comic.url_len]));
    const a = @import("../core/alloc.zig").allocator;
    const info = a.create(comic_info.Info) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"info unavailable\"}");
        return;
    };
    defer a.destroy(info);
    const status = comic_info.snapshot(name, info);
    const json_buf = a.alloc(u8, 48 * 1024) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"info unavailable\"}");
        return;
    };
    defer a.free(json_buf);
    var w = std.Io.Writer.fixed(json_buf);
    writeSeriesInfo(&w, status, info, comics_svc.openSeriesSummary()) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"info serialization failed\"}");
        return;
    };
    sendJson(stream, json_buf[0..w.end]);
}

fn writeSeriesInfo(w: *std.Io.Writer, status: @import("comic_info.zig").Status, info: *const @import("comic_info.zig").Info, summary: anytype) !void {
    const info_pure = @import("comic_info_pure.zig");
    try w.print("{{\"status\":\"{s}\"", .{@tagName(status)});
    if (status != .found) return w.writeAll("}");
    try w.print(",\"provider\":\"{s}\",\"unit\":\"{s}\",\"title\":\"", .{ info.provider.label(), info.provider.unit() });
    escJsonWrite(w, txt.safeUtf8(info.titleSlice()));
    try w.writeAll("\",\"publisher\":\"");
    escJsonWrite(w, txt.safeUtf8(info.publisherSlice()));
    try w.writeAll("\",\"synopsis\":\"");
    escJsonWrite(w, txt.safeUtf8(info.synopsisSlice()));
    try w.writeAll("\",\"genres\":\"");
    escJsonWrite(w, txt.safeUtf8(info.genresSlice()));
    try w.writeAll("\",\"series_status\":\"");
    escJsonWrite(w, info.status);
    try w.writeAll("\",\"url\":\"");
    escJsonWrite(w, txt.safeUtf8(info.urlSlice()));
    try w.writeAll("\"");
    if (info.year) |y| try w.print(",\"year\":{d}", .{y});
    if (info.score) |s| try w.print(",\"score\":{d}", .{s});
    if (info.chapters) |c| try w.print(",\"chapters\":{d}", .{c});
    if (info.volumes) |v| try w.print(",\"volumes\":{d}", .{v});
    var line_buf: [96]u8 = undefined;
    if (summary) |s| if (info_pure.coverageLine(&line_buf, info.chapters, std.mem.eql(u8, info.status, "Completed"), s.total)) |line| {
        try w.writeAll(",\"coverage\":\"");
        escJsonWrite(w, line);
        try w.writeAll("\"");
    };
    for ([_]struct { key: []const u8, rows: []const info_pure.Related }{
        .{ .key = "related", .rows = info.relatedSlice() },
        .{ .key = "recommended", .rows = info.recommendedSlice() },
        .{ .key = "aliases", .rows = info.aliasesSlice() },
    }) |list| {
        try w.print(",\"{s}\":[", .{list.key});
        for (list.rows, 0..) |*r, i| {
            if (i > 0) try w.writeAll(",");
            try w.writeAll("{\"relation\":\"");
            escJsonWrite(w, r.relationSlice());
            try w.writeAll("\",\"title\":\"");
            escJsonWrite(w, txt.safeUtf8(r.titleSlice()));
            try w.print("\",\"anime\":{s}}}", .{if (r.anime) "true" else "false"});
        }
        try w.writeAll("]");
    }
    try w.writeAll("}");
}

/// The Reading shelf: series read recently, the chapter to continue with and
/// how many chapters the source lists after the one read last.
fn sendShelf(stream: std.Io.net.Stream) void {
    const library = @import("comic_library.zig");
    const shelf = @import("comic_shelf.zig");
    const a = @import("../core/alloc.zig").allocator;
    const items = a.alloc(library.ShelfItem, shelf.SHELF_MAX) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"shelf unavailable\"}");
        return;
    };
    defer a.free(items);
    const n = library.loadShelf(items);
    // Each item is at most ~1.7K of fields, escaped up to 6× for control bytes.
    const json_buf = a.alloc(u8, 256 + n * 12 * 1024) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"shelf unavailable\"}");
        return;
    };
    defer a.free(json_buf);
    var w = std.Io.Writer.fixed(json_buf);
    writeShelf(&w, items[0..n], shelf.refreshing()) catch {
        sendJsonStatus(stream, "500 Internal Server Error", "{\"error\":\"shelf serialization failed\"}");
        return;
    };
    sendJson(stream, json_buf[0..w.end]);
}

fn writeShelf(w: *std.Io.Writer, items: []const @import("comic_library.zig").ShelfItem, refreshing: bool) !void {
    try w.print("{{\"refreshing\":{s},\"items\":[", .{if (refreshing) "true" else "false"});
    for (items, 0..) |*item, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"url\":\"");
        escJsonWrite(w, txt.safeUtf8(item.routeSlice()));
        try w.writeAll("\",\"title\":\"");
        escJsonWrite(w, txt.safeUtf8(item.titleSlice()));
        try w.writeAll("\",\"cover\":\"");
        escJsonWrite(w, txt.safeUtf8(item.coverSlice()));
        try w.writeAll("\",\"continue_url\":\"");
        escJsonWrite(w, txt.safeUtf8(item.lastRouteSlice()));
        try w.writeAll("\",\"last_title\":\"");
        escJsonWrite(w, txt.safeUtf8(item.lastTitleSlice()));
        try w.print("\",\"new\":{d},\"unread\":{d},\"finished\":{s}}}", .{ item.new_count, item.unread_count, if (item.last_finished) "true" else "false" });
    }
    try w.writeAll("]}");
}

fn finishComicCatalog(writer: *std.Io.Writer) !void {
    const comics = @import("comics.zig");
    const unavailable = !comics.searching() and comics.readAllComicsUnavailable();
    try writer.print(",\"source_unavailable\":{s},\"sources\":[", .{if (unavailable) "true" else "false"});
    var first = true;
    for (comics.sourceFilters()) |source| {
        if (!source.visible) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        const id: comics.Source = @fromBackingInt(@intCast(source.id));
        try writer.print("{{\"id\":\"{s}\",\"name\":\"", .{@tagName(id)});
        escJsonWrite(writer, source.label);
        try writer.writeAll("\"}");
    }
    try writer.writeAll("]}");
}
