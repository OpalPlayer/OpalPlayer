//! Touch feedback for the shared controls. Compiled out everywhere but iOS.
const builtin = @import("builtin");
const ios = builtin.os.tag == .ios;

/// selection: a value changed (toggle, segment, tab). tap: an action fired.
pub const Kind = enum(c_int) { selection = 0, tap = 1 };

extern fn opal_ios_haptic(kind: c_int) void;

pub fn play(kind: Kind) void {
    if (comptime !ios) return;
    opal_ios_haptic(@backingInt(kind));
}

/// Pass a control's click result through, with feedback when it fired.
pub fn onTap(clicked: bool) bool {
    if (clicked) play(.tap);
    return clicked;
}
