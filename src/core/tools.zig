//! Helper tool resolver: where yt-dlp, Deno, FFmpeg, gallery-dl, Java and
//! Python actually are on this machine. tools_pure.zig owns the registry and
//! the rules; this file runs them against the filesystem and caches the answer.
//!
//! Resolution order: a path the user set, Opal's managed copy, a copy shipped
//! beside the executable, known system locations, then PATH. Every feature asks
//! here instead of spawning a bare name, so a tool is found the same way on
//! every platform and Settings › Tools shows what each feature will run.
//!
//! Threading: `path`/`command`/`available` are safe from any thread and only
//! touch the filesystem (Python is the exception: its first lookup runs
//! pybin's interpreter probe, as it always did). `snapshot` never blocks and is
//! what the UI reads; `ensureProbed` fills it in from a worker.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io_global.zig");
const paths = @import("paths.zig");
const sync = @import("sync.zig");
const workers = @import("workers.zig");
const bounded_process = @import("bounded_process.zig");
const pybin = @import("pybin.zig");
pub const pure = @import("tools_pure.zig");

pub const Id = pure.Id;
pub const Source = pure.Source;

pub const os: pure.Os = switch (builtin.os.tag) {
    .windows => .windows,
    .macos => .macos,
    else => .linux,
};
pub const arch: pure.Arch = switch (builtin.cpu.arch) {
    .x86_64 => .x86_64,
    .aarch64 => .aarch64,
    else => .other,
};
const mobile = @import("platform_pure.zig").mobile;

pub const PATH_CAP = 640;
const VERSION_CAP = 48;
/// A found tool is re-checked for existence this often; a missing one is
/// looked for again sooner, so an install made outside Opal shows up.
const found_ttl_ms: i64 = 30_000;
const missing_ttl_ms: i64 = 10_000;

pub const Probe = enum(u8) {
    /// The version has not been read yet.
    unknown,
    running,
    /// The tool ran and its version is acceptable.
    ok,
    /// The file is there but did not run, or is too old.
    unusable,
};

/// Paths handed to callers live in a small ring per tool: a re-resolve that
/// finds a different path writes the next entry, so a slice a caller still
/// holds keeps its bytes.
const RING = 4;

const Slot = struct {
    checked_ms: i64 = 0,
    source: Source = .missing,
    ring: [RING][PATH_CAP]u8 = @splat(@splat(0)),
    cur: usize = 0,
    len: usize = 0,
    custom: [PATH_CAP]u8 = @splat(0),
    custom_len: usize = 0,
    version: [VERSION_CAP]u8 = @splat(0),
    version_len: usize = 0,
    probe: Probe = .unknown,

    fn current(self: *const Slot) ?[]const u8 {
        if (self.source == .missing or self.len == 0) return null;
        return self.ring[self.cur][0..self.len];
    }

    fn publish(self: *Slot, source: Source, found: ?[]const u8) void {
        const value = found orelse {
            if (self.source != .missing) self.resetProbe();
            self.source = .missing;
            self.len = 0;
            return;
        };
        if (self.current()) |old| if (std.mem.eql(u8, old, value)) {
            self.source = source;
            return;
        };
        const next = (self.cur + 1) % RING;
        const n = @min(value.len, PATH_CAP);
        @memcpy(self.ring[next][0..n], value[0..n]);
        self.cur = next;
        self.len = n;
        self.source = source;
        self.resetProbe();
    }

    fn resetProbe(self: *Slot) void {
        if (self.probe != .running) self.probe = .unknown;
        self.version_len = 0;
    }
};

var slots: [pure.all.len]Slot = @splat(.{});
var mutex: sync.Mutex = .{};
var custom_loaded: bool = false;

fn slotOf(id: Id) *Slot {
    return &slots[@intFromEnum(id)];
}

fn exists(path_text: []const u8) bool {
    io.cwdAccess(path_text, .{}) catch return false;
    return true;
}

fn existsHook(_: ?*anyopaque, path_text: []const u8) bool {
    return exists(path_text);
}

// ── Custom paths ──

fn customFile(buf: []u8) ?[]const u8 {
    var cfg_buf: [512]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/tool-paths.tsv", .{paths.configDir(&cfg_buf)}) catch null;
}

fn loadCustomLocked() void {
    if (custom_loaded) return;
    custom_loaded = true;
    var path_buf: [640]u8 = undefined;
    const file_path = customFile(&path_buf) orelse return;
    const file = io.cwdOpenFile(file_path, .{}) catch return;
    defer io.closeFile(file);
    var body: [8 * 1024]u8 = undefined;
    const n = io.readAll(file, &body) catch return;
    for (pure.all) |id| {
        const value = pure.customPathFor(body[0..n], pure.spec(id).slug) orelse continue;
        if (!pure.validCustomPath(value, os)) continue;
        const slot = slotOf(id);
        @memcpy(slot.custom[0..value.len], value);
        slot.custom_len = value.len;
    }
}

fn saveCustomLocked() bool {
    var path_buf: [640]u8 = undefined;
    const file_path = customFile(&path_buf) orelse return false;
    var body: [pure.all.len * (PATH_CAP + 32)]u8 = undefined;
    var w = std.Io.Writer.fixed(&body);
    for (pure.all) |id| {
        const slot = slotOf(id);
        if (slot.custom_len == 0) continue;
        w.print("{s}\t{s}\n", .{ pure.spec(id).slug, slot.custom[0..slot.custom_len] }) catch return false;
    }
    var cfg_buf: [512]u8 = undefined;
    io.cwdMakePath(paths.configDir(&cfg_buf)) catch {};
    io.cwdWriteFile(.{ .sub_path = file_path, .data = body[0..w.end] }) catch return false;
    return true;
}

/// The path the user set for `id`, copied into `buf`; "" when none.
pub fn customPath(id: Id, buf: []u8) []const u8 {
    mutex.lock();
    defer mutex.unlock();
    loadCustomLocked();
    const slot = slotOf(id);
    const n = @min(slot.custom_len, buf.len);
    @memcpy(buf[0..n], slot.custom[0..n]);
    return buf[0..n];
}

pub const CustomPathError = error{ NotAbsolute, NotFound, SaveFailed };

/// Set or clear ("" clears) the user's own path for `id`. The file must exist.
pub fn setCustomPath(id: Id, raw: []const u8) CustomPathError!void {
    const value = std.mem.trim(u8, raw, " \t\r\n\"");
    if (value.len > 0) {
        if (!pure.validCustomPath(value, os)) return error.NotAbsolute;
        if (!exists(value)) return error.NotFound;
    }
    mutex.lock();
    defer mutex.unlock();
    loadCustomLocked();
    const slot = slotOf(id);
    @memcpy(slot.custom[0..value.len], value);
    slot.custom_len = value.len;
    slot.checked_ms = 0;
    if (!saveCustomLocked()) return error.SaveFailed;
}

// ── Resolution ──

/// Absolute path of Opal's managed copy of `id`, present or not. Null when
/// Opal never installs this tool.
pub fn managedPath(id: Id, buf: []u8) ?[]const u8 {
    const rel = pure.managedRel(id, os);
    if (rel.len == 0) return null;
    var cfg_buf: [512]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ paths.configDir(&cfg_buf), rel }) catch null;
}

const Found = struct { source: Source, path: []const u8 };

/// Everything except the user's custom path and Python's interpreter probe.
fn locate(id: Id, buf: []u8) ?Found {
    var cfg_buf: [512]u8 = undefined;
    const cfg = paths.configDir(&cfg_buf);

    const rel = pure.managedRel(id, os);
    if (rel.len > 0) {
        if (std.fmt.bufPrint(buf, "{s}/{s}", .{ cfg, rel })) |candidate| {
            if (exists(candidate)) return .{ .source = .managed, .path = candidate };
        } else |_| {}
    }
    var legacy: usize = 0;
    while (pure.legacyManagedRel(id, os, legacy)) |legacy_rel| : (legacy += 1) {
        const candidate = std.fmt.bufPrint(buf, "{s}/{s}", .{ cfg, legacy_rel }) catch continue;
        if (exists(candidate)) return .{ .source = .managed, .path = candidate };
    }

    const bundled = pure.bundledName(id, os);
    if (bundled.len > 0) {
        var dir_buf: [1024]u8 = undefined;
        if (io.selfExeDirPath(&dir_buf)) |dir| {
            if (std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, bundled })) |candidate| {
                if (exists(candidate)) return .{ .source = .bundled, .path = candidate };
            } else |_| {}
        } else |_| {}
    }

    var index: usize = 0;
    while (pure.systemCandidate(id, os, index, buf)) |candidate| : (index += 1) {
        if (exists(candidate)) return .{ .source = .system, .path = candidate };
    }

    const path_env = io.getenv("PATH") orelse return null;
    const s = pure.spec(id);
    const names: []const []const u8 = if (s.exe_alt.len > 0) &.{ s.exe, s.exe_alt } else &.{s.exe};
    const on_path = pure.findOnPath(path_env, names, os, null, existsHook, buf) orelse return null;
    return .{ .source = .system, .path = on_path };
}

fn fresh(slot: *const Slot, now: i64) bool {
    if (slot.checked_ms == 0) return false;
    const ttl = if (slot.source == .missing) missing_ttl_ms else found_ttl_ms;
    return now - slot.checked_ms < ttl;
}

/// Absolute path of `id`, or null when it is not on this machine.
pub fn path(id: Id) ?[]const u8 {
    if (comptime mobile) return null;
    const now = io.monotonicMilliTimestamp();
    var custom_buf: [PATH_CAP]u8 = undefined;
    var custom: []const u8 = "";
    {
        mutex.lock();
        defer mutex.unlock();
        loadCustomLocked();
        const slot = slotOf(id);
        if (fresh(slot, now)) return slot.current();
        custom = custom_buf[0..slot.custom_len];
        @memcpy(custom_buf[0..slot.custom_len], slot.custom[0..slot.custom_len]);
    }

    // Filesystem and interpreter probes run without the lock.
    var buf: [PATH_CAP]u8 = undefined;
    var found: ?Found = null;
    if (custom.len > 0 and exists(custom)) {
        found = .{ .source = .custom, .path = custom };
    } else if (id == .python) {
        if (pybin.python()) |interpreter| {
            var managed_buf: [PATH_CAP]u8 = undefined;
            const managed = managedPath(.python, &managed_buf) orelse "";
            found = .{ .source = if (std.mem.eql(u8, interpreter, managed)) .managed else .system, .path = interpreter };
        }
    } else found = locate(id, &buf);

    mutex.lock();
    defer mutex.unlock();
    const slot = slotOf(id);
    slot.publish(if (found) |f| f.source else .missing, if (found) |f| f.path else null);
    slot.checked_ms = @max(now, 1);
    return slot.current();
}

/// What to spawn: the resolved path, or the bare program name so the OS gets a
/// last chance through PATH.
pub fn command(id: Id) []const u8 {
    return path(id) orelse pure.spec(id).exe;
}

pub fn available(id: Id) bool {
    return path(id) != null;
}

/// ffprobe ships beside ffmpeg. Falls back to the bare name.
pub fn ffprobe(buf: []u8) []const u8 {
    const ffmpeg = path(.ffmpeg) orelse return "ffprobe";
    const candidate = pure.sibling(ffmpeg, "ffprobe", buf) orelse return "ffprobe";
    return if (exists(candidate)) candidate else "ffprobe";
}

/// Forget what is known about `id`: after an install, a removal or a custom
/// path change.
pub fn invalidate(id: Id) void {
    if (id == .python) pybin.recheck();
    mutex.lock();
    defer mutex.unlock();
    const slot = slotOf(id);
    slot.checked_ms = 0;
    slot.resetProbe();
}

pub fn invalidateAll() void {
    for (pure.all) |id| invalidate(id);
}

// ── Version probe ──

fn readVersion(id: Id, exe: []const u8, out: []u8) []const u8 {
    var argv: [4][]const u8 = undefined;
    argv[0] = exe;
    const args = pure.spec(id).version_args;
    for (args, 0..) |arg, i| argv[i + 1] = arg;
    var output: [2048]u8 = undefined;
    // yt-dlp's macOS standalone build cold-starts in about 20 s.
    const result = bounded_process.run(argv[0 .. args.len + 1], &output, .{ .timeout_ms = 30_000, .terminate_grace_ms = 150 });
    if (result.failure != .none and result.output.len == 0) return "";
    const version = pure.parseVersion(id, result.output);
    const n = @min(version.len, out.len);
    @memcpy(out[0..n], version[0..n]);
    return out[0..n];
}

/// Resolve `id` and read its version. Blocks on a process; call from a worker.
pub fn probeBlocking(id: Id) void {
    const exe_ref = path(id) orelse return;
    var exe_buf: [PATH_CAP]u8 = undefined;
    const exe = exe_buf[0..exe_ref.len];
    @memcpy(exe, exe_ref);
    {
        mutex.lock();
        defer mutex.unlock();
        const slot = slotOf(id);
        if (slot.probe == .running or slot.probe == .ok or slot.probe == .unusable) return;
        slot.probe = .running;
    }
    var version_buf: [VERSION_CAP]u8 = undefined;
    const version = readVersion(id, exe, &version_buf);

    mutex.lock();
    defer mutex.unlock();
    const slot = slotOf(id);
    // A re-resolve while the probe ran found another file: discard this answer.
    const still = if (slot.current()) |now_path| std.mem.eql(u8, now_path, exe) else false;
    if (!still) {
        slot.probe = .unknown;
        return;
    }
    @memcpy(slot.version[0..version.len], version);
    slot.version_len = version.len;
    slot.probe = if (pure.versionUsable(id, version)) .ok else .unusable;
}

fn probeWorker(id: Id) void {
    probeBlocking(id);
    wake();
}

var probe_queued: [pure.all.len]std.atomic.Value(bool) = @splat(.init(false));

fn queuedWorker(id: Id) void {
    defer probe_queued[@intFromEnum(id)].store(false, .release);
    probeWorker(id);
}

/// Start a background resolve and version read when one is needed. Never
/// blocks; the UI calls it every frame before `snapshot`.
pub fn ensureProbed(id: Id) void {
    if (comptime mobile) return;
    {
        mutex.lock();
        defer mutex.unlock();
        const slot = slotOf(id);
        const now = io.monotonicMilliTimestamp();
        const resolved = fresh(slot, now);
        if (resolved and (slot.source == .missing or slot.probe != .unknown)) return;
    }
    if (probe_queued[@intFromEnum(id)].swap(true, .acq_rel)) return;
    workers.spawn(queuedWorker, .{id}) catch probe_queued[@intFromEnum(id)].store(false, .release);
}

/// The path of `id` when it resolves, runs and is new enough. Blocks on the
/// version read the first time; call from a worker.
pub fn usablePath(id: Id) ?[]const u8 {
    const exe = path(id) orelse return null;
    probeBlocking(id);
    // Another thread may be mid-probe; wait for its answer.
    var waited: usize = 0;
    while (waited < 320) : (waited += 1) {
        {
            mutex.lock();
            defer mutex.unlock();
            const slot = slotOf(id);
            if (slot.probe == .ok) return exe;
            if (slot.probe != .running) return null;
        }
        io.sleep(100 * std.time.ns_per_ms);
    }
    return null;
}

// ── Snapshot for presentation ──

pub const Snapshot = struct {
    id: Id,
    source: Source = .missing,
    probe: Probe = .unknown,
    /// False until the first resolve has finished.
    resolved: bool = false,
    path_buf: [PATH_CAP]u8 = undefined,
    path_len: usize = 0,
    version_buf: [VERSION_CAP]u8 = undefined,
    version_len: usize = 0,

    pub fn pathText(self: *const Snapshot) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    pub fn version(self: *const Snapshot) []const u8 {
        return self.version_buf[0..self.version_len];
    }
    pub fn found(self: *const Snapshot) bool {
        return self.source != .missing;
    }
    /// Found, run and acceptable.
    pub fn ready(self: *const Snapshot) bool {
        return self.found() and self.probe == .ok;
    }
};

/// A copy of what is currently known about `id`. Never touches the filesystem.
pub fn snapshot(id: Id) Snapshot {
    var snap: Snapshot = .{ .id = id };
    mutex.lock();
    defer mutex.unlock();
    const slot = slotOf(id);
    snap.resolved = slot.checked_ms != 0;
    snap.source = slot.source;
    snap.probe = slot.probe;
    if (slot.current()) |p| {
        @memcpy(snap.path_buf[0..p.len], p);
        snap.path_len = p.len;
    }
    @memcpy(snap.version_buf[0..slot.version_len], slot.version[0..slot.version_len]);
    snap.version_len = slot.version_len;
    return snap;
}

/// Presentation wake-up, installed by the host so core does not import state.
var wake_hook: ?*const fn () void = null;

pub fn setWakeHook(hook: *const fn () void) void {
    wake_hook = hook;
}

pub fn wake() void {
    if (wake_hook) |hook| hook();
}
