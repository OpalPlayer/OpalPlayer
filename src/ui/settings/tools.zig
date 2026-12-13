//! Settings › Tools: every helper program Opal runs, in one place.
//!
//! Each row shows what core/tools.zig resolved (where the program is, which
//! install it is, its version) and offers the one action that applies: install
//! Opal's own copy, update it, or point Opal at a copy of your own. The page
//! reads snapshots only; resolving, version probes and installs run on workers.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const icons = @import("icons");
const components = @import("../components.zig");
const state = @import("../../core/state.zig");
const theme = @import("../theme.zig");
const settings = @import("../settings.zig");
const cc = @import("../color_compat.zig");
const tools = @import("../../core/tools.zig");
const installer = @import("../../services/tool_install.zig");
const sectionHeader = settings.sectionHeader;

const pure = tools.pure;

// Custom-path editor (UI thread only): one row open at a time.
var editing: ?tools.Id = null;
var edit_buf: [512]u8 = @splat(0);
var edit_error: []const u8 = "";

pub fn renderToolsTab() void {
    installer.attach();
    sectionHeader("Helper tools", "Programs Opal runs for playback, downloads and servers. Your own install is used when there is one; otherwise Opal can install its own copy.", 60, @src());
    components.bodyText(@src(), "Installs are HTTPS downloads into Opal's own folder, verified before use. Nothing is installed until you press Install.", theme.colors.text_tertiary);

    var waiting = false;
    for (pure.all, 0..) |id, index| {
        if (index > 0) components.divider();
        waiting = renderTool(id, index) or waiting;
    }

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .x = 0, .y = theme.spacing.md, .w = 0, .h = 0 } });
        defer row.deinit();
        if (components.actionButton(@src(), "Check again", .secondary, 6090)) {
            tools.invalidateAll();
            waiting = true;
        }
    }

    sectionHeader("Servers Opal runs", "Background servers Opal downloads and starts for you. Each has its own page.", 61, @src());
    renderServers();

    // Probes and installs finish on workers; keep painting until they do.
    if (waiting) components.pollRefresh(150_000);
}

const Health = enum { checking, missing, ready, unusable, installing };

fn healthOf(snap: *const tools.Snapshot, busy: bool) Health {
    if (busy) return .installing;
    if (!snap.resolved) return .checking;
    if (!snap.found()) return .missing;
    return switch (snap.probe) {
        .unknown, .running => .checking,
        .ok => .ready,
        .unusable => .unusable,
    };
}

/// One tool. Returns true while the row is still waiting on a worker.
fn renderTool(id: tools.Id, index: usize) bool {
    // Fixture captures stay offline and identical on every machine.
    if (!builtin.is_test) tools.ensureProbed(id);
    const snap = tools.snapshot(id);
    const spec = pure.spec(id);
    const health = healthOf(&snap, installer.busy(id));
    const can_install = installer.canInstall(id);
    const id_base = 6100 + index * 20;

    var block = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = id_base,
        .expand = .horizontal,
        .padding = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = theme.spacing.sm },
    });
    defer block.deinit();

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        _ = dvui.label(@src(), "{s}", .{spec.name}, .{ .color_text = cc.wrap(theme.colors.text_primary), .gravity_y = 0.5 });
        if (snap.version().len > 0) {
            _ = dvui.label(@src(), "{s}", .{snap.version()}, .{
                .color_text = cc.wrap(theme.colors.text_tertiary),
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
            });
        }
        {
            var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            spacer.deinit();
        }
        switch (health) {
            .installing => components.statusPill("Installing…", .info),
            .checking => components.statusPill("Checking…", .info),
            .missing => components.statusPill("Not installed", .warn),
            .ready => components.statusPill("Ready", .success),
            .unusable => components.statusPill(if (id == .java) "Too old" else "Not working", .err),
        }
        if (can_install and (health == .missing or health == .unusable)) {
            if (components.actionButton(@src(), "Install", .primary, id_base + 1)) _ = installer.install(id);
        } else if (can_install and health == .ready and snap.source == .managed and tracksLatest(id)) {
            if (components.actionButton(@src(), "Update", .secondary, id_base + 2)) _ = installer.install(id);
        }
        if (snap.found()) {
            if (components.iconButton(@src(), icons.tvg.lucide.@"folder-open", "Open its folder", false)) openFolder(snap.pathText());
        }
        if (components.iconButton(@src(), icons.tvg.lucide.pencil, "Use a copy of your own", editing == id)) toggleEditor(id);
    }

    components.bodyText(@src(), spec.purpose, theme.colors.text_secondary);

    if (snap.found()) {
        var line: [tools.PATH_CAP + 48]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "{s} · {s}", .{ pure.sourceLabel(snap.source), snap.pathText() }) catch snap.pathText();
        components.bodyText(@src(), text, theme.colors.text_tertiary);
    }

    // Progress or the result of the last install.
    const phase = installer.phase(id);
    if (phase != .idle) {
        var msg_buf: [200]u8 = undefined;
        const msg = installer.message(id, &msg_buf);
        if (msg.len > 0) components.bodyText(@src(), msg, switch (phase) {
            .failed => theme.colors.danger,
            .done => theme.colors.success,
            else => theme.colors.text_secondary,
        });
    }

    switch (health) {
        .missing => {
            var hint_buf: [200]u8 = undefined;
            const hint = if (can_install)
                std.fmt.bufPrint(&hint_buf, "Opal can install it for you ({s}).", .{installer.sizeNote(id)}) catch ""
            else
                pure.installHint(id, tools.os);
            if (hint.len > 0) components.bodyText(@src(), hint, theme.colors.text_tertiary);
        },
        .unusable => {
            const why = if (id == .java)
                "Suwayomi needs Java 21 or newer. Opal can install its own runtime beside this one."
            else
                "The file is there but did not run. Install Opal's copy, or point to a working one.";
            components.bodyText(@src(), why, theme.colors.text_tertiary);
        },
        else => {},
    }

    if (editing == id) renderEditor(id, id_base);
    return health == .checking or health == .installing;
}

/// yt-dlp, Deno and gallery-dl follow their latest release; Java is pinned and
/// Python is an environment, so neither has an update action.
fn tracksLatest(id: tools.Id) bool {
    return id == .ytdlp or id == .deno or id == .gallery_dl;
}

fn openFolder(path: []const u8) void {
    const cut = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return;
    settings.openExternal(path[0..cut]);
}

fn toggleEditor(id: tools.Id) void {
    edit_error = "";
    if (editing == id) {
        editing = null;
        return;
    }
    editing = id;
    @memset(&edit_buf, 0);
    var current: [tools.PATH_CAP]u8 = undefined;
    const value = tools.customPath(id, &current);
    const n = @min(value.len, edit_buf.len - 1);
    @memcpy(edit_buf[0..n], value[0..n]);
}

fn renderEditor(id: tools.Id, id_base: usize) void {
    components.bodyText(@src(), "Full path to your own copy. Leave empty to let Opal find one.", theme.colors.text_secondary);
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();
    var entry = dvui.textEntry(@src(), .{ .text = .{ .buffer = &edit_buf } }, .{
        .id_extra = id_base + 5,
        .expand = .horizontal,
        .min_size_content = .{ .w = 250, .h = 20 },
        .color_fill = cc.wrap(theme.colors.bg_elevated),
        .color_border = cc.wrap(theme.colors.border_subtle),
        .color_text = cc.wrap(theme.colors.text_primary),
        .border = dvui.Rect.all(1),
        .corners = theme.dims.rad_sm,
    });
    entry.deinit();
    if (components.actionButton(@src(), "Save", .primary, id_base + 6)) {
        const value = std.mem.sliceTo(&edit_buf, 0);
        if (tools.setCustomPath(id, value)) |_| {
            edit_error = "";
            editing = null;
            state.showToast(if (value.len > 0) "Custom path saved" else "Custom path cleared");
        } else |err| edit_error = switch (err) {
            error.NotAbsolute => "Enter a full path, including the drive or leading slash.",
            error.NotFound => "No file at that path.",
            error.SaveFailed => "Could not save the path.",
        };
    }
    if (edit_error.len > 0) components.statusPill(edit_error, .err);
}

// ── Servers ──

fn renderServers() void {
    {
        const jackett = @import("../../services/jackett_server.zig");
        const snap = jackett.snapshot();
        const status = std.mem.sliceTo(&snap.status, 0);
        serverRow(
            "Jackett",
            "Torrent indexers for search",
            if (snap.ready) .running else if (snap.active) .starting else .stopped,
            status,
            6300,
        );
        if (server_clicked) jackett.openConnection();
    }
    components.divider();
    {
        const suwayomi = @import("../../services/suwayomi_server.zig");
        const st = suwayomi.statusEnum();
        serverRow(
            "Suwayomi",
            "Manga server that runs Mihon extensions",
            switch (st) {
                .running => .running,
                .downloading, .starting => .starting,
                .err, .no_java => .failed,
                .idle => .stopped,
            },
            suwayomi.statusText(),
            6320,
        );
        if (server_clicked) {
            state.app.plugin_tab = .suwayomi;
            state.app.router.navigate(.plugins);
        }
    }
}

const ServerState = enum { stopped, starting, running, failed };
var server_clicked: bool = false;

fn serverRow(name: []const u8, purpose: []const u8, server_state: ServerState, status: []const u8, id_base: usize) void {
    server_clicked = false;
    var block = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = id_base,
        .expand = .horizontal,
        .padding = .{ .x = 0, .y = theme.spacing.sm, .w = 0, .h = theme.spacing.sm },
    });
    defer block.deinit();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        _ = dvui.label(@src(), "{s}", .{name}, .{ .color_text = cc.wrap(theme.colors.text_primary), .gravity_y = 0.5 });
        {
            var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
            spacer.deinit();
        }
        switch (server_state) {
            .stopped => components.statusPill("Stopped", .info),
            .starting => components.statusPill("Starting…", .info),
            .running => components.statusPill("Running", .success),
            .failed => components.statusPill("Needs attention", .err),
        }
        server_clicked = components.actionButton(@src(), "Open", .secondary, id_base + 1);
    }
    components.bodyText(@src(), purpose, theme.colors.text_secondary);
    if (status.len > 0) components.bodyText(@src(), status, theme.colors.text_tertiary);
}
