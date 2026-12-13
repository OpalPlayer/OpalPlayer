//! Western publisher sources (western_comics.zig catalogs): issue search and
//! complete free issues, with the issue list kept for the chapter drawer.
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const western = @import("../western_comics.zig");
const core = @import("../comics.zig");

/// Fetch + merge ONE readallcomics page, writing rows from slot `start`.
/// Returns the number of new rows (0 if the source is not installed / errored).
/// Worker-thread only.
pub const WesternChapterRow = struct {
    route_buf: [512]u8 = @splat(0),
    route_len: usize = 0,
    title_buf: [160]u8 = @splat(0),
    title_len: usize = 0,
    selected: bool = false,
    /// What was read of the chapter (series chapter lists; western issues stay unread).
    read: @import("../comic_library.zig").ChapterRead = .{},
    pub fn route(self: *const @This()) []const u8 {
        return self.route_buf[0..self.route_len];
    }
    pub fn title(self: *const @This()) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};

pub var western_chapters: [512]WesternChapterRow = @splat(.{});

pub var western_chapter_count: usize = 0;

pub var western_chapter_mutex: @import("../../core/sync.zig").Mutex = .{};

pub fn loadWesternComic(value: []const u8, gen: u32, failure: *core.LoadFailure) bool {
    core.read_hint_mutex.lock();
    const issue = if (core.read_hint.generation == gen) core.read_hint.issue else null;
    core.read_hint_mutex.unlock();
    const book = western.loadIssue(value, .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } }, issue) catch |err| {
        failure.* = switch (err) {
            error.NoIssues => .no_issues,
            error.NoPages => .no_pages,
            error.MissingIssue => .missing_issue,
            error.ConfirmationRequired => .age_confirmation,
            error.TooLarge => .too_large,
            else => .unavailable,
        };
        if (state.app.comic.dl_gen.load(.acquire) == gen) logs.pushLog("error", "comics", @errorName(err), true);
        return false;
    };
    defer book.deinit();
    if (state.app.comic.dl_gen.load(.acquire) != gen) return false;
    const identity = western.pure.splitRoute(value) orelse return false;
    var base_buf: [512]u8 = undefined;
    const base = @import("../../core/source_config.zig").copyValue(@tagName(identity.provider), "base", &base_buf) orelse return false;
    for (book.pages[0..book.page_count], 0..) |*page, index| {
        @memcpy(state.app.comic.page_urls[index][0..page.len], page.get());
        state.app.comic.page_url_lens[index] = page.len;
    }
    state.app.comic.page_count = book.page_count;
    @memcpy(state.app.comic.referer[0..book.referer.len], book.referer.get());
    state.app.comic.referer_len = book.referer.len;
    // Use the exact selected issue for resume and Continue, even when the
    // reader was opened from a series card.
    var selected_route: [512]u8 = undefined;
    if (western.pure.route(&selected_route, identity.provider, base, identity.work, book.chapters[book.selected].url.get())) |route| {
        @memcpy(state.app.comic.url_buf[0..route.len], route);
        state.app.comic.url_len = route.len;
        core.armResumeForCurrent();
    }
    const title = book.chapters[book.selected].title.get();
    @memcpy(state.app.comic.title[0..title.len], title);
    state.app.comic.title_len = title.len;
    if (book.selected > 0) if (western.pure.route(&state.app.comic.prev_url, identity.provider, base, identity.work, book.chapters[book.selected - 1].url.get())) |route| {
        state.app.comic.prev_url_len = route.len;
    };
    if (book.selected + 1 < book.count) if (western.pure.route(&state.app.comic.next_url, identity.provider, base, identity.work, book.chapters[book.selected + 1].url.get())) |route| {
        state.app.comic.next_url_len = route.len;
    };
    western_chapter_mutex.lock();
    defer western_chapter_mutex.unlock();
    western_chapter_count = 0;
    for (book.chapters[0..book.count], 0..) |*chapter, index| {
        var row: WesternChapterRow = .{ .selected = index == book.selected };
        const route = western.pure.route(&row.route_buf, identity.provider, base, identity.work, chapter.url.get()) orelse continue;
        row.route_len = route.len;
        @memcpy(row.title_buf[0..chapter.title.len], chapter.title.get());
        row.title_len = chapter.title.len;
        western_chapters[western_chapter_count] = row;
        western_chapter_count += 1;
    }
    return true;
}

pub fn fetchWesternComicPage(provider: western.Provider, query: []const u8, page: u32, gen: u32) usize {
    const rows = alloc.alloc(western.pure.Item, core.RESULTS_PER_PAGE) catch return 0;
    defer alloc.free(rows);
    const count = western.search(provider, query, page, .{ .epoch32 = .{ .value = &core.search_gen, .expected = gen } }, rows);
    core.search_rows_mutex.lock();
    defer core.search_rows_mutex.unlock();
    if (core.search_gen.load(.acquire) != gen) return 0;
    const start = core.comicAppendStart(gen, 0);
    var end = start;
    for (rows[0..count]) |*row| {
        if (end >= core.MAX_SEARCH_RESULTS) break;
        if (row.route.len >= core.sr_urls[end].len) continue;
        var duplicate = false;
        for (0..end) |i| if (std.mem.eql(u8, core.sr_urls[i][0..core.sr_url_lens[i]], row.route.get())) {
            duplicate = true;
        };
        if (duplicate) continue;
        @memcpy(core.sr_urls[end][0..row.route.len], row.route.get());
        core.sr_url_lens[end] = row.route.len;
        const title_len = @min(row.title.len, core.sr_titles[end].len);
        @memcpy(core.sr_titles[end][0..title_len], row.title.get()[0..title_len]);
        core.sr_title_lens[end] = title_len;
        @memcpy(core.sr_cover_urls[end][0..row.cover.len], row.cover.get());
        core.sr_cover_url_lens[end] = row.cover.len;
        core.sr_cover_gen[end] = gen;
        core.sr_cover_failed[end] = false;
        end += 1;
    }
    core.commitComicRows(gen, start, end);
    return end - start;
}
