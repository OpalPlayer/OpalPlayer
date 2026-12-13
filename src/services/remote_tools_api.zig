//! Helper tools over the remote API: what Opal found, and the same actions as
//! Settings › Tools.
//!
//!   GET  /api/tools                              status of every tool
//!   POST /api/tools?action=install&id=<slug>     install or update Opal's copy
//!   POST /api/tools?action=recheck[&id=<slug>]   look again
//!   POST /api/tools?action=set-path&id=<slug>&path=<absolute path, empty clears>
//!
//! The whole route is host administration. `set-path` names a program this host
//! will run, so it is machine-credential only (see access_pure.routeCapability).

const std = @import("std");
const wire = @import("remote_http.zig");
const tools = @import("../core/tools.zig");
const installer = @import("tool_install.zig");

const pure = tools.pure;

pub fn handle(stream: std.Io.net.Stream, method: []const u8, query: []const u8, body: []const u8) void {
    if (std.mem.eql(u8, method, "GET")) return status(stream);
    if (!wire.requireMethod(stream, method, "POST")) return;
    var action_buf: [32]u8 = undefined;
    const action = param(body, query, "action", &action_buf) orelse return bad(stream, "action required");
    var id_buf: [32]u8 = undefined;
    const id: ?tools.Id = if (param(body, query, "id", &id_buf)) |slug| pure.fromSlug(slug) orelse return bad(stream, "unknown tool") else null;

    if (std.mem.eql(u8, action, "recheck")) {
        if (id) |one| tools.invalidate(one) else tools.invalidateAll();
    } else if (std.mem.eql(u8, action, "install")) {
        const one = id orelse return bad(stream, "id required");
        if (!installer.canInstall(one)) return bad(stream, "Opal cannot install this tool on this platform");
        if (!installer.install(one)) return wire.sendJsonStatus(stream, "409 Conflict", "{\"error\":\"an install is already running\"}");
    } else if (std.mem.eql(u8, action, "set-path")) {
        const one = id orelse return bad(stream, "id required");
        var path_buf: [tools.PATH_CAP]u8 = undefined;
        const path = param(body, query, "path", &path_buf) orelse "";
        tools.setCustomPath(one, path) catch |err| return switch (err) {
            error.NotAbsolute => bad(stream, "enter a full path"),
            error.NotFound => bad(stream, "no file at that path"),
            error.SaveFailed => bad(stream, "could not save the path"),
        };
    } else return bad(stream, "unknown tools action");
    wire.sendJson(stream, "{\"ok\":true}");
}

fn bad(stream: std.Io.net.Stream, comptime message: []const u8) void {
    wire.sendJsonStatus(stream, "400 Bad Request", "{\"error\":\"" ++ message ++ "\"}");
}

fn param(body: []const u8, query: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    return wire.urlDecode(wire.queryParam(body, key) orelse wire.queryParam(query, key) orelse return null, out);
}

fn status(stream: std.Io.net.Stream) void {
    var out: [12 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&out);
    w.writeAll("{\"tools\":[") catch return;
    for (pure.all, 0..) |id, index| {
        // Kick the version probe; this request reports what is known so far.
        tools.ensureProbed(id);
        const snap = tools.snapshot(id);
        const spec = pure.spec(id);
        if (index > 0) w.writeAll(",") catch return;
        w.writeAll("{\"id\":\"") catch return;
        wire.writeJsonString(&w, spec.slug);
        w.writeAll("\",\"name\":\"") catch return;
        wire.writeJsonString(&w, spec.name);
        w.writeAll("\",\"purpose\":\"") catch return;
        wire.writeJsonString(&w, spec.purpose);
        w.writeAll("\",\"state\":\"") catch return;
        w.writeAll(stateName(&snap, installer.busy(id))) catch return;
        w.writeAll("\",\"source\":\"") catch return;
        w.writeAll(@tagName(snap.source)) catch return;
        w.writeAll("\",\"version\":\"") catch return;
        wire.writeJsonString(&w, snap.version());
        w.writeAll("\",\"path\":\"") catch return;
        wire.writeJsonString(&w, snap.pathText());
        w.print("\",\"can_install\":{},\"install_size\":\"", .{installer.canInstall(id)}) catch return;
        wire.writeJsonString(&w, installer.sizeNote(id));
        w.writeAll("\",\"hint\":\"") catch return;
        wire.writeJsonString(&w, pure.installHint(id, tools.os));
        w.writeAll("\",\"install\":\"") catch return;
        w.writeAll(@tagName(installer.phase(id))) catch return;
        w.writeAll("\",\"message\":\"") catch return;
        var msg_buf: [200]u8 = undefined;
        wire.writeJsonString(&w, installer.message(id, &msg_buf));
        w.writeAll("\"}") catch return;
    }
    w.writeAll("]}") catch return;
    wire.sendJson(stream, out[0..w.end]);
}

/// One word a client can switch on.
fn stateName(snap: *const tools.Snapshot, busy: bool) []const u8 {
    if (busy) return "installing";
    if (!snap.resolved) return "checking";
    if (!snap.found()) return "missing";
    return switch (snap.probe) {
        .unknown, .running => "checking",
        .ok => "ready",
        .unusable => "unusable",
    };
}
