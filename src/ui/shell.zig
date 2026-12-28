//! Page-shell — the website-like navigation root (redesign P0–P4).
//!
//! One browsing row (destination · omnibox · filters · More) over
//! a content region that swaps full pages by route, plus a docked mini-player
//! so playback continues while browsing. Page bodies reuse the exact drawer
//! content renderers via `drawer.renderTabContent`. Driven by `state.app.router`.
//!
//! Rules: SVG (lucide TVG) icons only — never emojis.

const brands = @import("brands.zig");
const page_controls = @import("browse_filters.zig");
const std = @import("std");
const i18n = @import("../core/i18n.zig");
const dvui = @import("dvui");
const icons = @import("icons");
const theme = @import("theme.zig");
const components = @import("components.zig");
const drawer = @import("drawer.zig");
const footer = @import("footer.zig");
const header = @import("header.zig");
const state = @import("../core/state.zig");
const router = @import("../core/router.zig");
const Route = router.Route;

const search_mod = @import("../services/search.zig");
const browser = @import("../services/browser.zig");
const browser_pure = @import("../services/browser_pure.zig");

const sidebar_layout = @import("shell_layout_pure.zig");
const shell_tabs = @import("shell_tabs_pure.zig");
var sidebar_collapsed = false;
var sidebar_toggle_rect: dvui.Rect.Physical = .{};
pub fn sidebarToggleBoundsForTest() dvui.Rect.Physical {
    return sidebar_toggle_rect;
}
var sidebar_hover_expanded = false;
var sidebar_user_expanded: ?bool = null;
var sidebar_fixture: ?bool = null;
var sidebar_scroll: dvui.ScrollInfo = .{};
var sidebar_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var anime_sidebar_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
pub var listen_heading_for_test: dvui.Rect.Physical = .{};
var primary_sidebar_rects: [3]dvui.Rect.Physical = @splat(.{});
pub fn sidebarPrimaryBoundsForTest() [3]dvui.Rect.Physical {
    return primary_sidebar_rects;
}
pub fn sidebarAnimeBoundsForTest() dvui.Rect.Physical {
    return anime_sidebar_rect;
}
var content_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var more_rect: dvui.Rect.Physical = .{};
pub fn moreBoundsForTest() dvui.Rect.Physical {
    return more_rect;
}
pub fn setSidebarFixtureForTest(expanded: ?bool) void {
    if (!@import("builtin").is_test) return;
    sidebar_fixture = expanded;
    sidebar_collapsed = false;
    sidebar_user_expanded = null;
    sidebar_hover_expanded = false;
    sidebar_scroll = .{};
    sidebar_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
}
pub fn sidebarBoundsForTest() struct { sidebar: dvui.Rect.Physical, content: dvui.Rect.Physical } {
    return .{ .sidebar = sidebar_rect, .content = content_rect };
}

const transparent = theme.transparent;

var player_top_chrome_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
/// Hosts that draw their own player top bar (iOS) register it here so the
/// full-pane click catchers under it leave its taps alone.
pub fn setPlayerTopChrome(r: dvui.Rect.Physical) void {
    player_top_chrome_rect = r;
}

fn browserToolbarActive() bool {
    return state.app.router.current == .browse and state.app.browse_source == .Web and @import("browser_hub.zig").browsing();
}

pub fn mouseInPlayerTopChrome(p: dvui.Point.Physical) bool {
    // Fullscreen omits this layer. Do not let its last rendered rectangle
    // remain as an invisible click blocker over the video.
    if (state.app.fullscreen_player_idx != null or state.app.frame_focus) return false;
    const r = player_top_chrome_rect;
    return p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h;
}

// Sub-navigation selections live in state.app (so any service can navigate to
// a Browse/Library/System sub-tab via state.navigateToTab without importing shell).

/// Frame entry — called from appFrame when page_shell_enabled.
/// Unsafe edges supplied by a mobile host (notch, home indicator, on-screen
/// keyboard) in natural units. Desktop leaves these zero.
pub var host_insets: @import("mobile_layout_pure.zig").Insets = .{};
/// iOS: height (pt) of the strip beside the Dynamic Island / notch. When set,
/// the brand, sidebar toggle and More menu move into it (flanking the cutout)
/// and the top row keeps the full width for the query. 0 = no cutout band.
pub var cutout_band: f32 = 0;
const rail_pure = @import("rail_autohide_pure.zig");
var rail_auto: rail_pure.State = .{};
var rail_last_route: ?Route = null;
var tab_swipe_start: ?dvui.Point.Physical = null;
var revealing_tabs = false;

fn trackRailAutohide() void {
    const was = rail_auto.visible;
    if (rail_last_route != state.app.router.current) {
        rail_last_route = state.app.router.current;
        tab_swipe_start = null;
        revealing_tabs = false;
        rail_pure.update(&rail_auto, .route_changed);
    }
    const scale = dvui.windowNaturalScale() * @max(0.1, state.app.ui_scale);
    const phone = phoneLayout();
    for (dvui.events()) |*e| {
        if (e.evt != .mouse or !e.evt.mouse.button.touch()) continue;
        const me = e.evt.mouse;
        if (phone) {
            if (me.button != .touch0) {
                if (me.action == .press) tab_swipe_start = null;
                continue;
            }
            switch (me.action) {
                .press => {
                    tab_swipe_start = null;
                    revealing_tabs = false;
                    if (phone_hub != .none or host_insets.bottom > 0 or immersiveReaderOpen()) continue;
                    const bottom = (dvui.windowRectPixels().h - me.p.y) / dvui.windowNaturalScale();
                    if (!rail_auto.visible and phone_nav.revealsBar(bottom)) {
                        // The reveal gesture must not activate the tab under it.
                        revealing_tabs = true;
                        e.handled = true;
                    } else if (!rail_auto.visible or bottom > phone_nav.BAR_HEIGHT + phone_nav.bottomPad(safe_bottom)) {
                        tab_swipe_start = me.p;
                    }
                },
                .release => {
                    if (revealing_tabs) {
                        e.handled = true;
                        rail_auto.visible = true;
                    } else if (tab_swipe_start) |start| {
                        rail_auto.visible = phone_nav.afterSwipe(rail_auto.visible, (me.p.x - start.x) / scale, (me.p.y - start.y) / scale);
                    }
                    revealing_tabs = false;
                    tab_swipe_start = null;
                },
                else => {},
            }
            continue;
        }
        switch (me.action) {
            .press => {
                rail_pure.update(&rail_auto, .{ .press = me.p.x / scale - host_insets.left });
            },
            .motion => |d| rail_pure.update(&rail_auto, .{ .motion = d.y / scale }),
            else => {},
        }
    }
    if (was != rail_auto.visible) dvui.refresh(null, @src(), null);
}

// ── Phone navigation (mobile builds, phone-sized screens) ──
// A bottom tab bar replaces the left rail; Browse and More open full-screen
// destination hubs in the content area. Decisions live in phone_nav_pure.zig.
const phone_nav = @import("phone_nav_pure.zig");
/// iOS home-indicator safe inset (pt). The tab bar's fill runs under it.
pub var safe_bottom: f32 = 0;
var phone_hub: phone_nav.Hub = .none;
/// Last frame's page-body top and the height of the bars below it (phones).
var phone_body_y: f32 = 0;
var phone_below_h: f32 = 0;
/// Route + source the hub was opened over; navigating anywhere closes it.
var phone_hub_route: Route = .home;
var phone_hub_source: state.DrawerTab = .TMDB;
var phone_tab_rects: [phone_nav.tabs.len]dvui.Rect.Physical = @splat(.{});

fn phoneLayout() bool {
    if (comptime !@import("../core/platform_pure.zig").mobile) return false;
    const r = dvui.windowRect();
    return phone_nav.usePhoneNav(true, r.w, r.h);
}
/// True while the bottom tab bar (not the rail) owns navigation.
pub fn phoneNavActive() bool {
    return phoneLayout();
}
/// Last drawn tab rect (zero while the bar is hidden) — the iOS UI walk taps it.
pub fn phoneTabBounds(tab: phone_nav.Tab) dvui.Rect.Physical {
    return phone_tab_rects[@backingInt(tab)];
}
pub fn phoneHubOpen() phone_nav.Hub {
    return phone_hub;
}
/// Back closes an open Browse/More hub before navigating. True if it did.
pub fn closePhoneHub() bool {
    if (phone_hub == .none) return false;
    phone_hub = .none;
    dvui.refresh(null, @src(), null);
    return true;
}
pub fn readingPeekTopForTest() bool {
    return reading_peek.top and top_peek_window != null;
}

pub fn readingChromeHiddenForTest() bool {
    return !rail_auto.visible;
}

/// macOS unified title bar: room (pt) kept free for the window buttons at the
/// left of the top bar. 0 = native title bar (default).
pub var mac_titlebar_inset: f32 = 0;

/// Desktop reading-mode peek (overlay reveal) state; pointer in natural pt.
var reading_pointer: struct { x: f32 = 1e9, y: f32 = 1e9 } = .{};
var reading_peek: rail_pure.Peek = .{};
var top_peek_rect: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var top_peek_window: ?dvui.Id = null;
const TOP_PEEK_H: f32 = 44;

/// Off in native fixtures: their wheel-then-click scripts assume fixed chrome.
pub var desktop_reading_autohide: bool = !@import("builtin").is_test;

/// Desktop: reading (wheel/trackpad scrolling down) folds the top bar and the
/// collapsed rail away so content gets the whole window; scrolling up, resting
/// the pointer on the top/left edge, typing, or navigating brings them back.
/// Same hysteresis as the touch rail (rail_autohide_pure.zig).
fn trackDesktopChromeAutohide() void {
    const was = rail_auto.visible;
    if (rail_last_route != state.app.router.current) {
        rail_last_route = state.app.router.current;
        rail_pure.update(&rail_auto, .route_changed);
    }
    const scale = dvui.windowNaturalScale() * @max(0.1, state.app.ui_scale);
    for (dvui.events()) |e| {
        switch (e.evt) {
            .mouse => |me| switch (me.action) {
                // dvui: wheel_y > 0 scrolls up; the pure model wants "reading down".
                .wheel_y => |wy| rail_pure.update(&rail_auto, .{ .scroll = -wy / scale }),
                // Edges peek (overlay) instead of reflowing — see reading_peek.
                .position => reading_pointer = .{ .x = me.p.x / scale - host_insets.left, .y = me.p.y / scale - host_insets.top },
                else => {},
            },
            // Typing reveals the chrome — unless it is going into a peek
            // overlay, which must keep its focused field in place.
            .key => |ke| if (ke.action == .down and !reading_peek.top and !reading_peek.left) rail_pure.update(&rail_auto, .route_changed),
            .text => if (!reading_peek.top and !reading_peek.left) rail_pure.update(&rail_auto, .route_changed),
            else => {},
        }
    }
    if (was != rail_auto.visible) dvui.refresh(null, @src(), null);
}

fn hostWindowRect() dvui.Rect.Natural {
    var r = dvui.windowRect();
    r.x += host_insets.left;
    r.y += host_insets.top;
    r.w = @max(1, r.w - host_insets.left - host_insets.right);
    r.h = @max(1, r.h - host_insets.top - host_insets.bottom);
    return r;
}

pub fn render() !void {
    // Hand the finished frame's title-bar row to the window hit-test.
    defer @import("titlebar.zig").publishHitRegions();
    if (@import("builtin").is_test) sidebar_toggle_rect = .{};
    // Player popovers and panels are route-bound. Leaving Now Playing must not
    // leave an invisible modal armed that reappears on the next visit or eats
    // the first click on another page.
    if (state.app.router.current != .player) {
        footer.closePickers();
        state.app.playlist_drawer_open = false;
        state.app.media_info_open = false;
        state.app.stats_overlay_open = false;
    }

    const live_width = @import("../core/scale_pure.zig").layoutUnits(hostWindowRect().w, state.app.ui_scale);
    const titlebar = @import("titlebar.zig");
    // The page shell carries the window controls in its own top row, so no
    // separate strip takes height (titlebar.render is a no-op here).
    const titlebar_in_flow = titlebar.active() and !titlebar.inlineControls() and state.app.router.current != .player;
    const live_height = @import("../core/scale_pure.zig").layoutUnits(
        @max(1, hostWindowRect().h - @as(f32, if (titlebar_in_flow) titlebar.HEIGHT else 0)),
        state.app.ui_scale,
    );
    var root = dvui.box(@src(), .{ .dir = .vertical }, .{
        // Page minimum widths must not push navigation beyond the window.
        .min_size_content = .{ .w = live_width, .h = live_height },
        .max_size_content = .{ .w = live_width, .h = live_height },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
    });
    defer root.deinit();

    // Responsive breakpoints use the live OS window, not this root widget's
    // previous-frame rect. The latter could leave the outgoing navbar mounted
    // after resize and push More off-screen until a later repaint.
    // The OS-point compact tier also activates if a large user scale leaves
    // too few layout units for the desktop nav's minimum child widths.
    //   compact: icon-only destination and search tools;
    //   narrow: a tighter omnibox;
    //   tiny: the densest complete shell.
    // This shell renders inside dvui.scale(ui_scale), so convert OS window
    // dimensions before comparing either point or layout-unit thresholds.
    const scale_pure = @import("../core/scale_pure.zig");
    const window_rect = hostWindowRect();
    const w = scale_pure.layoutUnits(window_rect.w, state.app.ui_scale);
    const compact = scale_pure.needsCompactNav(w, state.app.ui_scale);
    const narrow = scale_pure.isNarrow(w, state.app.ui_scale) or w < 1200;
    const tiny = scale_pure.isTiny(w, state.app.ui_scale);

    // A breakpoint swap changes the navbar's child set and therefore its
    // measured minimum size. Give dvui one explicit convergence frame so a
    // resize cannot stop with the outgoing layout's cached width.
    const ResponsiveState = struct {
        var last_tier: u3 = 7;
    };
    const tier: u3 = if (tiny) 3 else if (compact) 2 else if (narrow) 1 else 0;
    if (ResponsiveState.last_tier != tier) {
        ResponsiveState.last_tier = tier;
        dvui.refresh(null, @src(), null);
    }
    const phone = phoneLayout();
    // A hub belongs to the page it was opened over: any navigation (or a
    // rotation into the tablet layout) closes it.
    if (phone_hub != .none and (!phone or state.app.router.current != phone_hub_route or state.app.browse_source != phone_hub_source)) phone_hub = .none;

    const wallpaper = @import("../services/wallpapers.zig");
    if (wallpaper.focusedPreview()) {
        wallpaper.renderContent();
        return;
    }

    // Immersive playback: on the Player route, give the video the whole window by
    // hiding the top nav (and compact bottom tabs) once the viewer goes idle or
    // enters fullscreen — parity with the legacy layout's chrome auto-hide
    // (main.zig). Scoped to .player so the nav never vanishes while browsing with
    // a background player. Mouse motion bumps last_mouse_move_ms → reveals it.
    const autohide = @import("chrome_autohide.zig");
    const fullscreen = state.app.fullscreen_player_idx != null;
    var idle_ms: i64 = 0;
    var hide_eligible = false; // idle threshold crossed → nav fading or hidden
    if (state.app.router.current == .player) {
        var playing_video = false;
        if (state.app.active_player_idx < state.app.players.items.len) {
            const ap = state.app.players.items[state.app.active_player_idx];
            playing_video = ap.texture != null and !ap.cached_paused;
        }
        const now_ms = @import("../core/io_global.zig").milliTimestamp();
        idle_ms = now_ms - state.app.last_mouse_move_ms;
        hide_eligible = autohide.shouldHideChrome(.{
            .playing_video = playing_video,
            // Player has no query field; a retained browsing query must not
            // prevent playback chrome from hiding.
            .typing = false,
            .idle_ms = idle_ms,
            .threshold_ms = autohide.DEFAULT_THRESHOLD_MS,
        });
    }
    const immersive = state.app.router.current == .player and (state.app.frame_focus or autohide.playerImmersive(fullscreen, hide_eligible, idle_ms));

    if (state.app.router.current == .player) {
        // Player is a true layer stack: the video owns the entire route and
        // chrome is painted above it. Neither the nav nor the transport panel
        // participates in layout, so showing controls never resizes the frame.
        var nav_alpha: f32 = 1.0;
        if (hide_eligible and !immersive) {
            const t = @as(f32, @floatFromInt(idle_ms - autohide.DEFAULT_THRESHOLD_MS)) / @as(f32, @floatFromInt(autohide.FADE_MS));
            nav_alpha = 1.0 - std.math.clamp(t, 0.0, 1.0);
            dvui.refresh(null, @src(), null);
        }

        var stage = dvui.overlay(@src(), .{ .expand = .both });
        try renderPage(.player);

        if (!immersive) {
            const prev_alpha = dvui.alpha(nav_alpha);
            var top_chrome = dvui.overlay(@src(), .{
                .min_size_content = .{ .w = 0, .h = 84 },
                .expand = .horizontal,
                .gravity_y = 0.0,
            });
            // Keep the painted fade outside the navigation hit targets.
            paintPlayerHeader(top_chrome.data().contentRectScale().r);
            var chrome_controls = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .gravity_y = 0.0,
            });
            // The player's top row carries the window controls too, inside
            // this overlay, so the video extends behind all top chrome.
            renderPlayerTopNav();
            player_top_chrome_rect = chrome_controls.data().borderRectScale().r;
            chrome_controls.deinit();
            top_chrome.deinit();
            dvui.alphaSet(prev_alpha);
        }
        stage.deinit();

        header.renderStreamKeyPopoverIfOpen();
        return;
    }

    if (cutout_band > 0) renderCutoutBand(compact);
    // Desktop reading mode: chrome folds away while scrolling down a page.
    const desktop = !(comptime @import("../core/platform_pure.zig").mobile);
    if (desktop and desktop_reading_autohide) trackDesktopChromeAutohide();
    const reading_hides_chrome = desktop and desktop_reading_autohide and !rail_auto.visible and !browserToolbarActive() and !state.app.is_headless;
    if (reading_hides_chrome) {
        const prev = reading_peek;
        const keep_top = top_peek_window != null and dvui.focusedSubwindowId() == top_peek_window.?;
        reading_peek = rail_pure.peekFor(prev, reading_pointer.x, reading_pointer.y, TOP_PEEK_H * state.app.ui_scale, sidebar_layout.layout(live_width, false, true).sidebar * state.app.ui_scale, keep_top, sidebar_hover_expanded and dvui.focusedSubwindowId() != dvui.subwindowCurrentId());
        if (prev.top != reading_peek.top or prev.left != reading_peek.left) dvui.refresh(null, @src(), null);
    } else reading_peek = .{};
    if (!immersive and !reading_hides_chrome) {
        // Fade the nav out over the same window as the control-bar fade
        // (footer.zig) instead of popping in one frame — a chrome layer
        // vanishing instantly above a smooth fade reads as a glitch. Self-
        // drive repaints through the fade window so it animates even when
        // nothing else requests frames (audio-only / buffering playback).
        var nav_alpha: f32 = 1.0;
        if (hide_eligible and !fullscreen) {
            const t = @as(f32, @floatFromInt(idle_ms - autohide.DEFAULT_THRESHOLD_MS)) / @as(f32, @floatFromInt(autohide.FADE_MS));
            nav_alpha = 1.0 - std.math.clamp(t, 0.0, 1.0);
            dvui.refresh(null, @src(), null);
        }
        const prev_alpha = dvui.alpha(nav_alpha);
        renderTopNav(compact, narrow);
        dvui.alphaSet(prev_alpha);
        if (browserToolbarActive()) @import("browser_tabs.zig").render();
    }

    {
        // The Player route owns its full bleed (video grid); every other page
        // gets a consistent gutter so content never sits flush to the window edge.
        const r = state.app.router.current;
        const base_layout = sidebar_layout.layout(live_width, sidebar_collapsed, sidebar_fixture orelse sidebar_user_expanded);
        // Touch has no hover: the last tap point would pin the peek open.
        const peek = !(comptime @import("../core/platform_pure.zig").mobile) and live_width >= 400 and
            ((reading_hides_chrome and reading_peek.left) or
                (!base_layout.expanded and sidebar_rect.w > 0 and sidebar_rect.contains(dvui.currentWindow().mouse_pt)));
        if (peek != sidebar_hover_expanded) {
            sidebar_hover_expanded = peek;
            dvui.refresh(null, @src(), null);
        }
        // Hover is an overlay. Only a pinned sidebar reserves content width.
        var nav_layout = base_layout;
        // Touch: the collapsed rail hides while reading and returns on
        // scroll-up / left-edge touch / navigation (rail_autohide_pure.zig).
        if (comptime @import("../core/platform_pure.zig").mobile) {
            trackRailAutohide();
            // Phones: the bottom tab bar replaces the rail entirely.
            if (phone or (!base_layout.expanded and !rail_auto.visible)) nav_layout = .{ .sidebar = 0, .content = live_width, .expanded = false };
        } else if (reading_hides_chrome) {
            nav_layout = .{ .sidebar = 0, .content = live_width, .expanded = false };
            // The rail is gone: a stale rect must not trigger a hover peek.
            sidebar_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        }
        // A squeezed dock must never set the next frame's page height.
        const fixed_phone = phone and @import("builtin").os.tag == .ios;
        const tabs_h = if (fixed_phone and phoneTabsVisible())
            phone_nav.BAR_HEIGHT + 1 + phone_nav.bottomPad(safe_bottom) / @max(0.1, state.app.ui_scale)
        else
            0;
        const dock_h = if (fixed_phone and r != .player and anyHasMedia()) footer.phoneDockHeight() else 0;
        const dock_pad = if (dock_h > 0 and tabs_h == 0 and host_insets.bottom == 0) phone_nav.bottomPad(safe_bottom) / @max(0.1, state.app.ui_scale) else 0;
        const below_h = if (fixed_phone) tabs_h + dock_h + dock_pad else phone_below_h;
        const body_max_h: f32 = if (phone) phone_nav.bodyMaxHeight(dvui.parentGet().data().contentRect().h, phone_body_y, below_h) else std.math.floatMax(f32);
        var body = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .expand = .both,
            .min_size_content = .{ .w = live_width, .h = if (fixed_phone) body_max_h else 0 },
            .max_size_content = .{ .w = live_width, .h = body_max_h },
        });
        defer body.deinit();
        phone_body_y = body.data().rect.y;
        if (nav_layout.sidebar > 0) renderSidebar(nav_layout);
        // Reading mode has no rail: a left-edge peek anchors to the body's edge.
        const rail_rect = if (reading_hides_chrome) dvui.Rect.Physical{ .x = body.data().contentRectScale().r.x, .y = body.data().contentRectScale().r.y, .w = 0, .h = body.data().contentRectScale().r.h } else sidebar_rect;
        // Tight gutter so content fills the window (Browse/grids especially);
        // the player still bleeds edge-to-edge.
        const gutter: f32 = if (r == .player or browserToolbarActive()) 0 else if (tiny) theme.spacing.xs else theme.spacing.sm;
        var content = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .min_size_content = .{ .w = nav_layout.content - gutter * 2, .h = 0 },
            .max_size_content = .{ .w = @max(0, nav_layout.content - gutter * 2), .h = std.math.floatMax(f32) },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_deep),
            .padding = .{ .x = gutter, .y = if (r == .player or browserToolbarActive()) 0 else theme.spacing.xs, .w = gutter, .h = 0 },
        });
        errdefer content.deinit();
        content_rect = content.data().borderRectScale().r;
        // Fade each page in on navigation. id_extra keyed on the route AND the
        // active sub-tab so the AnimateWidget gets a fresh id per destination →
        // firstFrame true → the fade re-triggers on top-nav changes and on
        // Browse/Library/System sub-tab switches alike (previously sub-tab
        // swaps popped while route swaps faded). The Player route bleeds edge-
        // to-edge and must appear instantly (no flash over the video), so it
        // skips.
        if (r == .player) {
            try renderPage(r);
        } else {
            const sub_key: usize = switch (r) {
                .browse => @backingInt(state.app.browse_source),
                .system => @backingInt(state.app.system_tab),
                .plugins => @backingInt(state.app.plugin_tab),
                else => 0,
            };
            // A phone hub (Browse / More) fades in like a page of its own.
            const hub_key: usize = switch (phone_hub) {
                .none => 0,
                .browse => 80,
                .more => 90,
            };
            var page_fade = dvui.animate(@src(), .{ .kind = .alpha, .duration = theme.motionDuration(theme.motion.base), .easing = theme.motion.enter }, .{
                .id_extra = @as(usize, @backingInt(r)) * 100 + sub_key + hub_key,
                .expand = .both,
            });
            defer page_fade.deinit();
            // AnimateWidget wraps a SINGLE child. Pages with sub-tabs render
            // TWO siblings (tab bar + content) — without this box they each
            // got the full page rect and drew on top of each other (the
            // Browse toolbar rows visibly interleaved).
            var page_col = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            defer page_col.deinit();
            if (phone and phone_hub != .none) renderPhoneHub() else try renderPage(r);
        }
        content.deinit();
        if (sidebar_hover_expanded) {
            const expanded = sidebar_layout.layout(live_width, false, true);
            const scale = dvui.windowNaturalScale();
            var rect: dvui.Rect = .{ .x = rail_rect.x / scale, .y = rail_rect.y / scale, .w = expanded.sidebar * state.app.ui_scale, .h = rail_rect.h / scale };
            const previous_focus = dvui.focusedSubwindowId();
            // A zero-origin rail is an explicit anchor, including during
            // fullscreen/layout transitions. DVUI otherwise centers (0, 0).
            var overlay = dvui.floatingWindow(@src(), .{ .rect = &rect, .center_on = dvui.Rect.Natural.cast(rect), .window_avoid = .none, .resize = .none, .stay_above_parent_window = true }, .{
                .background = true,
                .color_fill = .{ .color = theme.colors.bg_app },
                .color_border = .{ .color = theme.colors.border_subtle },
                .border = dvui.Rect.all(0),
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
            });
            if (dvui.firstFrame(overlay.data().id)) dvui.focusSubwindow(previous_focus, null);
            var scale_overlay = dvui.scale(@src(), .{ .scale = &state.app.ui_scale }, .{ .expand = .both });
            renderSidebar(expanded);
            if (overlay.data().rect.w > 0) {
                @import("native_browser.zig").occludeSidebar(overlay.data().id, sidebar_rect);
            } else {
                @import("native_browser.zig").occludeSidebar(overlay.data().id, .{});
                // DVUI measures a new floating window before showing it.
                // Retain the hover region through that single warm-up frame.
                sidebar_rect = .{ .x = rail_rect.x, .y = rail_rect.y, .w = expanded.sidebar * state.app.ui_scale * scale, .h = rail_rect.h };
            }
            scale_overlay.deinit();
            overlay.deinit();
        }
    }

    // Reading-mode top peek: the bar floats over the page (no reflow) while
    // the pointer rests at the top edge or a field inside it has focus.
    if (reading_hides_chrome and reading_peek.top) {
        const host = hostWindowRect();
        var rect: dvui.Rect = .{ .x = host.x, .y = host.y, .w = host.w, .h = TOP_PEEK_H * state.app.ui_scale };
        var peek_win = dvui.floatingWindow(@src(), .{ .rect = &rect, .center_on = dvui.Rect.Natural.cast(rect), .window_avoid = .none, .resize = .none, .stay_above_parent_window = true }, .{
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_app },
            .border = dvui.Rect.all(0),
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .box_shadow = theme.elevation.md(),
        });
        top_peek_window = peek_win.data().id;
        var scaled = dvui.scale(@src(), .{ .scale = &state.app.ui_scale }, .{ .expand = .both });
        renderTopNav(compact, narrow);
        scaled.deinit();
        top_peek_rect = peek_win.data().borderRectScale().r;
        peek_win.deinit();
    } else top_peek_window = null;

    // Docked mini-player — keeps transport visible while browsing other pages.
    // Phones measure it with the tab bar so the page body leaves them room.
    var below = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    if (state.app.router.current != .player and anyHasMedia()) {
        if (phone and @import("builtin").os.tag == .ios) footer.renderPhoneDock() else footer.renderGlobalBottomTray();
    }
    // Phones: tab bar below the mini-player, above the home indicator.
    if (phone) renderPhoneTabBar() else phone_tab_rects = @splat(.{});
    phone_below_h = if (phone) below.data().rect.h else 0;
    below.deinit();

    // Stream-key popover — floating, opened from the overflow menu. (Its
    // legacy render site is the header, which never runs in the shell.)
    header.renderStreamKeyPopoverIfOpen();
}

/// True if ANY player has media loaded (so playback stays reachable via the
/// mini-player even when a background player — not the active one — is playing).
fn anyHasMedia() bool {
    for (state.app.players.items) |p| {
        if (p.current_url_len > 0) return true;
    }
    return false;
}

// ── Top navigation ──

/// The browsing chrome has one row at every width. Menus absorb secondary
/// navigation; the expanding query field never moves into a second toolbar.
fn renderTopNav(compact: bool, narrow: bool) void {
    const browser_toolbar = browserToolbarActive();
    if (browser_toolbar) @import("browser_tabs.zig").handleShortcuts();
    // This row is also the window's title bar (titlebar.inlineBand): window
    // controls sit flush at its right edge (Windows/Linux) or the native
    // traffic lights float over its left inset (macOS), and every gap drags,
    // double-click maximizes and edge-drag snaps through the OS.
    const titlebar = @import("titlebar.zig");
    const inline_controls = titlebar.inlineControls();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = .{ .x = 0, .y = 0, .w = 0, .h = 1 },
    });
    defer row.deinit();
    if (titlebar.inlineBand()) titlebar.markBand(row.data().borderRectScale().r);
    defer if (inline_controls) titlebar.renderInlineControls(false);
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = 36 },
        .padding = .{ .x = theme.spacing.xs + mac_titlebar_inset / @max(0.1, state.app.ui_scale), .y = 3, .w = if (inline_controls) theme.spacing.sm else theme.spacing.xs, .h = 3 },
    });
    defer bar.deinit();

    // Phones: the query row is the query (plus scope chip); the tab bar owns
    // destinations. On notched phones the brand, profile and More move into
    // the strip beside the Dynamic Island so the query gets the full width.
    const phone = phoneLayout();
    const in_band = cutout_band > 0;
    if (!in_band and !phone) renderBrandAndToggle(browser_toolbar, compact);
    // Persistent navigation owns destinations; this row owns the single query.
    if (browser_toolbar) {
        // The browser toolbar is dense (tabs + address); keep it all clickable.
        var tb_group = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5 });
        titlebar.markNoDrag(tb_group.data().borderRectScale().r);
        @import("browser_hub.zig").renderToolbar();
        tb_group.deinit();
    } else {
        if (!compact) {
            if (chromeIconButton(@src(), icons.tvg.lucide.@"chevron-left", i18n.t(.common_back), false, state.app.router.canGoBack())) state.app.router.goBack();
            if (chromeIconButton(@src(), icons.tvg.lucide.@"chevron-right", "Forward", false, state.app.router.canGoForward())) state.app.router.goForward();
        }
        omnibox(narrow);
    }
    var trailing = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
    titlebar.markNoDrag(trailing.data().borderRectScale().r);
    if (state.app.router.current == .search) search_mod.renderShellSearchControls(compact);
    // Live now-playing pill + hover preview card (ui/now_playing.zig).
    if (anyHasMedia()) @import("now_playing.zig").render(compact);
    if (!in_band) renderProfileAndMore(compact);
    trailing.deinit();
}

/// iOS cutout strip: brand + sidebar toggle left of the Dynamic Island,
/// profile + More right of it, centred on the island like status-bar items.
fn renderCutoutBand(compact: bool) void {
    const layout_pure = @import("mobile_layout_pure.zig");
    const h = cutout_band / @max(0.1, state.app.ui_scale);
    const row_h: f32 = if (@import("../core/platform_pure.zig").mobile) 44 else 30;
    // Padding counts toward the box: content height = band - offset, so the
    // strip ends exactly where the cutout's safe edge does.
    const offset = layout_pure.bandOffset(h, row_h);
    var band = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = h - offset },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = h - offset },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .padding = .{ .x = theme.spacing.sm, .y = offset, .w = theme.spacing.sm, .h = 0 },
    });
    defer band.deinit();
    // Phones: the tab bar carries navigation, so the left side is just the
    // brand (no sidebar toggle); profile + More sit right of the island like
    // status-bar items, which frees the query row below.
    var left = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0, .min_size_content = .{ .w = 0, .h = row_h } });
    if (phoneLayout()) renderBrand(false, compact) else renderBrandAndToggle(false, compact);
    left.deinit();
    var gap = dvui.box(@src(), .{}, .{ .expand = .horizontal });
    gap.deinit();
    var right = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0, .min_size_content = .{ .w = 0, .h = row_h } });
    renderProfileAndMore(compact);
    right.deinit();
}

fn renderBrandAndToggle(browser_toolbar: bool, compact: bool) void {
    renderBrand(browser_toolbar, compact);
    renderSidebarToggle();
}

fn renderBrand(browser_toolbar: bool, compact: bool) void {
    // Keep the product identity beside the sidebar control, including when the
    // rail is collapsed. The compact wordmark still leaves the query room to
    // shrink on narrow windows.
    if (!browser_toolbar or dvui.windowRect().w / state.app.ui_scale >= 500) {
        var brand = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_y = 0.5,
            .padding = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.sm, .h = 0 },
        });
        _ = dvui.image(@src(), .{
            .source = .{ .imageFile = .{ .bytes = @embedFile("opal_logo_64.png"), .name = "opal-shell-brand" } },
        }, .{
            .min_size_content = .{ .w = 18, .h = 18 },
            .max_size_content = .{ .w = 18, .h = 18 },
            .gravity_y = 0.5,
        });
        // Desktop windows already carry "Opal" in the title bar: the logo is
        // enough identity and the query gets the room. Phones keep the word.
        if ((comptime @import("../core/platform_pure.zig").mobile) and (!browser_toolbar or !compact)) _ = dvui.label(@src(), "Opal", .{}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.xs, .y = 0, .w = 0, .h = 0 },
        });
        brand.deinit();
    }
}

fn renderSidebarToggle() void {
    // The sidebar toggle stays in the chrome; destinations stay in the rail.
    const sidebar_expanded = sidebar_layout.layout(
        @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale),
        sidebar_collapsed,
        sidebar_fixture orelse sidebar_user_expanded,
    ).expanded;
    if (chromeIconButton(@src(), icons.tvg.lucide.@"panel-left", if (sidebar_expanded) "Collapse sidebar" else "Expand sidebar", false, true)) {
        // A rail that auto-hid comes back first; the next tap expands it.
        if ((comptime @import("../core/platform_pure.zig").mobile) and !rail_auto.visible and !sidebar_expanded) {
            rail_auto.visible = true;
        } else {
            sidebar_hover_expanded = false;
            sidebar_collapsed = sidebar_expanded;
            sidebar_user_expanded = !sidebar_expanded;
            sidebar_fixture = null;
        }
        dvui.refresh(null, @src(), null);
    }
}

fn renderProfileAndMore(compact: bool) void {
    // Household profile avatar + switch menu (hidden with a single profile).
    @import("profiles_ui.zig").avatarMenu();

    var m = dvui.menu(@src(), .horizontal, .{ .gravity_y = 0.5 });
    defer m.deinit();
    var menu_data: dvui.WidgetData = undefined;
    const menu_anchor = dvui.menuItemIcon(@src(), "More", icons.tvg.lucide.@"ellipsis-vertical", .{ .submenu = true }, .{
        .data_out = &menu_data,
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .corners = theme.dims.rad_sm,
        .min_size_content = theme.iconSize(.sm),
        .padding = dvui.Rect.all(if (@import("../core/platform_pure.zig").mobile) 14 else 6),
    });
    if (@import("builtin").is_test) more_rect = menu_data.borderRectScale().r;
    if (menu_anchor) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        });
        defer fw.deinit();
        var col = dvui.menu(@src(), .vertical, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .border = dvui.Rect.all(1),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .corners = theme.dims.rad_md,
        });
        defer col.deinit();
        renderSecondaryDestinations(compact);
    }
}

/// The strongest contrast sits under the title and controls. Vertex colors
/// interpolate across the video without an SDL gradient texture or banding.
fn paintPlayerHeader(bounds: dvui.Rect.Physical) void {
    if (bounds.w <= 0 or bounds.h <= 0) return;
    const stops = [_]dvui.Gradient.Stop{
        .{ .offset = 0, .color = theme.playerGlass(210) },
        .{ .offset = 0.25, .color = theme.playerGlass(174) },
        .{ .offset = 0.50, .color = theme.playerGlass(94) },
        .{ .offset = 0.78, .color = theme.playerGlass(24) },
        .{ .offset = 1, .color = theme.playerGlass(0) },
    };
    // Extend the wash beyond the buttons so the title has contrast even
    // over white frames. The extra painted area accepts no pointer events.
    var wash = bounds;
    wash.h *= 2;
    footer.paintPlayerFade(wash, stops);
}

/// Playback-only header. Browsing destinations and the omnibox belong to the
/// browsing shell; repeating all of them over a film creates a wall of icons.
fn renderPlayerTopNav() void {
    const titlebar_inset = mac_titlebar_inset / @max(0.1, state.app.ui_scale);
    // Same single-row title bar as browsing: controls flush right over the
    // video, gaps drag the window. It fades with the rest of the chrome.
    const titlebar = @import("titlebar.zig");
    const inline_controls = titlebar.inlineControls();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();
    if (titlebar.inlineBand()) titlebar.markBand(row.data().borderRectScale().r);
    defer if (inline_controls) titlebar.renderInlineControls(true);
    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = 30 },
        .padding = .{ .x = theme.spacing.md + titlebar_inset, .y = 1, .w = if (inline_controls) theme.spacing.sm else theme.spacing.md, .h = 1 },
    });
    defer bar.deinit();

    {
        var back = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        defer back.deinit();
        titlebar.markNoDrag(back.data().borderRectScale().r);
        if (components.iconButtonOverlay(@src(), icons.tvg.lucide.@"chevron-left", i18n.t(.common_back), false, true)) {
            if (state.app.router.canGoBack()) state.app.router.goBack() else state.app.router.navigate(.home);
            dvui.refresh(null, @src(), null);
        }
    }

    if (state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        const show_title = titlebar_inset > 0 or @import("footer_pure.zig").showMediaTitleInControls(@import("builtin").os.tag == .macos);
        if (show_title and !p.is_loading and (p.np_title_len > 0 or p.current_url_len > 0)) {
            var title_buf: [2048]u8 = undefined;
            const title = if (p.np_title_len > 0) p.np_title[0..p.np_title_len] else p.playbackDisplayTitle(&title_buf);
            // Reserve the Back and Settings targets before measuring the title.
            const title_width = @max(0, bar.data().contentRect().w - 96 - 2 * theme.spacing.sm);
            var shortened: [2048]u8 = undefined;
            const display_title = @import("footer_pure.zig").displayTitle(@import("../core/text.zig").safeUtf8(title));
            const font = theme.mediaTitleFont(display_title, dvui.themeGet().font_body);
            const caption = components.elideMiddle(display_title, font, title_width, &shortened);
            _ = dvui.label(@src(), "{s}", .{caption}, .{
                .max_size_content = dvui.Options.MaxSize.width(title_width),
                .padding = .{},
                .font = font,
                .color_text = @import("color_compat.zig").wrap(theme.player_text),
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
        }
    }

    var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
    spacer.deinit();
    var trailing = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
    defer trailing.deinit();
    titlebar.markNoDrag(trailing.data().borderRectScale().r);
    if (state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        // The transport footer is intentionally absent before the first frame,
        // so its normal Close action does not exist while a URL is resolving.
        // Keep cancellation in the player chrome where it remains visible and
        // clickable throughout loading.
        if (p.is_loading and components.iconButtonOverlay(@src(), icons.tvg.lucide.x, "Cancel and close", false, true)) {
            p.cancelCurrentLoad();
            state.app.pending_remove_player_idx = @intCast(state.app.active_player_idx);
            state.showToast("Playback cancelled");
            dvui.refresh(null, @src(), null);
        }
    }
    if (components.iconButtonOverlay(@src(), icons.tvg.lucide.settings, "Settings", false, true)) {
        state.app.router.navigate(.settings);
        dvui.refresh(null, @src(), null);
    }
}

fn chromeIconButton(src: std.builtin.SourceLocation, icon: []const u8, tooltip: []const u8, active: bool, enabled: bool) bool {
    if (state.app.router.current == .player) {
        return components.iconButtonOverlay(src, icon, tooltip, active, enabled);
    }
    var data: dvui.WidgetData = undefined;
    const opts = dvui.Options{
        .data_out = &data,
        .color_fill = @import("color_compat.zig").wrap(if (active) theme.colors.bg_elevated else transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_text = @import("color_compat.zig").wrap(if (!enabled) theme.colors.text_tertiary else if (active) theme.colors.accent else theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = theme.dims.rad_sm,
        .min_size_content = .{ .w = 16, .h = 16 },
        .max_size_content = .{ .w = 16, .h = 16 },
        .margin = dvui.Rect.all(0),
        .padding = dvui.Rect.all(5),
        .gravity_y = 0.5,
    };
    if (!enabled) {
        dvui.icon(src, tooltip, icon, .{}, opts);
        @import("titlebar.zig").markNoDrag(data.borderRectScale().r);
        return false;
    }
    const clicked = dvui.buttonIcon(src, tooltip, icon, .{}, .{}, opts);
    // Chrome buttons live in the title-bar row: keep them out of the drag band.
    @import("titlebar.zig").markNoDrag(data.borderRectScale().r);
    if (@import("builtin").is_test and std.mem.eql(u8, tooltip, "Clear search")) query_clear_bounds = data.borderRectScale().r;
    if (@import("builtin").is_test and (std.mem.eql(u8, tooltip, "Expand sidebar") or std.mem.eql(u8, tooltip, "Collapse sidebar"))) sidebar_toggle_rect = data.borderRectScale().r;
    components.tip(src, data, tooltip);
    return clicked;
}

/// Nav-bar Plugins menu: a puzzle-icon dropdown listing every section of the
/// Plugins route. Selecting one navigates AND sets the sub-tab, so the menu is
/// a direct jump rather than "open the page, then hunt for the card".
fn pluginsMenu() void {
    const on_route = state.app.router.current == .plugins;
    var m = dvui.menu(@src(), .horizontal, .{ .gravity_y = 0.5 });
    defer m.deinit();
    if (dvui.menuItemIcon(@src(), "Plugins", icons.tvg.lucide.puzzle, .{ .submenu = true }, .{
        .color_text = @import("color_compat.zig").wrap(if (on_route) theme.colors.accent else theme.colors.text_secondary),
        .color_fill = @import("color_compat.zig").wrap(if (on_route) theme.colors.bg_elevated else transparent),
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .min_size_content = theme.iconSize(.sm),
        .padding = dvui.Rect.all(6),
    })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();
        var col = dvui.menu(@src(), .vertical, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .border = dvui.Rect.all(1),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .corners = dvui.CornerRect.all(theme.radius.md),
        });
        defer col.deinit();

        for (router.PLUGIN_TABS, 0..) |t, i| {
            const active = on_route and state.app.plugin_tab == t;
            if (dvui.menuItemLabel(@src(), router.pluginTabLabel(t), .{}, .{
                .id_extra = 900 + i,
                .expand = .horizontal,
                .color_text = @import("color_compat.zig").wrap(if (active) theme.colors.accent else theme.colors.text_primary),
            }) != null) {
                fw.close();
                state.app.plugin_tab = t;
                state.app.router.navigate(.plugins);
            }
            var f = dvui.themeGet().font_body;
            f.size = theme.font_size.micro;
            _ = dvui.label(@src(), "{s}", .{router.pluginTabHint(t)}, .{
                .id_extra = 900 + i,
                .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
                .font = f,
                .margin = .{ .x = theme.spacing.md, .y = 0, .w = theme.spacing.md, .h = theme.spacing.xs },
            });
        }
    }
}

/// Navigation lives in the sidebar; More groups actions and tools.
fn renderSecondaryDestinations(compact: bool) void {
    const item_opts = dvui.Options{ .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) };
    if (compact and state.app.router.canGoBack() and dvui.menuItemLabel(@src(), i18n.t(.common_back), .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.router.goBack();
    }
    if (compact and state.app.router.canGoForward() and dvui.menuItemLabel(@src(), "Forward", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.router.goForward();
    }
    if (dvui.menuItemLabel(@src(), "Now playing", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.router.navigate(.player);
    }
    if (dvui.menuItemLabel(@src(), "Paste link", .{}, item_opts) != null) {
        closeOverflowMenu();
        header.handleClipboardPaste();
    }
    // Open the longest submenu near the top so its last action remains visible
    // on 768px-high displays without depending on mouse-wheel scrolling.
    if (dvui.menuItemLabel(@src(), "More tools", .{ .submenu = true }, item_opts)) |anchor| {
        var popup = dvui.floatingMenu(@src(), .{ .from = anchor }, .{ .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer popup.deinit();
        renderOverflowItems();
    }
    if (dvui.menuItemLabel(@src(), "Playback options", .{ .submenu = true }, item_opts)) |anchor| {
        var popup = dvui.floatingMenu(@src(), .{ .from = anchor }, .{ .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface), .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle) });
        defer popup.deinit();
        renderPlaybackOptions();
    }
    if (dvui.menuItemLabel(@src(), "Open file…", .{}, item_opts) != null) {
        closeOverflowMenu();
        @import("ui.zig").triggerFileOpen();
    }
}

fn renderOverflowItems() void {
    const item_opts = dvui.Options{ .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) };
    if (dvui.menuItemLabel(@src(), "Logs", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.router.navigate(.system);
    }
    if (dvui.menuItemLabel(@src(), "Web remote settings", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.settings_tab = .WebUi;
        if (phoneLayout()) @import("settings/phone.zig").requestDetail(.WebUi);
        state.app.router.navigate(.settings);
    }
    if (dvui.menuItemLabel(@src(), "Donate", .{}, item_opts) != null) {
        closeOverflowMenu();
        @import("settings.zig").openExternal(header.DONATE_URL);
    }
    if (dvui.menuItemLabel(@src(), "Save workspace…", .{}, item_opts) != null) {
        closeOverflowMenu();
        @memset(&state.app.ws_name_input, 0);
        state.app.ws_save_open = true;
        state.app.ws_load_open = false;
    }
    if (dvui.menuItemLabel(@src(), "Load workspace…", .{}, item_opts) != null) {
        closeOverflowMenu();
        @import("workspace.zig").scanWorkspaces();
        state.app.ws_load_open = true;
        state.app.ws_save_open = false;
    }
    if (dvui.menuItemLabel(@src(), "Cycle theme", .{}, item_opts) != null) {
        closeOverflowMenu();
        theme.cycleTheme();
        state.showToast(theme.presetName(theme.active_preset));
    }
    if (dvui.menuItemLabel(@src(), "Keyboard shortcuts", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.cheatsheet_open = !state.app.cheatsheet_open;
    }
}

fn renderPlaybackOptions() void {
    const item_opts = dvui.Options{ .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary) };
    const voice = @import("../services/ai_voice.zig");
    if (dvui.menuItemLabel(@src(), if (state.app.seek_sync) "Seek sync: on" else "Seek sync: off", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.seek_sync = !state.app.seek_sync;
        state.markConfigDirty();
    }
    if (dvui.menuItemLabel(@src(), if (state.app.hwdec_enabled) "Hardware decode: on" else "Hardware decode: off", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.hwdec_enabled = !state.app.hwdec_enabled;
        state.markConfigDirty();
        const hw_val: []const u8 = if (state.app.hwdec_enabled) "auto" else "no";
        for (state.app.players.items) |p| {
            var hw_cmd: [64]u8 = undefined;
            if (@import("opal-fmt").bufPrintZ(&hw_cmd, "set hwdec {s}", .{hw_val})) |cmd| {
                _ = @import("../core/c.zig").mpv.mpv_command_string(p.mpv_ctx, cmd.ptr);
            } else |_| {}
        }
    }
    if (dvui.menuItemLabel(@src(), if (state.app.incognito_mode) "Incognito: on" else "Incognito: off", .{}, item_opts) != null) {
        closeOverflowMenu();
        state.app.incognito_mode = !state.app.incognito_mode;
        state.showToast(if (state.app.incognito_mode) "Incognito ON — no history saved" else "Incognito OFF");
    }
    if (dvui.menuItemLabel(@src(), if (voice.conversation_active.load(.acquire)) "Voice conversation: on" else "Voice conversation…", .{}, item_opts) != null) {
        closeOverflowMenu();
        voice.toggleConversation();
    }
    if (header.hasStreamToken()) {
        if (dvui.menuItemLabel(@src(), "Stream key…", .{}, item_opts) != null) {
            closeOverflowMenu();
            header.toggleStreamKeyPopover();
        }
    }
}

/// dvui menu items activate without dismissing their floating menus. Close
/// the active popup's entire parent chain before changing route or state, so
/// clicking the current destination does not leave More covering that view.
fn closeOverflowMenu() void {
    if (dvui.FloatingMenuWidget.currentGet()) |popup| popup.close();
}

/// One query entry, with identical routing for Enter and the Search button.
/// Every ordinary query uses the shared all-content resolver.
fn omnibox(narrow: bool) void {
    // Leaving results for a browse grid: the grid shows the catalog, not the
    // last query, so a retained query would label unrelated content. Wallpapers
    // search results live in browse and keep their query.
    if (state.app.router.current == .browse and omnibox_prev_route == .search and search_mod.currentScope() != .wallpapers) {
        @memset(&state.app.magnet_buf, 0);
    }
    omnibox_prev_route = state.app.router.current;
    search_mod.enterSearchContext(switch (state.app.router.current) {
        .browse => .browse,
        .search => .results,
        .home, .library, .connect => .global,
        else => .other,
    }, @tagName(state.app.browse_source));
    const scope = search_mod.currentScope();
    var placeholder_buf: [96]u8 = undefined;
    const placeholder: []const u8 = if (scope != .all)
        std.fmt.bufPrint(&placeholder_buf, "Search {s}…", .{scope.label()}) catch "Search…"
    else if (narrow)
        "Search all content…"
    else
        "Search all content or paste a link…";
    // When the row doubles as the title bar, cap and centre the field so the
    // window always keeps empty row on both sides to grab (browser-style).
    // dvui packs a horizontal box left to right, so centring a capped field
    // takes a flexible spacer on each side around a fixed-width field.
    // Narrow windows keep the full-width field: a scope chip ("Movies & TV ×")
    // inside a small capped field would leave the text box no room, and the
    // logo still drags the window there.
    const titlebar = @import("titlebar.zig");
    const layout_w = @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale);
    const capped = titlebar.inlineBand() and layout_w >= 1000;
    // ~560 units hold brand, nav, trailing actions and window controls.
    const field_w: f32 = std.math.clamp(layout_w - 560, 440, 720);
    if (capped) {
        var lead = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .w = theme.spacing.lg, .h = 0 } });
        lead.deinit();
    }
    defer if (capped) {
        var tail = dvui.box(@src(), .{}, .{ .expand = .horizontal, .min_size_content = .{ .w = theme.spacing.lg, .h = 0 } });
        tail.deinit();
    };
    var field = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = if (capped) .none else .horizontal,
        .min_size_content = .{ .w = if (capped) field_w else 80, .h = 30 },
        .max_size_content = .{ .w = if (capped) field_w else std.math.floatMax(f32), .h = std.math.floatMax(f32) },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_elevated),
        .color_border = @import("color_compat.zig").wrap(if (query_was_focused) theme.colors.focus_ring else theme.colors.border_subtle),
        .border = dvui.Rect.all(1),
        .corners = if (phoneLayout()) dvui.CornerRect.all(14) else theme.dims.rad_md,
        .margin = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.xs, .h = 0 },
        .gravity_y = 0.5,
    });
    defer field.deinit();
    titlebar.markNoDrag(field.data().borderRectScale().r);
    scopeChip();
    var te = dvui.textEntry(@src(), .{
        .text = .{ .buffer = &state.app.magnet_buf },
        .placeholder = placeholder,
    }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 48, .h = 18 },
        .margin = dvui.Rect.all(0),
        .padding = .{ .x = 8, .y = 4, .w = 0, .h = 4 },
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_border = @import("color_compat.zig").wrap(transparent),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .border = dvui.Rect.all(0),
        .corners = theme.dims.rad_sm,
        .gravity_y = 0.5,
    });
    const entered = te.enter_pressed;
    query_bounds = te.data().borderRectScale().r;
    query_id = te.data().id;
    if (focus_search_next_frame) {
        dvui.focusWidget(query_id, null, null);
        focus_search_next_frame = false;
    }
    query_was_focused = dvui.focusedWidgetIdInCurrentSubwindow() == query_id;
    te.deinit();

    const len = std.mem.indexOfScalar(u8, &state.app.magnet_buf, 0) orelse state.app.magnet_buf.len;
    if (len > 0 and chromeIconButton(@src(), icons.tvg.lucide.x, "Clear search", false, true)) {
        if (state.app.router.current == .search) search_mod.clearShellSearch() else @memset(&state.app.magnet_buf, 0);
        dvui.focusWidget(query_id, null, null);
        query_was_focused = true;
        dvui.refresh(null, @src(), null);
        return;
    }
    const submitted = chromeIconButton(@src(), icons.tvg.lucide.search, "Search", false, len > 0);
    // Ask Opal: hand what is typed to the user's coding agent (Ctrl+Enter does the same).
    const ask_clicked = len > 0 and (if (narrow)
        chromeIconButton(@src(), icons.tvg.lucide.sparkles, "Ask Opal (Ctrl+Enter)", state.app.ask_enabled, true)
    else
        dvui.button(@src(), "Ask Opal", .{}, .{ .color_fill = @import("color_compat.zig").wrap(transparent), .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover), .color_text = @import("color_compat.zig").wrap(theme.colors.accent), .padding = dvui.Rect.all(5), .gravity_y = 0.5 }));
    if (len > 0 and (ask_clicked or (entered and askChordHeld()))) {
        var ask_buf: [state.app.magnet_buf.len]u8 = undefined;
        @memcpy(ask_buf[0..len], state.app.magnet_buf[0..len]);
        search_mod.cancelPendingMemorySearch();
        if (@import("../services/profiles.zig").runningIsKid()) {
            state.app.router.navigate(.assistant);
            return;
        }
        @import("../services/ask.zig").askButton(ask_buf[0..len]);
        @memset(&state.app.magnet_buf, 0);
        state.app.router.navigate(.assistant);
        return;
    }
    if ((!entered and !submitted) or len == 0) return;

    // Services may clear or mirror the field; never route a slice into that
    // mutable buffer after handing it to a service.
    var query_buf: [state.app.magnet_buf.len]u8 = undefined;
    @memcpy(query_buf[0..len], state.app.magnet_buf[0..len]);
    const text = std.mem.trim(u8, query_buf[0..len], " \t\r\n");
    if (text.len == 0) return;
    // The results are the point now; on a phone the keyboard covers half of them.
    if (comptime @import("../core/platform_pure.zig").mobile) dvui.focusWidget(null, null, null);
    // A newer assistant/link/source query also supersedes a pending memory
    // lookup; its late publication must not replace this field or search.
    search_mod.cancelPendingMemorySearch();
    if (search_mod.currentScope() == .wallpapers) {
        search_mod.submitScopedQuery(text);
        state.app.browse_source = .Wallpapers;
        state.app.router.navigate(.browse);
        return;
    }
    switch (browser_pure.classifyOmnibox(text)) {
        .empty => {},
        .memory => {
            search_mod.memorySearch(std.mem.trim(u8, text[1..], " \t"));
            state.app.router.navigate(.search);
        },
        .assistant => {
            // An explicit assistant request must not inherit the legacy
            // header's sticky memory toggle.
            const legacy_memory_mode = search_mod.memory_mode;
            search_mod.memory_mode = false;
            defer search_mod.memory_mode = legacy_memory_mode;
            if (!@import("../services/profiles.zig").runningIsKid()) header.submitInput();
            state.app.router.navigate(.assistant);
        },
        .open => openOmniboxTarget(text),
        .search => {
            search_mod.submitScopedQuery(text);
            state.app.router.navigate(.search);
        },
    }
}

var scope_remove_bounds: dvui.Rect.Physical = .{};
pub fn scopeRemoveBoundsForTest() dvui.Rect.Physical {
    return scope_remove_bounds;
}
fn scopeChip() void {
    scope_remove_bounds = .{};
    const scope = search_mod.currentScope();
    if (scope == .all) return;
    var chip = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .corners = theme.dims.rad_sm,
        .gravity_y = 0.5,
        .margin = dvui.Rect.all(3),
        .padding = .{ .x = 5, .y = 0, .w = 0, .h = 0 },
    });
    defer chip.deinit();
    const glyph = switch (scope) {
        .youtube => brands.icon(.youtube),
        .music => icons.tvg.lucide.music,
        .wallpapers => icons.tvg.lucide.image,
        .jellyfin => brands.icon(.jellyfin),
        .plex => brands.icon(.plex),
        .audiobooks => brands.icon(.audiobookshelf),
        .reading => icons.tvg.lucide.server,
        .books, .comics, .visual_novels => icons.tvg.lucide.book,
        .podcasts => icons.tvg.lucide.podcast,
        .radio => icons.tvg.lucide.radio,
        .rss => icons.tvg.lucide.rss,
        else => icons.tvg.lucide.tv,
    };
    const compact = phoneLayout() and dvui.windowRect().w <= 520;
    if (!compact) dvui.icon(@src(), scope.label(), glyph, .{}, .{ .color_text = @import("color_compat.zig").wrap(theme.colors.accent), .min_size_content = .{ .w = 14, .h = 14 }, .gravity_y = 0.5 });
    {
        var menu = dvui.menu(@src(), .horizontal, .{ .color_fill = @import("color_compat.zig").wrap(transparent), .gravity_y = 0.5 });
        const options: dvui.Options = .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.accent),
            .color_fill = @import("color_compat.zig").wrap(transparent),
            .padding = .{ .x = 5, .y = 3, .w = 5, .h = 3 },
        };
        const trigger = if (compact) dvui.menuItemIcon(@src(), scope.label(), glyph, .{ .submenu = true }, options.override(.{ .min_size_content = theme.iconSize(.sm) })) else dvui.menuItemLabel(@src(), scope.label(), .{ .submenu = true }, options);
        if (trigger) |rect| {
            var popup = dvui.floatingMenu(@src(), .{ .from = rect }, .{ .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface) });
            var choices = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface) });
            inline for (comptime @import("opal-reflect").fields(search_mod.scope_model.Scope)) |entry| {
                const choice: search_mod.scope_model.Scope = @fromBackingInt(@intCast(entry.value));
                if (dvui.menuItemLabel(@src(), choice.label(), .{}, .{ .id_extra = entry.value, .expand = .horizontal, .color_text = @import("color_compat.zig").wrap(if (choice == scope) theme.colors.accent else theme.colors.text_primary) })) |_| {
                    popup.close();
                    search_mod.changeSearchScope(choice);
                }
            }
            choices.deinit();
            popup.deinit();
        }
        menu.deinit();
    }
    var data: dvui.WidgetData = undefined;
    const remove = dvui.buttonIcon(@src(), "Search all content", icons.tvg.lucide.x, .{}, .{}, .{
        .data_out = &data,
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 12, .h = 12 },
        .padding = dvui.Rect.all(4),
    });
    scope_remove_bounds = data.borderRectScale().r;
    components.tip(@src(), data, "Remove scope — search all content");
    if (remove) search_mod.changeSearchScope(.all);
}

/// Ctrl/Cmd+Enter was pressed this frame (the text entry already took the Enter).
fn askChordHeld() bool {
    for (dvui.events()) |*e| {
        if (e.evt != .key) continue;
        const ke = e.evt.key;
        if (ke.code == .enter and ke.action == .down and (ke.mod.control() or ke.mod.command())) return true;
    }
    return false;
}

fn openOmniboxTarget(text: []const u8) void {
    var normalized_buf: [2048]u8 = undefined;
    const normalized = browser_pure.resolveOpenTarget(text, &normalized_buf);
    // resolveOpenTarget may return a slice into magnet_buf; browser.loadContent
    // needs it intact after the visible box is cleared.
    var target_buf: [2048]u8 = undefined;
    const n = @min(normalized.len, target_buf.len);
    @memcpy(target_buf[0..n], normalized[0..n]);
    @memset(&state.app.magnet_buf, 0);
    const target = target_buf[0..n];
    state.showToast(switch (browser_pure.routeContent(target)) {
        .mpv => "Preparing playback…",
        .comic_viewer => "Opening reader…",
        .torrent => "Opening torrent…",
        .web => "Opening in Web…",
    });
    browser.loadContent(target);
}

/// Shared interaction for box-based sub-tabs: click + hover lift + tab stop +
/// Enter/Space activation +
/// focus ring. Plain boxes get NONE of this from dvui (color_fill_hover is
/// only consulted by button widgets, and boxes never register a tab index),
/// which left the app's primary navigation mouse-only with zero feedback.
/// Returns true when the row was activated (click or key) this frame.
/// Call AFTER creating the box and BEFORE adding children (the hover repaint
/// draws over the base fill; children then draw on top).
fn navRowInteract(row: *dvui.BoxWidget) bool {
    var activated = false;
    var hovered = false;

    const rid = row.data().id;
    dvui.tabIndexSet(rid, null, null);
    const focused = dvui.focusedWidgetId() == rid;
    if (focused) {
        for (dvui.events()) |*e| {
            if (e.handled) continue;
            if (e.evt == .key and e.evt.key.action == .down and e.evt.key.matchBind("activate")) {
                e.handle(@src(), row.data());
                activated = true;
            }
        }
    }
    if (dvui.clicked(row.data(), .{ .hovered = &hovered })) activated = true;

    if (hovered) row.data().options.color_fill = @import("color_compat.zig").wrap(theme.colors.bg_hover);
    row.drawBackground();
    if (focused) row.data().focusBorder();
    return activated;
}

// ── Page dispatch ──

pub fn renderPlayerContent() !void {
    // Player route: the grid (video/waveform cell) on the left, and — when
    // synced lyrics are loaded — a docked lyrics column on the right. The
    // lyrics column is a real layout slot, NOT an overlay, so it can never
    // cover the waveform/video in the cell.
    const show_lyrics = blk: {
        if (state.app.active_player_idx >= state.app.players.items.len) break :blk false;
        if (state.app.players.items[state.app.active_player_idx].provider != .mpv) break :blk false;
        break :blk @import("../services/music_subsonic.zig").lyricsHave();
    };

    if (show_lyrics) {
        const lyrics_below = dvui.windowRect().w < 720;
        // Horizontal split: video/waveform grid (flex) + docked lyrics
        // column (fixed 320px). renderGrid()'s own grid_wrapper is
        // `.expand = .both`, so it IS the flex child directly — no extra
        // `left` wrapper. That matters: the video texture fills the cell
        // via `.expand = .ratio`, which (dvui.placeIn) only grows to a
        // parent whose content rect already has a DEFINITE height. Every
        // ancestor box must propagate full height down its main axis; an
        // extra vertical wrapper here added a min-size propagation level
        // that (together with the fixed, non-vertically-expanding lyrics
        // sibling) left the cell chain resolving to the grid's tiny min
        // height, collapsing the ratio image to a min-sized box. Fewer
        // levels + both split children vertically-expanding (see the
        // panel's `.expand = .vertical`) keeps the height unambiguous.
        var split = dvui.box(@src(), .{ .dir = if (lyrics_below) .vertical else .horizontal }, .{ .expand = .both });
        defer split.deinit();
        try @import("grid.zig").renderGrid();
        @import("../services/music_subsonic.zig").renderLyricsPanel(if (lyrics_below) .bottom else .side);
    } else {
        try @import("grid.zig").renderGrid();
    }
}

pub fn renderPage(r: Route) !void {
    switch (r) {
        .player => {
            try renderPlayerContent();

            // Transport controls overlay (play/pause/scrubber/volume). The
            // legacy layout calls this right after the grid (main.zig); the page
            // shell must too, or the player has no controls. Gated internally by
            // show_cell_overlay (mouse-activity auto-hide) + provider == .mpv.
            // The Live TV banner / Go-live pill goes first (no-op unless a Live
            // TV channel is playing) so the transport's menus stay on top.
            @import("live_tv_osd.zig").render();
            @import("footer.zig").renderLiquidGlassOverlay();
            @import("footer.zig").renderStatsOverlay();
            @import("skip_overlay.zig").render();
        },
        .library => @import("connections.zig").renderLibrary(),
        .connect => @import("connections.zig").render(),
        .settings => drawer.renderTabContent(.Settings),
        .assistant => if (comptime @import("builtin").abi.isAndroid()) drawer.renderTabContent(.AI) else if (!@import("profiles_ui.zig").blocksTab(.AI)) @import("home.zig").renderAssistant(),
        .search => if (search_mod.currentScope() == .wallpapers) @import("../services/wallpapers.zig").renderContent() else drawer.renderTabContent(.Search),
        .home => @import("home.zig").render(), // personal hub: metrics + lists
        .browse => {
            if (state.app.browse_source == .Web) @import("browser_hub.zig").renderInShell() else drawer.renderTabContent(state.app.browse_source);
        },
        .watching => @import("../services/tv_library.zig").renderContent(),
        .downloads => drawer.renderTabContent(.Downloads),
        .queue => drawer.renderTabContent(.Queue),
        .history => drawer.renderTabContent(.History),
        .plugins => {
            if (@import("profiles_ui.zig").blocksKid()) return;
            if (state.app.plugin_tab != .sources) pluginSubTabs();
            const addon_index_ui = @import("addon_index_ui.zig");
            @import("../services/plugins.zig").signed_repositories_extra = .{ .render = &addon_index_ui.render, .deinit = &addon_index_ui.deinit };
            @import("../services/plugins.zig").renderSection(state.app.plugin_tab);
        },
        // Agents run a PTY (forkpty), which iOS does not provide.
        .agents => if (comptime @import("../core/platform_pure.zig").mobile) {} else if (!@import("profiles_ui.zig").blocksKid()) @import("agent_terminal.zig").render(),
        .system => {
            // Logs only — Plugins moved to its own nav-bar menu/route. A
            // one-entry tab strip would be pure chrome, so it's dropped.
            state.app.system_tab = .Logs;
            drawer.renderTabContent(.Logs);
        },
    }
}

const BROWSE_SOURCES = [_]state.DrawerTab{ .TMDB, .YouTube, .Iptv, .Anime, .Podcasts, .Radio, .Music, .Comics, .Web, .RSS, .Jellyfin, .Plex, .Audiobooks, .Opds, .Novels, .Vndb, .Drama, .Wallpapers };
const WATCH_SOURCES = [_]state.DrawerTab{ .TMDB, .YouTube, .Anime, .Drama, .Iptv };
const LISTEN_SOURCES = [_]state.DrawerTab{ .Podcasts, .Radio, .Music };
const READ_SOURCES = [_]state.DrawerTab{ .Comics, .Novels, .Vndb, .RSS };
const CONNECTED_SOURCES = [_]state.DrawerTab{.Wallpapers};

/// Persistent grouped navigation. Ordinary buttons retain keyboard focus and
/// activation semantics; the icon rail exposes the same labels through tips.
pub fn renderSidebar(layout: sidebar_layout.Layout) void {
    var host = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .vertical,
        .min_size_content = .{ .w = layout.sidebar - 1, .h = 0 },
        .max_size_content = .{ .w = layout.sidebar - 1, .h = std.math.floatMax(f32) },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .border = .{ .x = 0, .y = 0, .w = 1, .h = 0 },
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
    });
    defer host.deinit();
    sidebar_rect = host.data().borderRectScale().r;
    // Touch scrolls by drag: no bar, and no gutter reserved for one.
    const touch = comptime @import("../core/platform_pure.zig").mobile;
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &sidebar_scroll, .vertical_bar = if (touch) .hide else .auto }, .{
        .expand = .both,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = dvui.Rect.all(0),
        .min_size_content = .{ .w = 0, .h = 0 },
        .max_size_content = .{ .w = layout.sidebar - (if (touch) @as(f32, 1) else 9), .h = if (host.data().rect.h > 1) @max(0, host.data().rect.h - (if (layout.expanded) @as(f32, 53) else 93)) else std.math.floatMax(f32) },
        .padding = dvui.Rect.all(4),
    });
    if (sidebarButton(i18n.t(.nav_home), icons.tvg.lucide.house, state.app.router.current == .home, layout.expanded, 8610)) state.app.router.navigate(.home);
    if (sidebarButton(i18n.t(.nav_search), icons.tvg.lucide.search, allContentActive(), layout.expanded, 8611)) openSearch();
    if (sidebarButton(i18n.t(.nav_library), icons.tvg.lucide.library, state.app.router.current == .library or state.app.router.current == .connect, layout.expanded, 8612)) state.app.router.navigate(.library);
    if (sidebarGroup(.watch, "Watch", layout.expanded)) {
        if (sidebarButton(i18n.t(.nav_watching), icons.tvg.lucide.tv, state.app.router.current == .watching, layout.expanded, 8613)) state.app.router.navigate(.watching);
        sidebarSection(&WATCH_SOURCES, layout.expanded, 8700);
    }
    if (sidebarGroup(.listen, "Listen", layout.expanded)) sidebarSection(&LISTEN_SOURCES, layout.expanded, 8800);
    if (sidebarGroup(.read, "Read", layout.expanded)) sidebarSection(&READ_SOURCES, layout.expanded, 8900);
    if (sidebarGroup(.web, "Web", layout.expanded)) {
        if (sidebarButton(i18n.t(.nav_browser), iconForTab(.Web), browseSourceActive(.Web), layout.expanded, 8609)) state.navigateToTabNow(.Web);
        sidebarSection(&CONNECTED_SOURCES, layout.expanded, 9000);
    }
    if (sidebarGroup(.manage, "Manage", layout.expanded)) {
        if (comptime !@import("../core/platform_pure.zig").mobile) {
            if (sidebarButton("Agents", icons.tvg.lucide.bot, state.app.router.current == .agents, layout.expanded, 8600)) state.app.router.navigate(.agents);
        }
        const manage_routes = [_]Route{ .downloads, .queue, .history, .assistant, .plugins };
        const manage_tabs = [_]state.DrawerTab{ .Downloads, .Queue, .History, .AI, .Plugins };
        for (manage_routes, manage_tabs, 0..) |route, tab, i| {
            if (sidebarButton(tabLabel(tab), iconForTab(tab), state.app.router.current == route, layout.expanded, 9101 + i)) state.app.router.navigate(route);
        }
    }
    scroll.deinit();
    var utility = dvui.box(@src(), .{ .dir = if (layout.expanded) .horizontal else .vertical }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = if (layout.expanded) 44 else 84 },
        .max_size_content = .{ .w = std.math.floatMax(f32), .h = if (layout.expanded) 44 else 84 },
        .padding = dvui.Rect.all(4),
        .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 },
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        // Without a fill dvui paints the whole box in the border colour: the
        // intended 1px divider rendered as a solid block behind the icons.
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
    });
    defer utility.deinit();
    if (components.iconButton(@src(), iconForTab(.Settings), "Settings", state.app.router.current == .settings)) state.app.router.navigate(.settings);
    if (layout.expanded) {
        var space = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        space.deinit();
    }
    if (components.iconButton(@src(), iconForTab(.Logs), "System and logs", state.app.router.current == .system)) state.app.router.navigate(.system);
}
fn openSearch() void {
    if (search_mod.currentScope() != .all) search_mod.changeSearchScope(.all);
    state.app.router.navigate(.search);
    focus_search_next_frame = true;
}

/// Full-screen readers (an open comic / novel chapter) own the whole screen.
fn immersiveReaderOpen() bool {
    if (state.app.router.current != .browse) return false;
    return switch (state.app.browse_source) {
        .Comics => @import("../services/comics.zig").readerOpen(),
        .Novels => state.app.novels.view == .reader,
        else => false,
    };
}

fn phoneTabLabel(tab: phone_nav.Tab) []const u8 {
    return switch (tab) {
        .home => i18n.t(.nav_home),
        .search => i18n.t(.nav_search),
        .library => i18n.t(.nav_library),
        .browse => i18n.t(.nav_browse),
        .more => i18n.t(.nav_more),
    };
}

fn phoneTabIcon(tab: phone_nav.Tab) []const u8 {
    return switch (tab) {
        .home => icons.tvg.lucide.house,
        .search => icons.tvg.lucide.search,
        .library => icons.tvg.lucide.library,
        .browse => icons.tvg.lucide.@"layout-grid",
        .more => icons.tvg.lucide.ellipsis,
    };
}

/// Walk diagnostics: the inputs behind the tab bar's visibility.
pub fn phoneBarStateForTest(buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "scroll_visible={} kb_inset={d:.0} reader={} player={}", .{ rail_auto.visible, host_insets.bottom, immersiveReaderOpen(), state.app.router.current == .player }) catch "";
}

/// Phone bottom tab bar: Home · Search · Library · Browse · More. Hides with
/// the rail auto-hide state (scroll down hides, scroll up / bottom-edge touch
/// / navigation shows), in full-screen readers and under the keyboard.
var show_tab_focus = false;

fn phoneTabsVisible() bool {
    return phone_nav.barVisible(.{
        .on_player = state.app.router.current == .player,
        .immersive_reader = immersiveReaderOpen(),
        .keyboard_open = host_insets.bottom > 0,
        .scroll_visible = rail_auto.visible,
        .hub_open = phone_hub != .none,
    });
}

fn renderPhoneTabBar() void {
    // A finger leaves keyboard focus on the last tab even after navigating
    // elsewhere. Only display that outline during keyboard navigation.
    for (dvui.events()) |event| switch (event.evt) {
        .key => |key| if (key.action == .down and key.code == .tab) {
            show_tab_focus = true;
        },
        .mouse => |me| if (me.action == .press) {
            show_tab_focus = false;
        },
        else => {},
    };
    phone_tab_rects = @splat(.{});
    if (!phoneTabsVisible()) return;
    var bar = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
        .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 },
        .padding = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.xs, .h = phone_nav.bottomPad(safe_bottom) / @max(0.1, state.app.ui_scale) },
    });
    defer bar.deinit();
    const lit = phone_nav.activeTab(@tagName(state.app.router.current), search_mod.currentScope() != .all, phone_hub);
    for (phone_nav.tabs, 0..) |tab, i| {
        const active = if (lit) |t| t == tab else false;
        if (phoneTabButton(tab, active, i)) {
            @import("../mobile/haptics.zig").play(.selection);
            activatePhoneTab(tab);
        }
    }
}

fn phoneTabButton(tab: phone_nav.Tab, active: bool, i: usize) bool {
    const label = phoneTabLabel(tab);
    const fg = if (active) theme.colors.accent else theme.colors.text_tertiary;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .label = .{ .text = label },
        .id_extra = 9600 + i,
        .expand = .horizontal,
        .min_size_content = .{ .w = phone_nav.MIN_TOUCH, .h = phone_nav.MIN_TOUCH },
        .max_size_content = dvui.Options.MaxSize.height(phone_nav.MIN_TOUCH),
        .background = true,
        // Touch leaves no hover: a hover fill would stick to the last tab.
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(transparent),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_pressed),
        .border = dvui.Rect.all(0),
        .corners = theme.dims.rad_md,
        .margin = dvui.Rect.all(0),
        .padding = dvui.Rect.all(0),
    });
    button.processEvents();
    button.drawBackground();
    phone_tab_rects[i] = button.data().borderRectScale().r;
    const child = button.data().options.strip().override(button.style());
    dvui.icon(@src(), label, phoneTabIcon(tab), .{}, child.override(.{
        .color_text = @import("color_compat.zig").wrap(fg),
        .min_size_content = .{ .w = phone_nav.ICON, .h = phone_nav.ICON },
        .max_size_content = .{ .w = phone_nav.ICON, .h = phone_nav.ICON },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
    }));
    if (!active and show_tab_focus) button.drawFocus();
    const clicked = button.clicked();
    button.deinit();
    return clicked;
}

fn activatePhoneTab(tab: phone_nav.Tab) void {
    const next = phone_nav.hubAfterTap(tab, phone_hub);
    switch (tab) {
        .home => state.app.router.navigate(.home),
        .search => openSearch(),
        .library => state.app.router.navigate(.library),
        .browse, .more => {},
    }
    phone_hub = next;
    phone_hub_route = state.app.router.current;
    phone_hub_source = state.app.browse_source;
    rail_auto.visible = true;
    dvui.refresh(null, @src(), null);
}

/// The phone's Browse grid and More list share a scroll container.
fn renderPhoneHub() void {
    var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .hide }, .{
        .id_extra = @backingInt(phone_hub),
        .expand = .both,
        .background = false,
    });
    defer scroll.deinit();
    var col = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.xs, .y = theme.spacing.sm, .w = theme.spacing.xs, .h = theme.spacing.xl },
    });
    defer col.deinit();
    dvui.labelNoFmt(@src(), if (phone_hub == .more) i18n.t(.nav_more) else i18n.t(.nav_browse), .{}, .{
        .font = dvui.themeGet().font_body.withSize(theme.font_size.display).withWeight(.bold),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .margin = .{ .x = theme.spacing.xs, .y = 0, .w = 0, .h = theme.spacing.xs },
    });
    if (phone_hub == .more) renderMoreHub() else renderBrowseHub();
}

const browse_sources = WATCH_SOURCES ++ LISTEN_SOURCES ++ READ_SOURCES ++ [_]state.DrawerTab{.Web} ++ CONNECTED_SOURCES;
const browse_count = 1 + browse_sources.len;
pub var browse_tile_bounds: [browse_count]dvui.Rect.Physical = @splat(.{});

fn renderBrowseHub() void {
    const waterfall = phone_nav.Waterfall;
    const available = dvui.parentGet().data().contentRect().w;
    var grid = waterfall.init(available);
    const heights = [_]f32{ 148, 108, 128, 112, 144, 116, 108, 136 };
    var placement: [browse_count]usize = undefined;
    var sizes: [browse_count]f32 = undefined;
    const compact = grid.columns > 2 or grid.width < 150;
    for (0..browse_count) |i| {
        sizes[i] = if (grid.columns == 1) 104 else heights[i % heights.len] - @as(f32, if (compact) 8 else 0);
        placement[i] = grid.place(sizes[i]);
    }
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    defer row.deinit();
    for (0..grid.columns) |col| {
        var stack = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = col,
            .min_size_content = .{ .w = grid.width },
            .max_size_content = dvui.Options.MaxSize.width(grid.width),
            .margin = .{ .x = if (col > 0) waterfall.gap else 0 },
        });
        defer stack.deinit();
        for (placement, 0..) |target, i| {
            if (target != col) continue;
            const source: ?state.DrawerTab = if (i == 0) null else browse_sources[i - 1];
            if (!browseTile(source, i, grid.width, sizes[i])) continue;
            if (source) |tab| {
                phone_hub = .none;
                if (tab == .Web) {
                    state.navigateToTabNow(.Web);
                } else {
                    state.app.browse_source = tab;
                    state.app.drawer_tab = tab;
                    pickHub(.browse);
                }
            } else pickHub(.watching);
        }
    }
}

fn categoryColor(source: ?state.DrawerTab) dvui.Color {
    return if (source) |tab| switch (tab) {
        .TMDB, .Novels, .Radio => .{ .r = 164, .g = 133, .b = 255 },
        .YouTube, .Drama, .Music => .{ .r = 252, .g = 111, .b = 144 },
        .Anime, .Comics, .RSS => .{ .r = 255, .g = 167, .b = 85 },
        .Iptv, .Podcasts, .Web => .{ .r = 61, .g = 209, .b = 186 },
        else => theme.colors.accent,
    } else theme.colors.accent;
}

/// Empty searches are a launch point for a scoped query. Selecting a type
/// only changes this search, leaving the user's source preferences intact.
pub fn renderSearchCategories() void {
    const kinds = [_]struct { tab: state.DrawerTab, scope: search_mod.scope_model.Scope }{
        .{ .tab = .TMDB, .scope = .movies_tv },  .{ .tab = .Music, .scope = .music },
        .{ .tab = .YouTube, .scope = .youtube }, .{ .tab = .Anime, .scope = .anime },
        .{ .tab = .Iptv, .scope = .live_tv },    .{ .tab = .Podcasts, .scope = .podcasts },
        .{ .tab = .Comics, .scope = .comics },   .{ .tab = .Radio, .scope = .radio },
        .{ .tab = .Novels, .scope = .books },    .{ .tab = .RSS, .scope = .rss },
    };
    var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .hide }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var page = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = dvui.Rect.all(12) });
    defer page.deinit();
    dvui.labelNoFmt(@src(), i18n.t(.nav_search), .{}, .{
        .font = dvui.themeGet().font_body.withSize(theme.font_size.display).withWeight(.bold),
        .margin = .{ .h = 10 },
    });
    const available = page.data().contentRect().w;
    const cols = std.math.clamp(@as(usize, @intFromFloat(@max(1, (available + 10) / 157))), 1, 5);
    const width = @max(1, (available + 1) / @as(f32, @floatFromInt(cols)) - 10);
    var flow = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal });
    defer flow.deinit();
    for (kinds, 0..) |kind, i| {
        if (@import("profiles_ui.zig").blocksTab(kind.tab)) continue;
        const accent = categoryColor(kind.tab);
        const text = kind.scope.label();
        const picked = search_mod.currentScope() == kind.scope;
        var btn: dvui.ButtonWidget = undefined;
        btn.init(@src(), .{}, .{
            .id_extra = i,
            .label = .{ .text = text },
            .margin = .{ .w = 9, .h = 10 },
            .padding = .{ .x = 12, .y = 10, .w = 12, .h = 10 },
            .min_size_content = .{ .w = @max(1, width - 24), .h = 48 },
            .max_size_content = .{ .w = @max(1, width - 24), .h = 48 },
            .corners = dvui.CornerRect.all(16),
            .color_fill = .{ .color = theme.colors.bg_surface.lerp(accent, if (picked) 0.36 else 0.15) },
            .color_fill_press = .{ .color = theme.colors.bg_surface.lerp(accent, 0.4) },
            .color_fill_hover = .{ .color = theme.colors.bg_surface.lerp(accent, 0.25) },
            .background = true,
            .border = .{},
        });
        btn.processEvents();
        btn.drawBackground();
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
        dvui.icon(@src(), text, iconForTab(kind.tab), .{}, .{ .min_size_content = .{ .w = 21, .h = 21 }, .gravity_y = 0.5, .color_text = .{ .color = accent }, .margin = .{ .w = 9 } });
        const f = dvui.themeGet().font_body.withSize(13).withWeight(.bold);
        var title_buf: [128]u8 = undefined;
        dvui.labelNoFmt(@src(), components.twoLineTitle(text, f, @max(1, width - 56), &title_buf), .{}, .{ .font = f, .gravity_y = 0.5, .padding = .{} });
        row.deinit();
        const clicked = btn.clicked();
        btn.deinit();
        if (clicked) {
            search_mod.changeSearchScope(if (picked) .all else kind.scope);
            focus_search_next_frame = true;
            dvui.refresh(null, @src(), null);
        }
    }
}

fn browseTile(source: ?state.DrawerTab, i: usize, width: f32, height: f32) bool {
    const cc = @import("color_compat.zig");
    const label = if (source) |tab| tabLabel(tab) else i18n.t(.nav_watching);
    const glyph = if (source) |tab| iconForTab(tab) else icons.tvg.lucide.tv;
    const active = if (source) |tab| browseSourceActive(tab) else state.app.router.current == .watching;
    const accent = categoryColor(source);
    const base = theme.colors.bg_surface;
    const stops = [_]dvui.Gradient.Stop{
        .{ .offset = 0, .color = base.lerp(accent, if (active) 0.48 else 0.30) },
        .{ .offset = 1, .color = base.lerp(accent, 0.055) },
    };
    const fill: dvui.ColorOrGradient = .{ .gradient = .{ .linear = .{ .stops = &stops, .angle_degrees = 120 } } };
    const size: dvui.Size = .{ .w = width, .h = height };
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .id_extra = 9700 + i,
        .label = .{ .text = label },
        .min_size_content = size,
        .max_size_content = dvui.Options.MaxSize.size(size),
        .margin = .{ .h = phone_nav.Waterfall.gap },
        .padding = dvui.Rect.all(0),
        .border = dvui.Rect.all(0),
        .background = true,
        .corners = dvui.CornerRect.all(18),
        .color_fill = fill,
        .color_fill_hover = fill,
        .color_fill_press = cc.wrap(base.lerp(accent, 0.4)),
    });
    button.processEvents();
    button.drawBackground();
    browse_tile_bounds[i] = button.data().borderRectScale().r;
    var layer = dvui.overlay(@src(), .{ .expand = .both });
    const pad: f32 = if (width < 150 or height < 112) 12 else 16;
    const font = theme.mediaTitleFont(label, dvui.themeGet().font_body.withWeight(.bold).withSize(if (width < 155) 12 else theme.font_size.subtitle));
    var buf: [256]u8 = undefined;
    const text = components.twoLineTitle(label, font, @max(1, width - 2 * pad), &buf);
    const lines: f32 = if (std.mem.indexOfScalar(u8, text, '\n') != null) 2 else 1;
    const icon_space = height - 2 * pad - lines * font.lineHeight() - 6;
    const side: f32 = @max(0, @min(icon_space, if (height >= 128) @as(f32, 44) else 32));
    if (side >= 14) dvui.icon(@src(), label, glyph, .{}, .{
        .color_text = cc.wrap(accent.lerp(theme.colors.text_primary, 0.22)),
        .min_size_content = .{ .w = side, .h = side },
        .max_size_content = .{ .w = side, .h = side },
        .gravity_x = 1,
        .margin = .{ .y = pad, .w = pad },
        .padding = dvui.Rect.all(0),
    });
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = font,
        .gravity_y = 1,
        .color_text = cc.wrap(theme.colors.text_primary),
        .margin = .{ .x = pad, .h = pad },
        .padding = dvui.Rect.all(0),
    });
    layer.deinit();
    if (show_tab_focus) button.drawFocus();
    const clicked = button.clicked();
    button.deinit();
    return clicked;
}

fn renderMoreHub() void {
    if (anyHasMedia()) {
        var card = hubCard(10);
        defer card.deinit();
        if (hubRow("Now playing", icons.tvg.lucide.play, false, 9800)) pickHub(.player);
    }
    components.sectionHeader("Manage");
    {
        var card = hubCard(11);
        defer card.deinit();
        const manage_routes = [_]Route{ .downloads, .queue, .history, .assistant, .plugins };
        const manage_tabs = [_]state.DrawerTab{ .Downloads, .Queue, .History, .AI, .Plugins };
        for (manage_routes, manage_tabs, 0..) |route, tab, i| {
            if (hubRow(tabLabel(tab), iconForTab(tab), state.app.router.current == route, 9810 + i)) pickHub(route);
        }
    }
    components.sectionHeader("App");
    {
        var card = hubCard(12);
        defer card.deinit();
        if (hubRow(tabLabel(.Settings), iconForTab(.Settings), state.app.router.current == .settings, 9830)) pickHub(.settings);
        if (hubRow("System and logs", iconForTab(.Logs), state.app.router.current == .system, 9831)) pickHub(.system);
    }
}

fn pickHub(route: Route) void {
    phone_hub = .none;
    state.app.router.navigate(route);
    dvui.refresh(null, @src(), null);
}

fn hubCard(id: usize) *dvui.BoxWidget {
    return dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = id,
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
        .corners = theme.dims.rad_lg,
        .padding = dvui.Rect.all(theme.spacing.xs),
    });
}

pub var settings_row_bounds: dvui.Rect.Physical = .{};

fn hubRow(label: []const u8, glyph: []const u8, active: bool, id: usize) bool {
    const fill = if (active) theme.colors.bg_selected else transparent;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .label = .{ .text = label },
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = phone_nav.MIN_TOUCH - 2 * theme.spacing.xs },
        .max_size_content = dvui.Options.MaxSize.height(phone_nav.MIN_TOUCH - 2 * theme.spacing.xs),
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(fill),
        .color_fill_hover = @import("color_compat.zig").wrap(fill),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_pressed),
        .border = dvui.Rect.all(0),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_primary),
        .corners = theme.dims.rad_md,
        .margin = dvui.Rect.all(0),
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
    });
    if (id == 9830) settings_row_bounds = button.data().borderRectScale().r;
    button.processEvents();
    button.drawBackground();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    const child = button.data().options.strip().override(button.style());
    dvui.icon(@src(), label, glyph, .{}, child.override(.{
        .color_text = @import("color_compat.zig").wrap(if (active) theme.colors.accent else theme.colors.text_secondary),
        .min_size_content = .{ .w = 20, .h = 20 },
        .max_size_content = .{ .w = 20, .h = 20 },
        .gravity_y = 0.5,
    }));
    dvui.labelNoFmt(@src(), label, .{}, child.override(.{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .margin = .{ .x = theme.spacing.md, .y = 0, .w = 0, .h = 0 },
    }));
    dvui.icon(@src(), "Open", icons.tvg.lucide.@"chevron-right", .{}, child.override(.{
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        .min_size_content = theme.iconSize(.xs),
        .max_size_content = .{ .w = theme.iconSize(.xs).w, .h = theme.iconSize(.xs).h },
        .gravity_y = 0.5,
    }));
    row.deinit();
    if (!active) button.drawFocus();
    const clicked = button.clicked();
    button.deinit();
    return clicked;
}

const SidebarGroup = enum(u3) { watch, listen, read, web, manage };

fn sidebarGroup(group: SidebarGroup, label: []const u8, expanded: bool) bool {
    const bit = @as(u8, 1) << @backingInt(group);
    const closed = state.app.sidebar_closed_groups & bit != 0;
    const glyph = if (expanded)
        (if (closed) icons.tvg.lucide.@"chevron-right" else icons.tvg.lucide.@"chevron-down")
    else switch (group) {
        .watch => icons.tvg.lucide.film,
        .listen => icons.tvg.lucide.headphones,
        .read => icons.tvg.lucide.@"book-open",
        .web => icons.tvg.lucide.globe,
        .manage => icons.tvg.lucide.layers,
    };
    const section_active = switch (group) {
        .watch => state.app.router.current == .watching or anyBrowseSourceActive(&WATCH_SOURCES),
        .listen => anyBrowseSourceActive(&LISTEN_SOURCES),
        .read => anyBrowseSourceActive(&READ_SOURCES),
        .web => browseSourceActive(.Web) or anyBrowseSourceActive(&CONNECTED_SOURCES),
        .manage => switch (state.app.router.current) {
            .downloads, .queue, .history, .assistant, .plugins, .agents => true,
            else => false,
        },
    };
    if (sidebarRow(label, glyph, closed and section_active, expanded, 9400 + @as(usize, @backingInt(group)), true)) {
        state.app.sidebar_closed_groups ^= bit;
        state.markConfigDirty();
    }
    return state.app.sidebar_closed_groups & bit == 0;
}

fn anyBrowseSourceActive(sources: []const state.DrawerTab) bool {
    for (sources) |source| if (browseSourceActive(source)) return true;
    return false;
}

fn sidebarSection(sources: []const state.DrawerTab, expanded: bool, id: usize) void {
    for (sources, 0..) |source, i| {
        if (sidebarButton(tabLabel(source), iconForTab(source), browseSourceActive(source), expanded, id + i + 1)) {
            state.app.browse_source = source;
            state.app.drawer_tab = source;
            state.app.router.navigate(.browse);
        }
    }
}
fn sidebarButton(label: []const u8, glyph: []const u8, active: bool, expanded: bool, id: usize) bool {
    return sidebarRow(label, glyph, active, expanded, id, false);
}

fn sidebarRow(label: []const u8, glyph: []const u8, active: bool, expanded: bool, id: usize, group_heading: bool) bool {
    // Premium pass: items are 28px (20 + 2×4) on the 4px grid, contiguous so
    // Home/Search/Library stack edge to edge. Selection = bg_selected fill +
    // accent glyph only; the label stays primary ink. Group headings use the
    // sectionHeader treatment (uppercase, small bold, tertiary) with a
    // spacing.md lead so Watch/Listen/Read read as dividers, not items.
    const heading_gap: f32 = if (group_heading) theme.spacing.md else 0;
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .label = .{ .text = label },
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = if (group_heading) 16 else 20 },
        .max_size_content = .{ .w = 0, .h = if (group_heading) 16 else 20 },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(if (active and !group_heading) theme.colors.bg_selected else theme.transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(if (active and !group_heading) theme.colors.bg_selected else theme.colors.bg_hover),
        .color_fill_press = @import("color_compat.zig").wrap(theme.colors.bg_pressed),
        .border = dvui.Rect.all(0),
        .color_text = @import("color_compat.zig").wrap(if (group_heading) theme.colors.text_tertiary else if (active) theme.colors.text_primary else theme.colors.text_secondary),
        .corners = theme.dims.rad_sm,
        .margin = .{ .x = 0, .y = heading_gap, .w = 0, .h = 0 },
        .padding = .{ .x = theme.spacing.sm, .y = theme.spacing.xs, .w = theme.spacing.sm, .h = theme.spacing.xs },
    });
    button.processEvents();
    if (id == 8703) anime_sidebar_rect = button.data().borderRectScale().r;
    if (id == 8701) movies_sidebar_rect = button.data().borderRectScale().r;
    if (@import("builtin").is_test) switch (id) {
        9401 => listen_heading_for_test = button.data().borderRectScale().r,
        8610 => primary_sidebar_rects[0] = button.data().borderRectScale().r,
        8611 => primary_sidebar_rects[1] = button.data().borderRectScale().r,
        8612 => primary_sidebar_rects[2] = button.data().borderRectScale().r,
        else => {},
    };
    button.drawBackground();
    // Vertical when collapsed so the lone glyph's gravity_x can centre it.
    var row = dvui.box(@src(), .{ .dir = if (expanded) .horizontal else .vertical }, .{
        .expand = .both,
        .background = false,
        .color_fill = @import("color_compat.zig").wrap(theme.transparent),
    });
    const child = button.data().options.strip().override(button.style());
    const disclosure = group_heading and expanded;
    // Accent marks the current selection only: the active item's glyph, or a
    // collapsed group's glyph/chevron while it hides the active source.
    const glyph_color = if (active) theme.colors.accent else if (group_heading) theme.colors.text_tertiary else theme.colors.text_secondary;
    const glyph_size: dvui.Size = if (group_heading) theme.iconSize(.xs) else theme.iconSize(.sm);
    if (!disclosure) dvui.icon(@src(), label, glyph, .{}, child.override(.{
        .color_text = @import("color_compat.zig").wrap(glyph_color),
        .min_size_content = glyph_size,
        .max_size_content = .{ .w = glyph_size.w, .h = glyph_size.h },
        .gravity_x = if (expanded) 0 else 0.5,
        .gravity_y = 0.5,
    }));
    if (expanded) {
        var upper_buf: [64]u8 = undefined;
        const shown = if (group_heading and label.len <= upper_buf.len) blk: {
            for (label, 0..) |c, i| upper_buf[i] = std.ascii.toUpper(c);
            break :blk upper_buf[0..label.len];
        } else label;
        dvui.labelNoFmt(@src(), shown, .{}, child.override(.{
            .expand = .horizontal,
            .font = if (group_heading) dvui.themeGet().font_body.withSize(theme.font_size.small).withWeight(.bold) else dvui.themeGet().font_body,
            .gravity_y = 0.5,
            .margin = .{ .x = if (group_heading) 0 else theme.spacing.sm },
        }));
    }
    if (disclosure) dvui.icon(@src(), "Disclosure", glyph, .{}, child.override(.{
        .color_text = @import("color_compat.zig").wrap(glyph_color),
        .min_size_content = theme.iconSize(.xs),
        .max_size_content = .{ .w = theme.iconSize(.xs).w, .h = theme.iconSize(.xs).h },
        .gravity_y = 0.5,
    }));
    row.deinit();
    // A clicked row stays focused; the selected fill + accent glyph already
    // mark it, so only draw the ring on non-active rows (keyboard traversal).
    if (!active) button.drawFocus();
    if (!expanded) components.tipId(@src(), button.data().*, label, id);
    const clicked = button.clicked();
    button.deinit();
    return clicked;
}

/// Browse is one task with a source filter, not seventeen permanent navigation
/// tabs. Connectors remain reachable from the command palette even when their
/// setup is incomplete; Plugins/Settings owns configuration.
fn browseSourcePicker(dense: bool) void {
    if (browseSourceSelect(dense)) |picked| {
        state.app.browse_source = picked;
        state.app.drawer_tab = state.app.browse_source;
        state.app.router.navigate(.browse);
    }
}

/// Compact task-grouped source selector, retaining every source. Disconnected
/// integrations stay discoverable so their sign-in/recovery UI remains usable.
/// Keep it single-level: cascading hover submenus were fragile at the window
/// edges and could lose their anchor before a source click reached them.
fn browseSourceSelect(dense: bool) ?state.DrawerTab {
    var picked: ?state.DrawerTab = null;
    var menu = dvui.menu(@src(), .horizontal, .{
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .gravity_y = 0.5,
    });
    defer menu.deinit();

    const selected = state.app.browse_source;
    if (navigationMenuItem(selected, dense)) |anchor| {
        var popup = dvui.floatingMenu(@src(), .{ .from = anchor }, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .color_border = @import("color_compat.zig").wrap(theme.colors.border_subtle),
            .border = dvui.Rect.all(1),
            .padding = dvui.Rect.all(theme.spacing.xs),
            .corners = theme.dims.rad_lg,
        });
        defer popup.deinit();
        var choices = dvui.menu(@src(), .vertical, .{
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_surface),
            .corners = theme.dims.rad_lg,
        });
        defer choices.deinit();
        const routes = [_]Route{ .agents, .home, .search, .library, .watching };
        const labels = [_][]const u8{ "Agents", i18n.t(.nav_home), i18n.t(.nav_search), i18n.t(.nav_library), i18n.t(.nav_watching) };
        for (routes, labels, 0..) |route, label, i| {
            if (dvui.menuItemLabel(@src(), label, .{}, .{
                .id_extra = 8050 + i,
                .expand = .horizontal,
                .color_text = @import("color_compat.zig").wrap(if (state.app.router.current == route) theme.colors.accent else theme.colors.text_primary),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .padding = dvui.Rect.all(theme.spacing.sm),
            }) != null) {
                popup.close();
                if (route == .search) openSearch() else state.app.router.navigate(route);
            }
            if (route == .home and dvui.menuItemLabel(@src(), i18n.t(.nav_browser), .{}, .{
                .id_extra = 8049,
                .expand = .horizontal,
                .color_text = @import("color_compat.zig").wrap(if (browseSourceActive(.Web)) theme.colors.accent else theme.colors.text_primary),
                .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
                .padding = dvui.Rect.all(theme.spacing.sm),
            }) != null) {
                popup.close();
                state.navigateToTabNow(.Web);
            }
        }
        browseSourceSection("WATCH", &WATCH_SOURCES, 8100, &picked);
        browseSourceSection("LISTEN", &LISTEN_SOURCES, 8200, &picked);
        browseSourceSection("READ", &READ_SOURCES, 8300, &picked);
        browseSourceSection("WEB & LIBRARIES", &CONNECTED_SOURCES, 8400, &picked);
        // A leaf selection changes the view, including when choosing the
        // already-active source. dvui does not dismiss floating menus for us.
        if (picked != null) popup.close();
    }
    return picked;
}

/// Names the current destination, rather than showing Movies & TV on Search.
/// Compact widths retain the same menu behind one labelled icon and chevron.
fn navigationMenuItem(selected: state.DrawerTab, dense: bool) ?dvui.Rect.Natural {
    const route = state.app.router.current;
    const label = if (route == .browse) tabLabel(selected) else switch (route) {
        .home => i18n.t(.nav_home),
        .search => if (search_mod.currentScope() == .all) i18n.t(.nav_search) else search_mod.currentScope().label(),
        .watching => i18n.t(.nav_watching),
        .downloads => i18n.t(.nav_downloads),
        .queue => i18n.t(.nav_queue),
        .history => i18n.t(.nav_history),
        .player => "Now playing",
        .assistant => "Assistant",
        .settings => i18n.t(.nav_settings),
        .plugins => i18n.t(.nav_plugins),
        .system => i18n.t(.nav_logs),
        .agents => "Agents",
        .library => i18n.t(.nav_library),
        .connect => "Manage sources",
        .browse => unreachable,
    };
    const icon = if (route == .browse) iconForTab(selected) else switch (route) {
        .home => icons.tvg.lucide.house,
        .watching => icons.tvg.lucide.tv,
        .agents => icons.tvg.lucide.bot,
        else => icons.tvg.lucide.globe,
    };
    var item = dvui.menuItem(@src(), .{ .submenu = true }, .{
        .id_extra = 8000,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(transparent),
        .color_fill_hover = @import("color_compat.zig").wrap(theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .corners = theme.dims.rad_sm,
        .padding = dvui.Rect.all(6),
        .gravity_y = 0.5,
    });
    defer item.deinit();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{});
    defer row.deinit();
    const child = item.data().options.strip().override(item.style());
    dvui.icon(@src(), label, icon, .{}, child.override(.{
        .min_size_content = theme.iconSize(.sm),
        .max_size_content = .{ .w = theme.iconSize(.sm).w, .h = theme.iconSize(.sm).h },
        .gravity_y = 0.5,
    }));
    if (!dense) dvui.labelNoFmt(@src(), label, .{}, child.override(.{
        .gravity_y = 0.5,
        .margin = .{ .x = theme.spacing.xs, .y = 0, .w = theme.spacing.xs, .h = 0 },
    }));
    dvui.icon(@src(), "Choose destination or source", icons.tvg.lucide.@"chevron-down", .{}, child.override(.{
        .min_size_content = .{ .w = 12, .h = 12 },
        .max_size_content = .{ .w = 12, .h = 12 },
        .gravity_y = 0.5,
    }));
    if (dense) components.tipId(@src(), item.data().*, label, 8000);
    return item.activeRect();
}

fn browseSourceSection(label: []const u8, sources: []const state.DrawerTab, id: usize, picked: *?state.DrawerTab) void {
    const selected = state.app.browse_source;

    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .w = 232, .h = 14 },
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_tertiary),
        .padding = .{ .x = theme.spacing.sm, .y = 5, .w = theme.spacing.sm, .h = 2 },
    });
    for (sources, 0..) |source, i| {
        if (browseSourceMenuItem(source, id + i + 1, false, state.app.router.current == .browse and source == selected) != null) picked.* = source;
    }
}

/// A source menu row with a deliberately bounded icon. `dvui.menuItemIcon`
/// renders an icon-only item and forwards the row's full min size to the SVG;
/// using it for labelled source rows made every glyph expand to menu width.
fn browseSourceMenuItem(source: state.DrawerTab, id: usize, submenu: bool, active: bool) ?dvui.Rect.Natural {
    const player = state.app.router.current == .player;
    var item = dvui.menuItem(@src(), .{ .submenu = submenu }, .{
        .id_extra = id,
        .expand = if (submenu) .none else .horizontal,
        .min_size_content = .{ .w = if (submenu) 142 else 232, .h = if (submenu) 32 else 34 },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(if (active and !submenu) theme.colors.bg_elevated else if (player and submenu) transparent else theme.colors.bg_surface),
        .color_fill_hover = @import("color_compat.zig").wrap(if (player and submenu) theme.playerGlass(42) else theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(if (active and !submenu) theme.colors.accent else theme.colors.text_primary),
        .corners = theme.dims.rad_sm,
        .padding = .{ .x = theme.spacing.sm, .y = 5, .w = theme.spacing.sm, .h = 5 },
    });
    defer item.deinit();

    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    defer row.deinit();
    const child = item.data().options.strip().override(item.style());
    dvui.icon(@src(), tabLabel(source), iconForTab(source), .{}, child.override(.{
        .min_size_content = .{ .w = 18, .h = 18 },
        .max_size_content = .{ .w = 18, .h = 18 },
        .gravity_y = 0.5,
        .margin = .{ .x = 0, .y = 0, .w = 10, .h = 0 },
    }));
    dvui.labelNoFmt(@src(), tabLabel(source), .{}, child.override(.{
        .expand = .horizontal,
        .gravity_y = 0.5,
    }));
    if (submenu) {
        dvui.icon(@src(), "Open source menu", icons.tvg.lucide.@"chevron-down", .{}, child.override(.{
            .min_size_content = .{ .w = 14, .h = 14 },
            .max_size_content = .{ .w = 14, .h = 14 },
            .gravity_y = 0.5,
        }));
    }
    return item.activeRect();
}

/// Sidebar/header name of a source. Keys whose English text matches exactly go
/// through i18n, so the native shell follows the UI language like the drawer;
/// the rest ("Asian Drama", "Assistant", brand names) stay literal.
fn tabLabel(t: state.DrawerTab) []const u8 {
    return switch (t) {
        .Search => i18n.t(.nav_search),
        .Downloads => i18n.t(.nav_downloads),
        .TMDB => i18n.t(.nav_movies_tv),
        .YouTube => "YouTube",
        .Queue => i18n.t(.nav_queue),
        .Comics => i18n.t(.nav_comics),
        .Novels => i18n.t(.nav_novels),
        .Vndb => i18n.t(.nav_visual_novels),
        .Web => i18n.t(.nav_browser),
        .Anime => i18n.t(.nav_anime),
        .Drama => "Asian Drama",
        .Podcasts => i18n.t(.nav_podcasts),
        .Radio => i18n.t(.nav_radio),
        .Iptv => i18n.t(.nav_live_tv),
        .Music => i18n.t(.nav_music),
        .Wallpapers => i18n.t(.nav_wallpapers),
        .History => i18n.t(.nav_history),
        .RSS => "RSS",
        .Jellyfin => "Jellyfin",
        .Plex => "Plex",
        .Audiobooks => i18n.t(.nav_audiobooks),
        .Opds => "Reading",
        .Plugins => i18n.t(.nav_plugins),
        .Logs => i18n.t(.nav_logs),
        .Settings => i18n.t(.nav_settings),
        .AI => "Assistant",
    };
}

/// One icon vocabulary for every navigation surface — the legacy drawer rail
/// reuses this so the same destination never wears two different glyphs.
pub fn iconForTab(t: state.DrawerTab) []const u8 {
    return switch (t) {
        .Search => icons.tvg.lucide.search,
        .Downloads => icons.tvg.lucide.download,
        .TMDB => icons.tvg.lucide.film,
        .YouTube => brands.icon(.youtube),
        .Queue => icons.tvg.lucide.@"list-video",
        .Comics => icons.tvg.lucide.@"book-open",
        .Novels => icons.tvg.lucide.@"book-marked",
        .Vndb => icons.tvg.lucide.@"gamepad-2",
        .Web => icons.tvg.lucide.globe,
        // Distinct from Watching's tv glyph — the two sat adjacent in the
        // Watch group wearing the same icon.
        .Anime => icons.tvg.lucide.swords,
        .Drama => icons.tvg.lucide.clapperboard,
        .Podcasts => icons.tvg.lucide.podcast,
        .Radio => icons.tvg.lucide.radio,
        .Iptv => icons.tvg.lucide.@"monitor-play",
        .Music => icons.tvg.lucide.music,
        .Wallpapers => icons.tvg.lucide.image,
        .History => icons.tvg.lucide.history,
        .RSS => icons.tvg.lucide.rss,
        .Jellyfin => brands.icon(.jellyfin),
        .Plex => brands.icon(.plex),
        .Audiobooks => brands.icon(.audiobookshelf),
        .Opds => icons.tvg.lucide.@"library-big",
        .Plugins => icons.tvg.lucide.puzzle,
        .Logs => icons.tvg.lucide.@"scroll-text",
        .Settings => icons.tvg.lucide.settings,
        .AI => icons.tvg.lucide.@"message-square-text",
    };
}

/// Horizontal segment of sub-tabs (icon + label); updates `sel` on click.
/// Labels collapse to icons (with tooltips) when the strip is too narrow —
/// see `shell_tabs_pure.fitMode`.
/// Rendered inside a HORIZONTAL scroll strip with an explicit row height
/// (the posterStrip pattern): a plain box clipped trailing tabs off-screen on
/// narrow windows, and flexbox wrapping reported a collapsed min height here,
/// letting the page content render on top of the bar.
fn subTabs(tabs: []const state.DrawerTab, sel: *state.DrawerTab, id_extra: usize) void {
    subTabsOf(state.DrawerTab, tabs, sel, id_extra, tabLabel, iconForTab);
}

/// Generic body of `subTabs`, parameterised over the tab enum so the Plugins
/// route reuses the exact same strip (and its self-measuring height fix)
/// instead of a second copy that drifts. Each instantiation gets its own
/// `MeasuredH` static, which is what we want — one per strip.
fn subTabsOf(
    comptime T: type,
    tabs: []const T,
    sel: *T,
    id_extra: usize,
    comptime labelFn: fn (T) []const u8,
    comptime iconFn: fn (T) []const u8,
) void {
    // Strip height: SELF-MEASURED from the previous frame's laid-out bar
    // (plus a fallback floor). Exact-fit constants kept clipping label
    // descenders whenever the type ramp or fonts changed — the bar knows its
    // own height better than any hand-derived formula.
    const MeasuredH = struct {
        var h: f32 = 0;
    };
    const strip_h: f32 = if (MeasuredH.h > 1) MeasuredH.h else 32;
    var strip = dvui.scrollArea(@src(), .{ .horizontal = .auto, .vertical = .none, .horizontal_bar = .hide }, .{
        .id_extra = id_extra,
        .expand = .horizontal,
        .background = false,
        .min_size_content = .{ .w = 10, .h = strip_h },
        .max_size_content = dvui.Options.MaxSize.height(strip_h),
    });
    defer strip.deinit();

    // Narrow windows: drop inactive labels (then all labels) rather than let
    // the scroll strip silently clip trailing tabs. Hidden labels get a tooltip.
    var label_w: [16]f32 = undefined;
    const n = @min(tabs.len, label_w.len);
    var active_idx: usize = tabs.len;
    const font = dvui.Font.theme(.body);
    for (tabs[0..n], 0..) |t, i| {
        label_w[i] = font.textSize(labelFn(t)).w;
        if (sel.* == t) active_idx = i;
    }
    const tab_chrome: f32 = 2 + 2 + theme.spacing.sm * 2 + theme.iconSize(.sm).w;
    // A label costs its text, dvui's default label padding, and the icon gap.
    const lpad = dvui.LabelWidget.defaults.padding orelse dvui.Rect{};
    const label_gap = theme.spacing.xs + lpad.x + lpad.w;
    // Icon-only tabs keep the labelled height so icons stay vertically centred.
    const row_h = @max(22, font.textSize("M").h + lpad.y + lpad.h);
    const mode = shell_tabs.fitMode(strip.data().contentRect().w, theme.spacing.xs * 2, tab_chrome, label_gap, label_w[0..n], active_idx);

    var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id_extra,
        .padding = .{ .x = theme.spacing.xs, .y = 2, .w = theme.spacing.xs, .h = 2 },
    });
    defer bar.deinit();
    // Record the bar's converged height (previous frame's min size) so the
    // strip tracks the real content height instead of clipping descenders.
    if (dvui.minSizeGet(bar.data().id)) |ms| MeasuredH.h = ms.h;

    for (tabs, 0..) |t, i| {
        const active = sel.* == t;
        const fg = if (active) theme.colors.accent else theme.colors.text_secondary;
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = id_extra + i + 1,
            .min_size_content = .{ .w = 0, .h = row_h },
            .background = true,
            .color_fill = @import("color_compat.zig").wrap(if (active) theme.colors.bg_elevated else transparent),
            .corners = dvui.CornerRect.all(theme.radius.md),
            .padding = .{ .x = theme.spacing.sm, .y = 2, .w = theme.spacing.sm, .h = 2 },
            .margin = .{ .x = 2, .y = 0, .w = 2, .h = 0 },
        });
        defer row.deinit();
        if (navRowInteract(row)) sel.* = t;
        const with_label = shell_tabs.showLabel(mode, i, active_idx);
        dvui.icon(@src(), "tab", iconFn(t), .{}, .{
            .id_extra = id_extra + i + 1,
            .color_text = @import("color_compat.zig").wrap(fg),
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .x = 0, .y = 0, .w = if (with_label) theme.spacing.xs else 0, .h = 0 },
        });
        if (with_label) {
            _ = dvui.label(@src(), "{s}", .{labelFn(t)}, .{
                .id_extra = id_extra + i + 1,
                .color_text = @import("color_compat.zig").wrap(fg),
                .gravity_y = 0.5,
            });
        } else {
            components.tipId(@src(), row.data().*, labelFn(t), id_extra + i + 1);
        }
    }
}

/// In-page tab strip for the Plugins route. Mirrors the nav-bar Plugins menu
/// (same order, same labels — both read `router.PLUGIN_TABS`).
fn pluginSubTabs() void {
    var bar = page_controls.begin(@src());
    defer bar.deinit();
    pluginTabControls();
}
pub fn pluginTabControls() void {
    var items: [router.PLUGIN_TABS.len]page_controls.Item = undefined;
    for (router.PLUGIN_TABS, &items) |tab, *item| item.* = .{ .id = @backingInt(tab), .label = router.pluginTabLabel(tab), .icon = pluginTabIcon(tab) };
    // Labelled tabs whenever there is room; icon-only (with tooltips) on
    // narrow windows, where the page's search and actions need the width.
    const compact = @import("../core/scale_pure.zig").layoutUnits(dvui.windowRect().w, state.app.ui_scale) < 1000;
    if (page_controls.renderMenu(@src(), .{ .items = &items, .selected = @backingInt(state.app.plugin_tab) }, compact)) |id| state.app.plugin_tab = @fromBackingInt(@intCast(id));
}

fn pluginTabIcon(t: router.PluginTab) []const u8 {
    return switch (t) {
        .sources => icons.tvg.lucide.@"plug-zap",
        .suwayomi => icons.tvg.lucide.@"book-open",
        .debrid => icons.tvg.lucide.cloud,
        .trakt => brands.icon(.trakt),
        .content => icons.tvg.lucide.puzzle,
    };
}

var query_bounds: dvui.Rect.Physical = .{};
var query_clear_bounds: dvui.Rect.Physical = .{};
var focus_search_next_frame = false;
var query_id: ?dvui.Id = null;
var query_was_focused = false;
var omnibox_prev_route: @TypeOf(state.app.router.current) = .home;
pub fn clearQueryBoundsForTest() dvui.Rect.Physical {
    return query_clear_bounds;
}
pub fn queryFocusedForTest() bool {
    return query_id != null and dvui.focusedWidgetIdInCurrentSubwindow() == query_id;
}
pub fn queryBoundsForTest() dvui.Rect.Physical {
    return query_bounds;
}

var movies_sidebar_rect: dvui.Rect.Physical = .{};
pub fn sidebarMoviesBoundsForTest() dvui.Rect.Physical {
    return movies_sidebar_rect;
}

/// Scoped results belong to their content destination; only unscoped results
/// activate All content. Keep navigation consistent with the visible chip.
pub fn allContentActive() bool {
    return state.app.router.current == .search and search_mod.currentScope() == .all;
}
pub fn browseSourceActive(source: state.DrawerTab) bool {
    if (state.app.router.current == .browse) return state.app.browse_source == source;
    const scope = search_mod.currentScope();
    return state.app.router.current == .search and scope != .all and scope == search_mod.scope_model.forTab(@tagName(source));
}
