//! Live TV player overlay: the channel banner, the LIVE / "Go live" pill and
//! the zap placeholder. Drawn above the video on the player page while a Live
//! TV channel is playing (services/live_tv_session.zig decides that).
//!
//!   ┌──────────────────────────────────────────────────────────┐
//!   │ [logo]  42  BBC News HD                    ● LIVE  1080p │
//!   │         NOW  21:00  World News Today   ━━━━━━━━────────  │
//!   │         NEXT 21:30  Newsnight                            │
//!   └──────────────────────────────────────────────────────────┘
//!
//! Tab toggles channel details. Tuning and moving the pointer keep the video
//! clear. Numeric entry gets a small readout until it commits.

const std = @import("std");
const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const io = @import("../core/io_global.zig");
const poster = @import("../core/poster.zig");
const components = @import("components.zig");
const session = @import("../services/live_tv_session.zig");
const spure = session.pure;
const epg = @import("../services/epg.zig");
const epg_pure = @import("../services/epg_pure.zig");
const ipure = @import("../services/iptv_pure.zig");
const safeUtf8Buf = @import("../core/text.zig").safeUtf8Buf;

const BANNER_W: f32 = 520;
const LOGO_W: f32 = 72;
const LOGO_H: f32 = 44;

/// One logo slot for the banner (the grid's slots are per-row and may be
/// recycled while the player is up). Same poster-daemon pattern as
/// iptv.renderLogo: a URL-hash change frees the old texture once no fetch is
/// in flight.
const LogoSlot = struct {
    pixels: ?[]u8 = null,
    tex: ?dvui.Texture = null,
    w: u32 = 0,
    h: u32 = 0,
    fetching: bool = false,
    failed: bool = false,
    url_hash: u64 = 0,
};
var logo_slot: LogoSlot = .{};

fn logoTexture(ch: *const ipure.IptvChannel) ?dvui.Texture {
    const logo = ch.logo[0..@min(ch.logo_len, ch.logo.len)];
    if (logo.len == 0) return null;
    const h = std.hash.Fnv1a_64.hash(logo);
    const slot = &logo_slot;
    if (slot.url_hash != h) {
        if (slot.fetching) return null; // let the in-flight fetch land first
        poster.deinitPoster(&slot.pixels, &slot.tex);
        slot.* = .{ .url_hash = h };
    }
    _ = poster.uploadIfReady(&slot.pixels, slot.w, slot.h, &slot.tex);
    if (slot.tex == null and slot.pixels == null and !slot.fetching and !slot.failed) {
        poster.fetchAsync(logo, &slot.pixels, &slot.w, &slot.h, &slot.fetching);
        // fetchAsync failing to start (or finishing with nothing) must not
        // retry every frame.
        if (!slot.fetching) slot.failed = true;
    } else if (!slot.fetching and slot.tex == null and slot.pixels == null) {
        slot.failed = true;
    }
    return slot.tex;
}

/// Player-page overlay entry point (shell.zig, next to the stats overlay).
pub fn render() void {
    if (state.app.frame_focus) return;
    if (!session.active()) return;
    const ch = session.playingChannel() orelse return;
    const now_ms = io.milliTimestamp();
    session.tick(now_ms);
    session.sampleLag(now_ms);

    const p = state.app.players.items[state.app.active_player_idx];
    const controls = state.app.show_cell_overlay;
    const banner_alpha = session.bannerAlpha(now_ms);

    var anchor = dvui.overlay(@src(), .{ .expand = .both });
    defer anchor.deinit();

    // Zap placeholder: until the new stream's first frame, show the still the
    // grid captured for this channel instead of the previous channel's last
    // frame or a black pane.
    if (p.is_loading) {
        if (@import("live_tv_previews.zig").cachedStill(ch)) |still| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = still } }, .{ .expand = .ratio, .gravity_x = 0.5, .gravity_y = 0.5 });
        }
    }

    // Keep frames coming while something is animating or counting down: the
    // banner fade, pending digits, and the lag readout (twice a second).
    const tick_id = anchor.data().id;
    if (banner_alpha > 0 or session.digitEntry().pending() or session.lag.isBehind()) {
        if (dvui.timerDoneOrNone(tick_id)) dvui.timer(tick_id, if (banner_alpha > 0 and banner_alpha < 1) 33_000 else 250_000);
    }

    if (session.lag.isBehind() and (controls or banner_alpha > 0 or p.cached_paused)) renderGoLive();
    if (banner_alpha <= 0) {
        const digits = session.digitEntry();
        if (digits.pending()) {
            var buf: [spure.MAX_DIGITS]u8 = undefined;
            _ = dvui.label(@src(), "{s}", .{digits.display(&buf)}, .{
                .margin = .{ .x = theme.spacing.lg, .y = 64, .w = 0, .h = 0 },
                .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
                .background = true,
                .color_fill = .{ .color = theme.colors.bg_glass },
                .color_text = .{ .color = theme.colors.accent },
                .corners = dvui.CornerRect.all(theme.radius.sm),
                .font = dvui.themeGet().font_heading,
            });
        }
        return;
    }

    const prev_alpha = dvui.alpha(banner_alpha);
    defer dvui.alphaSet(prev_alpha);
    renderBanner(ch, controls);
}

/// "● -0:42  Go live" — top right, clickable. Shown while behind the edge.
fn renderGoLive() void {
    var buf: [24]u8 = undefined;
    var label_buf: [48]u8 = undefined;
    const behind = spure.formatBehind(session.lag.behind, &buf);
    const text = std.fmt.bufPrint(&label_buf, "{s}  Go live", .{behind}) catch "Go live";
    var box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 1.0,
        .gravity_y = 0.0,
        .margin = .{ .x = 0, .y = 64, .w = theme.spacing.lg, .h = 0 },
    });
    defer box.deinit();
    if (components.actionButton(@src(), text, .secondary, 0x11f7)) session.goLive();
}

fn renderBanner(ch: *const ipure.IptvChannel, controls: bool) void {
    var outer = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_x = 0.0,
        .gravity_y = 1.0,
        // Sit above the transport bar when it is up.
        .margin = .{ .x = theme.spacing.lg, .y = 0, .w = 0, .h = if (controls) 112 else theme.spacing.lg },
        .min_size_content = .{ .w = BANNER_W, .h = 0 },
        .max_size_content = .{ .w = BANNER_W, .h = std.math.floatMax(f32) },
        .background = true,
        .color_fill = .{ .color = theme.colors.bg_glass },
        .corners = dvui.CornerRect.all(theme.radius.lg),
        .padding = .{ .x = theme.spacing.md, .y = theme.spacing.sm, .w = theme.spacing.md, .h = theme.spacing.sm },
        .box_shadow = .{ .color = theme.colors.shadow, .offset = .{ .x = 0, .y = 4 }, .fade = 20 },
    });
    defer outer.deinit();

    // Logo (or a tv glyph).
    {
        var logo_box = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = LOGO_W, .h = LOGO_H },
            .max_size_content = .{ .w = LOGO_W, .h = LOGO_H },
            .gravity_y = 0.0,
            .margin = .{ .x = 0, .y = 2, .w = theme.spacing.md, .h = 0 },
            .background = true,
            .color_fill = .{ .color = theme.colors.scrim },
            .corners = dvui.CornerRect.all(theme.radius.sm),
        });
        defer logo_box.deinit();
        if (logoTexture(ch)) |tex| {
            _ = dvui.image(@src(), .{ .source = .{ .texture = tex }, .shrink = .ratio }, .{
                .expand = .ratio,
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .padding = dvui.Rect.all(3),
            });
        } else {
            dvui.icon(@src(), "tv", icons.tvg.lucide.tv, .{}, .{
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .min_size_content = .{ .w = 22, .h = 22 },
                .color_text = .{ .color = theme.colors.text_tertiary },
            });
        }
    }

    var col = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer col.deinit();

    // Row 1: number · name · LIVE · quality
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();

        var num_buf: [16]u8 = undefined;
        const digits = session.digitEntry();
        const num: []const u8 = if (digits.pending())
            digits.display(&num_buf)
        else if (session.channelNumber() > 0)
            (std.fmt.bufPrint(&num_buf, "{d:0>3}", .{session.channelNumber()}) catch "")
        else
            "";
        if (num.len > 0) {
            _ = dvui.label(@src(), "{s}", .{num}, .{
                .font = dvui.themeGet().font_heading.withSize(theme.font_size.headline),
                .color_text = .{ .color = if (digits.pending()) theme.colors.accent else theme.colors.text_secondary },
                .gravity_y = 0.5,
                .margin = .{ .x = 0, .y = 0, .w = theme.spacing.sm, .h = 0 },
            });
        }
        var name_buf: [160]u8 = undefined;
        _ = dvui.label(@src(), "{s}", .{safeUtf8Buf(ch.name[0..@min(ch.name_len, ch.name.len)], &name_buf)}, .{
            .font = dvui.themeGet().font_heading.withSize(theme.font_size.headline),
            .color_text = .{ .color = theme.colors.text_primary },
            .gravity_y = 0.5,
        });
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });
        liveBadge();
        if (ch.quality_len > 0) {
            _ = dvui.label(@src(), "{s}", .{ch.quality[0..@min(ch.quality_len, ch.quality.len)]}, .{
                .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
                .color_text = .{ .color = theme.colors.text_secondary },
                .gravity_y = 0.5,
                .margin = .{ .x = theme.spacing.sm, .y = 0, .w = 0, .h = 0 },
            });
        }
    }

    // Rows 2-3: guide now / next.
    const now = io.timestamp();
    if (epg.nowNextFor(ch, now)) |info| {
        if (info.now) |slot| programmeRow("NOW", &slot, now, true, 1);
        if (info.next) |slot| programmeRow("NEXT", &slot, now, false, 2);
    } else {
        var meta_buf: [128]u8 = undefined;
        const cat = ch.category[0..@min(ch.category_len, ch.category.len)];
        const country = ch.country[0..@min(ch.country_len, ch.country.len)];
        const meta = if (cat.len > 0 and country.len > 0)
            std.fmt.bufPrint(&meta_buf, "{s} · {s}", .{ cat, country }) catch cat
        else if (cat.len > 0) cat else country;
        if (meta.len > 0) {
            var mb: [128]u8 = undefined;
            _ = dvui.label(@src(), "{s}", .{safeUtf8Buf(meta, &mb)}, .{
                .font = dvui.themeGet().font_body,
                .color_text = .{ .color = theme.colors.text_secondary },
            });
        }
    }

    // Footer hint: skipped channels, or the zap keys.
    var hint_buf: [96]u8 = undefined;
    const skipped = session.skippedOnLastZap();
    const hint = if (skipped > 0)
        std.fmt.bufPrint(&hint_buf, "Skipped {d} offline channel{s}", .{ skipped, if (skipped == 1) "" else "s" }) catch ""
    else if (session.listLen() > 1)
        std.fmt.bufPrint(&hint_buf, "PgUp/PgDn change channel · {d} in this list", .{session.listLen()}) catch ""
    else
        "";
    if (hint.len > 0) {
        _ = dvui.label(@src(), "{s}", .{hint}, .{
            .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
            .color_text = .{ .color = theme.colors.text_tertiary },
            .margin = .{ .x = 0, .y = 2, .w = 0, .h = 0 },
        });
    }
}

/// Red "● LIVE" when at the edge; muted "-0:42" when behind.
fn liveBadge() void {
    const behind = session.lag.isBehind();
    var pill = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = if (behind) theme.colors.scrim else theme.colors.danger_bg },
        .corners = dvui.CornerRect.all(theme.radius.sm),
        .padding = .{ .x = 6, .y = 1, .w = 6, .h = 1 },
    });
    defer pill.deinit();
    if (!behind) {
        // The dot is drawn, not a "●" glyph — the UI font has no U+25CF.
        var dot = dvui.box(@src(), .{}, .{
            .gravity_y = 0.5,
            .min_size_content = .{ .w = 6, .h = 6 },
            .max_size_content = .{ .w = 6, .h = 6 },
            .background = true,
            .color_fill = .{ .color = theme.colors.danger },
            .corners = dvui.CornerRect.all(3),
            .margin = .{ .x = 0, .y = 0, .w = 5, .h = 0 },
        });
        dot.deinit();
    }
    var buf: [24]u8 = undefined;
    const text: []const u8 = if (behind) spure.formatBehind(session.lag.behind, &buf) else "LIVE";
    _ = dvui.label(@src(), "{s}", .{text}, .{
        .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
        .color_text = .{ .color = if (behind) theme.colors.text_secondary else theme.colors.danger },
    });
}

fn programmeRow(tag: []const u8, slot: *const epg.Slot, now: i64, with_progress: bool, id: usize) void {
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .expand = .horizontal, .margin = .{ .x = 0, .y = 2, .w = 0, .h = 0 } });
    defer row.deinit();
    _ = dvui.label(@src(), "{s}", .{tag}, .{
        .font = dvui.themeGet().font_body.withSize(theme.font_size.small),
        .color_text = .{ .color = if (with_progress) theme.colors.accent else theme.colors.text_tertiary },
        .min_size_content = .{ .w = 34, .h = 0 },
        .gravity_y = 0.5,
    });
    var clock_buf: [8]u8 = undefined;
    _ = dvui.label(@src(), "{s}", .{epg.clock(slot.start, &clock_buf)}, .{
        .font = dvui.themeGet().font_body,
        .color_text = .{ .color = theme.colors.text_secondary },
        .min_size_content = .{ .w = 40, .h = 0 },
        .gravity_y = 0.5,
    });
    var title_buf: [128]u8 = undefined;
    _ = dvui.label(@src(), "{s}", .{safeUtf8Buf(epg_pure.utf8Prefix(slot.titleSlice(), 60), &title_buf)}, .{
        .font = dvui.themeGet().font_body,
        .color_text = .{ .color = if (with_progress) theme.colors.text_primary else theme.colors.text_secondary },
        .gravity_y = 0.5,
    });
    if (!with_progress) return;
    _ = dvui.spacer(@src(), .{ .expand = .horizontal });
    // Slim accent progress through the programme.
    var track = dvui.box(@src(), .{}, .{
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 120, .h = 3 },
        .max_size_content = .{ .w = 120, .h = 3 },
        .background = true,
        .color_fill = .{ .color = theme.colors.border_subtle },
        .corners = dvui.CornerRect.all(2),
    });
    defer track.deinit();
    const frac = std.math.clamp(epg_pure.progress(slot.start, slot.stop, now), 0, 1);
    if (frac > 0) {
        var fill = dvui.box(@src(), .{}, .{
            .min_size_content = .{ .w = 120 * frac, .h = 3 },
            .max_size_content = .{ .w = 120 * frac, .h = 3 },
            .background = true,
            .color_fill = .{ .color = theme.colors.accent },
            .corners = dvui.CornerRect.all(2),
        });
        fill.deinit();
    }
}
