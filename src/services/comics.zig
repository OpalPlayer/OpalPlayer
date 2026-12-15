const browse_filters = @import("../ui/browse_filters.zig");
const std = @import("std");
const components = @import("../ui/components.zig");
const reader_components = @import("../ui/components.zig");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const theme = @import("../ui/theme.zig");
const shared_components = @import("../ui/components.zig");
const media_card = @import("../ui/media_card.zig");
const icons = @import("icons");
const logs = @import("../core/logs.zig");

const alloc = @import("../core/alloc.zig").allocator;
const safeUtf8 = @import("../core/text.zig").safeUtf8;
const workers = @import("../core/workers.zig");
const pure = @import("comics_pure.zig");
const reader_pure = @import("reader_pure.zig");
const cbz_pure = @import("cbz_pure.zig");
const expanded = @import("expanded_reading_pure.zig");
const comicfury = @import("comicfury_pure.zig");
const western = @import("western_comics.zig");
const comic_handoff = @import("comic_handoff_pure.zig");
const narration = @import("comic_narration.zig");
const chapters = @import("comic_chapters_pure.zig");
const chapter_list = @import("comic_chapter_list.zig");
const prefetch = @import("comic_prefetch.zig");
const comic_library = @import("comic_library.zig");
const mangadex_source = @import("comic_sources/mangadex.zig");
const heancms_source = @import("comic_sources/heancms.zig");
const wp_manga_source = @import("comic_sources/wp_manga.zig");
const suwayomi_source = @import("comic_sources/suwayomi.zig");
const western_source = @import("comic_sources/western.zig");
const expanded_source = @import("comic_sources/expanded.zig");
const readallcomics_source = @import("comic_sources/readallcomics.zig");
const plugin_source = @import("comic_sources/plugins.zig");
const webcomic_source = @import("comic_sources/webcomics.zig");
// Public face of the comics feature: callers keep importing comics.zig while
// the implementation lives in the files these names come from.
pub const ocrPage = narration.ocrPage;
pub const ocrCurrentPage = narration.ocrCurrentPage;
pub const toggleNarration = narration.toggleNarration;
pub const Framework = wp_manga_source.Framework;
pub const countFrameworkListing = wp_manga_source.countFrameworkListing;
pub const browseSuwayomiSource = suwayomi_source.browseSuwayomiSource;
pub const readAllComicsUnavailable = readallcomics_source.readAllComicsUnavailable;
pub var browser_lookup: ?struct { target: comic_handoff.Target, generation: u32, attempted: bool = false } = null;
pub var read_hint_mutex: @import("../core/sync.zig").Mutex = .{};
pub var read_hint: struct { generation: u32 = 0, issue: ?f64 = null } = .{};

/// "Find elsewhere": the chapter number (+1; 0: none) the next series opened
/// goes to, carried from a search of every source for the series being read.
var wanted_pending = std.atomic.Value(u32).init(0);
/// A find asked for off the UI thread (the web reader): 0 none, 1 without a
/// chapter, n + 2 for chapter n. drainPendingLoad runs it.
var find_request = std.atomic.Value(u32).init(0);

/// The name of the series being read: the one its chapter list remembers,
/// else the reader header without its chapter part ("Series · Ch. 3").
pub fn openSeriesName(out: []u8) []const u8 {
    const cm = &state.app.comic;
    const route = chapters.splitRoute(cm.url_buf[0..@min(cm.url_len, cm.url_buf.len)]).series;
    const saved = chapter_list.seriesName(route, out);
    if (saved.len > 0) return saved;
    const title = cm.title[0..@min(cm.title_len, cm.title.len)];
    const cut = std.mem.indexOf(u8, title, " · ") orelse title.len;
    const n = @min(cut, out.len);
    @memcpy(out[0..n], title[0..n]);
    return out[0..n];
}

/// The number of the chapter open (or failed to open), when the series'
/// list has it.
pub fn openChapterNumber() ?u32 {
    var open: chapter_list.OpenChapter = .{};
    if (!chapter_list.openChapter(state.app.comic.url_buf[0..state.app.comic.url_len], &open)) return null;
    return open.number;
}

/// Search every installed source for the series being read: for a chapter
/// this source does not have, newer chapters, or after a load failed. Opening
/// the series from the results goes to `chapter` (×1000) when that source has
/// it. UI thread; requestFindElsewhere from others.
pub fn findElsewhere(chapter: ?u32) void {
    var name_buf: [256]u8 = undefined;
    const name = openSeriesName(&name_buf);
    if (name.len == 0) return;
    wanted_pending.store(if (chapter) |n| n +| 1 else 0, .release);
    searchAllSources(name);
    found_chapter = chapter;
}

/// Search every installed source for a series by name (a related title in
/// "About this series"). UI thread.
pub fn searchSeries(name: []const u8) void {
    if (name.len == 0) return;
    wanted_pending.store(0, .release);
    searchAllSources(name);
}

fn searchAllSources(name: []const u8) void {
    var query_buf: [256]u8 = undefined;
    // Without the tags one source adds ("[Official]", "(Colored)"): other
    // sources do not use them.
    const query = @import("comic_info_pure.zig").lookupName(name, &query_buf);
    found_chapter = null;
    closeComic();
    mihon.close();
    @memset(&state.app.comic.search_buf, 0);
    @memcpy(state.app.comic.search_buf[0..query.len], query);
    queueComicSearch(query, .all);
    search_rows_mutex.lock();
    sr_count = 0;
    search_rows_mutex.unlock();
    setFindNames(name, query);
    var target: comic_handoff.Target = .{};
    target.series.set(query);
    target.title.set(query);
    browser_lookup = .{ .target = target, .generation = search_gen.load(.acquire) };
    state.navigateToTabNow(.Comics);
}

/// The chapter a "find elsewhere" search is for, while its results show.
pub var found_chapter: ?u32 = null;

// ── Find elsewhere ranking ──
// Every installed source answers a series search, and the catalogs that
// match any word ("ni", "kage") answer first. The results show best name
// match first (comic_info_pure.findScore against the series' names: the name
// read, AniList's title and other titles), and results naming another series
// are hidden unless nothing matches. Rows stay where the sources wrote them
// (covers load by slot); `display_slots` is the order shown.
// Guarded by search_rows_mutex.
const FIND_NAMES = 8;
var find_names: [FIND_NAMES][160]u8 = undefined;
var find_name_lens: [FIND_NAMES]usize = @splat(0);
var find_name_count: usize = 0;
/// The search the names rank; 0 when no find search is showing.
var find_generation: u32 = 0;
var display_slots: [MAX_SEARCH_RESULTS]usize = undefined;
var display_len: usize = 0;
const DisplayKey = struct { generation: u32, count: usize, busy: bool, ranked: u32 };
var display_key: ?DisplayKey = null;

/// The names a find search ranks by: `name` (as the series was read),
/// `query`, and what About this series knows it as. UI thread.
fn setFindNames(name: []const u8, query: []const u8) void {
    const comic_info = @import("comic_info.zig");
    const info = alloc.create(comic_info.Info) catch null;
    defer if (info) |ptr| alloc.destroy(ptr);
    const found = if (info) |ptr| comic_info.snapshot(name, ptr) == .found else false;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    find_name_count = 0;
    addFindNameLocked(name);
    addFindNameLocked(query);
    if (found) {
        const ptr = info.?;
        addFindNameLocked(ptr.titleSlice());
        for (ptr.aliasesSlice()) |*alias| addFindNameLocked(alias.titleSlice());
    }
    find_generation = search_gen.load(.acquire);
    display_key = null;
}

fn addFindNameLocked(name: []const u8) void {
    const trimmed = std.mem.trim(u8, name, " ");
    if (trimmed.len == 0 or find_name_count >= FIND_NAMES) return;
    const n = @min(trimmed.len, find_names[0].len);
    for (0..find_name_count) |i| if (std.mem.eql(u8, find_names[i][0..find_name_lens[i]], trimmed[0..n])) return;
    @memcpy(find_names[find_name_count][0..n], trimmed[0..n]);
    find_name_lens[find_name_count] = n;
    find_name_count += 1;
}

/// Bring `display_slots` up to date with the rows. search_rows_mutex held.
fn refreshDisplayLocked() void {
    const count = @min(sr_count, MAX_SEARCH_RESULTS);
    const generation = search_gen.load(.acquire);
    const ranked = find_name_count > 0 and find_generation == generation;
    const key: DisplayKey = .{ .generation = generation, .count = count, .busy = searching(), .ranked = if (ranked) find_generation else 0 };
    if (display_key) |k| if (std.meta.eql(k, key)) return;
    display_key = key;
    if (!ranked) {
        for (0..count) |i| display_slots[i] = i;
        display_len = count;
        return;
    }
    var names: [FIND_NAMES][]const u8 = undefined;
    for (0..find_name_count) |i| names[i] = find_names[i][0..find_name_lens[i]];
    var scores: [MAX_SEARCH_RESULTS]u8 = undefined;
    for (0..count) |i| scores[i] = @import("comic_info_pure.zig").findScore(names[0..find_name_count], sr_titles[i][0..@min(sr_title_lens[i], sr_titles[i].len)]);
    display_len = 0;
    var score: u8 = 4;
    while (score > 0) : (score -= 1) {
        for (0..count) |i| if (scores[i] == score) {
            display_slots[display_len] = i;
            display_len += 1;
        };
    }
    // Nothing names the series: once every source has answered, show what
    // they found rather than an empty page.
    if (display_len == 0 and !key.busy) {
        for (0..count) |i| display_slots[i] = i;
        display_len = count;
    }
}

/// The row slot shown at grid position `pos`; MAX_SEARCH_RESULTS (no row)
/// past the end.
pub fn displaySlot(pos: usize) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    refreshDisplayLocked();
    return if (pos < display_len) display_slots[pos] else MAX_SEARCH_RESULTS;
}

pub fn requestFindElsewhere(chapter: ?u32) void {
    find_request.store(if (chapter) |n| n +| 2 else 1, .release);
    state.wakeUi();
}

/// Explicit browser intent searches installed sources, never the publisher URL.
pub fn openFromBrowser(target: comic_handoff.Target) void {
    found_chapter = null;
    wanted_pending.store(0, .release);
    closeComic();
    mihon.close();
    @memset(&state.app.comic.search_buf, 0);
    const query = target.series.text();
    @memcpy(state.app.comic.search_buf[0..query.len], query);
    @memset(&state.app.magnet_buf, 0);
    @memcpy(state.app.magnet_buf[0..query.len], query);
    queueComicSearch(query, .all);
    search_rows_mutex.lock();
    sr_count = 0;
    search_rows_mutex.unlock();
    browser_lookup = .{ .target = target, .generation = search_gen.load(.acquire) };
    state.navigateToTabNow(.Comics);
}
fn drainBrowserLookup() void {
    const lookup = if (browser_lookup) |*value| value else return;
    if (lookup.generation != search_gen.load(.acquire)) {
        browser_lookup = null;
        found_chapter = null;
        return;
    }
    if (lookup.attempted or search_pending.load(.acquire) or searching()) return;
    if (state.app.router.current != .browse or state.app.browse_source != .Comics) return;
    lookup.attempted = true;
    var selected: ?OwnedSearchRow = null;
    var score: u8 = 0;
    search_rows_mutex.lock();
    if (lookup.generation != search_gen.load(.acquire)) {
        search_rows_mutex.unlock();
        return;
    }
    for (0..@min(sr_count, MAX_SEARCH_RESULTS)) |i| {
        const row = copySearchRowLocked(i);
        const identity = western.pure.splitRoute(row.url[0..row.url_len]) orelse continue;
        if (identity.issue.len != 0) continue;
        const candidate = comic_handoff.automaticScore(&lookup.target, row.title[0..row.title_len]);
        if (candidate > score) {
            selected = row;
            score = candidate;
        }
    }
    search_rows_mutex.unlock();
    if (lookup.generation != search_gen.load(.acquire)) return;
    if (selected) |row| {
        state.app.comic.title_len = row.title_len;
        @memcpy(state.app.comic.title[0..row.title_len], row.title[0..row.title_len]);
        loadComicIssue(row.url[0..row.url_len], lookup.target.issue);
    }
}
test "Native browser protections comic intent opens Comics and replaces stale discovery" {
    const saved_route = state.app.router;
    const saved_source = state.app.browse_source;
    const saved_drawer = state.app.drawer_tab;
    const saved_query = state.app.magnet_buf;
    const saved_search = state.app.comic.search_buf;
    const saved_lookup = browser_lookup;
    const saved_generation = search_gen.load(.acquire);
    const saved_pending = search_pending.load(.acquire);
    const saved_source_filter = active_source.load(.acquire);
    const saved_count = sr_count;
    defer {
        state.navigateToTabNow(saved_drawer);
        state.app.router = saved_route;
        state.app.browse_source = saved_source;
        state.app.magnet_buf = saved_query;
        state.app.comic.search_buf = saved_search;
        browser_lookup = saved_lookup;
        sr_count = saved_count;
        search_gen.store(saved_generation, .release);
        search_pending.store(saved_pending, .release);
        active_source.store(saved_source_filter, .release);
    }
    var target: comic_handoff.Target = .{ .year = 2026, .issue = 1 };
    target.series.set("Queen in Black");
    target.title.set("Queen in Black (2026) #1");
    active_source.store(.mangadex, .release);
    sr_count = 1;
    openFromBrowser(target);
    try std.testing.expectEqual(@import("../core/router.zig").Route.browse, state.app.router.current);
    try std.testing.expectEqual(state.DrawerTab.Comics, state.app.browse_source);
    try std.testing.expectEqualStrings("Queen in Black", std.mem.sliceTo(&state.app.comic.search_buf, 0));
    try std.testing.expectEqual(Source.all, active_source.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), sr_count);
    try std.testing.expect(search_pending.load(.acquire));
    try std.testing.expectEqual(@as(?f64, 1), browser_lookup.?.target.issue);
}
// MangaThemesia (WPMangaThemesia) engine — pure, base-URL-driven HTML extraction
// for the ~143 sites on that WordPress theme. comics.zig routes all its parsing
// through this so the shipped logic IS the tested logic (see manga_themesia_pure).
const mt = @import("manga_themesia_pure.zig");
// Madara manga engine (~332 WordPress "Madara" sites): all HTML/URL parsing is
// routed through this tested pure module so the shipped logic IS the tested logic.
const madara = @import("manga_madara_pure.zig");
// OPDS-PSE page-URL substitution (tested) — used by loadPseBook so the shipped
// page-URL build is the same code covered by opds_pure's unit tests.
const opds_pure = @import("opds_pure.zig");
// HeanCms/Iken JSON-API source engine (tested) — URL building + series/chapter/
// page parsing routes through this so the shipped parse IS the tested parse.
const heancms = @import("manga_heancms_pure.zig");
// Suwayomi-Server (Tachidesk) source engine (tested) — Opal talks to a user-run
// Suwayomi over its REST API, so it reaches EVERY installed Mihon/Aniyomi
// extension without reimplementing each engine. URL/JSON logic is all in
// manga_suwayomi_pure so the shipped requests are the tested requests.
const suwayomi = @import("manga_suwayomi_pure.zig");
const mihon = @import("mihon.zig"); // extension discovery/install panel
// Anti-block fetch layer — a fast plain GET, transparently re-fetched through
// the anti-detect browser when the response is a Cloudflare/DDoS-Guard/captcha
// interstitial. The HTML-scraper framework fetches (Madara / MangaThemesia base
// sites + the generic readallcomics scraper) route through it; MangaDex/HeanCms
// JSON stay on the per-host-UA `fetchUrl`. See fetchMaybeUnblocked below.
const scrape = @import("scrape_fetch.zig");
const db = @import("../core/db.zig");
const io_global = @import("../core/io_global.zig");

/// Percent-encode a search query (space → `+`). Delegates to the unit-tested
/// pure helper so the shipped encoder IS the tested one.
pub fn percentEncode(input: []const u8, out: []u8) usize {
    return pure.percentEncodeQuery(input, out);
}

// ══════════════════════════════════════════════════════════
// Comics Reader — readallcomics.com scraper + native viewer
// Uses curl subprocess to bypass Cloudflare
// ══════════════════════════════════════════════════════════

/// Request a comic load from a NON-UI thread (the remote API server). loadComic()
/// frees page textures via dvui.textureDestroyLater, which is UI-thread-only, so
/// the remote thread must not call it directly. Stash the URL and let the UI drain.
var comic_command_mutex: @import("../core/sync.zig").Mutex = .{};

pub fn requestLoad(url: []const u8) void {
    if (url.len == 0 or url.len >= state.app.comic.pending_load_url.len) return;
    {
        comic_command_mutex.lock();
        defer comic_command_mutex.unlock();
        @memcpy(state.app.comic.pending_load_url[0..url.len], url);
        state.app.comic.pending_load_len = url.len;
        queued_card = null;
        state.app.comic.pending_close.store(false, .release);
        state.app.comic.pending_load.store(true, .release);
    }
    // The UI loop runs the load; an idle desktop window would otherwise wait
    // for its next unrelated frame.
    state.wakeUi();
}

/// A card picked while another comic was still loading. The pick is queued
/// (last one wins) with the card's own title, because the loader it replaces
/// may still write its title into the shared buffer before it stops.
const QueuedCard = struct {
    title: [256]u8 = undefined,
    title_len: usize = 0,
    /// From the web reader: no cover was staged with the pick.
    remote: bool = false,
    /// The web card's cover, for the Reading shelf (empty: none sent).
    cover: [512]u8 = undefined,
    cover_len: usize = 0,
};
var queued_card: ?QueuedCard = null; // guarded by comic_command_mutex

/// A card picked in the web reader: its title names the series (the reader
/// header, Continue, "About this series", "Find on other sources"), and its
/// cover goes on the Reading shelf, as a desktop card click stages them.
pub fn requestLoadTitled(url: []const u8, title: []const u8, cover: []const u8) void {
    requestLoad(url);
    if (title.len == 0) return;
    comic_command_mutex.lock();
    defer comic_command_mutex.unlock();
    var card: QueuedCard = .{ .remote = true };
    card.title_len = @min(title.len, card.title.len);
    @memcpy(card.title[0..card.title_len], title[0..card.title_len]);
    if (cover.len < card.cover.len and reader_pure.isSafeLink(cover)) {
        @memcpy(card.cover[0..cover.len], cover);
        card.cover_len = cover.len;
    }
    queued_card = card;
}

fn queueCardLoad(url: []const u8) void {
    requestLoad(url);
    comic_command_mutex.lock();
    defer comic_command_mutex.unlock();
    var card: QueuedCard = .{};
    card.title_len = @min(state.app.comic.title_len, card.title.len);
    @memcpy(card.title[0..card.title_len], state.app.comic.title[0..card.title_len]);
    queued_card = card;
}

/// Abandon the load in flight. Its metadata requests are aborted, and the
/// reader closes as soon as the loader has stopped; until then the Comics grid
/// is shown again (`readerOpen` is false). UI-THREAD ONLY.
pub fn cancelLoad() void {
    if (!state.app.comic.is_loading.load(.acquire)) return;
    _ = load_epoch.fetchAdd(1, .acq_rel);
    load_dismissed.store(true, .release);
    requestClose();
}

/// Escape / mobile Back while the Comics tab shows a reader: close the chapter
/// list, else abandon a load, else close the comic. False = nothing to leave.
pub fn dismissReader() bool {
    if (mihon.isOpen() or !readerOpen()) return false;
    if (md_chapter_picker) {
        md_chapter_picker = false;
    } else if (state.app.comic.is_loading.load(.acquire)) {
        cancelLoad();
    } else closeComic();
    return true;
}

/// Reading position reported by a remote reader (the web UI), applied by the
/// owner loop. maxInt = nothing pending.
var pending_page = std.atomic.Value(usize).init(std.math.maxInt(usize));

/// Record the page a remote reader is on. `route` is the comic that reader has
/// open; a report for another comic (a chapter switch raced it) is refused.
pub fn requestPage(page: usize, route: []const u8) bool {
    {
        comic_command_mutex.lock();
        defer comic_command_mutex.unlock();
        const cm = &state.app.comic;
        if (cm.is_loading.load(.acquire) or cm.pending_load.load(.acquire) or cm.pending_close.load(.acquire)) return false;
        if (!std.mem.eql(u8, route, cm.url_buf[0..@min(cm.url_len, cm.url_buf.len)])) return false;
        if (page >= cm.page_count) return false;
        pending_page.store(page, .release);
    }
    state.wakeUi();
    return true;
}

/// The page a reader should open on: the resume target while it is still
/// waiting to be applied, otherwise the page being read.
pub fn readingPage() usize {
    const cm = &state.app.comic;
    if (cm.pending_resume_page > 0 and cm.page_count > 0) return @min(cm.pending_resume_page, cm.page_count - 1);
    return cm.current_page;
}

/// Last reader command wins, including a close before the owner loop drains.
pub fn requestClose() void {
    {
        comic_command_mutex.lock();
        defer comic_command_mutex.unlock();
        queued_card = null;
        state.app.comic.pending_load.store(false, .release);
        state.app.comic.pending_close.store(true, .release);
    }
    state.wakeUi();
}

/// Drain commands by value; connection threads can queue the next command
/// without overwriting the URL while the UI thread is opening a comic.
pub fn drainPendingLoad() void {
    const find = find_request.swap(0, .acq_rel);
    if (find != 0) findElsewhere(if (find == 1) null else find - 2);
    drainPendingSearch();
    drainBrowserLookup();
    var url: @TypeOf(state.app.comic.pending_load_url) = undefined;
    comic_command_mutex.lock();
    // Retain the last command while metadata is loading. Consuming it here
    // would call loadComic while busy, silently dropping chapter selections.
    if (state.app.comic.is_loading.load(.acquire)) {
        comic_command_mutex.unlock();
        return;
    }
    const close = state.app.comic.pending_close.swap(false, .acq_rel);
    const load = state.app.comic.pending_load.swap(false, .acq_rel);
    const n = @min(state.app.comic.pending_load_len, url.len);
    if (load) @memcpy(url[0..n], state.app.comic.pending_load_url[0..n]);
    const card = queued_card;
    queued_card = null;
    comic_command_mutex.unlock();
    if (close) closeComic();
    if (load and n > 0 and n < url.len) {
        if (card) |picked| {
            // A queued card pick: its title, and the cover staged at the click.
            if (picked.cover_len > 0)
                stageReaderCover(picked.cover[0..picked.cover_len])
            else if (picked.remote and !sameSeriesAsOpen(url[0..n]))
                reader_cover_len = 0;
            @memcpy(state.app.comic.title[0..picked.title_len], picked.title[0..picked.title_len]);
            state.app.comic.title_len = picked.title_len;
            loadComicIssue(url[0..n], null);
        } else loadComic(url[0..n]);
    }
    tickReadingPosition();
}

/// Restore the saved page once pages exist, apply a page reported by a remote
/// reader, and keep the position persisted. Runs on the owner loop rather than
/// the native render path, so the web reader and a headless host keep their
/// place too, not only a visible desktop Comics tab.
pub fn tickReadingPosition() void {
    const cm = &state.app.comic;
    if (cm.is_loading.load(.acquire) or cm.page_count == 0) return;
    const resuming = cm.pending_resume_page > 0;
    applyPendingResume();
    const reported = pending_page.swap(std.math.maxInt(usize), .acq_rel);
    if (!resuming and reported < cm.page_count and reported != cm.current_page) {
        cm.current_page = reported;
        cm.scroll_to_page = true;
    }
    tickResume(false);
}

// Page textures freed from a NON-UI thread (the plugin manga-reload worker) must
// not call dvui.textureDestroyLater directly. The worker queues them here and
// renderContent drains on the UI thread (mirrors youtube/anime).
var pending_page_tex: [256]dvui.Texture = undefined;
var pending_page_tex_count: usize = 0;
var pending_page_tex_mutex: @import("../core/sync.zig").Mutex = .{};

pub fn queuePageTexFree(tex: dvui.Texture) void {
    pending_page_tex_mutex.lock();
    defer pending_page_tex_mutex.unlock();
    if (pending_page_tex_count < pending_page_tex.len) {
        pending_page_tex[pending_page_tex_count] = tex;
        pending_page_tex_count += 1;
    }
}

/// Destroy queued page textures. UI-THREAD ONLY — call once per frame.
pub fn drainPageTexFrees() void {
    pending_page_tex_mutex.lock();
    defer pending_page_tex_mutex.unlock();
    for (pending_page_tex[0..pending_page_tex_count]) |t| dvui.textureDestroyLater(t);
    pending_page_tex_count = 0;
}

// ══════════════════════════════════════════════════════════
// Reading resume (last-read page, persisted per issue)
// ══════════════════════════════════════════════════════════
//
// Same shape as the novels vertical: `library_status` under `comic_resume` is
// the authoritative store, and `library_items` gets a denormalized row so home's
// "Continue" rail can reopen the issue. All of it runs on the UI thread (the
// reader render path), so no locking is needed.

const RESUME_KIND = "comic_resume";
/// A page turn must not hit sqlite — flipping through an issue would otherwise
/// be one write per page. The tick coalesces: it writes at most this often, and
/// closeComic forces a final flush so the last page always lands.
const RESUME_DEBOUNCE_MS: i64 = 1500;

/// Page index last written to sqlite. maxInt = "nothing written for this issue
/// yet", which loadComic/loadPseBook reset so a new issue can't inherit the
/// previous one's page and skip its first save.
var resume_saved_page: usize = std.math.maxInt(usize);
var resume_last_write_ms: i64 = 0;

/// OPDS-PSE resume key (server identity + book id), set by loadPseBook. A PSE
/// book has no scraper URL, and its display title is not an identity.
var pse_resume_key: [600]u8 = undefined;
var pse_resume_key_len: usize = 0;

/// The current issue's stable identity (reader_pure): server identity + path
/// for a URL, the pseudo route for MangaDex & co, server + book id for
/// OPDS-PSE. Never the display title.
fn resumeKeyNow(out: []u8) []const u8 {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (url.len > 0) return reader_pure.urlResumeKey(url, out);
    const n = @min(pse_resume_key_len, out.len);
    @memcpy(out[0..n], pse_resume_key[0..n]);
    return out[0..n];
}

/// Look up the persisted last-read page for `key` and arm it as the jump target
/// for the load that's starting. Applied by applyPendingResume once pages stage.
/// `legacy` is the pre-v2 key (raw URL, or the title for OPDS-PSE): consulted
/// once when the new key has no row, so existing positions survive the change.
fn armPendingResume(key: []const u8, legacy: []const u8) void {
    var val_buf: [24]u8 = undefined;
    var page: usize = 0;
    if (key.len > 0) page = pure.parseResumePage(db.libraryGetStatus(RESUME_KIND, key, &val_buf));
    legacy_resume_key_len = 0;
    if (page == 0 and legacy.len > 0 and !std.mem.eql(u8, key, legacy)) {
        page = pure.parseResumePage(db.libraryGetStatus(RESUME_KIND, legacy, &val_buf));
        // Remember it so the first save under the new key retires the old
        // Continue row instead of leaving a duplicate.
        if (page > 0 and legacy.len <= legacy_resume_key.len) {
            @memcpy(legacy_resume_key[0..legacy.len], legacy);
            legacy_resume_key_len = legacy.len;
        }
    }
    state.app.comic.pending_resume_page = page;
}
var legacy_resume_key: [512]u8 = undefined;
var legacy_resume_key_len: usize = 0;

pub fn armResumeForCurrent() void {
    var key_buf: [600]u8 = undefined;
    var legacy_buf: [512]u8 = undefined;
    const key = resumeKeyNow(&key_buf);
    const legacy = pure.resumeKey(state.app.comic.url_buf[0..state.app.comic.url_len], state.app.comic.title[0..state.app.comic.title_len], &legacy_buf);
    armPendingResume(key, legacy);
}

/// Persist the last-read page and mirror it into the unified read-model.
fn saveResume(page: usize) void {
    var key_buf: [600]u8 = undefined;
    const key = resumeKeyNow(&key_buf);
    if (key.len == 0) return;
    var val_buf: [24]u8 = undefined;
    db.librarySetStatus(RESUME_KIND, key, pure.formatResumePage(&val_buf, page));
    if (legacy_resume_key_len > 0) {
        @import("library_store.zig").removeItem("comics", legacy_resume_key[0..legacy_resume_key_len]);
        legacy_resume_key_len = 0;
    }

    const total = state.app.comic.page_count;
    // A chapter of a listed series: save the chapter read (comic_library), so
    // the chapter list marks it and knows where to continue. Home's Continue
    // rail then keeps one row per series, following the chapter being read.
    // Opening a chapter is not reading it: the first page saved is page 2
    // (or the end of a one-page chapter).
    var open_chapter: chapter_list.OpenChapter = .{};
    const in_series = chapter_list.openChapter(state.app.comic.url_buf[0..state.app.comic.url_len], &open_chapter);
    if (in_series and (page > 0 or comic_library.isFinished(page, total))) {
        var name_buf: [256]u8 = undefined;
        comic_library.noteRead(.{
            .series = open_chapter.seriesSlice(),
            .chapter = open_chapter.keySlice(),
            .chapter_title = open_chapter.titleSlice(),
            .series_title = chapter_list.seriesName(open_chapter.seriesSlice(), &name_buf),
            .cover = reader_cover[0..reader_cover_len],
            .page = page,
            .pages = total,
            .route = state.app.comic.url_buf[0..state.app.comic.url_len],
            .number = open_chapter.number,
        });
        chapter_list.markOpen(page, total);
    }

    // Mirror into library_items so home's Continue rail spans comics too.
    // library_status above stays authoritative; this is the denormalized cache.
    // Progress is measured in PAGES (page+1 → secs, page_count → duration) so
    // percentOf yields the read-through fraction. shouldRecordProgress keeps
    // page 1 out of the rail — it is where every issue opens, so there is
    // nothing to resume to, and it would sit at the CONTINUE_MIN_PCT floor.
    if (!pure.shouldRecordProgress(page, total)) return;
    const title = state.app.comic.title[0..state.app.comic.title_len];
    var link_buf: [800]u8 = undefined;
    const link = pure.formatDeepLink(&link_buf, state.app.comic.url_buf[0..state.app.comic.url_len], title);
    if (link.len == 0) return; // unreopenable (OPDS-PSE) → no dead row
    var label_buf: [48]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "Page {d}", .{page + 1}) catch "";
    // One row per series: the item is the series route, the link the chapter.
    const item_key = if (in_series) open_chapter.seriesSlice() else key;
    if (in_series and !std.mem.eql(u8, item_key, key)) @import("library_store.zig").removeItem("comics", key);
    @import("library_store.zig").upsertProgress(
        "comics",
        item_key,
        if (title.len > 0) title else key,
        // The cover of the card this read started from. Empty (a reopen from
        // Home, a pasted link) keeps whatever cover the row already has.
        reader_cover[0..reader_cover_len],
        @floatFromInt(page + 1),
        @floatFromInt(total),
        label,
        link,
    );
}

/// Debounced resume write. UI-THREAD ONLY — called every frame the reader is
/// visible, which is exactly when the page can change (buttons, keys, and scroll
/// mode all just move `current_page`, so polling it here catches every path).
/// `force` bypasses the debounce for the final flush on close.
pub fn tickResume(force: bool) void {
    const cm = &state.app.comic;
    if (cm.page_count == 0) return;
    // The saved page has not been restored yet, so page 0 here is where the
    // issue opened, not where the reader is: writing it would lose their place.
    if (cm.pending_resume_page > 0) return;
    const page = cm.current_page;
    if (page >= cm.page_count) return;
    if (page == resume_saved_page) return;
    const now = io_global.milliTimestamp();
    // Not yet due: leave resume_saved_page stale so a later frame retries
    // (resumeWritePending arms that frame on an idle desktop). The last page
    // is written at once: it is what marks the chapter read.
    const finishing = comic_library.isFinished(page, cm.page_count);
    if (!force and !finishing and now - resume_last_write_ms < RESUME_DEBOUNCE_MS) return;
    resume_saved_page = page;
    resume_last_write_ms = now;
    saveResume(page);
}

/// A page reached but not yet saved (debounced). The desktop loop sleeps
/// when idle, so it arms a timer while this holds, or the last page turned
/// would never reach disk. UI-THREAD ONLY.
pub fn resumeWritePending() bool {
    const cm = &state.app.comic;
    if (cm.page_count == 0 or cm.pending_resume_page > 0 or cm.is_loading.load(.acquire)) return false;
    return cm.current_page < cm.page_count and cm.current_page != resume_saved_page;
}

/// Jump the reader to the persisted page once the issue's pages have staged.
/// UI-THREAD ONLY. Consumes the request so it fires exactly once per load.
fn applyPendingResume() void {
    const cm = &state.app.comic;
    if (cm.pending_resume_page == 0 or cm.page_count == 0) return;
    const target = @min(cm.pending_resume_page, cm.page_count - 1);
    cm.pending_resume_page = 0;
    cm.current_page = target;
    cm.scroll_to_page = true;
    // Treat the restored page as already persisted — landing on it is not a read.
    resume_saved_page = target;
}

/// Reopen a comic from a home library deep link (`comic|<url>|<title>`). Ignores
/// links that aren't ours. loadComic arms the persisted page, so this reopens
/// the issue AND lands on the page the reader was left on.
pub fn openDeepLink(link: []const u8) void {
    const parsed = pure.parseDeepLink(link) orelse return;
    loadComic(parsed.url);
    state.app.browse_source = .Comics;
    state.app.router.navigate(.browse);
}

/// Cover of the series being read, for the Continue rail. Staged by the card
/// click and kept while the reader moves between chapters of that series.
/// Owner-thread state. LibraryItem.poster holds 256 bytes; longer URLs are
/// left out rather than truncated into a dead link.
var reader_cover: [256]u8 = undefined;
var reader_cover_len: usize = 0;

pub fn stageReaderCover(cover: []const u8) void {
    reader_cover_len = if (cover.len < reader_cover.len and reader_pure.isSafeLink(cover)) cover.len else 0;
    @memcpy(reader_cover[0..reader_cover_len], cover[0..reader_cover_len]);
}

/// Is `url` another chapter of the comic that is open? True for the open
/// comic's own next / previous links and for routes that name the same work.
fn sameSeriesAsOpen(url: []const u8) bool {
    const cm = &state.app.comic;
    const open = cm.url_buf[0..cm.url_len];
    if (open.len == 0) return false;
    if (std.mem.eql(u8, url, open)) return true;
    if (cm.next_url_len > 0 and std.mem.eql(u8, url, cm.next_url[0..cm.next_url_len])) return true;
    if (cm.prev_url_len > 0 and std.mem.eql(u8, url, cm.prev_url[0..cm.prev_url_len])) return true;
    if (pure.mangaIdFromRoute(chapters.splitRoute(url).series)) |id| {
        if (pure.mangaIdFromRoute(chapters.splitRoute(open).series)) |open_id| return std.mem.eql(u8, id, open_id);
    }
    if (western.pure.splitRoute(url)) |a| {
        if (western.pure.splitRoute(open)) |b| return a.provider == b.provider and std.mem.eql(u8, a.work, b.work);
    }
    if (heancms.slugFromRoute(chapters.splitRoute(url).series)) |slug| {
        if (heancms.slugFromRoute(chapters.splitRoute(open).series)) |open_slug| return std.mem.eql(u8, slug, open_slug);
    }
    // `<series>#ch=<chapter>` routes (Madara, MangaThemesia, Suwayomi).
    const a = chapters.splitRoute(url);
    const b = chapters.splitRoute(open);
    if (a.chapter != null or b.chapter != null) return std.mem.eql(u8, a.series, b.series);
    return false;
}

/// What a series card opens: the chapter read last when the series has been
/// read before (at its saved page; a finished chapter opens on its end card,
/// which offers the next one), else the card's own route (chapter 1).
pub fn cardRoute(url: []const u8, out: []u8) []const u8 {
    if (chapters.splitRoute(url).chapter != null) return url;
    const last = comic_library.lastRoute(url, out) orelse return url;
    // Only a chapter of this same series; anything else opens the card.
    return if (std.mem.eql(u8, chapters.splitRoute(last).series, url)) last else url;
}

/// Kick off a background thread to fetch and parse a comic issue page.
pub fn loadComic(url: []const u8) void {
    if (!sameSeriesAsOpen(url)) {
        reader_cover_len = 0;
        // Another series: its loader names it. Callers that know the name
        // (a card, the shelf) stage it and call loadComicIssue instead.
        state.app.comic.title_len = 0;
    }
    loadComicIssue(url, null);
}
pub fn loadComicIssue(url: []const u8, issue: ?f64) void {
    if (url.len == 0 or url.len >= 512) return;
    load_dismissed.store(false, .release);
    if (state.app.comic.is_loading.load(.acquire)) {
        // A comic is still loading: abort its requests and open this one as
        // soon as that loader has stopped, instead of ignoring the pick.
        _ = load_epoch.fetchAdd(1, .acq_rel);
        queueCardLoad(url);
        return;
    }

    // Only the first load after a "find elsewhere" search opens its chapter.
    chapter_list.armWanted(wanted_pending.swap(0, .acq_rel));

    // Leaving a chapter for another must not drop the last page turn: the
    // debounce may still be holding it, and the resume key is about to change.
    tickResume(true);
    pending_page.store(std.math.maxInt(usize), .release);
    freeComicPages();

    // Stop any active narration
    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;

    // Store URL
    const buf_ptr: [*]const u8 = @ptrCast(&state.app.comic.url_buf[0]);
    if (url.ptr != buf_ptr) {
        @memcpy(state.app.comic.url_buf[0..url.len], url);
    }
    state.app.comic.url_len = url.len;
    // Scraper / MangaDex sources are unauthenticated — drop any Basic-auth left
    // over from a previous OPDS-PSE book so we never leak it to another host.
    state.app.comic.auth_header_len = 0;
    // Likewise drop any per-chapter Referer left over from a previous
    // MangaThemesia read; loadThemesiaPages re-sets it for its own pages.
    // Drop any per-chapter Referer from a previous load (a Madara load sets its
    // own before staging pages); prevents leaking one site's Referer to another.
    state.app.comic.referer_len = 0;
    state.app.comic.prev_url_len = 0;
    state.app.comic.next_url_len = 0;
    state.app.comic.is_loading.store(true, .release);
    state.app.comic.page_count = 0;
    state.app.comic.dl_progress.store(0, .release);
    state.app.comic.current_page = 0;

    // Restore the last-read page for THIS issue (keyed by the URL just stored,
    // so it works for a fresh open and for a home deep link alike). Reset the
    // debounce bookkeeping first — the previous issue's page must not carry.
    resume_saved_page = std.math.maxInt(usize);
    pse_resume_key_len = 0;
    armResumeForCurrent();

    // freeComicPages() just bumped dl_gen; capture the fresh generation and hand
    // it to the fetch/download pipeline so every worker it spawns is tagged with
    // THIS load. Workers from a superseded comic carry a stale gen and bail
    // before writing page_pixels (UAF guard).
    const my_gen = state.app.comic.dl_gen.load(.acquire);
    read_hint_mutex.lock();
    read_hint = .{ .generation = my_gen, .issue = issue };
    read_hint_mutex.unlock();

    // Comics read inside the Browse › Comics tab now (the player route is for
    // playback only) — no player pane is claimed here.
    workers.spawn(fetchComicThread, .{ my_gen, load_epoch.load(.acquire) }) catch {
        finishComicLoad(my_gen, .unavailable);
    };
}

/// Bumped to abort the metadata requests of the load in flight (cancelLoad, or
/// a newer pick). Separate from `dl_gen`: that one fences the page buffers and
/// only moves once the loader has stopped, because several loaders stage their
/// pages without checking a generation.
var load_epoch = std.atomic.Value(u32).init(0);
/// The load in flight was abandoned; the reader is hidden until it stops.
var load_dismissed = std.atomic.Value(bool).init(false);

/// Drive the reader from a pre-enumerated OPDS-PSE (Page Streaming Extension)
/// page stream: Komga/Kavita serve each page as a separate authenticated image
/// at `template` with `{pageNumber}` substituted (0-indexed). We stage every
/// page URL up front (no per-page enumeration request needed) and attach `auth`
/// (a full "Authorization: Basic …" header line) so the shared download pipeline
/// fetches each page under HTTP Basic auth. UI-THREAD ONLY (frees textures).
///
/// `template` / `count` / `auth` come straight from the tested opds_pure parse;
/// page URLs are built via the tested opds_pure.pageUrl so the shipped substitution
/// IS the tested one. Robustness: count 0 or a template with no `{pageNumber}`
/// placeholder → no-op with a warning toast (never spins/crashes).
pub fn loadPseBook(title: []const u8, template: []const u8, count: u32, auth: []const u8) void {
    if (state.app.comic.is_loading.load(.acquire)) return;
    if (count == 0 or template.len == 0 or template.len >= 512) {
        logs.pushLog("error", "opds", "PSE book has no readable pages", true);
        state.showToastTyped("This book has no readable pages", .warning);
        return;
    }

    freeComicPages();

    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;
    state.app.comic.url_len = 0; // not a scraper URL — reader header uses the title
    state.app.comic.next_url_len = 0;
    state.app.comic.prev_url_len = 0;
    state.app.comic.referer_len = 0;
    state.app.comic.is_loading.store(true, .release);
    state.app.comic.page_count = 0;
    state.app.comic.dl_progress.store(0, .release);
    state.app.comic.current_page = 0;

    const my_gen = state.app.comic.dl_gen.load(.acquire);

    // Basic-auth header applied to every page fetch (empty for an anonymous server).
    const al = @min(auth.len, state.app.comic.auth_header.len);
    @memcpy(state.app.comic.auth_header[0..al], auth[0..al]);
    state.app.comic.auth_header_len = al;

    const tl = @min(title.len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..tl], title[0..tl]);
    state.app.comic.title_len = tl;

    // A PSE book has no scraper URL: key it on server identity + book id from
    // the page template (reader_pure), with the old title key as a fallback.
    resume_saved_page = std.math.maxInt(usize);
    const pk = reader_pure.pseResumeKey(template, &pse_resume_key);
    pse_resume_key_len = pk.len;
    armResumeForCurrent();

    // Stage page URLs 0-indexed, bounded by the page_urls array (128).
    const max_pages = state.app.comic.page_urls.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < count and n < max_pages) : (i += 1) {
        var pb: [512]u8 = undefined;
        const pu = opds_pure.pageUrl(template, i, &pb) orelse continue;
        if (pu.len == 0 or pu.len >= state.app.comic.page_urls[n].len) continue;
        @memcpy(state.app.comic.page_urls[n][0..pu.len], pu);
        state.app.comic.page_url_lens[n] = pu.len;
        n += 1;
    }
    if (n == 0) {
        state.app.comic.is_loading.store(false, .release);
        logs.pushLog("error", "opds", "PSE page-URL build produced no pages", true);
        state.showToastTyped("Could not build page URLs for this book", .warning);
        return;
    }
    state.app.comic.page_count = n;
    state.app.comic.is_loading.store(false, .release);
    logs.pushLog("info", "opds", "OPDS-PSE page stream staged", false);

    // downloadPages() joins its worker batches, so run it OFF the UI thread.
    workers.spawn(psePageDownloadThread, .{my_gen}) catch {};
}

/// Worker wrapper: drive the shared page-download pipeline for an OPDS-PSE load,
/// then surface a clear error if every page failed (bad auth / non-image / 404)
/// so the reader doesn't sit blank with no explanation.
fn psePageDownloadThread(gen: u32) void {
    workers.enter();
    defer workers.leave();
    downloadPages(gen);
    // Superseded by a newer load → say nothing (that load owns the UI now).
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;
    if (state.app.comic.dl_progress.load(.acquire) == 0) {
        logs.pushLog("error", "opds", "PSE stream: no pages downloaded (auth failed / not images?)", true);
        state.showToastTyped("Could not load pages — check the server login", .warning);
        state.wakeUi();
    }
}

/// Guards `state.app.comic.page_pixels[]` against readers that are neither the
/// UI thread nor a download worker — today just `copyPage` (the HTTP page route).
var pages_mutex: @import("../core/sync.zig").Mutex = .{};

/// Actual page readiness, independent of completion order of download workers.
pub fn pageReady(i: usize) bool {
    pages_mutex.lock();
    defer pages_mutex.unlock();
    return i < state.app.comic.page_count and i < state.app.comic.page_pixels.len and state.app.comic.page_pixels[i] != null;
}

/// Copy page `i`'s encoded bytes for an off-UI-thread consumer. Caller frees with
/// `a`. Null = out of range or not downloaded yet (the caller answers 404 and the
/// client retries as `dl_progress` climbs).
pub fn copyPage(i: usize, a: std.mem.Allocator) ?[]u8 {
    if (i >= state.MAX_COMIC_PAGES) return null;
    pages_mutex.lock();
    defer pages_mutex.unlock();
    const px = state.app.comic.page_pixels[i] orelse return null;
    return a.dupe(u8, px) catch null;
}

/// Free all downloaded page textures/pixels and the OCR cache.
pub fn freeComicPages() void {
    // UAF guard #1 — page-download workers (downloadSinglePage): switching comics
    // mid-download would otherwise free page_pixels while ≤8 detached download
    // threads are still writing into it. Bump dl_gen to CANCEL every in-flight
    // download worker (they compare dl_gen right before writing page_pixels[i],
    // and re-check it inside the read loop, so a cancelled worker bails fast),
    // then wait for the active-writer count (dl_in_flight) to drain to 0. A
    // worker holds dl_in_flight from entry until after its write, so once the
    // count is 0 no worker can touch a buffer we're about to free. Workers never
    // call back into the UI thread, so this can't self-deadlock; the wait is
    // bounded by curl's --max-time (fast in the common case — an actively
    // downloading worker sees the cancel on its next read chunk).
    {
        pages_mutex.lock();
        defer pages_mutex.unlock();
        _ = state.app.comic.dl_gen.fetchAdd(1, .acq_rel);
    }
    resetPageDecodes();
    while (state.app.comic.dl_in_flight.load(.acquire) > 0) {
        @import("../core/io_global.zig").sleep(1 * std.time.ns_per_ms);
    }

    // UAF guard #2: the narration + OCR workers read state.app.comic.page_pixels
    // (and re-decode via stbi). Freeing those buffers here while a worker is
    // mid-read is a use-after-free. Signal stop and JOIN both before freeing.
    // Both callers (closeComic / loadComic) run on the UI thread, and neither
    // worker calls freeComicPages, so this can't self-deadlock. (narrationThread
    // polls `narrating` and exits promptly; ocrPage is a bounded one-shot.)
    state.app.comic.narrating = false;
    if (state.app.comic.narrate_thread) |t| {
        t.join();
        state.app.comic.narrate_thread = null;
    }
    if (state.app.comic.ocr_thread) |t| {
        t.join();
        state.app.comic.ocr_thread = null;
    }

    // UAF guard #3: remote.zig's `/api/comics/page` route copies page_pixels on a
    // connection thread, which the dl_gen/dl_in_flight cancel protocol above does
    // NOT cover (that one only fences the download workers). A plain mutex is
    // enough: readers hold it only for the memcpy, and neither side nests locks.
    pages_mutex.lock();
    defer pages_mutex.unlock();

    for (0..state.MAX_COMIC_PAGES) |i| {
        if (state.app.comic.page_textures[i]) |tex| {
            // Skip the deferred GPU destroy when no dvui window is live (appDeinit
            // runs after the frame loop ends) — it would panic; the backend
            // reclaims the textures on teardown. See freeCoverSlot.
            if (dvui.current_window != null) dvui.textureDestroyLater(tex);
        }
        state.app.comic.page_textures[i] = null;
        state.app.comic.page_widths[i] = 0;
        state.app.comic.page_heights[i] = 0;
        if (state.app.comic.page_pixels[i]) |px| {
            alloc.free(px);
            state.app.comic.page_pixels[i] = null;
        }
        state.app.comic.ocr_lens[i] = 0;
        state.app.comic.ocr_done[i] = false;
    }
}

/// Release all search-result cover textures + pixel buffers. RENDER-THREAD ONLY
/// (e.g. app shutdown). The per-slot free helper lives further down with the
/// search-result state; declared here as a thin forwarder for call sites near
/// the comic lifecycle.
pub fn freeSearchCovers() void {
    for (0..MAX_SEARCH_RESULTS) |i| {
        freeCoverSlot(i);
        cover_render_hash[i] = 0;
        cover_pixel_hash[i] = 0;
    }
}

/// Close the current comic and return to the browse/search view.
pub fn closeComic() void {
    // Final flush BEFORE the state is torn down — the resume key is derived from
    // url_buf/title, and the page from current_page, all cleared just below.
    tickResume(true);
    load_dismissed.store(false, .release);
    pending_page.store(std.math.maxInt(usize), .release);
    state.app.comic.pending_resume_page = 0;
    state.app.comic.narrating = false;
    state.app.comic.show_ocr_overlay = false;
    freeComicPages();
    state.app.comic.page_count = 0;
    state.app.comic.current_page = 0;
    state.app.comic.title_len = 0;
    state.app.comic.dl_progress.store(0, .release);
}

/// Open a local CBZ archive in the reader (`cbz:<abs path>` route, so resume
/// and the Continue rail reopen it). UI-THREAD ONLY, like loadComic.
pub fn loadCbzFile(path: []const u8) void {
    var route_buf: [512]u8 = undefined;
    const route = std.fmt.bufPrint(&route_buf, "cbz:{s}", .{path}) catch return;
    if (reader_pure.localArchivePath(route) == null) return;
    loadComic(route);
}

/// Stage a local CBZ's pages straight into page_pixels (no download pass).
/// The archive is untrusted: cbz_pure bounds every offset and size, entry
/// names go through reader_pure.sanitizeEntryPath (no `..`, no absolute
/// paths), pages follow natural order, and a corrupt entry becomes a
/// placeholder page instead of an error. Worker thread (fetchComicThread).
fn loadCbzPages(path_in: []const u8, gen: u32) void {
    var path_buf: [512]u8 = undefined;
    const path = path_buf[0..@min(path_in.len, path_buf.len)];
    @memcpy(path, path_in[0..path.len]);
    const file = io_global.openFileAbsolute(path, .{}) catch {
        logs.pushLog("error", "comics", "Could not open the comic archive", true);
        state.showToastTyped("Could not open this comic archive", .warning);
        return;
    };
    const data = io_global.readToEndAlloc(file, alloc, cbz_pure.MAX_ARCHIVE_BYTES) catch {
        io_global.closeFile(file);
        logs.pushLog("error", "comics", "Comic archive could not be read", true);
        return;
    };
    io_global.closeFile(file);
    defer alloc.free(data);

    const archive = cbz_pure.Archive.open(data) catch |err| {
        var msg_buf: [96]u8 = undefined;
        logs.pushLog("error", "comics", std.fmt.bufPrint(&msg_buf, "Not a readable CBZ ({s})", .{@errorName(err)}) catch "Not a readable CBZ", true);
        state.showToastTyped("This file is not a readable comic archive", .warning);
        return;
    };
    const entries = alloc.alloc(cbz_pure.PageEntry, cbz_pure.MAX_ENTRIES) catch return;
    defer alloc.free(entries);
    const got = cbz_pure.collectPages(&archive, entries);
    if (got.skipped_unsafe > 0) logs.pushLog("warn", "comics", "Skipped unsafe entries in a comic archive", false);
    const n = @min(got.count, state.app.comic.page_urls.len);
    if (n == 0) {
        state.showToastTyped("This archive has no readable pages", .warning);
        return;
    }

    // Title: the file name without its extension.
    const base = std.fs.path.basename(path);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    const tl = @min(stem.len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..tl], stem[0..tl]);
    state.app.comic.title_len = tl;

    // Hold dl_in_flight while publishing so freeComicPages waits for us.
    _ = state.app.comic.dl_in_flight.fetchAdd(1, .acq_rel);
    defer _ = state.app.comic.dl_in_flight.fetchSub(1, .acq_rel);
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;
    state.app.comic.page_count = n;
    state.app.comic.is_loading.store(false, .release);
    state.wakeUi();

    var staged: u64 = 0;
    for (entries[0..n], 0..) |pe, i| {
        if (state.app.comic.dl_gen.load(.acquire) != gen or workers.isQuitting()) return;
        const bytes = archive.extract(alloc, pe.entry, cbz_pure.MAX_ENTRY_BYTES) catch {
            markPageFailed(i, gen);
            continue;
        };
        if (staged + bytes.len > cbz_pure.MAX_TOTAL_BYTES or !pure.acceptsPageBody(bytes)) {
            alloc.free(bytes);
            markPageFailed(i, gen);
            continue;
        }
        staged += bytes.len;
        pages_mutex.lock();
        state.app.comic.page_pixels[i] = bytes;
        pages_mutex.unlock();
        _ = state.app.comic.dl_progress.fetchAdd(1, .acq_rel);
        state.wakeUi();
    }
}

pub const LoadFailure = enum {
    unavailable,
    no_issues,
    no_pages,
    missing_issue,
    too_large,
    age_confirmation,
    creator_warning,
    publisher_only,

    pub fn message(self: LoadFailure) []const u8 {
        return switch (self) {
            .unavailable => "Could not load this comic. Try again or choose another source.",
            .no_issues => "This source has no readable issues for this title.",
            .no_pages => "This issue has no readable pages from this source.",
            .missing_issue => "This source does not have the requested issue.",
            .too_large => "This issue exceeds the reader limit.",
            .age_confirmation => "Image Comics requires age confirmation on its website.",
            .creator_warning => "ComicFury requires you to confirm the creator’s content warning.",
            .publisher_only => "MangaDex only links to the official publisher for this title, so it has no chapters to read here. Try another source.",
        };
    }
};

// Guarded by pages_mutex. A result belongs to the generation that opened it.
var load_failure: ?struct { gen: u32, reason: LoadFailure } = null;

pub fn loadFailure() ?LoadFailure {
    pages_mutex.lock();
    defer pages_mutex.unlock();
    const failure = load_failure orelse return null;
    return if (failure.gen == state.app.comic.dl_gen.load(.acquire)) failure.reason else null;
}

fn finishComicLoad(gen: u32, reason: LoadFailure) void {
    {
        pages_mutex.lock();
        defer pages_mutex.unlock();
        if (workers.isQuitting() or state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (state.app.comic.dl_progress.load(.acquire) == 0) {
            load_failure = .{
                .gen = gen,
                .reason = if (state.app.comic.page_count > 0) .no_pages else reason,
            };
        }
        state.app.comic.is_loading.store(false, .release);
    }
    state.wakeUi();
}

pub fn readerOpen() bool {
    if (load_dismissed.load(.acquire)) return false;
    return state.app.comic.is_loading.load(.acquire) or state.app.comic.page_count > 0 or loadFailure() != null;
}

pub fn publisherConfirmationUrl(route: []const u8, out: []u8) ?[]const u8 {
    const comicfury_prefix = "comicfury:";
    if (std.mem.startsWith(u8, route, comicfury_prefix)) {
        return comicfury.firstPageUrl(out, "https://comicfury.com", route[comicfury_prefix.len..]);
    }
    const identity = western.pure.splitRoute(route) orelse return null;
    if (identity.provider != .imagecomics) return null;
    for ([_][]const u8{ "https://imagecomics.com", "https://www.imagecomics.com" }) |origin| {
        if (western.pure.series(.imagecomics, origin, identity.work)) return identity.work;
    }
    return null;
}

fn downloadOpenedComic(gen: u32) void {
    {
        pages_mutex.lock();
        defer pages_mutex.unlock();
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        state.app.comic.is_loading.store(false, .release);
    }
    state.wakeUi();
    downloadPages(gen);
}

/// A loader's failure line. An abandoned load fails on purpose (its requests
/// were aborted), so that is not reported as a source error.
fn loadError(text: []const u8) void {
    if (load_generation) |epoch| {
        if (load_epoch.load(.acquire) != epoch) return;
    }
    logs.pushLog("error", "comics", text, true);
}

fn fetchComicThread(gen: u32, epoch: u32) void {
    workers.enter();
    defer workers.leave();
    // Ties this loader's metadata requests to the load that started it, so
    // cancelLoad stops them mid-request (see browseEpoch).
    load_generation = epoch;
    defer load_generation = null;
    var failure: LoadFailure = .unavailable;
    defer finishComicLoad(gen, failure);
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];

    if (reader_pure.localArchivePath(url)) |path| {
        loadCbzPages(path, gen);
        return;
    }

    inline for (.{ @import("webcomic_sources.zig").Provider.xkcd, @import("webcomic_sources.zig").Provider.smbc, @import("webcomic_sources.zig").Provider.poorlydrawnlines }) |provider| {
        const scheme = @tagName(provider) ++ ":";
        if (std.mem.startsWith(u8, url, scheme)) {
            const ok = webcomic_source.loadPublicWebcomic(provider, url[scheme.len..], gen);
            if (state.app.comic.dl_gen.load(.acquire) != gen) return;
            if (ok) downloadOpenedComic(gen) else loadError("Publisher comic could not be loaded");
            return;
        }
    }
    if (std.mem.startsWith(u8, url, "comicfury:")) {
        const ok = webcomic_source.loadComicFury(url["comicfury:".len..], gen, &failure);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (ok) downloadOpenedComic(gen) else loadError("ComicFury returned no readable pages");
        return;
    }
    if (western.pure.splitRoute(url) != null) {
        const ok = western_source.loadWesternComic(url, gen, &failure);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (ok) downloadOpenedComic(gen);
        return;
    }
    if (std.mem.startsWith(u8, url, expanded_source.WEEB_SCHEME)) {
        // `weebcentral:<series page>#ch=/chapters/<id>` from the chapter list.
        const split = chapters.splitRoute(url);
        const ok = expanded_source.loadWeebPages(split.series, split.chapter);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (ok) downloadOpenedComic(gen) else loadError("Weeb Central returned no pages");
        return;
    }
    if (std.mem.startsWith(u8, url, "comicbookplus:")) {
        const ok = expanded_source.loadExpandedComic("comicbookplus", url["comicbookplus:".len..], gen);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (ok) downloadOpenedComic(gen) else loadError("Reading source returned no pages");
        return;
    }

    // ── MangaDex cards carry a `mangadex:<uuid>` pseudo-URL ──
    // Its pages come from a 3-call JSON chain (feed → at-home → image list), not
    // from an HTML page, so it must be routed BEFORE the generic scraper — which
    // would otherwise curl a non-URL and find no images. Once page_urls are
    // staged the shared downloadPages() pipeline takes over unchanged.
    // Chapter routes are `<series route>#ch=<chapter key>` (comic_chapters_pure).
    const chapter_route = chapters.splitRoute(url);
    if (pure.mangaIdFromRoute(chapter_route.series)) |manga_id| {
        // `mangadex:<id>:<N>` is an older feed-row route (saved Continue rows).
        const offset = pure.chapterOffsetFromRoute(chapter_route.series) orelse 0;
        const legacy: ?u32 = if (std.mem.indexOfScalar(u8, chapter_route.series["mangadex:".len..], ':') != null) offset else null;
        var series_buf: [64]u8 = undefined;
        const series = std.fmt.bufPrint(&series_buf, "mangadex:{s}", .{manga_id}) catch return;
        const ok = mangadex_source.loadMangadexPages(series, manga_id, chapter_route.chapter, legacy, gen, &failure);
        if (state.app.comic.dl_gen.load(.acquire) != gen) return;
        if (!ok) {
            loadError("MangaDex chapter failed to load");
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (MangaDex)", false);
        downloadOpenedComic(gen);
        return;
    }

    // ── HeanCms/Iken cards carry a `heancms:<series_slug>` pseudo-URL ──
    // Pages come from a 3-call JSON chain (series detail → chapter list → page
    // images), so route BEFORE the generic scraper, exactly like MangaDex. Once
    // page_urls are staged, downloadPages() takes over unchanged.
    // `heancms:<slug>#ch=<id>` from the shared chapter list; older saved
    // routes carry `?chapter=<id>`.
    if (heancms.slugFromRoute(chapter_route.series)) |slug| {
        const ok = heancms_source.loadHeancmsPages(slug, chapter_route.chapter orelse heancms.chapterIdFromRoute(url), &failure);
        if (!ok) {
            loadError("HeanCms chapter failed to load");
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (HeanCms)", false);
        downloadOpenedComic(gen);
        return;
    }
    // ── MangaThemesia cards carry a `themesia:<manga-detail-url>` pseudo-URL ──
    // Its pages come from a details→chapters→pages chain, not one HTML issue page,
    // so it is routed BEFORE the generic scraper (which would parse the details
    // page's cover thumbnails as "pages"). Once page_urls are staged the shared
    // downloadPages() pipeline takes over unchanged.
    if (std.mem.startsWith(u8, chapter_route.series, mt.SCHEME)) {
        const detail_url = chapter_route.series[mt.SCHEME.len..];
        const ok = wp_manga_source.loadThemesiaPages(chapter_route.series, detail_url, chapter_route.chapter);
        if (!ok) {
            loadError("MangaThemesia chapter failed to load");
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (MangaThemesia)", false);
        downloadOpenedComic(gen);
        return;
    }
    // ── Madara cards carry a `madara:<mangaUrl>` pseudo-URL ──
    // Their pages come from a details → chapter-list → chapter-page chain (HTML,
    // not a single image page), so route BEFORE the generic scraper. Once
    // page_urls are staged the shared downloadPages() pipeline takes over.
    if (madara.mangaUrlFromRoute(chapter_route.series)) |manga_url| {
        const ok = wp_manga_source.loadMadaraPages(chapter_route.series, manga_url, chapter_route.chapter);
        if (!ok) {
            loadError("Madara chapter failed to load");
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (Madara)", false);
        downloadOpenedComic(gen);
        return;
    }

    // ── Suwayomi cards carry a `suwayomi:<mangaId>` pseudo-URL ──
    // Pages come from a chapters→chapter-meta→page-URL chain against the user's
    // Suwayomi-Server (which proxies the real Mihon extension), so route BEFORE
    // the generic scraper. Once page_urls are staged, downloadPages() takes over.
    if (suwayomi.mangaIdFromRoute(chapter_route.series)) |manga_id| {
        const ok = suwayomi_source.loadSuwayomiPages(chapter_route.series, manga_id, chapter_route.chapter);
        if (!ok) {
            loadError("Suwayomi chapter failed to load");
            return;
        }
        logs.pushLog("info", "comics", "Comic loaded (Suwayomi)", false);
        downloadOpenedComic(gen);
        return;
    }

    // Try external plugins first
    if (plugin_source.tryPlugins(url)) {
        logs.pushLog("info", "comics", "Comic loaded via plugin", false);
        downloadOpenedComic(gen);
        return;
    }

    // Fallback: native HTML scrape (readallcomics et al.), routed through the
    // anti-block fetch layer so a Cloudflare/DDoS-Guard-fronted source resolves
    // via the anti-detect browser instead of handing back a challenge page.
    const html_buf = alloc.alloc(u8, 512 * 1024) catch {
        return;
    };
    defer alloc.free(html_buf);
    const html_bytes = fetchMaybeUnblocked(url, html_buf);

    if (workers.isQuitting()) {
        return;
    }

    if (html_bytes == 0) {
        loadError("Empty response from scrape fetch");
        return;
    }

    const html = html_buf[0..html_bytes];

    readallcomics_source.parseTitle(html);
    readallcomics_source.parseImageUrls(html, url);
    readallcomics_source.parseNavLinks(html);
    if (state.app.comic.page_count == 0) {
        failure = .no_pages;
        return;
    }

    logs.pushLog("info", "comics", "Comic loaded (native)", false);
    downloadOpenedComic(gen);
}

/// curl a URL into `dst`; returns bytes read (0 on failure). Plain-slice URL
/// (no sentinel needed) — shared by the MangaDex JSON chain and the search
/// fetchers. std.http is deliberately avoided project-wide: it SEGVs on some
/// ISP TLS resets (see tmdb_api.zig).
threadlocal var browse_generation: ?u32 = null;
threadlocal var load_generation: ?u32 = null;
pub fn browseEpoch() ?@import("../core/bounded_process.zig").CancelEpoch {
    if (load_generation) |epoch| return .{ .epoch32 = .{ .value = &load_epoch, .expected = epoch } };
    const gen = browse_generation orelse return null;
    return .{ .epoch32 = .{ .value = &search_gen, .expected = gen } };
}
pub fn fetchUrl(url: []const u8, dst: []u8) usize {
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = @import("reliable_fetch.zig").fetch(url, dst, .{
        .keep_head_on_overflow = true, // pre-seam behaviour: parse the head of an oversized body
        .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
        .timeout_secs = 15,
        .cancel_epoch = browseEpoch(),
    }) orelse return 0;
    return body.len;
}

/// HTML-scraper framework fetch that transparently defeats Cloudflare / DDoS-Guard
/// / captcha blocks: a fast plain GET, and on a detected challenge a re-fetch
/// through Opal's anti-detect browser. Gated internally by the `extraction_browser_opt_in`
/// config toggle (scrapeFetch checks it) — OFF ⇒ plain HTTP, i.e. the prior
/// behavior. Drop-in for the plain-GET `fetchUrl`, used by the Madara /
/// MangaThemesia base-site page fetches and the generic readallcomics scraper.
/// Returns bytes written into `dst` (0 on total failure).
///
/// NOT used for the MangaDex / HeanCms JSON APIs — those need a per-host UA
/// (pure.userAgentFor) and their own JSON contract and aren't Cloudflare-
/// challenged, so they stay on `fetchUrl`. POST endpoints (Madara admin-ajax)
/// stay on `fetchPost` — scrapeFetch is GET-only.
pub fn fetchMaybeUnblocked(url: []const u8, dst: []u8) usize {
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const body = scrape.scrapeFetchWithCancellation(url, dst, browseEpoch()) orelse return 0;
    return body.len;
}

pub var md_chapter_picker: bool = false; // owner-thread UI state

fn downloadPages(gen: u32) void {
    downloadPass(gen);
    // One more pass for pages a timeout or a CDN hiccup dropped, before any of
    // them is reported missing (reader_pure.retryPassWorthwhile).
    const cm = &state.app.comic;
    if (cm.dl_gen.load(.acquire) != gen or workers.isQuitting()) return;
    if (reader_pure.retryPassWorthwhile(cm.dl_progress.load(.acquire), cm.page_count)) downloadPass(gen);
    markMissingPages(gen);
    // Every page is here: fetch the next chapter's while this one is read.
    if (cm.dl_gen.load(.acquire) == gen and cm.page_count > 0 and cm.dl_progress.load(.acquire) >= cm.page_count) {
        var next_buf: [512]u8 = undefined;
        const n = @min(cm.next_url_len, cm.next_url.len, next_buf.len);
        @memcpy(next_buf[0..n], cm.next_url[0..n]);
        if (n > 0) prefetch.start(next_buf[0..n]);
    }
}

/// Fetch one page again after it was reported missing (the reader's Retry).
/// UI-THREAD ONLY.
pub fn retryPage(pg: usize) void {
    const cm = &state.app.comic;
    if (pg >= cm.page_count or pg >= page_missing.len or pageReady(pg)) return;
    const gen = cm.dl_gen.load(.acquire);
    page_decode_mutex.lock();
    const was_missing = page_missing[pg];
    page_missing[pg] = false;
    page_decode_mutex.unlock();
    if (!was_missing) return; // already being fetched
    workers.spawn(retryPageWorker, .{ pg, gen }) catch markPageMissing(pg, gen);
}

fn retryPageWorker(pg: usize, gen: u32) void {
    downloadSinglePage(pg, gen);
    if (!pageReady(pg)) markPageMissing(pg, gen);
    state.wakeUi();
}

fn markPageMissing(pg: usize, gen: u32) void {
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (gen == state.app.comic.dl_gen.load(.acquire)) page_missing[pg] = true;
}

/// Download the chapter's pages with a pool of PAGE_WORKERS threads, each
/// taking the next page in reading order as soon as it is free, so one slow
/// page never holds up the ones after it.
fn downloadPass(gen: u32) void {
    var next = std.atomic.Value(usize).init(0);
    var threads: [pure.PAGE_WORKERS]?std.Thread = @splat(null);
    for (&threads) |*t| t.* = workers.spawnLegacy(pageWorker, .{ &next, gen }) catch null;
    var any = false;
    for (threads) |t| if (t != null) {
        any = true;
    };
    // No thread could start: download here, one page at a time.
    if (!any) pageWorker(&next, gen);
    for (&threads) |*t| if (t.*) |th| {
        th.join();
        t.* = null;
    };
}

fn pageWorker(next: *std.atomic.Value(usize), gen: u32) void {
    while (true) {
        if (state.app.comic.dl_gen.load(.acquire) != gen or workers.isQuitting()) return;
        const i = next.fetchAdd(1, .acq_rel);
        if (i >= state.app.comic.page_count) return;
        if (state.app.comic.page_pixels[i] != null or state.app.comic.page_url_lens[i] == 0) continue;
        downloadSinglePage(i, gen);
    }
}

/// Wait for a page request's turn on its host (pure.pageRate).
pub fn throttlePage(url: []const u8) void {
    const rate = pure.pageRate(url) orelse return;
    var key_buf: [48]u8 = undefined;
    const key = pure.pageRateKey(url, &key_buf) orelse return;
    @import("../core/rate_limit.zig").acquire(key, rate);
}

fn downloadSinglePage(i: usize, gen: u32) void {
    workers.enter();
    defer workers.leave();
    // Register as an active download writer for the whole of this function so
    // freeComicPages (which waits for dl_in_flight to hit 0 after cancelling)
    // cannot free page_pixels while we might still write into it. See the UAF
    // guard in freeComicPages().
    _ = state.app.comic.dl_in_flight.fetchAdd(1, .acq_rel);
    defer _ = state.app.comic.dl_in_flight.fetchSub(1, .acq_rel);

    // Cancelled before we even started (comic switched) → bail.
    if (state.app.comic.dl_gen.load(.acquire) != gen) return;

    const url = state.app.comic.page_urls[i][0..state.app.comic.page_url_lens[i]];
    if (url.len == 0) return;

    // Per-host UA (pure.userAgentFor). The MangaDex page CDN accepts either UA,
    // but routing through the one selector keeps every comics fetch consistent
    // and means a future MangaDex host can't silently regress to a 400.
    const ua = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url);

    // OPDS-PSE page streams (Komga/Kavita) require HTTP Basic auth on EVERY page
    // fetch. loadPseBook stashes the full "Authorization: Basic …" line here; it
    // is set once before the download workers spawn and never mutated mid-load,
    // and is empty for scraper/MangaDex sources (which append no extra header).
    const auth = state.app.comic.auth_header[0..state.app.comic.auth_header_len];

    // MangaThemesia image CDNs 403 without a matching Referer (the chapter URL)
    // and expect a browser-style Accept. loadThemesiaPages stashes the chapter URL
    // in `referer`; it is empty for scraper / MangaDex / OPDS sources (which need
    // no Referer), so this whole block is inert for them.
    const referer = state.app.comic.referer[0..state.app.comic.referer_len];

    // Reliable-fetch seam: the Basic auth line travels over curl's stdin
    // config (secret_headers), never argv. A comic switch bumps dl_gen, which
    // the cancel epoch turns into an immediate curl stop.
    var secret: [1]@import("reliable_fetch.zig").Header = undefined;
    var secret_n: usize = 0;
    if (auth.len > 0) {
        const colon = std.mem.indexOfScalar(u8, auth, ':') orelse return;
        secret[0] = .{ .name = auth[0..colon], .value = std.mem.trim(u8, auth[colon + 1 ..], " ") };
        secret_n = 1;
    }
    const accept_hdr = [_]@import("reliable_fetch.zig").Header{.{ .name = "Accept", .value = "image/avif,image/webp,image/png,image/jpeg,*/*" }};

    // The next chapter's pages may already be here (comic_prefetch).
    if (prefetch.take(state.app.comic.url_buf[0..state.app.comic.url_len], i, state.app.comic.page_count)) |ready| {
        if (state.app.comic.dl_gen.load(.acquire) != gen or workers.isQuitting()) {
            alloc.free(ready);
            return;
        }
        state.app.comic.page_pixels[i] = ready;
        _ = state.app.comic.dl_progress.fetchAdd(1, .acq_rel);
        state.wakeUi();
        return;
    }

    const max_img = 5 * 1024 * 1024;
    const tmp_buf = alloc.alloc(u8, max_img) catch return;
    defer alloc.free(tmp_buf);
    throttlePage(url);
    const fetch = @import("reliable_fetch.zig");
    const opts: fetch.Opts = .{
        .user_agent = ua,
        .referer = if (referer.len > 0) referer else null,
        .headers = if (referer.len > 0) &accept_hdr else &.{},
        .secret_headers = secret[0..secret_n],
        .timeout_secs = 15,
        .force_curl = comicfury.authorOrigin(referer) != null,
        .cancel_epoch = .{ .epoch32 = .{ .value = &state.app.comic.dl_gen, .expected = gen } },
    };
    var body = fetch.fetch(url, tmp_buf, opts) orelse tmp_buf[0..0];
    if (!pure.acceptsPageBody(body) and state.app.comic.dl_gen.load(.acquire) == gen and
        mangadex_source.manga_dex_saver_gen.load(.acquire) == gen and mangadex_source.manga_dex_saver_lens[i] > 0)
    {
        const saver_url = mangadex_source.manga_dex_saver_urls[i][0..mangadex_source.manga_dex_saver_lens[i]];
        throttlePage(saver_url);
        body = fetch.fetch(saver_url, tmp_buf, opts) orelse return;
    }

    // Quitting → freeComicPages may already have run; don't publish a buffer
    // nothing will free.
    if (workers.isQuitting()) return;

    if (pure.acceptsPageBody(body)) {
        const pixels = alloc.dupe(u8, body) catch return;
        // Re-check the generation IMMEDIATELY before publishing. If the comic was
        // switched, this buffer belongs to no one — free it and bail rather than
        // write into a page_pixels slot the new comic owns. We still hold
        // dl_in_flight here, so freeComicPages cannot have freed the array yet.
        if (state.app.comic.dl_gen.load(.acquire) != gen) {
            alloc.free(pixels);
            return;
        }
        state.app.comic.page_pixels[i] = pixels;
        _ = state.app.comic.dl_progress.fetchAdd(1, .acq_rel);
        // The idle owner loop must render to schedule this page's decode.
        state.wakeUi();
    }
}

// ══════════════════════════════════════════════════════════
// Search readallcomics.com
// ══════════════════════════════════════════════════════════

// ── Comic search results (parsed from the readallcomics search page) ──
// readallcomics serves 20 results per page (WordPress `&paged=N`). 120 holds
// six pages so infinite-scroll can grow the listing well past one screen.
pub const MAX_SEARCH_RESULTS = 120;
pub const RESULTS_PER_PAGE = 20; // readallcomics page size (confirmed from live HTML)
pub const listing_route_bytes = 256;
pub var sr_urls: [MAX_SEARCH_RESULTS][listing_route_bytes]u8 = undefined;
pub var sr_url_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);
pub var sr_titles: [MAX_SEARCH_RESULTS][160]u8 = undefined;
pub var search_rows_mutex: @import("../core/sync.zig").Mutex = .{};
pub var sr_title_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);

// ── Per-result cover art (lazy curl → stbi decode → GPU texture) ──
// The readallcomics search page wraps every result in
//   <a … title="TITLE" class="book-link"> <img src="COVER" class="book-cover">
//   … <a … class="latest-chapter">CHAPTER</a>
// so a cover URL is available for essentially every hit. We still degrade to a
// gradient placeholder card if one happens to be missing.
pub var sr_cover_urls: [MAX_SEARCH_RESULTS][512]u8 = undefined;
pub var sr_cover_url_lens: [MAX_SEARCH_RESULTS]usize = std.mem.zeroes([MAX_SEARCH_RESULTS]usize);
pub var sr_cover_pixels: [MAX_SEARCH_RESULTS]?[]u8 = @as([MAX_SEARCH_RESULTS]?[]u8, @splat(null));
pub var sr_cover_w: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
pub var sr_cover_h: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
pub var sr_cover_tex: [MAX_SEARCH_RESULTS]?dvui.Texture = @as([MAX_SEARCH_RESULTS]?dvui.Texture, @splat(null));
/// Uploaded search/browse covers (UI-thread state; used by the iOS UI walk).
pub fn coversReady() usize {
    var n: usize = 0;
    for (sr_cover_tex) |tex| n += @intFromBool(tex != null);
    return n;
}
var sr_cover_fetching: [MAX_SEARCH_RESULTS]std.atomic.Value(bool) = @as([MAX_SEARCH_RESULTS]std.atomic.Value(bool), @splat(std.atomic.Value(bool).init(false)));
// Per-slot failure latch: set TRUE by coverWorker when a fetch yields no pixels
// (404 / undecodable / truncated download). Gates fetchCover so a dead cover
// stops re-spawning a curl worker every frame. Plain bool — mirrors the sibling
// pixel/w/h fields (and TmdbItem.poster_failed): the single writer is the slot's
// own coverWorker (serialized by the sr_cover_fetching claim), the render thread
// reads it. Reset when a slot is reclaimed (freeCoverSlot) or refilled with a
// fresh URL (parseSearchResults), so a new search always retries covers.
pub var sr_cover_failed: [MAX_SEARCH_RESULTS]bool = @as([MAX_SEARCH_RESULTS]bool, @splat(false));
// Global cap on simultaneous cover fetches: a full search grid (up to
// MAX_SEARCH_RESULTS=120 cards) would otherwise spawn 120 curl+decode workers at
// once (each up to ~4 MB), a process/memory storm. Mirrors core/poster.zig.
var cover_in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
const MAX_COVER_CONCURRENT: u32 = 8;
// Per-slot generation: the search generation that last wrote this slot's cover
// URL. The RENDER THREAD compares against `covers_render_gen` to reclaim stale
// textures/pixels — so only the render thread ever destroys textures or frees
// cover pixels (the worker only writes URLs). This sidesteps a worker↔render
// double-free on the pixel buffers entirely.
pub var sr_cover_gen: [MAX_SEARCH_RESULTS]u32 = std.mem.zeroes([MAX_SEARCH_RESULTS]u32);
var covers_render_gen: u32 = 0;
var cover_render_hash: [MAX_SEARCH_RESULTS]u64 = @splat(0);
pub var cover_pixel_hash: [MAX_SEARCH_RESULTS]u64 = @splat(0);

var sr_count: usize = 0;
/// True while a search worker is in flight. Atomic: the worker clears it, and
/// both the render thread and remote.zig's connection threads poll it.
pub var sr_searching_v: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var loaded_default: bool = false;
var default_requested = std.atomic.Value(bool).init(false);
pub var last_fetch_s: i64 = 0; // SWR cache timestamp

pub fn setLoadingFixtureForTest(enabled: bool) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    sr_count = 0;
    loaded_default = true;
    default_requested.store(true, .release);
    search_pending.store(false, .release);
    sr_searching_v.store(enabled, .release);
    loading_more.store(false, .release);
    state.app.comic.is_loading.store(false, .release);
    state.app.comic.page_count = 0;
}

pub fn setNativeFixtureForTest(textures: []const dvui.Texture) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    freeSearchCovers();
    sr_count = @min(textures.len, MAX_SEARCH_RESULTS);
    loaded_default = true;
    last_fetch_s = 9_999_999_999;
    sr_searching_v.store(false, .release);
    const title = "A long illustrated story — Adventures Beyond the Distant Horizon";
    const url = "https://example.invalid/offline-comic";
    const gen = search_gen.load(.acquire);
    covers_render_gen = gen;
    for (textures[0..sr_count], 0..) |art, i| {
        @memcpy(sr_titles[i][0..title.len], title);
        sr_title_lens[i] = title.len;
        @memcpy(sr_urls[i][0..url.len], url);
        sr_url_lens[i] = url.len;
        sr_cover_url_lens[i] = 0;
        sr_cover_tex[i] = art;
        sr_cover_w[i] = art.width;
        sr_cover_h[i] = art.height;
        sr_cover_gen[i] = gen;
    }
}
pub var sr_query_buf: [256]u8 = undefined;
pub var sr_query_len: usize = 0;

// ══════════════════════════════════════════════════════════
// Encrypted on-disk content cache — default-feed stale-while-revalidate.
//
// The tab opens on a default popular feed (DEFAULT_FEED_QUERY on the `all`
// source). We serialize that fresh listing's TEXT rows (title + novel URL)
// through the tested content_cache_pure Writer/Reader and persist them, so the
// next cold start paints the grid INSTANTLY instead of a blank box + spinner.
//
// Covers are deliberately NOT seeded: they ride the generation-gated,
// render-thread-owned reclaim (sr_cover_gen / reclaimStaleCovers), and driving a
// coverWorker for a soon-to-be-replaced seeded row would race the fetch worker's
// URL rewrite. Seeded rows carry cover_url_len==0 (→ fetchCover no-ops); the
// revalidating fetch — kicked the SAME frame via the existing SWR branch — fills
// covers from live data. sr_* are FIXED module-static arrays (never realloc'd).
// Gated on content_cache_enabled; TTL is the shared SWR window.
// ══════════════════════════════════════════════════════════
const content_cache = @import("../core/content_cache.zig");
const ccp = @import("../core/content_cache_pure.zig");
const COMICS_CACHE_TTL_S: i64 = @import("browse_cache.zig").TTL_S;
const COMICS_CACHE_KEY = "comics:browse:popular:v2"; // default feed = DEFAULT_FEED_QUERY on `all`
const COMICS_BLOB_CAP: usize = 96 * 1024;
pub const DEFAULT_FEED_QUERY = "";

/// SWR write — persist the default feed's text rows. Called from searchWorker
/// (same thread that wrote sr_*, so they're stable) only for the default feed.
fn putDefaultCache() void {
    if (!state.app.content_cache_enabled) return;
    const buf = alloc.alloc(u8, COMICS_BLOB_CAP) catch return;
    defer alloc.free(buf);
    var w = ccp.Writer.init(buf);
    {
        search_rows_mutex.lock();
        defer search_rows_mutex.unlock();
        if (sr_count == 0) return;
        const n: u16 = @intCast(@min(sr_count, MAX_SEARCH_RESULTS));
        w.u16v(n);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            w.blob(sr_titles[i][0..@min(sr_title_lens[i], sr_titles[i].len)]);
            w.blob(sr_urls[i][0..@min(sr_url_lens[i], sr_urls[i].len)]);
        }
    }
    const blob = w.done() orelse return;
    content_cache.put(COMICS_CACHE_KEY, blob, COMICS_CACHE_TTL_S);
}

/// Worker-only cache seed, outside the row lock. Current-wave providers replace
/// these retained text cards on their first useful publication.
fn seedDefaultFromCache(gen: u32) void {
    if (!state.app.content_cache_enabled) return;

    const buf = alloc.alloc(u8, COMICS_BLOB_CAP) catch return;
    defer alloc.free(buf);
    const hit = content_cache.get(COMICS_CACHE_KEY, buf) orelse return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen or sr_count != 0) return;
    var r = ccp.Reader.init(hit.bytes);
    const n = r.u16v() orelse return;
    var i: usize = 0;
    while (i < n and i < MAX_SEARCH_RESULTS) : (i += 1) {
        const title = r.blob() orelse break;
        const url = r.blob() orelse break;
        const tl = @min(title.len, sr_titles[i].len);
        @memcpy(sr_titles[i][0..tl], title[0..tl]);
        sr_title_lens[i] = tl;
        const ul = @min(url.len, sr_urls[i].len);
        @memcpy(sr_urls[i][0..ul], url[0..ul]);
        sr_url_lens[i] = ul;
        sr_cover_url_lens[i] = 0; // covers ride the fresh revalidation, not the seed
    }
    if (i == 0) return;
    sr_count = i;
    state.wakeUi();
}

// ── Live / incremental (debounced) search ──
// generation guards against stale workers overwriting fresher results.
pub var search_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub var last_edit_ms: i64 = 0;
pub var last_fired_query: [256]u8 = undefined;
pub var last_fired_len: usize = 0;

// ── Infinite scroll / pagination ──
// `sr_page` is the highest readallcomics page already merged into sr_*. When the
// grid scrolls near the bottom we fetch sr_page+1 and APPEND (deduped by URL).
// `loading_more` guards against double-spawning the appender; `more_available`
// goes false once a fetched page yields no new rows (we hit the end / cap).
var sr_page: u32 = 1;
pub var loading_more: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var more_available: bool = true;

// ── Read-only view of the search listing, for remote.zig's /api/comics ──
// The sr_* arrays stay private: the render path also owns cover pixels and GPU
// textures per slot, which nothing outside this file may touch. These three
// expose only what a JSON client needs.

/// One search hit, copied out by value. `url` is what /api/comics/load takes.
pub const SearchRow = struct {
    url: []const u8,
    title: []const u8,
    cover_url: []const u8,
};

pub fn searching() bool {
    return search_pending.load(.acquire) or sr_searching_v.load(.acquire) or loading_more.load(.acquire);
}

/// Results shown (a find search hides results naming another series).
pub fn searchCount() usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    refreshDisplayLocked();
    return display_len;
}

/// Results the sources wrote, shown or not: what paging counts.
fn rowCount() usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    return @min(sr_count, MAX_SEARCH_RESULTS);
}

/// Row `i`, or null when out of range. The slices point into the sr_* statics,
/// which a *later* search rewrites in place — so JSON-encode the result before
/// yielding, and never hold it across a call that could re-enter comics.zig.
/// (Same contract the render path already lives with; a copy per row would cost
/// 120 × 928 bytes for no benefit.)
pub fn searchRow(pos: usize) ?SearchRow {
    const i = displaySlot(pos);
    if (i >= rowCount()) return null;
    return .{
        .url = sr_urls[i][0..@min(sr_url_lens[i], sr_urls[i].len)],
        .title = sr_titles[i][0..@min(sr_title_lens[i], sr_titles[i].len)],
        .cover_url = sr_cover_urls[i][0..@min(sr_cover_url_lens[i], sr_cover_urls[i].len)],
    };
}

/// Copied identities remain valid when a worker publishes into the same index.
pub const OwnedSearchRow = struct {
    url: [256]u8 = undefined,
    url_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    cover: [512]u8 = undefined,
    cover_len: usize = 0,
};
fn copySearchRowLocked(i: usize) OwnedSearchRow {
    var row = OwnedSearchRow{};
    row.url_len = @min(sr_url_lens[i], row.url.len);
    row.title_len = @min(sr_title_lens[i], row.title.len);
    row.cover_len = @min(sr_cover_url_lens[i], row.cover.len);
    @memcpy(row.url[0..row.url_len], sr_urls[i][0..row.url_len]);
    @memcpy(row.title[0..row.title_len], sr_titles[i][0..row.title_len]);
    @memcpy(row.cover[0..row.cover_len], sr_cover_urls[i][0..row.cover_len]);
    return row;
}
pub fn ownedSearchRow(i: usize) ?OwnedSearchRow {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (i >= @min(sr_count, MAX_SEARCH_RESULTS)) return null;
    return copySearchRowLocked(i);
}
pub fn copySearchSnapshot(out: []OwnedSearchRow) usize {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    refreshDisplayLocked();
    const count = @min(display_len, out.len);
    for (out[0..count], 0..) |*row, pos| row.* = copySearchRowLocked(display_slots[pos]);
    return count;
}

// ── Source selector ──
// Two native sources today; plugin sources are surfaced dynamically as badges.
//
//   • readallcomics — HTML scrape. Its endpoint is NOT in the binary: it comes
//     from source_config ("readallcomics"/"base"), written by the plugin manager
//     when the user installs the source. Not installed → buildSearchUrl returns
//     null → the source is INERT and contributes no rows.
//   • mangadex     — keyless, documented public JSON API (api.mangadex.org), so
//     it needs no source_config entry and works out of the box. This is what
//     makes the tab non-empty on a fresh install.
//
// `all` queries every source that is actually live and concatenates the rows.
//   • heancms      — the HeanCms/Iken JSON-API family (modern Next.js manhwa
//     sites). Its site base + optional cover CDN come from source_config
//     ("heancms"/"base", "heancms"/"cdn"), written by the plugin manager. Not
//     installed → buildQueryUrl gets no api host → the source is INERT.
//   • madara       — the generic WordPress "Madara" theme engine (~332 sites).
//     Base-URL-driven like readallcomics: its endpoint comes from source_config
//     ("madara"/"base"), so it is INERT until the user installs a Madara source.
//     Cards carry a `madara:<mangaUrl>` pseudo-URL routed by fetchComicThread.
//   • suwayomi     — a user-run Suwayomi-Server (Tachidesk) that runs actual
//     Mihon/Aniyomi extension APKs. Its base URL + the id of the installed
//     source to search come from source_config ("suwayomi"/"base",
//     "suwayomi"/"source"), so it is INERT until the user configures it. Cards
//     carry a `suwayomi:<mangaId>` pseudo-URL routed by fetchComicThread.
pub const Source = enum(u8) { all, readallcomics, mangadex, heancms, mangathemesia, madara, suwayomi, weebcentral, comicbookplus, comicfury, xkcd, smbc, poorlydrawnlines, latestcomics, ysk, xoxo, imagecomics, globalcomix };
pub var active_source = std.atomic.Value(Source).init(.all);

var all_sources_fixture = false;
pub fn setAllSourcesFixtureForTest(enabled: bool) void {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    all_sources_fixture = enabled;
}

fn sourceAvailable(source: Source) bool {
    if (@import("builtin").is_test and all_sources_fixture) return true;
    const source_config = @import("../core/source_config.zig");
    return switch (source) {
        .all, .mangadex => true,
        .suwayomi => suwayomi_source.suwayomiBase() != null and suwayomi_source.suwayomiSourceId() != null,
        else => source_config.has(@tagName(source)),
    };
}

pub fn sourceFilters() [@typeInfo(Source).@"enum".field_names.len]browse_filters.Item {
    const glyphs = icons.tvg.lucide;
    return .{
        sourceFilter(.all, "All", glyphs.@"layout-grid"),
        sourceFilter(.readallcomics, "ReadAllComics", glyphs.@"book-open"),
        sourceFilter(.mangadex, "MangaDex", glyphs.@"book-copy"),
        sourceFilter(.weebcentral, "Weeb Central", glyphs.compass),
        sourceFilter(.latestcomics, "LatestComics", glyphs.@"clock-3"),
        sourceFilter(.ysk, "YSK Comics", glyphs.zap),
        sourceFilter(.xoxo, "XOXO (experimental)", glyphs.@"flask-conical"),
        sourceFilter(.imagecomics, "Image Comics · free #1s", glyphs.images),
        sourceFilter(.globalcomix, "GlobalComix · free issues", glyphs.globe),
        sourceFilter(.comicbookplus, "ComicBookPlus", glyphs.@"library-big"),
        sourceFilter(.comicfury, "ComicFury", glyphs.@"pen-tool"),
        sourceFilter(.xkcd, "xkcd archive", glyphs.@"pen-line"),
        sourceFilter(.smbc, "SMBC recent", glyphs.newspaper),
        sourceFilter(.poorlydrawnlines, "Poorly Drawn Lines", glyphs.brush),
        sourceFilter(.mangathemesia, "MangaThemesia", glyphs.@"panels-top-left"),
        sourceFilter(.madara, "Madara", glyphs.@"book-text"),
        sourceFilter(.heancms, "HeanCms", glyphs.layers),
        sourceFilter(.suwayomi, "Suwayomi", glyphs.server),
    };
}

fn sourceFilter(source: Source, label: []const u8, glyph: []const u8) browse_filters.Item {
    return .{
        .id = @backingInt(source),
        .label = label,
        .icon = glyph,
        .presentation = .icon_label,
        .visible = sourceAvailable(source),
    };
}

/// Does this source participate in the current selection?
fn sourceActive(src: Source) bool {
    return active_source.load(.acquire) == .all or active_source.load(.acquire) == src;
}

// ── Discovery grid sizing (user-cyclable card width) ──
pub var card_w: f32 = 150;

/// Card footer below the cover (title caption). Referenced by BOTH the uniform
/// card (media_card.begin pins min==max height) AND the grid's virtualization
/// row pitch (media_card.rowPitch) — single-sourced so the spacer math and the
/// card can never drift.
pub const CARD_FOOTER: media_card.Footer = .{ .title_lines = 1 };

/// Release one cover slot's GPU texture + heap pixels. RENDER-THREAD ONLY — it
/// is the sole owner of textures/pixels, so this never races a worker free.
fn freeCoverSlot(i: usize) void {
    if (sr_cover_tex[i]) |tex| {
        // textureDestroyLater needs a live dvui window. During appDeinit the
        // frame loop has already ended (current_window == null), so calling it
        // panics; the GPU textures are reclaimed on backend teardown anyway, so
        // skip the deferred destroy at shutdown and just drop our handle.
        if (dvui.current_window != null) dvui.textureDestroyLater(tex);
        sr_cover_tex[i] = null;
    }
    if (sr_cover_pixels[i]) |px| {
        alloc.free(px);
        sr_cover_pixels[i] = null;
    }
    sr_cover_w[i] = 0;
    sr_cover_h[i] = 0;
    sr_cover_failed[i] = false; // reclaimed slot → clear the failure latch so it can retry
}

/// RENDER-THREAD reclaim: once a new search has stamped slots with a fresh
/// generation, drop the textures/pixels left over from the previous search.
/// Runs at the top of the grid render each frame; cheap when nothing changed.
pub fn reclaimStaleCovers() void {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    for (0..MAX_SEARCH_RESULTS) |i| {
        const hash = if (i < sr_count) coverUrlHash(sr_cover_urls[i][0..sr_cover_url_lens[i]]) else 0;
        if (hash != cover_render_hash[i]) {
            if (sr_cover_tex[i]) |tex| {
                dvui.textureDestroyLater(tex);
                sr_cover_tex[i] = null;
            }
            sr_cover_failed[i] = false;
        }
        if (hash != cover_pixel_hash[i]) {
            if (sr_cover_pixels[i]) |pixels| alloc.free(pixels);
            sr_cover_pixels[i] = null;
            cover_pixel_hash[i] = 0;
        }
        cover_render_hash[i] = hash;
    }
    covers_render_gen = search_gen.load(.acquire);
}
fn coverUrlHash(url: []const u8) u64 {
    return if (url.len == 0) 0 else std.hash.Wyhash.hash(0, url);
}
const CoverJob = struct { index: usize, generation: u32, url: [512]u8 = undefined, url_len: usize };
fn coverJobCurrent(job: CoverJob) bool {
    if (job.index >= sr_count) return false;
    return @import("browse_fanout.zig").coverIdentityMatches(search_gen.load(.acquire), job.generation, sr_cover_urls[job.index][0..sr_cover_url_lens[job.index]], job.url[0..job.url_len]);
}

/// Schedule initial browsing from either desktop or the companion API.
pub fn loadPopularOnce() void {
    if (!state.app.config_loaded.load(.acquire) or sr_count > 0 or searching()) return;
    if (default_requested.swap(true, .acq_rel)) return;
    searchComics(DEFAULT_FEED_QUERY);
}

pub fn hasMoreResults() bool {
    return more_available and rowCount() < MAX_SEARCH_RESULTS;
}
pub fn loadingMoreResults() bool {
    return loading_more.load(.acquire);
}

var search_command_mutex: @import("../core/sync.zig").Mutex = .{};
var pending_query: [256]u8 = undefined;
var pending_query_len: usize = 0;
var search_pending = std.atomic.Value(bool).init(false);

/// Coalesce rapid searches; only the owner loop starts a result writer.
pub fn searchComics(query: []const u8) void {
    queueComicSearch(query, null);
}
pub fn selectedSourceName() []const u8 {
    return @tagName(active_source.load(.acquire));
}
/// Remote public providers share the same generation-owned Browse command queue.
pub fn searchComicsFrom(query: []const u8, source: []const u8) bool {
    if (query.len >= pending_query.len) return false;
    const src = std.meta.stringToEnum(Source, source) orelse return false;
    if (!sourceAvailable(src)) return false;
    queueComicSearch(query, src);
    return true;
}
pub fn queueComicSearch(query: []const u8, source: ?Source) void {
    if (query.len >= pending_query.len) return;
    default_requested.store(true, .release);
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    @memcpy(pending_query[0..query.len], query);
    pending_query_len = query.len;
    search_rows_mutex.lock();
    _ = search_gen.fetchAdd(1, .acq_rel);
    search_rows_mutex.unlock();
    if (source) |src| active_source.store(src, .release);
    search_pending.store(true, .release);
    state.wakeUi();
}

fn drainPendingSearch() void {
    if (!search_pending.load(.acquire) or sr_searching_v.load(.acquire) or loading_more.load(.acquire)) return;
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    if (!search_pending.swap(false, .acq_rel)) return;
    sr_searching_v.store(true, .release);
    loaded_default = true;
    sr_page = 1;
    more_available = true;
    // The old worker has finished before its query buffer is reused.
    @memcpy(sr_query_buf[0..pending_query_len], pending_query[0..pending_query_len]);
    sr_query_len = pending_query_len;
    @memcpy(last_fired_query[0..pending_query_len], pending_query[0..pending_query_len]);
    last_fired_len = pending_query_len;
    last_fetch_s = @import("browse_cache.zig").now();
    workers.spawn(searchWorker, .{search_gen.load(.acquire)}) catch {
        sr_searching_v.store(false, .release);
    };
}

/// True when the open comic has a chapter list to show: western issues,
/// the MangaDex feed, or a series list published by its source.
pub fn hasChapterList() bool {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    return western.pure.splitRoute(url) != null or chapter_list.covers(url);
}

/// How many rows readerChapterRow will return.
pub fn readerChapterCount(is_western: bool) usize {
    if (is_western) {
        western_source.western_chapter_mutex.lock();
        defer western_source.western_chapter_mutex.unlock();
        return western_source.western_chapter_count;
    }
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    return if (chapter_list.covers(url)) chapter_list.displayCount() else 0;
}

/// Totals of the series the open chapter belongs to; null when the open comic
/// has no series chapter list (a single issue, a western reader).
pub fn openSeriesSummary() ?chapter_list.Summary {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (!chapter_list.covers(url)) return null;
    return chapter_list.summary();
}

/// The end of the open chapter: its name, the next chapter's, and the
/// chapters the source skips before it. False without a series list.
pub fn openEndOfChapter(out: *chapter_list.EndOfChapter) bool {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (!chapter_list.covers(url)) return false;
    return chapter_list.endOfChapter(url, out);
}

/// Series totals for the open chapter list, and the chapter to continue with.
pub const SeriesProgress = struct {
    summary: chapter_list.Summary = .{},
    continue_route: [512]u8 = undefined,
    continue_len: usize = 0,
};

pub fn seriesProgress(out: *SeriesProgress) bool {
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (!chapter_list.covers(url)) return false;
    out.summary = chapter_list.summary();
    out.continue_len = if (chapter_list.continueRoute(&out.continue_route)) |r| r.len else 0;
    return true;
}

pub fn readerChapterRow(index: usize, is_western: bool) ?western_source.WesternChapterRow {
    if (is_western) {
        western_source.western_chapter_mutex.lock();
        defer western_source.western_chapter_mutex.unlock();
        return if (index < western_source.western_chapter_count) western_source.western_chapters[index] else null;
    }
    const url = state.app.comic.url_buf[0..state.app.comic.url_len];
    if (!chapter_list.covers(url)) return null;
    var v: chapter_list.View = .{};
    if (!chapter_list.view(index, &v)) return null;
    var row: western_source.WesternChapterRow = .{ .route_len = v.route_len, .title_len = v.title_len, .selected = v.selected, .read = v.read };
    @memcpy(row.route_buf[0..v.route_len], v.route[0..v.route_len]);
    @memcpy(row.title_buf[0..v.title_len], v.title[0..v.title_len]);
    return row;
}

/// Initial search: query every ACTIVE source and concatenate their rows.
/// readallcomics goes first (when installed) so an existing user's listing is
/// unchanged; MangaDex fills the rest — and is the whole listing on a fresh
/// install, where readallcomics is inert.
// These fields are protected by search_rows_mutex. Old cards remain visible
// until a provider contributes useful rows to the new wave.
var comic_wave_generation: u32 = 0;
var comic_published_generation: u32 = 0;
pub fn comicAppendStart(gen: u32, hint: usize) usize {
    return @import("browse_fanout.zig").appendPosition(comic_wave_generation, comic_published_generation, gen, sr_count, hint);
}
pub fn commitComicRows(gen: u32, start: usize, count: usize) void {
    if (!@import("browse_fanout.zig").usefulPublication(search_gen.load(.acquire), gen, start, count)) return;
    sr_count = count;
    comic_published_generation = gen;
    state.wakeUi();
}
const ComicWave = struct {
    generation: u32,
    query: [256]u8 = undefined,
    query_len: usize = 0,
    page: u32,
    added: std.atomic.Value(usize) = .init(0),
};
fn comicProvider(wave: *ComicWave, src: Source) void {
    browse_generation = wave.generation;
    defer browse_generation = null;
    const q = wave.query[0..wave.query_len];
    const gen = wave.generation;
    if (search_gen.load(.acquire) != gen) return;
    const n = switch (src) {
        .all => 0,
        .latestcomics => western_source.fetchWesternComicPage(.latestcomics, q, wave.page, gen),
        .ysk => western_source.fetchWesternComicPage(.ysk, q, wave.page, gen),
        .xoxo => western_source.fetchWesternComicPage(.xoxo, q, wave.page, gen),
        .imagecomics => western_source.fetchWesternComicPage(.imagecomics, q, wave.page, gen),
        .globalcomix => western_source.fetchWesternComicPage(.globalcomix, q, wave.page, gen),
        .mangadex => mangadex_source.fetchMangadexPage(q, (wave.page - 1) * RESULTS_PER_PAGE, gen, 0),
        .readallcomics => readallcomics_source.fetchReadAllComicsPage(q, wave.page, gen, 0),
        .heancms => heancms_source.fetchHeancmsPage(q, wave.page, gen, 0),
        .mangathemesia => wp_manga_source.fetchThemesiaPage(q, wave.page, gen, 0),
        .madara => wp_manga_source.fetchMadaraPage(q, wave.page, gen, 0),
        .suwayomi => suwayomi_source.fetchSuwayomiPage(q, wave.page, gen, 0),
        .weebcentral => expanded_source.fetchExpandedComicPage(q, wave.page, gen, 0, "weebcentral"),
        .comicbookplus => expanded_source.fetchExpandedComicPage(q, wave.page, gen, 0, "comicbookplus"),
        .comicfury => expanded_source.fetchExpandedComicPage(q, wave.page, gen, 0, "comicfury"),
        .xkcd => webcomic_source.fetchPublicWebcomicSearch(q, gen, 0, .xkcd),
        .smbc => webcomic_source.fetchPublicWebcomicSearch(q, gen, 0, .smbc),
        .poorlydrawnlines => webcomic_source.fetchPublicWebcomicSearch(q, gen, 0, .poorlydrawnlines),
    };
    _ = wave.added.fetchAdd(n, .acq_rel);
}
fn runComicWave(gen: u32, page: u32) usize {
    var wave: ComicWave = .{ .generation = gen, .page = page };
    wave.query_len = @min(sr_query_len, wave.query.len);
    @memcpy(wave.query[0..wave.query_len], sr_query_buf[0..wave.query_len]);
    var jobs: [17]Source = undefined;
    var count: usize = 0;
    // Give installed sources the first lanes, so slow public catalogs cannot
    // hold up a fast local/user-configured provider's first visible cards.
    inline for (.{ Source.latestcomics, Source.ysk, Source.xoxo, Source.imagecomics, Source.globalcomix, Source.weebcentral, Source.comicfury, Source.readallcomics, Source.heancms, Source.mangathemesia, Source.madara, Source.suwayomi, Source.comicbookplus, Source.xkcd, Source.smbc, Source.poorlydrawnlines, Source.mangadex }) |src| {
        const installed = switch (src) {
            .mangadex => true,
            .madara => wp_manga_source.madaraBase() != null,
            else => @import("../core/source_config.zig").has(@tagName(src)),
        };
        if (installed and sourceActive(src) and (src != .xoxo or active_source.load(.acquire) == .xoxo) and (page == 1 or (src != .xkcd and src != .smbc and src != .poorlydrawnlines and src != .ysk))) {
            jobs[count] = src;
            count += 1;
        }
    }
    @import("browse_fanout.zig").run(Source, jobs[0..count], &wave, comicProvider, .{
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_gen, .expected = gen } },
    });
    return wave.added.load(.acquire);
}
fn searchWorker(gen: u32) void {
    defer sr_searching_v.store(false, .release);
    search_rows_mutex.lock();
    comic_wave_generation = gen;
    search_rows_mutex.unlock();
    if (active_source.load(.acquire) == .all and std.mem.eql(u8, sr_query_buf[0..sr_query_len], DEFAULT_FEED_QUERY)) seedDefaultFromCache(gen);
    const added = runComicWave(gen, 1);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    const full = sr_count >= MAX_SEARCH_RESULTS;
    search_rows_mutex.unlock();
    if (added == 0 or full or active_source.load(.acquire) == .xkcd or active_source.load(.acquire) == .smbc or active_source.load(.acquire) == .poorlydrawnlines or active_source.load(.acquire) == .ysk) more_available = false;
    if (added > 0 and active_source.load(.acquire) == .all and
        std.mem.eql(u8, sr_query_buf[0..sr_query_len], DEFAULT_FEED_QUERY)) putDefaultCache();
}

/// Infinite-scroll appender: fetch the next readallcomics page and merge new
/// rows onto the existing listing (dedup by URL, bounded by MAX_SEARCH_RESULTS).
/// Runs on a detached thread; guarded by `loading_more`.
pub fn loadMoreResults() void {
    // Admission shares the query command lock; pending queries cannot pair a
    // new epoch with the old query buffer.
    search_command_mutex.lock();
    defer search_command_mutex.unlock();
    if (!more_available or searching()) return;
    const count = rowCount();
    if (count == 0 or count >= MAX_SEARCH_RESULTS) return;
    if (loading_more.swap(true, .acq_rel)) return;
    workers.spawn(loadMoreWorker, .{search_gen.load(.acquire)}) catch {
        loading_more.store(false, .release);
        return;
    };
}

fn loadMoreWorker(gen: u32) void {
    defer loading_more.store(false, .release);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    if (!@import("browse_fanout.zig").beginAppendWave(search_gen.load(.acquire), gen, &comic_wave_generation, &comic_published_generation)) {
        search_rows_mutex.unlock();
        return;
    }
    const next_page = std.math.add(u32, sr_page, 1) catch {
        search_rows_mutex.unlock();
        return;
    };
    search_rows_mutex.unlock();
    const added = runComicWave(gen, next_page);
    if (search_gen.load(.acquire) != gen) return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (search_gen.load(.acquire) != gen) return;
    const full = sr_count >= MAX_SEARCH_RESULTS;
    if (added == 0 or full) more_available = false;
    if (added > 0) sr_page = next_page;
}

/// Decode the handful of HTML entities readallcomics emits inside `title="…"`
/// attributes (apostrophes, ampersands, quotes) into a clean display string.
/// Writes into `out`, returns the byte length used.
pub fn decodeEntities(in: []const u8, out: []u8) usize {
    var o: usize = 0;
    var i: usize = 0;
    while (i < in.len and o < out.len) {
        if (in[i] == '&') {
            const rest = in[i..];
            if (std.mem.startsWith(u8, rest, "&#039;") or std.mem.startsWith(u8, rest, "&#39;") or std.mem.startsWith(u8, rest, "&apos;")) {
                out[o] = '\'';
                o += 1;
                i += if (rest[2] == '0') @as(usize, 6) else if (rest[1] == '#') @as(usize, 5) else @as(usize, 6);
                continue;
            } else if (std.mem.startsWith(u8, rest, "&amp;")) {
                out[o] = '&';
                o += 1;
                i += 5;
                continue;
            } else if (std.mem.startsWith(u8, rest, "&quot;")) {
                out[o] = '"';
                o += 1;
                i += 6;
                continue;
            } else if (std.mem.startsWith(u8, rest, "&#034;") or std.mem.startsWith(u8, rest, "&#34;")) {
                out[o] = '"';
                o += 1;
                i += if (rest[2] == '0') @as(usize, 6) else @as(usize, 5);
                continue;
            }
        }
        out[o] = in[i];
        o += 1;
        i += 1;
    }
    return o;
}

/// Read the value of an HTML attribute (`name="value"`) located within `html`,
/// searching only up to `limit` bytes ahead. Returns the slice between quotes.
pub fn attrValue(html: []const u8, name: []const u8, limit: usize) ?[]const u8 {
    const window = html[0..@min(limit, html.len)];
    const at = findSubstring(window, name) orelse return null;
    var p = at + name.len;
    // skip optional whitespace + '=' + opening quote
    while (p < window.len and (window[p] == ' ' or window[p] == '=')) p += 1;
    if (p >= window.len or window[p] != '"') return null;
    p += 1;
    const end = std.mem.indexOfScalar(u8, html[p..], '"') orelse return null;
    return html[p .. p + end];
}

/// Lazily fetch one result's cover art on a detached thread:
///   curl -sL (512KB cap) → stbi decode → heap RGBA pixels (uploaded to a GPU
/// texture on the render thread, which then frees the pixels).
/// Guarded by sr_cover_fetching[idx] so a card render can't double-spawn.
pub fn fetchCover(idx: usize) void {
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (idx >= sr_count or sr_cover_url_lens[idx] == 0) return;
    if (sr_cover_pixels[idx] != null or sr_cover_tex[idx] != null) return;
    if (sr_cover_fetching[idx].swap(true, .acq_rel)) return;
    if (cover_in_flight.load(.acquire) >= MAX_COVER_CONCURRENT) {
        sr_cover_fetching[idx].store(false, .release);
        return;
    }
    var job: CoverJob = .{ .index = idx, .generation = search_gen.load(.acquire), .url_len = sr_cover_url_lens[idx] };
    @memcpy(job.url[0..job.url_len], sr_cover_urls[idx][0..job.url_len]);
    _ = cover_in_flight.fetchAdd(1, .acq_rel);
    workers.spawn(coverWorker, .{job}) catch {
        _ = cover_in_flight.fetchSub(1, .acq_rel);
        sr_cover_fetching[idx].store(false, .release);
    };
}

/// Rewrite a cover URL to a thumbnail-sized variant where the host supports it.
/// blogspot / googleusercontent serve full-res by default (a single page can be
/// multiple MB); they accept a size token (`=s400` query-style or `/s400/`
/// path-style). Downscaling to ~400px keeps covers crisp at grid sizes while
/// cutting bandwidth + decode cost ~25×. Writes into `out`, returns the slice.
fn thumbnailize(url: []const u8, out: []u8) []const u8 {
    if (std.mem.indexOf(u8, url, "blogspot.com") == null and
        std.mem.indexOf(u8, url, "googleusercontent.com") == null)
        return url;

    // Query-style: trailing "=sN" (or "=s0", "=s1600"). Replace from '=s'.
    if (std.mem.lastIndexOf(u8, url, "=s")) |eq| {
        // Confirm what's after "=s" is digits to end (a genuine size token).
        var ok = eq + 2 < url.len;
        var k = eq + 2;
        while (k < url.len) : (k += 1) {
            if (!std.ascii.isDigit(url[k])) {
                ok = false;
                break;
            }
        }
        if (ok) {
            const head = url[0..eq];
            const r = std.fmt.bufPrint(out, "{s}=s400", .{head}) catch return url;
            return r;
        }
    }
    // Path-style: ".../sN/filename". Replace the "/sN/" segment with "/s400/".
    if (std.mem.indexOf(u8, url, "/s0/")) |p| {
        const r = std.fmt.bufPrint(out, "{s}/s400/{s}", .{ url[0..p], url[p + 4 ..] }) catch return url;
        return r;
    }
    return url;
}

fn coverWorker(job: CoverJob) void {
    const idx = job.index;
    var produced = false;
    defer {
        search_rows_mutex.lock();
        if (!produced and coverJobCurrent(job) and !workers.isQuitting()) sr_cover_failed[idx] = true;
        sr_cover_fetching[idx].store(false, .release);
        search_rows_mutex.unlock();
        _ = cover_in_flight.fetchSub(1, .acq_rel);
    }
    var url_buf: [560]u8 = undefined;
    const url = thumbnailize(job.url[0..job.url_len], &url_buf);
    const tmp = alloc.alloc(u8, 4 * 1024 * 1024) catch return;
    defer alloc.free(tmp);
    @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
    const bytes = @import("reliable_fetch.zig").fetch(url, tmp, .{
        .timeout_secs = 10,
        .user_agent = pure.userAgentFor(url, @import("../core/app_meta.zig").user_agent_with_url),
        .cancel_epoch = .{ .epoch32 = .{ .value = &search_gen, .expected = job.generation } },
    }) orelse return;
    const decoded = @import("../core/image_decode.zig").cover(bytes) orelse return;
    defer decoded.deinit();
    const pixels = alloc.dupe(u8, decoded.pixels[0..decoded.rgba_len]) catch return;
    search_rows_mutex.lock();
    defer search_rows_mutex.unlock();
    if (!coverJobCurrent(job) or workers.isQuitting() or sr_cover_pixels[idx] != null) {
        alloc.free(pixels);
        return;
    }
    sr_cover_w[idx] = @intCast(decoded.width);
    sr_cover_h[idx] = @intCast(decoded.height);
    sr_cover_pixels[idx] = pixels;
    cover_pixel_hash[idx] = coverUrlHash(job.url[0..job.url_len]);
    produced = true;
    state.wakeUi();
}

// ── Page decode pipeline: CPU decode on workers, GPU upload on the owner ──

/// Decode a single page from JPEG bytes → dvui.Texture (if not already done)
// Compressed bytes remain in state for HTTP/OCR. Decode jobs own independent
// copies, so issue replacement can free the original without waiting for stb.
// Reservations include both running workers and ready RGBA buffers: at most
// two page decodes/results (2 x the existing 128MiB image budget) can coexist.
const page_image_decode = @import("../core/image_decode.zig");
const DecodedPage = struct { generation: u32, image: page_image_decode.DecodedRgba };
pub var page_decode_mutex: @import("../core/sync.zig").Mutex = .{};
var page_decode_ready: [state.MAX_COMIC_PAGES]?DecodedPage = @as([state.MAX_COMIC_PAGES]?DecodedPage, @splat(null));
var page_decode_busy: [state.MAX_COMIC_PAGES]bool = @as([state.MAX_COMIC_PAGES]bool, @splat(false));
pub var page_decode_failed: [state.MAX_COMIC_PAGES]bool = @as([state.MAX_COMIC_PAGES]bool, @splat(false));
/// Pages whose download finished without bytes (404, non-image, timeout).
pub var page_missing: [state.MAX_COMIC_PAGES]bool = @as([state.MAX_COMIC_PAGES]bool, @splat(false));
var page_decode_outstanding: usize = 0;

fn releaseDecodeReservation(pg: usize, generation: u32) void {
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (generation == state.app.comic.dl_gen.load(.acquire)) page_decode_busy[pg] = false;
    std.debug.assert(page_decode_outstanding > 0);
    page_decode_outstanding -= 1;
}

fn decodePageWorker(pg: usize, generation: u32, raw: []u8) void {
    defer alloc.free(raw);
    var published = false;
    // Event-driven windows may otherwise sleep after drawing a static loading
    // placeholder. refresh(window) is the thread-safe wake path used by posters.
    defer {
        if (published and !workers.isQuitting()) {
            if (state.app.dvui_win) |window| dvui.refresh(window, @src(), null);
        }
    }
    var decoded: ?page_image_decode.DecodedRgba = null;
    defer if (decoded) |image| image.deinit();
    if (generation == state.app.comic.dl_gen.load(.acquire) and !workers.isQuitting()) decoded = page_image_decode.comicPage(raw);
    if (decoded) |*image| downscaleHugePage(image);

    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (pure.pageDecodeCanPublish(generation, state.app.comic.dl_gen.load(.acquire), page_decode_busy[pg], workers.isQuitting())) {
        page_decode_busy[pg] = false;
        published = true;
        if (decoded) |image| {
            page_decode_ready[pg] = .{ .generation = generation, .image = image };
            decoded = null; // ownership transferred to the owner-loop drain
            return;
        }
        page_decode_failed[pg] = true;
    }
    // Running reservations survive a reset until their worker actually exits.
    // This bounds memory even when repeatedly switching issues during decoding.
    std.debug.assert(page_decode_outstanding > 0);
    page_decode_outstanding -= 1;
}

/// GPU creation and destruction stay on the owner thread. Drain all completed
/// slots, including pages scrolled off-screen, so they cannot starve admission.
pub fn drainDecodedPages() void {
    for (0..page_decode_ready.len) |pg| {
        page_decode_mutex.lock();
        const ready = page_decode_ready[pg];
        if (ready != null) {
            page_decode_ready[pg] = null;
            std.debug.assert(page_decode_outstanding > 0);
            page_decode_outstanding -= 1;
        }
        page_decode_mutex.unlock();
        const page = ready orelse continue;
        defer page.image.deinit();
        if (page.generation != state.app.comic.dl_gen.load(.acquire) or workers.isQuitting()) continue;
        if (state.app.comic.page_textures[pg] != null) continue;
        const width: u32 = @intCast(page.image.width);
        const height: u32 = @intCast(page.image.height);
        const pixels: [*]const dvui.Color.PMA = @ptrCast(@alignCast(page.image.pixels));
        if (dvui.textureCreate(pixels[0 .. @as(usize, width) * height], .{ .width = width, .height = height, .format = .rgba_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp })) |texture| {
            state.app.comic.page_textures[pg] = texture;
            state.app.comic.page_widths[pg] = width;
            state.app.comic.page_heights[pg] = height;
        } else |_| {
            page_decode_mutex.lock();
            page_decode_failed[pg] = true;
            page_decode_mutex.unlock();
        }
    }
}

pub fn resetPageDecodes() void {
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    for (&page_decode_ready) |*ready| {
        if (ready.*) |page| {
            page.image.deinit();
            std.debug.assert(page_decode_outstanding > 0);
            page_decode_outstanding -= 1;
        }
        ready.* = null;
    }
    @memset(&page_decode_busy, false);
    @memset(&page_decode_failed, false);
    @memset(&page_missing, false);
}

/// Shrink a page past the texture edge / byte caps in place (integer box
/// filter, reader_pure) before it is published for upload. Runs on the decode
/// worker, so a 30000 px webtoon strip never reaches the GPU at full size.
fn downscaleHugePage(image: *page_image_decode.DecodedRgba) void {
    if (image.width <= 0 or image.height <= 0) return;
    const w: u32 = @intCast(image.width);
    const h: u32 = @intCast(image.height);
    const factor = reader_pure.downscaleFactor(w, h, reader_pure.MAX_TEXTURE_EDGE, reader_pure.MAX_TEXTURE_BYTES);
    if (factor <= 1) return;
    const d = reader_pure.boxDownscaleInPlace(image.pixels[0..image.rgba_len], w, h, factor);
    image.width = @intCast(d.w);
    image.height = @intCast(d.h);
    image.rgba_len = @as(usize, d.w) * d.h * 4;
}

/// A page that can never decode (corrupt archive entry): placeholder, no retry.
pub fn markPageFailed(pg: usize, generation: u32) void {
    if (pg >= page_decode_failed.len) return;
    page_decode_mutex.lock();
    defer page_decode_mutex.unlock();
    if (generation == state.app.comic.dl_gen.load(.acquire)) page_decode_failed[pg] = true;
}

/// After a download pass, flag staged pages that never arrived so the reader
/// says "missing" instead of "downloading..." forever.
pub fn markMissingPages(generation: u32) void {
    const n = @min(state.app.comic.page_count, page_missing.len);
    for (0..n) |pg| {
        if (state.app.comic.page_url_lens[pg] == 0 or pageReady(pg)) continue;
        page_decode_mutex.lock();
        if (generation == state.app.comic.dl_gen.load(.acquire)) page_missing[pg] = true;
        page_decode_mutex.unlock();
    }
}

pub fn decodePageTexture(pg: usize) void {
    if (pg >= page_decode_ready.len) return;
    // This path only schedules CPU work. No stb image parsing/decoding occurs
    // during a frame; the owner loop uploads at most two completed buffers.
    const available = pageReady(pg);
    const generation = state.app.comic.dl_gen.load(.acquire);
    page_decode_mutex.lock();
    const action = pure.pageDecodeAction(available, state.app.comic.page_textures[pg] != null, page_decode_failed[pg], page_decode_busy[pg], page_decode_ready[pg] != null, page_decode_outstanding);
    if (action == .worker_decode) {
        page_decode_busy[pg] = true;
        page_decode_outstanding += 1;
    }
    page_decode_mutex.unlock();
    if (action != .worker_decode) return;
    const raw = copyPage(pg, alloc) orelse {
        releaseDecodeReservation(pg, generation);
        return;
    };
    workers.spawn(decodePageWorker, .{ pg, generation, raw }) catch {
        alloc.free(raw);
        releaseDecodeReservation(pg, generation);
    };
}

// ══════════════════════════════════════════════════════════
// String search helpers
// ══════════════════════════════════════════════════════════

pub fn findSubstring(haystack: []const u8, needle: []const u8) ?usize {
    return std.mem.indexOf(u8, haystack, needle);
}

pub fn findBetween(html: []const u8, start_tag: []const u8, end_tag: []const u8) ?[]const u8 {
    const s = std.mem.indexOf(u8, html, start_tag) orelse return null;
    const content_start = s + start_tag.len;
    const e = std.mem.indexOf(u8, html[content_start..], end_tag) orelse return null;
    return html[content_start .. content_start + e];
}

pub fn findLinkWithText(html: []const u8, text: []const u8) ?[]const u8 {
    // Find: href="URL"...>...text...
    var pos: usize = 0;
    while (pos < html.len) {
        const text_pos = std.mem.indexOf(u8, html[pos..], text) orelse return null;
        const abs_text = pos + text_pos;

        // Look backwards for href="
        const search_start = if (abs_text > 500) abs_text - 500 else 0;
        const before = html[search_start..abs_text];

        // Find last href=" before this text
        var last_href: ?usize = null;
        var scan: usize = 0;
        while (scan < before.len) {
            if (std.mem.indexOf(u8, before[scan..], "href=\"")) |h| {
                last_href = search_start + scan + h + 6;
                scan += h + 1;
            } else break;
        }

        if (last_href) |href_start| {
            if (std.mem.indexOfScalar(u8, html[href_start..], '"')) |href_end| {
                return html[href_start .. href_start + href_end];
            }
        }

        pos = abs_text + text.len;
    }
    return null;
}

test "Browse regression comic searches retain the newest request while a worker is busy" {
    const previous_generation = search_gen.load(.acquire);
    defer {
        search_gen.store(previous_generation, .release);
        search_pending.store(false, .release);
        sr_searching_v.store(false, .release);
        pending_query_len = 0;
    }
    sr_searching_v.store(true, .release);
    searchComics("old title");
    const first = search_gen.load(.acquire);
    searchComics("new title");
    try std.testing.expect(searching());
    try std.testing.expect(search_gen.load(.acquire) != first);
    drainPendingSearch(); // busy worker must keep the queued command intact
    try std.testing.expect(search_pending.load(.acquire));
    try std.testing.expectEqualStrings("new title", pending_query[0..pending_query_len]);
}

test "Browse regression closing a comic cancels a queued open" {
    defer {
        state.app.comic.pending_load.store(false, .release);
        state.app.comic.pending_close.store(false, .release);
    }
    requestLoad("https://comic.test/old");
    requestClose();
    try std.testing.expect(!state.app.comic.pending_load.load(.acquire));
    try std.testing.expect(state.app.comic.pending_close.load(.acquire));
    requestLoad("https://comic.test/new");
    try std.testing.expect(state.app.comic.pending_load.load(.acquire));
    try std.testing.expect(!state.app.comic.pending_close.load(.acquire));
    try std.testing.expectEqualStrings("https://comic.test/new", state.app.comic.pending_load_url[0..state.app.comic.pending_load_len]);
}

const ReaderStateForTest = struct {
    loading: bool,
    title: [256]u8,
    title_len: usize,
    url: [512]u8,
    url_len: usize,
    count: usize,
    page: usize,
    pending: usize,
    jump: bool,
    picker: bool,
    saved_page: usize,

    fn take() ReaderStateForTest {
        const cm = &state.app.comic;
        return .{ .loading = cm.is_loading.load(.acquire), .title = cm.title, .title_len = cm.title_len, .url = cm.url_buf, .url_len = cm.url_len, .count = cm.page_count, .page = cm.current_page, .pending = cm.pending_resume_page, .jump = cm.scroll_to_page, .picker = md_chapter_picker, .saved_page = resume_saved_page };
    }
    fn restore(self: ReaderStateForTest) void {
        const cm = &state.app.comic;
        cm.is_loading.store(self.loading, .release);
        cm.title = self.title;
        cm.title_len = self.title_len;
        cm.url_buf = self.url;
        cm.url_len = self.url_len;
        cm.page_count = self.count;
        cm.current_page = self.page;
        cm.pending_resume_page = self.pending;
        cm.scroll_to_page = self.jump;
        md_chapter_picker = self.picker;
        resume_saved_page = self.saved_page;
        cm.pending_load.store(false, .release);
        cm.pending_close.store(false, .release);
        load_dismissed.store(false, .release);
        pending_page.store(std.math.maxInt(usize), .release);
        queued_card = null;
    }
};

test "Browse regression a loading comic can be abandoned and a newer pick is queued" {
    const cm = &state.app.comic;
    const saved = ReaderStateForTest.take();
    defer saved.restore();
    cm.url_len = 0;
    cm.page_count = 0;
    md_chapter_picker = false;
    cm.is_loading.store(true, .release);
    const epoch = load_epoch.load(.acquire);
    try std.testing.expect(readerOpen());

    // Escape / Back / Cancel: the grid is back at once, the loader's requests
    // are aborted, and the close itself waits for the loader to stop.
    try std.testing.expect(dismissReader());
    try std.testing.expect(!readerOpen());
    try std.testing.expect(load_epoch.load(.acquire) != epoch);
    try std.testing.expect(cm.pending_close.load(.acquire));
    try std.testing.expect(!dismissReader());

    // A pick made while that loader winds down replaces the close and keeps
    // the picked card's title; the loader in flight is not restarted.
    const title = "Picked title";
    @memcpy(cm.title[0..title.len], title);
    cm.title_len = title.len;
    const route = "mangadex:801513ba-a712-498c-8f57-cae55b38cc92";
    loadComicIssue(route, null);
    try std.testing.expect(readerOpen());
    try std.testing.expect(cm.is_loading.load(.acquire));
    try std.testing.expect(cm.pending_load.load(.acquire));
    try std.testing.expect(!cm.pending_close.load(.acquire));
    try std.testing.expectEqualStrings(route, cm.pending_load_url[0..cm.pending_load_len]);
    try std.testing.expectEqualStrings(title, queued_card.?.title[0..queued_card.?.title_len]);
}

test "Browse regression leaving the reader closes the chapter list before the comic" {
    const cm = &state.app.comic;
    const saved = ReaderStateForTest.take();
    defer saved.restore();
    cm.is_loading.store(false, .release);
    cm.url_len = 0; // no resume key: closing writes nothing
    pse_resume_key_len = 0;
    cm.page_count = 3;
    cm.current_page = 0;
    cm.pending_resume_page = 0;
    md_chapter_picker = true;
    try std.testing.expect(dismissReader());
    try std.testing.expect(!md_chapter_picker);
    try std.testing.expectEqual(@as(usize, 3), cm.page_count);
    try std.testing.expect(dismissReader());
    try std.testing.expectEqual(@as(usize, 0), cm.page_count);
    try std.testing.expect(!dismissReader());
}

test "Browse regression a remote reader's page is applied only to the comic it has open" {
    const cm = &state.app.comic;
    const saved = ReaderStateForTest.take();
    defer saved.restore();
    const route = "mangadex:801513ba-a712-498c-8f57-cae55b38cc92";
    @memcpy(cm.url_buf[0..route.len], route);
    cm.url_len = route.len;
    cm.is_loading.store(false, .release);
    cm.page_count = 10;
    cm.current_page = 0;
    cm.pending_resume_page = 0;
    cm.scroll_to_page = false;

    try std.testing.expect(!requestPage(10, route)); // past the end
    try std.testing.expect(!requestPage(2, "mangadex:801513ba-a712-498c-8f57-cae55b38cc92:1")); // another chapter
    try std.testing.expect(requestPage(2, route));
    resume_saved_page = 2; // keep this test off the database
    tickReadingPosition();
    try std.testing.expectEqual(@as(usize, 2), cm.current_page);
    try std.testing.expect(cm.scroll_to_page);

    // While the saved page is still waiting to be restored, it wins: a remote
    // page is dropped and page 0 is never written over the saved position.
    cm.pending_resume_page = 6;
    cm.current_page = 0;
    resume_saved_page = std.math.maxInt(usize);
    try std.testing.expectEqual(@as(usize, 6), readingPage());
    tickResume(true);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), resume_saved_page);
    try std.testing.expect(requestPage(1, route));
    tickReadingPosition();
    try std.testing.expectEqual(@as(usize, 6), cm.current_page);
    try std.testing.expectEqual(@as(usize, 0), cm.pending_resume_page);
}

test "Browse regression MangaDex receives one identifying User-Agent" {
    const io = @import("../core/io_global.zig");
    const native_http = @import("../core/http_std.zig");
    const agent = @import("../core/app_meta.zig").user_agent_with_url;
    workers.init();
    defer workers.finishShutdown();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io.io(), .{ .reuse_address = true });
    defer listener.deinit(io.io());
    const Fixture = struct {
        fn serve(server: *std.Io.net.Server) void {
            const socket = server.accept(io.io()) catch return;
            defer socket.close(io.io());
            var input: [4096]u8 = undefined;
            var reader = socket.reader(io.io(), &input);
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (!std.mem.startsWith(u8, line, "GET /manga ")) return;
            var agents: usize = 0;
            var identified = false;
            while (true) {
                const header = reader.interface.takeDelimiterInclusive('\n') catch return;
                if (std.mem.eql(u8, header, "\r\n")) break;
                const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
                if (!std.ascii.eqlIgnoreCase(header[0..colon], "user-agent")) continue;
                agents += 1;
                identified = std.mem.eql(u8, std.mem.trim(u8, header[colon + 1 ..], " \t\r\n"), agent);
            }
            var output: [1024]u8 = undefined;
            var writer = socket.writer(io.io(), &output);
            writer.interface.writeAll(if (agents == 1 and identified)
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            else
                "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch {};
        }
    };
    var fixture = try io.io().concurrent(Fixture.serve, .{&listener});
    defer _ = fixture.cancel(io.io());
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/manga", .{listener.socket.address.getPort()});
    var body: [32]u8 = undefined;
    var headers: [1024]u8 = undefined;
    const result = native_http.request(url, &body, &headers, .{
        .user_agent = pure.userAgentFor("https://api.mangadex.org/manga", agent),
        .timeout_secs = 2,
    });
    try std.testing.expectEqual(@as(u16, 200), result.status);
    try std.testing.expectEqualStrings("ok", result.body);
}

test "Comic catalog action copies rendered identity before result replacement" {
    const saved_count = sr_count;
    const saved_url = sr_urls[0];
    const saved_url_len = sr_url_lens[0];
    const saved_title = sr_titles[0];
    const saved_title_len = sr_title_lens[0];
    const saved_cover_len = sr_cover_url_lens[0];
    defer {
        sr_count = saved_count;
        sr_urls[0] = saved_url;
        sr_url_lens[0] = saved_url_len;
        sr_titles[0] = saved_title;
        sr_title_lens[0] = saved_title_len;
        sr_cover_url_lens[0] = saved_cover_len;
    }
    sr_count = 1;
    sr_cover_url_lens[0] = 0;
    @memcpy(sr_urls[0][0..6], "oldurl");
    sr_url_lens[0] = 6;
    @memcpy(sr_titles[0][0..8], "Old book");
    sr_title_lens[0] = 8;
    const rendered = ownedSearchRow(0).?;
    var snapshot: [1]OwnedSearchRow = undefined;
    try std.testing.expectEqual(@as(usize, 1), copySearchSnapshot(&snapshot));
    @memcpy(sr_urls[0][0..6], "newurl");
    @memcpy(sr_titles[0][0..8], "New book");
    try std.testing.expectEqualStrings("oldurl", rendered.url[0..rendered.url_len]);
    try std.testing.expectEqualStrings("Old book", rendered.title[0..rendered.title_len]);
    try std.testing.expectEqualStrings("oldurl", snapshot[0].url[0..snapshot[0].url_len]);
    try std.testing.expectEqualStrings("newurl", ownedSearchRow(0).?.url[0..6]);
}
