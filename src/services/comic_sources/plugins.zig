//! User-installed comic plugins: scripts in the plugins folder that turn a URL
//! into page images (run through their interpreter, JSON on stdout).
const std = @import("std");
const state = @import("../../core/state.zig");
const logs = @import("../../core/logs.zig");
const alloc = @import("../../core/alloc.zig").allocator;
const reader_pure = @import("../reader_pure.zig");
const core = @import("../comics.zig");

/// Scan ~/.config/opal/plugins/comics/ for .lua/.py/.sh scripts,
/// execute each with url as arg1, parse JSON stdout.
pub fn tryPlugins(url: []const u8) bool {
    // 1) Try bundled plugins/ directory (shipped with app)
    if (tryPluginsInDir("plugins", url)) return true;

    // 2) Try user plugins directory
    var __cfg_buf_0: [512]u8 = undefined;
    const home = @import("../../core/paths.zig").configDir(&__cfg_buf_0);
    var dir_buf: [256]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/plugins/comics", .{home}) catch return false;
    return tryPluginsInDir(dir_path, url);
}

fn tryPluginsInDir(dir_path: []const u8, url: []const u8) bool {
    var dir = @import("../../core/io_global.zig").cwdOpenDir(dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(@import("../../core/io_global.zig").io());

    var iter = dir.iterate();
    while (iter.next(@import("../../core/io_global.zig").io()) catch null) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.name;

        // Determine interpreter based on extension
        const interpreter: []const u8 = if (std.mem.endsWith(u8, name, ".lua"))
            "lua"
        else if (std.mem.endsWith(u8, name, ".py"))
            "python3"
        else if (std.mem.endsWith(u8, name, ".sh"))
            "bash"
        else
            continue;

        // Build full path
        var path_buf: [512]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir_path, name }) catch continue;

        // Execute: <interpreter> <plugin_path> <url>
        const argv = [_][]const u8{ interpreter, full_path, url };
        var child = @import("../../core/io_global.zig").Child.init(&argv, alloc);
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Ignore;
        _ = child.spawn() catch continue;

        const json_buf = alloc.alloc(u8, 256 * 1024) catch continue;
        defer alloc.free(json_buf);
        const json_len = if (child.stdout) |*stdout| @import("../../core/io_global.zig").readAll(stdout, json_buf) catch 0 else 0;
        const term = child.wait() catch continue;

        // Plugin exited non-zero = "not my domain", try next
        if (term != .exited or term.exited != 0 or json_len < 10) continue;

        // Parse JSON response
        if (parsePluginJson(json_buf[0..json_len])) {
            var msg_buf: [320]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Plugin matched: {s}", .{name}) catch "Plugin matched";
            logs.pushLog("info", "comics", msg, false);
            return true;
        }
    }
    return false;
}

/// Parse the JSON output from a comic plugin and populate state.
fn parsePluginJson(json: []const u8) bool {
    // Simple manual JSON parsing — extract "title", "pages", "next_url", "prev_url"

    // Title
    if (findJsonString(json, "\"title\":\"")) |title| {
        const len = @min(title.len, 255);
        @memcpy(state.app.comic.title[0..len], title[0..len]);
        state.app.comic.title_len = len;
    }

    // Next URL
    // Plugin output is untrusted: next/prev/page links must be plain http(s)
    // (reader_pure.isSafeLink), never cbz:/file:/javascript: routes.
    if (findJsonString(json, "\"next_url\":\"")) |nxt| {
        if (!reader_pure.isSafeLink(nxt)) {
            state.app.comic.next_url_len = 0;
        } else {
            const len = @min(nxt.len, 511);
            @memcpy(state.app.comic.next_url[0..len], nxt[0..len]);
            state.app.comic.next_url_len = len;
        }
    } else {
        state.app.comic.next_url_len = 0;
    }

    // Prev URL
    if (findJsonString(json, "\"prev_url\":\"")) |prv| {
        if (!reader_pure.isSafeLink(prv)) {
            state.app.comic.prev_url_len = 0;
        } else {
            const len = @min(prv.len, 511);
            @memcpy(state.app.comic.prev_url[0..len], prv[0..len]);
            state.app.comic.prev_url_len = len;
        }
    } else {
        state.app.comic.prev_url_len = 0;
    }

    // Pages array
    var count: usize = 0;
    const pages_start = std.mem.indexOf(u8, json, "\"pages\":[") orelse return false;
    var pos = pages_start + 9; // skip "pages":[

    while (pos < json.len and count < state.MAX_COMIC_PAGES) {
        // Find next quoted string
        const q1 = std.mem.indexOfScalar(u8, json[pos..], '"') orelse break;
        const abs_q1 = pos + q1 + 1;
        if (abs_q1 >= json.len) break;
        const q2 = std.mem.indexOfScalar(u8, json[abs_q1..], '"') orelse break;
        const page_url = json[abs_q1 .. abs_q1 + q2];

        if (page_url.len > 10 and page_url.len < 512 and reader_pure.isSafeLink(page_url)) {
            @memcpy(state.app.comic.page_urls[count][0..page_url.len], page_url);
            state.app.comic.page_url_lens[count] = page_url.len;
            count += 1;
        }

        pos = abs_q1 + q2 + 1;
        // Skip comma or closing bracket
        if (pos < json.len and json[pos] == ']') break;
    }

    state.app.comic.page_count = count;
    return count > 0;
}

/// Extract a simple JSON string value after a key prefix like "key":"
fn findJsonString(json: []const u8, key: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, json, key) orelse return null;
    const val_start = start + key.len;
    if (val_start >= json.len) return null;
    // Find closing unescaped quote
    var i: usize = val_start;
    while (i < json.len) : (i += 1) {
        if (json[i] == '"' and (i == val_start or json[i - 1] != '\\')) {
            const val = json[val_start..i];
            if (val.len == 0) return null;
            return val;
        }
    }
    return null;
}
