//! Comic reader: toolbar, page panes, page decode workers and the GPU page cache.
//! Textures are created and freed on the UI thread only.
const std = @import("std");
const components = @import("../components.zig");
const reader_components = @import("../components.zig");
const dvui = @import("dvui");
const state = @import("../../core/state.zig");
const theme = @import("../theme.zig");
const icons = @import("icons");
const alloc = @import("../../core/alloc.zig").allocator;
const safeUtf8 = @import("../../core/text.zig").safeUtf8;
const workers = @import("../../core/workers.zig");
const pure = @import("../../services/comics_pure.zig");
const media_card = @import("../media_card.zig");
const reader_pure = @import("../../services/reader_pure.zig");
const western = @import("../../services/western_comics.zig");
const narration = @import("../../services/comic_narration.zig");
const core = @import("../../services/comics.zig");
const chapter_list = @import("../../services/comic_chapter_list.zig");
const chapters_pure = @import("../../services/comic_chapters_pure.zig");

// ══════════════════════════════════════════════════════════
// Main Pane Content Rendering (full-area comic viewer)
// Called from ui.zig grid cell when provider == .comic_viewer
// ══════════════════════════════════════════════════════════

pub const ReaderToolbarLayout = struct {
    row: dvui.Rect.Physical = .{},
    chapter: dvui.Rect.Physical = .{},
    title: dvui.Rect.Physical = .{},
    info: dvui.Rect.Physical = .{},
    mode: dvui.Rect.Physical = .{},
    rtl: dvui.Rect.Physical = .{},
    zoom_out: dvui.Rect.Physical = .{},
    zoom_in: dvui.Rect.Physical = .{},
    previous: dvui.Rect.Physical = .{},
    next: dvui.Rect.Physical = .{},
    ocr: dvui.Rect.Physical = .{},
    narration: dvui.Rect.Physical = .{},
    more: dvui.Rect.Physical = .{},
    close: dvui.Rect.Physical = .{},
};
pub var reader_toolbar_for_test: ReaderToolbarLayout = .{};
test "Native Browse comic reader toolbar stays on one row and keeps navigation reachable" {
    const comic = &state.app.comic;
    const saved = .{ .title = comic.title, .title_len = comic.title_len, .url = comic.url_buf, .url_len = comic.url_len, .prev_len = comic.prev_url_len, .next_len = comic.next_url_len, .page = comic.current_page, .count = comic.page_count, .progress = comic.dl_progress.load(.acquire), .mode = comic.view_mode, .jump = comic.scroll_to_page, .picker = core.md_chapter_picker };
    defer {
        comic.title = saved.title;
        comic.title_len = saved.title_len;
        comic.url_buf = saved.url;
        comic.url_len = saved.url_len;
        comic.prev_url_len = saved.prev_len;
        comic.next_url_len = saved.next_len;
        comic.current_page = saved.page;
        comic.page_count = saved.count;
        comic.dl_progress.store(saved.progress, .release);
        comic.view_mode = saved.mode;
        comic.scroll_to_page = saved.jump;
        core.md_chapter_picker = saved.picker;
    }
    const Fixture = struct {
        fn frame(window: *dvui.Window, index: usize, click: ?dvui.Rect.Physical) !void {
            try window.begin(@as(i128, @intCast(index + 1)) * 16_666_667);
            errdefer _ = window.end(.{}) catch null;
            components.beginFrame();
            theme.setTheme();
            if (click) |bounds| {
                _ = try window.addEventMouseMotion(.{ .pt = bounds.center() });
                _ = try window.addEventMouseButton(.left, .press);
                _ = try window.addEventMouseButton(.left, .release);
            }
            var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            renderReaderToolbar();
            root.deinit();
            _ = try window.end(.{});
        }
        fn readerFrame(window: *dvui.Window, index: usize) !void {
            try window.begin(@as(i128, @intCast(index + 1)) * 16_666_667);
            errdefer _ = window.end(.{}) catch null;
            components.beginFrame();
            theme.setTheme();
            var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            renderPaneContent(0);
            root.deinit();
            _ = try window.end(.{});
        }
    };
    theme.markUiThread();
    const title = "The Mighty Thor (2015) #1 — A very long chapter title with 日本語 and extra words that must never force the controls into another row";
    @memcpy(comic.title[0..title.len], title);
    comic.title_len = title.len;
    const route = "mangadex:801513ba-a712-498c-8f57-cae55b38cc92";
    @memcpy(comic.url_buf[0..route.len], route);
    comic.url_len = route.len;
    // The series' chapter list, as the MangaDex loader publishes it.
    var list: chapter_list.Builder = .{};
    list.add(.{ .key = "c1", .title = "Ch. 1", .number = "1" });
    list.add(.{ .key = "c2", .title = "Ch. 2", .number = "2" });
    chapter_list.publish(&list, route, 0);
    defer chapter_list.clear();
    comic.prev_url_len = 1;
    comic.next_url_len = 1;
    comic.page_count = 34;
    comic.dl_progress.store(34, .release);
    for ([_]f32{ 1280, 800, 480, 375, 320, 240 }) |width| {
        comic.current_page = 3;
        comic.view_mode = .scroll;
        comic.scroll_to_page = false;
        core.md_chapter_picker = false;
        var backend = try dvui.backend.initWindow(.{ .io = @import("../../core/io_global.zig").io(), .org = "debpalash", .app = "Opal-comic-toolbar", .persist_window_geometry = false, .size = .{ .w = width, .h = 600 }, .vsync = false, .title = "Opal comic toolbar regression", .hidden = true });
        defer backend.deinit();
        var window = try dvui.Window.init(@src(), alloc, backend.backend(), .{});
        defer window.deinit();
        for (0..8) |i| try Fixture.frame(&window, i, null);
        const layout = reader_toolbar_for_test;
        const scale = backend.pixelSize().w / width;
        if (layout.chapter.w == 0 or layout.close.w == 0 or (width < 480 and layout.more.w == 0)) std.debug.print("Comic toolbar width={d}: {any}\n", .{ width, layout });
        try std.testing.expect(layout.row.h <= 36 * scale);
        for ([_]dvui.Rect.Physical{ layout.chapter, layout.info, layout.mode, layout.previous, layout.next, layout.close, if (width < 480) layout.more else layout.ocr, if (width < 480) layout.more else layout.narration }) |r| {
            try std.testing.expect(r.w > 0 and r.h > 0);
            try std.testing.expectApproxEqAbs(layout.mode.center().y, r.center().y, 1);
            try std.testing.expect(r.x >= layout.row.x);
            try std.testing.expect(r.x + r.w <= layout.row.x + layout.row.w + 1);
        }
        try std.testing.expect(layout.title.x + layout.title.w <= layout.info.x + 1);
        try Fixture.frame(&window, 8, layout.next);
        try std.testing.expectEqual(@as(usize, 4), comic.current_page);
        try Fixture.frame(&window, 9, reader_toolbar_for_test.mode);
        try std.testing.expect(comic.view_mode == .single_page);
        try Fixture.frame(&window, 10, reader_toolbar_for_test.chapter);
        try std.testing.expect(core.md_chapter_picker);
        core.md_chapter_picker = false;
        comic.view_mode = .scroll;
        comic.current_page = 20;
        comic.scroll_to_page = true;
        for (11..19) |i| try Fixture.readerFrame(&window, i);
        try std.testing.expectEqual(.scroll, comic.view_mode);
        try std.testing.expectEqual(@as(usize, 20), comic.current_page);
    }
}
fn readerButton(src: std.builtin.SourceLocation, icon: []const u8, label: []const u8, enabled: bool, active: bool, danger: bool, bounds: *dvui.Rect.Physical) bool {
    var data: dvui.WidgetData = undefined;
    const phone = media_card.phone();
    const glyph: f32 = if (phone) 20 else 16;
    const style: dvui.Options = .{ .data_out = &data, .min_size_content = .{ .w = glyph, .h = glyph }, .padding = dvui.Rect.all(if (phone) 12 else 4), .margin = dvui.Rect.all(if (phone) 0 else 1), .gravity_y = 0.5, .corners = theme.dims.rad_sm, .color_fill = .{ .color = if (active) theme.colors.accent else theme.transparent }, .color_fill_hover = .{ .color = theme.colors.bg_hover }, .color_text = .{ .color = if (!enabled) theme.colors.text_tertiary else if (danger) theme.colors.danger else if (active) theme.colors.text_on_accent else theme.colors.text_primary } };
    const clicked = if (enabled) dvui.buttonIcon(src, label, icon, .{}, .{}, style) else disabled: {
        dvui.icon(src, label, icon, .{}, style);
        break :disabled false;
    };
    bounds.* = data.borderRectScale().r;
    reader_components.tip(src, data, label);
    return clicked;
}
fn readerMenuItem(src: std.builtin.SourceLocation, label: []const u8) bool {
    return dvui.menuItemLabel(src, label, .{}, .{ .expand = .horizontal, .min_size_content = .{ .h = if (media_card.phone()) 40 else 0 }, .color_fill = .{ .color = theme.colors.bg_surface }, .color_fill_hover = .{ .color = theme.colors.bg_hover }, .color_text = .{ .color = theme.colors.text_primary } }) != null;
}
/// One stable-height strip. Long titles scroll within the remaining width;
/// narrow panes keep secondary actions in a menu instead of adding rows.
pub fn renderReaderToolbar() void {
    const comic = &state.app.comic;
    var layout: ReaderToolbarLayout = .{};
    const available = dvui.parentGet().data().contentRect().w;
    const phone = media_card.phone();
    const compact = phone or available < 480;
    const chapters = core.hasChapterList();
    var info_buffer: [64]u8 = undefined;
    // The page being read, in scroll mode too (it used to show only how many
    // pages had downloaded, so a long strip gave no sense of place).
    const page_info = reader_pure.positionLabel(&info_buffer, comic.current_page, comic.page_count, comic.dl_progress.load(.acquire), !compact);
    // The chapter's place in the series, then the page (reader_pure).
    var series_info_buffer: [96]u8 = undefined;
    const series = core.openSeriesSummary();
    // Compact rows keep the page only, so the close button stays on the row.
    const info = if (series != null and !compact) reader_pure.chapterPositionLabel(&series_info_buffer, series.?.position, series.?.total, page_info) else page_info;
    const saved_view = .{ comic.view_mode, comic.rtl, comic.zoom };
    // Mode, direction and zoom are remembered across restarts (core/config.zig).
    defer if (saved_view[0] != comic.view_mode or saved_view[1] != comic.rtl or saved_view[2] != comic.zoom) state.markConfigDirty();
    const info_font = dvui.themeGet().font_body.withSize(theme.font_size.small);
    const button_count: usize = 4 + @as(usize, @intFromBool(chapters)) + (if (compact) @as(usize, 1) else 5 + @as(usize, @intFromBool(comic.prev_url_len > 0)) + @as(usize, @intFromBool(comic.next_url_len > 0)));
    const touch = reader_pure.phoneToolbar(available, info_font.textSize(info).w, chapters);
    const hide_mode = phone and touch.hide_mode;
    const title_width = if (phone) touch.title else @max(0, available - @as(f32, @floatFromInt(button_count)) * 26 - info_font.textSize(info).w - 16);
    var spare: dvui.Rect.Physical = .{};
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = .{ .color = theme.colors.bg_surface }, .padding = .{ .x = 4, .y = 2, .w = 4, .h = 2 } });
    if (chapters and readerButton(@src(), icons.tvg.lucide.list, if (core.md_chapter_picker) "Hide chapters" else "Choose chapter", true, core.md_chapter_picker, false, &layout.chapter)) core.md_chapter_picker = !core.md_chapter_picker;
    if (!compact and comic.prev_url_len > 0 and readerButton(@src(), icons.tvg.lucide.@"chevrons-left", "Previous issue", true, false, false, &spare)) core.loadComic(comic.prev_url[0..comic.prev_url_len]);
    if (title_width > 0) {
        var title = dvui.scrollArea(@src(), .{ .horizontal = .auto, .horizontal_bar = .hide, .vertical = .none }, .{ .min_size_content = .{ .w = title_width, .h = 24 }, .max_size_content = .{ .w = title_width, .h = 24 }, .gravity_y = 0.5 });
        const text = safeUtf8(comic.title[0..comic.title_len]);
        _ = dvui.label(@src(), "{s}", .{text}, .{ .color_text = .{ .color = theme.colors.text_primary }, .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 } });
        layout.title = title.data().borderRectScale().r;
        reader_components.tip(@src(), title.data().*, text);
        title.deinit();
    } else {
        var spacer = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        spacer.deinit();
    }
    var info_data: dvui.WidgetData = undefined;
    _ = dvui.label(@src(), "{s}", .{info}, .{ .data_out = &info_data, .font = dvui.themeGet().font_body.withSize(theme.font_size.small), .color_text = .{ .color = theme.colors.text_secondary }, .gravity_y = 0.5, .padding = .{ .x = 4, .w = 4 } });
    layout.info = info_data.borderRectScale().r;
    const mode_icon = switch (comic.view_mode) {
        .scroll => icons.tvg.lucide.@"scroll-text",
        .single_page => icons.tvg.lucide.@"rectangle-vertical",
        .spread => icons.tvg.lucide.@"columns-2",
    };
    const mode_label = switch (comic.view_mode) {
        .scroll => "Reading mode: scroll (switch to single page)",
        .single_page => "Reading mode: single page (switch to two-page spread)",
        .spread => "Reading mode: two-page spread (switch to scroll)",
    };
    if (!hide_mode and readerButton(@src(), mode_icon, mode_label, true, false, false, &layout.mode)) {
        comic.view_mode = reader_pure.nextMode(comic.view_mode);
        comic.scroll_to_page = true;
    }
    if (!compact) {
        if (readerButton(@src(), icons.tvg.lucide.@"arrow-right-left", if (comic.rtl) "Right-to-left reading (switch to left-to-right)" else "Left-to-right reading (switch to right-to-left)", true, comic.rtl, false, &layout.rtl)) comic.rtl = !comic.rtl;
        if (readerButton(@src(), icons.tvg.lucide.@"zoom-out", "Zoom out", comic.zoom > reader_pure.ZOOM_MIN, false, false, &layout.zoom_out)) comic.zoom = reader_pure.zoomOut(comic.zoom);
        if (readerButton(@src(), icons.tvg.lucide.@"zoom-in", "Zoom in", comic.zoom < reader_pure.ZOOM_MAX, false, false, &layout.zoom_in)) comic.zoom = reader_pure.zoomIn(comic.zoom);
    }
    // The left / right chevrons follow the page layout, like the arrow keys.
    const left_dir = reader_pure.keyDirection(.left, comic.rtl);
    const right_dir = reader_pure.keyDirection(.right, comic.rtl);
    const left_target = reader_pure.stepPage(comic.view_mode, comic.current_page, comic.page_count, left_dir);
    const right_target = reader_pure.stepPage(comic.view_mode, comic.current_page, comic.page_count, right_dir);
    if (readerButton(@src(), icons.tvg.lucide.@"chevron-left", if (left_dir == .previous) "Previous page" else "Next page", left_target != null, false, false, &layout.previous)) _ = turnPage(left_dir);
    if (readerButton(@src(), icons.tvg.lucide.@"chevron-right", if (right_dir == .next) "Next page" else "Previous page", right_target != null, false, false, &layout.next)) _ = turnPage(right_dir);
    if (!compact) {
        if (comic.next_url_len > 0 and readerButton(@src(), icons.tvg.lucide.@"chevrons-right", "Next issue", true, false, false, &spare)) core.loadComic(comic.next_url[0..comic.next_url_len]);
        if (readerButton(@src(), icons.tvg.lucide.@"scan-text", "Read text from page", true, comic.show_ocr_overlay, false, &layout.ocr)) narration.ocrCurrentPage();
        if (readerButton(@src(), if (comic.narrating) icons.tvg.lucide.@"circle-stop" else icons.tvg.lucide.@"volume-2", "Toggle narration", true, comic.narrating, false, &layout.narration)) narration.toggleNarration();
    } else {
        var more = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        var menu = dvui.menu(@src(), .horizontal, .{ .background = false, .color_fill = .{ .color = theme.transparent }, .padding = dvui.Rect.all(0), .margin = dvui.Rect.all(if (phone) 0 else 1) });
        if (dvui.menuItemIcon(@src(), "More reader controls", icons.tvg.lucide.@"ellipsis-vertical", .{ .submenu = true }, .{ .min_size_content = .{ .w = 16, .h = 16 }, .padding = dvui.Rect.all(if (phone) 14 else 4), .color_fill = .{ .color = theme.transparent }, .color_text = .{ .color = theme.colors.text_primary } })) |anchor| {
            var popup = dvui.floatingMenu(@src(), .{ .from = anchor }, .{});
            defer popup.deinit();
            var items = dvui.menu(@src(), .vertical, .{ .background = true, .color_fill = .{ .color = theme.colors.bg_surface }, .border = dvui.Rect.all(1), .color_border = .{ .color = theme.colors.border_subtle } });
            defer items.deinit();
            if (hide_mode and readerMenuItem(@src(), switch (comic.view_mode) {
                .scroll => "Single page",
                .single_page => "Two-page spread",
                .spread => "Scroll pages",
            })) {
                comic.view_mode = reader_pure.nextMode(comic.view_mode);
                comic.scroll_to_page = true;
            }
            if (comic.prev_url_len > 0 and readerMenuItem(@src(), "Previous issue")) core.loadComic(comic.prev_url[0..comic.prev_url_len]);
            if (comic.next_url_len > 0 and readerMenuItem(@src(), "Next issue")) core.loadComic(comic.next_url[0..comic.next_url_len]);
            if (readerMenuItem(@src(), if (comic.rtl) "Read left to right" else "Read right to left")) comic.rtl = !comic.rtl;
            if (readerMenuItem(@src(), "Zoom in")) comic.zoom = reader_pure.zoomIn(comic.zoom);
            if (readerMenuItem(@src(), "Zoom out")) comic.zoom = reader_pure.zoomOut(comic.zoom);
            if (readerMenuItem(@src(), "Reset zoom")) comic.zoom = 1.0;
            if (readerMenuItem(@src(), "Read text from page")) narration.ocrCurrentPage();
            if (readerMenuItem(@src(), if (comic.narrating) "Stop narration" else "Start narration")) narration.toggleNarration();
        }
        menu.deinit();
        layout.more = more.data().borderRectScale().r;
        more.deinit();
    }
    if (readerButton(@src(), icons.tvg.lucide.x, "Close reader", true, false, true, &layout.close)) core.closeComic();
    layout.row = row.data().borderRectScale().r;
    row.deinit();
    if (@import("builtin").is_test) reader_toolbar_for_test = layout;
}

pub fn renderPaneContent(pane_idx: usize) void {
    _ = pane_idx;
    core.drainDecodedPages();

    if (state.app.comic.is_loading.load(.acquire)) {
        // A slow or dead source must not trap the reader: the load can be
        // abandoned from here (and with Escape / Back, see dismissReader).
        {
            var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .background = true, .color_fill = .{ .color = theme.colors.bg_surface }, .padding = .{ .x = 4, .y = 2, .w = 4, .h = 2 } });
            defer bar.deinit();
            var title_buf: [256]u8 = undefined;
            _ = dvui.label(@src(), "{s}", .{@import("../../core/text.zig").safeUtf8Buf(state.app.comic.title[0..@min(state.app.comic.title_len, state.app.comic.title.len)], &title_buf)}, .{ .expand = .horizontal, .gravity_y = 0.5, .color_text = .{ .color = theme.colors.text_primary }, .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 } });
            var bounds: dvui.Rect.Physical = .{};
            if (readerButton(@src(), icons.tvg.lucide.x, "Cancel loading", true, false, true, &bounds)) core.cancelLoad();
        }
        // Show download progress
        var prog_buf: [64]u8 = undefined;
        const prog_str = @import("opal-fmt").bufPrintZ(&prog_buf, "Loading comic... {d}/{d} pages", .{
            state.app.comic.dl_progress.load(.acquire), state.app.comic.page_count,
        }) catch "Loading...";
        _ = dvui.label(@src(), "{s}", .{prog_str}, .{
            .color_text = .{ .color = theme.colors.accent },
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .expand = .both,
        });
        return;
    }

    if (core.loadFailure()) |failure| {
        var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .margin = dvui.Rect.all(16),
        });
        defer panel.deinit();
        _ = dvui.label(@src(), "{s}", .{failure.message()}, .{
            .color_text = .{ .color = theme.colors.text_primary },
            .gravity_x = 0.5,
        });
        var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
        defer actions.deinit();
        if (components.actionButton(@src(), "Back to comics", .secondary, 1)) core.closeComic();
        // The series may be on another installed source.
        if (failure != .age_confirmation and failure != .creator_warning and components.actionButton(@src(), "Find on other sources", .primary, 3)) {
            core.findElsewhere(core.openChapterNumber());
            return;
        }
        if (failure == .age_confirmation or failure == .creator_warning) {
            const comic = &state.app.comic;
            var publisher_buf: [512]u8 = undefined;
            if (core.publisherConfirmationUrl(comic.url_buf[0..comic.url_len], &publisher_buf)) |url| {
                if (components.actionButton(@src(), "Open publisher website", .primary, 2)) {
                    var buf: [512]u8 = undefined;
                    const link = @import("opal-fmt").bufPrintZ(&buf, "{s}", .{url}) catch return;
                    _ = @import("../../core/c.zig").sdl.SDL_OpenURL(link.ptr);
                }
            }
        }
        return;
    }

    renderReaderToolbar();
    const western_reader = western.pure.splitRoute(state.app.comic.url_buf[0..state.app.comic.url_len]) != null;
    if (core.hasChapterList()) {
        if (core.md_chapter_picker) {
            const phone = media_card.phone();
            var chapter_scroll = dvui.scrollArea(@src(), .{}, .{ .expand = if (phone) .both else .horizontal, .min_size_content = .{ .h = 100 }, .max_size_content = .{ .w = std.math.floatMax(f32), .h = if (phone) std.math.floatMax(f32) else 320 } });
            defer chapter_scroll.deinit();
            // About this series (AniList), then the chapters.
            @import("series_about.zig").render();
            var chapter_buttons = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal });
            defer chapter_buttons.deinit();
            var i: usize = 0;
            while (core.readerChapterRow(i, western_reader)) |row| : (i += 1) {
                var label_buf: [200]u8 = undefined;
                const label = chapterLabel(&label_buf, safeUtf8(row.title()), row.read) catch continue;
                if (reader_components.actionButton(@src(), label, if (row.selected) .primary else .secondary, 72100 + i)) {
                    core.md_chapter_picker = false;
                    core.loadComic(row.route());
                    break;
                }
            }
            if (phone) return;
        }
    }
    // ── Reader keyboard navigation (handled in-scope; input.zig untouched) ──
    // Arrows follow the page layout (reader_pure.keyDirection: in a
    // right-to-left book the left arrow turns forward); J / K are always
    // previous / next. Spread mode steps a whole spread (reader_pure.stepPage).
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        const ke = e.evt.key;
        if (ke.action != .down and ke.action != .repeat) continue;
        if (ke.mod.control() or ke.mod.command() or ke.mod.alt()) continue;
        const key: reader_pure.NavKey = switch (ke.code) {
            .left => .left,
            .right => .right,
            .j => .j,
            .k => .k,
            else => continue,
        };
        if (turnPage(reader_pure.keyDirection(key, state.app.comic.rtl))) e.handled = true;
    }

    const jump_to_page = state.app.comic.scroll_to_page;
    state.app.comic.scroll_to_page = false;
    const zoom = reader_pure.clampZoom(state.app.comic.zoom);

    if (state.app.comic.view_mode != .scroll) {
        // Page modes: the end card floats over the bottom of the last page,
        // so the page and the way on are on screen together.
        var stack = dvui.overlay(@src(), .{ .expand = .both });
        defer stack.deinit();
        defer if (reader_pure.atChapterEnd(state.app.comic.view_mode, state.app.comic.current_page, state.app.comic.page_count)) renderEndOfChapter();
        // Single page / two-page spread. Zoomed pages scroll both ways.
        var sp_scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_surface },
        });
        defer sp_scroll.deinit();

        if (jump_to_page) sp_scroll.si.scrollToOffset(.vertical, 0);

        const view = sp_scroll.data().contentRect();
        const count = state.app.comic.page_count;
        const spread_mode = state.app.comic.view_mode == .spread;
        const s: reader_pure.Spread = if (spread_mode) reader_pure.spreadAt(state.app.comic.current_page, count) else .{ .first = state.app.comic.current_page };
        if (count > 0 and s.first < count) {
            const order = reader_pure.displayOrder(s, state.app.comic.rtl);
            const slot_w = if (s.second != null) @max((view.w - 8) / 2, 10) else @max(view.w - 4, 10);
            const fit: reader_pure.Fit = if (spread_mode) .page else .width;
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
            for (order) |maybe| {
                const pg = maybe orelse continue;
                renderPageImage(pg, slot_w, view.h - 4, fit, zoom);
            }
            row.deinit();
            const lo = s.first;
            const hi = s.second orelse s.first;
            enforcePageCache(lo, hi, reader_pure.NEIGHBOUR_RADIUS);
            prefetchNeighbours(lo, hi);
        }
    } else {
        // Scroll mode — all pages stacked vertically
        var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_surface },
        });
        var jump_offset: ?f32 = null;

        // Get available width from scroll area
        const avail_w = scroll.data().contentRect().w;

        // Use actual scroll geometry, not current_page, to admit decode work.
        // Keep offscreen pages at their full aspect ratio so the entire issue
        // remains reachable and the scrollbar does not collapse behind us.
        var page_top: f32 = 0;
        const selected_page = state.app.comic.current_page;
        var on_screen_lo: usize = std.math.maxInt(usize);
        var on_screen_hi: usize = 0;
        for (0..state.app.comic.page_count) |pg| {
            const width = @max(avail_w - 4, 10) * zoom;
            const source_width = state.app.comic.page_widths[pg];
            const source_height = state.app.comic.page_heights[pg];
            const height = if (source_width > 0 and source_height > 0) width * @as(f32, @floatFromInt(source_height)) / @as(f32, @floatFromInt(source_width)) else width * 1.5;
            const top = page_top;
            page_top += height + 2;
            if (jump_to_page and pg == selected_page) jump_offset = top;
            if (!jump_to_page and scroll.si.viewport.y >= top and scroll.si.viewport.y < page_top) state.app.comic.current_page = pg;
            if (top + height >= scroll.si.viewport.y and top <= scroll.si.viewport.y + scroll.si.viewport.h) {
                on_screen_lo = @min(on_screen_lo, pg);
                on_screen_hi = @max(on_screen_hi, pg);
            }
            var page_box = dvui.box(@src(), .{ .dir = .vertical }, .{
                .id_extra = pg,
                .gravity_x = 0.5,
                .padding = .{ .x = 0, .y = 1, .w = 0, .h = 1 },
            });
            defer page_box.deinit();

            if (!pure.readerPageVisible(top, height, scroll.si.viewport.y, scroll.si.viewport.h)) {
                if (state.app.comic.page_textures[pg]) |texture| {
                    dvui.textureDestroyLater(texture);
                    state.app.comic.page_textures[pg] = null;
                }
                _ = dvui.spacer(@src(), .{ .min_size_content = .{ .w = width, .h = height } });
                continue;
            }

            renderPageImage(pg, width, 0, .width, 1.0);
        }
        // The end of the strip says what comes next.
        if (state.app.comic.page_count > 0) renderEndOfChapter();
        // Scroll bounds are only final after layout is committed.
        const scroll_info = scroll.si;
        scroll.deinit();
        if (jump_offset) |offset| scroll_info.scrollToOffset(.vertical, offset);
        // Offscreen pages already freed above; the byte budget still caps a
        // tall viewport full of huge strips (never evicting what is on screen).
        if (on_screen_lo <= on_screen_hi) enforcePageCache(on_screen_lo, on_screen_hi, state.app.comic.page_count);
    }

    // ═══════════════════════════════════════════════════════
    // OCR Text Overlay (shows extracted text at bottom)
    // ═══════════════════════════════════════════════════════
    if (state.app.comic.show_ocr_overlay) {
        const pg = state.app.comic.current_page;
        if (pg < state.MAX_COMIC_PAGES and state.app.comic.ocr_done[pg]) {
            const text_len = state.app.comic.ocr_lens[pg];
            var ocr_panel = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .background = true,
                .color_fill = .{ .color = theme.playerGlass(230) },
                .color_border = .{ .color = theme.colors.accent },
                .border = .{ .x = 0, .y = 1, .w = 0, .h = 0 },
                .padding = .{ .x = 10, .y = 6, .w = 10, .h = 6 },
                .max_size_content = .{ .w = 0, .h = 120 },
            });
            defer ocr_panel.deinit();

            var ocr_scroll = dvui.scrollArea(@src(), .{}, .{
                .expand = .both,
                // background=false: don't paint the scrollArea's default (light)
                // fill over the dark OCR panel above (color_fill 10,10,14). Same
                // theme-respect fix as the dev-log scroll area.
                .background = false,
            });
            defer ocr_scroll.deinit();

            if (text_len > 0) {
                // OCR output is raw PP-OCR bytes (and @min-truncated to 4095,
                // which can cut a codepoint) — invalid UTF-8 drawn to dvui panics
                // the whole app. Snapshot+validate a copy (worker rewrites this
                // buffer mid-frame, so safeUtf8Buf, not plain safeUtf8).
                var ocr_safe_buf: [4096]u8 = undefined;
                const ocr_safe = @import("../../core/text.zig").safeUtf8Buf(state.app.comic.ocr_texts[pg][0..text_len], &ocr_safe_buf);
                _ = dvui.label(@src(), "{s}", .{ocr_safe}, .{
                    .id_extra = 30000,
                    .color_text = .{ .color = theme.colors.text_primary },
                });
            } else {
                _ = dvui.label(@src(), "No text detected on this page", .{}, .{
                    .id_extra = 30001,
                    .color_text = .{ .color = theme.colors.text_secondary },
                });
            }
        } else if (pg < state.MAX_COMIC_PAGES and !state.app.comic.ocr_done[pg]) {
            _ = dvui.label(@src(), "Running OCR…", .{}, .{
                .id_extra = 30002,
                .color_text = .{ .color = theme.colors.accent },
                .padding = .{ .x = 10, .y = 4, .w = 0, .h = 4 },
            });
        }
    }

    // Narration indicator
    if (state.app.comic.narrating) {
        _ = dvui.label(@src(), "Narrating…", .{}, .{
            .id_extra = 30010,
            .color_text = .{ .color = theme.colors.accent },
            .padding = .{ .x = 10, .y = 3, .w = 0, .h = 3 },
            .background = true,
            .color_fill = .{ .color = theme.playerGlass(200) },
        });
    }
}

/// The end of a chapter: what it was, what comes next (and any chapters this
/// source skips before it), where it sits in the series, and the way on.
fn renderEndOfChapter() void {
    const comic = &state.app.comic;
    var end: chapter_list.EndOfChapter = .{};
    const listed = core.openEndOfChapter(&end);
    var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
        .gravity_x = 0.5,
        .gravity_y = 1.0,
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_elevated },
        .color_border = .{ .color = theme.colors.border_subtle },
        .border = dvui.Rect.all(1),
        .corners = theme.dims.rad_md,
        .margin = .{ .x = 8, .y = 12, .w = 8, .h = 12 },
        .padding = .{ .x = 16, .y = 12, .w = 16, .h = 12 },
        .min_size_content = .{ .w = 280 },
    });
    defer panel.deinit();
    var line_buf: [256]u8 = undefined;
    const heading = if (listed and end.title_len > 0)
        std.fmt.bufPrint(&line_buf, "End of {s}", .{safeUtf8(end.titleSlice())}) catch "End of chapter"
    else
        "End of this issue";
    _ = dvui.label(@src(), "{s}", .{heading}, .{ .font = dvui.themeGet().font_title, .color_text = .{ .color = theme.colors.text_primary }, .gravity_x = 0.5 });

    var detail_buf: [256]u8 = undefined;
    if (listed and end.has_next) {
        const next_line = std.fmt.bufPrint(&detail_buf, "Next: {s}", .{safeUtf8(end.nextTitleSlice())}) catch "";
        _ = dvui.label(@src(), "{s}", .{next_line}, .{ .color_text = .{ .color = theme.colors.text_secondary }, .gravity_x = 0.5 });
        if (end.gap) |gap| {
            var gap_buf: [128]u8 = undefined;
            const gap_line = if (gap.from == gap.to)
                std.fmt.bufPrint(&gap_buf, "Chapter {d} is not on this source.", .{gap.from}) catch ""
            else
                std.fmt.bufPrint(&gap_buf, "Chapters {d}–{d} are not on this source.", .{ gap.from, gap.to }) catch "";
            _ = dvui.label(@src(), "{s}", .{gap_line}, .{ .color_text = .{ .color = theme.colors.warning }, .gravity_x = 0.5 });
        }
    } else if (listed) {
        _ = dvui.label(@src(), "You're caught up: this is the newest chapter on this source.", .{}, .{ .color_text = .{ .color = theme.colors.text_secondary }, .gravity_x = 0.5 });
    }
    if (core.openSeriesSummary()) |s| if (s.total > 0) {
        var stats_buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&stats_buf);
        if (s.position) |p| w.print("Chapter {d} of {d}", .{ p, s.total }) catch {} else w.print("{d} chapters", .{s.total}) catch {};
        w.print(" · {d} read", .{s.read}) catch {};
        if (s.missing > 0) w.print(" · {d} missing", .{s.missing}) catch {};
        _ = dvui.label(@src(), "{s}", .{stats_buf[0..w.end]}, .{ .font = dvui.themeGet().font_body.withSize(theme.font_size.small), .color_text = .{ .color = theme.colors.text_tertiary }, .gravity_x = 0.5 });
    };

    // Chapters this source skips, or newer than it has: search the others.
    // Its own row, so narrow windows keep every button whole.
    if (listed) if (chapters_pure.findTarget(end.gap, end.has_next, core.openChapterNumber())) |wanted| {
        var find_buf: [64]u8 = undefined;
        const label = if (end.gap != null)
            std.fmt.bufPrint(&find_buf, "Find Ch. {d} on other sources", .{wanted / 1000}) catch "Find on other sources"
        else
            "Find newer chapters on other sources";
        var find_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .margin = .{ .y = 6 } });
        defer find_row.deinit();
        if (components.actionButton(@src(), label, .secondary, 4)) {
            core.findElsewhere(wanted);
            return;
        }
    };
    var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .margin = .{ .y = 8 } });
    defer actions.deinit();
    if (comic.next_url_len > 0) {
        if (components.actionButton(@src(), if (listed) "Read next chapter" else "Next issue", .primary, 1)) {
            core.loadComic(comic.next_url[0..comic.next_url_len]);
            return;
        }
    }
    if (core.hasChapterList() and components.actionButton(@src(), "All chapters", .secondary, 2)) core.md_chapter_picker = true;
    if (components.actionButton(@src(), "Back to comics", .secondary, 3)) core.closeComic();
}

/// Step one page (or spread) in reading order. True when the page changed.
/// Forward from the last page goes on to the next chapter.
pub fn turnPage(dir: reader_pure.Direction) bool {
    const cm = &state.app.comic;
    const target = reader_pure.stepPage(cm.view_mode, cm.current_page, cm.page_count, dir) orelse {
        if (dir == .next and cm.next_url_len > 0 and reader_pure.atChapterEnd(cm.view_mode, cm.current_page, cm.page_count)) {
            core.loadComic(cm.next_url[0..cm.next_url_len]);
            return true;
        }
        return false;
    };
    cm.current_page = target;
    cm.scroll_to_page = true;
    return true;
}

/// Draw one page (decoded texture or a placeholder) sized by reader_pure.
fn renderPageImage(pg: usize, box_w: f32, box_h: f32, fit: reader_pure.Fit, zoom: f32) void {
    core.decodePageTexture(pg);
    if (state.app.comic.page_textures[pg]) |tex| {
        const size = reader_pure.displaySize(state.app.comic.page_widths[pg], state.app.comic.page_heights[pg], box_w, box_h, fit, zoom);
        _ = dvui.image(@src(), .{ .source = .{ .texture = tex } }, .{
            .id_extra = pg + 10000,
            .min_size_content = .{ .w = size.w, .h = size.h },
            .gravity_x = 0.5,
            .gravity_y = 0.0,
        });
    } else {
        renderPagePlaceholder(pg, box_w);
    }
}

/// A drawer row: the chapter name, then "Read" once finished or the page
/// reached while part-way ("Ch. 6 · 12/40").
fn chapterLabel(buf: []u8, title: []const u8, read: @import("../../services/comic_library.zig").ChapterRead) ![:0]u8 {
    const fmt = @import("opal-fmt");
    return switch (read.mark) {
        .finished => fmt.bufPrintZ(buf, "{s} · Read", .{title}),
        .started => if (read.pages > 0)
            fmt.bufPrintZ(buf, "{s} · {d}/{d}", .{ title, @min(read.page + 1, read.pages), read.pages })
        else
            fmt.bufPrintZ(buf, "{s}", .{title}),
        .unread => fmt.bufPrintZ(buf, "{s}", .{title}),
    };
}

fn residentBytes(out: *[state.MAX_COMIC_PAGES]u64) u64 {
    var total: u64 = 0;
    for (out, 0..) |*b, i| {
        b.* = if (state.app.comic.page_textures[i] != null) reader_pure.textureBytes(state.app.comic.page_widths[i], state.app.comic.page_heights[i]) else 0;
        total +|= b.*;
    }
    return total;
}

/// Free decoded pages outside the neighbour window / over the byte budget
/// (reader_pure.pickEviction). On-screen pages are never evicted. Sizes stay
/// in page_widths/heights so layout does not jump; bytes stay for re-decode.
fn enforcePageCache(visible_lo: usize, visible_hi: usize, radius: usize) void {
    var resident: [state.MAX_COMIC_PAGES]u64 = undefined;
    _ = residentBytes(&resident);
    while (reader_pure.pickEviction(&resident, visible_lo, visible_hi, radius, reader_pure.TEXTURE_BUDGET_BYTES)) |victim| {
        if (state.app.comic.page_textures[victim]) |texture| dvui.textureDestroyLater(texture);
        state.app.comic.page_textures[victim] = null;
        resident[victim] = 0;
    }
}

/// Decode the next / previous pages ahead of a page turn while the budget
/// has room. The decode worker limit still bounds concurrent work.
fn prefetchNeighbours(lo: usize, hi: usize) void {
    var resident: [state.MAX_COMIC_PAGES]u64 = undefined;
    const total = residentBytes(&resident);
    const count = @min(state.app.comic.page_count, resident.len);
    var d: usize = 1;
    while (d <= reader_pure.NEIGHBOUR_RADIUS) : (d += 1) {
        if (hi + d < count and reader_pure.prefetchAllowed(hi + d, lo, hi, reader_pure.NEIGHBOUR_RADIUS, total, reader_pure.TEXTURE_BUDGET_BYTES)) core.decodePageTexture(hi + d);
        if (lo >= d and reader_pure.prefetchAllowed(lo - d, lo, hi, reader_pure.NEIGHBOUR_RADIUS, total, reader_pure.TEXTURE_BUDGET_BYTES)) core.decodePageTexture(lo - d);
    }
}

fn renderPagePlaceholder(pg: usize, available_width: f32) void {
    core.page_decode_mutex.lock();
    const failed = core.page_decode_failed[pg];
    const missing = core.page_missing[pg];
    core.page_decode_mutex.unlock();
    const status = reader_pure.pageStatusLabel(reader_pure.pageStatus(core.pageReady(pg), failed, missing));
    var label_buf: [80]u8 = undefined;
    const label = @import("opal-fmt").bufPrintZ(&label_buf, "Page {d} {s}", .{ pg + 1, status }) catch "Preparing page…";
    const width = @max(available_width - 4, 10);
    var placeholder = dvui.box(@src(), .{ .dir = .vertical }, .{
        .id_extra = pg + 12000,
        .min_size_content = .{ .w = width, .h = width * 1.5 },
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_surface },
    });
    defer placeholder.deinit();
    var stack = dvui.box(@src(), .{ .dir = .vertical }, .{ .id_extra = pg + 13000, .gravity_x = 0.5, .gravity_y = 0.5 });
    defer stack.deinit();
    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = pg + 11000,
        .color_text = .{ .color = theme.colors.text_secondary },
        .gravity_x = 0.5,
    });
    // A page the source did not deliver can be asked for again in place.
    if (missing and !failed) {
        var retry = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = pg + 14000, .gravity_x = 0.5 });
        defer retry.deinit();
        if (reader_components.actionButton(@src(), "Retry page", .secondary, 74000 + pg)) core.retryPage(pg);
    }
}
