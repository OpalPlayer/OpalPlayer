const std = @import("std");

/// Fixed storage. Only the UI touches destination and active. The worker
/// publishes its fields with a release store to done, including on failure.
pub const Pending = struct {
    const Destination = struct { pixels: *?[]u8, w: *u32, h: *u32, fetching: *bool };
    destination: ?Destination = null,
    active: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    fetching: bool = false,
    pixels: ?[]u8 = null,
    w: u32 = 0,
    h: u32 = 0,

    pub fn attach(self: *Pending, pixels: *?[]u8, w: *u32, h: *u32, fetching: *bool) void {
        self.active = true;
        self.destination = .{ .pixels = pixels, .w = w, .h = h, .fetching = fetching };
        fetching.* = true;
    }

    pub fn detach(self: *Pending, pixels: *?[]u8) void {
        const dest = self.destination orelse return;
        if (dest.pixels != pixels) return;
        dest.fetching.* = false;
        self.destination = null;
    }

    pub fn collect(self: *Pending, allocator: std.mem.Allocator) void {
        if (!self.active or !self.done.load(.acquire)) return;
        if (self.destination) |dest| {
            if (dest.fetching.* and dest.pixels.* == null and self.pixels != null) {
                dest.w.* = self.w;
                dest.h.* = self.h;
                dest.pixels.* = self.pixels;
                self.pixels = null;
            }
            dest.fetching.* = false;
        }
        if (self.pixels) |bytes| allocator.free(bytes);
        self.* = .{};
    }
};

test "retired row can be reused while its old artwork finishes" {
    const a = std.testing.allocator;
    var pixels: ?[]u8 = null;
    var w: u32 = 0;
    var h: u32 = 0;
    var fetching = false;
    var old: Pending = .{};
    var fresh: Pending = .{};
    old.attach(&pixels, &w, &h, &fetching);
    old.detach(&pixels);
    fresh.attach(&pixels, &w, &h, &fetching);
    old.pixels = try a.alloc(u8, 4);
    old.done.store(true, .release);
    old.collect(a);
    try std.testing.expect(fetching and pixels == null and !old.active);
    fresh.pixels = try a.alloc(u8, 8);
    fresh.w = 2;
    fresh.h = 1;
    fresh.collect(a);
    try std.testing.expect(pixels == null and fetching);
    fresh.done.store(true, .release);
    fresh.collect(a);
    defer a.free(pixels.?);
    try std.testing.expect(!fetching and w == 2 and h == 1 and pixels.?.len == 8);
    fresh.attach(&pixels, &w, &h, &fetching);
    fresh.done.store(true, .release);
    fresh.collect(a);
    try std.testing.expect(!fetching and !fresh.active and pixels.?.len == 8);
}
