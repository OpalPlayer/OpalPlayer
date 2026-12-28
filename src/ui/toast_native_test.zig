const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const footer = @import("footer.zig");
const capture = @import("native_capture.zig");

var factor_for_test: f32 = 1;

fn setup() !void {
    state.showToast("Saved");
    state.app.toast_expire += 60_000;
}
fn cleanup() void {
    state.app.toast_len = 0;
}
fn draw() !void {
    var factor = factor_for_test;
    var scale = dvui.scale(@src(), .{ .scale = &factor }, .{ .expand = .both });
    defer scale.deinit();
    var content = dvui.box(@src(), .{}, .{ .expand = .both });
    content.deinit();
    footer.renderToast();
    try std.testing.expectApproxEqAbs(scale.data().contentRect().h / factor, footer.toast_rect_for_test.h, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), footer.toast_rect_for_test.y, 1);
}
test "Native toast overlays expanded content without red layout borders" {
    const logs = @import("../core/logs.zig");
    logs.logs_allocator = @import("../core/alloc.zig").allocator;
    defer logs.deinit();
    for ([_]f32{ 1, 1.5 }) |factor| {
        factor_for_test = factor;
        try capture.capture(640, 480, "toast-after-expanded-content", setup, draw, cleanup);
    }
}

var banner_frame: usize = 0;
var under_banner_clicks: usize = 0;
fn setupBanner() !void {
    banner_frame = 0;
    under_banner_clicks = 0;
    state.app.session_restore_count = 0;
    state.app.resume_prompt_session = true;
    state.app.resume_prompt_active = true;
}
fn cleanupBanner() void {
    state.app.resume_prompt_session = false;
    state.app.resume_prompt_active = false;
    state.app.router = .{};
}
fn drawBanner() !void {
    defer banner_frame += 1;
    if (banner_frame == 5) {
        try std.testing.expect(footer.resume_action.h > 0);
        const window = dvui.currentWindow();
        _ = try window.addEventMouseMotion(.{ .pt = footer.resume_action.center() });
        _ = try window.addEventMouseButton(.left, .press);
        _ = try window.addEventMouseButton(.left, .release);
    }
    // Same layering as the phone frame: page first, banner over it.
    var layers = dvui.overlay(@src(), .{ .expand = .both });
    defer layers.deinit();
    if (dvui.button(@src(), "Page", .{}, .{ .expand = .both })) under_banner_clicks += 1;
    footer.renderResumePrompt();
    if (banner_frame == 7) {
        try std.testing.expectEqual(@as(usize, 0), under_banner_clicks);
        try std.testing.expect(!state.app.resume_prompt_active);
    }
}
test "Native toast layer regression: Restore is tapped, not the page under the banner" {
    const logs = @import("../core/logs.zig");
    logs.logs_allocator = @import("../core/alloc.zig").allocator;
    defer logs.deinit();
    for ([_][2]u32{ .{ 402, 874 }, .{ 1280, 800 } }) |size| {
        try capture.capture(size[0], size[1], "resume-banner-tap", setupBanner, drawBanner, cleanupBanner);
    }
}
