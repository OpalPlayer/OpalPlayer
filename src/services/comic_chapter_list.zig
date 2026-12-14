//! The open series' chapter list, shared by every source that can list one.
//!
//! A loader parses the series page into a Builder, picks the chapter to open
//! (the requested one, else the first of the reading chain), and publishes.
//! Publishing sets the reader's next/previous chapter from the reading chain
//! (comic_chapters_pure): one release per number, extras kept out, gaps known.
//! The chapter drawer, the toolbar and the web reader read the published list.
//! Publishing also loads what was read of the series (comic_library), so rows
//! carry read marks and the list knows which chapter to continue with.
const std = @import("std");
const library = @import("comic_library.zig");
const state = @import("../core/state.zig");
const alloc = @import("../core/alloc.zig").allocator;
const io = @import("../core/io_global.zig");
const chapters = @import("comic_chapters_pure.zig");

pub const MAX_ROWS = 4000;
/// A series page stays good for stepping chapter to chapter this long; after
/// that the next chapter load fetches the list again (new releases appear).
pub const CACHE_MS: i64 = 10 * 60 * 1000;

pub const Row = struct {
    key: [384]u8 = undefined,
    key_len: u16 = 0,
    title: [160]u8 = undefined,
    title_len: u8 = 0,
    group: [64]u8 = undefined,
    group_len: u8 = 0,
    number: ?u32 = null,
    volume: ?u32 = null,
    kind: chapters.Kind = .chapter,
    locked: bool = false,

    pub fn keySlice(self: *const Row) []const u8 {
        return self.key[0..self.key_len];
    }
    pub fn titleSlice(self: *const Row) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn groupSlice(self: *const Row) []const u8 {
        return self.group[0..self.group_len];
    }
    fn release(self: *const Row) chapters.Release {
        return .{ .number = self.number, .volume = self.volume, .kind = self.kind, .group = self.groupSlice(), .locked = self.locked };
    }
};

fn copyInto(dst: []u8, src: []const u8) usize {
    // Never split a UTF-8 sequence when a title is too long for its field.
    var n = @min(dst.len, src.len);
    while (n > 0 and n < src.len and (src[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

pub const Entry = struct {
    /// Chapter identity on the source (a link path, an id). Required.
    key: []const u8,
    title: []const u8,
    group: []const u8 = "",
    locked: bool = false,
    /// The source's own chapter number ("21.5"), when it gives one; otherwise
    /// the number is read from the title.
    number: ?[]const u8 = null,
};

pub const Builder = struct {
    rows: std.ArrayListUnmanaged(Row) = .empty,

    pub fn deinit(self: *Builder) void {
        self.rows.deinit(alloc);
    }

    pub fn len(self: *const Builder) usize {
        return self.rows.items.len;
    }

    pub fn add(self: *Builder, entry: Entry) void {
        if (entry.key.len == 0 or entry.key.len > 384 or self.rows.items.len >= MAX_ROWS) return;
        var row: Row = .{};
        row.key_len = @intCast(copyInto(&row.key, entry.key));
        // Scraped names keep the page's layout ("Chapter\t\t\t1"): one space
        // between words, as the header and the drawer show them.
        var title_buf: [256]u8 = undefined;
        const title = chapters.collapseSpace(entry.title, &title_buf);
        row.title_len = @intCast(copyInto(&row.title, title));
        row.group_len = @intCast(copyInto(&row.group, entry.group));
        row.locked = entry.locked;
        const parsed = chapters.parseName(title);
        row.kind = parsed.kind;
        row.volume = parsed.volume;
        row.number = parsed.number;
        if (entry.number) |text| if (chapters.parseNumber(text)) |n| {
            row.number = n;
        };
        self.rows.append(alloc, row) catch {};
    }

    /// The row to open: the chapter named by `requested`, else the first
    /// readable chapter of the reading chain (a series card reads from the
    /// start), else the first row the source listed.
    pub fn pick(self: *const Builder, requested: ?[]const u8) ?usize {
        const rows = self.rows.items;
        if (rows.len == 0) return null;
        if (requested) |key| {
            for (rows, 0..) |*r, i| if (std.mem.eql(u8, r.keySlice(), key)) return i;
            return null;
        }
        const order = chainFor(rows, "") orelse return 0;
        defer alloc.free(order.storage);
        // "Find elsewhere": the chapter the search was for, when this source has it.
        const wanted = wanted_active.load(.acquire);
        if (wanted != 0) for (order.chain) |i| if (rows[i].number == wanted - 1 and !rows[i].locked) return i;
        for (order.chain) |i| if (!rows[i].locked) return i;
        return if (order.chain.len > 0) order.chain[0] else 0;
    }
};

const Chain = struct { storage: []usize, chain: []usize };

/// The chapter number (+1; 0: none) the load in progress opens when its route
/// names no chapter: set per load by comics.loadComicIssue, from a "find
/// elsewhere" search.
var wanted_active = std.atomic.Value(u32).init(0);

pub fn armWanted(number_plus_one: u32) void {
    wanted_active.store(number_plus_one, .release);
}

/// A series route names its first chapter. When a load of one opened another
/// (a "find elsewhere" chapter, or a locked first chapter), the reader's route
/// names the chapter open, so resume, marks and next/previous follow it.
/// Loader thread, before pages are staged, as western.zig does.
fn nameOpenChapter(series: []const u8, key: []const u8) void {
    const cm = &state.app.comic;
    if (!std.mem.eql(u8, cm.url_buf[0..cm.url_len], series)) return;
    var buf: [512]u8 = undefined;
    const route = chapters.buildRoute(&buf, series, key) orelse return;
    if (route.len > cm.url_buf.len) return;
    @memcpy(cm.url_buf[0..route.len], route);
    cm.url_len = route.len;
    @import("comics.zig").armResumeForCurrent();
}

fn chainFor(rows: []const Row, preferred_group: []const u8) ?Chain {
    const releases = alloc.alloc(chapters.Release, rows.len) catch return null;
    defer alloc.free(releases);
    for (rows, releases) |*r, *out| out.* = r.release();
    const storage = alloc.alloc(usize, rows.len) catch return null;
    return .{ .storage = storage, .chain = chapters.readingChain(releases, preferred_group, storage) };
}

/// Series name for the header, remembered per series route: the first chapter
/// of a series takes it from the card title (or the series page), and every
/// later chapter of that series reuses it, so names never stack.
var title_route: [512]u8 = undefined;
var title_route_len: usize = 0;
var title_series: [256]u8 = undefined;
var title_series_len: usize = 0;
/// The header this file last wrote: the same text again means nothing new
/// was staged since, so it is not a series name.
var title_written: [256]u8 = undefined;
var title_written_len: usize = 0;

/// The reader header becomes "<series> · <chapter>", or the chapter name
/// alone when the series has no name (a pasted route). Loader thread, like
/// the other title writes during a load.
pub fn setReaderTitle(series_route: []const u8, chapter_title: []const u8) void {
    if (chapter_title.len == 0) return;
    const cm = &state.app.comic;
    var series_buf_local: [256]u8 = undefined;
    var series: []const u8 = undefined;
    {
        mutex.lock();
        defer mutex.unlock();
        const existing_header = cm.title[0..cm.title_len];
        const same_route = title_route_len > 0 and std.mem.eql(u8, title_route[0..title_route_len], series_route);
        // A cached empty name (the series first opened from a pasted route)
        // gives way to one staged later, by a card or the series page.
        const staged_since = existing_header.len > 0 and !std.mem.eql(u8, existing_header, title_written[0..title_written_len]);
        if (same_route and (title_series_len > 0 or !staged_since)) {
            series = series_buf_local[0..copyInto(&series_buf_local, title_series[0..title_series_len])];
        } else {
            const existing = cm.title[0..cm.title_len];
            series = series_buf_local[0..copyInto(&series_buf_local, existing[0 .. std.mem.indexOf(u8, existing, " · ") orelse existing.len])];
            if (series_route.len <= title_route.len) {
                @memcpy(title_route[0..series_route.len], series_route);
                title_route_len = series_route.len;
                title_series_len = copyInto(&title_series, series);
            }
        }
    }
    if (series.len == 0) {
        // Nothing staged a name (the shelf's Continue, a restored session):
        // the one the library saved for this series, if any.
        series = library.seriesTitle(series_route, &series_buf_local);
        if (series.len > 0) {
            mutex.lock();
            defer mutex.unlock();
            if (title_route_len == series_route.len and std.mem.eql(u8, title_route[0..title_route_len], series_route))
                title_series_len = copyInto(&title_series, series);
        }
    }
    var buf: [256]u8 = undefined;
    const text = if (series.len > 0 and !std.mem.eql(u8, series, chapter_title))
        std.fmt.bufPrint(&buf, "{s} · {s}", .{ series, chapter_title }) catch chapter_title
    else
        chapter_title;
    cm.title_len = copyInto(&cm.title, text);
    mutex.lock();
    defer mutex.unlock();
    title_written_len = copyInto(&title_written, cm.title[0..cm.title_len]);
}

// ── The published list (one series at a time) ──

var mutex: @import("../core/sync.zig").Mutex = .{};
var published_rows: []Row = &.{};
/// The reading chain over `published_rows` (indices), and the drawer order:
/// the chain, then extras, annuals and one-shots in the source's order.
var published_chain: []usize = &.{};
var published_display: []usize = &.{};
/// Read state per published row (same index). A chapter read in another
/// group's copy counts for every copy of that number.
var published_reads: []library.ChapterRead = &.{};
var series_buf: [512]u8 = undefined;
var series_len: usize = 0;
var open_row: ?usize = null;
var published_ms: i64 = 0;

fn freeLocked() void {
    alloc.free(published_rows);
    alloc.free(published_chain);
    alloc.free(published_display);
    alloc.free(published_reads);
    published_rows = &.{};
    published_chain = &.{};
    published_display = &.{};
    published_reads = &.{};
    series_len = 0;
    open_row = null;
    published_summary = .{};
}

pub fn clear() void {
    mutex.lock();
    defer mutex.unlock();
    freeLocked();
}

fn sameSeriesLocked(series: []const u8) bool {
    return series_len > 0 and std.mem.eql(u8, series_buf[0..series_len], series);
}

/// Route of row `i`: the bare series route for the first chapter of the
/// chain, `<series>#ch=<key>` for every other row.
fn routeLocked(i: usize, out: []u8) ?[]const u8 {
    const series = series_buf[0..series_len];
    if (published_chain.len > 0 and published_chain[0] == i) return chapters.buildRoute(out, series, null);
    return chapters.buildRoute(out, series, published_rows[i].keySlice());
}

/// Save the source's chapter count, newest number and chain numbers, for the
/// Reading shelf's "new chapters".
fn noteListing(series: []const u8, rows: []const Row, chain: []const usize) void {
    const releases = alloc.alloc(chapters.Release, rows.len) catch return;
    defer alloc.free(releases);
    for (rows, releases) |*r, *out| out.* = r.release();
    const encoded = alloc.alloc(u8, chain.len * 4) catch return;
    defer alloc.free(encoded);
    library.noteListed(series, chain.len, chapters.latest(releases, chain), chapters.encodeChainNumbers(releases, chain, encoded));
}

/// Record a series' list fetched in the background (the Reading shelf's
/// refresh) without touching the list the reader has open. Frees `builder`.
pub fn noteRefreshed(builder: *Builder, series: []const u8) void {
    defer builder.deinit();
    if (builder.rows.items.len == 0) return;
    const order = chainFor(builder.rows.items, "") orelse return;
    defer alloc.free(order.storage);
    noteListing(series, builder.rows.items, order.chain);
}

/// Take over `builder`'s rows as the list for `series`, with row `open` being
/// read. Sets the reader's next/previous chapter routes (a chapter with no
/// neighbour clears them). Call from the loader, before pages are staged.
pub fn publish(builder: *Builder, series: []const u8, open: usize) void {
    if (series.len > series_buf.len or open >= builder.rows.items.len) {
        builder.deinit();
        return;
    }
    const owned = builder.rows.toOwnedSlice(alloc) catch {
        builder.deinit();
        return;
    };
    builder.* = .{};
    const preferred = owned[open].groupSlice();
    const order = chainFor(owned, preferred) orelse {
        alloc.free(owned);
        return;
    };
    const kept_chain = alloc.dupe(usize, order.chain) catch {
        alloc.free(order.storage);
        alloc.free(owned);
        return;
    };
    alloc.free(order.storage);
    var shown = std.ArrayListUnmanaged(usize).empty;
    shown.appendSlice(alloc, kept_chain) catch {};
    for (owned, 0..) |*r, i| {
        // Numbered chapters are in the chain or are another group's copy of
        // one that is; notices hold no story.
        if (r.kind == .notice or (r.kind == .chapter and r.number != null)) continue;
        if (std.mem.indexOfScalar(usize, kept_chain, i) != null) continue;
        shown.append(alloc, i) catch {};
    }
    const shown_slice: []usize = shown.toOwnedSlice(alloc) catch blk: {
        shown.deinit(alloc);
        break :blk &.{};
    };
    const reads = readsFor(series, owned);
    noteListing(series, owned, kept_chain);
    if (kept_chain.len > 0 and kept_chain[0] != open) nameOpenChapter(series, owned[open].keySlice());

    mutex.lock();
    defer mutex.unlock();
    freeLocked();
    published_rows = owned;
    published_chain = kept_chain;
    published_display = shown_slice;
    published_reads = reads;
    @memcpy(series_buf[0..series.len], series);
    series_len = series.len;
    open_row = open;
    published_ms = io.milliTimestamp();
    setNeighboursLocked();
    published_summary = computeSummaryLocked();
}

/// Read state for each of `rows`, from the saved reads of `series`. Rows with
/// the same chapter number share the furthest state any copy reached.
fn readsFor(series: []const u8, rows: []const Row) []library.ChapterRead {
    const out = alloc.alloc(library.ChapterRead, rows.len) catch return &.{};
    @memset(out, .{});
    const saved = library.loadReads(series);
    defer library.freeReads(saved);
    if (saved.len == 0) return out;
    var by_key = std.StringHashMapUnmanaged(library.ChapterRead).empty;
    defer by_key.deinit(alloc);
    for (saved) |s| by_key.put(alloc, s.key, s.read) catch {};
    var by_number = std.AutoHashMapUnmanaged(u32, library.ChapterRead).empty;
    defer by_number.deinit(alloc);
    for (rows, out) |*r, *o| {
        const read = by_key.get(r.keySlice()) orelse continue;
        o.* = read;
        if (r.number) |n| {
            const gop = by_number.getOrPut(alloc, n) catch continue;
            if (!gop.found_existing or further(read, gop.value_ptr.*)) gop.value_ptr.* = read;
        }
    }
    for (rows, out) |*r, *o| {
        if (r.kind != .chapter) continue;
        const n = r.number orelse continue;
        if (by_number.get(n)) |shared| if (further(shared, o.*)) {
            o.* = shared;
        };
    }
    return out;
}

fn further(a: library.ChapterRead, b: library.ChapterRead) bool {
    if (@backingInt(a.mark) != @backingInt(b.mark)) return @backingInt(a.mark) > @backingInt(b.mark);
    return a.read_ms > b.read_ms;
}

fn readAtLocked(i: usize) library.ChapterRead {
    return if (i < published_reads.len) published_reads[i] else .{};
}

fn setNeighboursLocked() void {
    const cm = &state.app.comic;
    cm.next_url_len = 0;
    cm.prev_url_len = 0;
    const open = open_row orelse return;
    const number = published_rows[open].number orelse return;
    if (published_rows[open].kind != .chapter and published_rows[open].kind != .volume) return;
    const releases = alloc.alloc(chapters.Release, published_rows.len) catch return;
    defer alloc.free(releases);
    for (published_rows, releases) |*r, *out| out.* = r.release();
    if (chapters.neighbor(releases, published_chain, number, true)) |next| {
        if (routeLocked(next, &cm.next_url)) |route| cm.next_url_len = route.len;
    }
    if (chapters.neighbor(releases, published_chain, number, false)) |prev| {
        if (routeLocked(prev, &cm.prev_url)) |route| cm.prev_url_len = route.len;
    }
}

/// A recent list for `series` as a new Builder, so stepping to the next
/// chapter does not fetch (and parse) the whole series page again.
pub fn cached(series: []const u8) ?Builder {
    mutex.lock();
    defer mutex.unlock();
    if (!sameSeriesLocked(series) or published_rows.len == 0) return null;
    if (io.milliTimestamp() - published_ms > CACHE_MS) return null;
    var b: Builder = .{};
    b.rows.appendSlice(alloc, published_rows) catch return null;
    return b;
}

/// True when the published list belongs to the series `route` is part of.
pub fn covers(route: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    return sameSeriesLocked(chapters.splitRoute(route).series) and published_display.len > 0;
}

/// Rows the drawer shows (reading order, then extras).
pub fn displayCount() usize {
    mutex.lock();
    defer mutex.unlock();
    return published_display.len;
}

pub const View = struct {
    route: [512]u8 = undefined,
    route_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    selected: bool = false,
    locked: bool = false,
    read: library.ChapterRead = .{},
};

/// Drawer row `i` (reading order, then extras), copied out under the lock.
pub fn view(i: usize, out: *View) bool {
    mutex.lock();
    defer mutex.unlock();
    if (i >= published_display.len) return false;
    const r = published_display[i];
    out.* = .{ .selected = open_row == r, .locked = published_rows[r].locked, .read = readAtLocked(r) };
    const route = routeLocked(r, &out.route) orelse return false;
    out.route_len = route.len;
    out.title_len = copyInto(&out.title, published_rows[r].titleSlice());
    return true;
}

pub const Summary = struct {
    /// Position of the open chapter in the reading published_chain (1-based) and its length.
    position: ?usize = null,
    total: usize = 0,
    latest: ?u32 = null,
    missing: u32 = 0,
    /// Chapters of the reading chain read to the end.
    read: usize = 0,
};

/// Totals for the published list, kept current by publish and markOpen so the
/// toolbar can show them every frame without walking the list.
pub fn summary() Summary {
    mutex.lock();
    defer mutex.unlock();
    return published_summary;
}

var published_summary: Summary = .{};

fn computeSummaryLocked() Summary {
    var s: Summary = .{ .total = published_chain.len };
    if (published_rows.len == 0) return s;
    const releases = alloc.alloc(chapters.Release, published_rows.len) catch return s;
    defer alloc.free(releases);
    for (published_rows, releases) |*r, *out| out.* = r.release();
    if (open_row) |open| if (published_rows[open].number) |n| {
        if (chapters.chainPosition(releases, published_chain, n)) |p| s.position = p + 1;
    };
    s.latest = chapters.latest(releases, published_chain);
    for (published_chain) |i| {
        if (readAtLocked(i).mark == .finished) s.read += 1;
    }
    var gap_buf: [64]chapters.Gap = undefined;
    s.missing = chapters.missingCount(chapters.gaps(releases, published_chain, &gap_buf));
    return s;
}

pub const EndOfChapter = struct {
    title: [160]u8 = undefined,
    title_len: usize = 0,
    /// The chapter after this one in reading order, when there is one.
    next_title: [160]u8 = undefined,
    next_title_len: usize = 0,
    has_next: bool = false,
    /// Whole chapters the source skips before the next one.
    gap: ?chapters.Gap = null,

    pub fn titleSlice(self: *const EndOfChapter) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn nextTitleSlice(self: *const EndOfChapter) []const u8 {
        return self.next_title[0..self.next_title_len];
    }
};

/// What the end of the open chapter leads to: the next chapter's name and any
/// chapters this source skips before it. False when `route` is not the open
/// chapter of the published series.
pub fn endOfChapter(route: []const u8, out: *EndOfChapter) bool {
    mutex.lock();
    defer mutex.unlock();
    if (!sameSeriesLocked(chapters.splitRoute(route).series)) return false;
    const open = open_row orelse return false;
    out.* = .{};
    out.title_len = copyInto(&out.title, published_rows[open].titleSlice());
    const number = published_rows[open].number orelse return true;
    if (published_rows[open].kind != .chapter and published_rows[open].kind != .volume) return true;
    const releases = alloc.alloc(chapters.Release, published_rows.len) catch return true;
    defer alloc.free(releases);
    for (published_rows, releases) |*r, *rel| rel.* = r.release();
    const next = chapters.neighbor(releases, published_chain, number, true) orelse return true;
    out.has_next = true;
    out.next_title_len = copyInto(&out.next_title, published_rows[next].titleSlice());
    if (published_rows[next].number) |next_number| out.gap = chapters.gapBetween(number, next_number);
    return true;
}

/// The chapter to continue the series with: the one read last if it was left
/// part-way, else the chapter after it in the reading chain; with nothing
/// read, the first chapter. Writes its route into `out`.
pub fn continueRoute(out: []u8) ?[]const u8 {
    mutex.lock();
    defer mutex.unlock();
    if (published_chain.len == 0) return null;
    var last: ?usize = null; // position in the chain
    for (published_chain, 0..) |row, pos| {
        const read = readAtLocked(row);
        if (read.mark == .unread) continue;
        if (last == null or read.read_ms > readAtLocked(published_chain[last.?]).read_ms) last = pos;
    }
    var pos = last orelse 0;
    if (last != null and readAtLocked(published_chain[pos]).mark == .finished) {
        // The next readable chapter after the one finished; at the newest, stay.
        var next = pos + 1;
        while (next < published_chain.len and published_rows[published_chain[next]].locked) next += 1;
        if (next < published_chain.len) pos = next;
    }
    return routeLocked(published_chain[pos], out);
}

pub const OpenChapter = struct {
    series: [512]u8 = undefined,
    series_len: usize = 0,
    key: [384]u8 = undefined,
    key_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    number: ?u32 = null,

    pub fn seriesSlice(self: *const OpenChapter) []const u8 {
        return self.series[0..self.series_len];
    }
    pub fn keySlice(self: *const OpenChapter) []const u8 {
        return self.key[0..self.key_len];
    }
    pub fn titleSlice(self: *const OpenChapter) []const u8 {
        return self.title[0..self.title_len];
    }
};

/// The chapter open in the reader when `route` belongs to the published
/// series: its series route, key and title, copied out under the lock.
pub fn openChapter(route: []const u8, out: *OpenChapter) bool {
    mutex.lock();
    defer mutex.unlock();
    if (!sameSeriesLocked(chapters.splitRoute(route).series)) return false;
    const open = open_row orelse return false;
    const row = &published_rows[open];
    out.series_len = series_len;
    @memcpy(out.series[0..series_len], series_buf[0..series_len]);
    out.key_len = row.key_len;
    @memcpy(out.key[0..row.key_len], row.keySlice());
    out.title_len = row.title_len;
    @memcpy(out.title[0..row.title_len], row.titleSlice());
    out.number = if (row.kind == .chapter) row.number else null;
    return true;
}

/// The series name the reader header uses for `series_route`, or "".
pub fn seriesName(series_route: []const u8, out: []u8) []const u8 {
    mutex.lock();
    defer mutex.unlock();
    if (title_route_len == 0 or !std.mem.eql(u8, title_route[0..title_route_len], series_route)) return "";
    return out[0..copyInto(out, title_series[0..title_series_len])];
}

/// Record the reader's page in the open chapter, so the drawer's marks follow
/// reading without loading the series' reads again. Every copy of the chapter
/// number gets it, as when the list was published.
pub fn markOpen(page: usize, pages: usize) void {
    mutex.lock();
    defer mutex.unlock();
    const open = open_row orelse return;
    if (open >= published_reads.len) return;
    const finished = library.isFinished(page, pages);
    const was = published_reads[open];
    const read: library.ChapterRead = .{
        .mark = if (finished or was.mark == .finished) .finished else .started,
        .page = @intCast(@min(page, std.math.maxInt(u32))),
        .pages = @intCast(@min(pages, std.math.maxInt(u32))),
        .read_ms = io.milliTimestamp(),
    };
    const number = published_rows[open].number;
    for (published_rows, published_reads, 0..) |*r, *o, i| {
        const same = i == open or (number != null and r.kind == .chapter and r.number == number);
        if (same) o.* = read;
    }
    published_summary = computeSummaryLocked();
}

// ── tests ──

const t = std.testing;

fn resetForTest() void {
    clear();
    state.app.comic.next_url_len = 0;
    state.app.comic.prev_url_len = 0;
}

test "Browse regression chapter list opens the first chapter and links neighbours by number" {
    defer resetForTest();
    var b: Builder = .{};
    // Newest first, as series pages list them, with a .5 extra and a repost.
    b.add(.{ .key = "/s/ch-3/", .title = "Chapter 3" });
    b.add(.{ .key = "/s/ch-2-5/", .title = "Chapter 2.5" });
    b.add(.{ .key = "/s/ch-2/", .title = "Chapter 2" });
    b.add(.{ .key = "/s/ch-2-b/", .title = "Chapter 2", .group = "Other" });
    b.add(.{ .key = "/s/ch-1/", .title = "Chapter 1" });
    b.add(.{ .key = "/s/notice/", .title = "Hiatus notice" });
    const first = b.pick(null).?;
    try t.expectEqualStrings("/s/ch-1/", b.rows.items[first].keySlice());
    try t.expectEqual(@as(?usize, null), b.pick("/s/missing/"));
    const two = b.pick("/s/ch-2/").?;

    publish(&b, "madara:https://x.test/s/", two);
    const cm = &state.app.comic;
    try t.expectEqualStrings("madara:https://x.test/s/#ch=/s/ch-2-5/", cm.next_url[0..cm.next_url_len]);
    // Chapter 1 is the start of the chain: its route is the bare series route.
    try t.expectEqualStrings("madara:https://x.test/s/", cm.prev_url[0..cm.prev_url_len]);
    try t.expect(covers("madara:https://x.test/s/#ch=/s/ch-3/"));
    try t.expect(!covers("madara:https://x.test/other/"));

    // Drawer: reading order, one release per chapter, no notices.
    var v: View = .{};
    var titles: [8][]const u8 = undefined;
    var n: usize = 0;
    var bufs: [8]View = undefined;
    while (view(n, &v)) : (n += 1) {
        bufs[n] = v;
        titles[n] = bufs[n].title[0..bufs[n].title_len];
    }
    try t.expectEqual(@as(usize, 4), n);
    try t.expectEqualStrings("Chapter 1", titles[0]);
    try t.expectEqualStrings("Chapter 2.5", titles[2]);
    try t.expect(bufs[1].selected);

    const s = summary();
    try t.expectEqual(@as(?usize, 2), s.position);
    try t.expectEqual(@as(usize, 4), s.total);
    try t.expectEqual(@as(u32, 0), s.missing);

    // Stepping on reuses the list instead of fetching the series page again.
    var again = cached("madara:https://x.test/s/").?;
    defer again.deinit();
    try t.expectEqual(@as(usize, 6), again.len());
    try t.expect(cached("madara:https://x.test/other/") == null);
}

test "Browse regression chapter list leaves next empty at the newest chapter and reports gaps" {
    defer resetForTest();
    var b: Builder = .{};
    b.add(.{ .key = "9", .title = "Ch. 9", .number = "9" });
    b.add(.{ .key = "5", .title = "Ch. 5" });
    b.add(.{ .key = "4", .title = "Ch. 4" });
    publish(&b, "suwayomi:7", b.pick("9").?);
    const cm = &state.app.comic;
    try t.expectEqual(@as(usize, 0), cm.next_url_len);
    try t.expectEqualStrings("suwayomi:7#ch=5", cm.prev_url[0..cm.prev_url_len]);
    const s = summary();
    // 1-3 and 6-8 are not on this source.
    try t.expectEqual(@as(u32, 6), s.missing);
    try t.expectEqual(@as(?u32, 9000), s.latest);
}

test "Browse regression chapter list marks read chapters and continues after the last one finished" {
    defer resetForTest();
    var b: Builder = .{};
    b.add(.{ .key = "/s/ch-3/", .title = "Chapter 3" });
    b.add(.{ .key = "/s/ch-2/", .title = "Chapter 2" });
    b.add(.{ .key = "/s/ch-2-b/", .title = "Chapter 2", .group = "Other" });
    b.add(.{ .key = "/s/ch-1/", .title = "Chapter 1" });
    publish(&b, "madara:https://x.test/s/", b.pick("/s/ch-2/").?);
    var route: [512]u8 = undefined;
    // Nothing read: continue from the first chapter (its bare series route).
    try t.expectEqualStrings("madara:https://x.test/s/", continueRoute(&route).?);

    // Part-way through chapter 2: it is the one to continue.
    markOpen(3, 20);
    try t.expectEqualStrings("madara:https://x.test/s/#ch=/s/ch-2/", continueRoute(&route).?);
    var v: View = .{};
    try t.expect(view(1, &v));
    try t.expectEqual(library.Mark.started, v.read.mark);
    try t.expectEqual(@as(u32, 3), v.read.page);
    try t.expectEqual(@as(usize, 0), summary().read);

    // Its last page finishes it, and the next chapter is the one to continue.
    markOpen(19, 20);
    try t.expectEqualStrings("madara:https://x.test/s/#ch=/s/ch-3/", continueRoute(&route).?);
    try t.expectEqual(@as(usize, 1), summary().read);
    // Paging back does not unfinish it.
    markOpen(4, 20);
    try t.expect(view(1, &v));
    try t.expectEqual(library.Mark.finished, v.read.mark);

    var open: OpenChapter = .{};
    try t.expect(openChapter("madara:https://x.test/s/#ch=/s/ch-2/", &open));
    try t.expectEqualStrings("madara:https://x.test/s/", open.seriesSlice());
    try t.expectEqualStrings("/s/ch-2/", open.keySlice());
    try t.expect(!openChapter("madara:https://x.test/other/", &open));
}

test "Browse regression chapter list end of a chapter names the next one and the chapters skipped" {
    defer resetForTest();
    var b: Builder = .{};
    b.add(.{ .key = "9", .title = "Ch. 9 · Rain", .number = "9" });
    b.add(.{ .key = "5", .title = "Ch. 5" });
    b.add(.{ .key = "4", .title = "Ch. 4" });
    publish(&b, "suwayomi:7", b.pick("5").?);
    var end: EndOfChapter = .{};
    try t.expect(endOfChapter("suwayomi:7#ch=5", &end));
    try t.expectEqualStrings("Ch. 5", end.titleSlice());
    try t.expect(end.has_next);
    try t.expectEqualStrings("Ch. 9 · Rain", end.nextTitleSlice());
    try t.expectEqual(@as(?chapters.Gap, .{ .from = 6, .to = 8 }), end.gap);
    try t.expect(!endOfChapter("suwayomi:8", &end));

    var again = cached("suwayomi:7").?;
    publish(&again, "suwayomi:7", again.pick("9").?);
    try t.expect(endOfChapter("suwayomi:7#ch=9", &end));
    try t.expect(!end.has_next);
}

test "Browse regression chapter list titles keep one series name across chapters" {
    const cm = &state.app.comic;
    const saved = .{ cm.title, cm.title_len };
    defer {
        cm.title = saved[0];
        cm.title_len = saved[1];
        title_route_len = 0;
    }
    const card = "Berserk";
    @memcpy(cm.title[0..card.len], card);
    cm.title_len = card.len;
    setReaderTitle("madara:https://x.test/berserk/", "Chapter 1");
    try t.expectEqualStrings("Berserk · Chapter 1", cm.title[0..cm.title_len]);
    setReaderTitle("madara:https://x.test/berserk/", "Chapter 2");
    try t.expectEqualStrings("Berserk · Chapter 2", cm.title[0..cm.title_len]);

    // A pasted route with no series name: chapters never become the series.
    cm.title_len = 0;
    setReaderTitle("suwayomi:7", "Chapter 1");
    try t.expectEqualStrings("Chapter 1", cm.title[0..cm.title_len]);
    setReaderTitle("suwayomi:7", "Chapter 2");
    try t.expectEqualStrings("Chapter 2", cm.title[0..cm.title_len]);
    // The same series picked later from a card: its name is taken.
    const named = "Grand Blue";
    @memcpy(cm.title[0..named.len], named);
    cm.title_len = named.len;
    setReaderTitle("suwayomi:7", "Chapter 3");
    try t.expectEqualStrings("Grand Blue · Chapter 3", cm.title[0..cm.title_len]);
    var name_buf: [64]u8 = undefined;
    try t.expectEqualStrings("Grand Blue", seriesName("suwayomi:7", &name_buf));
}
