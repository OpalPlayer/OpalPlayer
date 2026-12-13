//! POST /api/setup/comicvine — store or clear the user's ComicVine key
//! (host administration; access_pure host_routes). The key arrives in the
//! POST body only, never a URL, and is never echoed or logged. It feeds
//! "About this series" for western comics (comic_info).

const std = @import("std");
const state = @import("../core/state.zig");
const wire = @import("remote_http.zig");

pub fn handleSetup(stream: std.Io.net.Stream, method: []const u8, body: []const u8) void {
    if (!wire.requireMethod(stream, method, "POST")) return;
    var dec: [200]u8 = undefined;
    defer @memset(&dec, 0);
    // An empty key clears it.
    const key = @import("remote.zig").credParam(body, "", "key", &dec) orelse "";
    const trimmed = std.mem.trim(u8, key, " \t\r\n");
    if (trimmed.len > state.app.comicvine_api_key.len)
        return wire.sendJsonStatus(stream, "400 Bad Request", "{\"error\":\"invalid ComicVine key length\"}");
    state.setComicVineKey(trimmed);
    state.markConfigDirty();
    wire.sendJson(stream, "{\"ok\":true}");
}
