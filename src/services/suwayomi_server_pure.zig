//! Decisions of the embedded Suwayomi lifecycle. Pure: no io, no state.
//! suwayomi_server.zig gathers the facts and acts on the answers.

const std = @import("std");

pub const RootChoice = enum {
    /// A folder under Opal's config directory, passed to the server as its
    /// root. Opal owns its server.conf.
    owned,
    /// The platform default (`…/Tachidesk`) an earlier Opal already ran its
    /// embedded server against. The library lives there, so it stays.
    legacy,
};

/// Where the embedded server keeps its config and library.
///
/// The server's default root is shared with any Suwayomi the user installed
/// themselves, and Opal writes a server.conf into its root on every start. A
/// fresh install therefore gets its own folder. Only an install whose embedded
/// server has already run against the default keeps using it.
pub fn rootChoice(own_exists: bool, legacy_marked: bool, embedded_ran_before: bool, default_root_exists: bool) RootChoice {
    if (own_exists) return .owned;
    if (legacy_marked) return .legacy;
    if (embedded_ran_before and default_root_exists) return .legacy;
    return .owned;
}

/// A jar on disk is trusted only at exactly the pinned size; anything else is
/// an interrupted or stale download and is fetched again (and hashed).
pub fn jarComplete(size: ?u64, expected: u64) bool {
    return if (size) |s| s == expected else false;
}

/// The server restarts with Opal only when the user left it running, and only
/// when nothing has to be downloaded first.
pub fn shouldAutostart(left_running: bool, jar_ready: bool) bool {
    return left_running and jar_ready;
}

pub const PortState = enum { free, suwayomi, other_program };

/// What answered on the server's port: 200 from the extension list is a
/// Suwayomi (ours or the user's), any other HTTP status is something else.
pub fn portState(http_status: u16) PortState {
    if (http_status == 200) return .suwayomi;
    return if (http_status == 0) .free else .other_program;
}

test "root: fresh installs are isolated, earlier embedded installs keep their library" {
    // Fresh machine, or the user runs their own Suwayomi: never share its root.
    try std.testing.expectEqual(RootChoice.owned, rootChoice(false, false, false, false));
    try std.testing.expectEqual(RootChoice.owned, rootChoice(false, false, false, true));
    // Opal's embedded server already ran against the default root.
    try std.testing.expectEqual(RootChoice.legacy, rootChoice(false, false, true, true));
    // The decision sticks after the jar folder is cleared from Storage.
    try std.testing.expectEqual(RootChoice.legacy, rootChoice(false, true, false, true));
    // The jar was there but the server never created its root.
    try std.testing.expectEqual(RootChoice.owned, rootChoice(false, false, true, false));
    // Once an owned root exists it wins.
    try std.testing.expectEqual(RootChoice.owned, rootChoice(true, true, true, true));
}

test "jar, autostart and port rules" {
    try std.testing.expect(jarComplete(174_128_768, 174_128_768));
    try std.testing.expect(!jarComplete(1024, 174_128_768));
    try std.testing.expect(!jarComplete(null, 174_128_768));
    try std.testing.expect(shouldAutostart(true, true));
    try std.testing.expect(!shouldAutostart(true, false));
    try std.testing.expect(!shouldAutostart(false, true));
    try std.testing.expectEqual(PortState.suwayomi, portState(200));
    try std.testing.expectEqual(PortState.free, portState(0));
    try std.testing.expectEqual(PortState.other_program, portState(404));
}
