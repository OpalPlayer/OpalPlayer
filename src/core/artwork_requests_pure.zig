//! A bounded set of artwork already being fetched. The caller serializes
//! access. Duplicate cards retry after the first worker wakes the UI.
const std = @import("std");

pub fn Requests(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        slots: [capacity]?i64 = @splat(null),

        pub fn claim(self: *Self, key: i64) ?usize {
            var free: ?usize = null;
            for (self.slots, 0..) |slot, i| {
                if (slot == key) return null;
                if (slot == null and free == null) free = i;
            }
            const index = free orelse return null;
            self.slots[index] = key;
            return index;
        }

        pub fn release(self: *Self, slot: usize) void {
            self.slots[slot] = null;
        }
    };
}

test "Native Browse concurrent artwork requests skip duplicates and recycle capacity" {
    var queue = Requests(2){};
    const first = queue.claim(0).?;
    const second = queue.claim(-1).?;
    try std.testing.expect(queue.claim(2) == null);
    queue.release(first);
    // A free slot before a duplicate cannot cause an extra download.
    try std.testing.expect(queue.claim(-1) == null);
    try std.testing.expectEqual(first, queue.claim(0).?);
    queue.release(second);
    try std.testing.expectEqual(second, queue.claim(-1).?);
}
