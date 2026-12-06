//! Search intent and release presentation (pure, no UI).
//!
//! - `Intent.parse` reads the typed query: "breaking bad s01e01" is the show
//!   "breaking bad", season 1, episode 1 (episode intent).
//! - `Release.parse` turns a scene/release name into a clean title, the
//!   episode, the episode title and short quality tags ("4K", "Netflix",
//!   "WEB-DL", "DD+ 5.1", "HEVC"). Names whose dots were already replaced with
//!   spaces ("DDP5 1 H 265") parse the same as dotted ones.
//! - `strength` grades how well a result title matches the query title, so the
//!   gallery can rank sections and fold loose matches.
const std = @import("std");
const release_name = @import("release_name_pure.zig");

pub const MAX_TITLE = 128;
pub const MAX_TAGS = 6;

pub const Intent = struct {
    title: [MAX_TITLE]u8 = undefined,
    title_len: usize = 0,
    season: u16 = 0,
    episode: u16 = 0,

    pub fn titleText(self: *const Intent) []const u8 {
        return self.title[0..self.title_len];
    }
    /// The query names a specific episode (or at least a season) of a show.
    pub fn isEpisode(self: *const Intent) bool {
        return self.title_len > 0 and (self.season > 0 or self.episode > 0);
    }

    pub fn parse(query: []const u8) Intent {
        var out = Intent{};
        const trimmed = std.mem.trim(u8, query, " \t");
        const parsed = release_name.parseName(trimmed);
        if (parsed.is_tv and parsed.title_len > 0 and (parsed.season > 0 or parsed.episode > 0)) {
            const t = parsed.titleText();
            out.title_len = @min(t.len, MAX_TITLE);
            @memcpy(out.title[0..out.title_len], t[0..out.title_len]);
            out.season = parsed.season;
            out.episode = parsed.episode;
            return out;
        }
        out.title_len = @min(trimmed.len, MAX_TITLE);
        @memcpy(out.title[0..out.title_len], trimmed[0..out.title_len]);
        return out;
    }
};

pub const Strength = enum(u2) {
    /// Shares no complete phrase with the query title.
    weak = 0,
    /// Contains the query title as a whole-word phrase ("Fixing Breaking Bad").
    phrase = 1,
    /// Same title ignoring case, spacing and punctuation.
    exact = 2,
};

/// How well `title` matches the query title `want`.
pub fn strength(want: []const u8, title: []const u8) Strength {
    var wa: [MAX_TITLE * 2]u8 = undefined;
    var ta: [512]u8 = undefined;
    const w = normalizeWords(want, &wa);
    const t = normalizeWords(title, &ta);
    if (w.len == 0 or t.len == 0) return .weak;
    if (std.mem.eql(u8, w, t)) return .exact;
    if (sameIgnoringSpaces(w, t)) return .exact;
    // Whole-word phrase containment: " breaking bad " inside " fixing breaking bad ".
    var pw: [MAX_TITLE * 2 + 2]u8 = undefined;
    var pt: [514]u8 = undefined;
    const needle = std.fmt.bufPrint(&pw, " {s} ", .{w}) catch return .weak;
    const hay = std.fmt.bufPrint(&pt, " {s} ", .{t}) catch return .weak;
    if (std.mem.indexOf(u8, hay, needle) != null) return .phrase;
    return .weak;
}

/// Lower-case alphanumeric words joined by single spaces.
fn normalizeWords(in: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var pending_space = false;
    for (in) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c >= 128;
        if (!keep) {
            if (n > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            if (n >= out.len) break;
            out[n] = ' ';
            n += 1;
            pending_space = false;
        }
        if (n >= out.len) break;
        out[n] = std.ascii.toLower(c);
        n += 1;
    }
    return out[0..n];
}
// "madmen" == "mad men": compare with spaces removed.
fn sameIgnoringSpaces(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and a[i] == ' ') i += 1;
        while (j < b.len and b[j] == ' ') j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (a[i] != b[j]) return false;
        i += 1;
        j += 1;
    }
}

// ── Release names ───────────────────────────────────────────────────────────

pub const Release = struct {
    title: [MAX_TITLE]u8 = undefined,
    title_len: usize = 0,
    episode_title: [MAX_TITLE]u8 = undefined,
    episode_title_len: usize = 0,
    season: u16 = 0,
    episode: u16 = 0,
    year: u16 = 0,
    is_tv: bool = false,
    /// The name carried release-naming signals (quality, source, episode…).
    signals: bool = false,
    tags: [MAX_TAGS][]const u8 = undefined,
    tag_count: usize = 0,

    pub fn titleText(self: *const Release) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn episodeTitle(self: *const Release) []const u8 {
        return self.episode_title[0..self.episode_title_len];
    }
    pub fn tagList(self: *const Release) []const []const u8 {
        return self.tags[0..self.tag_count];
    }
    /// Worth presenting as a clean title instead of the raw name.
    pub fn presentable(self: *const Release) bool {
        return self.signals and self.title_len > 0 and (self.tag_count > 0 or self.is_tv);
    }

    /// "Breaking Bad · S1 E1 · Pilot", "Heat (1995)", or the bare title.
    pub fn displayTitle(self: *const Release, out: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(out);
        w.writeAll(self.titleText()) catch return w.buffered();
        if (self.season > 0 or self.episode > 0) {
            w.writeAll(" \u{00B7} ") catch return w.buffered();
            if (self.season > 0) w.print("S{d}", .{self.season}) catch return w.buffered();
            if (self.season > 0 and self.episode > 0) w.writeAll(" ") catch return w.buffered();
            if (self.episode > 0) w.print("E{d}", .{self.episode}) catch return w.buffered();
            if (self.episode_title_len > 0) w.print(" \u{00B7} {s}", .{self.episodeTitle()}) catch return w.buffered();
        } else if (self.year > 0) {
            w.print(" ({d})", .{self.year}) catch return w.buffered();
        }
        return w.buffered();
    }

    /// Tags joined with " · " ("4K · WEB-DL · HEVC").
    pub fn tagLine(self: *const Release, out: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(out);
        for (self.tagList(), 0..) |tag, i| {
            if (i > 0) w.writeAll(" \u{00B7} ") catch break;
            w.writeAll(tag) catch break;
        }
        return w.buffered();
    }

    pub fn parse(name: []const u8) Release {
        var out = Release{};
        const p = release_name.parse(name);
        const t = p.titleText();
        out.title_len = @min(t.len, MAX_TITLE);
        @memcpy(out.title[0..out.title_len], t[0..out.title_len]);
        out.season = p.season;
        out.episode = p.episode;
        out.year = p.year;
        out.is_tv = p.is_tv;
        out.signals = p.signals;
        scanTokens(&out, name);
        return out;
    }

    fn addTag(self: *Release, tag: []const u8) void {
        for (self.tagList()) |have| if (std.mem.eql(u8, have, tag)) return;
        if (self.tag_count == MAX_TAGS) return;
        self.tags[self.tag_count] = tag;
        self.tag_count += 1;
    }
};

const MAX_TOKS = 48;

fn tokenSep(c: u8) bool {
    return c == ' ' or c == '.' or c == '_' or c == '[' or c == ']' or c == '(' or c == ')';
}

fn splitTokens(name: []const u8, out: [][]const u8) usize {
    // Strip a trailing file extension first ("…XEBEC.mkv").
    var end = name.len;
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        const ext = name[dot + 1 ..];
        if (ext.len >= 2 and ext.len <= 4 and isAlphaWord(ext) and !std.ascii.eqlIgnoreCase(ext, "h") and !isTagWord(ext)) end = dot;
    }
    var n: usize = 0;
    var i: usize = 0;
    while (i < end and n < out.len) {
        while (i < end and tokenSep(name[i])) i += 1;
        const start = i;
        while (i < end and !tokenSep(name[i])) i += 1;
        if (i > start) {
            out[n] = name[start..i];
            n += 1;
        }
    }
    return n;
}

fn isAlphaWord(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return s.len > 0;
}
fn isDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return s.len > 0;
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn isTagWord(s: []const u8) bool {
    return resolution(s) != null or eq(s, "mkv") or eq(s, "mp4");
}

fn resolution(s: []const u8) ?[]const u8 {
    if (eq(s, "2160p") or eq(s, "4k") or eq(s, "uhd")) return "4K";
    if (eq(s, "1080p") or eq(s, "1080i")) return "1080p";
    if (eq(s, "720p")) return "720p";
    if (eq(s, "576p") or eq(s, "480p")) return "SD";
    return null;
}

fn service(s: []const u8) ?[]const u8 {
    if (eq(s, "NF")) return "Netflix";
    if (eq(s, "AMZN")) return "Prime Video";
    if (eq(s, "DSNP")) return "Disney+";
    if (eq(s, "HMAX") or eq(s, "MAX")) return "Max";
    if (eq(s, "ATVP")) return "Apple TV+";
    if (eq(s, "HULU")) return "Hulu";
    if (eq(s, "PCOK")) return "Peacock";
    if (eq(s, "PMTP")) return "Paramount+";
    return null;
}

fn sourceTag(s: []const u8) ?[]const u8 {
    if (eq(s, "WEB-DL") or eq(s, "WEBDL")) return "WEB-DL";
    if (eq(s, "WEBRip") or eq(s, "WEB")) return "WEB";
    if (eq(s, "BluRay") or eq(s, "BDRip") or eq(s, "BRRip") or eq(s, "Blu-Ray")) return "Blu-ray";
    if (eq(s, "Remux")) return "Remux";
    if (eq(s, "HDTV")) return "HDTV";
    if (eq(s, "DVDRip")) return "DVD";
    return null;
}

fn hdr(s: []const u8) ?[]const u8 {
    if (eq(s, "DV") or eq(s, "DoVi") or eq(s, "DolbyVision")) return "Dolby Vision";
    if (eq(s, "HDR") or eq(s, "HDR10") or eq(s, "HDR10+") or eq(s, "HDR10Plus")) return "HDR";
    return null;
}

/// Audio codec stem and any channel digits glued to it ("DDP5" → DD+, "5").
fn audio(s: []const u8) ?struct { name: []const u8, ch: []const u8 } {
    const stems = [_]struct { stem: []const u8, name: []const u8 }{
        .{ .stem = "DDP", .name = "DD+" },
        .{ .stem = "EAC3", .name = "DD+" },
        .{ .stem = "DD", .name = "DD" },
        .{ .stem = "AC3", .name = "DD" },
        .{ .stem = "TrueHD", .name = "TrueHD" },
        .{ .stem = "DTS-HD", .name = "DTS-HD" },
        .{ .stem = "DTS", .name = "DTS" },
        .{ .stem = "AAC", .name = "AAC" },
        .{ .stem = "FLAC", .name = "FLAC" },
        .{ .stem = "Opus", .name = "Opus" },
    };
    for (stems) |entry| {
        if (s.len < entry.stem.len or !eq(s[0..entry.stem.len], entry.stem)) continue;
        const rest = s[entry.stem.len..];
        if (rest.len == 0 or isDigits(rest) or isChannel(rest)) return .{ .name = entry.name, .ch = rest };
    }
    return null;
}
fn isChannel(s: []const u8) bool {
    return s.len == 3 and std.ascii.isDigit(s[0]) and s[1] == '.' and std.ascii.isDigit(s[2]);
}

fn scanTokens(out: *Release, name: []const u8) void {
    var toks: [MAX_TOKS][]const u8 = undefined;
    const n = splitTokens(name, &toks);
    var res: ?[]const u8 = null;
    var svc: ?[]const u8 = null;
    var src: ?[]const u8 = null;
    var dyn: ?[]const u8 = null;
    var aud: ?[]const u8 = null;
    var codec: ?[]const u8 = null;
    var atmos = false;
    // Static storage for "DD+ 5.1" style labels (pure: a fixed table).
    const audio_labels = [_][]const u8{ "DD+ 5.1", "DD+ 7.1", "DD+ 2.0", "DD 5.1", "DD 2.0", "TrueHD 7.1", "DTS 5.1", "DTS-HD 7.1", "AAC 2.0", "AAC 5.1" };
    var marker_end: ?usize = null; // index after the SxxEyy token
    var first_tag: ?usize = null;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const t = toks[i];
        var consumed_next = false;
        var is_tag = true;
        if (resolution(t)) |r| {
            res = r;
        } else if (service(t)) |s| {
            svc = s;
        } else if (sourceTag(t)) |s| {
            src = s;
        } else if (hdr(t)) |h| {
            dyn = h;
        } else if (eq(t, "Atmos")) {
            atmos = true;
        } else if (eq(groupless(t), "x265") or eq(groupless(t), "HEVC") or eq(groupless(t), "H265")) {
            codec = "HEVC";
        } else if (eq(groupless(t), "x264") or eq(groupless(t), "AVC") or eq(groupless(t), "H264")) {
            codec = "H.264";
        } else if (eq(groupless(t), "AV1")) {
            codec = "AV1";
        } else if ((eq(t, "H") or eq(t, "x")) and i + 1 < n and (std.mem.eql(u8, groupless(toks[i + 1]), "265") or std.mem.eql(u8, groupless(toks[i + 1]), "264"))) {
            codec = if (std.mem.eql(u8, groupless(toks[i + 1]), "265")) "HEVC" else "H.264";
            consumed_next = true;
        } else if (audio(t)) |a| {
            // Channels: glued ("DDP5.1"), split by the separator ("DDP5 1"),
            // or a following "5.1" token.
            var major: []const u8 = a.ch;
            var minor: []const u8 = "";
            if (isChannel(a.ch)) {
                major = a.ch[0..1];
                minor = a.ch[2..3];
            } else if (a.ch.len == 1 and i + 1 < n and toks[i + 1].len == 1 and std.ascii.isDigit(toks[i + 1][0])) {
                minor = toks[i + 1];
                consumed_next = true;
            } else if (a.ch.len == 0 and i + 1 < n and isChannel(toks[i + 1])) {
                major = toks[i + 1][0..1];
                minor = toks[i + 1][2..3];
                consumed_next = true;
            } else if (a.ch.len == 0 and i + 2 < n and toks[i + 1].len == 1 and toks[i + 2].len == 1 and std.ascii.isDigit(toks[i + 1][0]) and std.ascii.isDigit(toks[i + 2][0])) {
                major = toks[i + 1];
                minor = toks[i + 2];
                i += 1;
                consumed_next = true;
            }
            aud = a.name;
            if (major.len == 1 and minor.len == 1) {
                var want: [16]u8 = undefined;
                const label = std.fmt.bufPrint(&want, "{s} {s}.{s}", .{ a.name, major, minor }) catch a.name;
                for (audio_labels) |known| if (std.mem.eql(u8, known, label)) {
                    aud = known;
                };
            }
        } else if (marker_end == null and episodeToken(t)) {
            marker_end = i + 1;
            is_tag = false;
        } else {
            is_tag = false;
        }
        if (is_tag and first_tag == null) first_tag = i;
        if (consumed_next) i += 1;
    }
    // Episode title: words between the SxxEyy marker and the first tag/year.
    if (marker_end) |start| {
        var j = start;
        while (j < n) : (j += 1) {
            const t = toks[j];
            if (first_tag != null and j >= first_tag.?) break;
            if (t.len == 4 and isDigits(t) and (t[0] == '1' or t[0] == '2')) break;
            if (t.len > 0 and t[0] == '-') break;
            if (!isWordish(t)) break;
            if (out.episode_title_len > 0 and out.episode_title_len < MAX_TITLE) {
                out.episode_title[out.episode_title_len] = ' ';
                out.episode_title_len += 1;
            }
            const room = MAX_TITLE - out.episode_title_len;
            const take = @min(room, t.len);
            @memcpy(out.episode_title[out.episode_title_len..][0..take], t[0..take]);
            out.episode_title_len += take;
        }
        // A release group glued with '-' ("…H 265-XEBEC") is never a title word.
    }
    if (res) |v| out.addTag(v);
    if (dyn) |v| out.addTag(v);
    if (svc) |v| out.addTag(v);
    if (src) |v| out.addTag(v);
    if (aud) |v| out.addTag(if (atmos) "Atmos" else v);
    if (codec) |v| out.addTag(v);
    if (out.tag_count > 0) out.signals = true;
}

/// "265-XEBEC" → "265": a release group glued on with '-'.
fn groupless(t: []const u8) []const u8 {
    const dash = std.mem.indexOfScalar(u8, t, '-') orelse return t;
    return t[0..dash];
}

fn episodeToken(t: []const u8) bool {
    if (t.len < 4 or (t[0] != 's' and t[0] != 'S')) return false;
    var i: usize = 1;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == 1 or i >= t.len or (t[i] != 'e' and t[i] != 'E')) return false;
    i += 1;
    const ep_start = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    return i > ep_start and i == t.len;
}

fn isWordish(t: []const u8) bool {
    var letters = false;
    for (t) |c| {
        if (std.ascii.isAlphabetic(c) or c >= 128) letters = true else if (!(std.ascii.isDigit(c) or c == '\'' or c == '&' or c == '!' or c == ',')) return false;
    }
    return letters;
}

/// Same episode as the intent (season optional on either side).
pub fn sameEpisode(intent: *const Intent, release: *const Release) bool {
    if (!intent.isEpisode()) return false;
    if (intent.episode > 0 and release.episode != intent.episode) return false;
    if (intent.season > 0 and release.season > 0 and release.season != intent.season) return false;
    if (intent.episode == 0 and release.season != intent.season) return false;
    return strength(intent.titleText(), release.titleText()) == .exact;
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "episode intent from a typed query" {
    const i = Intent.parse("breaking bad s01e01");
    try std.testing.expect(i.isEpisode());
    try std.testing.expectEqualStrings("breaking bad", i.titleText());
    try std.testing.expectEqual(@as(u16, 1), i.season);
    try std.testing.expectEqual(@as(u16, 1), i.episode);
    const plain = Intent.parse("  breaking bad ");
    try std.testing.expect(!plain.isEpisode());
    try std.testing.expectEqualStrings("breaking bad", plain.titleText());
}

test "release names become a clean title, episode title and quality tags" {
    for ([_][]const u8{
        "Breaking Bad S01E01 Pilot 2160p NF WEB-DL DDP5 1 H 265-XEBEC",
        "Breaking.Bad.S01E01.Pilot.2160p.NF.WEB-DL.DDP5.1.H.265-XEBEC.mkv",
    }) |name| {
        const r = Release.parse(name);
        try std.testing.expect(r.presentable());
        var buf: [160]u8 = undefined;
        try std.testing.expectEqualStrings("Breaking Bad \u{00B7} S1 E1 \u{00B7} Pilot", r.displayTitle(&buf));
        try std.testing.expectEqualStrings("4K \u{00B7} Netflix \u{00B7} WEB-DL \u{00B7} DD+ 5.1 \u{00B7} HEVC", r.tagLine(&buf));
    }
}

test "movie release keeps its year and drops scene noise" {
    const r = Release.parse("Heat.1995.1080p.BluRay.x264.DTS-HD.MA.5.1-GROUP");
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("Heat (1995)", r.displayTitle(&buf));
    try std.testing.expectEqualStrings("1080p \u{00B7} Blu-ray \u{00B7} DTS-HD \u{00B7} H.264", r.tagLine(&buf));
    // A home video is not a release.
    try std.testing.expect(!Release.parse("Grandma birthday").presentable());
}

test "title strength separates real matches from shared words" {
    try std.testing.expectEqual(Strength.exact, strength("breaking bad", "Breaking Bad"));
    try std.testing.expectEqual(Strength.exact, strength("madmen", "Mad Men"));
    try std.testing.expectEqual(Strength.phrase, strength("breaking bad", "Fixing Breaking Bad"));
    try std.testing.expectEqual(Strength.phrase, strength("breaking bad", "Breaking Bad: Original Minisodes"));
    try std.testing.expectEqual(Strength.weak, strength("breaking bad", "The Bad Guys: Breaking In"));
    try std.testing.expectEqual(Strength.weak, strength("breaking bad", "After Breaking up With His Fiancée, the Bad Boy"));
    try std.testing.expectEqual(Strength.weak, strength("", "Anything"));
}

test "same episode needs the same show and numbers" {
    const want = Intent.parse("breaking bad s01e01");
    try std.testing.expect(sameEpisode(&want, &Release.parse("Breaking.Bad.S01E01.720p.HDTV.x264")));
    try std.testing.expect(!sameEpisode(&want, &Release.parse("Breaking.Bad.S01E02.720p.HDTV.x264")));
    try std.testing.expect(!sameEpisode(&want, &Release.parse("Better.Call.Saul.S01E01.720p")));
    const plain = Intent.parse("breaking bad");
    try std.testing.expect(!sameEpisode(&plain, &Release.parse("Breaking.Bad.S01E01.720p")));
}
