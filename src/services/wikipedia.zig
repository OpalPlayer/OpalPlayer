const std = @import("std");
const dvui = @import("dvui");
const http = @import("../core/http.zig");
const pure = @import("wikipedia_pure.zig");
const state = @import("../core/state.zig");

// ══════════════════════════════════════════════════════════
// Trivia blurb for the torrent-buffering loading screen.
//
// IMDB has no public API for its trivia section, so Wikipedia's REST
// "page summary" endpoint (lead-paragraph extract) is the closest free
// equivalent. A bare title often collides with an unrelated Wikipedia
// page (e.g. "Silo" the storage structure vs. the TV series), so we try
// a disambiguated title first, then fall back to the bare title.
// ══════════════════════════════════════════════════════════

const Mailbox = @import("trivia_mailbox.zig").Mailbox;
var mailbox: Mailbox = .{};
var mailbox_mutex: @import("../core/sync.zig").Mutex = .{};

/// Fetch a short trivia blurb for `title` on a detached worker. Returns a
/// ticket for `collectTrivia`, or 0 when nothing was started. The worker never
/// sees the player: it can be closed at any point during the request. On
/// failure no result arrives and callers keep showing the TMDB overview.
pub fn fetchTrivia(title: []const u8, is_tv: bool) u64 {
    if (title.len == 0) return 0;
    const Ctx = struct { title: [128]u8, title_len: usize, is_tv: bool, ticket: u64 };
    var ctx: Ctx = undefined;
    ctx.title_len = @min(title.len, ctx.title.len);
    @memcpy(ctx.title[0..ctx.title_len], title[0..ctx.title_len]);
    ctx.is_tv = is_tv;
    mailbox_mutex.lock();
    ctx.ticket = mailbox.issue();
    mailbox_mutex.unlock();

    const th = @import("../core/workers.zig").spawnLegacy(struct {
        fn worker(c: Ctx) void {
            var resp_buf: [8192]u8 = undefined;
            const extract = fetchSummary(c.title[0..c.title_len], c.is_tv, &resp_buf) orelse return;
            mailbox_mutex.lock();
            mailbox.post(c.ticket, extract);
            mailbox_mutex.unlock();
            state.wakeUi();
        }
    }.worker, .{ctx}) catch return 0;
    @import("../core/workers.zig").release(th);
    return ctx.ticket;
}

/// UI thread. Copies a finished blurb out once.
pub fn collectTrivia(ticket: u64, out: *[400]u8) ?usize {
    if (ticket == 0) return null;
    mailbox_mutex.lock();
    defer mailbox_mutex.unlock();
    return mailbox.collect(ticket, out);
}

fn fetchSummary(title: []const u8, is_tv: bool, resp_buf: []u8) ?[]const u8 {
    var disamb_buf: [160]u8 = undefined;
    const disamb = pure.disambiguatedTitle(title, is_tv, &disamb_buf);

    if (fetchOne(disamb, resp_buf)) |extract| return extract;
    return fetchOne(title, resp_buf);
}

fn fetchOne(title: []const u8, resp_buf: []u8) ?[]const u8 {
    var underscored: [160]u8 = undefined;
    const under = pure.spacesToUnderscores(title, &underscored);

    var enc_buf: [480]u8 = undefined;
    const encoded = http.urlEncode(under, &enc_buf);

    var url_buf: [560]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "https://en.wikipedia.org/api/rest_v1/page/summary/{s}", .{encoded}) catch return null;

    @import("../core/rate_limit.zig").acquire("wikipedia", 2.0);
    const body = http.fetch(url, resp_buf, .{
        .timeout_secs = 6,
        .max_response = resp_buf.len,
        .accept = "application/json",
    }) orelse return null;

    return pure.extractSummary(body);
}
