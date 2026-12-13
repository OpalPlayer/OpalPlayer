//! Native language picker. Language names and preview strings are shown in
//! their own language without changing the active locale on hover.
const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const i18n = @import("../core/i18n.zig");
const pure = @import("../core/i18n_pure.zig");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const wrap = @import("color_compat.zig").wrap;

var expanded = false;
var menu: dvui.Rect = .{};
var bounds: dvui.Rect.Physical = .{};
var system_index: usize = 0;

pub fn setOpenForTest(value: bool) void {
    if (!@import("builtin").is_test) @compileError("test only");
    expanded = value;
    system_index = i18n.systemIndex();
}

pub fn dismiss() bool {
    if (!expanded) return false;
    expanded = false;
    dvui.refresh(null, @src(), null);
    return true;
}

// Flags are visual hints only. Negotiation uses the language tags.
const flags = blk: {
    @setEvalBranchQuota(40_000);
    var files: [i18n.locales.len][]const u8 = undefined;
    for (i18n.locales, 0..) |locale, i| {
        const regions = .{
            .{ "en", "gb" },
            .{ "es", "es" },
            .{ "fr", "fr" },
            .{ "de", "de" },
            .{ "it", "it" },
            .{ "pt", "br" },
            .{ "nl", "nl" },
            .{ "sv", "se" },
            .{ "da", "dk" },
            .{ "pl", "pl" },
            .{ "cs", "cz" },
            .{ "ro", "ro" },
            .{ "hu", "hu" },
            .{ "tr", "tr" },
            .{ "fi", "fi" },
            .{ "nb", "no" },
            .{ "id", "id" },
            .{ "ms", "my" },
            .{ "vi", "vn" },
            .{ "ru", "ru" },
            .{ "uk", "ua" },
            .{ "el", "gr" },
        };
        for (regions) |pair| {
            if (std.mem.eql(u8, locale.tag, pair[0])) {
                files[i] = @embedFile("flags/" ++ pair[1] ++ ".png");
                break;
            }
        } else @compileError("Missing country icon for " ++ locale.tag);
    }
    break :blk files;
};

fn option(src: std.builtin.SourceLocation, index: usize, selected: bool, width: f32, trigger: bool) bool {
    const system = index == 0;
    const locale = if (system) system_index else index - 1;
    const name = if (system) i18n.t(.common_system_default) else i18n.locales[locale].name;
    const t = pure.resolved[locale];
    var buf: [160]u8 = undefined;
    const sample = if (system) i18n.locales[locale].name else std.fmt.bufPrint(&buf, "{s} · {s}", .{ t[@backingInt(pure.Key.nav_home)], t[@backingInt(pure.Key.nav_search)] }) catch name;
    const accent = theme.colors.accent;
    const height: f32 = if (trigger) 42 else 50;
    const content_w = @max(1, width - 22);
    var button: dvui.ButtonWidget = undefined;
    button.init(src, .{}, .{
        .id_extra = index,
        .label = .{ .text = name },
        .background = true,
        .color_fill = wrap(if (trigger) theme.colors.bg_surface else if (selected) accent.opacity(0.13) else theme.transparent),
        .color_fill_hover = wrap(theme.colors.bg_hover),
        .color_fill_press = wrap(accent.opacity(0.20)),
        .color_border = wrap(if (selected and !trigger) accent.opacity(0.5) else if (trigger) theme.colors.border_subtle else theme.transparent),
        .corners = dvui.CornerRect.all(theme.radius.md),
        .border = dvui.Rect.all(1),
        .padding = .{ .x = 8, .w = 8 },
        .margin = dvui.Rect.all(2),
        .min_size_content = .{ .w = content_w, .h = height },
        .max_size_content = .{ .w = content_w, .h = height },
    });
    defer button.deinit();
    button.processEvents();
    button.drawBackground();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .expand = .horizontal });
        defer row.deinit();
        if (system) {
            dvui.icon(@src(), "system", icons.tvg.lucide.globe, .{}, .{ .color_text = wrap(accent), .gravity_y = 0.5, .min_size_content = .{ .w = 24, .h = 18 }, .max_size_content = .{ .w = 24, .h = 18 } });
        } else {
            _ = dvui.image(@src(), .{ .source = .{ .imageFile = .{ .bytes = flags[locale], .invalidation = .bytes } } }, .{
                .gravity_y = 0.5,
                .min_size_content = .{ .w = 24, .h = 16 },
                .max_size_content = .{ .w = 24, .h = 16 },
                .corners = dvui.CornerRect.all(3),
                .padding = .{},
                .margin = .{},
            });
        }
        var copy = dvui.box(@src(), .{}, .{ .expand = .horizontal, .gravity_y = 0.5, .margin = .{ .x = 8 } });
        const space = @max(20, content_w - 54);
        var text: [192]u8 = undefined;
        const font = dvui.themeGet().font_body;
        _ = dvui.label(@src(), "{s}", .{components.elideMiddle(name, font, space, &text)}, .{
            .padding = .{},
            .margin = .{},
            .font = font,
            .color_text = wrap(if (selected and !trigger) accent else theme.colors.text_primary),
        });
        const small = font.withSize(theme.font_size.small);
        const preview = if (system or small.textSize(sample).w <= space) sample else t[@backingInt(pure.Key.nav_search)];
        _ = dvui.label(@src(), "{s}", .{components.elideMiddle(preview, small, space, &text)}, .{
            .padding = .{},
            .margin = .{},
            .font = small,
            .color_text = wrap(theme.colors.text_secondary),
        });
        copy.deinit();
        if (trigger or selected) {
            const icon = if (trigger) (if (expanded) icons.tvg.lucide.@"chevron-up" else icons.tvg.lucide.@"chevron-down") else icons.tvg.lucide.check;
            dvui.icon(@src(), "choice", icon, .{}, .{ .color_text = wrap(accent), .min_size_content = .{ .w = 16, .h = 16 }, .max_size_content = .{ .w = 16, .h = 16 }, .gravity_y = 0.5 });
        }
    }
    button.drawFocus();
    if (trigger) {
        const r = button.data().borderRectScale().r;
        if (expanded) {
            for (dvui.events()) |*e| {
                if (e.evt == .mouse and e.evt.mouse.action == .press and !bounds.contains(e.evt.mouse.p) and !r.contains(e.evt.mouse.p)) _ = dismiss();
            }
        }
        bounds = r;
    }
    return button.clicked();
}

pub fn render() void {
    _ = dvui.label(@src(), "{s}", .{i18n.t(.settings_language)}, .{
        .color_text = wrap(theme.colors.text_secondary),
        .margin = .{ .y = theme.spacing.sm, .h = theme.spacing.xs },
    });
    const selected = if (i18n.preference().len == 0) 0 else i18n.currentIndex() + 1;
    if (selected == 0) system_index = i18n.currentIndex();
    const width = dvui.parentGet().data().contentRect().w;
    if (option(@src(), selected, true, @min(width, 340), true)) {
        expanded = !expanded;
        if (expanded) system_index = i18n.systemIndex();
    }
    if (expanded) dropdown();
    var hint = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .expand = .horizontal, .color_text = wrap(theme.colors.text_tertiary), .background = false, .font = dvui.themeGet().font_body.withSize(theme.font_size.small) });
    hint.addText(i18n.t(.settings_language_hint), .{});
    hint.deinit();
}

fn dropdown() void {
    // The panel floats over other settings. Keep the tab entrance animation
    // from bleeding the underlying labels through the menu.
    const previous_alpha = dvui.currentWindow().alpha;
    dvui.alphaSet(1);
    defer dvui.alphaSet(previous_alpha);
    const a = bounds.toNatural();
    const win = dvui.windowRect();
    const w = @min(980, @max(1, win.w - 24));
    const cols: usize = if (w >= 940) 4 else if (w >= 705) 3 else if (w >= 430) 2 else 1;
    const rows = (i18n.locales.len + cols) / cols;
    const below = win.y + win.h - a.y - a.h - 14;
    const above = a.y - win.y - 14;
    const h = @min(@as(f32, @floatFromInt(rows * 56 + 16)), @max(80, @max(above, below)));
    menu = .{
        .x = std.math.clamp(a.x, win.x + 8, @max(win.x + 8, win.x + win.w - w - 8)),
        .y = if (below >= h) a.y + a.h + 4 else @max(win.y + 4, a.y - h - 4),
        .w = w,
        .h = h,
    };
    // A dropdown, not a dialog: the theme dialog tokens with a menu's fill,
    // border and radius.
    var fw = dvui.floatingWindow(@src(), .{ .modal = false, .rect = &menu, .open_flag = &expanded, .resize = .none }, theme.dialogOptions(.{ .padding = dvui.Rect.all(5) }).override(.{
        .color_fill = wrap(theme.colors.bg_elevated),
        .color_border = wrap(theme.colors.border_subtle),
        .corners = dvui.CornerRect.all(theme.radius.md),
    }));
    defer fw.deinit();
    bounds = fw.data().borderRectScale().r;
    var list = dvui.scrollArea(@src(), .{ .horizontal = .none, .vertical = .auto, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false });
    defer list.deinit();
    const cell = @floor(@max(1, list.data().contentRect().w - 10) / @as(f32, @floatFromInt(cols)));
    const selected = if (i18n.preference().len == 0) 0 else i18n.currentIndex() + 1;
    for (0..rows) |r| {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = r, .expand = .horizontal });
        defer row.deinit();
        for (r * cols..@min(i18n.locales.len + 1, (r + 1) * cols)) |i| {
            if (option(@src(), i, i == selected, cell, false)) {
                i18n.setPreference(if (i == 0) "" else i18n.locales[i - 1].tag);
                state.markConfigDirty();
                _ = dismiss();
            }
        }
    }
}
