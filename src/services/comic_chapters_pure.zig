//! Chapter intelligence shared by every comic source: what a release is
//! ("Vol.3 Ch.21.5", "#12", "Annual 1", "Episode 45"), which release of a
//! chapter to read when several scanlation groups posted it, what comes
//! before and after, and which whole chapters a source is missing.
//!
//! Numbers are fixed-point thousandths (21.5 → 21500) so sorting and equality
//! are exact. Nothing here allocates; callers pass the scratch they own.
const std = @import("std");

pub const Kind = enum {
    /// A numbered chapter, issue or episode: part of the reading chain.
    chapter,
    /// Side story, special, omake, bonus: listed, never in the chain.
    extra,
    /// A collected volume, TPB or omnibus. Only chained when a source lists
    /// nothing else.
    volume,
    /// Western annuals sit beside the issue numbering, not inside it.
    annual,
    oneshot,
    /// Hiatus or announcement posts; they hold no story pages.
    notice,
};

pub const Parsed = struct {
    kind: Kind = .chapter,
    /// Thousandths; null when the name carries no usable number.
    number: ?u32 = null,
    volume: ?u32 = null,
};

pub const SCALE: u32 = 1000;
const MAX_WHOLE: u32 = 999_999;

pub fn isWhole(number: u32) bool {
    return number % SCALE == 0;
}

pub fn whole(number: u32) u32 {
    return number / SCALE;
}

/// "21.5" → 21500, "047" → 47000, "3." → 3000. Leading/trailing spaces are
/// allowed; anything else after the number is not. Up to three decimals.
pub fn parseNumber(text: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, text, " \t");
    const read = readNumber(trimmed, 0) orelse return null;
    var end = read.end;
    if (end < trimmed.len and trimmed[end] == '.') end += 1;
    return if (end == trimmed.len) read.value else null;
}

/// Writes "21.5", "47", "3.25" (no trailing zeros).
pub fn formatNumber(out: []u8, number: u32) []const u8 {
    const frac = number % SCALE;
    if (frac == 0) return std.fmt.bufPrint(out, "{d}", .{whole(number)}) catch "";
    var digits: [3]u8 = undefined;
    _ = std.fmt.bufPrint(&digits, "{d:0>3}", .{frac}) catch return "";
    var n: usize = 3;
    while (n > 1 and digits[n - 1] == '0') n -= 1;
    return std.fmt.bufPrint(out, "{d}.{s}", .{ whole(number), digits[0..n] }) catch "";
}

const NumberRead = struct { value: u32, end: usize };

fn readNumber(s: []const u8, start: usize) ?NumberRead {
    var i = start;
    var int: u32 = 0;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        // Leading zeros ("047") do not count towards the size limit.
        if (int == 0 and s[i] == '0') {
            digits += 1;
            continue;
        }
        int = int * 10 + (s[i] - '0');
        if (int > MAX_WHOLE) return null;
        digits += 1;
    }
    if (digits == 0) return null;
    var frac: u32 = 0;
    if (i + 1 < s.len and s[i] == '.' and std.ascii.isDigit(s[i + 1])) {
        i += 1;
        var scale: u32 = 100;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            frac += (s[i] - '0') * scale;
            scale /= 10;
        }
    }
    return .{ .value = int * SCALE + frac, .end = i };
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphabetic(c);
}

/// Case-insensitive `word` at `at`, not glued to letters on its left.
fn wordAt(s: []const u8, at: usize, word: []const u8) bool {
    if (at > 0 and isWordChar(s[at - 1])) return false;
    return at + word.len <= s.len and std.ascii.eqlIgnoreCase(s[at .. at + word.len], word);
}

const Keyword = struct { text: []const u8, separators: bool };

/// Longest first, so "chapter" is tried before "chap", "ch" and "c".
const chapter_keywords = [_]Keyword{
    .{ .text = "chapter", .separators = true },
    .{ .text = "episode", .separators = true },
    .{ .text = "issue", .separators = true },
    .{ .text = "chap", .separators = true },
    .{ .text = "ch", .separators = true },
    .{ .text = "ep", .separators = true },
    .{ .text = "#", .separators = true },
    .{ .text = "c", .separators = false },
};

const volume_keywords = [_]Keyword{
    .{ .text = "volume", .separators = true },
    .{ .text = "vol", .separators = true },
    .{ .text = "tome", .separators = true },
    .{ .text = "v", .separators = false },
};

const KeywordHit = struct { at: usize, value: u32 };

/// First `keyword <sep> number` in `s`. Separators are spaces, '.', ':',
/// '-', '_' and '#' ("Ch.21", "Episode - 4", "Issue #12"); single-letter
/// keywords need the digit right after them ("c021", "v3", "v.3").
fn findKeyword(s: []const u8, keywords: []const Keyword) ?KeywordHit {
    var at: usize = 0;
    while (at < s.len) : (at += 1) {
        for (keywords) |kw| {
            const glued = kw.text[0] == '#';
            if (glued) {
                if (s[at] != '#') continue;
            } else if (!wordAt(s, at, kw.text)) continue;
            var i = at + kw.text.len;
            if (kw.separators) {
                var skipped: usize = 0;
                while (i < s.len and skipped < 4 and std.mem.indexOfScalar(u8, " .:-_#", s[i]) != null) : (i += 1) skipped += 1;
            } else if (i < s.len and s[i] == '.') i += 1;
            const read = readNumber(s, i) orelse continue;
            // "ch21abc" is a word, not a chapter.
            if (read.end < s.len and isWordChar(s[read.end]) and !kw.separators) continue;
            return .{ .at = at, .value = read.value };
        }
    }
    return null;
}

const kind_words = [_]struct { text: []const u8, kind: Kind }{
    .{ .text = "side story", .kind = .extra },
    .{ .text = "special", .kind = .extra },
    .{ .text = "extra", .kind = .extra },
    .{ .text = "omake", .kind = .extra },
    .{ .text = "bonus", .kind = .extra },
    .{ .text = "afterword", .kind = .extra },
    .{ .text = "annual", .kind = .annual },
    .{ .text = "one-shot", .kind = .oneshot },
    .{ .text = "one shot", .kind = .oneshot },
    .{ .text = "oneshot", .kind = .oneshot },
    .{ .text = "hiatus", .kind = .notice },
    .{ .text = "announcement", .kind = .notice },
    .{ .text = "notice", .kind = .notice },
    .{ .text = "tpb", .kind = .volume },
    .{ .text = "trade paperback", .kind = .volume },
    .{ .text = "omnibus", .kind = .volume },
};

const KindHit = struct { at: usize, kind: Kind };

fn findKindWord(s: []const u8) ?KindHit {
    var at: usize = 0;
    while (at < s.len) : (at += 1) {
        for (kind_words) |w| {
            if (!wordAt(s, at, w.text)) continue;
            const end = at + w.text.len;
            if (end < s.len and isWordChar(s[end])) continue;
            return .{ .at = at, .kind = w.kind };
        }
    }
    return null;
}

/// Last number outside (), [] and {}: "Saga 054" → 54, "Batman (2016) 12"
/// → 12. A digit run glued to letters ("x2", "2nd") does not count.
fn lastBareNumber(s: []const u8) ?u32 {
    var depth: usize = 0;
    var found: ?u32 = null;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if ((c == ')' or c == ']' or c == '}') and depth > 0) depth -= 1;
        if (std.ascii.isDigit(c) and (i == 0 or !std.ascii.isAlphanumeric(s[i - 1]))) {
            if (readNumber(s, i)) |read| {
                const glued = read.end < s.len and isWordChar(s[read.end]);
                if (depth == 0 and !glued) found = read.value;
                i = read.end;
                continue;
            }
        }
        i += 1;
    }
    return found;
}

/// Reads a release name as a reader would. Kind words ("Side Story",
/// "Annual") only apply when they come before the chapter number, so a
/// chapter called "Chapter 12: Special Agent" stays chapter 12.
pub fn parseName(name: []const u8) Parsed {
    var out: Parsed = .{};
    const chapter_hit = findKeyword(name, &chapter_keywords);
    if (findKeyword(name, &volume_keywords)) |v| {
        // "Vol. 3 Ch. 21": a chapter keyword may follow; the volume number
        // is never a chapter number.
        out.volume = whole(v.value);
    }
    const kind_hit = findKindWord(name);
    if (kind_hit) |k| {
        if (chapter_hit == null or k.at < chapter_hit.?.at) out.kind = k.kind;
    }
    if (chapter_hit) |c| {
        out.number = c.value;
    } else if (out.volume == null or out.kind != .chapter) {
        out.number = lastBareNumber(name);
    }
    if (out.kind == .chapter and out.number == null and out.volume != null) out.kind = .volume;
    // A collected volume's number is the volume ("Vol. 3 TPB").
    if (out.kind == .volume and out.number == null) if (out.volume) |v| {
        out.number = v * SCALE;
    };
    return out;
}

/// One listed release as the source gave it, already parsed. `group` is the
/// scanlation group, publisher or uploader (empty when the source has none).
pub const Release = struct {
    number: ?u32 = null,
    volume: ?u32 = null,
    kind: Kind = .chapter,
    group: []const u8 = "",
    /// Paid, coin-locked or not yet released on this source.
    locked: bool = false,
};

const ChainContext = struct {
    releases: []const Release,
    kind: Kind,
    preferred_group: []const u8,

    fn rank(self: ChainContext, r: Release) u8 {
        const own = self.preferred_group.len > 0 and std.ascii.eqlIgnoreCase(r.group, self.preferred_group);
        return (if (r.locked) @as(u8, 2) else 0) + (if (own) @as(u8, 0) else 1);
    }

    fn lessThan(self: ChainContext, a: usize, b: usize) bool {
        const ra = self.releases[a];
        const rb = self.releases[b];
        if (ra.number.? != rb.number.?) return ra.number.? < rb.number.?;
        const ka = self.rank(ra);
        const kb = self.rank(rb);
        if (ka != kb) return ka < kb;
        return a < b;
    }
};

/// The reading order: one release per chapter number, ascending. When groups
/// overlap, a readable release beats a locked one, then the group being read
/// (`preferred_group`) wins, then the source's own order. Extras, annuals,
/// notices and unnumbered releases are left out; volumes only stand in when
/// the source lists no chapters at all. Returns indices into `releases`,
/// written into `out` (which needs `releases.len` slots).
pub fn readingChain(releases: []const Release, preferred_group: []const u8, out: []usize) []usize {
    const kind: Kind = for (releases) |r| {
        if (r.kind == .chapter and r.number != null) break .chapter;
    } else .volume;
    var n: usize = 0;
    for (releases, 0..) |r, i| {
        if (r.kind != kind or r.number == null) continue;
        if (n == out.len) break;
        out[n] = i;
        n += 1;
    }
    const ctx: ChainContext = .{ .releases = releases, .kind = kind, .preferred_group = preferred_group };
    std.sort.pdq(usize, out[0..n], ctx, ChainContext.lessThan);
    var kept: usize = 0;
    for (out[0..n]) |idx| {
        if (kept > 0 and releases[out[kept - 1]].number.? == releases[idx].number.?) continue;
        out[kept] = idx;
        kept += 1;
    }
    return out[0..kept];
}

/// Position in the chain of the chapter numbered `number`, if listed.
pub fn chainPosition(releases: []const Release, chain: []const usize, number: u32) ?usize {
    for (chain, 0..) |idx, pos| {
        if (releases[idx].number.? == number) return pos;
    }
    return null;
}

/// The next (or previous) chapter after the one numbered `number`, by number
/// rather than by list position: reading a .5 extra still leads on to the
/// next whole chapter, and switching groups mid-series keeps the place.
pub fn neighbor(releases: []const Release, chain: []const usize, number: u32, forward: bool) ?usize {
    if (forward) {
        for (chain) |idx| if (releases[idx].number.? > number) return idx;
        return null;
    }
    var i = chain.len;
    while (i > 0) {
        i -= 1;
        if (releases[chain[i]].number.? < number) return chain[i];
    }
    return null;
}

/// Whole chapters `from`..`to` (inclusive) that the source does not list.
pub const Gap = struct {
    from: u32,
    to: u32,

    pub fn count(self: Gap) u32 {
        return self.to - self.from + 1;
    }
};

/// Missing whole chapters between listed ones. Fractional chapters (21.5)
/// never open or close a gap: a series with 21, 21.5, 22 is complete, and
/// one with 21, 22.5, 23 is missing only 22. A chain starting after chapter
/// 1 reports the missing start too. Chapter 0 is a prologue, never required.
pub fn gaps(releases: []const Release, chain: []const usize, out: []Gap) []Gap {
    var n: usize = 0;
    var last: ?u32 = null;
    for (chain) |idx| {
        const number = releases[idx].number.?;
        if (!isWhole(number)) continue;
        const w = whole(number);
        const expected = if (last) |l| l + 1 else 1;
        if (w > expected and n < out.len) {
            out[n] = .{ .from = expected, .to = w - 1 };
            n += 1;
        }
        last = if (last) |l| @max(l, w) else w;
    }
    return out[0..n];
}

/// Whole chapters skipped between reading `current` and its next chapter
/// `next` (21 → 24 skips 22–23; 21 → 22.5 skips 22; 21 → 21.5 skips none).
pub fn gapBetween(current: u32, next: u32) ?Gap {
    if (next <= current) return null;
    const from = whole(current) + 1;
    const to_plus = whole(next) + @intFromBool(!isWhole(next));
    if (to_plus <= from) return null;
    return .{ .from = from, .to = to_plus - 1 };
}

test "Browse regression chapter gap between a chapter and the next one read" {
    try std.testing.expectEqual(@as(?Gap, null), gapBetween(21_000, 22_000));
    try std.testing.expectEqual(@as(?Gap, null), gapBetween(21_000, 21_500));
    try std.testing.expectEqual(@as(?Gap, .{ .from = 22, .to = 23 }), gapBetween(21_000, 24_000));
    try std.testing.expectEqual(@as(?Gap, .{ .from = 22, .to = 22 }), gapBetween(21_000, 22_500));
    try std.testing.expectEqual(@as(?Gap, .{ .from = 22, .to = 22 }), gapBetween(21_500, 23_000));
    try std.testing.expectEqual(@as(?Gap, null), gapBetween(5_000, 3_000));
}

/// The chapter (×1000) to look for on other sources from the end of one:
/// the first this source skips before its next chapter, else (caught up) the
/// one after the chapter just read. Null when nothing is missing.
pub fn findTarget(gap: ?Gap, has_next: bool, current: ?u32) ?u32 {
    if (gap) |g| return g.from *| 1000;
    if (has_next) return null;
    const n = current orelse return null;
    return (whole(n) +| 1) *| 1000;
}

test "Browse regression the chapter to find elsewhere from the end of one" {
    try std.testing.expectEqual(@as(?u32, 6000), findTarget(.{ .from = 6, .to = 8 }, true, 5000));
    try std.testing.expectEqual(@as(?u32, null), findTarget(null, true, 5000));
    try std.testing.expectEqual(@as(?u32, 22000), findTarget(null, false, 21500));
    try std.testing.expectEqual(@as(?u32, null), findTarget(null, false, null));
}

/// Chapters missing in total (summed over `found`).
pub fn missingCount(found: []const Gap) u32 {
    var total: u32 = 0;
    for (found) |g| total += g.count();
    return total;
}

/// Highest chapter number in the chain (what "caught up" and "N behind"
/// compare against).
pub fn latest(releases: []const Release, chain: []const usize) ?u32 {
    if (chain.len == 0) return null;
    return releases[chain[chain.len - 1]].number;
}

/// The chain's chapter numbers, in reading order, as little-endian u32s: what
/// the library keeps per series to count chapters newer than the last read.
/// Unnumbered chain entries are left out. Returns the bytes written.
pub fn encodeChainNumbers(releases: []const Release, chain: []const usize, out: []u8) []u8 {
    var n: usize = 0;
    for (chain) |i| {
        const number = releases[i].number orelse continue;
        if (n + 4 > out.len) break;
        std.mem.writeInt(u32, out[n..][0..4], number, .little);
        n += 4;
    }
    return out[0..n];
}

/// Chapters in `encoded` (encodeChainNumbers) numbered after `number`.
pub fn countAfter(encoded: []const u8, number: u32) u32 {
    var count: u32 = 0;
    var i: usize = 0;
    while (i + 4 <= encoded.len) : (i += 4) {
        if (std.mem.readInt(u32, encoded[i..][0..4], .little) > number) count += 1;
    }
    return count;
}

test "Browse regression chapters newer than the last read are counted from the saved chain" {
    const releases = [_]Release{
        .{ .number = 1000 }, .{ .number = 2000 }, .{ .number = 2500 }, .{ .number = null }, .{ .number = 4000 },
    };
    const chain = [_]usize{ 0, 1, 2, 3, 4 };
    var buf: [64]u8 = undefined;
    const encoded = encodeChainNumbers(&releases, &chain, &buf);
    try std.testing.expectEqual(@as(usize, 16), encoded.len);
    try std.testing.expectEqual(@as(u32, 2), countAfter(encoded, 2000));
    try std.testing.expectEqual(@as(u32, 0), countAfter(encoded, 4000));
    try std.testing.expectEqual(@as(u32, 4), countAfter(encoded, 0));
    // A short buffer keeps whole numbers only.
    var small: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), encodeChainNumbers(&releases, &chain, &small).len);
}

/// "Vol 5 · Ch 47", "Ch 21.5", "Annual 1", "Vol 3" for headers and lists.
pub fn label(out: []u8, parsed: Parsed) []const u8 {
    var w = std.Io.Writer.fixed(out);
    var num_buf: [24]u8 = undefined;
    const prefix: []const u8 = switch (parsed.kind) {
        .chapter => "Ch ",
        .extra => "Extra ",
        .annual => "Annual ",
        .oneshot => "One-shot",
        .notice => "Notice",
        .volume => "Vol ",
    };
    if (parsed.kind != .volume) if (parsed.volume) |v| {
        w.print("Vol {d} · ", .{v}) catch return w.buffered();
    };
    w.writeAll(prefix) catch return w.buffered();
    if (parsed.kind == .oneshot or parsed.kind == .notice) return w.buffered();
    if (parsed.number) |num| w.writeAll(formatNumber(&num_buf, num)) catch {};
    return std.mem.trimEnd(u8, w.buffered(), " ");
}

// ─── chapter routes ───────────────────────────────────────────────────────
//
// A source whose series page lists its chapters (Madara, MangaThemesia,
// Suwayomi) opens one chapter with `<series route>#ch=<chapter key>`. The
// bare series route is the first chapter of the reading chain, so a card, a
// Continue row and "previous" from chapter 2 all resume the same chapter.

pub const CHAPTER_MARK = "#ch=";

pub const ChapterRoute = struct { series: []const u8, chapter: ?[]const u8 };

pub fn splitRoute(route: []const u8) ChapterRoute {
    const at = std.mem.indexOf(u8, route, CHAPTER_MARK) orelse return .{ .series = route, .chapter = null };
    const key = route[at + CHAPTER_MARK.len ..];
    return .{ .series = route[0..at], .chapter = if (key.len > 0) key else null };
}

pub fn buildRoute(out: []u8, series: []const u8, chapter: ?[]const u8) ?[]const u8 {
    const key = chapter orelse return if (series.len <= out.len) blk: {
        @memcpy(out[0..series.len], series);
        break :blk out[0..series.len];
    } else null;
    return std.fmt.bufPrint(out, "{s}" ++ CHAPTER_MARK ++ "{s}", .{ series, key }) catch null;
}

/// The stable part of a chapter link: its path on the site ("/manga/x/ch-3/"),
/// so routes stay short and survive a mirror's change of host. Links that are
/// already relative are kept as they are.
pub fn chapterKey(url: []const u8) []const u8 {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return url;
    const after = url[scheme + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse return "/";
    return after[slash..];
}

// ─── tests ────────────────────────────────────────────────────────────────

test "chapter routes keep the series and a short, host-free chapter key" {
    const r = splitRoute("madara:https://site.test/manga/x/#ch=/manga/x/chapter-3/");
    try t.expectEqualStrings("madara:https://site.test/manga/x/", r.series);
    try t.expectEqualStrings("/manga/x/chapter-3/", r.chapter.?);
    const bare = splitRoute("madara:https://site.test/manga/x/");
    try t.expectEqualStrings("madara:https://site.test/manga/x/", bare.series);
    try t.expect(bare.chapter == null);
    try t.expect(splitRoute("suwayomi:12#ch=").chapter == null);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("suwayomi:12#ch=4", buildRoute(&buf, "suwayomi:12", "4").?);
    try t.expectEqualStrings("suwayomi:12", buildRoute(&buf, "suwayomi:12", null).?);
    var tiny: [8]u8 = undefined;
    try t.expect(buildRoute(&tiny, "suwayomi:12", "4") == null);
    try t.expectEqualStrings("/manga/x/chapter-3/", chapterKey("https://site.test/manga/x/chapter-3/"));
    try t.expectEqualStrings("/", chapterKey("https://site.test"));
    try t.expectEqualStrings("chapter-3/", chapterKey("chapter-3/"));
}

const t = std.testing;

fn expectParsed(name: []const u8, kind: Kind, number: ?u32, volume: ?u32) !void {
    const p = parseName(name);
    t.expectEqual(kind, p.kind) catch |e| {
        std.debug.print("\"{s}\": kind {t}\n", .{ name, p.kind });
        return e;
    };
    t.expectEqual(number, p.number) catch |e| {
        std.debug.print("\"{s}\": number {?d}\n", .{ name, p.number });
        return e;
    };
    try t.expectEqual(volume, p.volume);
}

test "release names from manga, manhwa and western sources read like a reader would" {
    try expectParsed("Vol.3 Ch.21.5", .chapter, 21500, 3);
    try expectParsed("Chapter 47", .chapter, 47000, null);
    try expectParsed("chapter 10: The 2nd Coming", .chapter, 10000, null);
    try expectParsed("Ch. 001", .chapter, 1000, null);
    try expectParsed("c021", .chapter, 21000, null);
    try expectParsed("Episode 45", .chapter, 45000, null);
    try expectParsed("Ep. 7 - Night Market", .chapter, 7000, null);
    try expectParsed("Batman (2016) #12", .chapter, 12000, null);
    try expectParsed("Saga 054", .chapter, 54000, null);
    try expectParsed("Issue #3", .chapter, 3000, null);
    try expectParsed("Volume 2 Chapter 9", .chapter, 9000, 2);
    try expectParsed("Chapter 12: Special Agent", .chapter, 12000, null);
    try expectParsed("Much Ado 4", .chapter, 4000, null);
    try expectParsed("21.5", .chapter, 21500, null);
}

test "extras, annuals, volumes and notices stay out of the issue numbering" {
    try expectParsed("Batman Annual #1", .annual, 1000, null);
    try expectParsed("Annual 2", .annual, 2000, null);
    try expectParsed("Side Story 3", .extra, 3000, null);
    try expectParsed("Special Chapter 5", .extra, 5000, null);
    try expectParsed("Oneshot", .oneshot, null, null);
    try expectParsed("Hiatus Announcement", .notice, null, null);
    try expectParsed("Batman Vol. 3 TPB", .volume, 3000, 3);
    try expectParsed("Vol. 4", .volume, 4000, 4);
    try expectParsed("Omnibus 2", .volume, 2000, null);
}

test "chapter numbers parse and print exactly" {
    try t.expectEqual(@as(?u32, 21500), parseNumber("21.5"));
    try t.expectEqual(@as(?u32, 47000), parseNumber(" 047 "));
    try t.expectEqual(@as(?u32, 3250), parseNumber("3.25"));
    try t.expectEqual(@as(?u32, 3000), parseNumber("3."));
    try t.expectEqual(@as(?u32, null), parseNumber("3a"));
    try t.expectEqual(@as(?u32, null), parseNumber(""));
    try t.expectEqual(@as(?u32, null), parseNumber("99999999"));
    var buf: [24]u8 = undefined;
    try t.expectEqualStrings("21.5", formatNumber(&buf, 21500));
    try t.expectEqualStrings("47", formatNumber(&buf, 47000));
    try t.expectEqualStrings("3.25", formatNumber(&buf, 3250));
    try t.expectEqualStrings("Vol 5 · Ch 47", label(&buf, .{ .number = 47000, .volume = 5 }));
    try t.expectEqualStrings("Annual 1", label(&buf, .{ .kind = .annual, .number = 1000 }));
    try t.expectEqualStrings("Vol 3", label(&buf, .{ .kind = .volume, .number = 3000, .volume = 3 }));
}

test "one release per chapter: readable first, then the group being read" {
    const releases = [_]Release{
        .{ .number = 2000, .group = "Alpha" },
        .{ .number = 1000, .group = "Beta" },
        .{ .number = 1000, .group = "Alpha" },
        .{ .number = 3000, .group = "Alpha", .locked = true },
        .{ .number = 3000, .group = "Beta" },
        .{ .number = 1500, .kind = .extra, .group = "Alpha" },
        .{ .number = null, .group = "Alpha" },
        .{ .number = 1000, .kind = .annual },
    };
    var scratch: [releases.len]usize = undefined;
    const chain = readingChain(&releases, "alpha", &scratch);
    try t.expectEqualSlices(usize, &.{ 2, 0, 4 }, chain);
    // No preference: the source's own order breaks ties.
    const plain = readingChain(&releases, "", &scratch);
    try t.expectEqualSlices(usize, &.{ 1, 0, 4 }, plain);
}

test "next and previous follow chapter numbers, across extras and groups" {
    const releases = [_]Release{
        .{ .number = 20000 },
        .{ .number = 21000 },
        .{ .number = 21500 },
        .{ .number = 22000 },
        .{ .number = 21000, .group = "Other" },
    };
    var scratch: [releases.len]usize = undefined;
    const chain = readingChain(&releases, "", &scratch);
    try t.expectEqual(@as(?usize, 2), neighbor(&releases, chain, 21000, true));
    try t.expectEqual(@as(?usize, 3), neighbor(&releases, chain, 21500, true));
    try t.expectEqual(@as(?usize, 1), neighbor(&releases, chain, 21500, false));
    // Reading a release this source does not list still finds its place.
    try t.expectEqual(@as(?usize, 3), neighbor(&releases, chain, 21700, true));
    try t.expectEqual(@as(?usize, null), neighbor(&releases, chain, 22000, true));
    try t.expectEqual(@as(?usize, null), neighbor(&releases, chain, 20000, false));
    try t.expectEqual(@as(?usize, 3), chainPosition(&releases, chain, 22000));
    try t.expectEqual(@as(?u32, 22000), latest(&releases, chain));
}

test "gaps count only whole chapters and never .5 extras" {
    const releases = [_]Release{
        .{ .number = 3000 },
        .{ .number = 4000 },
        .{ .number = 4500 },
        .{ .number = 5000 },
        .{ .number = 8000 },
        .{ .number = 9500 },
        .{ .number = 10000 },
        .{ .number = 0 },
    };
    var scratch: [releases.len]usize = undefined;
    const chain = readingChain(&releases, "", &scratch);
    var found: [8]Gap = undefined;
    const g = gaps(&releases, chain, &found);
    try t.expectEqual(@as(usize, 3), g.len);
    try t.expectEqual(Gap{ .from = 1, .to = 2 }, g[0]);
    try t.expectEqual(Gap{ .from = 6, .to = 7 }, g[1]);
    try t.expectEqual(Gap{ .from = 9, .to = 9 }, g[2]);
    try t.expectEqual(@as(u32, 5), missingCount(g));

    const complete = [_]Release{ .{ .number = 1000 }, .{ .number = 1500 }, .{ .number = 2000 } };
    const chain2 = readingChain(&complete, "", &scratch);
    try t.expectEqual(@as(usize, 0), gaps(&complete, chain2, &found).len);
}

test "a source that lists only volumes reads volume to volume" {
    const releases = [_]Release{
        .{ .number = 2000, .kind = .volume, .volume = 2 },
        .{ .number = 1000, .kind = .volume, .volume = 1 },
        .{ .number = 1000, .kind = .extra },
    };
    var scratch: [releases.len]usize = undefined;
    const chain = readingChain(&releases, "", &scratch);
    try t.expectEqualSlices(usize, &.{ 1, 0 }, chain);
}

/// `text` trimmed, with each run of spaces, tabs and line breaks made one
/// space. Cut at `out`'s length, never inside a UTF-8 character.
pub fn collapseSpace(text: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var gap = false;
    const src = std.mem.trim(u8, text, " \t\r\n");
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            gap = true;
            i += 1;
            continue;
        }
        // A whole character, or nothing: never half of one.
        const len: usize = if (ch < 0x80) 1 else std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const end = @min(i + len, src.len);
        const need = (end - i) + @as(usize, if (gap) 1 else 0);
        if (n + need > out.len) break;
        if (gap) {
            out[n] = ' ';
            n += 1;
            gap = false;
        }
        @memcpy(out[n..][0 .. end - i], src[i..end]);
        n += end - i;
        i = end;
    }
    return out[0..n];
}

test "collapseSpace: a scraped name's layout becomes single spaces" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Chapter 1", collapseSpace("\n  Chapter\t\t\t\t\t\t\t1 \n", &buf));
    try std.testing.expectEqualStrings("Vol. 2 Ch. 10", collapseSpace("Vol. 2 Ch. 10", &buf));
    try std.testing.expectEqualStrings("", collapseSpace(" \t ", &buf));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("ab", collapseSpace("ab\u{e9}", &small[0..3].*));
}
