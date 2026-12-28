//! Hand-off between the detached trivia worker and the loading screen.
//!
//! The worker used to hold raw pointers into the MediaPlayer that asked. Closing
//! or replacing that player while Wikipedia was still answering left the worker
//! writing into freed memory (SIGSEGV in iOS reports, 2026-12-15 and 12-23).
//! It now posts text under a ticket; only the UI thread copies it to a player.
const std = @import("std");

pub const TEXT_MAX = 400;
const SLOTS = 4;

pub const Mailbox = struct {
    const Slot = struct { ticket: u64 = 0, len: usize = 0, text: [TEXT_MAX]u8 = undefined };
    slots: [SLOTS]Slot = @splat(.{}),
    next_ticket: u64 = 0,
    next_slot: usize = 0,

    /// Never 0, which means "nothing requested" on the player.
    pub fn issue(self: *Mailbox) u64 {
        self.next_ticket += 1;
        return self.next_ticket;
    }

    /// Overwrites the oldest result: an unclaimed one belongs to a closed player.
    pub fn post(self: *Mailbox, ticket: u64, text: []const u8) void {
        const slot = &self.slots[self.next_slot];
        self.next_slot = (self.next_slot + 1) % SLOTS;
        slot.ticket = ticket;
        slot.len = @min(text.len, TEXT_MAX);
        @memcpy(slot.text[0..slot.len], text[0..slot.len]);
    }

    pub fn collect(self: *Mailbox, ticket: u64, out: *[TEXT_MAX]u8) ?usize {
        if (ticket == 0) return null;
        for (&self.slots) |*slot| {
            if (slot.ticket != ticket) continue;
            slot.ticket = 0;
            @memcpy(out[0..slot.len], slot.text[0..slot.len]);
            return slot.len;
        }
        return null;
    }
};

test "regression: a closed player's late trivia never reaches the next player" {
    var box: Mailbox = .{};
    const closed = box.issue();
    box.post(closed, "late answer");

    // The replacement player never receives the closed player's text.
    var out: [TEXT_MAX]u8 = undefined;
    const current = box.issue();
    try std.testing.expect(box.collect(current, &out) == null);
    box.post(current, "right answer");
    try std.testing.expectEqualStrings("right answer", out[0..box.collect(current, &out).?]);
    try std.testing.expect(box.collect(current, &out) == null);
}

test "unclaimed trivia is recycled, long text is clipped and ticket zero is inert" {
    var box: Mailbox = .{};
    var out: [TEXT_MAX]u8 = undefined;
    const first = box.issue();
    box.post(first, "old");
    const long: [TEXT_MAX + 9]u8 = @splat('x');
    for (0..SLOTS) |_| box.post(box.issue(), &long);
    try std.testing.expect(box.collect(first, &out) == null);
    try std.testing.expect(box.collect(0, &out) == null);
    try std.testing.expectEqual(@as(?usize, TEXT_MAX), box.collect(first + 1, &out));
}
