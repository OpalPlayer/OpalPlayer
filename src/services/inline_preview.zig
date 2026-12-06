//! Muted inline card preview (YouTube feed hover), built on the same contract
//! as search_preview.zig's trailer core: a separate libmpv instance that is
//! never registered in state.app.players, with no config, scripts, history,
//! resume state or input bindings, muted, rendered in software into one small
//! streaming texture. It is a distinct instance because the Search hero's
//! preview is stopped by a per-frame route guard on every non-Search route.
//! UI THREAD ONLY: start/poll/render/stop all touch the render context.
const std = @import("std");
const dvui = @import("dvui");
const c = @import("../core/c.zig").mpv;
const sdl = @import("../core/c.zig").sdl;
const workers = @import("../core/workers.zig");
const allocator = @import("../core/alloc.zig").allocator;

pub const Status = enum { idle, starting, playing, ended, failed };

const frame_width: u32 = 480; // card-sized; a 280-420px tile never needs more
const frame_height: u32 = 270;

var mpv: ?*c.mpv_handle = null;
var renderer: ?*c.mpv_render_context = null;
var pixels: ?[]u8 = null;
var texture: ?dvui.Texture = null;
var frame_ready = false;
var status: Status = .idle;
var owner_key: u64 = 0;

pub fn currentStatus() Status {
    return status;
}

/// Opaque identity of the preview's owner (e.g. a hash of the video id).
pub fn owner() u64 {
    return if (status == .idle) 0 else owner_key;
}

/// True once a decoded frame is available to draw.
pub fn hasFrame() bool {
    return frame_ready and texture != null;
}

/// Replace any running preview with `url`, muted, starting `start_seconds` in.
pub fn start(key: u64, url: []const u8, start_seconds: u32) bool {
    stop();
    if (url.len == 0 or workers.isQuitting()) return false;
    const handle = c.mpv_create() orelse return fail();
    mpv = handle;
    var start_buf: [24]u8 = undefined;
    const start_z = @import("opal-fmt").bufPrintZ(&start_buf, "{d}", .{start_seconds}) catch "0";
    const opts = [_]struct { name: [*:0]const u8, value: [*:0]const u8 }{
        .{ .name = "config", .value = "no" },
        .{ .name = "terminal", .value = "no" },
        .{ .name = "load-scripts", .value = "no" },
        .{ .name = "ytdl", .value = "no" },
        .{ .name = "audio", .value = "no" },
        .{ .name = "audio-file-auto", .value = "no" },
        .{ .name = "sub-auto", .value = "no" },
        .{ .name = "vo", .value = if (@import("build_options").headless) "null" else "libmpv" },
        .{ .name = "mute", .value = "yes" },
        .{ .name = "loop-file", .value = "no" },
        .{ .name = "keep-open", .value = "yes" },
        .{ .name = "idle", .value = "yes" },
        .{ .name = "start", .value = start_z.ptr },
        .{ .name = "save-position-on-quit", .value = "no" },
        .{ .name = "resume-playback", .value = "no" },
        .{ .name = "input-default-bindings", .value = "no" },
        .{ .name = "input-vo-keyboard", .value = "no" },
        .{ .name = "network-timeout", .value = "8" },
        .{ .name = "cache", .value = "yes" },
        .{ .name = "demuxer-max-bytes", .value = "8MiB" },
        .{ .name = "video-timing-offset", .value = "0" },
    };
    for (opts) |opt| if (c.mpv_set_option_string(handle, opt.name, opt.value) < 0) return fail();
    if (c.mpv_initialize(handle) < 0) return fail();
    if (!@import("build_options").headless) {
        var params = [_]c.mpv_render_param{
            .{ .type = c.MPV_RENDER_PARAM_API_TYPE, .data = @constCast(c.MPV_RENDER_API_TYPE_SW) },
            .{ .type = c.MPV_RENDER_PARAM_INVALID, .data = null },
        };
        if (c.mpv_render_context_create(&renderer, handle, &params) < 0) return fail();
        pixels = allocator.alloc(u8, frame_width * frame_height * 4) catch return fail();
    }
    if (!@import("../player/player.zig").loadDetached(handle, .{ .url = url })) return fail();
    owner_key = key;
    status = .starting;
    return true;
}

fn fail() bool {
    destroy();
    status = .failed;
    return false;
}

/// Non-blocking event drain. Call once per frame while a preview may run.
pub fn poll() void {
    const handle = mpv orelse return;
    for (0..32) |_| {
        const event = c.mpv_wait_event(handle, 0);
        if (event == null or event.*.event_id == c.MPV_EVENT_NONE) break;
        switch (event.*.event_id) {
            c.MPV_EVENT_FILE_LOADED => status = .playing,
            c.MPV_EVENT_END_FILE => {
                const end: *const c.mpv_event_end_file = @ptrCast(@alignCast(event.*.data));
                status = if (end.reason == c.MPV_END_FILE_REASON_ERROR) .failed else .ended;
            },
            else => {},
        }
    }
}

/// Draw the latest frame at `width`×`height` (nothing until the first frame,
/// so the thumbnail underneath stays visible while the stream starts).
pub fn render(src: std.builtin.SourceLocation, id: usize, width: f32, height: f32) void {
    if (comptime @import("build_options").headless) return;
    if (width <= 0 or height <= 0) return;
    const ctx = renderer orelse return;
    const buf = pixels orelse return;
    const flags = c.mpv_render_context_update(ctx);
    if (flags & c.MPV_RENDER_UPDATE_FRAME != 0) {
        const size = [2]c_int{ frame_width, frame_height };
        const stride: usize = frame_width * 4;
        const blocking: c_int = 0;
        var params = [_]c.mpv_render_param{
            .{ .type = c.MPV_RENDER_PARAM_SW_SIZE, .data = @constCast(&size) },
            .{ .type = c.MPV_RENDER_PARAM_SW_FORMAT, .data = @constCast("rgb0") },
            .{ .type = c.MPV_RENDER_PARAM_SW_STRIDE, .data = @constCast(&stride) },
            .{ .type = c.MPV_RENDER_PARAM_SW_POINTER, .data = buf.ptr },
            .{ .type = c.MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, .data = @constCast(&blocking) },
            .{ .type = c.MPV_RENDER_PARAM_INVALID, .data = null },
        };
        if (c.mpv_render_context_render(ctx, &params) >= 0) {
            const sdl_renderer: *sdl.SDL_Renderer = @ptrCast(@alignCast(dvui.currentWindow().backend.impl.renderer));
            if (texture == null) {
                if (sdl.SDL_CreateTexture(sdl_renderer, sdl.SDL_PIXELFORMAT_RGBX32, sdl.SDL_TEXTUREACCESS_STREAMING, frame_width, frame_height)) |tex| {
                    _ = sdl.SDL_SetTextureBlendMode(tex, sdl.SDL_BLENDMODE_NONE);
                    _ = sdl.SDL_SetTextureScaleMode(tex, if (@import("../core/platform_pure.zig").sdl3) sdl.SDL_SCALEMODE_LINEAR else sdl.SDL_ScaleModeLinear);
                    texture = .{ .ptr = tex, .width = frame_width, .height = frame_height, .format = .rgbx_32, .interpolation = .linear, .wrap_u = .clamp, .wrap_v = .clamp };
                }
            }
            if (texture) |tex| {
                const ptr: *sdl.SDL_Texture = @ptrCast(@alignCast(tex.ptr));
                frame_ready = @import("../core/sdl_result_pure.zig").succeeded(sdl.SDL_UpdateTexture(ptr, null, buf.ptr, frame_width * 4));
            }
        }
    }
    if (frame_ready) if (texture) |tex| {
        _ = dvui.image(src, .{ .source = .{ .texture = tex } }, .{ .id_extra = id, .min_size_content = .{ .w = width, .h = height }, .max_size_content = .{ .w = width, .h = height }, .expand = .both });
    };
    if (status == .playing or status == .starting) @import("../ui/components.zig").animatedRefresh(33_000);
}

fn destroy() void {
    if (renderer) |ctx| c.mpv_render_context_free(ctx);
    renderer = null;
    if (mpv) |ctx| c.mpv_terminate_destroy(ctx);
    mpv = null;
    if (pixels) |buf| allocator.free(buf);
    pixels = null;
    if (texture) |tex| {
        if (dvui.current_window != null) dvui.textureDestroyLater(tex);
    }
    texture = null;
    frame_ready = false;
}

pub fn stop() void {
    if (status == .idle and mpv == null) return;
    destroy();
    status = .idle;
    owner_key = 0;
}

pub fn deinit() void {
    stop();
}
