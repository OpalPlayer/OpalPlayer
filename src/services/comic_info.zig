//! "About this series": AniList's synopsis, status, genres, chapter count,
//! related titles and recommendations for the series being read. Fetched on
//! a worker when the reader asks (the chapter drawer, the web About button),
//! cached for a week, and kept for one series at a time.
const std = @import("std");
const alloc = @import("../core/alloc.zig").allocator;
const io = @import("../core/io_global.zig");
const workers = @import("../core/workers.zig");
const state = @import("../core/state.zig");
const content_cache = @import("../core/content_cache.zig");
const pure = @import("comic_info_pure.zig");

pub const Info = pure.Info;
const ANILIST_API = "https://graphql.anilist.co";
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

/// Ask for `name`'s info, unless it is already here or on its way.
pub fn ensure(name: []const u8) void {
    if (name.len == 0 or name.len > for_name.len) return;
    mutex.lock();
    if (for_name_len == name.len and std.mem.eql(u8, for_name[0..for_name_len], name)) {
        const retry = status == .failed and io.monotonicMilliTimestamp() - failed_ms >= RETRY_MS;
        if (!retry) {
            mutex.unlock();
            return;
        }
    }
    @memcpy(for_name[0..name.len], name);
    for_name_len = name.len;
    status = .loading;
    generation +%= 1;
    const gen = generation;
    mutex.unlock();
    var job: Job = .{ .gen = gen };
    @memcpy(job.name[0..name.len], name);
    job.name_len = name.len;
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

const Job = struct { gen: u32, name: [256]u8 = undefined, name_len: usize = 0 };

fn endpoint() []const u8 {
    // Live tests point this at a local fixture.
    return io.getenv("OPAL_ANILIST_URL") orelse ANILIST_API;
}

fn fetchWorker(job: Job) void {
    const name = job.name[0..job.name_len];
    const buf = alloc.alloc(u8, 256 * 1024) catch return failed(job.gen);
    defer alloc.free(buf);
    var key_buf: [96]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "comics:anilist:v1:{x}", .{std.hash.Fnv1a_64.hash(name)}) catch return finish(job.gen, null);
    var body: ?[]const u8 = null;
    if (content_cache.get(key, buf)) |hit| {
        if (hit.staleness == .fresh) body = hit.bytes;
    }
    var fetched = false;
    if (body == null) {
        var request_buf: [2048]u8 = undefined;
        const request = pure.buildRequest(&request_buf, name, state.app.nsfw_filter_enabled) orelse return finish(job.gen, null);
        @import("../core/rate_limit.zig").acquire("anilist", 1.5);
        body = @import("reliable_fetch.zig").fetch(endpoint(), buf, .{
            .post_body = request,
            .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
            .timeout_secs = 10,
            .impersonate = false,
        });
        fetched = body != null;
        if (body == null) if (content_cache.get(key, buf)) |hit| {
            body = hit.bytes; // stale beats nothing
        };
    }
    const bytes = body orelse return failed(job.gen);
    const parsed = alloc.create(Info) catch return finish(job.gen, null);
    defer alloc.destroy(parsed);
    if (!pure.parse(alloc, bytes, name, parsed)) return finish(job.gen, null);
    if (fetched) content_cache.put(key, bytes, CACHE_TTL_S);
    finish(job.gen, parsed);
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
