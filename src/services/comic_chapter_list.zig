//! The open series' chapter list, shared by every source that can list one.
//!
//! A loader parses the series page into a Builder, picks the chapter to open
//! (the requested one, else the first of the reading chain), and publishes.
//! Publishing sets the reader's next/previous chapter from the reading chain
//! (comic_chapters_pure): one release per number, extras kept out, gaps known.
//! The chapter drawer, the toolbar and the web reader read the published list.
const std = @import("std");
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
        row.title_len = @intCast(copyInto(&row.title, entry.title));
        row.group_len = @intCast(copyInto(&row.group, entry.group));
        row.locked = entry.locked;
        const parsed = chapters.parseName(entry.title);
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
        for (order.chain) |i| if (!rows[i].locked) return i;
        return if (order.chain.len > 0) order.chain[0] else 0;
    }
};

const Chain = struct { storage: []usize, chain: []usize };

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
        if (title_route_len > 0 and std.mem.eql(u8, title_route[0..title_route_len], series_route)) {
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
    var buf: [256]u8 = undefined;
    const text = if (series.len > 0 and !std.mem.eql(u8, series, chapter_title))
        std.fmt.bufPrint(&buf, "{s} · {s}", .{ series, chapter_title }) catch chapter_title
    else
        chapter_title;
    cm.title_len = copyInto(&cm.title, text);
}

// ── The published list (one series at a time) ──

var mutex: @import("../core/sync.zig").Mutex = .{};
var published_rows: []Row = &.{};
/// The reading chain over `published_rows` (indices), and the drawer order:
/// the chain, then extras, annuals and one-shots in the source's order.
var published_chain: []usize = &.{};
var published_display: []usize = &.{};
var series_buf: [512]u8 = undefined;
var series_len: usize = 0;
var open_row: ?usize = null;
var published_ms: i64 = 0;

fn freeLocked() void {
    alloc.free(published_rows);
    alloc.free(published_chain);
    alloc.free(published_display);
    published_rows = &.{};
    published_chain = &.{};
    published_display = &.{};
    series_len = 0;
    open_row = null;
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

    mutex.lock();
    defer mutex.unlock();
    freeLocked();
    published_rows = owned;
    published_chain = kept_chain;
    published_display = shown_slice;
    @memcpy(series_buf[0..series.len], series);
    series_len = series.len;
    open_row = open;
    published_ms = io.milliTimestamp();
    setNeighboursLocked();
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

pub const View = struct {
    route: [512]u8 = undefined,
    route_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    selected: bool = false,
    locked: bool = false,
};

/// Drawer row `i` (reading order, then extras), copied out under the lock.
pub fn view(i: usize, out: *View) bool {
    mutex.lock();
    defer mutex.unlock();
    if (i >= published_display.len) return false;
    const r = published_display[i];
    out.* = .{ .selected = open_row == r, .locked = published_rows[r].locked };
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
};

pub fn summary() Summary {
    mutex.lock();
    defer mutex.unlock();
    var s: Summary = .{ .total = published_chain.len };
    if (published_rows.len == 0) return s;
    const releases = alloc.alloc(chapters.Release, published_rows.len) catch return s;
    defer alloc.free(releases);
    for (published_rows, releases) |*r, *out| out.* = r.release();
    if (open_row) |open| if (published_rows[open].number) |n| {
        if (chapters.chainPosition(releases, published_chain, n)) |p| s.position = p + 1;
    };
    s.latest = chapters.latest(releases, published_chain);
    var gap_buf: [64]chapters.Gap = undefined;
    s.missing = chapters.missingCount(chapters.gaps(releases, published_chain, &gap_buf));
    return s;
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
}
