//! Home "This week" release calendar — fetch, cache, publish.
//!
//! One detached worker per refresh pulls TVmaze's public schedule for every
//! day of the window (broadcast for the viewer's region + worldwide
//! streaming) and, with a TMDB key, the week's movie releases. Parsing,
//! day placement, ranking and collapsing live in release_calendar_pure.zig.
//!
//! Inputs that need the UI thread (the SQLite-backed local UTC offset and the
//! viewer's tracked show names) are gathered there and handed to the worker
//! by value; the worker never touches the database. The result is published
//! as a whole under `mutex` and read by Home through `snapshot`.
//!
//! Refresh: once per session on first Home render, again every 3 hours or
//! when the local day changes, and on Retry. Each schedule day is cached in
//! content_cache for 3 hours, so relaunching Home costs no network.

const std = @import("std");
const workers = @import("../core/workers.zig");
const state = @import("../core/state.zig");
const io = @import("../core/io_global.zig");
const db = @import("../core/db.zig");
const logs = @import("../core/logs.zig");
const sync = @import("../core/sync.zig");
const content_cache = @import("../core/content_cache.zig");
const alloc = @import("../core/alloc.zig").allocator;
pub const pure = @import("release_calendar_pure.zig");

pub const Item = pure.Item;

/// Raw items one refresh may parse before ranking (TVmaze lists ~70 broadcast
/// + ~70 streaming episodes a day; 2 feeds × 8 days fit comfortably).
const RAW_MAX: usize = 2400;
/// Published rows (DAYS × PER_DAY).
pub const MAX: usize = pure.DAYS * pure.PER_DAY;
const TRACKED_MAX: usize = 256;
const BODY_MAX: usize = 2 * 1024 * 1024;
const CACHE_TTL_S: i64 = 3 * 60 * 60;
const REFRESH_MS: i64 = 3 * 60 * 60 * 1000;
const RETRY_MS: i64 = 5 * 60 * 1000;

// ── Published snapshot (guarded by `mutex`) ──
var mutex: sync.Mutex = .{};
var published: [MAX]Item = undefined;
var generation: u64 = 0;
var published_count: usize = 0;
var published_first_day: i64 = 0;
var published_tz: i64 = 0;
var loaded = false;
var failed = false;
var movies_included = false;

pub var loading = std.atomic.Value(bool).init(false);

// ── UI-thread refresh bookkeeping ──
var next_refresh_ms: i64 = 0;
var last_today: i64 = 0;

pub const Snapshot = struct {
    count: usize,
    first_day: i64,
    today: i64,
    tz_offset: i64,
    loading: bool,
    loaded: bool,
    failed: bool,
    movies: bool,
};

/// Keep each reader's rows and generation together. Status flags can
/// change between publications, so always sample them under the lock.
pub const Reader = struct {
    items: [MAX]Item = undefined,
    seen: ?u64 = null,
};

pub fn snapshot(reader: *Reader) Snapshot {
    mutex.lock();
    defer mutex.unlock();
    const n = published_count;
    if (reader.seen != generation) {
        @memcpy(reader.items[0..n], published[0..n]);
        reader.seen = generation;
    }
    return .{
        .count = n,
        .first_day = published_first_day,
        .today = published_first_day - pure.FIRST_OFFSET,
        .tz_offset = published_tz,
        .loading = loading.load(.acquire),
        .loaded = loaded,
        .failed = failed,
        .movies = movies_included,
    };
}

/// Home calls this every frame; it starts a refresh when due (first view,
/// every 3h, a new local day, or after a failure backoff). UI thread only.
pub fn tick() void {
    if (fixture) return;
    if (!state.app.init_history_loaded) return; // tv_continue not readable yet
    const now_ms = io.milliTimestamp();
    const now_s = @divFloor(now_ms, 1000);
    const tz = @import("epg.zig").localOffsetAt(now_s);
    const today = pure.localDayOf(now_s, tz);
    const day_changed = last_today != 0 and today != last_today;
    if (!day_changed and now_ms < next_refresh_ms) return;
    if (loading.load(.acquire)) return;
    last_today = today;
    start(today, tz, now_ms);
}

/// Force a refresh now (Retry button).
pub fn retry() void {
    next_refresh_ms = 0;
    last_today = 0;
    tick();
}

const Job = struct {
    today: i64,
    tz: i64,
    tracked: [TRACKED_MAX]u64,
    tracked_len: usize,
    tmdb_key: [512]u8,
    tmdb_key_len: usize,
    region: [2]u8,
};

fn start(today: i64, tz: i64, now_ms: i64) void {
    const job = alloc.create(Job) catch return;
    job.* = .{ .today = today, .tz = tz, .tracked = undefined, .tracked_len = 0, .tmdb_key = undefined, .tmdb_key_len = 0, .region = .{ 'U', 'S' } };
    // Shows the viewer watches (UI thread owns the DB connection).
    if (db.prepare("SELECT name FROM tv_continue ORDER BY updated_at DESC LIMIT 256")) |stmt| {
        defer db.finalize(stmt);
        while (job.tracked_len < TRACKED_MAX and db.step(stmt) == db.c.SQLITE_ROW) {
            const name = db.columnText(stmt, 0) orelse continue;
            if (name.len == 0) continue;
            job.tracked[job.tracked_len] = pure.nameKey(name);
            job.tracked_len += 1;
        }
    }
    const key = state.app.tmdb.api_key[0..@min(state.app.tmdb.api_key_len, state.app.tmdb.api_key.len)];
    if (key.len <= job.tmdb_key.len) {
        @memcpy(job.tmdb_key[0..key.len], key);
        job.tmdb_key_len = key.len;
    }
    loading.store(true, .release);
    workers.spawn(worker, .{job}) catch {
        alloc.destroy(job);
        loading.store(false, .release);
        next_refresh_ms = now_ms + RETRY_MS;
        return;
    };
    // Optimistic: the worker shortens this on failure (see finish).
    next_refresh_ms = now_ms + REFRESH_MS;
}

/// Worker: fetch every feed, parse, rank, publish.
fn worker(job: *Job) void {
    defer alloc.destroy(job);
    defer loading.store(false, .release);

    const raw = alloc.alloc(Item, RAW_MAX) catch return finish(false);
    defer alloc.free(raw);
    var n: usize = 0;
    var feeds_ok: usize = 0;
    var feeds_total: usize = 0;

    const first_day = job.today + pure.FIRST_OFFSET;
    // TVmaze schedule dates are the network's local date. Fetch one day either
    // side of the window so late-night US airings that fall on the viewer's
    // next local day (or early ones on the previous) are not lost.
    var day: i64 = first_day - 1;
    while (day < first_day + @as(i64, pure.DAYS) + 1) : (day += 1) {
        var date_buf: [16]u8 = undefined;
        const date = pure.ymd(day, &date_buf);
        var url_buf: [160]u8 = undefined;
        for ([_]bool{ false, true }) |streaming| {
            // Even cancelled requests would queue for a rate-limit slot per feed.
            if (workers.isQuitting()) return;
            const url = if (streaming)
                std.fmt.bufPrint(&url_buf, "https://api.tvmaze.com/schedule/web?date={s}", .{date}) catch continue
            else
                std.fmt.bufPrint(&url_buf, "https://api.tvmaze.com/schedule?country={s}&date={s}", .{ job.region[0..], date }) catch continue;
            feeds_total += 1;
            const body = fetchCached(url, null) orelse continue;
            defer alloc.free(body);
            feeds_ok += 1;
            n += pure.parseTvmazeSchedule(alloc, body, streaming, job.tz, raw[n..]);
        }
    }

    if (workers.isQuitting()) return;
    // Movies need TMDB; keyless sessions show TV only (and say so).
    var movies = false;
    if (job.tmdb_key_len > 0) {
        var a: [16]u8 = undefined;
        var b: [16]u8 = undefined;
        var path_buf: [320]u8 = undefined;
        if (std.fmt.bufPrint(&path_buf, "/3/discover/movie?primary_release_date.gte={s}&primary_release_date.lte={s}" ++
            "&region={s}&with_release_type=2|3&sort_by=popularity.desc&page=1", .{ pure.ymd(first_day, &a), pure.ymd(first_day + @as(i64, pure.DAYS) - 1, &b), job.region[0..] })) |path| {
            if (fetchCached(path, job.tmdb_key[0..job.tmdb_key_len])) |body| {
                defer alloc.free(body);
                movies = true;
                n += pure.parseTmdbMovies(alloc, body, raw[n..]);
            }
        } else |_| {}
    }

    const kept = pure.finalize(raw[0..n], first_day, job.tracked[0..job.tracked_len]);
    const ok = feeds_ok > 0;
    if (ok) {
        mutex.lock();
        const c = @min(kept, published.len);
        @memcpy(published[0..c], raw[0..c]);
        generation +%= 1;
        published_count = c;
        published_first_day = first_day;
        published_tz = job.tz;
        movies_included = movies;
        loaded = true;
        mutex.unlock();
    }
    if (feeds_ok < feeds_total) {
        var msg: [96]u8 = undefined;
        logs.pushLog("warn", "calendar", std.fmt.bufPrint(&msg, "Release calendar: {d}/{d} schedule feeds failed", .{ feeds_total - feeds_ok, feeds_total }) catch "Release calendar: some feeds failed", false);
    }
    finish(ok);
}

fn finish(ok: bool) void {
    mutex.lock();
    failed = !ok;
    mutex.unlock();
    if (!ok) next_refresh_ms = io.milliTimestamp() + RETRY_MS;
    state.wakeUi();
}

/// Fetch with a 3-hour content-cache layer. `tmdb_key` set → `url` is a TMDB
/// path fetched with the key (never cached under a key-bearing name).
/// Caller frees.
fn fetchCached(url: []const u8, tmdb_key: ?[]const u8) ?[]u8 {
    var key_buf: [200]u8 = undefined;
    const cache_key = std.fmt.bufPrint(&key_buf, "calendar:v1:{s}", .{url}) catch null;
    if (cache_key) |k| if (content_cache.getOwned(k)) |hit| {
        if (hit.staleness == .fresh) return hit.bytes;
        alloc.free(hit.bytes);
    };
    const body: []u8 = if (tmdb_key) |key|
        @import("tmdb_api.zig").tmdbApiOwned(url, key, BODY_MAX) orelse return null
    else blk: {
        @import("../core/rate_limit.zig").acquireUrl(url, 2.0);
        if (workers.isQuitting()) return null;
        const buf = alloc.alloc(u8, BODY_MAX) catch return null;
        const got = @import("reliable_fetch.zig").fetch(url, buf, .{ .timeout_secs = 15, .impersonate = false }) orelse {
            alloc.free(buf);
            return null;
        };
        break :blk alloc.realloc(buf, got.len) catch {
            alloc.free(buf);
            return null;
        };
    };
    if (cache_key) |k| content_cache.put(k, body, CACHE_TTL_S);
    return body;
}

// ══════════════════════════════════════════════════════════
// Native screenshot fixture (offline)
// ══════════════════════════════════════════════════════════

var fixture = false;

/// Publish a fixed week (no network) for the Home screenshot test, or clear it.
pub fn setFixtureForTest(on: bool) void {
    fixture = on;
    mutex.lock();
    defer mutex.unlock();
    generation +%= 1;
    published_count = 0;
    loaded = on;
    failed = false;
    movies_included = on;
    if (!on) return;
    const today = @divFloor(io.milliTimestamp(), 86400 * 1000);
    published_first_day = today + pure.FIRST_OFFSET;
    published_tz = 0;
    const Row = struct { d: i64, t: []const u8, net: []const u8, s: u16, e: u16, h: i64, w: u8, mine: bool, movie: bool = false, extra: u16 = 0 };
    const rows = [_]Row{
        .{ .d = 0, .t = "Severance", .net = "Apple TV+", .s = 3, .e = 4, .h = 2, .w = 99, .mine = true },
        .{ .d = 0, .t = "The Last of Us", .net = "HBO", .s = 3, .e = 1, .h = 2, .w = 99, .mine = true },
        .{ .d = 0, .t = "A Very Long Show Title That Needs Truncating Nicely", .net = "Netflix", .s = 1, .e = 3, .h = 8, .w = 97, .mine = false, .extra = 2 },
        .{ .d = 0, .t = "Space Film", .net = "", .s = 0, .e = 0, .h = 0, .w = 100, .mine = false, .movie = true },
        .{ .d = 0, .t = "Below Deck", .net = "Bravo", .s = 12, .e = 9, .h = 1, .w = 92, .mine = false },
        .{ .d = 0, .t = "St. Denis Medical", .net = "NBC", .s = 2, .e = 7, .h = 1, .w = 90, .mine = false },
        .{ .d = 0, .t = "The Voice", .net = "NBC", .s = 28, .e = 15, .h = 0, .w = 88, .mine = false },
        .{ .d = 0, .t = "FBI", .net = "CBS", .s = 8, .e = 10, .h = 1, .w = 86, .mine = false },
        .{ .d = 0, .t = "Name That Tune", .net = "FOX", .s = 5, .e = 2, .h = 0, .w = 80, .mine = false },
        .{ .d = 0, .t = "MasterChef: The Professionals", .net = "BBC One", .s = 18, .e = 12, .h = 20, .w = 78, .mine = false },
        .{ .d = -1, .t = "General Hospital", .net = "ABC", .s = 63, .e = 60, .h = 19, .w = 90, .mine = false },
        .{ .d = 1, .t = "Severance", .net = "Apple TV+", .s = 3, .e = 5, .h = 2, .w = 99, .mine = true },
        .{ .d = 2, .t = "Crowd Control", .net = "CBS", .s = 1, .e = 2, .h = 1, .w = 80, .mine = false },
        .{ .d = 4, .t = "The Bold and the Beautiful", .net = "CBS", .s = 39, .e = 70, .h = 18, .w = 82, .mine = false },
    };
    for (rows, 0..) |r, i| {
        var it: Item = .{ .kind = if (r.movie) .movie else .episode, .timed = !r.movie, .local_day = today + r.d, .season = r.s, .number = r.e, .weight = r.w, .tracked = r.mine, .extra = r.extra, .air_epoch = (today + r.d) * 86400 + r.h * 3600 };
        @memcpy(it.title[0..r.t.len], r.t);
        it.title_len = r.t.len;
        @memcpy(it.network[0..r.net.len], r.net);
        it.network_len = r.net.len;
        published[i] = it;
    }
    published_count = rows.len;
}
