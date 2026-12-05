//! User-initiated check of the first listing page of an installed comics source.
const std = @import("std");
const config = @import("../core/source_config.zig");
const state = @import("../core/state.zig");
const workers = @import("../core/workers.zig");
const alloc = @import("../core/alloc.zig").allocator;
const comics = @import("comics.zig");
const scrape = @import("scrape_fetch.zig");
const browser = @import("source_browser.zig");
const madara = @import("manga_madara_pure.zig");
const themesia = @import("manga_themesia_pure.zig");
const reflect = @import("opal-reflect");

pub const Framework = comics.Framework;

pub fn frameworkFor(id: []const u8) ?Framework {
    inline for (comptime reflect.fields(Framework)) |field| {
        if (std.mem.eql(u8, id, field.name)) return @fromBackingInt(@intCast(field.value));
    }
    return null;
}

pub const Report = union(enum) {
    checking,
    no_listing,
    refused_target,
    challenge,
    unreachable_host,
    http_error: u16,
    https_titles: usize,
    rendered_titles: usize,
    renderer_disabled,
    renderer_unavailable,
    render_failed,
    render_blocked,
    no_titles,
    cancelled,
    failed,

    pub fn label(self: Report, buf: []u8) []const u8 {
        return switch (self) {
            .checking => "Checking listing…",
            .no_listing => "A valid listing URL is required",
            .refused_target => "HTTPS address or redirect was refused",
            .challenge => "HTTPS returned a browser challenge",
            .unreachable_host => "Listing could not be reached over HTTPS",
            .http_error => |code| if (code >= 200 and code < 300)
                "HTTPS response incomplete"
            else
                std.fmt.bufPrint(buf, "HTTPS returned {d}", .{code}) catch "HTTPS error",
            .https_titles => |count| std.fmt.bufPrint(buf, "HTTPS found {d} {s}", .{ count, titleNoun(count) }) catch "HTTPS listing works",
            .rendered_titles => |count| std.fmt.bufPrint(buf, "Lightpanda recovered {d} {s}", .{ count, titleNoun(count) }) catch "Lightpanda recovered titles",
            .renderer_disabled => "HTTPS found no titles. Lightpanda is off",
            .renderer_unavailable => "HTTPS found no titles. Lightpanda is unavailable",
            .render_failed => "Lightpanda could not render the listing",
            .render_blocked => "Lightpanda received a browser challenge",
            .no_titles => "No titles found after rendering",
            .cancelled => "Check cancelled",
            .failed => "Could not run the listing check",
        };
    }
};

fn titleNoun(count: usize) []const u8 {
    return if (count == 1) "title" else "titles";
}

pub const Listing = struct {
    framework: Framework,
    base_buf: [256]u8 = undefined,
    base_len: usize = 0,
    url_buf: [768]u8 = undefined,
    url_len: usize = 0,

    fn base(self: *const Listing) []const u8 {
        return self.base_buf[0..self.base_len];
    }

    fn url(self: *const Listing) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    fn eql(self: *const Listing, other: *const Listing) bool {
        return self.framework == other.framework and
            std.mem.eql(u8, self.base(), other.base()) and
            std.mem.eql(u8, self.url(), other.url());
    }
};

pub fn installedListing(framework: Framework) Listing {
    var listing: Listing = .{ .framework = framework };
    const path_field = switch (framework) {
        .madara => "mangaSubString",
        .mangathemesia => "dir",
    };
    var fields: [2]config.EntryFieldSnapshot = undefined;
    const count = config.copyEntryFields(@tagName(framework), &.{ "base", path_field }, &fields) orelse return listing;
    var base: []const u8 = "";
    var path: ?[]const u8 = null;
    for (fields[0..count]) |*field| {
        if (field.value("base")) |value| base = value;
        if (field.value(path_field)) |value| path = value;
    }
    if (base.len == 0 or base.len > listing.base_buf.len) return listing;
    @memcpy(listing.base_buf[0..base.len], base);
    listing.base_len = base.len;
    const url = switch (framework) {
        .madara => madara.buildListingUrl(&listing.url_buf, base, path orelse "manga", "", 1),
        .mangathemesia => themesia.buildBrowseUrl(base, path orelse themesia.DEFAULT_DIR, "", 1, "", &listing.url_buf),
    } orelse return listing;
    listing.url_len = url.len;
    return listing;
}

const Job = struct { listing: Listing, report: Report };
var jobs: [reflect.fields(Framework).len]?Job = @splat(null);
var mutex: @import("../core/sync.zig").Mutex = .{};

pub fn snapshot(listing: *const Listing) ?Report {
    mutex.lock();
    defer mutex.unlock();
    const job = jobs[@backingInt(listing.framework)] orelse return null;
    if (job.report == .checking or listing.eql(&job.listing)) return job.report;
    return null;
}

pub fn start(listing: Listing) void {
    const index = @backingInt(listing.framework);
    mutex.lock();
    defer mutex.unlock();
    if (jobs[index]) |job| if (job.report == .checking) return;
    jobs[index] = .{ .listing = listing, .report = .checking };
    if (listing.url_len == 0) {
        jobs[index].?.report = .no_listing;
        return;
    }
    workers.spawn(worker, .{listing}) catch {
        jobs[index].?.report = .failed;
    };
}

fn worker(listing: Listing) void {
    const report = perform(&listing);
    mutex.lock();
    jobs[@backingInt(listing.framework)].?.report = report;
    mutex.unlock();
    state.wakeUi();
}

fn perform(listing: *const Listing) Report {
    const html = alloc.alloc(u8, browser.max_html_bytes) catch return .failed;
    defer alloc.free(html);
    @import("../core/rate_limit.zig").acquireUrl(listing.url(), 2.0);
    if (workers.isQuitting()) return .cancelled;
    return check(listing, html, struct {
        const inspect = scrape.inspectPlain;
        const availability = browser.availability;
        fn render(base: []const u8, url: []const u8, buf: []u8) ?[]const u8 {
            return browser.render(base, url, buf, null);
        }
    });
}

fn check(listing: *const Listing, buf: []u8, comptime transport: type) Report {
    const base = listing.base();
    var final_url: [2048]u8 = undefined;
    var url_len: usize = 0;
    const html = switch (transport.inspect(base, listing.url(), buf[0..@min(buf.len, 512 * 1024)], &final_url, &url_len)) {
        .content => |body| body,
        .challenge => return .challenge,
        .http_error => |code| return .{ .http_error = code },
        .refused_target => return .refused_target,
        .unreachable_host => return .unreachable_host,
        .cancelled => return .cancelled,
    };
    const https_count = comics.countFrameworkListing(listing.framework, html, base);
    if (https_count > 0) return .{ .https_titles = https_count };
    switch (transport.availability()) {
        .ready => {},
        .disabled => return .renderer_disabled,
        .unavailable => return .renderer_unavailable,
    }
    const rendered = transport.render(base, final_url[0..url_len], buf) orelse return .render_failed;
    if (@import("scrape_fetch_pure.zig").needsBrowser(200, "", rendered[0..@min(rendered.len, 16 * 1024)])) return .render_blocked;
    const rendered_count = comics.countFrameworkListing(listing.framework, rendered, base);
    return if (rendered_count > 0) .{ .rendered_titles = rendered_count } else .no_titles;
}

test "Browse regression comic health counts HTTPS cards without starting a browser" {
    const html =
        \\<div class="page-item-detail"><div class="post-title"><a href="https://example.org/manga/atlas/">Atlas</a></div></div>
        \\<div class="page-item-detail"><div class="post-title"><a href="https://example.org/manga/atlas/">Atlas</a></div></div>
    ;
    const listing: Listing = .{ .framework = .madara };
    var buf: [8]u8 = undefined;
    const report = check(&listing, &buf, HealthFixture(.{ .content = html }, null, null));
    try std.testing.expectEqual(Report{ .https_titles = 1 }, report);
}

test "Browse regression comic health retries only a successful empty page using its final URL" {
    const html =
        \\<div class="bsx"><a href="https://example.org/manga/atlas/">Atlas</a></div>
    ;
    const listing: Listing = .{ .framework = .mangathemesia };
    var buf: [8]u8 = undefined;
    const empty_page: scrape.PlainInspection = .{ .content = "<main></main>" };
    try std.testing.expectEqual(Report{ .rendered_titles = 1 }, check(&listing, &buf, HealthFixture(empty_page, .ready, html)));
    try std.testing.expectEqual(Report.no_titles, check(&listing, &buf, HealthFixture(empty_page, .ready, "<main></main>")));
    try std.testing.expectEqual(Report.renderer_disabled, check(&listing, &buf, HealthFixture(empty_page, .disabled, null)));
    try std.testing.expectEqual(Report.renderer_unavailable, check(&listing, &buf, HealthFixture(empty_page, .unavailable, null)));
    try std.testing.expectEqual(Report.challenge, check(&listing, &buf, HealthFixture(.challenge, null, null)));
    try std.testing.expectEqual(Report{ .http_error = 403 }, check(&listing, &buf, HealthFixture(.{ .http_error = 403 }, null, null)));
    try std.testing.expectEqual(Report.refused_target, check(&listing, &buf, HealthFixture(.refused_target, null, null)));
}

fn HealthFixture(comptime response: scrape.PlainInspection, comptime available: ?browser.Availability, comptime content: ?[]const u8) type {
    return struct {
        const redirected_url = "https://example.org/manga/?page=1";

        fn inspect(_: []const u8, _: []const u8, _: []u8, final_url: *[2048]u8, len: *usize) scrape.PlainInspection {
            @memcpy(final_url[0..redirected_url.len], redirected_url);
            len.* = redirected_url.len;
            return response;
        }

        fn availability() browser.Availability {
            return available orelse @panic("unexpected browser lookup");
        }

        fn render(_: []const u8, url: []const u8, _: []u8) ?[]const u8 {
            if (!std.mem.eql(u8, url, redirected_url)) @panic("wrong renderer URL");
            return content orelse @panic("unexpected browser render");
        }
    };
}
