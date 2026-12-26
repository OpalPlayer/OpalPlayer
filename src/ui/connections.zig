//! Connection management lives here; content destinations remain deep-linkable.
const brands = @import("brands.zig");
const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const surfaces = @import("service_surfaces.zig");
const components = @import("components.zig");
const jf = @import("../services/jellyfin.zig");
const plex = @import("../services/plex.zig");
const abs = @import("../services/audiobookshelf.zig");
const opds = @import("../services/opds.zig");
const music = @import("../services/music_subsonic.zig");
const Provider = enum { jellyfin, plex, audiobooks, reading, music, wallpapers, jackett };
const providers = [_]struct { id: Provider, name: []const u8, icon: []const u8, brand: ?brands.Brand = null, detail: []const u8, tab: state.DrawerTab }{
    .{ .id = .jellyfin, .name = "Jellyfin / Emby", .brand = .jellyfin, .icon = icons.tvg.lucide.tv, .detail = "Movies, TV & music", .tab = .Jellyfin },
    .{ .id = .plex, .name = "Plex", .brand = .plex, .icon = icons.tvg.lucide.play, .detail = "Movies, TV & music", .tab = .Plex },
    .{ .id = .audiobooks, .name = "Audiobookshelf", .brand = .audiobookshelf, .icon = icons.tvg.lucide.headphones, .detail = "Audiobooks & podcasts", .tab = .Audiobooks },
    .{ .id = .reading, .name = "Reading server", .icon = icons.tvg.lucide.@"book-open", .detail = "Komga · Kavita · Calibre · OPDS", .tab = .Opds },
    .{ .id = .music, .name = "Subsonic", .icon = icons.tvg.lucide.music, .detail = "Navidrome · Airsonic · music", .tab = .Music },
    .{ .id = .wallpapers, .name = "Wallpaper sources", .icon = icons.tvg.lucide.image, .detail = "Wallhaven · gallery-dl · accounts", .tab = .Wallpapers },
    .{ .id = .jackett, .name = "Torrent indexers", .icon = icons.tvg.lucide.magnet, .detail = "Jackett · configured trackers", .tab = .Search },
};
var editing: ?Provider = null;
var inline_editor: ?Provider = null;
pub fn resetEditorForTest() void {
    if (!@import("builtin").is_test) @compileError("test only");
    editing = null;
    inline_editor = null;
}
pub fn editWallpapers() void {
    editing = .wallpapers;
    state.app.router.navigate(.connect);
}
pub fn editJackett() void {
    editing = .jackett;
    state.app.router.navigate(.connect);
}

pub fn render() void {
    if (@import("profiles_ui.zig").blocksKid()) return;
    if (@import("../services/jackett_server.zig").takeConnectionRequest()) editing = .jackett;
    @import("../services/search.zig").invalidateConnectedFeed();
    renderProviders(&editing, .manage);
}

pub fn hasContentLibrary() bool {
    return isConnected(.jellyfin) or plex.connectionSnapshot().server_len > 0 or
        isConnected(.audiobooks) or isConnected(.reading) or isConnected(.music);
}

pub fn renderInline() void {
    if (@import("profiles_ui.zig").blocksKid()) return;
    renderProviders(&inline_editor, .setup);
}

pub fn renderLibrary() void {
    if (!hasContentLibrary()) {
        if (@import("../services/profiles.zig").runningIsKid()) {
            components.emptyState(icons.tvg.lucide.library, "No libraries connected", "Ask a grown-up to connect a library.");
        } else renderInline();
        return;
    }
    inline_editor = null;
    renderProviders(&inline_editor, .library);
}

pub fn closeInlineEditor() void {
    inline_editor = null;
}

// A personal library should still be useful before a server is connected.
// Reuse the Home rail so hidden titles, profile filtering and resume actions
// stay in sync across both entry points.
fn phoneLibrary(connected: bool, width: f32) void {
    const i18n = @import("../core/i18n.zig");
    const glyph = icons.tvg.lucide;
    var heading = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    dvui.labelNoFmt(@src(), i18n.t(.nav_library), .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = dvui.themeGet().font_heading.withWeight(.bold).withSize(24),
        .color_text = .{ .color = theme.colors.text_primary },
    });
    if (connected) {
        if (components.iconButtonTouch(@src(), glyph.search, "Browse all titles", 44, 20)) {
            const search = @import("../services/search.zig");
            search.clearShellSearch();
            search.setSearchScope(.all);
            state.navigateToTab(.Search);
        }
        if (!@import("../services/profiles.zig").runningIsKid() and components.iconButtonTouch(@src(), glyph.plus, "Manage sources", 44, 21)) state.app.router.navigate(.connect);
    }
    heading.deinit();

    const links = [_]struct { route: @import("../core/router.zig").Route, label: []const u8, icon: []const u8, accent: dvui.Color }{
        .{ .route = .watching, .label = i18n.t(.nav_watching), .icon = glyph.tv, .accent = theme.colors.accent },
        .{ .route = .downloads, .label = i18n.t(.nav_downloads), .icon = glyph.download, .accent = .{ .r = 76, .g = 200, .b = 181 } },
        .{ .route = .queue, .label = i18n.t(.nav_queue), .icon = glyph.@"list-video", .accent = .{ .r = 193, .g = 155, .b = 255 } },
        .{ .route = .history, .label = i18n.t(.nav_history), .icon = glyph.history, .accent = .{ .r = 255, .g = 161, .b = 112 } },
    };
    const columns: usize = if (width >= 588) 4 else if (width >= 254) 2 else 1;
    const w = @max(1, @floor(width / @as(f32, @floatFromInt(columns))) - 8);
    for (0..links.len / columns) |y| {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = y });
        defer row.deinit();
        for (links[y * columns ..][0..columns], 0..) |link, i| {
            const tint = theme.colors.bg_surface.lerp(link.accent, 0.18);
            var button: dvui.ButtonWidget = undefined;
            button.init(@src(), .{}, .{
                .id_extra = i,
                .label = .{ .text = link.label },
                .min_size_content = .{ .w = w, .h = 62 },
                .max_size_content = dvui.Options.MaxSize.width(w),
                .color_fill = .{ .color = tint },
                .color_fill_hover = .{ .color = tint },
                .color_fill_press = .{ .color = tint.lerp(link.accent, 0.20) },
                .corners = dvui.CornerRect.all(16),
                .padding = .{},
                .margin = dvui.Rect.all(4),
                .border = .{},
            });
            button.processEvents();
            button.drawBackground();
            var body = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .padding = dvui.Rect.all(10) });
            dvui.icon(@src(), link.label, link.icon, .{}, .{
                .color_text = .{ .color = link.accent },
                .min_size_content = .{ .w = 20, .h = 20 },
                .padding = .{},
                .gravity_y = 0.5,
            });
            const font = theme.mediaTitleFont(link.label, dvui.themeGet().font_body.withSize(13).withWeight(.bold));
            var buf: [256]u8 = undefined;
            dvui.labelNoFmt(@src(), components.twoLineTitle(link.label, font, @max(1, w - 50), &buf), .{}, .{
                .font = font,
                .color_text = .{ .color = theme.colors.text_primary },
                .padding = .{ .x = 8 },
                .gravity_y = 0.5,
            });
            body.deinit();
            if (button.clicked()) state.app.router.navigate(link.route);
            button.deinit();
        }
    }
    if (state.app.init_history_loaded) {
        const card_width = @import("home_pure.zig").phonePosterWidth(width, @import("media_card.zig").pure.MARGIN);
        _ = @import("home.zig").renderLibraryContinueRail(card_width);
    }
    dvui.labelNoFmt(@src(), if (connected) "Connected libraries" else "Connect a library", .{}, .{
        .font = dvui.themeGet().font_heading.withSize(17),
        .color_text = .{ .color = theme.colors.text_primary },
        .padding = .{ .x = 4, .y = 12, .h = 10 },
    });
}

fn renderProviders(editor: *?Provider, mode: enum { manage, setup, library }) void {
    if (editor.*) |provider| {
        var bar = @import("browse_filters.zig").begin(@src());
        if (components.iconButton(@src(), icons.tvg.lucide.@"arrow-left", "Connections", false)) editor.* = null;
        bar.deinit();
        switch (provider) {
            .jellyfin => @import("jellyfin_ui.zig").renderConnectionEditor(),
            .plex => {
                if (plex.isConnected()) {
                    if (components.actionButton(@src(), "Reconnect with Plex", .secondary, 0)) plex.connect();
                    if (components.actionButton(@src(), "Disconnect Plex", .secondary, 0)) plex.disconnect();
                } else plex.renderContent();
            },
            .audiobooks => abs.renderLoginForm(),
            .reading => opds.renderLoginForm(),
            .music => @import("settings.zig").renderMusicConnection(),
            .wallpapers => @import("../services/wallpapers.zig").renderConnections(),
            .jackett => @import("jackett_connection.zig").render(),
        }
        return;
    }
    const phone = @import("media_card.zig").phone();
    var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = if (phone) .auto_overlay else .auto }, .{ .expand = .both, .background = !phone });
    defer scroll.deinit();
    var content = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = dvui.Rect.all(12) });
    defer content.deinit();
    if (phone and state.app.router.current == .library and mode != .manage) {
        phoneLibrary(mode == .library, content.data().contentRect().w);
    } else if (mode == .library) {
        surfaces.heading(@src(), "Library", "Your connected sources");
        var bar = @import("browse_filters.zig").begin(@src());
        defer bar.deinit();
        if (components.actionButton(@src(), "Browse all titles", .primary, 501)) {
            const search = @import("../services/search.zig");
            search.clearShellSearch();
            search.setSearchScope(.all);
            state.navigateToTab(.Search);
        }
        if (!@import("../services/profiles.zig").runningIsKid() and components.actionButton(@src(), "Manage sources", .secondary, 502)) state.app.router.navigate(.connect);
    } else if (mode == .setup) {
        surfaces.heading(@src(), "Connect a library", "Choose a service to see its content here.");
    } else {
        var active: usize = 0;
        for (providers) |provider| if (isConnected(provider.id)) {
            active += 1;
        };
        var count_buf: [40]u8 = undefined;
        surfaces.heading(@src(), "Your connections", std.fmt.bufPrint(&count_buf, "{d} of {d} configured", .{ active, providers.len }) catch "Libraries");
    }
    const cards: ?*dvui.FlexBoxWidget = if (phone) null else dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal });
    defer if (cards) |grid| grid.deinit();
    const available = if (cards) |grid| @max(270, grid.data().contentRect().w) else 0;
    const columns = @max(1, @min(3, @floor(available / 310)));
    const card_width = @max(220, available / columns - 46);

    for (providers, 0..) |provider, i| {
        // Library setup should only offer services that can populate the library.
        if (mode != .manage and (provider.id == .wallpapers or provider.id == .jackett)) continue;
        const connected = isConnected(provider.id);
        if (mode == .library and !connected and !(provider.id == .plex and plex.connectionSnapshot().server_len > 0)) continue;
        const tint: dvui.Color = switch (provider.id) {
            .jellyfin => .{ .r = 164, .g = 136, .b = 240, .a = 255 },
            .plex => .{ .r = 224, .g = 174, .b = 63, .a = 255 },
            .audiobooks => .{ .r = 210, .g = 150, .b = 111, .a = 255 },
            .reading, .wallpapers, .jackett => theme.colors.accent,
            .music => .{ .r = 208, .g = 134, .b = 178, .a = 255 },
        };
        if (phone) {
            const browse = connected or mode == .library;
            const glyph = if (provider.brand) |brand| brands.icon(brand) else provider.icon;
            switch (providerRow(i, provider.name, glyph, tint, browse, connected and mode != .library)) {
                .none => {},
                .edit => editor.* = provider.id,
                .browse => {
                    if (provider.id == .music) _ = music.selectSource(music.SRC_SUBSONIC);
                    state.navigateToTab(provider.tab);
                },
            }
            continue;
        }
        var card = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = i,
            .min_size_content = .{ .w = card_width, .h = 184 },
            .max_size_content = .{ .w = card_width, .h = std.math.floatMax(f32) },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .corners = theme.dims.rad_md,
            .border = dvui.Rect.all(1),
            .color_border = @import("color_compat.zig").wrap(tint.opacity(if (connected) 0.5 else 0.22)),
            .padding = dvui.Rect.all(16),
            .margin = dvui.Rect.all(4),
        });
        var logo_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 12 } });
        surfaces.iconTile(@src(), if (provider.brand) |brand| brands.icon(brand) else provider.icon, tint, 30);
        if (provider.id == .jellyfin) dvui.icon(@src(), "Emby", brands.icon(.emby), .{}, .{ .min_size_content = theme.iconSize(.sm), .color_text = @import("color_compat.zig").wrap(tint), .gravity_y = 0.5, .margin = .{ .x = 8 } });
        var fill = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        fill.deinit();
        surfaces.badge(@src(), if (connected) (if (provider.id == .music or provider.id == .jackett) "Configured" else "Connected") else "Set up", if (connected) theme.colors.success else theme.colors.text_secondary);
        logo_row.deinit();
        dvui.labelNoFmt(@src(), provider.name, .{}, .{ .font = dvui.themeGet().font_heading, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .padding = dvui.Rect.all(0), .margin = .{ .h = 6 } });
        components.bodyText(@src(), provider.detail, theme.colors.text_secondary);
        var server_buf: [256]u8 = undefined;
        const server = switch (provider.id) {
            .wallpapers => "wallhaven.cc",
            .jackett => @import("../core/source_config.zig").copyValue("jackett", "base", &server_buf) orelse "",
            .jellyfin => blk: {
                const snap = jf.connectionSnapshot();
                @memcpy(server_buf[0..snap.server_len], snap.server[0..snap.server_len]);
                break :blk server_buf[0..snap.server_len];
            },
            .plex => blk: {
                const snap = plex.connectionSnapshot();
                @memcpy(server_buf[0..snap.server_len], snap.server[0..snap.server_len]);
                break :blk server_buf[0..snap.server_len];
            },
            .audiobooks => blk: {
                const snap = abs.connectionSnapshot();
                @memcpy(server_buf[0..snap.server_len], snap.server[0..snap.server_len]);
                break :blk server_buf[0..snap.server_len];
            },
            .reading => blk: {
                const snap = opds.connectionSnapshot();
                @memcpy(server_buf[0..snap.server_len], snap.server[0..snap.server_len]);
                break :blk server_buf[0..snap.server_len];
            },
            .music => @import("../core/source_config.zig").copyValue("subsonic", "base", &server_buf) orelse "",
        };
        if (server.len > 0) {
            const start = if (std.mem.indexOf(u8, server, "://")) |offset| offset + 3 else 0;
            const end = std.mem.indexOfAnyPos(u8, server, start, "/?#") orelse server.len;
            const authority = server[start..end];
            const host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |offset| authority[offset + 1 ..] else authority;
            dvui.labelNoFmt(@src(), host, .{}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary) });
        }
        var space = dvui.box(@src(), .{}, .{ .expand = .vertical });
        space.deinit();
        var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .y = 10 } });
        if (mode != .library and components.actionButton(@src(), if (connected) "Edit" else "Connect", .secondary, i)) editor.* = provider.id;
        if ((connected or mode == .library) and components.actionButton(@src(), "Browse", .primary, i + 100)) {
            if (provider.id == .music) _ = music.selectSource(music.SRC_SUBSONIC);
            state.navigateToTab(provider.tab);
        }
        actions.deinit();
        card.deinit();
    }
    if (mode != .manage) return;
    if (phone) {
        if (providerRow(99, "Open Library", icons.tvg.lucide.layers, theme.colors.accent, true, false) == .browse) state.app.router.navigate(.library);
        return;
    }
    var together = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = 99,
        .min_size_content = .{ .w = card_width, .h = 184 },
        .max_size_content = .{ .w = card_width, .h = std.math.floatMax(f32) },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.accent.opacity(0.08)),
        .border = dvui.Rect.all(1),
        .color_border = @import("color_compat.zig").wrap(theme.colors.accent.opacity(0.25)),
        .corners = theme.dims.rad_md,
        .padding = dvui.Rect.all(16),
        .margin = dvui.Rect.all(4),
    });
    surfaces.iconTile(@src(), icons.tvg.lucide.layers, theme.colors.accent, 30);
    dvui.labelNoFmt(@src(), "One library", .{}, .{ .font = dvui.themeGet().font_heading, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary), .padding = dvui.Rect.all(0), .margin = .{ .y = 12, .h = 6 } });
    components.bodyText(@src(), "Browse all connected libraries.", theme.colors.text_secondary);
    var fill = dvui.box(@src(), .{}, .{ .expand = .vertical });
    fill.deinit();
    if (components.actionButton(@src(), "Open Library", .primary, 99)) state.app.router.navigate(.library);
    together.deinit();
}

/// On phones a provider has one primary action across the whole row. A
/// configured source in Manage also has its own independent edit target.
fn providerRow(id: usize, name: []const u8, glyph: []const u8, tint: dvui.Color, browse: bool, editable: bool) enum { none, edit, browse } {
    const cc = @import("color_compat.zig");
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id,
        .expand = .horizontal,
        .background = true,
        .color_fill = cc.wrap(theme.colors.bg_surface.lerp(tint, 0.055)),
        .corners = dvui.CornerRect.all(14),
        .margin = .{ .h = theme.spacing.sm },
        .padding = dvui.Rect.all(theme.spacing.xs),
    });
    defer row.deinit();
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .label = .{ .text = name },
        .expand = .horizontal,
        .min_size_content = .{ .h = 44 },
        .color_fill = cc.wrap(theme.transparent),
        .color_fill_hover = cc.wrap(theme.transparent),
        .color_fill_press = cc.wrap(theme.colors.bg_pressed),
        .border = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .padding = .{ .x = theme.spacing.sm, .w = theme.spacing.sm },
        .corners = theme.dims.rad_sm,
    });
    button.processEvents();
    button.drawBackground();
    var body = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    dvui.icon(@src(), name, glyph, .{}, .{
        .color_text = cc.wrap(tint),
        .min_size_content = .{ .w = 24, .h = 24 },
        .max_size_content = .{ .w = 24, .h = 24 },
        .gravity_y = 0.5,
    });
    dvui.labelNoFmt(@src(), name, .{}, .{
        .expand = .horizontal,
        .color_text = cc.wrap(theme.colors.text_primary),
        .gravity_y = 0.5,
        .margin = .{ .x = theme.spacing.md },
    });
    dvui.icon(@src(), if (browse) "Browse" else "Connect", if (browse) icons.tvg.lucide.@"chevron-right" else icons.tvg.lucide.plus, .{}, .{
        .color_text = cc.wrap(if (browse) theme.colors.text_secondary else theme.colors.accent),
        .min_size_content = theme.iconSize(.sm),
        .max_size_content = dvui.Options.MaxSize.size(theme.iconSize(.sm)),
        .gravity_y = 0.5,
    });
    body.deinit();
    button.drawFocus();
    const clicked = button.clicked();
    button.deinit();
    if (editable and components.iconButtonTouch(@src(), icons.tvg.lucide.pencil, "Edit connection", 44, 18)) return .edit;
    if (!clicked) return .none;
    return if (browse) .browse else .edit;
}

fn isConnected(provider: Provider) bool {
    return switch (provider) {
        .jellyfin => jf.connectionSnapshot().connected,
        .plex => plex.isConnected(),
        .audiobooks => abs.connectionSnapshot().connected,
        .reading => opds.connectionSnapshot().connected,
        .music => music.universalConfigured(music.SRC_SUBSONIC),
        .wallpapers => @import("../services/gallerydl.zig").available(),
        .jackett => @import("jackett_connection.zig").configured(),
    };
}
