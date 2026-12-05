// SPDX-License-Identifier: AGPL-3.0-only
const std = @import("std");
const lp = @import("lightpanda");

const max_url_bytes = 2048;
const max_html_bytes = 2 * 1024 * 1024;
const Reply = struct {
    url: []const u8,
    http_status: u16,
    content: []const u8,
    @"error": ?[]const u8,
};

pub fn main(init: std.process.Init) !void {
    lp.core_dump.disableIfRequested();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    const program = args.next().?;
    if (!std.mem.eql(u8, args.next() orelse "", "--render") or args.next() != null)
        return error.InvalidArguments;

    const allocator = std.heap.c_allocator;
    var input: [max_url_bytes + 2]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(lp.io, &input);
    const request = try stdin.interface.takeDelimiter('\n') orelse return error.MissingUrl;
    const origin = httpsOrigin(request) orelse return error.InvalidUrl;
    const url = try std.fmt.allocPrintSentinel(allocator, "{s}", .{request}, 0);
    defer allocator.free(url);

    const config = try lp.Config.init(allocator, program, .{ .fetch = .{
        .block_private_networks = true,
        .obey_robots = true,
        .http_timeout = 5500,
        .http_connect_timeout = 2500,
        .http_max_concurrent = 8,
        .http_max_response_size = max_html_bytes,
        .watchdog_ms = 6000,
    } });
    defer config.deinit(allocator);
    const app = try lp.App.init(allocator, &config);
    defer app.deinit();

    var browser: lp.Browser = undefined;
    try browser.init(app, .{});
    defer browser.deinit();

    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    try lp.fetch(app, &browser, &.{url}, .{
        .wait_ms = 4000,
        .wait_until = .done,
        .dump_mode = .html,
        .dump = .{ .max_bytes = max_html_bytes + 1 },
        .writer = &rendered.writer,
        .json = true,
        .fail_on_http_error = true,
    });

    const parsed = try std.json.parseFromSlice(Reply, allocator, rendered.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const page = parsed.value;
    const final_origin = httpsOrigin(page.url) orelse return error.InvalidResponse;
    if (!std.ascii.eqlIgnoreCase(origin, final_origin) or page.http_status < 200 or page.http_status >= 300 or
        page.@"error" != null or page.content.len == 0 or page.content.len > max_html_bytes)
        return error.InvalidResponse;

    var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
    try stdout.interface.writeAll(page.content);
    try stdout.interface.flush();
}

fn httpsOrigin(url: []const u8) ?[]const u8 {
    if (url.len > max_url_bytes) return null;
    for (url) |byte| if (byte <= 32 or byte == 127 or byte == '\\') return null;
    const uri = std.Uri.parse(url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or (uri.port orelse 443) != 443 or
        uri.user != null or uri.password != null or uri.fragment != null)
        return null;
    return if (uri.host) |host| host.percent_encoded else null;
}
