//! Render a public source page when the ordinary HTML lacks its listing.
//! The source owns its origin and the caller owns the bounded output buffer.
const std = @import("std");
const builtin = @import("builtin");
const state = @import("../core/state.zig");
const io = @import("../core/io_global.zig");
const alloc = @import("../core/alloc.zig").allocator;
const bounded = @import("../core/bounded_process.zig");
const rate_limit = @import("../core/rate_limit.zig");
const workers = @import("../core/workers.zig");
const targets = @import("browser_fetch_pure.zig");

pub const max_html_bytes = 2 * 1024 * 1024;
const max_jobs = 2;
var active_jobs: std.atomic.Value(usize) = .init(0);

pub fn supported() bool {
    return builtin.os.tag == .macos and builtin.cpu.arch == .aarch64;
}

fn executable(buf: []u8) ?[]const u8 {
    var dir_buf: [4096]u8 = undefined;
    const dir = io.selfExeDirPath(&dir_buf) catch return null;
    const path = std.fmt.bufPrint(buf, "{s}/opal-source-helper", .{dir}) catch return null;
    io.cwdAccess(path, .{ .execute = true }) catch return null;
    return path;
}

pub const Availability = enum { ready, disabled, unavailable };

pub fn availability() Availability {
    if (comptime !supported()) return .unavailable;
    if (!state.app.source_browser_enabled.load(.acquire)) return .disabled;
    var path_buf: [4096]u8 = undefined;
    return if (executable(&path_buf) != null) .ready else .unavailable;
}

pub fn render(base: []const u8, url: []const u8, buf: []u8, epoch: ?bounded.CancelEpoch) ?[]u8 {
    if (comptime !supported()) return null;
    if (!state.app.source_browser_enabled.load(.acquire) or workers.isQuitting() or
        (epoch != null and epoch.?.fired()) or !targets.samePublicHttpsOrigin(base, url))
        return null;
    const out = buf[0..@min(buf.len, max_html_bytes)];
    if (out.len == 0) return null;
    var path_buf: [4096]u8 = undefined;
    const path = executable(&path_buf) orelse return null;

    const active = active_jobs.fetchAdd(1, .acq_rel);
    defer _ = active_jobs.fetchSub(1, .acq_rel);
    if (active >= max_jobs) return null;

    rate_limit.acquireUrl(url, 2.0);
    if (!state.app.source_browser_enabled.load(.acquire) or workers.isQuitting() or
        (epoch != null and epoch.?.fired()))
        return null;

    // The browser gets a clean environment and no Opal credentials or proxy
    // settings. Its network filter checks the dialed IP on every connection.
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    env.put("LIGHTPANDA_DISABLE_TELEMETRY", "true") catch return null;
    env.put("LIGHTPANDA_DISABLE_CORE_DUMP", "true") catch return null;
    var process = bounded.StreamProcess.init(&.{ path, "--render" }, .{
        .stdin_behavior = .Pipe,
        .env_map = &env,
        .cwd = "/",
        .timeout_ms = 7500,
        .terminate_grace_ms = 250,
        .max_output_bytes = out.len,
        .cancel_epoch = epoch,
        .abort_flag = workers.quittingSignal(),
    });
    process.start() catch return null;
    var finished = false;
    defer if (!finished) {
        process.requestStop();
        _ = process.finish();
    };

    const input = if (process.child.stdin) |*pipe| pipe else return null;
    io.writeAll(input, url) catch return null;
    io.writeAll(input, "\n") catch return null;
    process.child.closeStdin();
    const output = process.stdout() orelse return null;
    var chunk: [8192]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const n = io.read(output, &chunk) catch return null;
        if (n == 0) break;
        if (!process.noteOutput(n)) return null;
        @memcpy(out[count..][0..n], chunk[0..n]);
        count += n;
    }
    const result = process.finish();
    finished = true;
    if (!result.ok() or count == 0 or !state.app.source_browser_enabled.load(.acquire) or
        workers.isQuitting() or (epoch != null and epoch.?.fired()))
        return null;
    return out[0..count];
}
