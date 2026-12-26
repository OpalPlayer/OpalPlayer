//! Custom (client-side) window title bar.
//!
//! Replaces the OS-native title bar with an in-app one that matches Opal's
//! chrome: the window is made borderless and this module draws a slim bar with
//! the app name (left) and minimize / maximize-restore / close controls
//! (right). Dragging and edge-resizing are handled by the OS via
//! SDL_SetWindowHitTest, so window snapping and multi-monitor behavior stay
//! native — we only tell SDL which regions drag vs. resize.
//!
//! The same hit-test runs on macOS and Linux with native decorations, where
//! it only adds the header's title cluster as a drag handle.
//!
//! Enabled on Windows by default (state.app.custom_titlebar). On a build where
//! it's off, nothing here runs and the native title bar is kept.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const icons = @import("icons");
const c = @import("../core/c.zig");
const theme = @import("theme.zig");
const state = @import("../core/state.zig");
const geometry = @import("titlebar_geometry.zig");
const hit_pure = @import("titlebar_hit_pure.zig");

const is_windows = builtin.os.tag == .windows;
/// Desktop Linux/BSD: SDL's hit-test maps to _NET_WM_MOVERESIZE (X11) and
/// xdg_toplevel move/resize (Wayland), so the same borderless bar works there.
const is_unix_desktop = switch (builtin.os.tag) {
    .linux => !builtin.abi.isAndroid(),
    .freebsd, .openbsd, .netbsd => true,
    else => false,
};

/// Win32 window-procedure subclass (src/ui/win_titlebar.c). Fixes two things
/// SDL2 gets wrong for a borderless window and exposes no API for: maximize
/// sized to the raw screen instead of the monitor work area (so it covered the
/// taskbar), and caption double-click doing nothing. Stubbed off-Windows so
/// this file still compiles everywhere.
const native = if (is_windows) struct {
    extern fn opal_titlebar_install_native(win: ?*anyopaque) void;
    extern fn opal_titlebar_set_geometry(band: f32, controls: f32) void;
    extern fn opal_titlebar_begin_native_drag(win: ?*anyopaque) c_int;
    extern fn opal_titlebar_set_max_button(x0: f32, y0: f32, x1: f32, y1: f32) void;
    extern fn opal_titlebar_max_hover() c_int;
} else struct {
    fn opal_titlebar_set_max_button(x0: f32, y0: f32, x1: f32, y1: f32) void {
        _ = x0;
        _ = y0;
        _ = x1;
        _ = y1;
    }
    fn opal_titlebar_max_hover() c_int {
        return 0;
    }
    fn opal_titlebar_install_native(win: ?*anyopaque) void {
        _ = win;
    }
    fn opal_titlebar_set_geometry(band: f32, controls: f32) void {
        _ = band;
        _ = controls;
    }
    fn opal_titlebar_begin_native_drag(win: ?*anyopaque) c_int {
        _ = win;
        return 0;
    }
};

/// Logical (unscaled) bar height, in dvui points. Compact — just tall enough
/// for the logo + window controls.
pub const HEIGHT: f32 = geometry.HEIGHT;

/// Set by the close button; appFrame polls this and returns `.close`.
pub var close_requested: bool = false;

// The SDL window, captured on enable(). null until then.
var sdl_window: ?*c.sdl.SDL_Window = null;
var installed: bool = false;
var hit_test_installed: bool = false;
/// Header drag handle for the current frame (empty = none). See setHeaderDragRect.
var header_drag_rect: hit_pure.FracRect = .{};
/// Page-shell top row acting as the title bar (empty = none), plus the
/// interactive widgets inside it that must stay clickable. Rebuilt each frame;
/// the hit-test reads the last completed frame (same thread, no lock).
var inline_band: hit_pure.FracRect = .{};
const MAX_NO_DRAG = 16;
var no_drag: [MAX_NO_DRAG]hit_pure.FracRect = undefined;
var no_drag_len: usize = 0;
/// Hit-test inputs, published at the end of each frame by publishHitRegions
/// so a half-built frame is never consulted.
var hit_drag: [2]hit_pure.FracRect = undefined;
var hit_drag_len: usize = 0;
/// The window controls get a reserved slot (never dropped by the cap).
var controls_rect: hit_pure.FracRect = .{};
var hit_no_drag: [MAX_NO_DRAG + 1]hit_pure.FracRect = undefined;
var hit_no_drag_len: usize = 0;

// Physical-pixel geometry of the draggable band, refreshed each frame by
// render() and read by the (event-thread) hit-test callback. The band spans the
// bar height; the control buttons on the right are excluded so they stay
// clickable.
// Stored as FRACTIONS of the window (0..1), so the hit-test — which gets points
// in SDL's window-coordinate space — can compare without knowing whether that
// space is pixels or points (the fraction is invariant either way). This avoids
// the DPI coordinate-conversion bug that left the drag band mispositioned.
var band_frac: f32 = 0.05;
var controls_frac: f32 = 0.85;
var controls_active: bool = false;

fn playerOverlay() bool {
    return state.app.page_shell_enabled and state.app.router.current == .player;
}

/// Whether the custom (borderless) title bar is active: Windows and desktop
/// Linux/BSD. macOS keeps its native traffic lights; with the unified title
/// bar they float over the left of Opal's top row instead (see inlineBand).
pub fn active() bool {
    return (is_windows or is_unix_desktop) and state.app.custom_titlebar;
}

/// The page shell draws minimize / maximize / close at the end of its single
/// top row instead of a separate strip above it.
pub fn inlineControls() bool {
    return active() and state.app.page_shell_enabled;
}

/// The page shell's top row is the window's title bar: drag it from any gap,
/// double-click to maximize, drag to a screen edge to snap. True with the
/// inline controls, and on macOS with the unified (transparent) title bar.
pub fn inlineBand() bool {
    if (!state.app.page_shell_enabled) return false;
    return inlineControls() or @import("shell.zig").mac_titlebar_inset > 0;
}

/// Register the top row that acts as the title bar this frame. `r` is a
/// physical-pixel rect (dvui `borderRectScale().r`).
pub fn markBand(r: dvui.Rect.Physical) void {
    const wp = dvui.windowRectPixels();
    inline_band = hit_pure.fracRect(r.x, r.y, r.w, r.h, wp.w, wp.h);
}

/// Keep an interactive widget inside the band clickable. Widgets outside the
/// band are ignored, so shared buttons used elsewhere can't fill the list.
/// Call after markBand.
pub fn markNoDrag(r: dvui.Rect.Physical) void {
    if (no_drag_len >= MAX_NO_DRAG or inline_band.isEmpty()) return;
    const wp = dvui.windowRectPixels();
    const f = hit_pure.fracRect(r.x, r.y, r.w, r.h, wp.w, wp.h);
    if (f.isEmpty() or !overlaps(f, inline_band)) return;
    no_drag[no_drag_len] = f;
    no_drag_len += 1;
}

fn overlaps(a: hit_pure.FracRect, b: hit_pure.FracRect) bool {
    return a.x0 < b.x1 and b.x0 < a.x1 and a.y0 < b.y1 and b.y0 < a.y1;
}

/// Publish this frame's drag geometry to the hit-test, so a half-built frame
/// is never consulted. The page shell calls it when its frame is complete (an
/// idle app may not draw again for a while, and the row's layout may have just
/// changed); ensureEnabled calls it again before clearing for the next frame.
pub fn publishHitRegions() void {
    hit_drag_len = 0;
    if (!header_drag_rect.isEmpty()) {
        hit_drag[hit_drag_len] = header_drag_rect;
        hit_drag_len += 1;
    }
    if (!inline_band.isEmpty()) {
        hit_drag[hit_drag_len] = inline_band;
        hit_drag_len += 1;
    }
    hit_no_drag_len = 0;
    if (!controls_rect.isEmpty()) {
        hit_no_drag[0] = controls_rect;
        hit_no_drag_len = 1;
    }
    @memcpy(hit_no_drag[hit_no_drag_len..][0..no_drag_len], no_drag[0..no_drag_len]);
    hit_no_drag_len += no_drag_len;
    if (inlineControls()) {
        // The Win32 caption fallback knows only a full-width band; the
        // SDL hit-test above owns the merged row, so switch the fallback off.
        native.opal_titlebar_set_geometry(0, 1);
        // Immersive playback hid the row: nothing in it to click or snap.
        if (inline_band.isEmpty()) native.opal_titlebar_set_max_button(0, 0, 0, 0);
    }
}

/// Minimize / maximize-restore / close at the end of the page shell's top
/// row. `overlay` = drawn over video (transparent fill). Buttons fill the
/// row's height and sit flush with the window's right edge, like native ones.
/// macOS draws nothing here: its traffic lights stay native (left).
pub fn renderInlineControls(overlay: bool) void {
    if (comptime @import("../core/platform_pure.zig").mobile) return;
    if (!inlineControls()) return;
    const win = sdl_window;
    var group = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .vertical, .gravity_x = 1.0 });
    defer group.deinit();
    {
        const r = group.data().borderRectScale().r;
        const wp = dvui.windowRectPixels();
        controls_rect = hit_pure.fracRect(r.x, r.y, r.w, r.h, wp.w, wp.h);
    }

    if (inlineButton(9711, icons.tvg.lucide.minus, false, overlay, false, null)) {
        if (win != null) c.sdl.SDL_MinimizeWindow(win);
    }
    const maximized = win != null and (c.sdl.SDL_GetWindowFlags(win) & c.sdl.SDL_WINDOW_MAXIMIZED) != 0;
    var max_rect: dvui.Rect.Physical = undefined;
    // Windows 11 shows Snap Layouts when the OS sees HTMAXBUTTON under the
    // pointer; the window procedure then owns hover and click for this button.
    const native_hover = native.opal_titlebar_max_hover() != 0;
    if (inlineButton(9712, if (maximized) icons.tvg.lucide.copy else icons.tvg.lucide.square, false, overlay, native_hover, &max_rect)) {
        if (win != null) {
            if (maximized) c.sdl.SDL_RestoreWindow(win) else c.sdl.SDL_MaximizeWindow(win);
        }
    }
    const wp = dvui.windowRectPixels();
    const mf = hit_pure.fracRect(max_rect.x, max_rect.y, max_rect.w, max_rect.h, wp.w, wp.h);
    native.opal_titlebar_set_max_button(mf.x0, mf.y0, mf.x1, mf.y1);
    if (inlineButton(9713, icons.tvg.lucide.x, true, overlay, false, null)) {
        close_requested = true;
    }
}

fn inlineButton(id: u32, icon_data: []const u8, danger: bool, overlay: bool, force_hover: bool, rect_out: ?*dvui.Rect.Physical) bool {
    const cc = @import("color_compat.zig");
    const hover_fill = if (danger) theme.colors.danger else theme.colors.bg_hover;
    var data: dvui.WidgetData = undefined;
    const clicked = dvui.buttonIcon(@src(), "", icon_data, .{}, .{}, .{
        .id_extra = id,
        .data_out = &data,
        .expand = .vertical,
        .color_fill = cc.wrap(if (force_hover) hover_fill else theme.transparent),
        .color_fill_hover = cc.wrap(hover_fill),
        .color_text = cc.wrap(if (overlay) theme.colors.text_primary else theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(0),
        .margin = dvui.Rect.all(0),
        .padding = .{ .x = 16, .y = 0, .w = 16, .h = 0 },
        .min_size_content = .{ .w = 12, .h = 12 },
        .max_size_content = .{ .w = 12, .h = 12 },
    });
    if (rect_out) |out| out.* = data.borderRectScale().r;
    return clicked;
}

pub fn windowTitle(out: *[300]u8, player: ?*@import("../player/player.zig").MediaPlayer, loading_screen_visible: bool) [:0]const u8 {
    if (!loading_screen_visible) {
        if (player) |p| {
            var buf: [256]u8 = undefined;
            const title = @import("../core/text.zig").safeUtf8Buf(p.playbackDisplayTitle(&buf), &buf);
            if (title.len > 0) return @import("opal-fmt").bufPrintZ(out, "{s} - Opal", .{title}) catch unreachable;
        }
    }
    return "Opal";
}

/// SDL hit-test: map a point to drag / resize / normal. The geometry lives in
/// titlebar_hit_pure.classify; this only gathers the live inputs. DRAGGABLE is
/// the OS move (Windows HTCAPTION + Aero Snap, macOS window drag, X11
/// _NET_WM_MOVERESIZE, Wayland xdg move); RESIZE_* is a native edge resize.
/// SDL runs it on the thread that pumps window events, which is the UI thread
/// on every desktop backend, so the frame-written geometry needs no lock.
fn hitTest(win: ?*c.sdl.SDL_Window, area: [*c]const c.sdl.SDL_Point, data: ?*anyopaque) callconv(.c) c.sdl.SDL_HitTestResult {
    _ = data;
    var ww: c_int = 0;
    var wh: c_int = 0;
    c.sdl.SDL_GetWindowSize(win, &ww, &wh);
    const custom = active();
    // Resize borders only exist on the borderless custom title bar, and not
    // while maximized (no edges to grab).
    const wflags = if (win != null) c.sdl.SDL_GetWindowFlags(win) else 0;
    const maximized = (wflags & c.sdl.SDL_WINDOW_MAXIMIZED) != 0;
    const hit = hit_pure.classify(.{
        .fullscreen = (wflags & c.sdl.SDL_WINDOW_FULLSCREEN) != 0,
        .x = area.*.x,
        .y = area.*.y,
        .window_w = ww,
        .window_h = wh,
        .resize_border = if (custom and !maximized) 6 else 0,
        // Inline mode: the shell's row (drag_rects) is the band instead.
        .band_fraction = if (custom and !inlineControls()) band_frac else 0,
        .controls_fraction = if (custom and controls_active and !inlineControls()) controls_frac else null,
        .drag_rects = hit_drag[0..hit_drag_len],
        .no_drag_rects = hit_no_drag[0..hit_no_drag_len],
    });
    return switch (hit) {
        .normal => c.sdl.SDL_HITTEST_NORMAL,
        .draggable => c.sdl.SDL_HITTEST_DRAGGABLE,
        .resize_top_left => c.sdl.SDL_HITTEST_RESIZE_TOPLEFT,
        .resize_top => c.sdl.SDL_HITTEST_RESIZE_TOP,
        .resize_top_right => c.sdl.SDL_HITTEST_RESIZE_TOPRIGHT,
        .resize_right => c.sdl.SDL_HITTEST_RESIZE_RIGHT,
        .resize_bottom_right => c.sdl.SDL_HITTEST_RESIZE_BOTTOMRIGHT,
        .resize_bottom => c.sdl.SDL_HITTEST_RESIZE_BOTTOM,
        .resize_bottom_left => c.sdl.SDL_HITTEST_RESIZE_BOTTOMLEFT,
        .resize_left => c.sdl.SDL_HITTEST_RESIZE_LEFT,
    };
}

// Caption double-click on X11/Wayland. Windows maximizes natively (HTCAPTION)
// and macOS follows the system setting in its own title bar; a client-side
// _NET_WM_MOVERESIZE / xdg_toplevel.move has no such behaviour, so presses on a
// draggable region are counted here (SDL reports each one as
// SDL_WINDOWEVENT_HIT_TEST) and the toggle is applied on the UI thread.
const tracks_double_click = builtin.os.tag != .windows and builtin.os.tag != .macos;
var double_click: hit_pure.DoubleClick = .{};
var toggle_maximize_pending: std.atomic.Value(bool) = .init(false);

/// Call from the SDL event watch for every event. Cheap no-op off Linux/BSD
/// or while the custom title bar is off.
pub fn noteWindowEvent(event: *const c.sdl.SDL_Event) void {
    if (comptime !tracks_double_click) return;
    if (event.type != c.sdl.SDL_WINDOWEVENT or event.window.event != c.sdl.SDL_WINDOWEVENT_HIT_TEST) return;
    if (!active()) return;
    var gx: c_int = 0;
    var gy: c_int = 0;
    _ = c.sdl.SDL_GetGlobalMouseState(&gx, &gy);
    if (double_click.press(event.window.timestamp, gx, gy)) {
        toggle_maximize_pending.store(true, .release);
        state.wakeUi();
    }
}

fn applyPendingToggle(win: *c.sdl.SDL_Window) void {
    if (comptime !tracks_double_click) return;
    if (!toggle_maximize_pending.swap(false, .acq_rel)) return;
    if ((c.sdl.SDL_GetWindowFlags(win) & c.sdl.SDL_WINDOW_FULLSCREEN) != 0) return;
    if ((c.sdl.SDL_GetWindowFlags(win) & c.sdl.SDL_WINDOW_MAXIMIZED) != 0) c.sdl.SDL_RestoreWindow(win) else c.sdl.SDL_MaximizeWindow(win);
}

/// SDL2 rebuilds the Win32 style from SDL_WINDOW_BORDERLESS when leaving
/// fullscreen. Restore the native snap flags without reinstalling the hook.
pub fn restoreAfterFullscreen(win: *c.sdl.SDL_Window) void {
    if (is_windows and installed and active()) native.opal_titlebar_install_native(win);
}

/// Install the hit-test (every desktop OS) and, with the custom title bar,
/// make the window borderless. Call each frame before any chrome is drawn: it
/// self-gates, and it clears last frame's header drag handle so a hidden
/// header (immersive playback, page shell) stops dragging. `win` is dvui's
/// underlying SDL_Window.
pub fn ensureEnabled(win: ?*c.sdl.SDL_Window) void {
    publishHitRegions();
    header_drag_rect = .{};
    inline_band = .{};
    controls_rect = .{};
    no_drag_len = 0;
    if (comptime !hit_pure.platformSupported(builtin.os.tag, builtin.abi)) return;
    if (win == null) return;
    sdl_window = win;
    applyPendingToggle(win.?);
    if (!hit_test_installed) {
        hit_test_installed = true;
        _ = c.sdl.SDL_SetWindowHitTest(win, hitTest, null);
    }
    if (!active() or installed) return;
    installed = true;
    c.sdl.SDL_SetWindowBordered(win, c.sdl.SDL_FALSE);
    c.sdl.SDL_SetWindowResizable(win, c.sdl.SDL_TRUE);
    native.opal_titlebar_install_native(win);
}

/// Mark a widget as a window drag handle for the next hit tests. `r` is a
/// physical-pixel rect (dvui `borderRectScale().r`); it is stored as a window
/// fraction so it matches SDL's window coordinates at any DPI. Only labels and
/// images may sit under it: the OS consumes presses on a drag handle.
pub fn setHeaderDragRect(r: dvui.Rect.Physical) void {
    const wp = dvui.windowRectPixels();
    header_drag_rect = hit_pure.fracRect(r.x, r.y, r.w, r.h, wp.w, wp.h);
}

/// Enter the platform's native caption-drag loop from a drag gesture on the
/// video surface. Windows owns the move from here, including Aero Snap.
pub fn beginNativeDrag() bool {
    if (!active() or sdl_window == null) return false;
    return native.opal_titlebar_begin_native_drag(sdl_window) != 0;
}

fn ctlButton(id: u32, icon_data: []const u8, danger: bool) bool {
    return dvui.buttonIcon(@src(), "", icon_data, .{}, .{}, .{
        .id_extra = id,
        .color_fill = @import("color_compat.zig").wrap(if (playerOverlay()) theme.transparent else theme.colors.bg_surface),
        .color_fill_hover = @import("color_compat.zig").wrap(if (danger) theme.colors.danger else theme.colors.bg_hover),
        .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
        .border = dvui.Rect.all(0),
        .corners = dvui.CornerRect.all(0),
        .margin = dvui.Rect.all(0),
        .padding = .{ .x = 16, .y = 8, .w = 16, .h = 8 },
        .min_size_content = .{ .w = 12, .h = 12 },
        .max_size_content = .{ .w = 12, .h = 12 },
        .gravity_y = 0.5,
    });
}

/// Draw the bar. Call once, at the very top of the frame (above all other
/// chrome). No-op when the custom title bar isn't active.
pub fn render() void {
    // Comptime gate: the window-control body uses SDL2-only window calls.
    if (comptime !(is_windows or is_unix_desktop)) return;
    if (!active()) return;
    // The page shell carries the controls in its own top row.
    if (inlineControls()) return;
    const win = sdl_window;

    // Overlay lets us pin the brand hard-left and the window controls hard-right
    // independently (a plain horizontal box + spacer proved unreliable for the
    // right group). Full width, fixed compact height.
    var bar = dvui.overlay(@src(), .{
        .expand = .horizontal,
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(if (playerOverlay()) theme.transparent else theme.colors.bg_surface),
        .min_size_content = .{ .w = 0, .h = HEIGHT },
    });

    // The page shell keeps its brand beside the sidebar toggle. Only the
    // legacy chrome and full-screen player need a brand in this title strip.
    if (!state.app.page_shell_enabled or state.app.router.current == .player) {
        var left = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .gravity_x = 0.0,
            .gravity_y = 0.5,
            .padding = .{ .x = 10, .y = 0, .w = 0, .h = 0 },
        });
        defer left.deinit();
        _ = dvui.image(@src(), .{
            .source = .{ .imageFile = .{ .bytes = @embedFile("opal_logo_64.png"), .name = "opal-brand" } },
        }, .{
            .min_size_content = .{ .w = 16, .h = 16 },
            .max_size_content = .{ .w = 16, .h = 16 },
            .gravity_y = 0.5,
        });
        _ = dvui.label(@src(), "Opal", .{}, .{
            .color_text = @import("color_compat.zig").wrap(theme.colors.text_secondary),
            .gravity_y = 0.5,
            .margin = .{ .x = 8, .y = 0, .w = 0, .h = 0 },
        });
    }

    // Right: minimize / maximize-restore / close.
    {
        var right = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 1.0, .gravity_y = 0.5 });
        defer right.deinit();

        if (ctlButton(9701, icons.tvg.lucide.minus, false)) {
            if (win != null) c.sdl.SDL_MinimizeWindow(win);
        }
        const maximized = win != null and (c.sdl.SDL_GetWindowFlags(win) & c.sdl.SDL_WINDOW_MAXIMIZED) != 0;
        const max_icon = if (maximized) icons.tvg.lucide.copy else icons.tvg.lucide.square;
        if (ctlButton(9702, max_icon, false)) {
            if (win != null) {
                if (maximized) c.sdl.SDL_RestoreWindow(win) else c.sdl.SDL_MaximizeWindow(win);
            }
        }
        if (ctlButton(9703, icons.tvg.lucide.x, true)) {
            close_requested = true;
        }
    }

    bar.deinit();

    // The player draws this bar inside dvui.scale(ui_scale); other routes
    // draw it outside. The Win32 hit-test must exclude the *rendered* control
    // widths, not the unscaled 132-point footprint on the player route.
    // Fractions also work when SDL's window coordinates differ from pixels.
    const wr = dvui.windowRect();
    const hit = geometry.hitRegion(wr.w, wr.h, if (playerOverlay()) state.app.ui_scale else 1.0);
    band_frac = hit.band_fraction;
    controls_frac = hit.controls_fraction;
    controls_active = true;
    native.opal_titlebar_set_geometry(band_frac, controls_frac);
}
