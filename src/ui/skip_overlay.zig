//! "Skip intro" / "Skip credits" / "Next episode" button over the video.
//!
//! Shown while the play head sits inside a skip segment from ANY source
//! (Anime-Skip, chapter titles, local fingerprints — services/skip_segments).
//! Stays visible while the transport controls auto-hide, like a streaming
//! service's skip button. The decision itself is
//! skip_policy_pure.decide; the click is executed on the owner thread by
//! skip_segments.tick().

const dvui = @import("dvui");
const icons = @import("icons");
const state = @import("../core/state.zig");
const footer = @import("footer.zig");
const theme = @import("theme.zig");
const wrap = @import("color_compat.zig").wrap;
const layout = @import("skip_overlay_pure.zig");
const mobile = @import("../core/platform_pure.zig").mobile;
const skip_segments = @import("../services/skip_segments.zig");
const policy = @import("../services/skip_policy_pure.zig");

pub fn render() void {
    if (state.app.frame_focus or state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    // The More menu offers the same action. Keep all popovers unobstructed.
    if (p.provider != .mpv or p.is_loading or footer.pickerOpen()) return;
    const cur = skip_segments.current() orelse return;
    const d = cur.decision;

    const video = dvui.parentGet().data().contentRectScale();
    const size = video.r.scale(1 / video.s, dvui.Rect);
    const right = if (mobile) footer.mobile_side_inset.right else 0;
    const bottom = layout.bottomInset(size.h, mobile, footer.chromeOpacityNow() > 0) orelse return;
    // Its own subwindow: the video surface runs first and claims any press over
    // the picture, so an overlay button here paused the video instead.
    var slot: dvui.FloatingWidget = undefined;
    slot.init(@src(), .{
        .from = .{ .x = video.r.x + video.r.w - (right + 16) * video.s, .y = video.r.y + video.r.h - bottom * video.s },
        .from_gravity_x = 0,
        .from_gravity_y = 0,
    }, .{});
    defer slot.deinit();
    const icon = if (d.action == .next_episode)
        icons.tvg.lucide.@"skip-forward"
    else
        icons.tvg.lucide.@"fast-forward";
    const label = policy.buttonLabel(d);
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .label = .{ .text = label },
        .background = true,
        .color_fill = wrap(theme.playerGlass(204)),
        .color_fill_hover = wrap(theme.playerGlass(245)),
        .color_fill_press = wrap(theme.playerGlass(255)),
        .color_border = wrap(theme.player_text.opacity(0.28)),
        .border = dvui.Rect.all(1),
        .corners = dvui.CornerRect.all(10),
        .padding = .{ .x = 12, .w = 12 },
        .margin = .{},
        .min_size_content = .{ .w = 0, .h = if (mobile) 42 else 32 },
    });
    defer button.deinit();
    button.processEvents();
    button.drawBackground();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 0.5 });
        defer row.deinit();
        _ = dvui.labelNoFmt(@src(), label, .{}, .{ .color_text = wrap(theme.player_text), .gravity_y = 0.5, .padding = .{} });
        dvui.icon(@src(), "skip", icon, .{}, .{
            .color_text = wrap(theme.colors.accent),
            .min_size_content = theme.iconSize(.sm),
            .gravity_y = 0.5,
            .margin = .{ .x = 8 },
        });
    }
    button.drawFocus();
    if (button.clicked()) skip_segments.requestSkip();
}
