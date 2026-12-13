//! "About this series" at the top of the reader's chapter drawer: AniList's
//! status, year, score, genres and synopsis, how many chapters a finished
//! series has against what this source lists, and related titles and
//! recommendations that search for themselves.
const std = @import("std");
const dvui = @import("dvui");
const theme = @import("../theme.zig");
const state = @import("../../core/state.zig");
const components = @import("../components.zig");
const reader_components = components;
const safeUtf8 = @import("../../core/text.zig").safeUtf8;
const core = @import("../../services/comics.zig");
const comic_info = @import("../../services/comic_info.zig");
const info_pure = @import("../../services/comic_info_pure.zig");

var info: comic_info.Info = .{};
var expanded = false;
var expanded_for: u64 = 0;

pub fn render() void {
    var name_buf: [256]u8 = undefined;
    const name = core.openSeriesName(&name_buf);
    if (name.len == 0) return;
    comic_info.ensure(name, info_pure.mangaRoute(state.app.comic.url_buf[0..state.app.comic.url_len]));
    const status = comic_info.snapshot(name, &info);
    if (status != .found and status != .loading) return;

    var box = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_elevated },
        .corners = theme.dims.rad_md,
        .margin = .{ .x = 4, .y = 4, .w = 4, .h = 6 },
        .padding = .{ .x = 12, .y = 8, .w = 12, .h = 8 },
    });
    defer box.deinit();
    const small = dvui.themeGet().font_body.withSize(theme.font_size.small);
    if (status == .loading) {
        _ = dvui.label(@src(), "Looking up this series…", .{}, .{ .font = small, .color_text = .{ .color = theme.colors.text_tertiary } });
        return;
    }

    _ = dvui.label(@src(), "{s}", .{safeUtf8(info.titleSlice())}, .{ .font = dvui.themeGet().font_heading.withWeight(.bold), .color_text = .{ .color = theme.colors.text_primary } });
    {
        var meta_buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&meta_buf);
        var parts: usize = 0;
        if (info.status.len > 0) {
            w.writeAll(info.status) catch {};
            parts += 1;
        }
        if (info.year) |y| {
            w.print("{s}{d}", .{ if (parts > 0) " · " else "", y }) catch {};
            parts += 1;
        }
        if (info.chapters) |c| {
            w.print("{s}{d} {s}", .{ if (parts > 0) " · " else "", c, info.provider.unit() }) catch {};
            parts += 1;
        }
        if (info.publisher_len > 0) {
            w.print("{s}{s}", .{ if (parts > 0) " · " else "", safeUtf8(info.publisherSlice()) }) catch {};
            parts += 1;
        }
        if (info.score) |s| w.print("{s}{d}% on {s}", .{ if (parts > 0) " · " else "", s, info.provider.label() }) catch {};
        if (w.end > 0) _ = dvui.label(@src(), "{s}", .{meta_buf[0..w.end]}, .{ .font = small, .color_text = .{ .color = theme.colors.text_secondary } });
    }
    if (core.openSeriesSummary()) |summary| {
        var line_buf: [96]u8 = undefined;
        if (info_pure.coverageLine(&line_buf, info.chapters, std.mem.eql(u8, info.status, "Completed"), summary.total)) |line|
            _ = dvui.label(@src(), "{s}", .{line}, .{ .font = small, .color_text = .{ .color = theme.colors.warning } });
    }

    // Collapsed by default, so the chapters stay in view below.
    const key = std.hash.Fnv1a_64.hash(info.titleSlice());
    if (key != expanded_for) {
        expanded_for = key;
        expanded = false;
    }
    if (expanded) {
        if (info.genres_len > 0) _ = dvui.label(@src(), "{s}", .{safeUtf8(info.genresSlice())}, .{ .font = small, .color_text = .{ .color = theme.colors.text_tertiary } });
        const synopsis = safeUtf8(info.synopsisSlice());
        if (synopsis.len > 0) {
            var tl = dvui.textLayout(@src(), .{ .break_lines = true }, .{
                .expand = .horizontal,
                .background = false,
                .color_text = .{ .color = theme.colors.text_secondary },
                .margin = .{ .y = 6 },
                // Lines up with the labels above.
                .padding = .{ .x = 4, .w = 4 },
            });
            tl.addText(synopsis, .{});
            tl.deinit();
        }
        relatedRow("Also known as", info.aliasesSlice(), false, 300);
        relatedRow("Related", info.relatedSlice(), true, 100);
        relatedRow("Readers also like", info.recommendedSlice(), false, 200);
    }
    const has_more = info.synopsis_len > 0 or info.genres_len > 0 or info.related_len > 0 or info.recommended_len > 0 or info.aliases_len > 0;
    if (has_more and components.actionButton(@src(), if (expanded) "Less" else "More about this series", .secondary, 1)) expanded = !expanded;
}

/// One row of titles that search for themselves when picked: comics search
/// for a manga, Opal's search for an anime.
fn relatedRow(heading: []const u8, rows: []const info_pure.Related, with_relation: bool, id: usize) void {
    if (rows.len == 0) return;
    _ = dvui.label(@src(), "{s}", .{heading}, .{ .id_extra = id, .font = dvui.themeGet().font_body.withSize(theme.font_size.small).withWeight(.bold), .color_text = .{ .color = theme.colors.text_secondary }, .margin = .{ .y = 6 } });
    var flex = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .id_extra = id, .expand = .horizontal });
    defer flex.deinit();
    for (rows, 0..) |*r, i| {
        var label_buf: [224]u8 = undefined;
        const title = safeUtf8(r.titleSlice());
        const label = if (with_relation)
            std.fmt.bufPrint(&label_buf, "{s}{s}: {s}", .{ r.relationSlice(), if (r.anime) " (anime)" else "", title }) catch title
        else if (r.anime)
            std.fmt.bufPrint(&label_buf, "{s} (anime)", .{title}) catch title
        else
            title;
        if (reader_components.actionButton(@src(), label, .secondary, id + i)) {
            if (r.anime) {
                @import("../../services/search.zig").submitQuery(title);
                state.app.router.navigate(.search);
            } else core.searchSeries(title);
            return;
        }
    }
}
