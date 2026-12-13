//! Saved comic series and what has been read of them, per chapter.
//!
//! `comic_series` holds one row per series route (`madara:https://…`,
//! `mangadex:<id>`, `heancms:<slug>`, …): its name and cover, how many
//! chapters its source lists and the newest number, and the chapter read last.
//! `comic_chapter_reads` holds one row per chapter opened: the page reached,
//! the chapter's page count, and whether it was read to the end.
//!
//! The chapter list (comic_chapter_list) loads a series' rows when it
//! publishes, so the drawer and the web reader can mark read chapters and
//! offer the one to continue. Writes come from the reader's debounced page
//! saves; the shared connection is FULLMUTEX, so any thread may call in.
const std = @import("std");
const db = @import("../core/db.zig");
const io = @import("../core/io_global.zig");
const logs = @import("../core/logs.zig");
const alloc = @import("../core/alloc.zig").allocator;

var tables_ready = std.atomic.Value(bool).init(false);

fn ensureTables() bool {
    if (tables_ready.load(.acquire)) return true;
    if (db.get() == null) return false;
    db.exec(
        "CREATE TABLE IF NOT EXISTS comic_series(" ++
            "route TEXT PRIMARY KEY," ++
            "title TEXT NOT NULL DEFAULT ''," ++
            "cover TEXT NOT NULL DEFAULT ''," ++
            "chapter_count INTEGER NOT NULL DEFAULT 0," ++
            // comic_chapters_pure numbers: chapter × 1000 (21.5 → 21500).
            "latest_number INTEGER," ++
            "last_chapter TEXT NOT NULL DEFAULT ''," ++
            "last_chapter_title TEXT NOT NULL DEFAULT ''," ++
            "last_read_ms INTEGER NOT NULL DEFAULT 0," ++
            "listed_ms INTEGER NOT NULL DEFAULT 0," ++
            "last_route TEXT NOT NULL DEFAULT ''," ++
            "last_number INTEGER)",
    );
    // Tables from before these columns existed (a duplicate column is benign).
    db.exec("ALTER TABLE comic_series ADD COLUMN last_route TEXT NOT NULL DEFAULT ''");
    db.exec("ALTER TABLE comic_series ADD COLUMN last_number INTEGER");
    db.exec(
        "CREATE TABLE IF NOT EXISTS comic_chapter_reads(" ++
            "series TEXT NOT NULL," ++
            "chapter TEXT NOT NULL," ++
            "page INTEGER NOT NULL DEFAULT 0," ++
            "pages INTEGER NOT NULL DEFAULT 0," ++
            "finished INTEGER NOT NULL DEFAULT 0," ++
            "read_ms INTEGER NOT NULL DEFAULT 0," ++
            "PRIMARY KEY(series, chapter)) WITHOUT ROWID",
    );
    // Confirm both exist before caching: a busy database must not leave the
    // flag set over a table that was never created.
    if (!db.tableExists("comic_series") or !db.tableExists("comic_chapter_reads")) return false;
    tables_ready.store(true, .release);
    return true;
}

/// What a source lists for a series: its chapter count and newest number.
/// Called when a chapter list is published; keeps the name and cover.
pub fn noteListed(series: []const u8, chapter_count: usize, latest_number: ?u32) void {
    if (series.len == 0 or !ensureTables()) return;
    const stmt = db.prepare(
        "INSERT INTO comic_series(route, chapter_count, latest_number, listed_ms) VALUES(?1, ?2, ?3, ?4) " ++
            "ON CONFLICT(route) DO UPDATE SET chapter_count = excluded.chapter_count, " ++
            "latest_number = excluded.latest_number, listed_ms = excluded.listed_ms",
    ) orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, series);
    db.bindInt64(stmt, 2, @intCast(@min(chapter_count, std.math.maxInt(i32))));
    if (latest_number) |n| db.bindInt64(stmt, 3, n) else _ = db.c.sqlite3_bind_null(stmt, 3);
    db.bindInt64(stmt, 4, io.milliTimestamp());
    if (db.step(stmt) != db.c.SQLITE_DONE) logs.pushLog("warn", "comics", "Could not save the series chapter count", false);
}

pub const Progress = struct {
    series: []const u8,
    /// The chapter's key on its source (comic_chapter_list.Row.key).
    chapter: []const u8,
    chapter_title: []const u8 = "",
    /// Series name and cover; empty keeps what the row has.
    series_title: []const u8 = "",
    cover: []const u8 = "",
    /// The reader route of the chapter (what reopens it), and its number.
    route: []const u8 = "",
    number: ?u32 = null,
    /// Zero-based page reached, and the chapter's page count.
    page: usize,
    pages: usize,
};

/// Reaching the last page finishes a chapter; going back never unfinishes it.
pub fn isFinished(page: usize, pages: usize) bool {
    return pages > 0 and page + 1 >= pages;
}

/// Save the page reached in a chapter, and make it the series' last read.
pub fn noteRead(p: Progress) void {
    if (p.series.len == 0 or p.chapter.len == 0 or !ensureTables()) return;
    const now = io.milliTimestamp();
    {
        const stmt = db.prepare(
            "INSERT INTO comic_chapter_reads(series, chapter, page, pages, finished, read_ms) VALUES(?1, ?2, ?3, ?4, ?5, ?6) " ++
                "ON CONFLICT(series, chapter) DO UPDATE SET page = excluded.page, pages = excluded.pages, " ++
                "finished = MAX(finished, excluded.finished), read_ms = excluded.read_ms",
        ) orelse return;
        defer db.finalize(stmt);
        db.bindText(stmt, 1, p.series);
        db.bindText(stmt, 2, p.chapter);
        db.bindInt64(stmt, 3, @intCast(p.page));
        db.bindInt64(stmt, 4, @intCast(p.pages));
        db.bindInt(stmt, 5, if (isFinished(p.page, p.pages)) 1 else 0);
        db.bindInt64(stmt, 6, now);
        if (db.step(stmt) != db.c.SQLITE_DONE) {
            logs.pushLog("warn", "comics", "Could not save the chapter read", false);
            return;
        }
    }
    const stmt = db.prepare(
        "INSERT INTO comic_series(route, title, cover, last_chapter, last_chapter_title, last_read_ms, last_route, last_number) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8) " ++
            "ON CONFLICT(route) DO UPDATE SET " ++
            "title = CASE WHEN excluded.title <> '' THEN excluded.title ELSE title END, " ++
            "cover = CASE WHEN excluded.cover <> '' THEN excluded.cover ELSE cover END, " ++
            "last_chapter = excluded.last_chapter, last_chapter_title = excluded.last_chapter_title, " ++
            "last_read_ms = excluded.last_read_ms, last_route = excluded.last_route, last_number = excluded.last_number",
    ) orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, p.series);
    db.bindText(stmt, 2, p.series_title);
    db.bindText(stmt, 3, p.cover);
    db.bindText(stmt, 4, p.chapter);
    db.bindText(stmt, 5, p.chapter_title);
    db.bindInt64(stmt, 6, now);
    db.bindText(stmt, 7, p.route);
    if (p.number) |n| db.bindInt64(stmt, 8, n) else _ = db.c.sqlite3_bind_null(stmt, 8);
    if (db.step(stmt) != db.c.SQLITE_DONE) logs.pushLog("warn", "comics", "Could not save the series' last chapter", false);
}

/// The reader route of the chapter read last in `series`, or null when
/// nothing of it has been read (or the database is unavailable).
pub fn lastRoute(series: []const u8, out: []u8) ?[]const u8 {
    if (series.len == 0 or !ensureTables()) return null;
    const stmt = db.prepare("SELECT last_route FROM comic_series WHERE route = ?1 AND last_read_ms > 0") orelse return null;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, series);
    if (db.step(stmt) != db.c.SQLITE_ROW) return null;
    const route = db.columnText(stmt, 0) orelse return null;
    if (route.len == 0 or route.len > out.len) return null;
    @memcpy(out[0..route.len], route);
    return out[0..route.len];
}

pub const Mark = enum(u8) { unread, started, finished };

pub const ChapterRead = struct {
    mark: Mark = .unread,
    page: u32 = 0,
    pages: u32 = 0,
    read_ms: i64 = 0,
};

/// One saved chapter read, keyed by its chapter key. Caller owns `key`.
pub const SavedRead = struct {
    key: []u8,
    read: ChapterRead,
};

/// Every saved read of `series`. Caller frees with freeReads. Empty when the
/// database is unavailable (tests, a locked profile).
pub fn loadReads(series: []const u8) []SavedRead {
    if (series.len == 0 or !ensureTables()) return &.{};
    const stmt = db.prepare("SELECT chapter, page, pages, finished, read_ms FROM comic_chapter_reads WHERE series = ?1") orelse return &.{};
    defer db.finalize(stmt);
    db.bindText(stmt, 1, series);
    var out = std.ArrayListUnmanaged(SavedRead).empty;
    while (db.step(stmt) == db.c.SQLITE_ROW) {
        const key = db.columnText(stmt, 0) orelse continue;
        const owned = alloc.dupe(u8, key) catch break;
        const finished = db.columnInt(stmt, 3) != 0;
        out.append(alloc, .{ .key = owned, .read = .{
            .mark = if (finished) .finished else .started,
            .page = @intCast(@max(0, db.columnInt(stmt, 1))),
            .pages = @intCast(@max(0, db.columnInt(stmt, 2))),
            .read_ms = db.columnInt64(stmt, 4),
        } }) catch {
            alloc.free(owned);
            break;
        };
    }
    return out.toOwnedSlice(alloc) catch blk: {
        for (out.items) |r| alloc.free(r.key);
        out.deinit(alloc);
        break :blk &.{};
    };
}

pub fn freeReads(reads: []SavedRead) void {
    for (reads) |r| alloc.free(r.key);
    alloc.free(reads);
}

/// Forget everything read in a series (a "mark unread" of the whole series).
pub fn forgetSeries(series: []const u8) void {
    if (series.len == 0 or !ensureTables()) return;
    const stmt = db.prepare("DELETE FROM comic_chapter_reads WHERE series = ?1") orelse return;
    defer db.finalize(stmt);
    db.bindText(stmt, 1, series);
    _ = db.step(stmt);
}

test "Comic library: reaching the last page finishes a chapter" {
    try std.testing.expect(!isFinished(0, 0));
    try std.testing.expect(!isFinished(3, 20));
    try std.testing.expect(isFinished(19, 20));
    try std.testing.expect(isFinished(0, 1));
}

test "Comic library: without a database nothing is read and nothing fails" {
    const reads = loadReads("madara:https://x.test/s/");
    defer freeReads(reads);
    try std.testing.expectEqual(@as(usize, 0), reads.len);
    noteRead(.{ .series = "madara:https://x.test/s/", .chapter = "/s/ch-1/", .page = 2, .pages = 10 });
    noteListed("madara:https://x.test/s/", 10, 10_000);
}
