//! Shared typography for the narrow movie and anime detail headers.
const dvui = @import("dvui");
const theme = @import("theme.zig");

pub fn title(text: []const u8) void {
    var heading = dvui.textLayout(@src(), .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .font = theme.mediaTitleFont(text, dvui.themeGet().font_heading.withSize(21).withWeight(.bold)).withLineHeight(theme.line_height.tight),
        .color_text = .{ .color = theme.colors.text_primary },
    });
    defer heading.deinit();
    heading.addText(text, .{});
}
