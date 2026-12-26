//! Home "This week" — a compact release calendar.
//!
//! Day chips (Yesterday … +5 days, each with its release count and an accent
//! dot when a show you watch airs) over a dense multi-column list of rows:
//! thumbnail, local air time, title, SxxEyy · network. Filters: All / My shows
//! / TV / Movies (Movies only when a TMDB key supplied them). Your shows sort
//! first; one show's several same-day episodes collapse to one row ("+2").
//! Data: services/release_calendar.zig (TVmaze public schedule + TMDB).

const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const theme = @import("theme.zig");
const components = @import("components.zig");
const cal = @import("../services/release_calendar.zig");
const pure = cal.pure;
const wrap = @import("color_compat.zig").wrap;

const Filter = enum(u8) { all, mine, tv, movies };
const FILTER_LABELS = [_][]const u8{ "All", "My shows", "TV", "Movies" };

/// Rows shown per column before "Show more".
const ROWS_COLLAPSED: usize = 3;
const ROW_H: f32 = 52;
const THUMB_W: f32 = 32;
const THUMB_H: f32 = 46;
const ID_BASE: usize = 58000;

var reader: cal.Reader = .{};
/// Selected day as an index into the window; null = follow "today".
var selected_day: ?usize = null;
var filter: Filter = .all;
var expanded = false;
pub var phone_open = false;
pub var phone_bounds: dvui.Rect.Physical = .{};

fn phoneDisclosure() void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .min_size_content = .{ .h = 44 },
        .margin = .{ .x = 4, .w = 4, .y = 8 },
        .padding = .{ .x = 12, .w = 12 },
        .background = true,
        .color_fill = wrap(if (phone_open) theme.colors.bg_selected else theme.colors.bg_surface),
        .corners = theme.dims.rad_lg,
        .label = .{ .text = "This week" },
    });
    defer row.deinit();
    phone_bounds = row.data().borderRectScale().r;
    if (dvui.clicked(row.data(), .{})) {
        phone_open = !phone_open;
        dvui.refresh(null, @src(), null);
    }
    dvui.icon(@src(), "Calendar", icons.tvg.lucide.@"calendar-days", .{}, .{
        .color_text = wrap(theme.colors.accent),
        .min_size_content = .{ .w = 18, .h = 18 },
        .gravity_y = 0.5,
    });
    _ = dvui.label(@src(), "This week", .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .margin = .{ .x = 8 },
        .color_text = wrap(theme.colors.text_primary),
        .font = fontSized(14, true),
    });
    dvui.icon(@src(), "Toggle calendar", if (phone_open) icons.tvg.lucide.@"chevron-up" else icons.tvg.lucide.@"chevron-down", .{}, .{
        .color_text = wrap(theme.colors.text_secondary),
        .min_size_content = .{ .w = 16, .h = 16 },
        .gravity_y = 0.5,
    });
}

fn keep(it: *const cal.Item, f: Filter) bool {
    return switch (f) {
        .all => true,
        .mine => it.tracked,
        .tv => it.kind == .episode,
        .movies => it.kind == .movie,
    };
}

fn fontSized(size: f32, bold: bool) dvui.Font {
    const f = dvui.themeGet().font_body.withSize(size);
    return if (bold) f.withWeight(.bold) else f;
}

/// Wait for real schedule data before allocating a second pane.
pub fn canShareRow() bool {
    return cal.snapshot(&reader).loaded;
}

/// Draws the section. Returns true when something was rendered.
pub fn render() bool {
    return renderPane(null);
}

/// Borrow rows only for this frame. In a split layout, extra releases go
/// below both panes so expanding keeps the day chips and button in place.
pub const Overflow = struct {
    rows: [pure.PER_DAY]*const cal.Item = undefined,
    len: usize = 0,
    snap: cal.Snapshot = undefined,

    pub fn draw(self: *const Overflow) void {
        if (self.len == 0) return;
        var body = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer body.deinit();
        gridCells(self.rows[0..self.len], self.snap, columns(body.data().contentRect().w));
    }
};

pub fn renderPane(overflow: ?*Overflow) bool {
    const phone = @import("media_card.zig").phone();
    if (phone) {
        phoneDisclosure();
        if (!phone_open) return true;
    }
    cal.tick();
    const snap = cal.snapshot(&reader);
    if (!snap.loaded) {
        if (phone and !snap.failed) {
            statusLine("Loading releases…", false);
            return true;
        }
        // Nothing yet: say why only on failure; a first load is quiet (the
        // rest of Home is already filling the screen).
        if (snap.failed and !snap.loading) {
            var row = header(snap, null);
            row.deinit();
            statusLine("Couldn't load this week's releases.", true);
            return true;
        }
        return false;
    }
    const list = reader.items[0..snap.count];
    const today_idx: usize = @intCast(-pure.FIRST_OFFSET);
    const day_idx = selected_day orelse today_idx;
    const day = snap.first_day + @as(i64, @intCast(day_idx));
    if (filter == .movies and !snap.movies) filter = .all;

    {
        var hdr = header(snap, list);
        hdr.deinit();
    }
    dayChips(snap, list, day_idx);

    // Rows for the selected day + filter (already ranked by the service).
    var picked: [pure.PER_DAY]*const cal.Item = undefined;
    var n: usize = 0;
    for (list) |*it| {
        if (it.local_day != day or !keep(it, filter)) continue;
        if (n == picked.len) break;
        picked[n] = it;
        n += 1;
    }
    if (n == 0) {
        statusLine(switch (filter) {
            .mine => "None of your shows air this day.",
            .movies => "No movie releases this day.",
            else => "Nothing notable airs this day.",
        }, false);
        return true;
    }
    rowsGrid(picked[0..n], snap, overflow);
    if (snap.failed) statusLine("Showing the last loaded calendar — refresh failed.", false);
    return true;
}

fn header(snap: cal.Snapshot, list: ?[]const cal.Item) *dvui.BoxWidget {
    const phone = @import("media_card.zig").phone();
    const hdr = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = phone }, .{
        .id_extra = ID_BASE,
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.xs, .y = theme.spacing.md, .w = theme.spacing.xs, .h = theme.spacing.xs },
    });
    if (!phone) dvui.icon(@src(), "This week", icons.tvg.lucide.@"calendar-days", .{}, .{
        .color_text = wrap(theme.colors.text_tertiary),
        .min_size_content = theme.iconSize(.sm),
        .gravity_y = 0.5,
        .margin = .{ .w = theme.spacing.sm },
    });
    if (!phone) _ = dvui.label(@src(), "This week", .{}, .{
        .color_text = wrap(theme.colors.text_primary),
        .font = dvui.themeGet().font_heading.withSize(theme.font_size.title).withWeight(.bold),
        .gravity_y = 0.5,
    });
    if (snap.loading and !phone) {
        _ = dvui.label(@src(), "updating…", .{}, .{
            .color_text = wrap(theme.colors.text_tertiary),
            .font = fontSized(theme.font_size.small, false),
            .gravity_y = 0.5,
            .margin = .{ .x = theme.spacing.sm },
        });
    }
    if (!phone) {
        var sp = dvui.box(@src(), .{}, .{ .expand = .horizontal });
        sp.deinit();
    }
    if (list == null) {
        if (!snap.loading and components.actionButton(@src(), "Retry", .secondary, ID_BASE + 1)) cal.retry();
        return hdr;
    }
    // Filter chips, right-aligned in the header row (no extra row of chrome).
    const has_mine = for (list.?) |*it| {
        if (it.tracked) break true;
    } else false;
    // A refresh can remove the final tracked release and its filter chip.
    // Reset before counting days so a hidden filter cannot empty the week.
    if (!has_mine and filter == .mine) {
        filter = .all;
        expanded = false;
    }
    for (FILTER_LABELS, 0..) |label, i| {
        const f: Filter = @fromBackingInt(@intCast(i));
        if (f == .movies and !snap.movies) continue;
        if (f == .mine and !has_mine) continue;
        const selected = filter == f;
        const tapped = if (phone)
            dvui.button(@src(), if (f == .mine) "Mine" else label, .{}, .{
                .id_extra = ID_BASE + 10 + i,
                .expand = .horizontal,
                .min_size_content = .{ .h = 44 },
                .border = dvui.Rect.all(0),
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
                .corners = theme.dims.rad_md,
                .color_fill = wrap(if (selected) theme.colors.bg_elevated else theme.transparent),
                .color_fill_hover = wrap(if (selected) theme.colors.bg_elevated else theme.transparent),
                .color_fill_press = wrap(theme.colors.bg_pressed),
                .color_text = wrap(if (selected) theme.colors.text_primary else theme.colors.text_secondary),
                .font = fontSized(13, selected),
            })
        else
            pill(label, selected, ID_BASE + 10 + i);
        if (tapped) {
            filter = f;
            expanded = false;
        }
    }
    return hdr;
}

fn pill(label: []const u8, active: bool, id: usize) bool {
    var hovered = false;
    var b = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id,
        .background = true,
        .corners = dvui.CornerRect.all(theme.radius.pill),
        .padding = .{ .x = theme.spacing.md, .y = 3, .w = theme.spacing.md, .h = 3 },
        .margin = .{ .x = theme.spacing.xs },
        .gravity_y = 0.5,
    });
    defer b.deinit();
    const clicked = dvui.clicked(b.data(), .{ .hovered = &hovered });
    b.data().options.color_fill = wrap(if (active) theme.colors.bg_selected else if (hovered) theme.colors.bg_hover else theme.colors.bg_elevated);
    b.drawBackground();
    _ = dvui.label(@src(), "{s}", .{label}, .{
        .id_extra = id,
        .color_text = wrap(if (active) theme.colors.text_primary else theme.colors.text_secondary),
        .font = fontSized(theme.font_size.small, active),
        .gravity_y = 0.5,
    });
    return clicked;
}

fn dayChips(snap: cal.Snapshot, list: []const cal.Item, selected: usize) void {
    var counts: [pure.DAYS]u16 = @splat(0);
    var mine: [pure.DAYS]u16 = @splat(0);
    for (list) |*it| {
        if (!keep(it, filter)) continue;
        const d = it.local_day - snap.first_day;
        if (d < 0 or d >= pure.DAYS) continue;
        counts[@intCast(d)] +|= 1;
        if (it.tracked) mine[@intCast(d)] +|= 1;
    }

    var row = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{
        .expand = .horizontal,
        .padding = .{ .x = theme.spacing.xs, .w = theme.spacing.xs, .h = theme.spacing.sm },
    });
    defer row.deinit();
    // Narrow windows: "Sat" / "5" instead of "Yesterday" / "Dec 5 · 1".
    const tight = row.data().contentRect().w < 700;
    const ios_phone = @import("media_card.zig").phone();
    const phone = row.data().contentRect().w < 460 or ios_phone;
    for (0..pure.DAYS) |i| {
        const day = snap.first_day + @as(i64, @intCast(i));
        const active = i == selected;
        const past = day < snap.today;
        var hovered = false;
        var chip = dvui.box(@src(), .{ .dir = .vertical }, .{
            .id_extra = ID_BASE + 100 + i,
            .expand = .horizontal,
            .background = true,
            .corners = dvui.CornerRect.all(theme.radius.md),
            .padding = if (phone) .{ .y = 5, .h = 5 } else .{ .x = theme.spacing.xs, .y = 3, .w = theme.spacing.xs, .h = 3 },
            .margin = .{ .x = 2, .w = 2 },
        });
        defer chip.deinit();
        if (dvui.clicked(chip.data(), .{ .hovered = &hovered })) {
            selected_day = if (i == @as(usize, @intCast(-pure.FIRST_OFFSET))) null else i;
            expanded = false;
        }
        chip.data().options.color_fill = wrap(if (ios_phone)
            (if (active) theme.colors.accent else theme.transparent)
        else if (active) theme.colors.bg_selected else if (hovered) theme.colors.bg_hover else theme.colors.bg_elevated);
        if (active and !ios_phone) chip.data().options.border = dvui.Rect.all(1);
        if (active and !ios_phone) chip.data().options.color_border = wrap(theme.colors.accent_dim);
        chip.drawBackground();

        var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
        const top_label = if (phone) pure.weekdayLabel(day) else if (tight) (if (day == snap.today) "Today" else pure.weekdayLabel(day)) else pure.relativeLabel(day, snap.today);
        _ = dvui.label(@src(), "{s}", .{top_label}, .{
            .color_text = wrap(if (active and ios_phone) theme.colors.text_on_accent else if (active) theme.colors.accent else if (past) theme.colors.text_tertiary else theme.colors.text_secondary),
            .font = fontSized(if (phone) 12 else theme.font_size.body, true),
            .padding = dvui.Rect.all(0),
            .gravity_y = 0.5,
        });
        if (mine[i] > 0 and !phone) {
            // Accent dot: one of your shows airs this day.
            var dot = dvui.box(@src(), .{}, .{
                .min_size_content = .{ .w = 6, .h = 6 },
                .max_size_content = .{ .w = 6, .h = 6 },
                .background = true,
                .color_fill = wrap(theme.colors.accent),
                .corners = dvui.CornerRect.all(3),
                .gravity_y = 0.5,
                .margin = .{ .x = 5 },
            });
            dot.deinit();
        }
        top.deinit();

        var md_buf: [16]u8 = undefined;
        var sub_buf: [40]u8 = undefined;
        const md = if (tight)
            (std.fmt.bufPrint(&md_buf, "{d}", .{pure.civilFromDays(day).d}) catch "")
        else
            pure.monthDay(day, &md_buf);
        const sub = if (counts[i] > 0 and !tight)
            std.fmt.bufPrint(&sub_buf, "{s} · {d}", .{ md, counts[i] }) catch md
        else
            md;
        _ = dvui.label(@src(), "{s}", .{sub}, .{
            .padding = dvui.Rect.all(0),
            .color_text = wrap(if (active and ios_phone) theme.colors.text_on_accent else if (phone and (mine[i] > 0 or day == snap.today)) theme.colors.accent else theme.colors.text_tertiary),
            .font = fontSized(theme.font_size.small, false),
            .gravity_x = 0.5,
        });
    }
}

fn columns(width: f32) usize {
    return std.math.clamp(@as(usize, @intFromFloat(@max(0, width) / 300.0)), 1, 4);
}

fn rowsGrid(rows: []const *const cal.Item, snap: cal.Snapshot, overflow: ?*Overflow) void {
    var outer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer outer.deinit();
    const cols = columns(outer.data().contentRect().w);
    const limit = if (expanded and overflow == null) rows.len else @min(rows.len, cols * ROWS_COLLAPSED);
    gridCells(rows[0..limit], snap, cols);
    if (rows.len > cols * ROWS_COLLAPSED) {
        var more_buf: [32]u8 = undefined;
        const label = if (expanded) "Show less" else std.fmt.bufPrint(&more_buf, "Show all {d}", .{rows.len}) catch "Show all";
        var b = dvui.box(@src(), .{}, .{ .gravity_x = 0.5, .margin = .{ .y = theme.spacing.xs } });
        defer b.deinit();
        if (components.actionButton(@src(), label, .secondary, ID_BASE + 2)) expanded = !expanded;
    }
    if (expanded and rows.len > limit) {
        if (overflow) |extra| {
            extra.snap = snap;
            extra.len = rows.len - limit;
            @memcpy(extra.rows[0..extra.len], rows[limit..]);
        }
    }
}

fn gridCells(rows: []const *const cal.Item, snap: cal.Snapshot, cols: usize) void {
    const limit = rows.len;
    const lines = (limit + cols - 1) / cols;

    // Column-major fill so the ranking reads top-to-bottom, left-to-right.
    for (0..lines) |r| {
        var line = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .id_extra = r, .expand = .horizontal });
        defer line.deinit();
        for (0..cols) |c| {
            const idx = c * lines + r;
            if (idx < limit) {
                rowCell(rows[idx], snap, ID_BASE + 200 + idx);
            } else {
                var gap = dvui.box(@src(), .{}, .{ .id_extra = 9000 + c, .expand = .horizontal, .min_size_content = .{ .h = ROW_H } });
                gap.deinit();
            }
        }
    }
}

fn rowCell(it: *const cal.Item, snap: cal.Snapshot, id: usize) void {
    var hovered = false;
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = id,
        .expand = .horizontal,
        .min_size_content = .{ .h = ROW_H },
        .background = true,
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .padding = .{ .x = 4, .y = 3, .w = theme.spacing.sm, .h = 3 },
        .margin = .{ .x = 2, .y = 1, .w = 2, .h = 1 },
    });
    defer cell.deinit();
    if (dvui.clicked(cell.data(), .{ .hovered = &hovered })) open(it);
    cell.data().options.color_fill = wrap(if (hovered) theme.colors.bg_hover else theme.colors.bg_surface);
    cell.drawBackground();

    // Thumbnail (poster art), tv/film glyph until it lands.
    {
        var th = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = THUMB_W, .h = THUMB_H },
            .max_size_content = .{ .w = THUMB_W, .h = THUMB_H },
            .background = true,
            .color_fill = wrap(theme.colors.bg_elevated),
            .corners = dvui.CornerRect.all(theme.radius.sm),
            .gravity_y = 0.5,
            .margin = .{ .w = theme.spacing.sm },
        });
        defer th.deinit();
        if (thumbFor(it.imageSlice())) |tex| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = tex }, .shrink = .ratio }, .{
                .expand = .both,
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .corners = dvui.CornerRect.all(theme.radius.sm),
            });
        } else {
            dvui.icon(@src(), "art", if (it.kind == .movie) icons.tvg.lucide.film else icons.tvg.lucide.tv, .{}, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .min_size_content = .{ .w = 14, .h = 14 },
                .color_text = wrap(theme.colors.text_tertiary),
            });
        }
    }

    const phone = @import("media_card.zig").phone();
    var text = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .gravity_y = 0.5 });
    {
        var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer top.deinit();
        if (it.tracked) {
            dvui.icon(@src(), "yours", icons.tvg.lucide.bookmark, .{}, .{
                .min_size_content = .{ .w = 11, .h = 11 },
                .color_text = wrap(theme.colors.accent),
                .gravity_y = 0.5,
                .margin = .{ .w = 4 },
            });
        }
        var t_buf: [128]u8 = undefined;
        _ = dvui.label(@src(), "{s}", .{@import("../core/text.zig").safeUtf8Buf(it.titleSlice(), &t_buf)}, .{
            .color_text = wrap(theme.colors.text_primary),
            .font = fontSized(theme.font_size.body, true),
            .gravity_y = 0.5,
        });
    }
    // Meta: "21:00 · S02E05 · HBO" (movies: "Movie · in theaters").
    var meta_buf: [160]u8 = undefined;
    var clock_buf: [8]u8 = undefined;
    var code_buf: [24]u8 = undefined;
    var w: std.Io.Writer = .fixed(&meta_buf);
    if (it.kind == .movie) {
        w.writeAll("Movie release") catch {};
    } else {
        if (it.timed and !phone) w.writeAll(pure.clock(it.air_epoch, snap.tz_offset, &clock_buf)) catch {};
        const code = pure.episodeCode(it, &code_buf);
        if (code.len > 0) {
            if (w.buffered().len > 0) w.writeAll(" · ") catch {};
            w.writeAll(code) catch {};
        }
        if (it.network_len > 0) {
            if (w.buffered().len > 0) w.writeAll(" · ") catch {};
            w.writeAll(it.networkSlice()) catch {};
        }
    }
    var m_buf: [160]u8 = undefined;
    if (w.buffered().len > 0) _ = dvui.label(@src(), "{s}", .{@import("../core/text.zig").safeUtf8Buf(w.buffered(), &m_buf)}, .{
        .color_text = wrap(theme.colors.text_tertiary),
        .font = fontSized(theme.font_size.small, false),
    });
    text.deinit();
    if (phone and it.timed and it.kind == .episode) {
        dvui.labelNoFmt(@src(), pure.clock(it.air_epoch, snap.tz_offset, &clock_buf), .{}, .{
            .gravity_y = 0.5,
            .color_text = wrap(theme.colors.text_secondary),
            .font = fontSized(13, false),
        });
    }
}

/// Episodes open the show's Seasons → Episodes page (by IMDb id, which the
/// keyless catalog and the TMDB path both resolve); anything without one, and
/// movies, go to Search.
fn open(it: *const cal.Item) void {
    const cm = @import("../services/cinemeta_pure.zig");
    const tmdb = @import("../services/tmdb.zig");
    if (it.kind == .episode and cm.validImdbId(it.imdbSlice())) {
        tmdb.openTvDetailByIdentity(cm.stableId(it.imdbSlice()), it.imdbSlice(), it.titleSlice(), "");
        return;
    }
    var item = @import("../core/state.zig").TmdbItem{ .id = if (it.kind == .movie) it.source_id else 0 };
    const tl = @min(it.title_len, item.title.len);
    @memcpy(item.title[0..tl], it.title[0..tl]);
    item.title_len = tl;
    const mt: []const u8 = if (it.kind == .movie) "movie" else "tv";
    @memcpy(item.media_type[0..mt.len], mt);
    item.media_type_len = mt.len;
    tmdb.sendToSearch(&item);
}

fn statusLine(text: []const u8, err: bool) void {
    _ = dvui.label(@src(), "{s}", .{text}, .{
        .color_text = wrap(if (err) theme.colors.text_secondary else theme.colors.text_tertiary),
        .font = fontSized(theme.font_size.small, false),
        .padding = .{ .x = theme.spacing.xs, .y = 2, .h = theme.spacing.xs },
    });
}

// ══════════════════════════════════════════════════════════
// Thumbnails — UI-owned LRU slots keyed by image URL
// ══════════════════════════════════════════════════════════

pub const Thumb = struct {
    key: u64 = 0,
    pixels: ?[]u8 = null,
    tex: ?@import("dvui").Texture = null,
    w: u32 = 0,
    h: u32 = 0,
    fetching: bool = false,
    attempted: bool = false,
    used: u64 = 0,
};
var thumbs: [64]Thumb = @splat(.{});
var thumb_clock: u64 = 0;

/// Texture for an item's image, fetching it on first sight. Slots are reused
/// least-recently-used (never one whose fetch is still writing into it), so a
/// long session cannot run out of slots or show another show's art.
pub fn thumbFor(url: []const u8) ?@import("dvui").Texture {
    if (url.len == 0) return null;
    const poster = @import("../core/poster.zig");
    const key = std.hash.Wyhash.hash(0, url) | 1;
    thumb_clock += 1;
    var victim: ?usize = null;
    for (&thumbs, 0..) |*t, i| {
        if (t.key == key) {
            t.used = thumb_clock;
            _ = poster.uploadIfReady(&t.pixels, t.w, t.h, &t.tex);
            if (t.tex == null and t.pixels == null and !t.fetching and !t.attempted) {
                poster.fetchAsync(url, &t.pixels, &t.w, &t.h, &t.fetching);
                t.attempted = t.fetching;
            }
            return t.tex;
        }
        if (t.fetching) continue;
        if (victim == null or t.used < thumbs[victim.?].used) victim = i;
    }
    const slot = &thumbs[victim orelse return null];
    poster.deinitPoster(&slot.pixels, &slot.tex);
    slot.* = .{ .key = key, .used = thumb_clock };
    poster.fetchAsync(url, &slot.pixels, &slot.w, &slot.h, &slot.fetching);
    slot.attempted = slot.fetching;
    return null;
}

/// App shutdown: release thumbnail textures.
pub fn deinit() void {
    const poster = @import("../core/poster.zig");
    for (&thumbs) |*t| {
        if (!t.fetching) poster.deinitPoster(&t.pixels, &t.tex);
    }
}
