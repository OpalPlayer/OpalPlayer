//! Managed installs for the helper tools in core/tools.zig. Every install is
//! started by the user (Settings › Tools, the API, or a feature's own Start
//! button), never silently.
//!
//!   yt-dlp      its own checksum-verified updater (ytdlp.zig)
//!   Deno        release zip, SHA-256 from the same release, one executable
//!               published through helper_install (staged, probed, rollback)
//!   Java        Eclipse Temurin 21 JRE, pinned by size and SHA-256, extracted
//!               into a staging tree and swapped in whole
//!   Python      Opal's environment under the config directory (uv on Windows)
//!   gallery-dl  a package in that environment
//!   FFmpeg      not installed here: shipped with Opal on Windows, a system
//!               package elsewhere
//!
//! Archives are unpacked in-process (std.zip / std.tar), so no unzip or tar
//! binary is needed on any platform.

const std = @import("std");
const io = @import("../core/io_global.zig");
const paths = @import("../core/paths.zig");
const logs = @import("../core/logs.zig");
const state = @import("../core/state.zig");
const sync = @import("../core/sync.zig");
const workers = @import("../core/workers.zig");
const bounded_process = @import("../core/bounded_process.zig");
const helper_install = @import("../core/helper_install.zig");
const pybin = @import("../core/pybin.zig");
const tools = @import("../core/tools.zig");
const reliable_fetch = @import("reliable_fetch.zig");
const ytdlp = @import("ytdlp.zig");

const pure = tools.pure;
const Id = tools.Id;
const alloc = @import("../core/alloc.zig").allocator;

pub const Phase = enum(u8) { idle, working, done, failed };

const MSG_CAP = 160;
const Job = struct {
    busy: std.atomic.Value(bool) = .init(false),
    phase: std.atomic.Value(u8) = .init(@intFromEnum(Phase.idle)),
    msg: [MSG_CAP]u8 = @splat(0),
    msg_len: usize = 0,
};
var jobs: [pure.all.len]Job = @splat(.{});
var msg_mutex: sync.Mutex = .{};
var hook_installed = std.atomic.Value(bool).init(false);

fn jobOf(id: Id) *Job {
    return &jobs[@intFromEnum(id)];
}

fn setMessage(id: Id, phase_value: Phase, text: []const u8) void {
    const job = jobOf(id);
    {
        msg_mutex.lock();
        defer msg_mutex.unlock();
        const n = @min(text.len, MSG_CAP);
        @memcpy(job.msg[0..n], text[0..n]);
        job.msg_len = n;
    }
    job.phase.store(@intFromEnum(phase_value), .release);
    state.wakeUi();
}

fn fail(id: Id, text: []const u8) bool {
    setMessage(id, .failed, text);
    logs.pushLog("error", "tools", text, true);
    return false;
}

fn note(id: Id, text: []const u8) void {
    setMessage(id, .working, text);
    logs.pushLog("info", "tools", text, false);
}

// ── Public state ──

pub fn method(id: Id) pure.InstallMethod {
    return pure.installMethod(id, tools.os, tools.arch);
}

pub fn canInstall(id: Id) bool {
    return method(id) != .none;
}

pub fn busy(id: Id) bool {
    if (id == .ytdlp and ytdlp.isDownloading()) return true;
    return jobOf(id).busy.load(.acquire);
}

pub fn phase(id: Id) Phase {
    return @enumFromInt(jobOf(id).phase.load(.acquire));
}

/// Latest progress or result line for `id`, copied into `buf`.
pub fn message(id: Id, buf: []u8) []const u8 {
    const job = jobOf(id);
    msg_mutex.lock();
    defer msg_mutex.unlock();
    const n = @min(job.msg_len, buf.len);
    @memcpy(buf[0..n], job.msg[0..n]);
    return buf[0..n];
}

/// What the install fetches, for the button's caption.
pub fn sizeNote(id: Id) []const u8 {
    return switch (id) {
        .ytdlp => "about 35 MB",
        .deno => "about 45 MB",
        .java => "about 50 MB",
        .python => "about 30 MB",
        .gallery_dl => "about 5 MB, plus Opal's Python environment",
        .ffmpeg => "",
    };
}

/// Connect core/tools.zig's wake-up to the UI. Idempotent.
pub fn attach() void {
    if (hook_installed.swap(true, .acq_rel)) return;
    tools.setWakeHook(state.wakeUi);
}

/// Start an install or update of `id` in the background. False when one is
/// already running or Opal cannot install this tool.
pub fn install(id: Id) bool {
    attach();
    if (!canInstall(id)) return false;
    const job = jobOf(id);
    if (job.busy.swap(true, .acq_rel)) return false;
    workers.spawn(worker, .{id}) catch {
        job.busy.store(false, .release);
        return fail(id, "Could not start the install");
    };
    return true;
}

fn worker(id: Id) void {
    _ = runLocked(id);
    jobOf(id).busy.store(false, .release);
    state.wakeUi();
}

/// Install `id` on the calling worker thread and wait for it. True when the
/// tool resolves and runs afterwards. Used by features that need the tool
/// before they can continue (Suwayomi and Java).
pub fn installBlocking(id: Id) bool {
    attach();
    if (!canInstall(id)) return false;
    const job = jobOf(id);
    if (job.busy.swap(true, .acq_rel)) {
        // Someone else is installing it: wait for their result.
        while (job.busy.load(.acquire)) {
            if (workers.isQuitting()) return false;
            io.sleep(200 * std.time.ns_per_ms);
        }
        return tools.usablePath(id) != null;
    }
    defer {
        job.busy.store(false, .release);
        state.wakeUi();
    }
    return runLocked(id);
}

fn runLocked(id: Id) bool {
    const ok = switch (id) {
        .ytdlp => updateYtdlp(),
        .deno => installDeno(),
        .java => installJava(),
        .python => ensureEnvironment(.python),
        .gallery_dl => installGalleryDl(),
        .ffmpeg => false,
    };
    tools.invalidate(id);
    if (id == .gallery_dl) tools.invalidate(.python);
    if (!ok) return false;
    if (tools.usablePath(id) == null) return fail(id, "Installed, but it does not run on this machine");
    const snap = tools.snapshot(id);
    var line: [MSG_CAP]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "{s} {s} is ready", .{ pure.spec(id).name, snap.version() }) catch "Ready";
    setMessage(id, .done, text);
    logs.pushLog("info", "tools", text, false);
    return true;
}

// ── Shared pieces ──

fn exists(path: []const u8) bool {
    io.cwdAccess(path, .{}) catch return false;
    return true;
}

fn configPath(buf: []u8, rel: []const u8) ?[]const u8 {
    var cfg_buf: [512]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ paths.configDir(&cfg_buf), rel }) catch null;
}

fn sha256File(path: []const u8) ?[32]u8 {
    const file = io.cwdOpenFile(path, .{}) catch return null;
    defer io.closeFile(file);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    const buf = alloc.alloc(u8, 256 * 1024) catch return null;
    defer alloc.free(buf);
    while (true) {
        if (workers.isQuitting()) return null;
        const n = io.read(file, buf) catch return null;
        if (n == 0) break;
        sha.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    sha.final(&digest);
    return digest;
}

fn digestMatches(expected_hex: []const u8, digest: [32]u8) bool {
    var want: [32]u8 = undefined;
    if (expected_hex.len != 64) return false;
    _ = std.fmt.hexToBytes(&want, expected_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, want, digest);
}

fn fileSize(path: []const u8) ?u64 {
    const stat = io.cwdStatFile(path) catch return null;
    return stat.size;
}

/// Unpack a zip into an existing directory with std.zip.
fn extractZip(archive: []const u8, dest_dir: []const u8) bool {
    const i = io.io();
    const cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(i, archive, .{}) catch return false;
    defer file.close(i);
    const read_buf = alloc.alloc(u8, 64 * 1024) catch return false;
    defer alloc.free(read_buf);
    var reader = file.reader(i, read_buf);
    var dest = cwd.openDir(i, dest_dir, .{}) catch return false;
    defer dest.close(i);
    std.zip.extract(dest, &reader, .{ .allow_backslashes = true }) catch return false;
    return true;
}

/// Unpack a gzip-compressed tar into an existing directory. Executable bits
/// and symlinks are kept (a JRE needs both).
fn extractTarGz(archive: []const u8, dest_dir: []const u8) bool {
    const i = io.io();
    const cwd = std.Io.Dir.cwd();
    const flate = std.compress.flate;
    var file = cwd.openFile(i, archive, .{}) catch return false;
    defer file.close(i);
    const read_buf = alloc.alloc(u8, 64 * 1024) catch return false;
    defer alloc.free(read_buf);
    const window = alloc.alloc(u8, flate.max_window_len) catch return false;
    defer alloc.free(window);
    var reader = file.reader(i, read_buf);
    var decompress = flate.Decompress.init(&reader.interface, .gzip, window);
    var dest = cwd.openDir(i, dest_dir, .{}) catch return false;
    defer dest.close(i);
    std.tar.extract(i, dest, &decompress.reader, .{}) catch return false;
    return true;
}

fn extract(kind: pure.ArchiveKind, archive: []const u8, dest_dir: []const u8) bool {
    return switch (kind) {
        .zip => extractZip(archive, dest_dir),
        .tar_gz => extractTarGz(archive, dest_dir),
    };
}

/// Rename with a few retries: on Windows a scanner can hold freshly written
/// files open for a moment.
fn renameRetry(from: []const u8, to: []const u8) bool {
    var attempt: usize = 0;
    while (attempt < 10) : (attempt += 1) {
        if (io.renameAbsolute(from, to)) |_| return true else |_| {}
        if (workers.isQuitting()) return false;
        io.sleep(300 * std.time.ns_per_ms);
    }
    return false;
}

/// Run one install command to completion. Output is discarded; the caller
/// judges success by what the command left on disk.
fn runStep(argv: []const []const u8, timeout_ms: i64) bool {
    const out = alloc.alloc(u8, 256 * 1024) catch return false;
    defer alloc.free(out);
    const result = bounded_process.run(argv, out, .{ .timeout_ms = timeout_ms, .terminate_grace_ms = 500 });
    if (result.failure == .none) return true;
    var line: [200]u8 = undefined;
    const tail = std.mem.trim(u8, result.output[result.output.len -| 120..], " \r\n\t");
    logs.pushLog("warn", "tools", std.fmt.bufPrint(&line, "{s} failed ({s}) {s}", .{ std.fs.path.basename(argv[0]), @tagName(result.failure), tail }) catch "install step failed", false);
    return false;
}

fn quittingHook(_: ?*anyopaque) bool {
    return workers.isQuitting();
}

// ── yt-dlp ──

fn updateYtdlp() bool {
    note(.ytdlp, "Updating yt-dlp…");
    ytdlp.update();
    // ytdlp.zig owns the download; wait for it so the caller sees the result.
    var waited: usize = 0;
    while (waited < 1500) : (waited += 1) {
        if (!ytdlp.isDownloading()) break;
        if (workers.isQuitting()) return false;
        io.sleep(200 * std.time.ns_per_ms);
    }
    ytdlp.invalidateVersion();
    if (ytdlp.getPath() == null) return fail(.ytdlp, "yt-dlp download failed; see Logs");
    return true;
}

// ── Deno ──

const DenoFetch = struct {
    url: []const u8,
    sha_hex: [64]u8,
    dir: []const u8,
    reason: enum { none, download, checksum, unpack } = .none,

    fn fetch(ctx_ptr: ?*anyopaque, stage_path: []const u8) helper_install.FetchResult {
        const ctx: *DenoFetch = @ptrCast(@alignCast(ctx_ptr.?));
        var zip_buf: [800]u8 = undefined;
        const zip = std.fmt.bufPrint(&zip_buf, "{s}/.deno-download.zip", .{ctx.dir}) catch return .transport;
        defer io.cwdDeleteFile(zip) catch {};
        ctx.reason = .download;
        const dl = reliable_fetch.download(ctx.url, zip, .{
            .timeout_secs = 900,
            .connect_timeout_secs = 15,
            .https_only = true,
            .impersonate = false,
        });
        if (dl.failure == .cancelled) return .cancelled;
        if (!dl.ok()) return if (dl.status >= 400) .http_error else .transport;

        note(.deno, "Verifying Deno…");
        ctx.reason = .checksum;
        const digest = sha256File(zip) orelse return .transport;
        if (!digestMatches(&ctx.sha_hex, digest)) return .transport;

        ctx.reason = .unpack;
        var dir_buf: [800]u8 = undefined;
        const unpack_dir = std.fmt.bufPrint(&dir_buf, "{s}/.deno-unpack", .{ctx.dir}) catch return .transport;
        io.cwdDeleteTree(unpack_dir) catch {};
        io.cwdMakePath(unpack_dir) catch return .transport;
        defer io.cwdDeleteTree(unpack_dir) catch {};
        if (!extractZip(zip, unpack_dir)) return .transport;
        var exe_buf: [900]u8 = undefined;
        const exe = std.fmt.bufPrint(&exe_buf, "{s}/{s}", .{ unpack_dir, if (tools.os == .windows) "deno.exe" else "deno" }) catch return .transport;
        io.cwdDeleteFile(stage_path) catch {};
        if (!renameRetry(exe, stage_path)) return .transport;
        ctx.reason = .none;
        return .ok;
    }

    fn probe(_: ?*anyopaque, stage_path: []const u8) bool {
        var out: [512]u8 = undefined;
        const result = bounded_process.run(&.{ stage_path, "--version" }, &out, .{ .timeout_ms = 30_000 });
        return pure.parseVersion(.deno, result.output).len > 0;
    }
};

fn installDeno() bool {
    const asset = pure.denoAsset(tools.os, tools.arch) orelse return fail(.deno, "Deno has no build for this platform");
    var url_buf: [256]u8 = undefined;
    var sums_url_buf: [280]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "{s}{s}", .{ pure.deno_release_base, asset }) catch return false;
    const sums_url = std.fmt.bufPrint(&sums_url_buf, "{s}.sha256sum", .{url}) catch return false;

    // Checksum first: without it nothing is downloaded.
    note(.deno, "Fetching the Deno release checksum…");
    var sums_buf: [4096]u8 = undefined;
    const sums = reliable_fetch.fetch(sums_url, &sums_buf, .{
        .timeout_secs = 30,
        .connect_timeout_secs = 15,
        .https_only = true,
        .impersonate = false,
    }) orelse return fail(.deno, "Could not fetch the Deno release checksum; check the network");
    const hex = pure.firstSha256Hex(sums) orelse return fail(.deno, "The Deno release has no checksum; refusing to install");

    var dir_buf: [640]u8 = undefined;
    const dir_path = configPath(&dir_buf, "bin") orelse return false;
    io.cwdMakePath(dir_path) catch {};
    const dir = io.openDirAbsolute(dir_path, .{}) catch return fail(.deno, "Could not open Opal's tools folder");
    defer io.closeDir(dir);

    var ctx: DenoFetch = .{ .url = url, .sha_hex = undefined, .dir = dir_path };
    @memcpy(&ctx.sha_hex, hex);
    const name = if (tools.os == .windows) "deno.exe" else "deno";
    _ = helper_install.cleanupStale(io.io(), dir, name);
    note(.deno, "Downloading Deno (about 45 MB)…");
    const result = helper_install.install(io.io(), .{ .dir = dir, .dir_path = dir_path, .name = name }, .{
        .executable = true,
    }, .{ .ctx = &ctx, .fetch = DenoFetch.fetch, .probe = DenoFetch.probe, .cancelled = quittingHook });
    if (result.ok()) return true;
    const failure = result.failure orelse return false;
    if (failure == .cancelled) return false;
    return fail(.deno, switch (failure) {
        .probe_failed => "The downloaded Deno does not run; keeping what was there",
        .fetch_http => "Deno download failed (HTTP error); keeping what was there",
        .fetch_transport => switch (ctx.reason) {
            .checksum => "Deno SHA-256 mismatch; refusing to install",
            .unpack => "Could not unpack the Deno archive",
            else => "Deno download failed; check the network",
        },
        else => "Could not install Deno; keeping what was there",
    });
}

// ── Java (Temurin JRE) ──

/// The single top-level directory an archive unpacked into `stage`.
fn singleTopDir(stage: []const u8, buf: []u8) ?[]const u8 {
    var dir = io.openDirAbsolute(stage, .{ .iterate = true }) catch return null;
    defer dir.close(io.io());
    var name_buf: [256]u8 = undefined;
    var name_len: usize = 0;
    var count: usize = 0;
    var iter = dir.iterate();
    while (iter.next(io.io()) catch null) |entry| {
        count += 1;
        if (entry.kind != .directory or entry.name.len > name_buf.len) return null;
        @memcpy(name_buf[0..entry.name.len], entry.name);
        name_len = entry.name.len;
    }
    if (count != 1) return null;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ stage, name_buf[0..name_len] }) catch null;
}

fn installJava() bool {
    const pin = pure.jrePin(tools.os, tools.arch) orelse return fail(.java, pure.installHint(.java, tools.os));
    var tools_buf: [640]u8 = undefined;
    const tools_dir = configPath(&tools_buf, "tools") orelse return false;
    io.cwdMakePath(tools_dir) catch {};

    var archive_buf: [720]u8 = undefined;
    var stage_buf: [720]u8 = undefined;
    var live_buf: [720]u8 = undefined;
    var prev_buf: [720]u8 = undefined;
    const archive = std.fmt.bufPrint(&archive_buf, "{s}/.jre-download", .{tools_dir}) catch return false;
    const stage = std.fmt.bufPrint(&stage_buf, "{s}/.jre-stage", .{tools_dir}) catch return false;
    const live = configPath(&live_buf, pure.java_root) orelse return false;
    const prev = std.fmt.bufPrint(&prev_buf, "{s}/.jre-prev", .{tools_dir}) catch return false;
    defer {
        io.cwdDeleteFile(archive) catch {};
        io.cwdDeleteTree(stage) catch {};
    }

    note(.java, "Downloading the Java runtime (about 50 MB)…");
    const dl = reliable_fetch.download(pin.url, archive, .{
        .timeout_secs = 1800,
        .connect_timeout_secs = 15,
        .https_only = true,
        .impersonate = false,
    });
    if (dl.failure == .cancelled) return false;
    if (!dl.ok()) return fail(.java, "Java runtime download failed; check the network");

    note(.java, "Verifying the Java runtime…");
    if (fileSize(archive) != pin.size) return fail(.java, "Java runtime download is incomplete; refusing to install");
    const digest = sha256File(archive) orelse return false;
    if (!digestMatches(pin.sha256, digest)) return fail(.java, "Java runtime SHA-256 mismatch; refusing to install");

    note(.java, "Unpacking the Java runtime…");
    io.cwdDeleteTree(stage) catch {};
    io.cwdMakePath(stage) catch return fail(.java, "Could not create the staging folder");
    if (!extract(pin.kind, archive, stage)) return fail(.java, "Could not unpack the Java runtime");
    var top_buf: [1000]u8 = undefined;
    const top = singleTopDir(stage, &top_buf) orelse return fail(.java, "The Java archive has an unexpected layout");

    // The staged runtime must run before it replaces anything.
    var java_buf: [1100]u8 = undefined;
    const staged_java = std.fmt.bufPrint(&java_buf, "{s}/{s}", .{ top, pure.javaRelInRoot(tools.os) }) catch return false;
    var out: [512]u8 = undefined;
    const probe = bounded_process.run(&.{ staged_java, "--version" }, &out, .{ .timeout_ms = 30_000 });
    if (!pure.versionUsable(.java, pure.parseVersion(.java, probe.output)))
        return fail(.java, "The downloaded Java runtime does not run on this machine");

    // Swap the whole tree. The previous runtime comes back if the move fails.
    io.cwdDeleteTree(prev) catch {};
    const had_live = exists(live);
    if (had_live and !renameRetry(live, prev)) return fail(.java, "The current Java runtime is in use; stop Suwayomi and try again");
    if (!renameRetry(top, live)) {
        if (had_live) _ = renameRetry(prev, live);
        return fail(.java, "Could not move the Java runtime into place");
    }
    io.cwdDeleteTree(prev) catch {};
    return true;
}

// ── Python environment and its packages ──

/// uv: bundled beside the Windows executable, or any install on PATH.
fn findUv(buf: []u8) ?[]const u8 {
    if (tools.os == .windows) {
        var dir_buf: [1024]u8 = undefined;
        if (io.selfExeDirPath(&dir_buf)) |dir| {
            if (std.fmt.bufPrint(buf, "{s}/uv.exe", .{dir})) |candidate| {
                if (exists(candidate)) return candidate;
            } else |_| {}
        } else |_| {}
    }
    const path_env = io.getenv("PATH") orelse return null;
    const Hook = struct {
        fn has(_: ?*anyopaque, path: []const u8) bool {
            return exists(path);
        }
    };
    return pure.findOnPath(path_env, &.{"uv"}, tools.os, null, Hook.has, buf);
}

/// Create Opal's Python environment when it is missing. `job` is the tool
/// whose progress line reports it.
fn ensureEnvironment(job: Id) bool {
    var py_buf: [640]u8 = undefined;
    const py = pybin.managedPython(&py_buf) orelse return false;
    if (exists(py)) return true;
    var venv_buf: [640]u8 = undefined;
    const venv = configPath(&venv_buf, "venv") orelse return false;
    // A folder without an interpreter is a failed earlier attempt.
    io.cwdDeleteTree(venv) catch {};

    note(job, "Creating Opal's Python environment…");
    var uv_buf: [1100]u8 = undefined;
    if (findUv(&uv_buf)) |uv| {
        logs.pushLog("info", "tools", "Command: uv venv <Opal venv> --python 3.12 --seed", false);
        _ = runStep(&.{ uv, "venv", venv, "--python", "3.12", "--seed", "-q" }, 20 * 60 * 1000);
    } else {
        const system = pybin.python() orelse return fail(job, pure.installHint(.python, tools.os));
        if (std.mem.eql(u8, system, py)) return fail(job, pure.installHint(.python, tools.os));
        logs.pushLog("info", "tools", "Command: python -m venv <Opal venv>", false);
        _ = runStep(&.{ system, "-m", "venv", venv }, 10 * 60 * 1000);
    }
    if (!exists(py)) return fail(job, "Could not create Opal's Python environment; see Logs");
    pybin.recheck();
    return true;
}

fn installGalleryDl() bool {
    if (!ensureEnvironment(.gallery_dl)) return false;
    var py_buf: [640]u8 = undefined;
    const py = pybin.managedPython(&py_buf) orelse return false;
    note(.gallery_dl, "Installing gallery-dl…");
    var uv_buf: [1100]u8 = undefined;
    if (findUv(&uv_buf)) |uv| {
        logs.pushLog("info", "tools", "Command: uv pip install --python <Opal venv> --upgrade gallery-dl", false);
        _ = runStep(&.{ uv, "pip", "install", "-q", "--python", py, "--upgrade", "gallery-dl" }, 15 * 60 * 1000);
    } else {
        logs.pushLog("info", "tools", "Command: <Opal venv>/python -m pip install --upgrade gallery-dl", false);
        _ = runStep(&.{ py, "-m", "pip", "install", "-q", "--upgrade", "gallery-dl" }, 15 * 60 * 1000);
    }
    var exe_buf: [640]u8 = undefined;
    const exe = tools.managedPath(.gallery_dl, &exe_buf) orelse return false;
    if (!exists(exe)) return fail(.gallery_dl, "gallery-dl install failed; see Logs");
    return true;
}
