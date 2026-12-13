//! Embedded Suwayomi-Server lifecycle — Opal owns the whole server so the user
//! never runs it separately: download the runnable jar once, launch it headless,
//! stop it, and auto-point Opal's Suwayomi source at it. The extension INDEX,
//! install and content browse then all happen in-app (Comics → Extensions).
//!
//! The server is a Java jar and needs Java 21 or newer. The launcher comes from
//! core/tools.zig (a user-set path, Opal's managed runtime, then the system);
//! when there is none, Start downloads Opal's own pinned runtime, so nothing
//! has to be installed by hand. The jar is pinned by size and SHA-256.
//!
//! It's launched headless with the settings that were verified to bind the
//! port in a GUI-less session (systemTray + webUI + browser-open all off — the
//! tray init otherwise blocks before the HTTP port binds).
//!
//! Data root: a fresh install uses an Opal-owned folder, so Opal never rewrites
//! the server.conf of a Suwayomi the user runs themselves (see
//! suwayomi_server_pure.rootChoice). A server the user left running starts
//! again with Opal; an explicit Stop turns that off.
//!
//! Managed like the AI llama-server sidecar (ai_server.zig): spawn + stop by
//! `pkill -f`, status atomics the UI polls, background worker for the blocking
//! download/start. Killed on app shutdown (main.zig) so no orphaned JVM.

const std = @import("std");
const io = @import("../core/io_global.zig");
const paths = @import("../core/paths.zig");
const logs = @import("../core/logs.zig");
const source_config = @import("../core/source_config.zig");
const state = @import("../core/state.zig");
const tools = @import("../core/tools.zig");
const helper_install = @import("../core/helper_install.zig");
const tool_install = @import("tool_install.zig");
const pure = @import("suwayomi_server_pure.zig");

const alloc = @import("../core/alloc.zig").allocator;

// Pinned server version. The jar filename + download URL derive from it. Bumping
// this points at a newer release (the user re-downloads on next start).
const VERSION = "v2.3.2243";
const JAR_NAME = "Suwayomi-Server-" ++ VERSION ++ ".jar";
const DL_URL = "https://github.com/Suwayomi/Suwayomi-Server/releases/download/" ++ VERSION ++ "/" ++ JAR_NAME;
// Size and SHA-256 of that jar, from the release's own Checksums.sha256. A
// version bump updates all three.
const JAR_SIZE: u64 = 174_128_768;
const JAR_SHA256 = "821141b32e170d4a02d3cbdfed577ed8f07bd22383ff5f4132ebb5ae40e98dd5";
const PORT = "4567";
pub const BASE_URL = "http://localhost:" ++ PORT;
// The jar is identified for pkill by this substring (unique to our launch).
const PKILL_PAT = "Suwayomi-Server-";

pub const Status = enum(u8) { idle, no_java, downloading, starting, running, err };

var status: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(Status.idle));
var msg_buf: [96]u8 = std.mem.zeroes([96]u8);
var msg_len: usize = 0;
var busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
// Only terminate a JVM this process actually launched. This also preserves an
// independently managed server owned by the user.
var launched_by_opal: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn setStatus(s: Status, m: []const u8) void {
    status.store(@intFromEnum(s), .release);
    const k = @min(m.len, msg_buf.len);
    @memcpy(msg_buf[0..k], m[0..k]);
    msg_len = k;
    if (state.app.dvui_win) |w| @import("dvui").refresh(w, @src(), null);
}

pub fn statusEnum() Status {
    return @enumFromInt(status.load(.acquire));
}
pub fn statusText() []const u8 {
    return msg_buf[0..msg_len];
}
pub fn isRunning() bool {
    return statusEnum() == .running;
}

/// `<config>/suwayomi/<JAR_NAME>`.
fn jarPath(buf: []u8) ?[]const u8 {
    var cfg_buf: [512]u8 = undefined;
    const cfg = paths.configDir(&cfg_buf);
    return std.fmt.bufPrint(buf, "{s}/suwayomi/{s}", .{ cfg, JAR_NAME }) catch null;
}

/// Suwayomi's default data root (where it reads `server.conf` + keeps its DB)
/// when no root is passed. Only an install whose embedded server already ran
/// against it still uses it; see `resolveRoot`.
fn dataDir(buf: []u8) ?[]const u8 {
    const builtin = @import("builtin");
    const home = paths.homeDir();
    return switch (builtin.os.tag) {
        .macos => std.fmt.bufPrint(buf, "{s}/Library/Application Support/Tachidesk", .{home}) catch null,
        .windows => blk: {
            const appdata = io.getenv("APPDATA") orelse break :blk null;
            break :blk std.fmt.bufPrint(buf, "{s}/Tachidesk", .{appdata}) catch null;
        },
        else => blk: {
            const xdg = io.getenv("XDG_DATA_HOME");
            break :blk if (xdg) |x|
                std.fmt.bufPrint(buf, "{s}/Tachidesk", .{x}) catch null
            else
                std.fmt.bufPrint(buf, "{s}/.local/share/Tachidesk", .{home}) catch null;
        },
    };
}

const Root = struct {
    path: []const u8,
    /// Opal's own folder, passed to the server as its root.
    owned: bool,
};

fn configSub(buf: []u8, rel: []const u8) ?[]const u8 {
    var cfg_buf: [512]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ paths.configDir(&cfg_buf), rel }) catch null;
}

/// True when `<config>/suwayomi` already holds a server jar of any version:
/// the embedded server has been set up on this machine before.
fn embeddedRanBefore() bool {
    var dir_buf: [700]u8 = undefined;
    const dir_path = configSub(&dir_buf, "suwayomi") orelse return false;
    var dir = io.cwdOpenDir(dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io.io());
    var iter = dir.iterate();
    while (iter.next(io.io()) catch null) |entry| {
        if (std.mem.startsWith(u8, entry.name, PKILL_PAT) and std.mem.endsWith(u8, entry.name, ".jar")) return true;
    }
    return false;
}

/// Pick the data root once, before the jar is downloaded (the jar's presence
/// is one of the facts). `buf` owns the returned path.
fn resolveRoot(buf: []u8) ?Root {
    var own_buf: [700]u8 = undefined;
    var marker_buf: [700]u8 = undefined;
    var default_buf: [700]u8 = undefined;
    const own = configSub(&own_buf, "suwayomi-data") orelse return null;
    const marker = configSub(&marker_buf, "suwayomi-legacy-root") orelse return null;
    const default_root = dataDir(&default_buf);
    const choice = pure.rootChoice(
        fileExists(own),
        fileExists(marker),
        embeddedRanBefore(),
        if (default_root) |d| fileExists(d) else false,
    );
    switch (choice) {
        .owned => {
            io.cwdMakePath(own) catch return null;
            return .{ .path = std.fmt.bufPrint(buf, "{s}", .{own}) catch return null, .owned = true };
        },
        .legacy => {
            // Remember the choice outside the removable jar folder.
            io.cwdWriteFile(.{ .sub_path = marker, .data = "default\n" }) catch {};
            const d = default_root orelse return null;
            return .{ .path = std.fmt.bufPrint(buf, "{s}", .{d}) catch return null, .owned = false };
        },
    }
}

/// Write `server.conf` so the embedded server runs cleanly, verified end-to-end
/// against a live v2.3 server:
///   • systemTrayEnabled=false — forcing `java.awt.headless=true` instead makes
///     the tray code NPE-crash the JVM.
///   • kcefEnabled=false — the bundled Chromium (CEF) WebView otherwise loads a
///     native lib at startup that crashes headless AND pulls a ~226 MB download;
///     disabling it makes the server start fast and reliably. (Trade-off: no
///     built-in Cloudflare bypass; most Mihon sources don't need it.)
///   • extensionStores = [curated repos] — v2.3 loads repos from THIS config key
///     (not the GraphQL extensionRepos setting), so pre-seeding it means every
///     curated extension is installable via the REST endpoint the panel uses.
///   • ip = 127.0.0.1 in an Opal-owned root — only Opal talks to this server,
///     and the server's own default listens on every interface with no login.
///     The legacy shared root keeps whatever the user's clients rely on.
/// Best-effort: a write failure just means the user manages the server manually.
fn writeServerConf(root: []const u8, owned: bool) void {
    io.cwdMakePath(root) catch {};
    var path_buf: [800]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/server.conf", .{root}) catch return;

    // Build the extensionStores array from the curated repo list.
    const repo = @import("mihon_repo_pure.zig");
    var buf: [4096]u8 = undefined;
    var w: usize = 0;
    const head =
        "server.systemTrayEnabled = false\n" ++
        "server.webUIEnabled = false\n" ++
        "server.initialOpenInBrowserEnabled = false\n" ++
        "server.kcefEnabled = false\n";
    appendConf(&buf, &w, head);
    if (owned) appendConf(&buf, &w, "server.ip = \"127.0.0.1\"\n");
    appendConf(&buf, &w, "server.extensionStores = [");
    for (repo.REPOS, 0..) |r, i| {
        if (i > 0) appendConf(&buf, &w, ",");
        appendConf(&buf, &w, "\"");
        appendConf(&buf, &w, r.url);
        appendConf(&buf, &w, "\"");
    }
    appendConf(&buf, &w, "]\n");
    io.cwdWriteFile(.{ .sub_path = path, .data = buf[0..w] }) catch {};
}

fn appendConf(buf: []u8, w: *usize, s: []const u8) void {
    if (w.* + s.len > buf.len) return;
    @memcpy(buf[w.*..][0..s.len], s);
    w.* += s.len;
}

/// Java 21 or newer, by absolute path: a user-set path, Opal's managed
/// runtime, then a system install. Runs `java --version` the first time, so an
/// old or broken runtime is rejected here instead of after a four-minute wait.
fn javaPath() ?[]const u8 {
    return tools.usablePath(.java);
}

fn hasJava() bool {
    return javaPath() != null;
}

/// Whether a file exists (cwdStatFile returns an error union, not an optional).
fn fileExists(path: []const u8) bool {
    _ = io.cwdStatFile(path) catch return false;
    return true;
}

fn fileSize(path: []const u8) ?u64 {
    const stat = io.cwdStatFile(path) catch return null;
    return stat.size;
}

/// HTTP status of the extension list on the server's port; 0 when nothing
/// answers.
fn portStatus() u16 {
    // Local server: no DPI proxy / impersonation. Only the status matters, but
    // the extension list can be large, so give the body a heap buffer.
    const body = alloc.alloc(u8, 4 * 1024 * 1024) catch return 0;
    defer alloc.free(body);
    var hdr: [4096]u8 = undefined;
    const r = @import("reliable_fetch.zig").request(BASE_URL ++ "/api/v1/extension/list", body, &hdr, .{
        .timeout_secs = 4,
        .impersonate = false,
        .use_dpi_proxy = false,
    });
    return r.status;
}

/// True if the server answers on the port.
fn pingPort() bool {
    return pure.portState(portStatus()) == .suwayomi;
}

/// Point Opal's Suwayomi source at the embedded server (keep any picked source id).
fn setBaseUrl() void {
    var body: [256]u8 = undefined;
    const src = source_config.get("suwayomi", "source") orelse "";
    if (std.fmt.bufPrint(&body, "{{\"base\":\"{s}\",\"source\":\"{s}\"}}", .{ BASE_URL, src })) |b| {
        _ = source_config.install("suwayomi", b);
    } else |_| {}
}

// ── Restart with Opal ──

/// Present while the user has the embedded server running. It lives inside the
/// jar folder, so clearing that folder from Storage also turns autostart off.
fn autostartMarker(buf: []u8) ?[]const u8 {
    return configSub(buf, "suwayomi/autostart");
}

fn setAutostart(on: bool) void {
    var buf: [700]u8 = undefined;
    const marker = autostartMarker(&buf) orelse return;
    if (on) io.cwdWriteFile(.{ .sub_path = marker, .data = "1\n" }) catch {} else io.cwdDeleteFile(marker) catch {};
}

var auto_checked = false;
/// Called on the UI thread once startup configuration is loaded: bring back a
/// server the user left running. Never downloads anything.
pub fn tick() void {
    if (auto_checked or @import("builtin").is_test) return;
    auto_checked = true;
    var marker_buf: [700]u8 = undefined;
    var jar_buf: [700]u8 = undefined;
    const marker = autostartMarker(&marker_buf) orelse return;
    const jar = jarPath(&jar_buf) orelse return;
    if (!pure.shouldAutostart(fileExists(marker), pure.jarComplete(fileSize(jar), JAR_SIZE))) return;
    start(true);
}

// ── Public control ──

/// Ensure the server is downloaded + running (background). Idempotent: if it's
/// already up it just re-points the base URL. UI calls this from a Start button.
pub fn startEmbedded() void {
    start(false);
}

fn start(auto: bool) void {
    if (busy.load(.acquire)) return;
    if (@import("../core/workers.zig").spawnLegacy(worker, .{auto})) |t| @import("../core/workers.zig").release(t) else |_| {}
}

const JarFetch = struct {
    fn fetch(_: ?*anyopaque, stage_path: []const u8) helper_install.FetchResult {
        const dl = @import("reliable_fetch.zig").download(DL_URL, stage_path, .{
            .timeout_secs = 1200,
            .connect_timeout_secs = 15,
            .https_only = true,
            .impersonate = false,
        });
        if (dl.failure == .cancelled) return .cancelled;
        if (dl.ok()) return .ok;
        return if (dl.status >= 400) .http_error else .transport;
    }
    fn cancelled(_: ?*anyopaque) bool {
        return @import("../core/workers.zig").isQuitting();
    }
};

/// Download the pinned jar (~166 MB): staged beside its final name, size and
/// SHA-256 verified, then published with an atomic rename. An interrupted or
/// tampered download never becomes the jar that gets launched.
fn downloadJar() bool {
    var dir_buf: [700]u8 = undefined;
    const dir_path = configSub(&dir_buf, "suwayomi") orelse return false;
    io.cwdMakePath(dir_path) catch {};
    const dir = io.openDirAbsolute(dir_path, .{}) catch return false;
    defer io.closeDir(dir);
    _ = helper_install.cleanupStale(io.io(), dir, JAR_NAME);
    const result = helper_install.install(io.io(), .{ .dir = dir, .dir_path = dir_path, .name = JAR_NAME }, .{
        .expect = .{ .size = JAR_SIZE, .sha256_hex = JAR_SHA256 },
        .keep_previous = false,
    }, .{ .fetch = JarFetch.fetch, .cancelled = JarFetch.cancelled });
    if (result.ok()) {
        logs.pushLog("info", "suwayomi", "Downloaded and verified the Suwayomi server", false);
        return true;
    }
    const failure = result.failure orelse return false;
    setStatus(.err, switch (failure) {
        .checksum_mismatch, .size_mismatch, .empty => "Server download failed verification — try again",
        .cancelled => "Download cancelled",
        else => "Download failed — check the network",
    });
    return false;
}

fn worker(auto: bool) void {
    if (busy.swap(true, .acq_rel)) return;
    defer busy.store(false, .release);

    // Already running (this session, a leftover, or the user's own server)?
    const port = pure.portState(portStatus());
    if (port == .suwayomi) {
        setBaseUrl();
        setStatus(.running, "Server running (" ++ BASE_URL ++ ")");
        return;
    }
    if (port == .other_program) {
        if (!auto) setStatus(.err, "Port " ++ PORT ++ " is in use by another program");
        return;
    }

    if (!hasJava()) {
        // Restarting with Opal never downloads; an explicit Start fetches
        // Opal's own pinned runtime, so nothing has to be installed by hand.
        if (auto) return;
        var installed = false;
        if (tool_install.canInstall(.java)) {
            setStatus(.downloading, "Downloading a Java runtime (~50 MB, one time)…");
            installed = tool_install.installBlocking(.java) and hasJava();
        }
        if (!installed) {
            // Per-platform install hint: `brew install openjdk` is useless
            // advice on Windows and Linux.
            setStatus(.no_java, switch (@import("builtin").os.tag) {
                .macos => "Java 21 not found — install one: brew install openjdk",
                .windows => "Java 21 not found — install one (e.g. winget install EclipseAdoptium.Temurin.21.JRE), then press Start",
                else => "Java 21 not found — install one (e.g. apt install openjdk-21-jre, or pacman -S jre-openjdk)",
            });
            return;
        }
    }
    const java = javaPath() orelse return;

    var jar_buf: [700]u8 = undefined;
    const jar = jarPath(&jar_buf) orelse {
        setStatus(.err, "Could not resolve jar path");
        return;
    };

    // The data root is chosen before the jar lands: whether a jar was already
    // here is how an earlier embedded install is recognised.
    var root_buf: [800]u8 = undefined;
    const root = resolveRoot(&root_buf) orelse {
        setStatus(.err, "Could not prepare the server's data folder");
        return;
    };

    // Download the jar once (~166 MB). A jar of the wrong size is a broken
    // earlier download.
    if (!pure.jarComplete(fileSize(jar), JAR_SIZE)) {
        if (auto) return;
        setStatus(.downloading, "Downloading Suwayomi server (~166 MB, one time)…");
        if (!downloadJar()) return;
    }

    // Disable the tray/WebUI via server.conf BEFORE launch (forcing
    // `-Djava.awt.headless=true` makes the tray code NPE-crash the JVM — see
    // writeServerConf). An Opal-owned root is passed as the server's rootDir;
    // the legacy default root needs no argument.
    writeServerConf(root.path, root.owned);
    setStatus(.starting, "Starting server…");
    var prop_buf: [900]u8 = undefined;
    const root_prop = std.fmt.bufPrint(&prop_buf, "-Dsuwayomi.tachidesk.config.server.rootDir={s}", .{root.path}) catch {
        setStatus(.err, "Data folder path is too long");
        return;
    };
    var srv = if (root.owned)
        io.Child.init(&.{ java, root_prop, "-jar", jar }, alloc)
    else
        io.Child.init(&.{ java, "-jar", jar }, alloc);
    srv.stdout_behavior = .Ignore;
    srv.stderr_behavior = .Ignore;
    srv.spawn() catch {
        setStatus(.err, "Failed to launch java");
        return;
    };
    launched_by_opal.store(true, .release);
    // Do NOT wait() — the server runs for the app's lifetime; stopEmbedded()
    // (and app shutdown) kill it by pattern.

    // Poll for the port. A first run unpacks its database and web assets, so
    // allow a generous window.
    var i: usize = 0;
    while (i < 80) : (i += 1) { // up to ~4 min
        io.sleep(3 * std.time.ns_per_s);
        if (@import("../core/workers.zig").isQuitting()) return;
        if (pingPort()) {
            setBaseUrl();
            setAutostart(true);
            setStatus(.running, "Server running (" ++ BASE_URL ++ ")");
            logs.pushLog("info", "suwayomi", "Suwayomi server up", false);
            return;
        }
    }
    setStatus(.err, "Server did not come up — see Settings › Tools for Java, and Logs");
}

/// Stop the embedded server because the user asked: it will not start again
/// with Opal until they press Start.
///
/// Matched by command line, not image name: the process is `java`, and killing
/// every JVM on the machine would be hostile. io.killByCommandLine handles the
/// Windows side — `pkill` does not exist there, so this used to be a silent
/// no-op and left a 166 MB server running after Opal quit.
pub fn stopEmbedded() void {
    setAutostart(false);
    killLaunched();
    if (statusEnum() != .no_java) setStatus(.idle, "Server stopped");
}

/// App shutdown (main.zig): no JVM is orphaned, and a server the user left
/// running comes back on the next launch.
pub fn shutdown() void {
    killLaunched();
}

fn killLaunched() void {
    if (launched_by_opal.swap(false, .acq_rel)) {
        io.killByCommandLine(PKILL_PAT, false);
    }
}
