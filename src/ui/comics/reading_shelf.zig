//! The Reading shelf at the top of the comics grid: series read recently,
//! newest first, each with the chapter read last and how many chapters the
//! source has added since. A card opens the chapter read last, at its page;
//! its end card leads on to the next chapter.
const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const theme = @import("../theme.zig");
const media_card = @import("../media_card.zig");
const state = @import("../../core/state.zig");
const poster = @import("../../core/poster.zig");
const io = @import("../../core/io_global.zig");
const safeUtf8Buf = @import("../../core/text.zig").safeUtf8Buf;
const library = @import("../../services/comic_library.zig");
const shelf = @import("../../services/comic_shelf.zig");
const core = @import("../../services/comics.zig");

var items: [shelf.SHELF_MAX]library.ShelfItem = undefined;
var count: usize = 0;
var loaded_changes: ?u32 = null;
var slots: [shelf.SHELF_MAX]Slot = @splat(.{});

/// One card's cover: fetched off the UI thread, uploaded on it.
const Slot = struct {
    pixels: ?[]u8 = null,
    tex: ?dvui.Texture = null,
    w: u32 = 0,
    h: u32 = 0,
    fetching: bool = false,
    url_hash: u64 = 0,
    active: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    retry_after_ms: i64 = 0,

    fn prepare(self: *Slot, url: []const u8) ?dvui.Texture {
        const hash = std.hash.Fnv1a_64.hash(url);
        if (self.active) {
            if (!self.done.load(.acquire)) return null;
            self.active = false;
            if (self.pixels == null) self.retry_after_ms = io.monotonicMilliTimestamp() + 30_000;
        }
        if (self.url_hash != hash) {
            poster.deinitPoster(&self.pixels, &self.tex);
            self.* = .{ .url_hash = hash };
        }
        if (url.len == 0) return null;
        _ = poster.uploadIfReady(&self.pixels, self.w, self.h, &self.tex);
        if (self.tex == null and self.pixels == null and io.monotonicMilliTimestamp() >= self.retry_after_ms) {
            self.done.store(false, .release);
            self.active = poster.fetchAsyncPublished(url, &self.pixels, &self.w, &self.h, &self.fetching, &self.done);
        }
        return self.tex;
    }
};

/// Free the covers. Called after the poster workers drain, before the
/// renderer goes away (main.zig, beside Home's library art).
pub fn deinitArt() void {
    for (&slots) |*slot| {
        if (slot.active and !slot.done.load(.acquire)) continue;
        poster.deinitPoster(&slot.pixels, &slot.tex);
        slot.* = .{};
    }
}

/// Native captures: show these series instead of the database's.
pub fn setFixtureForTest(rows: []const library.ShelfItem) void {
    count = @min(rows.len, items.len);
    @memcpy(items[0..count], rows[0..count]);
    loaded_changes = library.changes.load(.acquire);
}

fn reload() void {
    const now = library.changes.load(.acquire);
    if (loaded_changes != null and loaded_changes.? == now) return;
    loaded_changes = now;
    count = library.loadShelf(&items);
}

/// The shelf shows on the default listing, not over a search's results.
pub fn wanted() bool {
    return core.sr_query_len == 0 and core.browser_lookup == null;
}

/// Draw the shelf; nothing when no series has been read.
pub fn render(card_w_target: f32) void {
    reload();
    if (count == 0) return;
    shelf.autoRefresh();

    var section = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .margin = .{ .x = 4, .y = 0, .w = 4, .h = theme.spacing.sm } });
    defer section.deinit();
    {
        var hdr = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{ .x = theme.spacing.xs, .y = theme.spacing.sm, .w = theme.spacing.xs, .h = theme.spacing.xs } });
        defer hdr.deinit();
        dvui.icon(@src(), "Reading", icons.tvg.lucide.@"book-open", .{}, .{
            .color_text = .{ .color = theme.colors.text_tertiary },
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .w = theme.spacing.sm },
        });
        _ = dvui.label(@src(), "Reading", .{}, .{
            .color_text = .{ .color = theme.colors.text_primary },
            .font = dvui.themeGet().font_heading.withSize(theme.font_size.title).withWeight(.bold),
            .gravity_y = 0.5,
        });
        if (shelf.refreshing()) _ = dvui.label(@src(), "Checking for new chapters…", .{}, .{
            .color_text = .{ .color = theme.colors.text_tertiary },
            .font = media_card.metaFont(),
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.md },
        });
    }

    const card_w = std.math.clamp(card_w_target * 0.8, 96, 160);
    const footer: media_card.Footer = .{ .title_lines = 1, .action_row = true };
    var rail = dvui.scrollArea(@src(), .{ .horizontal = .auto, .vertical = .none }, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = media_card.rowPitch(card_w, .poster, footer) },
    });
    defer rail.deinit();
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{});
    defer row.deinit();

    for (items[0..count], 0..) |*item, i| {
        var card = media_card.begin(@src(), .{ .id = i, .width = card_w, .aspect = .poster, .footer = footer });
        defer card.end();
        media_card.art(slots[i].prepare(item.coverSlice()), .{
            .loading = item.cover_len > 0 and slots[i].active,
            .placeholder = icons.tvg.lucide.@"book-open",
        });
        var badge_buf: [24]u8 = undefined;
        if (shelf.newBadge(&badge_buf, item.new_count)) |badge| media_card.badge(.top_right, badge, .accent);
        var title_buf: [256]u8 = undefined;
        const name = safeUtf8Buf(if (item.title_len > 0) item.titleSlice() else item.lastTitleSlice(), &title_buf);
        const open_cover = card.endCover();
        const open_title = media_card.title(name, footer.title_lines);
        if (open_cover or open_title) open(item);

        var actions = media_card.actionRow();
        defer actions.deinit();
        var caption_buf: [200]u8 = undefined;
        var last_buf: [160]u8 = undefined;
        const caption = shelf.caption(&caption_buf, safeUtf8Buf(item.lastTitleSlice(), &last_buf), item.last_finished, item.unread_count);
        media_card.rowText(caption, card_w - 32, if (item.new_count > 0 and item.last_finished) .accent else .secondary);
        media_card.spacer();
        if (media_card.iconAction(@src(), icons.tvg.lucide.x, "Remove from Reading · keeps what you read", i, false)) {
            library.hideFromShelf(item.routeSlice());
            dvui.refresh(null, @src(), null);
        }
    }
}

/// Open the chapter read last, with the series' name and cover staged so the
/// header and Continue rail have them at once.
fn open(item: *const library.ShelfItem) void {
    const t = item.titleSlice();
    const n = @min(t.len, state.app.comic.title.len);
    @memcpy(state.app.comic.title[0..n], t[0..n]);
    state.app.comic.title_len = n;
    core.stageReaderCover(item.coverSlice());
    core.loadComicIssue(item.lastRouteSlice(), null);
}
