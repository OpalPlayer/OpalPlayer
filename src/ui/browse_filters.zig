//! Shared browse menu shell. Views own menu data and apply returned action IDs;
//! this module owns layout, accessibility, visual state, and overflow.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("theme.zig");
const components = @import("components.zig");
const icons = @import("icons");
pub const cards = @import("media_card.zig");

/// A menu trigger with a drawn chevron (the UI font has no arrow glyphs).
pub fn dropdownTrigger(src: std.builtin.SourceLocation, label: []const u8, opts: dvui.Options) ?dvui.Rect.Natural {
    var trigger = dvui.menuItem(src, .{ .submenu = true }, opts);
    defer trigger.deinit();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
    defer row.deinit();
    const child = trigger.data().options.strip().override(trigger.style());
    dvui.labelNoFmt(@src(), label, .{}, child.override(.{ .gravity_y = 0.5 }));
    dvui.icon(@src(), "Open menu", icons.tvg.lucide.@"chevron-down", .{}, child.override(.{
        .min_size_content = .{ .w = 12, .h = 12 },
        .max_size_content = .{ .w = 12, .h = 12 },
        .gravity_y = 0.5,
        .margin = .{ .x = 6 },
    }));
    return trigger.activeRect();
}

pub const Item = struct {
    /// Stable within a menu, independent of display order and visibility.
    id: usize,
    label: []const u8,
    icon: ?[]const u8 = null,
    active: bool = false,
    visible: bool = true,
    enabled: bool = true,
    /// Sources sharing a glyph should use labels; distinct categories use icons.
    presentation: enum { icon, label, icon_label, adaptive } = .icon,
};
pub const Menu = struct {
    items: []const Item,
    selected: ?usize = null,
};

pub const Toolbar = struct {
    scroll: *dvui.ScrollAreaWidget,
    row: *dvui.BoxWidget,
    compact: bool,

    pub fn deinit(self: *Toolbar) void {
        self.row.deinit();
        self.scroll.deinit();
    }
    pub fn rect(self: Toolbar) dvui.Rect.Physical {
        return self.scroll.data().borderRectScale().r;
    }
    /// Native controls (search, genre selectors, year steppers) may be drawn
    /// between menus. They inherit this shell without provider callbacks here.
    pub fn menu(self: Toolbar, src: std.builtin.SourceLocation, config: Menu) ?usize {
        return renderMenu(src, config, self.compact);
    }
};

fn phoneLayout() bool {
    return @import("builtin").os.tag == .ios and @import("media_card.zig").phone();
}

pub fn begin(src: std.builtin.SourceLocation) Toolbar {
    if (@import("builtin").is_test) native_count = 0;
    const compact = dvui.parentGet().data().contentRect().w < 850;
    const phone = phoneLayout();
    const height = @max(if (phone) @as(f32, 52) else 0, @import("browse_layout_pure.zig").toolbarHeight(dvui.themeGet().font_body.size));
    const scroll = dvui.scrollArea(src, .{ .horizontal = .auto, .horizontal_bar = if (phone) .hide else .auto_overlay, .vertical = .none }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = height },
        .max_size_content = dvui.Options.MaxSize.height(height),
        .background = false,
    });
    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.bg_app),
    });
    return .{ .scroll = scroll, .row = row, .compact = compact };
}

pub fn renderMenu(src: std.builtin.SourceLocation, config: Menu, compact: bool) ?usize {
    var selected: ?usize = null;
    for (config.items) |entry| {
        var control = entry;
        if (config.selected) |id| control.active = id == control.id;
        if (control.presentation == .adaptive) control.presentation = if (compact) .icon else .label;
        if (item(src, control)) selected = control.id;
    }
    return selected;
}

pub fn item(src: std.builtin.SourceLocation, in: Item) bool {
    if (!in.visible) return false;
    const phone = phoneLayout();
    var config = in;
    // Icon-only toolbars are unreadable at a glance: the ACTIVE filter always
    // spells out its name next to its glyph so the current view is legible
    // without hovering. Inactive peers stay compact (tooltip carries the name).
    if ((config.active or phone) and config.enabled and config.icon != null and (config.presentation == .icon or config.presentation == .adaptive))
        config.presentation = .icon_label;
    var wd: dvui.WidgetData = undefined;
    const base = if (phone) theme.colors.bg_surface else theme.transparent;
    const selected = if (phone) theme.colors.bg_surface.lerp(theme.colors.accent, 0.21) else theme.colors.bg_elevated;
    const opts: dvui.Options = .{
        .id_extra = config.id,
        .data_out = &wd,
        .color_fill = @import("color_compat.zig").wrap(if (config.active) selected else base),
        .color_fill_hover = @import("color_compat.zig").wrap(if (config.enabled) theme.colors.bg_hover else theme.transparent),
        .color_text = @import("color_compat.zig").wrap(if (!config.enabled) theme.colors.text_tertiary else if (config.active) theme.colors.accent else theme.colors.text_secondary),
        .corners = if (phone) dvui.CornerRect.all(16) else theme.dims.rad_sm,
        .font = if (phone) dvui.themeGet().font_body.withSize(12).withWeight(if (config.active) .bold else .normal) else null,
        .padding = if (phone) .{ .x = 12, .w = 12, .y = 10, .h = 10 } else dvui.Rect.all(6),
        .margin = if (phone) .{ .w = 6 } else .{ .x = 1, .w = 1 },
        .gravity_y = 0.5,
        .min_size_content = if (phone) .{ .w = 20, .h = 24 } else theme.iconSize(.sm),
    };
    // Disabled controls are deliberately not focusable or actionable.
    if (!config.enabled) {
        if (config.icon != null and config.presentation != .label) {
            _ = dvui.icon(src, config.label, config.icon.?, .{}, opts);
        } else {
            _ = dvui.label(src, "{s}", .{config.label}, opts);
        }
        recordNative(config, wd);
        components.tipId(src, wd, config.label, config.id);
        return false;
    }
    const clicked = if (config.icon != null and config.presentation == .icon_label)
        iconLabelButton(src, config.label, config.icon.?, opts)
    else if (config.icon != null and config.presentation != .label)
        dvui.buttonIcon(src, config.label, config.icon.?, .{}, .{}, opts)
    else
        dvui.button(src, config.label, .{}, opts);
    recordNative(config, wd);
    components.tipId(src, wd, config.label, config.id);
    return clicked;
}

fn iconLabelButton(src: std.builtin.SourceLocation, label: []const u8, glyph: []const u8, opts: dvui.Options) bool {
    var button: dvui.ButtonWidget = undefined;
    button.init(src, .{}, opts.override(.{ .label = .{ .text = label } }));
    button.processEvents();
    button.drawBackground();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer row.deinit();
        const style = opts.strip().override(button.style());
        dvui.icon(@src(), label, glyph, .{}, style.override(.{ .min_size_content = theme.iconSize(.sm), .margin = .{ .w = 6 }, .gravity_y = 0.5, .color_text = @import("color_compat.zig").wrap(opts.color_text), .role = .none }));
        dvui.labelNoFmt(@src(), label, .{}, style.override(.{ .padding = dvui.Rect.all(0), .gravity_y = 0.5, .color_text = @import("color_compat.zig").wrap(opts.color_text), .role = .none }));
    }
    const clicked = button.clicked();
    button.drawFocus();
    button.deinit();
    return clicked;
}

pub fn divider(src: std.builtin.SourceLocation, id: usize) void {
    var box = dvui.box(src, .{}, .{
        .id_extra = id,
        .min_size_content = .{ .w = 1, .h = 18 },
        .background = true,
        .color_fill = @import("color_compat.zig").wrap(theme.colors.border_subtle),
        .margin = .{ .x = 6, .w = 6 },
        .gravity_y = 0.5,
    });
    box.deinit();
}

pub fn zoom(src: std.builtin.SourceLocation, current: f32, min: f32, max: f32) f32 {
    const action = renderMenu(src, .{ .items = &.{
        .{ .id = 99001, .label = "Smaller cards", .icon = icons.tvg.lucide.minus, .enabled = current > min },
        .{ .id = 99002, .label = "Larger cards", .icon = icons.tvg.lucide.plus, .enabled = current < max },
    } }, true) orelse return current;
    return std.math.clamp(current + @as(f32, if (action == 99001) -40 else 40), min, max);
}

// Native verification observes production controls; no separate test renderer.
pub const NativeControl = struct { id: usize, widget: dvui.Id, rect: dvui.Rect.Physical, active: bool, enabled: bool };
var native_controls: [128]NativeControl = undefined;
var native_count: usize = 0;
pub fn nativeControlsForTest() []const NativeControl {
    if (!@import("builtin").is_test) @compileError("Native fixture is test-only");
    return native_controls[0..native_count];
}
fn recordNative(config: Item, wd: dvui.WidgetData) void {
    if (@import("builtin").is_test and native_count < native_controls.len) {
        native_controls[native_count] = .{ .id = config.id, .widget = wd.id, .rect = wd.borderRectScale().r, .active = config.active, .enabled = config.enabled };
        native_count += 1;
    }
}
