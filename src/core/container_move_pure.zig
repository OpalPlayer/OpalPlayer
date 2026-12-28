//! iOS can give an app a new data folder (a new UUID in its path) when it is
//! updated or reinstalled. The files move along, but absolute paths saved in
//! the database do not: a download lost its resume position and Continue
//! pointed at a file that no longer existed.
const std = @import("std");

pub const marker = "/Containers/Data/Application/";
const UUID_LEN = 36;
pub const TAG_LEN = marker.len + UUID_LEN + 1;

/// "/Containers/Data/Application/<UUID>/" of a home folder; null off iOS.
/// Matching this part covers both the /var and /private/var spellings.
pub fn containerTag(home: []const u8, buf: *[marker.len + UUID_LEN + 1]u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, home, marker) orelse return null;
    const rest = home[at + marker.len ..];
    if (rest.len < UUID_LEN or (rest.len > UUID_LEN and rest[UUID_LEN] != '/')) return null;
    for (rest[0..UUID_LEN]) |ch| if (!std.ascii.isHex(ch) and ch != '-') return null;
    @memcpy(buf[0..marker.len], marker);
    @memcpy(buf[marker.len..][0..UUID_LEN], rest[0..UUID_LEN]);
    buf[marker.len + UUID_LEN] = '/';
    return buf;
}

/// Old folders still named by saved rows (?1 = marker, ?2 = current tag). Read
/// from the rows, so a move from before this repair existed is found too. Rows
/// that arrived from another device keep that device's path.
pub const stale_tags =
    "SELECT DISTINCT substr(v,instr(v,?1),66) AS tag FROM (SELECT name AS v FROM watch_history UNION ALL SELECT file_key FROM watch_history UNION ALL SELECT link FROM watch_history UNION ALL SELECT item_id FROM library_items WHERE deleted=0 AND IFNULL(origin,'')='' UNION ALL SELECT path FROM local_media UNION ALL SELECT path FROM local_library_roots UNION ALL SELECT link FROM download_history UNION ALL SELECT path FROM dismissed_downloads UNION ALL SELECT value FROM config WHERE key LIKE 'session_url_%') WHERE instr(v,?1) AND length(tag)=66 AND substr(tag,66)='/' AND tag<>?2 LIMIT 32";
pub const MAX_STALE = 32;

/// ?1 = old tag, ?2 = current. OR IGNORE: a row already saved under the new
/// folder is newer than the one being moved onto it. A library item's id is
/// its sync identity, so it is copied and the old id left as a tombstone;
/// renaming it in place would leave paired devices with both.
pub const statements = [_][]const u8{
    "UPDATE OR IGNORE watch_history SET name=replace(name,?1,?2), file_key=replace(file_key,?1,?2), link=replace(link,?1,?2) WHERE instr(name,?1) OR instr(file_key,?1) OR instr(link,?1)",
    "INSERT OR IGNORE INTO library_items(kind,item_id,title,poster,resume_secs,duration_secs,percent,is_favorite,user_rating,next_label,deep_link,updated_at,home_hidden,home_pinned) SELECT kind,replace(item_id,?1,?2),title,poster,resume_secs,duration_secs,percent,is_favorite,user_rating,next_label,replace(deep_link,?1,?2),updated_at,home_hidden,home_pinned FROM library_items WHERE instr(item_id,?1) AND deleted=0 AND IFNULL(origin,'')=''",
    "UPDATE library_items SET deleted=1, updated_at=CAST(strftime('%s','now') AS INTEGER) WHERE instr(item_id,?1) AND deleted=0 AND IFNULL(origin,'')='' AND ?2<>''",
    "UPDATE OR IGNORE local_media SET path=replace(path,?1,?2), root=replace(root,?1,?2) WHERE instr(path,?1)",
    "UPDATE OR IGNORE local_library_roots SET path=replace(path,?1,?2) WHERE instr(path,?1)",
    "UPDATE OR IGNORE download_history SET link=replace(link,?1,?2) WHERE instr(link,?1)",
    "UPDATE OR IGNORE dismissed_downloads SET path=replace(path,?1,?2) WHERE instr(path,?1)",
    "UPDATE OR IGNORE config SET value=replace(value,?1,?2) WHERE key LIKE 'session_url_%' AND instr(value,?1)",
};

test "container tag ignores the /private prefix and rejects other homes" {
    const id = "671C75BD-9035-478F-A5DB-E48BC5B4168A";
    var a: [marker.len + UUID_LEN + 1]u8 = undefined;
    var b: [marker.len + UUID_LEN + 1]u8 = undefined;
    try std.testing.expectEqual(66, TAG_LEN); // spelled out in stale_tags
    const plain = containerTag("/var/mobile" ++ marker ++ id, &a).?;
    try std.testing.expectEqualStrings(marker ++ id ++ "/", plain);
    try std.testing.expectEqualStrings(plain, containerTag("/private/var/mobile" ++ marker ++ id ++ "/Documents", &b).?);
    for ([_][]const u8{ "", "/Users/me", "/var/mobile" ++ marker ++ "short", "/var/mobile" ++ marker ++ id ++ "X" }) |home|
        try std.testing.expect(containerTag(home, &a) == null);
}
