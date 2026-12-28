//! iOS host frame. Startup, service ticks, page shell, pages and overlays are
//! the desktop implementations; this file only supplies safe-area layout, the
//! touch-sized player chrome and the UIKit callbacks.
const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const theme = @import("theme.zig");
const components = @import("components.zig");
const icons = @import("icons").tvg.lucide;
const io = @import("../core/io_global.zig");
const layout = @import("mobile_layout_pure.zig");
const host = @import("../mobile/host.zig");
const power = @import("../core/power.zig");
var first_frame = true;

pub fn init() void {
    dvui.scroll_speed = 60;
    @import("../core/logs.zig").logs_allocator = @import("../core/alloc.zig").allocator;
    state.app.page_shell_enabled = true;
    // Desktop startup: workers, paths, DB, config, history, torrent session,
    // catalog warmup. Desktop-only helpers are gated inside coreInit.
    // Bundled resources (source catalog, CA roots) live in the app bundle;
    // desktop's detectResourceRoot probes do not apply on iOS.
    const res = std.mem.span(host.resourceDir());
    const n = @min(res.len, state.app.resource_root.len);
    @memcpy(state.app.resource_root[0..n], res[0..n]);
    state.app.resource_root_len = n;
    @import("../main.zig").coreInit() catch |err| std.log.err("coreInit: {t}", .{err});
    state.app.router.navigate(.home);
}

// Release temporary service and input buffers before entering nested views.
// Inlining this work into frame retained hundreds of KiB on the iPhone stack.
noinline fn updateBeforeRender() void {
    @import("../app_services.zig").tickEarly();
    @import("../app_services.zig").tickServices();
    @import("ui.zig").pollFileOpen();
    if (comptime @import("builtin").os.tag == .ios) {
        power.keeps_video = @import("ios_pip.zig").active;
        @import("../services/ai_chat.zig").ensureInit();
        const shortcut = opal_ios_take_shortcut();
        const targeted = shortcut != 0 or state.app.dropped_file_ready.load(.acquire) or (host.uiTest() and !@import("ios_uitest.zig").wantsResumePrompt());
        if (targeted) state.app.resume_prompt_checked = true;
        @import("../main.zig").offerResume(targeted);
        @import("ui_restore.zig").tick(targeted);
        if (shortcut != 0) handleShortcut(shortcut);
        @import("../services/handoff.zig").tick();
        const recorder = @import("../services/recorder.zig");
        @import("../services/recorder.zig").tick();
        if (recorder.next_wake_us) |us| dvui.timer(dvui.Id.extendId(null, @src(), 0), us);
        recorder.next_wake_us = null;
    }
    drainOpenRequest();
    @import("../app_services.zig").tickPlayers();
    for (dvui.events()) |event| {
        if (event.evt != .mouse) continue;
        const me = event.evt.mouse;
        // dvui synthesizes a `.position` event every frame (and `.focus` from
        // presses); counting them as activity kept the player chrome up forever
        // on touch devices. Only real input (press/release/motion/wheel) counts.
        if (me.action == .position or me.action == .focus) continue;
        power.noteInput(io.monotonicMilliTimestamp());
        const now = io.milliTimestamp();
        if (state.app.router.current == .player and me.button.pointer() and (me.action == .press or me.action == .release)) {
            const in_chrome = @import("footer.zig").pickerOpen() or @import("footer.zig").mouseInControlPanel(me.p) or @import("shell.zig").mouseInPlayerTopChrome(me.p);
            // A tap on the video toggles the chrome (press decides; the
            // matching release must not revive it). Taps on chrome keep it.
            if (me.action == .press) {
                const autohide = @import("chrome_autohide.zig");
                state.app.last_mouse_move_ms = layout.tapActivity(now, state.app.last_mouse_move_ms, in_chrome, autohide.DEFAULT_THRESHOLD_MS, autohide.FADE_MS);
            } else if (in_chrome) {
                state.app.last_mouse_move_ms = now;
            }
            continue;
        }
        state.app.last_mouse_move_ms = now;
    }
    @import("../app_services.zig").tickPlayback();
    @import("../player/media_remote.zig").frameTick();
    if (comptime @import("builtin").os.tag == .ios) @import("input.zig").processGlobalInputs();
    // A flick outlives the touch: keep the touch rate until the list stops,
    // instead of dropping it to the idle rate while it is still moving.
    if (comptime @hasDecl(dvui.ScrollContainerWidget, "takeCoasting"))
        if (dvui.ScrollContainerWidget.takeCoasting()) power.noteInput(io.monotonicMilliTimestamp());
    // Sample once after input and player events, before drawing.
    host.setFrameRate(power.update().frames);
    if (power.recheck_ms) |ms| dvui.timer(dvui.Id.extendId(null, @src(), 0), ms * 1000);
    if (comptime @import("builtin").os.tag == .ios) {
        @import("ios_pip.zig").tick();
        adaptVideo();
        scheduleEventPoll();
    }
    if (comptime host.ui_test_supported) if (host.uiTest()) @import("ios_uitest.zig").tick();
    @import("../main.zig").flushPendingWrites();
    if (host.takeBack()) handleBack();
}

pub fn frame() !dvui.App.Result {
    @import("native_browser.zig").beginFrame();
    defer @import("native_browser.zig").endFrame();
    updateBeforeRender();

    var safe: layout.Insets = .{};
    var keyboard: f32 = 0;
    host.safeArea(&safe.top, &safe.bottom, &safe.left, &safe.right, &keyboard);
    const screen = dvui.windowRect();
    const viewport = layout.fit(screen.w, screen.h, safe);
    // Edge to edge; only the cutout and keyboard reserve space.
    const edges = layout.fit(screen.w, screen.h, layout.immersive(safe, keyboard)).insets;
    // Player: the video ignores the cutout insets; only its chrome honours them.
    const video_insets = layout.fit(screen.w, screen.h, layout.playerVideoInsets(state.app.router.current == .player, edges)).insets;

    // DVUI's window accepts one expanding child. Banners and toasts
    // share the viewport with the page instead of being laid out below it.
    var layers = dvui.overlay(@src(), .{ .expand = .both });
    defer layers.deinit();
    const audio = @import("builtin").os.tag == .ios and @import("ios_audio.zig").render();
    if (audio) {
        @import("shell.zig").setPlayerTopChrome(.{});
    } else if (state.app.router.current == .player) {
        try renderPlayer(viewport, video_insets, layout.playerChromeInsets(edges));
    } else {
        // The strip beside the Dynamic Island holds the shell's brand/menu
        // row (shell.cutout_band) instead of sitting empty.
        const shell = @import("shell.zig");
        shell.cutout_band = edges.top;
        // Phones: the bottom tab bar's fill runs under the home indicator.
        shell.safe_bottom = safe.bottom;
        shell.host_insets = .{ .top = 0, .bottom = edges.bottom, .left = edges.left, .right = edges.right };
        var root = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.colors.bg_app },
            .padding = .{ .x = edges.left, .y = 0, .w = edges.right, .h = edges.bottom },
        });
        defer root.deinit();
        var scale_w = dvui.scale(@src(), .{ .scale = &state.app.ui_scale }, .{ .expand = .both });
        defer scale_w.deinit();
        @import("profiles_ui.zig").renderPicker();
        try @import("shell.zig").render();
    }
    renderOverlays();
    if (comptime @import("builtin").os.tag == .ios) {
        for (state.app.players.items) |p| {
            const hidden = !p.video_drawn and !(@import("builtin").os.tag == .ios and @import("ios_pip.zig").active(p));
            p.video_drawn = false;
            if (hidden == p.video_hidden.load(.monotonic)) continue;
            p.video_hidden.store(hidden, .release);
            if (!hidden) p.render_wake.set(io.io());
        }
    }

    if (first_frame) {
        first_frame = false;
        host.ready();
    }
    return .ok;
}

/// UIKit picker/link callbacks only publish a bounded path. The owner frame
/// runs the same universal open as a desktop drop (files, URLs, magnets,
/// .torrent, comics, playlists); it creates the player on demand.
/// Android Back: same navigation as the on-screen back button, else background.
fn handleBack() void {
    if (goBack()) @import("../mobile/haptics.zig").play(.tap);
}

/// One level up. False when there was nowhere to go.
fn goBack() bool {
    const r = &state.app.router;
    // A dialog covers everything else, so it goes first.
    if (@import("components.zig").dismissTopSheet()) return true;
    // Back dismisses an open playback popover before navigating.
    if (@import("footer.zig").pickerOpen()) {
        @import("footer.zig").closePickers();
        return true;
    }
    // ...and an open Browse/More hub (phone tab bar).
    if (@import("shell.zig").closePhoneHub()) return true;
    // ...and an open comic: the phone tab bar is hidden while reading, so Back
    // has to be a way out of the reader, not out of the app.
    if (r.current == .browse and state.app.browse_source == .Comics and @import("../services/comics.zig").dismissReader()) return true;
    // ...and an open title, channel or Settings section: these are drawn inside
    // their page, so the router does not know about them.
    const dismissed = switch (r.current) {
        .browse => switch (state.app.browse_source) {
            .TMDB => @import("../services/tmdb.zig").dismissDetail(),
            .Anime => @import("../services/anime.zig").dismissDetail(),
            .Drama => @import("../services/drama.zig").dismissDetail(),
            .Podcasts => @import("../services/podcasts.zig").dismissDetail(),
            .Novels => @import("../services/novels.zig").dismissDetail(),
            .YouTube => @import("../services/youtube.zig").dismissDetail(),
            else => false,
        },
        .settings => @import("settings/phone.zig").dismissDetail(),
        else => false,
    };
    if (dismissed) return true;
    switch (@import("../mobile/android_pure.zig").backAction(r.current == .player, r.canGoBack())) {
        .leave_player => r.leavePlayer(),
        .go_back => r.goBack(),
        .background => {
            host.moveTaskToBack();
            return false;
        },
    }
    return true;
}

fn drainOpenRequest() void {
    var buf: [2048]u8 = undefined;
    var len: usize = 0;
    if (state.app.dropped_file_ready.load(.acquire)) {
        state.app.dropped_file_lock.lock();
        if (state.app.dropped_file_ready.swap(false, .acq_rel)) {
            len = @min(state.app.dropped_file_len, buf.len);
            @memcpy(buf[0..len], state.app.dropped_file_path[0..len]);
        }
        state.app.dropped_file_lock.unlock();
    }
    if (len == 0 or std.ascii.startsWithIgnoreCase(buf[0..len], "opal://")) return;
    state.app.last_mouse_move_ms = io.milliTimestamp();
    @import("../services/browser.zig").loadContent(buf[0..len]);
}

/// Player Back control, for the UI walk's simulated tap.
pub var back_button_rect: dvui.Rect.Physical = .{};

/// Full-bleed video. Transport sits on the bottom edge (the home indicator
/// auto-hides) and Back sits beside the Dynamic Island.
fn renderPlayer(viewport: layout.Viewport, video: layout.Insets, edges: layout.Insets) !void {
    var stage = dvui.overlay(@src(), .{ .expand = .both, .min_size_content = .{ .w = viewport.width, .h = viewport.height }, .max_size_content = .{ .w = viewport.width, .h = viewport.height }, .background = true, .color_fill = .{ .color = theme.colors.bg_app } });
    defer stage.deinit();
    // Desktop renderPage(.player) minus its full-bleed overlays.
    {
        var video_layer = dvui.overlay(@src(), .{ .expand = .both, .margin = .{ .x = video.left, .y = video.top, .w = video.right, .h = video.bottom } });
        defer video_layer.deinit();
        if (@import("builtin").os.tag == .ios and state.app.lang_learn_enabled) {
            var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .padding = .{ .x = edges.left, .y = edges.top, .w = edges.right, .h = edges.bottom + layout.BAR_HEIGHT } });
            defer column.deinit();
            try @import("shell.zig").renderPlayerContent();
            const learning = @import("../services/lang_learn.zig");
            learning.pollSubtitle();
            learning.renderSubtitleBar();
        } else try @import("shell.zig").renderPlayerContent();
    }
    {
        // Full-width layer: the bar paints edge to edge and pads its own
        // content by the cutout insets (footer.mobile_side_inset).
        @import("footer.zig").mobile_side_inset = edges;
        var controls = dvui.overlay(@src(), .{ .expand = .both, .margin = .{ .x = 0, .y = 0, .w = 0, .h = edges.bottom } });
        defer controls.deinit();
        @import("live_tv_osd.zig").render();
        @import("footer.zig").renderLiquidGlassOverlay();
        @import("footer.zig").renderStatsOverlay();
        @import("skip_overlay.zig").render();
    }
    // Back floats over the video (overlay child, wrapped to its own size) and
    // fades/hides with the transport bar; hidden it must not catch taps either.
    const vis = @import("footer.zig").chromeOpacityNow();
    if (vis <= 0) {
        back_button_rect = .{};
        @import("shell.zig").setPlayerTopChrome(.{});
        return;
    }
    const prev_alpha = dvui.alpha(vis);
    defer dvui.alphaSet(prev_alpha);
    const top = layout.bandOffset(edges.top, layout.MIN_TOUCH);
    // Left edge matches the transport bar's content edge (cutout inset only).
    var top_bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0, .gravity_y = 0, .margin = .{ .x = edges.left, .y = top, .w = 0, .h = 0 } });
    defer top_bar.deinit();
    if (components.iconButtonTouch(@src(), icons.@"chevron-left", "Back to browsing", layout.MIN_TOUCH, layout.BAR_ICON)) state.app.router.leavePlayer();
    back_button_rect = top_bar.data().borderRectScale().r;
    if (comptime @import("builtin").os.tag == .ios) {
        const mode = state.videoFrameMode();
        const fill = mode.* == .cover;
        if (components.iconButtonTouch(@src(), if (fill) icons.@"minimize-2" else icons.@"maximize-2", if (fill) "Fit video" else "Fill screen", layout.MIN_TOUCH, layout.BAR_ICON)) {
            mode.* = if (fill) .fit else .cover;
            if (!host.uiTest()) state.markConfigDirty();
            state.showToast(if (fill) "Fit video" else "Fill screen");
            dvui.refresh(null, @src(), null);
        }
        // The automated Back tap targets only the first control.
        back_button_rect.w = @min(back_button_rect.w, layout.MIN_TOUCH * dvui.windowNaturalScale());
    }
    @import("shell.zig").setPlayerTopChrome(top_bar.data().borderRectScale().r);
}

/// Same floating layer as the desktop frame (main.zig), minus desktop-only
/// dialogs (dependency setup, updater).
fn renderOverlays() void {
    // First run: same welcome as desktop, incl. "Install starter sources" —
    // without it a fresh install has no torrent indexers at all.
    @import("onboarding.zig").render();
    @import("metadata_dialog.zig").renderMetadataDialog();
    @import("../services/search.zig").renderNsfwModal();
    const settings = @import("settings.zig");
    @import("../services/projectjav.zig").renderModal();
    settings.renderSettingsModal();
    if (comptime @import("builtin").os.tag == .ios) settings.renderCheatSheet();
    settings.renderMediaInfo();
    @import("command_palette.zig").render();
    @import("footer.zig").renderSubPicker();
    @import("babel_ui.zig").renderRecapCard();
    @import("ui.zig").renderWorkspaceModals();
    @import("footer.zig").renderResumePrompt();
    @import("ui.zig").renderToast();
}

extern fn opal_ios_take_shortcut() c_int;

fn handleShortcut(action: c_int) void {
    const app = &state.app;
    switch (action) {
        1 => app.router.navigate(.home),
        2 => app.router.navigate(.search),
        3 => app.router.navigate(.library),
        4 => app.router.navigate(.downloads),
        5...7 => {
            if (app.active_player_idx >= app.players.items.len) {
                app.router.navigate(.home);
                return;
            }
            const p = app.players.items[app.active_player_idx];
            if (p.current_url_len == 0) return;
            if (action != 7) app.router.navigate(.player);
            if (action != 5) {
                const mpv = @import("../core/c.zig").mpv;
                var pause: c_int = @intFromBool(action == 7);
                _ = mpv.mpv_set_property_async(p.mpv_ctx, 0, "pause", mpv.MPV_FORMAT_FLAG, &pause);
            }
        },
        else => return,
    }
    app.last_mouse_move_ms = io.milliTimestamp();
}

/// Bound redraws while only audio is advancing (see eventPollMs). The timer is
/// armed before the deadline is published, so suppressed events always drain.
fn scheduleEventPoll() void {
    const app = &state.app;
    var wait: ?i32 = null;
    if (app.active_player_idx < app.players.items.len) {
        const p = app.players.items[app.active_player_idx];
        const now = io.monotonicMilliTimestamp();
        const visible = @import("../core/power_policy_pure.zig").playingVideo(now, p.last_frame_publish_ms.load(.acquire), p.cached_paused);
        wait = @import("../core/power_policy_pure.zig").eventPollMs(p.current_url_len > 0 and !p.cached_paused, p.is_loading or p.cached_paused_for_cache or p.load_error_len > 0, visible, app.router.current == .player);
        if (wait) |ms| dvui.timer(dvui.Id.extendId(null, @src(), 0), ms * 1000);
    }
    const deadline: i64 = if (wait) |ms| io.monotonicMilliTimestamp() + ms else 0;
    const previous = @import("../player/player.zig").event_poll_deadline_ms.swap(deadline, .acq_rel);
    // No timer follows this frame: drain an event suppressed while it ran.
    if (deadline == 0 and previous != 0) dvui.refresh(null, @src(), null);
}

extern fn opal_ios_battery_low() bool;
fn adaptVideo() void {
    const Monitor = struct {
        var serial: u64 = 0;
        var next: i64 = 0;
        var control: @import("../core/playback_health_pure.zig").Adaptation = .{};
    };
    const app = &state.app;
    if (app.active_player_idx >= app.players.items.len) return;
    const p = app.players.items[app.active_player_idx];
    if (!app.youtube_adaptive or p.audio_only_intent or !p.youtube_streams.hls or p.cached_paused or p.is_loading or p.load_error_len != 0) {
        Monitor.control.stalled = null;
        Monitor.control.healthy = null;
        return;
    }
    const now = io.monotonicMilliTimestamp();
    if (Monitor.serial != p.load_serial) {
        Monitor.control = .{};
        Monitor.serial = p.load_serial;
        Monitor.next = now;
    }
    if (now < Monitor.next or p.last_seen_pos <= 1 or p.cached_duration <= 0 or p.cached_duration - p.last_seen_pos < 10) return;
    Monitor.next = now + 1000;
    if (Monitor.control.choose(now, power.thermalState(), power.lowPowerMode() or opal_ios_battery_low(), p.cached_paused_for_cache, p.youtube_active_height, .{ p.youtubeQualityAvailable(0), p.youtubeQualityAvailable(1), p.youtubeQualityAvailable(2) })) |tier| {
        p.adaptYoutube(tier);
    }
}
