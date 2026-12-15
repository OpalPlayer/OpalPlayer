//! What AniList (manga) or ComicVine (western comics, with the user's key)
//! knows about a series: the requests, and the answers read into fixed
//! buffers for the reader's "About this series" block. Pure: no I/O,
//! testable on any target.
const std = @import("std");

pub const MAX_RELATED = 8;
pub const MAX_RECOMMENDED = 6;
/// Other names the series goes by, for searching sources that use them.
pub const MAX_ALIASES = 3;

pub const Related = struct {
    /// "Sequel", "Prequel", "Side story", "Adaptation", ...
    relation: [32]u8 = undefined,
    relation_len: usize = 0,
    title: [160]u8 = undefined,
    title_len: usize = 0,
    /// An anime (or other non-reading media) rather than a manga or novel.
    anime: bool = false,

    pub fn relationSlice(self: *const Related) []const u8 {
        return self.relation[0..self.relation_len];
    }
    pub fn titleSlice(self: *const Related) []const u8 {
        return self.title[0..self.title_len];
    }
};

/// Where an About block came from.
pub const Provider = enum {
    anilist,
    comicvine,

    pub fn label(self: Provider) []const u8 {
        return switch (self) {
            .anilist => "AniList",
            .comicvine => "ComicVine",
        };
    }
    /// What the provider counts: manga chapters, comic issues.
    pub fn unit(self: Provider) []const u8 {
        return switch (self) {
            .anilist => "chapters",
            .comicvine => "issues",
        };
    }
};

pub const Info = struct {
    provider: Provider = .anilist,
    /// "DC Comics" (ComicVine).
    publisher: [64]u8 = undefined,
    publisher_len: usize = 0,
    title: [256]u8 = undefined,
    title_len: usize = 0,
    synopsis: [2048]u8 = undefined,
    synopsis_len: usize = 0,
    /// "Action, Drama, Music"
    genres: [192]u8 = undefined,
    genres_len: usize = 0,
    /// "Completed", "Ongoing", "On hiatus", "Cancelled", "Not yet published"
    status: []const u8 = "",
    year: ?u16 = null,
    /// Average score out of 100.
    score: ?u8 = null,
    /// Chapters and volumes, known once a series has finished.
    chapters: ?u32 = null,
    volumes: ?u32 = null,
    url: [128]u8 = undefined,
    url_len: usize = 0,
    related: [MAX_RELATED]Related = undefined,
    related_len: usize = 0,
    recommended: [MAX_RECOMMENDED]Related = undefined,
    recommended_len: usize = 0,
    aliases: [MAX_ALIASES]Related = undefined,
    aliases_len: usize = 0,

    pub fn aliasesSlice(self: *const Info) []const Related {
        return self.aliases[0..self.aliases_len];
    }

    /// Note `name` as another name of the series, unless it is the title or
    /// one already noted, or written in a script source searches rarely use
    /// (kana, CJK, Hangul: three-byte UTF-8).
    pub fn addAlias(self: *Info, name: []const u8) void {
        const trimmed = std.mem.trim(u8, name, " \t\r\n");
        if (self.aliases_len == MAX_ALIASES or trimmed.len == 0) return;
        for (trimmed) |ch| if (ch >= 0xE0) return;
        var a_buf: [256]u8 = undefined;
        var b_buf: [256]u8 = undefined;
        const key = normalized(trimmed, &a_buf);
        if (key.len == 0 or std.mem.eql(u8, key, normalized(self.titleSlice(), &b_buf))) return;
        for (self.aliasesSlice()) |*r| if (std.mem.eql(u8, key, normalized(r.titleSlice(), &b_buf))) return;
        const r = &self.aliases[self.aliases_len];
        r.* = .{};
        r.title_len = copyInto(&r.title, trimmed);
        self.aliases_len += 1;
    }

    pub fn titleSlice(self: *const Info) []const u8 {
        return self.title[0..self.title_len];
    }
    pub fn publisherSlice(self: *const Info) []const u8 {
        return self.publisher[0..self.publisher_len];
    }
    pub fn synopsisSlice(self: *const Info) []const u8 {
        return self.synopsis[0..self.synopsis_len];
    }
    pub fn genresSlice(self: *const Info) []const u8 {
        return self.genres[0..self.genres_len];
    }
    pub fn urlSlice(self: *const Info) []const u8 {
        return self.url[0..self.url_len];
    }
    pub fn relatedSlice(self: *const Info) []const Related {
        return self.related[0..self.related_len];
    }
    pub fn recommendedSlice(self: *const Info) []const Related {
        return self.recommended[0..self.recommended_len];
    }
};

const QUERY =
    "query($s:String,$adult:Boolean){Media(search:$s,type:MANGA,isAdult:$adult,sort:SEARCH_MATCH){" ++
    "siteUrl title{romaji english} synonyms description(asHtml:false) genres status chapters volumes averageScore startDate{year} " ++
    "relations{edges{relationType(version:2) node{type title{romaji english}}}} " ++
    "recommendations(perPage:6,sort:RATING_DESC){nodes{mediaRecommendation{type title{romaji english}}}}}}";

/// The POST body asking AniList for `name`. `hide_adult` leaves adult titles
/// out (the app's adult-content filter). Null when `out` is too small.
pub fn buildRequest(out: []u8, name: []const u8, hide_adult: bool) ?[]const u8 {
    var w = std.Io.Writer.fixed(out);
    w.writeAll("{\"query\":\"" ++ QUERY ++ "\",\"variables\":{\"s\":\"") catch return null;
    writeJsonEscaped(&w, name) catch return null;
    w.writeAll("\"") catch return null;
    if (hide_adult) w.writeAll(",\"adult\":false") catch return null;
    w.writeAll("}}") catch return null;
    return out[0..w.end];
}

fn writeJsonEscaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r', '\t' => try w.writeAll(" "),
        0...8, 11, 12, 14...31 => {},
        else => try w.writeByte(ch),
    };
}

/// Lowercase letters and digits only: "Beck: Mongolian Chop Squad!" →
/// "beckmongolianchopsquad". Accented Latin letters lose their accents
/// ("Pokémon" = "Pokemon") and "&" reads as "and".
fn normalized(text: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) : (i += 1) {
        const ch = text[i];
        if (std.ascii.isAlphanumeric(ch)) {
            out[n] = std.ascii.toLower(ch);
            n += 1;
        } else if (ch == '&') {
            const word = "and";
            const k = @min(word.len, out.len - n);
            @memcpy(out[n..][0..k], word[0..k]);
            n += k;
        } else if (ch == 0xC3 and i + 1 < text.len) {
            if (latinBase(text[i + 1])) |base| {
                out[n] = base;
                n += 1;
                i += 1;
            } else {
                out[n] = ch;
                n += 1;
            }
        } else if (ch >= 0x80) {
            // Keep other non-ASCII bytes (Japanese titles) as they are.
            out[n] = ch;
            n += 1;
        }
    }
    return out[0..n];
}

/// The plain letter under a Latin-1 accented one (UTF-8 C3 xx), lower-case.
fn latinBase(second: u8) ?u8 {
    const lower = if (second >= 0x80 and second <= 0x9E) second + 0x20 else second;
    return switch (lower) {
        0xA0...0xA5 => 'a',
        0xA7 => 'c',
        0xA8...0xAB => 'e',
        0xAC...0xAF => 'i',
        0xB1 => 'n',
        0xB2...0xB6, 0xB8 => 'o',
        0xB9...0xBC => 'u',
        0xBD, 0xBF => 'y',
        else => null,
    };
}

/// The series name to search for: tags a source adds dropped ("[Official]",
/// "(Colored)", "(2019)") and trailing "Raw", "Official", "Colored",
/// "Webtoon". The name as given when nothing is left.
pub fn lookupName(raw: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var depth: usize = 0;
    for (raw) |ch| {
        switch (ch) {
            '[', '(', '{' => depth += 1,
            ']', ')', '}' => depth -|= 1,
            else => if (depth == 0) {
                if (n == out.len) break;
                // One space between words.
                if (std.ascii.isWhitespace(ch)) {
                    if (n > 0 and out[n - 1] != ' ') {
                        out[n] = ' ';
                        n += 1;
                    }
                } else {
                    out[n] = ch;
                    n += 1;
                }
            },
        }
    }
    var name = std.mem.trim(u8, out[0..n], " -:|");
    const tails = [_][]const u8{ "raw", "official", "colored", "coloured", "webtoon", "manhwa", "manhua" };
    var again = true;
    while (again) {
        again = false;
        for (tails) |t| {
            if (name.len > t.len + 1 and name[name.len - t.len - 1] == ' ' and std.ascii.eqlIgnoreCase(name[name.len - t.len ..], t)) {
                name = std.mem.trim(u8, name[0 .. name.len - t.len], " -:|");
                again = true;
            }
        }
    }
    if (name.len == 0) {
        const k = @min(raw.len, out.len);
        @memcpy(out[0..k], raw[0..k]);
        return std.mem.trim(u8, out[0..k], " ");
    }
    return name;
}

test "Comic info: the name searched for drops the tags sources add" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Solo Leveling", lookupName("Solo Leveling [Official]  (Colored)", &buf));
    try std.testing.expectEqualStrings("Tower of God", lookupName("Tower of God - Webtoon", &buf));
    try std.testing.expectEqualStrings("One Piece", lookupName("One Piece (2019) Colored Official", &buf));
    try std.testing.expectEqualStrings("Spider-Man", lookupName("Spider-Man", &buf));
    try std.testing.expectEqualStrings("(Untitled)", lookupName("(Untitled)", &buf));
}

test "Comic info: names match across accents and ampersands" {
    try std.testing.expect(titleMatches("Pokemon Adventures", "Pok\u{e9}mon Adventures"));
    try std.testing.expect(titleMatches("Batman and Robin", "Batman & Robin"));
    try std.testing.expect(!titleMatches("Batman", "Superman"));
}

/// AniList's answer is the series asked about: one name contains the other
/// once punctuation and case are gone ("Beck" and "BECK: Mongolian Chop
/// Squad"), with at least four characters in common.
pub fn titleMatches(asked: []const u8, candidate: []const u8) bool {
    var a_buf: [256]u8 = undefined;
    var b_buf: [256]u8 = undefined;
    const a = normalized(asked, &a_buf);
    const b = normalized(candidate, &b_buf);
    if (a.len < 4 or b.len < 4) return a.len > 0 and std.mem.eql(u8, a, b);
    return std.mem.indexOf(u8, a, b) != null or std.mem.indexOf(u8, b, a) != null;
}

/// How well a search result's title names the series looked for, as any of
/// `names` (the name read, AniList's title, its other titles): 4 the same
/// name, 3 one name inside the other with at least a third of it
/// ("The Eminence in Shadow: Master of Garden"), 2 at least two thirds of
/// the name's words, 0 another series ("Kage Usagi" for "Kage no
/// Jitsuryokusha ni Naritakute").
pub fn findScore(names: []const []const u8, title: []const u8) u8 {
    var t_buf: [256]u8 = undefined;
    const t = normalized(title, &t_buf);
    if (t.len == 0) return 0;
    var best: u8 = 0;
    for (names) |name| {
        var n_buf: [256]u8 = undefined;
        const n = normalized(name, &n_buf);
        if (n.len == 0) continue;
        if (std.mem.eql(u8, n, t)) return 4;
        const short = @min(n.len, t.len);
        const long = @max(n.len, t.len);
        if (short >= 4 and short * 3 >= long and
            (std.mem.indexOf(u8, n, t) != null or std.mem.indexOf(u8, t, n) != null))
        {
            best = @max(best, 3);
        } else if (mostWordsIn(name, title)) best = @max(best, 2);
    }
    return best;
}

/// At least two of `name`'s words, and two thirds of them, are words of
/// `title`. Words are runs of letters and digits; short ones ("no", "ni")
/// and "the"/"and" do not count.
fn mostWordsIn(name: []const u8, title: []const u8) bool {
    var words: usize = 0;
    var found: usize = 0;
    var it = WordIter{ .text = name };
    while (it.next()) |word| {
        words += 1;
        var in_title = WordIter{ .text = title };
        while (in_title.next()) |other| {
            if (std.ascii.eqlIgnoreCase(word, other)) {
                found += 1;
                break;
            }
        }
    }
    return words >= 2 and found * 3 >= words * 2;
}

const WordIter = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *WordIter) ?[]const u8 {
        while (self.pos < self.text.len) {
            while (self.pos < self.text.len and !std.ascii.isAlphanumeric(self.text[self.pos])) self.pos += 1;
            const start = self.pos;
            while (self.pos < self.text.len and std.ascii.isAlphanumeric(self.text[self.pos])) self.pos += 1;
            const word = self.text[start..self.pos];
            if (word.len < 3 or std.ascii.eqlIgnoreCase(word, "the") or std.ascii.eqlIgnoreCase(word, "and")) continue;
            return word;
        }
        return null;
    }
};

test "Comic info: find results score by how well they name the series" {
    const names = [_][]const u8{ "Kage no Jitsuryokusha ni Naritakute!", "The Eminence in Shadow" };
    try std.testing.expectEqual(@as(u8, 4), findScore(&names, "Kage no Jitsuryokusha ni Naritakute"));
    try std.testing.expectEqual(@as(u8, 4), findScore(&names, "The Eminence in Shadow"));
    try std.testing.expectEqual(@as(u8, 3), findScore(&names, "The Eminence in Shadow: Master of Garden ~Seven Shadows Chronicles~"));
    try std.testing.expectEqual(@as(u8, 3), findScore(&names, "Kage no Jitsuryokusha ni Naritakute! Shadow Gaiden"));
    try std.testing.expectEqual(@as(u8, 0), findScore(&names, "Kage Usagi"));
    try std.testing.expectEqual(@as(u8, 0), findScore(&names, "KAGE NO TSUMI"));
    try std.testing.expectEqual(@as(u8, 0), findScore(&names, "NI IDEA [Espa\u{f1}ol]"));
    try std.testing.expectEqual(@as(u8, 0), findScore(&names, "Kapangyarihan ni Juilo Sandoval"));
    try std.testing.expectEqual(@as(u8, 0), findScore(&names, ""));
    // Same words in another order or with extra ones.
    const solo = [_][]const u8{"Solo Leveling Ragnarok"};
    try std.testing.expectEqual(@as(u8, 2), findScore(&solo, "Ragnarok: Solo Leveling"));
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn int(o: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn obj(o: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn arr(o: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const v = o.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

/// English title when AniList has one, else romaji.
fn bestTitle(media: std.json.ObjectMap) []const u8 {
    const t = obj(media, "title") orelse return "";
    const english = str(t, "english");
    return if (english.len > 0) english else str(t, "romaji");
}

fn copyInto(dest: []u8, src: []const u8) usize {
    var n = @min(dest.len, src.len);
    // Never cut a UTF-8 sequence in half.
    while (n > 0 and n < src.len and (src[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(dest[0..n], src[0..n]);
    return n;
}

fn statusLabel(status: []const u8) []const u8 {
    const map = [_][2][]const u8{
        .{ "FINISHED", "Completed" },
        .{ "RELEASING", "Ongoing" },
        .{ "HIATUS", "On hiatus" },
        .{ "CANCELLED", "Cancelled" },
        .{ "NOT_YET_RELEASED", "Not yet published" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], status)) return m[1];
    return "";
}

fn relationLabel(kind: []const u8) []const u8 {
    const map = [_][2][]const u8{
        .{ "SEQUEL", "Sequel" },
        .{ "PREQUEL", "Prequel" },
        .{ "SIDE_STORY", "Side story" },
        .{ "SPIN_OFF", "Spin-off" },
        .{ "ALTERNATIVE", "Alternative" },
        .{ "ADAPTATION", "Adaptation" },
        .{ "SOURCE", "Source" },
        .{ "PARENT", "Main story" },
        .{ "SUMMARY", "Summary" },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], kind)) return m[1];
    return "";
}

/// Read AniList's answer for `asked`. False when it has no series by that
/// name (no media, or a title that is not the series asked about).
pub fn parse(allocator: std.mem.Allocator, json: []const u8, asked: []const u8, out: *Info) bool {
    out.* = .{};
    const doc = std.json.parseFromSlice(std.json.Value, allocator, json, .{ .ignore_unknown_fields = true }) catch return false;
    defer doc.deinit();
    if (doc.value != .object) return false;
    const data = obj(doc.value.object, "data") orelse return false;
    const media = obj(data, "Media") orelse return false;

    // The answer must be the series asked about, by any of its names.
    var matched = false;
    if (obj(media, "title")) |t| {
        matched = titleMatches(asked, str(t, "english")) or titleMatches(asked, str(t, "romaji"));
    }
    for (arr(media, "synonyms")) |s| {
        if (matched) break;
        if (s == .string) matched = titleMatches(asked, s.string);
    }
    if (!matched) return false;

    out.title_len = copyInto(&out.title, bestTitle(media));
    if (obj(media, "title")) |t| {
        out.addAlias(str(t, "english"));
        out.addAlias(str(t, "romaji"));
    }
    for (arr(media, "synonyms")) |s| if (s == .string) out.addAlias(s.string);
    out.synopsis_len = cleanSynopsis(str(media, "description"), &out.synopsis);
    {
        var w = std.Io.Writer.fixed(&out.genres);
        for (arr(media, "genres"), 0..) |g, i| {
            if (g != .string) continue;
            if (i > 0) w.writeAll(", ") catch break;
            w.writeAll(g.string) catch break;
        }
        out.genres_len = w.end;
    }
    out.status = statusLabel(str(media, "status"));
    if (int(media, "chapters")) |n| if (n > 0) {
        out.chapters = @intCast(@min(n, std.math.maxInt(u32)));
    };
    if (int(media, "volumes")) |n| if (n > 0) {
        out.volumes = @intCast(@min(n, std.math.maxInt(u32)));
    };
    if (int(media, "averageScore")) |n| if (n > 0 and n <= 100) {
        out.score = @intCast(n);
    };
    if (obj(media, "startDate")) |d| if (int(d, "year")) |y| if (y > 0 and y < 10000) {
        out.year = @intCast(y);
    };
    out.url_len = copyInto(&out.url, str(media, "siteUrl"));

    if (obj(media, "relations")) |relations| for (arr(relations, "edges")) |edge| {
        if (out.related_len == MAX_RELATED) break;
        if (edge != .object) continue;
        const label = relationLabel(str(edge.object, "relationType"));
        const node = obj(edge.object, "node") orelse continue;
        const title = bestTitle(node);
        if (label.len == 0 or title.len == 0) continue;
        const r = &out.related[out.related_len];
        r.* = .{};
        r.relation_len = copyInto(&r.relation, label);
        r.title_len = copyInto(&r.title, title);
        r.anime = std.mem.eql(u8, str(node, "type"), "ANIME");
        out.related_len += 1;
    };
    if (obj(media, "recommendations")) |recs| for (arr(recs, "nodes")) |node_value| {
        if (out.recommended_len == MAX_RECOMMENDED) break;
        if (node_value != .object) continue;
        const rec = obj(node_value.object, "mediaRecommendation") orelse continue;
        const title = bestTitle(rec);
        if (title.len == 0) continue;
        const r = &out.recommended[out.recommended_len];
        r.* = .{};
        r.title_len = copyInto(&r.title, title);
        r.anime = std.mem.eql(u8, str(rec, "type"), "ANIME");
        out.recommended_len += 1;
    };
    return true;
}

/// AniList descriptions carry a little HTML even as plain text: line breaks,
/// italics, entities. Keep the words and paragraph breaks.
pub fn cleanSynopsis(raw: []const u8, out: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    var newlines: u8 = 0;
    while (i < raw.len and n < out.len) {
        const ch = raw[i];
        if (ch == '<') {
            const end = std.mem.indexOfScalarPos(u8, raw, i, '>') orelse raw.len;
            const tag = raw[i..@min(end + 1, raw.len)];
            if (std.ascii.startsWithIgnoreCase(tag, "<br")) {
                if (newlines < 2 and n > 0) {
                    out[n] = '\n';
                    n += 1;
                    newlines += 1;
                }
            }
            i = end + 1;
            continue;
        }
        if (ch == '&') {
            const entities = [_][2][]const u8{ .{ "&quot;", "\"" }, .{ "&amp;", "&" }, .{ "&#039;", "'" }, .{ "&apos;", "'" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&mdash;", "\u{2014}" }, .{ "&ndash;", "\u{2013}" }, .{ "&rsquo;", "\u{2019}" }, .{ "&hellip;", "\u{2026}" } };
            var replaced = false;
            for (entities) |e| if (std.mem.startsWith(u8, raw[i..], e[0])) {
                if (n + e[1].len > out.len) return n;
                @memcpy(out[n..][0..e[1].len], e[1]);
                n += e[1].len;
                i += e[0].len;
                replaced = true;
                newlines = 0;
                break;
            };
            if (replaced) continue;
        }
        if (ch == '\r') {
            i += 1;
            continue;
        }
        if (ch == '\n') {
            if (newlines < 2 and n > 0) {
                out[n] = '\n';
                n += 1;
                newlines += 1;
            }
            i += 1;
            continue;
        }
        out[n] = ch;
        n += 1;
        newlines = 0;
        i += 1;
    }
    while (n > 0 and (out[n - 1] == '\n' or out[n - 1] == ' ')) n -= 1;
    // Never end on half a UTF-8 sequence.
    while (n > 0 and (out[n - 1] & 0xC0) == 0x80) {
        var start = n - 1;
        while (start > 0 and (out[start] & 0xC0) == 0x80) start -= 1;
        const need = std.unicode.utf8ByteSequenceLength(out[start]) catch break;
        if (start + need <= n) break;
        n = start;
    }
    return n;
}

/// A series from a manga source (looked up on AniList first); anything else
/// is looked up on ComicVine first when the user has a key.
pub fn mangaRoute(route: []const u8) bool {
    const schemes = [_][]const u8{ "mangadex:", "suwayomi:", "madara:", "themesia:", "heancms:", "weebcentral:" };
    for (schemes) |s| if (std.mem.startsWith(u8, route, s)) return true;
    return std.mem.indexOf(u8, route, "mangadex.org") != null;
}

/// ComicVine's volume search for `name`. The key is part of the address, so
/// the caller sends it with reliable_fetch's `secret_url`.
pub fn buildComicVineUrl(out: []u8, base: []const u8, key: []const u8, name: []const u8) ?[]const u8 {
    var w = std.Io.Writer.fixed(out);
    w.print("{s}/search/?api_key={s}&format=json&resources=volume&limit=10" ++
        "&field_list=name,aliases,start_year,count_of_issues,publisher,deck,description,site_detail_url&query=", .{ base, key }) catch return null;
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            w.writeByte(ch) catch return null;
        } else w.print("%{X:0>2}", .{ch}) catch return null;
    }
    return out[0..w.end];
}

/// ComicVine says the key was not accepted (status_code 100).
pub fn comicVineKeyRejected(json: []const u8) bool {
    return std.mem.indexOf(u8, json, "\"status_code\":100") != null;
}

/// Read ComicVine's volume search for `asked`. The volume whose name is the
/// series asked about wins, the longest-running of equals; false when none
/// of them is.
pub fn parseComicVine(allocator: std.mem.Allocator, json: []const u8, asked: []const u8, out: *Info) bool {
    out.* = .{ .provider = .comicvine };
    const doc = std.json.parseFromSlice(std.json.Value, allocator, json, .{ .ignore_unknown_fields = true }) catch return false;
    defer doc.deinit();
    if (doc.value != .object) return false;
    var best: ?std.json.ObjectMap = null;
    var best_rank: i64 = -1;
    var a_buf: [256]u8 = undefined;
    const asked_norm = normalized(asked, &a_buf);
    for (arr(doc.value.object, "results")) |r| {
        if (r != .object) continue;
        const name = str(r.object, "name");
        var b_buf: [256]u8 = undefined;
        const exact = asked_norm.len > 0 and std.mem.eql(u8, asked_norm, normalized(name, &b_buf));
        if (!exact and !titleMatches(asked, name)) continue;
        const issues = int(r.object, "count_of_issues") orelse 0;
        const rank: i64 = (if (exact) @as(i64, 1) << 40 else 0) + @min(issues, 1 << 30);
        if (rank > best_rank) {
            best_rank = rank;
            best = r.object;
        }
    }
    const v = best orelse return false;
    out.title_len = copyInto(&out.title, str(v, "name"));
    var aliases = std.mem.splitAny(u8, str(v, "aliases"), "\r\n");
    while (aliases.next()) |a| out.addAlias(a);
    const deck = str(v, "deck");
    out.synopsis_len = cleanSynopsis(if (deck.len > 0) deck else str(v, "description"), &out.synopsis);
    if (obj(v, "publisher")) |p| out.publisher_len = copyInto(&out.publisher, str(p, "name"));
    if (int(v, "count_of_issues")) |n| if (n > 0) {
        out.chapters = @intCast(@min(n, std.math.maxInt(u32)));
    };
    const year = std.fmt.parseInt(u16, std.mem.trim(u8, str(v, "start_year"), " "), 10) catch 0;
    if (year > 0) out.year = year;
    out.url_len = copyInto(&out.url, str(v, "site_detail_url"));
    return true;
}

/// "AniList lists 280 chapters; this source has 250." when a finished
/// series has more chapters than this source lists. Null otherwise.
pub fn coverageLine(out: []u8, anilist_chapters: ?u32, finished: bool, source_chapters: usize) ?[]const u8 {
    const total = anilist_chapters orelse return null;
    if (!finished or source_chapters == 0 or source_chapters >= total) return null;
    return std.fmt.bufPrint(out, "AniList lists {d} chapters; this source has {d}.", .{ total, source_chapters }) catch null;
}

test "Comic info: ComicVine's longest-running volume of the name asked about wins" {
    const body =
        \\{"error":"OK","status_code":1,"results":[
        \\{"name":"Saga of the Swamp Thing","start_year":"1982","count_of_issues":64,"publisher":{"name":"DC Comics"}},
        \\{"name":"Saga","aliases":"Saga (Image)\\r\\nSAGA","start_year":"2012","count_of_issues":66,"publisher":{"name":"Image"},"deck":"Star-crossed lovers <i>on the run</i>.","site_detail_url":"https://comicvine.gamespot.com/saga/4050-43494/"},
        \\{"name":"Saga","start_year":"2009","count_of_issues":2,"publisher":{"name":"Other"}}]}
    ;
    var info: Info = .{};
    try std.testing.expect(parseComicVine(std.testing.allocator, body, "Saga", &info));
    try std.testing.expectEqual(Provider.comicvine, info.provider);
    try std.testing.expectEqualStrings("Saga", info.titleSlice());
    try std.testing.expectEqualStrings("Image", info.publisherSlice());
    try std.testing.expectEqualStrings("Star-crossed lovers on the run.", info.synopsisSlice());
    try std.testing.expectEqual(@as(?u32, 66), info.chapters);
    try std.testing.expectEqual(@as(?u16, 2012), info.year);
    // "SAGA" is the title again; only the new name is kept.
    try std.testing.expectEqual(@as(usize, 1), info.aliases_len);
    try std.testing.expectEqualStrings("Saga (Image)", info.aliases[0].titleSlice());
    try std.testing.expect(!parseComicVine(std.testing.allocator, body, "Watchmen", &info));
    try std.testing.expect(comicVineKeyRejected("{\"error\":\"Invalid API Key\",\"status_code\":100}"));
}

test "Comic info: the ComicVine address escapes the name, and manga routes go to AniList" {
    var buf: [512]u8 = undefined;
    const url = buildComicVineUrl(&buf, "https://comicvine.gamespot.com/api", "k", "Batman & Robin").?;
    try std.testing.expect(std.mem.endsWith(u8, url, "&query=Batman%20%26%20Robin"));
    try std.testing.expect(mangaRoute("suwayomi:7#ch=2"));
    try std.testing.expect(mangaRoute("madara:https://x.test/manga/s/"));
    try std.testing.expect(!mangaRoute("https://readallcomics.com/category/batman/"));
}

test "Comic info: the request carries the name and the adult filter" {
    var buf: [2048]u8 = undefined;
    const body = buildRequest(&buf, "Beck \"Mongolian\" Chop", true).?;
    try std.testing.expect(std.mem.indexOf(u8, body, "\"s\":\"Beck \\\"Mongolian\\\" Chop\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"adult\":false") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, buildRequest(&buf, "Beck", false).?, "adult\":false") == null);
}

test "Comic info: a title matches by any of its names, not by chance" {
    try std.testing.expect(titleMatches("Beck", "BECK: Mongolian Chop Squad"));
    try std.testing.expect(titleMatches("Beck - Mongolian Chop Squad", "BECK: Mongolian Chop Squad"));
    try std.testing.expect(!titleMatches("Berserk", "Beck"));
    try std.testing.expect(!titleMatches("One", "One Piece"));
    try std.testing.expect(titleMatches("One", "ONE"));
    try std.testing.expect(!titleMatches("", ""));
}

test "Comic info: AniList's answer becomes the About block" {
    const json =
        \\{"data":{"Media":{"siteUrl":"https://anilist.co/manga/1","title":{"romaji":"BECK","english":null},
        \\"synonyms":["Beck: Mongolian Chop Squad"],"description":"Yukio is bored.<br><br>Then he meets <i>Ryusuke</i> &amp; his dog.<br>",
        \\"genres":["Comedy","Drama","Music"],"status":"FINISHED","chapters":103,"volumes":34,"averageScore":84,"startDate":{"year":1999},
        \\"relations":{"edges":[{"relationType":"ADAPTATION","node":{"type":"ANIME","title":{"romaji":"BECK","english":"Beck: Mongolian Chop Squad"}}},
        \\{"relationType":"CHARACTER","node":{"type":"MANGA","title":{"romaji":"X"}}}]},
        \\"recommendations":{"nodes":[{"mediaRecommendation":{"type":"MANGA","title":{"romaji":"Nodame Cantabile","english":null}}},{"mediaRecommendation":null}]}}}}
    ;
    var info: Info = .{};
    try std.testing.expect(parse(std.testing.allocator, json, "Beck - Mongolian Chop Squad", &info));
    try std.testing.expectEqualStrings("BECK", info.titleSlice());
    try std.testing.expectEqualStrings("Yukio is bored.\n\nThen he meets Ryusuke & his dog.", info.synopsisSlice());
    try std.testing.expectEqualStrings("Comedy, Drama, Music", info.genresSlice());
    try std.testing.expectEqualStrings("Completed", info.status);
    try std.testing.expectEqual(@as(?u32, 103), info.chapters);
    try std.testing.expectEqual(@as(?u8, 84), info.score);
    try std.testing.expectEqual(@as(?u16, 1999), info.year);
    // CHARACTER relations are not stories to read; only the adaptation stays.
    try std.testing.expectEqual(@as(usize, 1), info.related_len);
    try std.testing.expectEqualStrings("Adaptation", info.related[0].relationSlice());
    try std.testing.expect(info.related[0].anime);
    try std.testing.expectEqual(@as(usize, 1), info.recommended_len);
    try std.testing.expectEqualStrings("Nodame Cantabile", info.recommended[0].titleSlice());

    // A different series by a similar name is not shown as this one.
    try std.testing.expect(!parse(std.testing.allocator, json, "Berserk", &info));
    try std.testing.expect(!parse(std.testing.allocator, "{\"data\":{\"Media\":null}}", "Beck", &info));
    try std.testing.expect(!parse(std.testing.allocator, "not json", "Beck", &info));
}

test "Comic info: the synopsis keeps whole characters" {
    var small: [5]u8 = undefined;
    const n = cleanSynopsis("abc\u{2014}def", &small);
    try std.testing.expectEqualStrings("abc", small[0..n]);
}

test "Comic info: a finished series longer than this source says so" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("AniList lists 280 chapters; this source has 250.", coverageLine(&buf, 280, true, 250).?);
    try std.testing.expect(coverageLine(&buf, 280, false, 250) == null);
    try std.testing.expect(coverageLine(&buf, 280, true, 280) == null);
    try std.testing.expect(coverageLine(&buf, null, true, 10) == null);
}
