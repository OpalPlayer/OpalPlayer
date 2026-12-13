//! Helper tool registry: which external programs Opal uses, where each one may
//! live, how its version is read and what a managed install fetches. Pure: no
//! io, no state. tools.zig resolves against the real machine and
//! services/tool_install.zig runs the installs.
//!
//! One registry replaces the per-feature resolvers, which each carried their
//! own list of POSIX-only paths: on Windows ffmpeg and gallery-dl were never
//! found, even when installed.

const std = @import("std");

pub const Id = enum(u8) { ytdlp, deno, ffmpeg, gallery_dl, java, python };
pub const all = [_]Id{ .ytdlp, .deno, .ffmpeg, .gallery_dl, .java, .python };

pub const Os = enum { windows, macos, linux };
pub const Arch = enum { x86_64, aarch64, other };

/// Where a resolved tool came from, in resolution order.
pub const Source = enum(u8) {
    missing,
    /// A path the user set in Settings › Tools.
    custom,
    /// Installed by Opal under its config directory.
    managed,
    /// Shipped beside the Opal executable.
    bundled,
    /// A system install: a known absolute location or a PATH entry.
    system,
};

pub fn sourceLabel(source: Source) []const u8 {
    return switch (source) {
        .missing => "Not installed",
        .custom => "Custom path",
        .managed => "Installed by Opal",
        .bundled => "Included with Opal",
        .system => "System install",
    };
}

pub const Spec = struct {
    /// Stable id used by the API and the custom-path file.
    slug: []const u8,
    name: []const u8,
    purpose: []const u8,
    /// Executable name without a Windows extension.
    exe: []const u8,
    /// Second accepted name (python3 / python).
    exe_alt: []const u8 = "",
    version_args: []const []const u8,
};

pub fn spec(id: Id) Spec {
    return switch (id) {
        .ytdlp => .{
            .slug = "yt-dlp",
            .name = "yt-dlp",
            .purpose = "Plays and downloads YouTube and other web video",
            .exe = "yt-dlp",
            .version_args = &.{"--version"},
        },
        .deno => .{
            .slug = "deno",
            .name = "Deno",
            .purpose = "JavaScript runtime yt-dlp needs for YouTube",
            .exe = "deno",
            .version_args = &.{"--version"},
        },
        .ffmpeg => .{
            .slug = "ffmpeg",
            .name = "FFmpeg",
            .purpose = "Clips, thumbnails, recording, transcoding and voice capture",
            .exe = "ffmpeg",
            .version_args = &.{"-version"},
        },
        .gallery_dl => .{
            .slug = "gallery-dl",
            .name = "gallery-dl",
            .purpose = "Downloads image galleries and wallpaper sources",
            .exe = "gallery-dl",
            .version_args = &.{"--version"},
        },
        .java => .{
            .slug = "java",
            .name = "Java runtime",
            .purpose = "Runs the Suwayomi manga server (Mihon extensions)",
            .exe = "java",
            .version_args = &.{"--version"},
        },
        .python => .{
            .slug = "python",
            .name = "Python",
            .purpose = "Torrent search engines, Jackett and gallery-dl",
            .exe = "python3",
            .exe_alt = "python",
            .version_args = &.{"--version"},
        },
    };
}

pub fn fromSlug(slug: []const u8) ?Id {
    for (all) |id| if (std.mem.eql(u8, spec(id).slug, slug)) return id;
    return null;
}

/// Suwayomi 2.x needs Java 21 or newer; an older runtime starts and then exits.
pub const min_java_major: u32 = 21;

// ── Locations ──

/// Path of the managed copy, relative to Opal's config directory. Empty when
/// Opal never installs this tool itself.
pub fn managedRel(id: Id, os: Os) []const u8 {
    const win = os == .windows;
    return switch (id) {
        .ytdlp => if (win) "bin/yt-dlp.exe" else "bin/yt-dlp",
        .deno => if (win) "bin/deno.exe" else "bin/deno",
        .ffmpeg => "",
        // gallery-dl lives in Opal's Python environment.
        .gallery_dl => if (win) "venv/Scripts/gallery-dl.exe" else "venv/bin/gallery-dl",
        .java => switch (os) {
            .windows => java_root ++ "/bin/java.exe",
            // Temurin's macOS archive is an app-style bundle.
            .macos => java_root ++ "/Contents/Home/bin/java",
            .linux => java_root ++ "/bin/java",
        },
        .python => if (win) "venv/Scripts/python.exe" else "venv/bin/python3",
    };
}

/// Directory of the managed Java runtime, relative to the config directory.
pub const java_root = "tools/jre";

/// Path of the java launcher inside an extracted runtime directory.
pub fn javaRelInRoot(os: Os) []const u8 {
    return managedRel(.java, os)[java_root.len + 1 ..];
}

/// Earlier private install locations that are still honoured.
pub fn legacyManagedRel(id: Id, os: Os, index: usize) ?[]const u8 {
    if (id != .gallery_dl) return null;
    const list: []const []const u8 = if (os == .windows)
        &.{"tools/gallery-dl/Scripts/gallery-dl.exe"}
    else
        &.{"tools/gallery-dl/bin/gallery-dl"};
    return if (index < list.len) list[index] else null;
}

/// File name looked for beside the Opal executable. Empty when the tool is
/// never shipped with Opal.
pub fn bundledName(id: Id, os: Os) []const u8 {
    return switch (id) {
        .ffmpeg => if (os == .windows) "ffmpeg.exe" else "ffmpeg",
        else => "",
    };
}

/// Install prefixes a desktop-launched POSIX app must probe directly: a GUI
/// process inherits a short PATH without Homebrew or MacPorts.
const posix_prefixes = [_][]const u8{
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/opt/local/bin",
    "/usr/bin",
    "/snap/bin",
};

/// Homebrew's OpenJDK is keg-only, and macOS's /usr/bin/java is a stub that
/// fails without a JDK, so the keg paths come first.
const java_kegs = [_][]const u8{
    "/opt/homebrew/opt/openjdk/bin/java",
    "/usr/local/opt/openjdk/bin/java",
};

/// The `index`-th absolute system location for `id`, or null past the end.
/// Windows has none: system installs there are found on PATH.
pub fn systemCandidate(id: Id, os: Os, index: usize, buf: []u8) ?[]const u8 {
    if (os == .windows) return null;
    var i = index;
    if (id == .java) {
        if (i < java_kegs.len) return java_kegs[i];
        i -= java_kegs.len;
    }
    const s = spec(id);
    const names: usize = if (s.exe_alt.len > 0) 2 else 1;
    if (i >= posix_prefixes.len * names) return null;
    const name = if (i % names == 0) s.exe else s.exe_alt;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ posix_prefixes[i / names], name }) catch null;
}

/// Executable file name for this platform.
pub fn exeFileName(buf: []u8, name: []const u8, os: Os) ?[]const u8 {
    if (name.len == 0) return null;
    if (os == .windows) return std.fmt.bufPrint(buf, "{s}.exe", .{name}) catch null;
    return std.fmt.bufPrint(buf, "{s}", .{name}) catch null;
}

/// First PATH entry that holds one of `names`. `exists` is the only io. The
/// result is joined with '/', which every platform accepts and which the
/// sibling lookups (ffprobe beside ffmpeg) split on.
pub fn findOnPath(
    path_env: []const u8,
    names: []const []const u8,
    os: Os,
    ctx: ?*anyopaque,
    exists: *const fn (ctx: ?*anyopaque, path: []const u8) bool,
    out: []u8,
) ?[]const u8 {
    var it = std.mem.splitScalar(u8, path_env, if (os == .windows) ';' else ':');
    while (it.next()) |raw| {
        const dir = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\""), "/\\");
        if (dir.len == 0) continue;
        // A relative entry would resolve against whatever the working
        // directory happens to be.
        if (!isAbsolute(dir, os)) continue;
        for (names) |name| {
            var name_buf: [96]u8 = undefined;
            const file = exeFileName(&name_buf, name, os) orelse continue;
            const candidate = std.fmt.bufPrint(out, "{s}/{s}", .{ dir, file }) catch continue;
            if (exists(ctx, candidate)) return candidate;
        }
    }
    return null;
}

fn isAbsolute(path: []const u8, os: Os) bool {
    if (os != .windows) return path.len > 0 and path[0] == '/';
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
    return std.mem.startsWith(u8, path, "\\\\");
}

/// A sibling program in the same directory: ffprobe beside ffmpeg. Keeps the
/// Windows extension of `tool_path`. A bare name maps to a bare name.
pub fn sibling(tool_path: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    const slash = std.mem.lastIndexOfAny(u8, tool_path, "/\\");
    const dir = if (slash) |i| tool_path[0 .. i + 1] else "";
    const ext = if (std.ascii.endsWithIgnoreCase(tool_path, ".exe")) ".exe" else "";
    return std.fmt.bufPrint(out, "{s}{s}{s}", .{ dir, name, ext }) catch null;
}

// ── Versions ──

fn firstLine(output: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return trimmed[0..end];
}

fn tokenAfter(line: []const u8, prefix: []const u8) []const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, prefix)) return "";
    const rest = line[prefix.len..];
    const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    return rest[0..end];
}

/// The version a tool printed, or "" when the output is not that tool's. An
/// empty result means the program ran but is not usable.
pub fn parseVersion(id: Id, output: []const u8) []const u8 {
    const line = firstLine(output);
    const version = switch (id) {
        .ytdlp, .gallery_dl => line,
        .deno => tokenAfter(line, "deno "),
        .ffmpeg => tokenAfter(line, "ffmpeg version "),
        .python => tokenAfter(line, "Python "),
        .java => javaVersion(line),
    };
    if (version.len == 0 or version.len > 48) return "";
    for (version) |ch| if (ch < 0x21 or ch > 0x7e) return "";
    return version;
}

/// `openjdk 21.0.5 2024-10-15 LTS`, `java 21.0.1 2023-10-17`, or the older
/// `openjdk version "21.0.5"`.
fn javaVersion(line: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t");
    _ = it.next() orelse return "";
    var token = it.next() orelse return "";
    if (std.mem.eql(u8, token, "version")) token = it.next() orelse return "";
    return std.mem.trim(u8, token, "\"");
}

/// Leading number of a Java version: 21 for "21.0.5", 1 for the legacy "1.8.0".
pub fn javaMajor(version: []const u8) ?u32 {
    var end: usize = 0;
    while (end < version.len and std.ascii.isDigit(version[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, version[0..end], 10) catch null;
}

/// Whether a resolved tool with this version can do its job.
pub fn versionUsable(id: Id, version: []const u8) bool {
    if (version.len == 0) return false;
    if (id != .java) return true;
    const major = javaMajor(version) orelse return false;
    return major >= min_java_major;
}

// ── Managed installs ──

/// First 64-character hex run in a checksum file. Covers both `<hex>  name`
/// and the PowerShell `Hash : <HEX>` listing Deno publishes for Windows.
pub fn firstSha256Hex(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) {
        if (!std.ascii.isHex(text[i])) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < text.len and std.ascii.isHex(text[end])) end += 1;
        if (end - i == 64) return text[i..end];
        i = end;
    }
    return null;
}

pub const deno_release_base = "https://github.com/denoland/deno/releases/latest/download/";

/// Deno release archive for this platform. Each holds one executable.
pub fn denoAsset(os: Os, arch: Arch) ?[]const u8 {
    return switch (os) {
        .windows => switch (arch) {
            .x86_64 => "deno-x86_64-pc-windows-msvc.zip",
            .aarch64 => "deno-aarch64-pc-windows-msvc.zip",
            .other => null,
        },
        .macos => switch (arch) {
            .x86_64 => "deno-x86_64-apple-darwin.zip",
            .aarch64 => "deno-aarch64-apple-darwin.zip",
            .other => null,
        },
        .linux => switch (arch) {
            .x86_64 => "deno-x86_64-unknown-linux-gnu.zip",
            .aarch64 => "deno-aarch64-unknown-linux-gnu.zip",
            .other => null,
        },
    };
}

pub const ArchiveKind = enum { zip, tar_gz };

pub const ArchivePin = struct {
    url: []const u8,
    kind: ArchiveKind,
    size: u64,
    sha256: []const u8,
};

/// Eclipse Temurin 21 JRE, pinned by size and SHA-256 (values from the
/// Adoptium release API). A version bump ships with Opal.
pub const jre_version = "21.0.13.1+2";
const jre_base = "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jre_";

pub fn jrePin(os: Os, arch: Arch) ?ArchivePin {
    return switch (os) {
        .windows => switch (arch) {
            .x86_64 => .{ .url = jre_base ++ "x64_windows_hotspot_21.0.13.1_2.zip", .kind = .zip, .size = 49_108_427, .sha256 = "e15ee1e54a5a3b38027a09cedfa87bc3348d7dd3ce50866dd3d9671d7fffc6c1" },
            else => null,
        },
        .macos => switch (arch) {
            .x86_64 => .{ .url = jre_base ++ "x64_mac_hotspot_21.0.13.1_2.tar.gz", .kind = .tar_gz, .size = 41_907_486, .sha256 = "10cee6ba4cd83fd4613a3f0bb3ef9dddd68c68d5f3ccfcc7e456707c9e1eafe0" },
            .aarch64 => .{ .url = jre_base ++ "aarch64_mac_hotspot_21.0.13.1_2.tar.gz", .kind = .tar_gz, .size = 47_946_379, .sha256 = "848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260" },
            .other => null,
        },
        .linux => switch (arch) {
            .x86_64 => .{ .url = jre_base ++ "x64_linux_hotspot_21.0.13.1_2.tar.gz", .kind = .tar_gz, .size = 52_190_567, .sha256 = "18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0" },
            .aarch64 => .{ .url = jre_base ++ "aarch64_linux_hotspot_21.0.13.1_2.tar.gz", .kind = .tar_gz, .size = 51_283_573, .sha256 = "52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72" },
            .other => null,
        },
    };
}

/// How Opal can put this tool on the machine.
pub const InstallMethod = enum {
    /// Nothing Opal can do; `installHint` says what the user can.
    none,
    /// yt-dlp's own checksum-verified updater.
    self_managed,
    /// A verified download into the config directory.
    download,
    /// A package in Opal's Python environment.
    python_package,
    /// Opal's Python environment itself.
    python_environment,
};

pub fn installMethod(id: Id, os: Os, arch: Arch) InstallMethod {
    return switch (id) {
        .ytdlp => .self_managed,
        .deno => if (denoAsset(os, arch) != null) .download else .none,
        .ffmpeg => .none,
        .gallery_dl => .python_package,
        .java => if (jrePin(os, arch) != null) .download else .none,
        // POSIX systems ship or package Python; only Windows lacks one.
        .python => if (os == .windows) .python_environment else .none,
    };
}

/// What to tell the user when Opal cannot install the tool itself.
pub fn installHint(id: Id, os: Os) []const u8 {
    return switch (id) {
        .ffmpeg => switch (os) {
            .windows => "Included with Opal's Windows releases. For a development build: winget install Gyan.FFmpeg",
            .macos => "Install with Homebrew: brew install ffmpeg",
            .linux => "Install ffmpeg with your package manager, for example: sudo apt install ffmpeg",
        },
        .python => switch (os) {
            .windows => "Install Python from python.org (the Microsoft Store alias on PATH is not a real interpreter)",
            .macos => "Install with Homebrew: brew install python",
            .linux => "Install python3 with your package manager",
        },
        .java => switch (os) {
            .windows => "Install a Java 21 runtime, for example: winget install EclipseAdoptium.Temurin.21.JRE",
            .macos => "Install a Java 21 runtime, for example: brew install openjdk",
            .linux => "Install a Java 21 runtime with your package manager, for example: sudo apt install openjdk-21-jre",
        },
        .deno => "Install Deno from deno.com, or install Node.js",
        .ytdlp, .gallery_dl => "",
    };
}

/// One `slug<TAB>path` line per custom path. Returns the path for `slug`.
pub fn customPathFor(file: []const u8, slug: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, file, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        if (!std.mem.eql(u8, line[0..tab], slug)) continue;
        const path = std.mem.trim(u8, line[tab + 1 ..], " \t");
        return if (path.len > 0) path else null;
    }
    return null;
}

/// A custom path is an absolute path with no control characters.
pub fn validCustomPath(path: []const u8, os: Os) bool {
    if (path.len == 0 or path.len > 480) return false;
    for (path) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return isAbsolute(path, os);
}

// ── Tests ──

const testing = std.testing;

const FakeFs = struct {
    present: []const []const u8,
    fn exists(ctx: ?*anyopaque, path: []const u8) bool {
        const self: *const FakeFs = @ptrCast(@alignCast(ctx.?));
        for (self.present) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

test "every tool has a unique slug and a version probe" {
    for (all, 0..) |id, i| {
        const s = spec(id);
        try testing.expect(s.slug.len > 0 and s.name.len > 0 and s.purpose.len > 0);
        try testing.expect(s.version_args.len > 0);
        try testing.expectEqual(@as(?Id, id), fromSlug(s.slug));
        for (all[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, s.slug, spec(other).slug));
    }
    try testing.expectEqual(@as(?Id, null), fromSlug("nope"));
}

test "PATH search: Windows separators, quotes, .exe and relative entries" {
    var fs: FakeFs = .{ .present = &.{ "C:\\Tools\\ff/ffmpeg.exe", "D:\\py/python.exe" } };
    var out: [256]u8 = undefined;
    const path = "bin;\"C:\\Tools\\ff\\\";;C:\\Windows";
    try testing.expectEqualStrings("C:\\Tools\\ff/ffmpeg.exe", findOnPath(path, &.{"ffmpeg"}, .windows, &fs, FakeFs.exists, &out).?);
    try testing.expectEqual(@as(?[]const u8, null), findOnPath(path, &.{"deno"}, .windows, &fs, FakeFs.exists, &out));
    // The second accepted name is tried in each directory.
    try testing.expectEqualStrings("D:\\py/python.exe", findOnPath("D:\\py", &.{ "python3", "python" }, .windows, &fs, FakeFs.exists, &out).?);
    // A relative entry is never trusted, even when the file is there.
    var rel: FakeFs = .{ .present = &.{"bin/ffmpeg.exe"} };
    try testing.expectEqual(@as(?[]const u8, null), findOnPath("bin", &.{"ffmpeg"}, .windows, &rel, FakeFs.exists, &out));
}

test "PATH search: POSIX order and trailing slashes" {
    var fs: FakeFs = .{ .present = &.{ "/usr/bin/ffmpeg", "/home/u/.local/bin/ffmpeg" } };
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("/home/u/.local/bin/ffmpeg", findOnPath("/nope:/home/u/.local/bin/:/usr/bin", &.{"ffmpeg"}, .linux, &fs, FakeFs.exists, &out).?);
    try testing.expectEqual(@as(?[]const u8, null), findOnPath("", &.{"ffmpeg"}, .linux, &fs, FakeFs.exists, &out));
}

test "system candidates: POSIX prefixes, both python names, Java kegs first, none on Windows" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("/opt/homebrew/bin/ffmpeg", systemCandidate(.ffmpeg, .macos, 0, &buf).?);
    try testing.expectEqualStrings("/snap/bin/ffmpeg", systemCandidate(.ffmpeg, .linux, 4, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), systemCandidate(.ffmpeg, .linux, 5, &buf));
    try testing.expectEqualStrings("/opt/homebrew/bin/python3", systemCandidate(.python, .macos, 0, &buf).?);
    try testing.expectEqualStrings("/opt/homebrew/bin/python", systemCandidate(.python, .macos, 1, &buf).?);
    try testing.expectEqualStrings("/opt/homebrew/opt/openjdk/bin/java", systemCandidate(.java, .macos, 0, &buf).?);
    try testing.expectEqualStrings("/opt/homebrew/bin/java", systemCandidate(.java, .macos, 2, &buf).?);
    try testing.expectEqual(@as(?[]const u8, null), systemCandidate(.ffmpeg, .windows, 0, &buf));
}

test "managed locations per platform" {
    try testing.expectEqualStrings("bin/yt-dlp.exe", managedRel(.ytdlp, .windows));
    try testing.expectEqualStrings("bin/deno", managedRel(.deno, .linux));
    try testing.expectEqualStrings("", managedRel(.ffmpeg, .windows));
    try testing.expectEqualStrings("venv/Scripts/gallery-dl.exe", managedRel(.gallery_dl, .windows));
    try testing.expectEqualStrings("tools/jre/Contents/Home/bin/java", managedRel(.java, .macos));
    try testing.expectEqualStrings("Contents/Home/bin/java", javaRelInRoot(.macos));
    try testing.expectEqualStrings("bin/java.exe", javaRelInRoot(.windows));
    try testing.expectEqualStrings("tools/gallery-dl/bin/gallery-dl", legacyManagedRel(.gallery_dl, .linux, 0).?);
    try testing.expectEqual(@as(?[]const u8, null), legacyManagedRel(.gallery_dl, .linux, 1));
    try testing.expectEqual(@as(?[]const u8, null), legacyManagedRel(.deno, .linux, 0));
    try testing.expectEqualStrings("ffmpeg.exe", bundledName(.ffmpeg, .windows));
    try testing.expectEqualStrings("", bundledName(.deno, .windows));
}

test "sibling keeps the directory and the Windows extension" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("/opt/homebrew/bin/ffprobe", sibling("/opt/homebrew/bin/ffmpeg", "ffprobe", &buf).?);
    try testing.expectEqualStrings("C:\\ff\\bin/ffprobe.exe", sibling("C:\\ff\\bin/ffmpeg.exe", "ffprobe", &buf).?);
    try testing.expectEqualStrings("C:\\ff\\ffprobe.exe", sibling("C:\\ff\\ffmpeg.EXE", "ffprobe", &buf).?);
    try testing.expectEqualStrings("ffprobe", sibling("ffmpeg", "ffprobe", &buf).?);
}

test "version parsing per tool" {
    try testing.expectEqualStrings("2026.11.20", parseVersion(.ytdlp, "2026.11.20\n"));
    try testing.expectEqualStrings("1.32.22", parseVersion(.gallery_dl, "1.32.22\r\n"));
    try testing.expectEqualStrings("2.9.8", parseVersion(.deno, "deno 2.9.8 (stable, release, x86_64-pc-windows-msvc)\nv8 14.0\n"));
    try testing.expectEqualStrings("7.1.1-full_build", parseVersion(.ffmpeg, "ffmpeg version 7.1.1-full_build Copyright (c) 2000-2025\nbuilt with gcc"));
    try testing.expectEqualStrings("3.12.7", parseVersion(.python, "Python 3.12.7\n"));
    try testing.expectEqualStrings("21.0.13.1", parseVersion(.java, "openjdk 21.0.13.1 2026-10-20 LTS\nOpenJDK Runtime Environment"));
    try testing.expectEqualStrings("21.0.1", parseVersion(.java, "java 21.0.1 2023-10-17 LTS"));
    try testing.expectEqualStrings("17.0.9", parseVersion(.java, "openjdk version \"17.0.9\" 2023-10-17"));
    // Another program's output, an error page and binary noise are not versions.
    try testing.expectEqualStrings("", parseVersion(.deno, "node v24.0.0"));
    try testing.expectEqualStrings("", parseVersion(.ffmpeg, ""));
    try testing.expectEqualStrings("", parseVersion(.ytdlp, "Python was not found; run without arguments to install from the Microsoft Store"));
    try testing.expectEqualStrings("", parseVersion(.ytdlp, "\x00\x01\x02"));
}

test "Java must be 21 or newer; other tools only need a version" {
    try testing.expectEqual(@as(?u32, 21), javaMajor("21.0.13.1"));
    try testing.expectEqual(@as(?u32, 1), javaMajor("1.8.0_392"));
    try testing.expectEqual(@as(?u32, null), javaMajor("abc"));
    try testing.expect(versionUsable(.java, "21.0.13.1"));
    try testing.expect(versionUsable(.java, "25"));
    try testing.expect(!versionUsable(.java, "17.0.9"));
    try testing.expect(!versionUsable(.java, "1.8.0_392"));
    try testing.expect(!versionUsable(.java, ""));
    try testing.expect(versionUsable(.ffmpeg, "N-118193-g1"));
    try testing.expect(!versionUsable(.ffmpeg, ""));
}

test "checksum files: sha256sum line and the PowerShell listing" {
    const unix = "e890975bc2549807bbcc0b584ffafda72cc7c93349dd99c80483dd784f6c4609  deno-x86_64-unknown-linux-gnu.zip\n";
    try testing.expectEqualStrings("e890975bc2549807bbcc0b584ffafda72cc7c93349dd99c80483dd784f6c4609", firstSha256Hex(unix).?);
    const windows = "\r\nAlgorithm : SHA256\r\nHash      : CBA84B26E0DF5AE7F74FC66B86A95B866872A86292EBD84FA1E959927EDD93BF\r\nPath      : C:\\a\\deno\\deno\\target\\release\\deno-x86_64-pc-windows-msvc.zip\r\n";
    try testing.expectEqualStrings("CBA84B26E0DF5AE7F74FC66B86A95B866872A86292EBD84FA1E959927EDD93BF", firstSha256Hex(windows).?);
    try testing.expectEqual(@as(?[]const u8, null), firstSha256Hex("<html>404 Not Found</html>"));
    // A longer hex run is not a SHA-256.
    const long: [65]u8 = @splat('a');
    try testing.expectEqual(@as(?[]const u8, null), firstSha256Hex(&long));
}

test "managed installs: assets, pins and methods per platform" {
    try testing.expectEqualStrings("deno-x86_64-pc-windows-msvc.zip", denoAsset(.windows, .x86_64).?);
    try testing.expectEqual(@as(?[]const u8, null), denoAsset(.linux, .other));
    const oses = [_]Os{ .windows, .macos, .linux };
    const arches = [_]Arch{ .x86_64, .aarch64, .other };
    for (oses) |os| for (arches) |arch| {
        if (jrePin(os, arch)) |pin| {
            try testing.expectEqual(@as(usize, 64), pin.sha256.len);
            try testing.expect(std.mem.startsWith(u8, pin.url, "https://github.com/adoptium/"));
            try testing.expect(std.mem.endsWith(u8, pin.url, if (pin.kind == .zip) ".zip" else ".tar.gz"));
            try testing.expect(pin.size > 30_000_000);
            try testing.expectEqual(InstallMethod.download, installMethod(.java, os, arch));
        } else try testing.expectEqual(InstallMethod.none, installMethod(.java, os, arch));
    };
    try testing.expect(jrePin(.windows, .x86_64) != null);
    try testing.expect(jrePin(.windows, .aarch64) == null);
    try testing.expectEqual(InstallMethod.self_managed, installMethod(.ytdlp, .linux, .x86_64));
    try testing.expectEqual(InstallMethod.none, installMethod(.ffmpeg, .windows, .x86_64));
    try testing.expectEqual(InstallMethod.python_package, installMethod(.gallery_dl, .macos, .aarch64));
    try testing.expectEqual(InstallMethod.python_environment, installMethod(.python, .windows, .x86_64));
    try testing.expectEqual(InstallMethod.none, installMethod(.python, .linux, .x86_64));
    // Every tool Opal cannot install says what the user can do instead.
    for (all) |id| for (oses) |os| {
        if (installMethod(id, os, .x86_64) == .none) try testing.expect(installHint(id, os).len > 0);
    };
}

test "custom paths: file lookup and validation" {
    const file = "ffmpeg\tD:\\ff\\ffmpeg.exe\r\njava\t/opt/jdk/bin/java\nempty\t\nbroken line\n";
    try testing.expectEqualStrings("D:\\ff\\ffmpeg.exe", customPathFor(file, "ffmpeg").?);
    try testing.expectEqualStrings("/opt/jdk/bin/java", customPathFor(file, "java").?);
    try testing.expectEqual(@as(?[]const u8, null), customPathFor(file, "empty"));
    try testing.expectEqual(@as(?[]const u8, null), customPathFor(file, "deno"));
    try testing.expect(validCustomPath("D:\\ff\\ffmpeg.exe", .windows));
    try testing.expect(validCustomPath("\\\\server\\share\\ffmpeg.exe", .windows));
    try testing.expect(validCustomPath("/opt/jdk/bin/java", .linux));
    try testing.expect(!validCustomPath("ffmpeg.exe", .windows));
    try testing.expect(!validCustomPath("/opt/jdk/bin/java", .windows));
    try testing.expect(!validCustomPath("bin/java", .linux));
    try testing.expect(!validCustomPath("/opt/a\tb", .linux));
    try testing.expect(!validCustomPath("", .linux));
}
