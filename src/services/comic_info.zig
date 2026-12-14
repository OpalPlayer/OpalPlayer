//! "About this series": AniList's synopsis, status, genres, chapter count,
//! related titles and recommendations for the series being read, or
//! ComicVine's publisher, start year and issue count for a western comic
//! when the user has a ComicVine key. Manga sources ask AniList first, other
//! sources ComicVine first; each falls back to the other. Fetched on a worker
//! when the reader asks (the chapter drawer, the web About button), cached
//! for a week, and kept for one series at a time.
const std = @import("std");
const alloc = @import("../core/alloc.zig").allocator;
const io = @import("../core/io_global.zig");
const workers = @import("../core/workers.zig");
const state = @import("../core/state.zig");
const content_cache = @import("../core/content_cache.zig");
const pure = @import("comic_info_pure.zig");

pub const Info = pure.Info;
const ANILIST_API = "https://graphql.anilist.co";
const COMICVINE_API = "https://comicvine.gamespot.com/api";
const CACHE_TTL_S: i64 = 7 * 24 * 60 * 60;

/// `failed`: AniList could not be reached (asked again after RETRY_MS);
/// `not_found`: it answered, with no series by that name.
pub const Status = enum { none, loading, found, not_found, failed };
const RETRY_MS: i64 = 60_000;

var mutex: @import("../core/sync.zig").Mutex = .{};
var for_name: [256]u8 = undefined;
var for_name_len: usize = 0;
var status: Status = .none;
var info: Info = .{};
var generation: u32 = 0;
var failed_ms: i64 = 0;
/// The ComicVine key the last lookup had, so adding one asks again.
var asked_key_hash: u64 = 0;

/// Ask for `name`'s info, unless it is already here or on its way. `manga`:
/// the series comes from a manga source (pure.mangaRoute).
pub fn ensure(name: []const u8, manga: bool) void {
    if (name.len == 0 or name.len > for_name.len) return;
    const key = state.app.comicvine_api_key[0..@min(state.app.comicvine_api_key_len, state.app.comicvine_api_key.len)];
    const key_hash = std.hash.Fnv1a_64.hash(key);
    mutex.lock();
    if (for_name_len == name.len and std.mem.eql(u8, for_name[0..for_name_len], name)) {
        const retry = (status == .failed and io.monotonicMilliTimestamp() - failed_ms >= RETRY_MS) or
            (status == .not_found and key_hash != asked_key_hash);
        if (!retry) {
            mutex.unlock();
            return;
        }
    }
    @memcpy(for_name[0..name.len], name);
    for_name_len = name.len;
    status = .loading;
    asked_key_hash = key_hash;
    generation +%= 1;
    const gen = generation;
    mutex.unlock();
    var job: Job = .{ .gen = gen, .manga = manga };
    // Asked without the tags a source adds ("[Official]", "(Colored)").
    const asked = pure.lookupName(name, &job.name);
    if (@intFromPtr(asked.ptr) != @intFromPtr(&job.name)) std.mem.copyForwards(u8, job.name[0..asked.len], asked);
    job.name_len = asked.len;
    if (key.len <= job.key.len) {
        @memcpy(job.key[0..key.len], key);
        job.key_len = key.len;
    }
    workers.spawn(fetchWorker, .{job}) catch {
        mutex.lock();
        defer mutex.unlock();
        if (generation == gen) {
            status = .failed;
            failed_ms = io.monotonicMilliTimestamp();
        }
    };
}

/// The info for `name` (copied into `out`) and how far its fetch has got.
pub fn snapshot(name: []const u8, out: *Info) Status {
    mutex.lock();
    defer mutex.unlock();
    if (for_name_len != name.len or !std.mem.eql(u8, for_name[0..for_name_len], name)) return .none;
    if (status == .found) out.* = info;
    return status;
}

/// Native captures: `name`'s info is already here.
pub fn setFixtureForTest(name: []const u8, fixture: *const Info) void {
    mutex.lock();
    defer mutex.unlock();
    const n = @min(name.len, for_name.len);
    @memcpy(for_name[0..n], name[0..n]);
    for_name_len = n;
    info = fixture.*;
    status = .found;
    generation +%= 1;
}

const Job = struct {
    gen: u32,
    manga: bool = true,
    name: [256]u8 = undefined,
    name_len: usize = 0,
    key: [64]u8 = undefined,
    key_len: usize = 0,
};

fn anilistEndpoint() []const u8 {
    // Live tests point these at a local fixture.
    return io.getenv("OPAL_ANILIST_URL") orelse ANILIST_API;
}

fn comicvineEndpoint() []const u8 {
    return io.getenv("OPAL_COMICVINE_URL") orelse COMICVINE_API;
}

const Answer = enum { found, not_found, failed };

fn current(gen: u32) bool {
    mutex.lock();
    defer mutex.unlock();
    return generation == gen and !workers.isQuitting();
}

fn fetchWorker(job: Job) void {
    const name = job.name[0..job.name_len];
    const key = job.key[0..job.key_len];
    const buf = alloc.alloc(u8, 512 * 1024) catch return failed(job.gen);
    defer alloc.free(buf);
    const parsed = alloc.create(Info) catch return failed(job.gen);
    defer alloc.destroy(parsed);
    const order: [2]pure.Provider = if (job.manga) .{ .anilist, .comicvine } else .{ .comicvine, .anilist };
    var any_failed = false;
    for (order) |provider| {
        if (!current(job.gen)) return;
        if (provider == .comicvine and key.len == 0) continue;
        switch (ask(provider, name, key, buf, parsed)) {
            .found => return finish(job.gen, parsed),
            .failed => any_failed = true,
            .not_found => {},
        }
    }
    if (any_failed) failed(job.gen) else finish(job.gen, null);
}

/// One provider's answer for `name`, from the week-long cache or the network.
fn ask(provider: pure.Provider, name: []const u8, key: []const u8, buf: []u8, out: *Info) Answer {
    var cache_key_buf: [96]u8 = undefined;
    const cache_key = std.fmt.bufPrint(&cache_key_buf, "comics:{s}:v1:{x}", .{ @tagName(provider), std.hash.Fnv1a_64.hash(name) }) catch return .not_found;
    var body: ?[]const u8 = null;
    if (content_cache.get(cache_key, buf)) |hit| {
        if (hit.staleness == .fresh) body = hit.bytes;
    }
    var fetched = false;
    if (body == null) {
        const fetch = @import("reliable_fetch.zig");
        switch (provider) {
            .anilist => {
                var request_buf: [2048]u8 = undefined;
                const request = pure.buildRequest(&request_buf, name, state.app.nsfw_filter_enabled) orelse return .not_found;
                @import("../core/rate_limit.zig").acquire("anilist", 1.5);
                var head_buf: [4096]u8 = undefined;
                const result = fetch.request(anilistEndpoint(), buf, &head_buf, .{
                    .post_body = request,
                    .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
                    .timeout_secs = 10,
                    .impersonate = false,
                });
                // AniList answers a name it does not know with 404 and
                // `"Media":null`: that is "no such series", not a failure.
                if (result.status == 404) return .not_found;
                if (result.ok()) body = result.body;
            },
            .comicvine => {
                var url_buf: [1024]u8 = undefined;
                const url = pure.buildComicVineUrl(&url_buf, comicvineEndpoint(), key, name) orelse return .not_found;
                // ComicVine allows 200 searches an hour per key.
                @import("../core/rate_limit.zig").acquire("comicvine", 1.0);
                body = fetch.fetch(url, buf, .{
                    // ComicVine turns away requests without a named client.
                    .user_agent = @import("../core/app_meta.zig").user_agent_with_url,
                    .timeout_secs = 12,
                    .impersonate = false,
                    // The key is in the address: keep it out of curl's arguments.
                    .secret_url = true,
                });
                if (body) |b| if (pure.comicVineKeyRejected(b)) {
                    @import("../core/logs.zig").pushLog("warn", "comics", "ComicVine did not accept the API key", false);
                    return .not_found;
                };
            },
        }
        fetched = body != null;
        if (body == null) if (content_cache.get(cache_key, buf)) |hit| {
            body = hit.bytes; // stale beats nothing
        };
    }
    const bytes = body orelse return .failed;
    const ok = switch (provider) {
        .anilist => pure.parse(alloc, bytes, name, out),
        .comicvine => pure.parseComicVine(alloc, bytes, name, out),
    };
    // A ComicVine answer is cached only when it matched: the key may change.
    if (fetched and (ok or provider == .anilist)) content_cache.put(cache_key, bytes, CACHE_TTL_S);
    return if (ok) .found else .not_found;
}

fn failed(gen: u32) void {
    mutex.lock();
    defer mutex.unlock();
    if (generation != gen) return;
    status = .failed;
    failed_ms = io.monotonicMilliTimestamp();
}

fn finish(gen: u32, found: ?*const Info) void {
    mutex.lock();
    defer mutex.unlock();
    if (generation != gen or workers.isQuitting()) return;
    if (found) |f| {
        info = f.*;
        status = .found;
    } else status = .not_found;
}
