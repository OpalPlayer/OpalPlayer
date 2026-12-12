const std = @import("std");
const i18n = @import("i18n.zig");
test "every language switches and exports the requested web locale" {
    for (i18n.locales, 0..) |locale, i| {
        i18n.setPreference(locale.tag);
        try std.testing.expectEqual(i, i18n.currentIndex());
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try i18n.writeJson(&out.writer, locale.tag);
        const doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
        defer doc.deinit();
        try std.testing.expectEqualStrings(locale.tag, doc.value.object.get("locale").?.string);
        try std.testing.expectEqualStrings(i18n.t(.nav_home), doc.value.object.get("strings").?.object.get("nav_home").?.string);
        try std.testing.expectEqual(i18n.locales.len, doc.value.object.get("available").?.array.items.len);
    }
}
