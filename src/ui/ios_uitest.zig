//! Headless Simulator UI/feature walk (`--ui-test`). Drives the SHARED desktop
//! pages through the same state calls their buttons make, checks real state,
//! and prints `OPAL_UITEST_SHOT <name>` so scripts/ios-uitest.py captures a
//! screenshot. One line per check: `OPAL_UITEST <name> pass|fail <detail>`.
const std = @import("std");
const dvui = @import("dvui");
const state = @import("../core/state.zig");
const io = @import("../core/io_global.zig");
const pure = @import("ios_uitest_pure.zig");

var step: usize = 0;
var started_ms: i64 = 0;
var step_ms: i64 = 0;
var entered = false;
var failures: usize = 0;
var done_logged = false;

const Step = struct {
    name: []const u8,
    /// Runs once when the step starts.
    enter: *const fn () void,
    /// Polled each frame; true once the step's condition holds.
    ready: *const fn () bool,
    timeout_ms: i64,
};

extern fn opal_ios_phone_check() bool;
extern fn opal_ios_music_check() bool;

// Explicit opt-in live test. Keep the offline phone walk independent of providers.
const music_service = @import("../services/music_subsonic.zig");
const music_steps = [_]Step{
    .{ .name = "music_search", .enter = musicSearch, .ready = musicResults, .timeout_ms = 25_000 },
    .{ .name = "music_play", .enter = musicPlay, .ready = musicPlaying, .timeout_ms = 25_000 },
    .{ .name = "music_art", .enter = always_enter, .ready = musicArt, .timeout_ms = 12_000 },
    .{ .name = "music_pause", .enter = musicToggle, .ready = musicPaused, .timeout_ms = 3_000 },
    .{ .name = "music_seek", .enter = musicSeek, .ready = musicSought, .timeout_ms = 6_000 },
    .{ .name = "music_resume", .enter = musicToggle, .ready = musicPlaying, .timeout_ms = 6_000 },
    .{ .name = "music_lyrics", .enter = musicLyrics, .ready = musicLines, .timeout_ms = 5_000 },
    .{ .name = "music_wide", .enter = rotateLandscape, .ready = isLandscape, .timeout_ms = 5_000 },
    .{ .name = "music_portrait", .enter = enterPortrait, .ready = isPortrait, .timeout_ms = 5_000 },
    .{ .name = "music_shuffle", .enter = musicShuffle, .ready = shuffled, .timeout_ms = 3_000 },
    .{ .name = "music_repeat", .enter = musicRepeat, .ready = repeated, .timeout_ms = 3_000 },
    .{ .name = "music_next", .enter = musicNext, .ready = musicPlaying, .timeout_ms = 20_000 },
    .{ .name = "music_previous", .enter = musicPrevious, .ready = musicPlaying, .timeout_ms = 20_000 },
    .{ .name = "music_advance", .enter = musicEnd, .ready = musicPlaying, .timeout_ms = 24_000 },
    .{ .name = "youtube_music_search", .enter = youtubeMusicSearch, .ready = musicResults, .timeout_ms = 25_000 },
    .{ .name = "youtube_music_play", .enter = musicPlay, .ready = musicPlaying, .timeout_ms = 35_000 },
};
extern fn opal_audio_test(tag: c_int) bool;
fn musicArt() bool {
    return opal_audio_test(0);
}
fn musicToggle() void {
    _ = opal_audio_test(2);
}
fn musicPaused() bool {
    return state.app.active_player_idx < state.app.players.items.len and state.app.players.items[state.app.active_player_idx].cached_paused;
}
fn musicSeek() void {
    _ = opal_audio_test(5);
}
fn musicSought() bool {
    if (!musicPaused()) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.cached_duration > 0 and @abs(p.last_seen_pos - p.cached_duration * 0.25) < 2;
}
fn musicLyrics() void {
    _ = opal_audio_test(6);
}
fn musicLines() bool {
    return opal_audio_test(7);
}
fn rotateLandscape() void {
    opal_ios_set_landscape(true);
}
const music_queue = @import("../services/music_queue_ios.zig");
fn musicShuffle() void {
    _ = opal_audio_test(8);
}
fn shuffled() bool {
    return music_queue.shuffled and music_queue.count > 1;
}
fn musicRepeat() void {
    _ = opal_audio_test(9);
}
fn repeated() bool {
    return music_queue.repeat == .all;
}
fn musicPrevious() void {
    if (state.app.active_player_idx < state.app.players.items.len) previous_music_serial = state.app.players.items[state.app.active_player_idx].load_serial;
    _ = opal_audio_test(10);
}
fn musicEnd() void {
    if (state.app.active_player_idx < state.app.players.items.len) previous_music_serial = state.app.players.items[state.app.active_player_idx].load_serial;
    _ = opal_audio_test(11);
}
fn musicNext() void {
    if (state.app.active_player_idx < state.app.players.items.len) previous_music_serial = state.app.players.items[state.app.active_player_idx].load_serial;
    _ = opal_audio_test(4);
}
fn youtubeMusicSearch() void {
    _ = music_service.selectSource(music_service.SRC_YOUTUBE);
    music_service.searchMusic("Kesariya");
}
var previous_music_serial: u64 = 0;
fn musicSearch() void {
    _ = music_service.selectSource(music_service.SRC_JIOSAAVN);
    music_service.searchMusic("Kesariya");
}
fn musicResults() bool {
    return music_service.resultCount() > 0 and !state.app.music.is_loading.load(.acquire);
}
fn musicPlay() void {
    if (state.app.active_player_idx < state.app.players.items.len) previous_music_serial = state.app.players.items[state.app.active_player_idx].load_serial;
    if (musicResults()) music_service.playSong(0);
}
fn musicPlaying() bool {
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.load_serial != previous_music_serial and p.audio_only_intent and !p.is_loading and !p.cached_paused and p.last_seen_pos >= 2 and p.cached_duration > 5;
}

// Never install sources, submit searches or open network media in this walk.
const phone_steps = [_]Step{
    .{ .name = "home", .enter = enterHome, .ready = always, .timeout_ms = 3_000 },
    .{ .name = "week_open", .enter = tapWeek, .ready = weekOpen, .timeout_ms = 3_000 },
    .{ .name = "week_close", .enter = tapWeek, .ready = weekClosed, .timeout_ms = 3_000 },
    .{ .name = "tabs_hide", .enter = swipeUp, .ready = tabsHidden, .timeout_ms = 2_000 },
    .{ .name = "tabs_reveal", .enter = swipeDown, .ready = tabsVisible, .timeout_ms = 2_000 },
    .{ .name = "tab_library", .enter = tapLibraryTab, .ready = onLibrary, .timeout_ms = 4_000 },
    .{ .name = "browse_hub", .enter = tapBrowseTab, .ready = browseHubOpen, .timeout_ms = 4_000 },
    .{ .name = "browse_tile", .enter = tapWatchingTile, .ready = watchingOpen, .timeout_ms = 4_000 },
    .{ .name = "more_hub", .enter = tapMore, .ready = moreOpen, .timeout_ms = 3_000 },
    .{ .name = "settings", .enter = tapSettings, .ready = onSettings, .timeout_ms = 3_000 },
    .{ .name = "downloads", .enter = enterDownloads, .ready = onDownloads, .timeout_ms = 3_000 },
    .{ .name = "queue", .enter = enterQueue, .ready = onQueue, .timeout_ms = 3_000 },
    .{ .name = "search", .enter = enterSearch, .ready = onSearch, .timeout_ms = 3_000 },
    .{ .name = "landscape", .enter = enterLandscape, .ready = isLandscape, .timeout_ms = 5_000 },
    .{ .name = "tabs_landscape_hide", .enter = swipeUp, .ready = tabsHidden, .timeout_ms = 2_000 },
    .{ .name = "tabs_edge", .enter = tapBottomEdge, .ready = tabsVisible, .timeout_ms = 2_000 },
    .{ .name = "browse_landscape", .enter = tapBrowseTab, .ready = browseHubOpen, .timeout_ms = 4_000 },
    .{ .name = "player_file", .enter = enterPlayerFile, .ready = playing, .timeout_ms = 8_000 },
    .{ .name = "frame_toggle", .enter = tapFrame, .ready = frameChanged, .timeout_ms = 2_000 },
    .{ .name = "frame_restore", .enter = tapFrame, .ready = frameChanged, .timeout_ms = 2_000 },
    .{ .name = "options_landscape", .enter = tapOptions, .ready = landscapeOptions, .timeout_ms = 3_000 },
    .{ .name = "portrait", .enter = enterPortrait, .ready = portraitOptions, .timeout_ms = 5_000 },
    .{ .name = "audio_tracks", .enter = tapAudio, .ready = audioOpen, .timeout_ms = 3_000 },
    .{ .name = "subtitle_tracks", .enter = tapSubtitles, .ready = subtitlesOpen, .timeout_ms = 3_000 },
    .{ .name = "subtitle_close", .enter = tapSubtitles, .ready = pickerClosed, .timeout_ms = 3_000 },
    .{ .name = "power_start", .enter = restartPlayer, .ready = powerPlaying, .timeout_ms = 10_000 },
    .{ .name = "power_hidden", .enter = hideVideo, .ready = hiddenPlayback, .timeout_ms = 2_000 },
    .{ .name = "power_return", .enter = showVideo, .ready = visiblePlayback, .timeout_ms = 2_000 },
    .{ .name = "resume_home", .enter = enterHome, .ready = onResumeHome, .timeout_ms = 3_000 },
    .{ .name = "seek_start", .enter = resumeTestItem, .ready = seekReady, .timeout_ms = 10_000 },
    .{ .name = "seek_forward", .enter = seekForward, .ready = soughtForward, .timeout_ms = 3500 },
    .{ .name = "seek_back", .enter = seekBack, .ready = soughtBack, .timeout_ms = 3500 },
    .{ .name = "seek_pause", .enter = toggleTestPlayback, .ready = testPaused, .timeout_ms = 2500 },
    .{ .name = "seek_paused", .enter = seekForward, .ready = soughtPaused, .timeout_ms = 3500 },
    .{ .name = "seek_play", .enter = toggleTestPlayback, .ready = continuedPlayback, .timeout_ms = 3500 },
};

// Send the same touch sequence as a pan, away from interactive poster art.
fn swipe(dy: f32) void {
    const win = dvui.currentWindow();
    const x = 0.02;
    const y = 0.54;
    _ = win.addEventPointer(.{ .button = .touch0, .action = .press, .xynorm = .{ .x = x, .y = y } }) catch return;
    _ = win.addEventTouchMotion(.touch0, x, y + dy, 0, dy) catch return;
    _ = win.addEventPointer(.{ .button = .touch0, .action = .release, .xynorm = .{ .x = x, .y = y + dy } }) catch return;
}
fn swipeUp() void {
    swipe(-0.14);
}
fn swipeDown() void {
    swipe(0.14);
}
fn tabsHidden() bool {
    return state.app.router.current == .home and @import("shell.zig").phoneTabBounds(.library).h == 0;
}
fn tapBottomEdge() void {
    const px = dvui.windowRectPixels();
    tapRect(.{ .x = px.w / 2 - 1, .y = px.h - 12 * dvui.windowNaturalScale(), .w = 2, .h = 2 });
}
fn tabsVisible() bool {
    releaseTap();
    const height = @import("shell.zig").phoneTabBounds(.library).h / (dvui.windowNaturalScale() * state.app.ui_scale);
    return state.app.router.current == .home and @abs(height - @import("phone_nav_pure.zig").MIN_TOUCH) < 1;
}

fn tapWeek() void {
    tapRect(@import("home_calendar.zig").phone_bounds);
}
fn weekOpen() bool {
    releaseTap();
    return @import("home_calendar.zig").phone_open;
}
fn weekClosed() bool {
    releaseTap();
    return !@import("home_calendar.zig").phone_open;
}
fn tapMore() void {
    tapRect(@import("shell.zig").phoneTabBounds(.more));
}
fn moreOpen() bool {
    releaseTap();
    return @import("shell.zig").phoneHubOpen() == .more;
}
fn tapSettings() void {
    tapRect(@import("shell.zig").settings_row_bounds);
}
fn onSettings() bool {
    releaseTap();
    return state.app.router.current == .settings and @import("shell.zig").phoneHubOpen() == .none;
}
fn onDownloads() bool {
    return state.app.router.current == .downloads;
}
fn enterQueue() void {
    state.app.router.navigate(.queue);
}
fn onQueue() bool {
    return state.app.router.current == .queue;
}
fn enterSearch() void {
    state.app.router.navigate(.search);
}
fn onSearch() bool {
    return state.app.router.current == .search;
}
fn tapPicker(kind: @import("footer.zig").PickerKind) void {
    wakeChrome();
    tapRect(@import("footer.zig").anchorFor(kind).scale(dvui.windowNaturalScale(), dvui.Rect.Physical));
}
fn tapAudio() void {
    tapPicker(.audio);
}
fn tapSubtitles() void {
    tapPicker(.sub);
}
fn pickerIs(kind: @import("footer.zig").PickerKind) bool {
    releaseTap();
    return state.app.router.current == .player and @import("footer.zig").open_picker == kind;
}
fn audioOpen() bool {
    return pickerIs(.audio);
}
fn subtitlesOpen() bool {
    return pickerIs(.sub);
}
fn pickerClosed() bool {
    return pickerIs(.none);
}

var before_frame: state.VideoFillMode = .fit;
fn tapFrame() void {
    wakeChrome();
    before_frame = state.videoFrameMode().*;
    var r = @import("ios_frame.zig").back_button_rect;
    r.x += r.w;
    tapRect(r);
}
fn frameChanged() bool {
    wakeChrome();
    releaseTap();
    return isLandscape() and playing() and state.videoFrameMode().* != before_frame;
}

fn tapOptions() void {
    tapPicker(.more);
}
var last_bounds: dvui.Rect.Physical = .{};
var stable_since: i64 = 0;
fn optionsFit() bool {
    const footer = @import("footer.zig");
    wakeChrome();
    releaseTap();
    const panel = @import("pickers.zig").optionsBounds();
    const bar = footer.anchorFor(.more).scale(dvui.windowNaturalScale(), dvui.Rect.Physical);
    const now = io.milliTimestamp();
    if (!std.meta.eql(panel, last_bounds)) {
        last_bounds = panel;
        stable_since = now;
    }
    return footer.open_picker == .more and panel.w > 0 and panel.h > 0 and panel.x >= 0 and panel.y >= 0 and
        panel.x + panel.w <= dvui.windowRectPixels().w + 1 and panel.y + panel.h <= bar.y + 1 and now - stable_since >= 800;
}
fn landscapeOptions() bool {
    return optionsFit() and isLandscape();
}
fn portraitOptions() bool {
    return optionsFit() and isPortrait();
}
fn onResumeHome() bool {
    return state.app.router.current == .home;
}
var before_resume: u64 = 0;
var saved_before_open: f64 = 0;
fn resumeTestItem() void {
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.load_serial != power_serial) return;
    before_resume = p.load_serial;
    // Use the Continue Watching handler without modifying any saved shelf.
    const link = p.current_url[0..p.current_url_len];
    var item: @import("../services/library_pure.zig").LibraryItem = .{};
    if (link.len == 0 or link.len > item.deep_link.len) return;
    @memcpy(item.deep_link[0..link.len], link);
    item.deep_link_len = link.len;
    @memcpy(item.kind[0..5], "movie");
    item.kind_len = 5;
    saved_before_open = @import("../services/history.zig").getPlaybackPosition(link);
    @import("home.zig").openLibItem(&item);
}
fn toggleTestPlayback() void {
    wakeChrome();
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    state.app.players.items[state.app.active_player_idx].togglePause();
}
fn testPaused() bool {
    return playing() and state.app.players.items[state.app.active_player_idx].cached_paused;
}
fn soughtPaused() bool {
    return soughtForward() and testPaused();
}
fn continuedPlayback() bool {
    if (!playing()) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    const advanced = p.last_seen_pos - p.cached_duration * 0.62;
    return !p.cached_paused and !p.cached_paused_for_cache and advanced > 0.5 and advanced < 6 and
        p.published_frames.load(.acquire) -% frames_before_seek >= 6;
}
fn seekReady() bool {
    wakeChrome();
    if (!playing() or state.app.router.current != .player) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    if (p.load_serial == before_resume or p.cached_paused or p.video_hidden.load(.acquire) or
        @import("footer.zig").seekBoundsForTest().w <= 0) return false;
    return p.last_seen_pos < 5;
}
var frames_before_seek: u32 = 0;
fn dragSeek(from: f32, to: f32) void {
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    frames_before_seek = state.app.players.items[state.app.active_player_idx].published_frames.load(.acquire);
    wakeChrome();
    const r = @import("footer.zig").seekBoundsForTest();
    if (r.w <= 0) return;
    tapRect(.{ .x = r.x + r.w * from - 1, .y = r.y, .w = 2, .h = r.h });
    // A quick flick may deliver the final location only in the release.
    tap_rect.x = r.x + r.w * to - 1;
}
fn seekForward() void {
    dragSeek(0.1, 0.62);
}
fn seekBack() void {
    dragSeek(0.7, 0.12);
}
fn sought(target: f64) bool {
    wakeChrome();
    releaseTap();
    if (!playing()) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    const delta = p.last_seen_pos - target * p.cached_duration;
    // A demuxer can publish the requested clock even if the upstream request
    // failed. Require rendered frames at the target before moving on.
    const fresh = p.published_frames.load(.acquire) -% frames_before_seek;
    return p.cached_duration > 0 and delta >= -0.4 and delta < 2.5 and
        !p.cached_paused_for_cache and p.load_error_len == 0 and fresh >= @as(u32, if (p.cached_paused) 1 else 6);
}
fn soughtForward() bool {
    return sought(0.62);
}
fn soughtBack() bool {
    return sought(0.12);
}

fn restartPlayer() void {
    @import("footer.zig").closePickers();
    enterPlayerFile();
}

extern fn opal_ios_content_check() bool;

// Live, read-only catalog walk. Unlike the playback tests, never select a
// stream, modify a subscription or start a download.
fn browseStep(comptime tab: state.DrawerTab) Step {
    const Route = struct {
        fn open() void {
            state.navigateToTabNow(tab);
        }
        fn ready() bool {
            return state.app.router.current == .browse and state.app.browse_source == tab;
        }
    };
    return .{ .name = @tagName(tab), .enter = Route.open, .ready = Route.ready, .timeout_ms = 4000 };
}

fn enterHistory() void {
    state.app.router.navigate(.history);
}
fn onHistory() bool {
    return state.app.router.current == .history;
}
const content_steps = [_]Step{
    .{ .name = "home", .enter = enterHome, .ready = always, .timeout_ms = 3_000 },
    .{ .name = "tab_library", .enter = tapLibraryTab, .ready = onLibrary, .timeout_ms = 4_000 },
    .{ .name = "browse_hub", .enter = tapBrowseTab, .ready = browseHubOpen, .timeout_ms = 4_000 },
    .{ .name = "browse_tile", .enter = tapWatchingTile, .ready = watchingOpen, .timeout_ms = 4_000 },
    .{ .name = "search", .enter = enterSearch, .ready = onSearch, .timeout_ms = 4_000 },
    .{ .name = "movies", .enter = enterMovies, .ready = catalogLoaded, .timeout_ms = 15_000 },
    .{ .name = "tv_catalog", .enter = enterTvCatalog, .ready = tvCatalogLoaded, .timeout_ms = 15_000 },
    .{ .name = "tv_detail", .enter = enterTvDetail, .ready = seasonsLoaded, .timeout_ms = 15_000 },
    .{ .name = "tv_reopen", .enter = reopenTv, .ready = episodesLoaded, .timeout_ms = 15_000 },
    .{ .name = "tv_wide", .enter = rotateLandscape, .ready = isLandscape, .timeout_ms = 5_000 },
    .{ .name = "portrait", .enter = enterPortrait, .ready = isPortrait, .timeout_ms = 5_000 },
    browseStep(.YouTube),
    browseStep(.Anime),
    browseStep(.Drama),
    browseStep(.Iptv),
    browseStep(.Music),
    browseStep(.Radio),
    browseStep(.Podcasts),
    browseStep(.Comics),
    browseStep(.Novels),
    browseStep(.RSS),
    browseStep(.Web),
    .{ .name = "history", .enter = enterHistory, .ready = onHistory, .timeout_ms = 4000 },
    .{ .name = "downloads", .enter = enterDownloads, .ready = onDownloads, .timeout_ms = 4_000 },
    .{ .name = "queue", .enter = enterQueue, .ready = onQueue, .timeout_ms = 4_000 },
};
// Explicit opt-in, one real provider per process. These steps never run as
// part of the offline phone walk or the read-only catalog walk.
const yt = @import("../services/youtube.zig");
const podcast = @import("../services/podcasts.zig");
const anime = @import("../services/anime.zig");
const live_tv = @import("../services/iptv.zig");
fn liveIndex() usize {
    return std.fmt.parseInt(usize, io.getenv("OPAL_LIVE_INDEX") orelse "0", 10) catch 0;
}
fn liveQuery(default: []const u8) []const u8 {
    return io.getenv("OPAL_LIVE_QUERY") orelse default;
}
fn liveSearchVideo() void {
    state.navigateToTabNow(.YouTube);
    yt.commitSearch(liveQuery("Night of the Living Dead 1968 full movie"));
}
fn liveVideoResults() bool {
    return !state.app.yt.is_loading.load(.acquire) and yt.resultCount() > liveIndex();
}
fn livePlayVideo() void {
    const item = yt.resultRow(liveIndex()) orelse return;
    yt.sendToPlayer(&item, false);
}
fn livePodcast() void {
    state.navigateToTabNow(.Podcasts);
    podcast.searchPodcasts(liveQuery("Planet Money"));
}
fn liveShows() bool {
    const view = podcast.snapshot();
    return !view.loading and view.result_count > liveIndex();
}
fn liveFeed() void {
    podcast.loadEpisodes(liveIndex());
}
fn liveEpisodes() bool {
    const view = podcast.snapshot();
    return !view.episodes_loading and view.episode_count > 0;
}
fn livePodcastPlay() void {
    podcast.playEpisode(0);
}
fn liveRadioReady() bool {
    return @import("../services/radio.zig").resultCount() > liveIndex();
}
fn liveRadioPlay() void {
    @import("../services/radio.zig").playStation(liveIndex());
}
fn liveChannels() void {
    state.navigateToTabNow(.Iptv);
}
fn liveChannelsReady() bool {
    return state.app.iptv.result_count > liveIndex();
}
fn liveChannelPlay() void {
    live_tv.playChannel(liveIndex());
}
fn liveAnime() void {
    state.navigateToTabNow(.Anime);
}
fn liveAnimeReady() bool {
    return anime.resultCount() > liveIndex();
}
fn liveAnimeShow() void {
    anime.loadEpisodes(liveIndex());
}
fn liveAnimeEpisodes() bool {
    return state.app.anime.episode_count > 0;
}
fn liveAnimePlay() void {
    anime.playEpisode("1");
}
fn liveClock() bool {
    if (state.app.router.current != .player or state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return !p.is_loading and !p.cached_paused and p.load_error_len == 0 and p.last_seen_pos >= 5;
}
fn liveVideo() bool {
    wakeChrome();
    if (!liveClock()) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.texture != null and p.published_frames.load(.acquire) >= 20;
}
fn leaveLiveVideo() void {
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    power_serial = p.load_serial;
    p.saveCurrentPosition();
    enterHome();
}
fn liveRestored() bool {
    wakeChrome();
    if (!liveVideo()) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.load_serial != before_resume and saved_before_open >= 30 and @abs(p.last_seen_pos - saved_before_open) < 5;
}
/// The normal walks skip the launch banner; only the restore check needs it.
pub fn wantsResumePrompt() bool {
    if (!opal_ios_content_check()) return false;
    return std.mem.eql(u8, io.getenv("OPAL_LIVE_CHECK") orelse "", "restore");
}
extern fn opal_ios_background() void;
/// Save exactly as iOS leaving the app does. The host then kills the process.
fn liveQuit() void {
    opal_ios_background();
}
fn liveQuitSaved() bool {
    return state.app.session_restore_count == 1 and state.app.session_position >= 30;
}
fn liveOffered() bool {
    return state.app.resume_prompt_active and state.app.resume_prompt_session and
        state.app.players.items.len == 0 and @import("footer.zig").resume_action.h > 0;
}
var restore_from: f64 = 0;
fn liveTapRestore() void {
    restore_from = state.app.session_position;
    tapRect(@import("footer.zig").resume_action);
}
fn liveReopened() bool {
    releaseTap();
    if (!liveVideo()) return false;
    const pos = state.app.players.items[state.app.active_player_idx].last_seen_pos;
    return restore_from >= 30 and pos >= restore_from - 5 and pos < restore_from + 15;
}
/// Close a video that has not shown a picture yet: at once, then a second in.
var close_after_ms: i64 = 0;
var close_seen_ms: i64 = 0;
var close_sent_ms: i64 = 0;
var close_was_loading = false;
fn liveCloseNow() void {
    liveCloseAfter(0);
}
fn liveCloseLate() void {
    liveCloseAfter(1_000);
}
fn liveCloseAfter(delay: i64) void {
    close_after_ms = delay;
    close_seen_ms = 0;
    close_sent_ms = 0;
    close_was_loading = false;
    livePlayVideo();
}
/// Closed for good: the late answer from YouTube must not reopen it.
fn liveClosed() bool {
    const now = io.milliTimestamp();
    if (close_sent_ms != 0) return close_was_loading and state.app.players.items.len == 0 and now - close_sent_ms >= 8_000;
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    if (close_seen_ms == 0) close_seen_ms = now;
    if (now - close_seen_ms < close_after_ms) return false;
    close_was_loading = state.app.players.items[state.app.active_player_idx].published_frames.load(.acquire) == 0;
    state.app.pending_remove_player_idx = @intCast(state.app.active_player_idx);
    close_sent_ms = now;
    return false;
}
extern fn opal_pip_showing() bool;
var pip_start: f64 = 0;
fn enterLivePip() void {
    if (comptime @import("builtin").os.tag != .ios) return;
    if (state.app.active_player_idx >= state.app.players.items.len) return;
    const p = state.app.players.items[state.app.active_player_idx];
    pip_start = p.last_seen_pos;
    @import("ios_pip.zig").toggle(p);
}
fn livePipReady() bool {
    if (comptime @import("builtin").os.tag != .ios) return false;
    return liveVideo() and opal_pip_showing() and state.app.players.items[state.app.active_player_idx].last_seen_pos > pip_start + 1;
}
fn leaveLivePip() void {
    if (comptime @import("builtin").os.tag == .ios) @import("ios_pip.zig").shutdown();
}
fn livePipEnded() bool {
    if (comptime @import("builtin").os.tag != .ios) return false;
    return !opal_pip_showing() and liveVideo();
}
const live_steps = [_]Step{
    .{ .name = "live_radio", .enter = enterRadio, .ready = liveRadioReady, .timeout_ms = 18000 },
    .{ .name = "live_station", .enter = liveRadioPlay, .ready = liveClock, .timeout_ms = 24000 },
    .{ .name = "live_podcasts", .enter = livePodcast, .ready = liveShows, .timeout_ms = 15000 },
    .{ .name = "live_feed", .enter = liveFeed, .ready = liveEpisodes, .timeout_ms = 20000 },
    .{ .name = "live_episode", .enter = livePodcastPlay, .ready = liveClock, .timeout_ms = 25000 },
    .{ .name = "live_channels", .enter = liveChannels, .ready = liveChannelsReady, .timeout_ms = 18000 },
    .{ .name = "live_channel", .enter = liveChannelPlay, .ready = liveVideo, .timeout_ms = 25000 },
    .{ .name = "live_youtube", .enter = liveSearchVideo, .ready = liveVideoResults, .timeout_ms = 20000 },
    .{ .name = "live_close", .enter = liveCloseNow, .ready = liveClosed, .timeout_ms = 30000 },
    .{ .name = "live_close_late", .enter = liveCloseLate, .ready = liveClosed, .timeout_ms = 30000 },
    .{ .name = "live_movie", .enter = livePlayVideo, .ready = liveVideo, .timeout_ms = 35000 },
    .{ .name = "live_anime", .enter = liveAnime, .ready = liveAnimeReady, .timeout_ms = 20000 },
    .{ .name = "live_season", .enter = liveAnimeShow, .ready = liveAnimeEpisodes, .timeout_ms = 20000 },
    .{ .name = "live_animation", .enter = liveAnimePlay, .ready = liveVideo, .timeout_ms = 35000 },
    .{ .name = "live_series", .enter = enterTvPlay, .ready = liveVideo, .timeout_ms = 70000 },
    .{ .name = "live_pip", .enter = enterLivePip, .ready = livePipReady, .timeout_ms = 12000 },
    .{ .name = "live_inline", .enter = leaveLivePip, .ready = livePipEnded, .timeout_ms = 8000 },
    .{ .name = "live_forward", .enter = seekForward, .ready = soughtForward, .timeout_ms = 18000 },
    .{ .name = "live_back", .enter = seekBack, .ready = soughtBack, .timeout_ms = 18000 },
    .{ .name = "live_pause", .enter = toggleTestPlayback, .ready = testPaused, .timeout_ms = 3000 },
    .{ .name = "live_paused_seek", .enter = seekForward, .ready = soughtPaused, .timeout_ms = 18000 },
    .{ .name = "live_play", .enter = toggleTestPlayback, .ready = continuedPlayback, .timeout_ms = 12000 },
    .{ .name = "live_quit", .enter = liveQuit, .ready = liveQuitSaved, .timeout_ms = 4000 },
    .{ .name = "live_offer", .enter = always_enter, .ready = liveOffered, .timeout_ms = 15000 },
    .{ .name = "live_restore", .enter = liveTapRestore, .ready = liveReopened, .timeout_ms = 40000 },
    .{ .name = "live_home", .enter = leaveLiveVideo, .ready = onResumeHome, .timeout_ms = 4000 },
    .{ .name = "live_resume", .enter = resumeTestItem, .ready = liveRestored, .timeout_ms = 25000 },
};
fn liveSteps() ?[]const u8 {
    if (!opal_ios_content_check()) return null;
    const source = io.getenv("OPAL_LIVE_CHECK") orelse return null;
    if (std.mem.eql(u8, source, "radio")) return "live_radio,live_station";
    if (std.mem.eql(u8, source, "podcasts")) return "live_podcasts,live_feed,live_episode";
    if (std.mem.eql(u8, source, "iptv")) return "live_channels,live_channel";
    const seek = ",live_forward,live_back,live_pause,live_paused_seek,live_play";
    if (std.mem.eql(u8, source, "youtube") and io.getenv("OPAL_LIVE_PIP") != null) return "live_youtube,live_movie,live_pip,live_inline" ++ seek ++ ",live_home,live_resume";
    if (std.mem.eql(u8, source, "youtube")) return "live_youtube,live_movie" ++ seek ++ ",live_home,live_resume";
    if (std.mem.eql(u8, source, "quit")) return "live_youtube,live_movie,live_forward,live_quit";
    if (std.mem.eql(u8, source, "restore")) return "live_offer,live_restore";
    if (std.mem.eql(u8, source, "close")) return "live_youtube,live_close,live_close_late,live_movie";
    if (std.mem.eql(u8, source, "anime")) return "live_anime,live_season,live_animation" ++ seek;
    if (std.mem.eql(u8, source, "series")) return "live_series" ++ seek;
    return null;
}

const simulator_steps = [_]Step{
    .{ .name = "onboarding", .enter = enterOnboarding, .ready = sourcesInstalled, .timeout_ms = 5_000 },
    .{ .name = "home", .enter = enterHome, .ready = catalogLoaded, .timeout_ms = 25_000 },
    .{ .name = "movies", .enter = enterMovies, .ready = catalogLoaded, .timeout_ms = 20_000 },
    .{ .name = "tv_catalog", .enter = enterTvCatalog, .ready = tvCatalogLoaded, .timeout_ms = 20_000 },
    .{ .name = "vq_detail", .enter = enterVisionQuest, .ready = vqSeasonsLoaded, .timeout_ms = 25_000 },
    .{ .name = "vq_play", .enter = enterOpenShowPlay, .ready = mediaPlaying, .timeout_ms = 150_000 },
    .{ .name = "tv_episodes", .enter = enterTvDetail, .ready = seasonsLoaded, .timeout_ms = 25_000 },
    .{ .name = "tv_play", .enter = enterTvPlay, .ready = mediaPlaying, .timeout_ms = 120_000 },
    .{ .name = "find_sources", .enter = enterFindSources, .ready = sourcesFound, .timeout_ms = 45_000 },
    .{ .name = "movie_torrent", .enter = enterMovieTorrent, .ready = movieTorrentPlaying, .timeout_ms = 90_000 },
    .{ .name = "downloads", .enter = enterDownloads, .ready = always, .timeout_ms = 1_000 },
    .{ .name = "comics", .enter = enterComics, .ready = comicCovers, .timeout_ms = 25_000 },
    .{ .name = "settings", .enter = enterSettings, .ready = always, .timeout_ms = 1_000 },
    // Phone tab bar: real touches on Library, then Browse (opens the hub).
    .{ .name = "tab_library", .enter = tapLibraryTab, .ready = onLibrary, .timeout_ms = 5_000 },
    .{ .name = "browse_hub", .enter = tapBrowseTab, .ready = browseHubOpen, .timeout_ms = 5_000 },
    .{ .name = "landscape", .enter = enterLandscape, .ready = isLandscape, .timeout_ms = 5_000 },
    .{ .name = "portrait", .enter = enterPortrait, .ready = isPortrait, .timeout_ms = 5_000 },
    .{ .name = "browser", .enter = enterBrowser, .ready = pageLoaded, .timeout_ms = 20_000 },
    .{ .name = "radio", .enter = enterRadio, .ready = radioLoaded, .timeout_ms = 25_000 },
    .{ .name = "radio_play", .enter = enterRadioPlay, .ready = onPlayer, .timeout_ms = 10_000 },
    .{ .name = "radio_back", .enter = tapBack, .ready = leftPlayer, .timeout_ms = 5_000 },
    .{ .name = "player_file", .enter = enterPlayerFile, .ready = playing, .timeout_ms = 20_000 },
    // Player chrome walk: shown/hidden in the launch orientation, then the same
    // in the other one (screenshots are the visual check for the chrome layout).
    .{ .name = "player_chrome", .enter = wakeChrome, .ready = always, .timeout_ms = 1_000 },
    .{ .name = "player_chrome_hidden", .enter = always_enter, .ready = chromeHidden, .timeout_ms = 8_000 },
    .{ .name = "player_rot_chrome", .enter = rotateWithChrome, .ready = rotatedWithChrome, .timeout_ms = 6_000 },
    .{ .name = "player_rot_hidden", .enter = always_enter, .ready = chromeHidden, .timeout_ms = 8_000 },
    // Fresh 12s local clip: verify hidden video stops publishing while the
    // playback clock keeps advancing, then pixels resume on returning.
    .{ .name = "power_start", .enter = enterPlayerFile, .ready = powerPlaying, .timeout_ms = 10_000 },
    .{ .name = "power_hidden", .enter = hideVideo, .ready = hiddenPlayback, .timeout_ms = 2_000 },
    .{ .name = "power_return", .enter = showVideo, .ready = visiblePlayback, .timeout_ms = 2_000 },
    .{ .name = "player_torrent", .enter = enterTorrent, .ready = torrentStarted, .timeout_ms = 60_000 },
};

pub fn tick() void {
    const now = io.milliTimestamp();
    if (started_ms == 0) started_ms = now;
    const phone = opal_ios_phone_check();
    const live = liveSteps();
    const steps: []const Step = if (live != null) &live_steps else if (opal_ios_content_check()) &content_steps else if (opal_ios_music_check()) &music_steps else if (phone) &phone_steps else &simulator_steps;
    const only = live orelse if (phone) "" else io.getenv("OPAL_UITEST_ONLY") orelse "";
    while (step < steps.len and !entered and !pure.selected(steps[step].name, only)) step += 1;
    if (step >= steps.len) {
        if (!done_logged) log("OPAL_UITEST_DONE failures={d}", .{failures});
        done_logged = true;
        return;
    }
    // Let first-launch startup (DB, config, torrent session) settle.
    if (now - started_ms < 2_000) return keepAwake();
    const s = steps[step];
    // Hold the previous page so the host's screenshot captures it.
    if (!entered and step > 0 and now - step_ms < 1_200) return keepAwake();
    if (!entered) {
        entered = true;
        step_ms = now;
        s.enter();
        // Give DVUI a frame to process the press before the readiness
        // callback injects the release, including after tab bar reflow.
        if (tap_pending_release) return keepAwake();
    }
    const elapsed = now - step_ms;
    const ok = s.ready();
    if (phone and std.mem.eql(u8, s.name, "player_file")) wakeChrome();
    switch (pure.decide(ok, elapsed, s.timeout_ms, 1_500)) {
        .wait => {},
        .pass, .fail => |verdict| {
            if (verdict == .fail) failures += 1;
            var detail_buf: [768]u8 = undefined;
            log("OPAL_UITEST {s} {s} {s} ms={d}", .{ s.name, @tagName(verdict), detail(s.name, &detail_buf), elapsed });
            log("OPAL_UITEST_SHOT {s}", .{s.name});
            if (live != null and verdict == .fail) step = steps.len else step += 1;
            entered = false;
            step_ms = now;
        },
    }
    keepAwake();
}

fn keepAwake() void {
    // Polling without input: request the next frame.
    dvui.refresh(null, @src(), null);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    if (opal_ios_phone_check()) std.debug.print(fmt ++ "\n", args) else std.log.info(fmt, args);
}

fn always() bool {
    return true;
}

/// Selected file, its size and how much of the start / first 8 MB / tail is local.
fn gateInfo(p: anytype, buf: []u8) []const u8 {
    if (p.current_torrent_id < 0 or p.selected_file_idx < 0) return "file=unselected ";
    const ses = state.torrentSession();
    const mpvc = @import("../core/c.zig").mpv;
    const size = mpvc.torrent_get_file_size(ses, p.current_torrent_id, p.selected_file_idx);
    const tail_off = if (size > (8 << 20)) size - (8 << 20) else 0;
    return std.fmt.bufPrint(buf, "file={d}/{d} size={d}MB start1={d}% head8={d}% tail8={d}% fileprog={d:.3} ", .{
        p.selected_file_idx,
        mpvc.torrent_get_file_count(ses, p.current_torrent_id),
        @divTrunc(size, 1 << 20),
        mpvc.torrent_range_progress(ses, p.current_torrent_id, p.selected_file_idx, 0, 1 << 20),
        mpvc.torrent_range_progress(ses, p.current_torrent_id, p.selected_file_idx, 0, 8 << 20),
        mpvc.torrent_range_progress(ses, p.current_torrent_id, p.selected_file_idx, tail_off, size - tail_off),
        mpvc.torrent_get_file_progress(ses, p.current_torrent_id, p.selected_file_idx),
    }) catch "";
}

fn detail(name: []const u8, buf: []u8) []const u8 {
    if (std.mem.eql(u8, name, "live_quit") or std.mem.eql(u8, name, "live_offer") or std.mem.eql(u8, name, "live_restore")) {
        const pos = if (state.app.active_player_idx < state.app.players.items.len) state.app.players.items[state.app.active_player_idx].last_seen_pos else -1;
        return std.fmt.bufPrint(buf, "saved={d:.2} pos={d:.2} count={d} offered={} players={d}", .{ state.app.session_position, pos, state.app.session_restore_count, state.app.resume_prompt_active, state.app.players.items.len }) catch "";
    }
    if (!std.mem.eql(u8, name, "live_resume") and std.mem.startsWith(u8, name, "live_") and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        return std.fmt.bufPrint(buf, "pos={d:.2} dur={d:.2} frames={d} video={} paused={} buffering={} error={}", .{ p.last_seen_pos, p.cached_duration, p.published_frames.load(.acquire), p.texture != null, p.cached_paused, p.cached_paused_for_cache, p.load_error_len > 0 }) catch "";
    }
    if ((std.mem.eql(u8, name, "seek_start") or std.mem.eql(u8, name, "live_resume")) and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        return std.fmt.bufPrint(buf, "saved={d:.2} pos={d:.2} dur={d:.2} attempted={} history_ready={} private={}", .{ saved_before_open, p.last_seen_pos, p.cached_duration, p.resume_seeked, state.app.init_history_loaded, state.app.incognito_mode }) catch "";
    }
    if (std.mem.startsWith(u8, name, "seek_") and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        return std.fmt.bufPrint(buf, "pos={d:.2} dur={d:.2} paused={} width={d:.0}", .{ p.last_seen_pos, p.cached_duration, p.cached_paused, @import("footer.zig").seekBoundsForTest().w }) catch "";
    }
    if (std.mem.endsWith(u8, name, "music_play") and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        return std.fmt.bufPrint(buf, "pos={d:.1} duration={d:.1} audio={} loading={} error={}", .{ p.last_seen_pos, p.cached_duration, p.audio_only_intent, p.is_loading, p.load_error_len > 0 }) catch "";
    }
    const t = &state.app.tmdb;
    if (std.mem.eql(u8, name, "tv_episodes")) return std.fmt.bufPrint(buf, "seasons={d} episodes={d}", .{ t.tv_seasons.len, t.tv_episodes.len }) catch "";
    if (std.mem.eql(u8, name, "comics")) return std.fmt.bufPrint(buf, "covers={d}", .{@import("../services/comics.zig").coversReady()}) catch "";
    if (std.mem.startsWith(u8, name, "radio")) return std.fmt.bufPrint(buf, "route={s} left_once={} stations={d} back=({d:.0},{d:.0} {d:.0}x{d:.0})", .{ @tagName(state.app.router.current), left_once, state.app.radio.result_count, @import("ios_frame.zig").back_button_rect.x, @import("ios_frame.zig").back_button_rect.y, @import("ios_frame.zig").back_button_rect.w, @import("ios_frame.zig").back_button_rect.h }) catch "";
    if (std.mem.eql(u8, name, "browser")) {
        const b = &state.app.browser;
        return std.fmt.bufPrint(buf, "title=\"{s}\" loading={}", .{ b.title[0..@min(b.title_len, b.title.len)], b.is_loading.load(.acquire) }) catch "";
    }
    if (std.mem.eql(u8, name, "tabs_reveal") or std.mem.eql(u8, name, "tabs_edge")) {
        const calendar = @import("../services/tv_calendar.zig");
        var entries: [12]calendar.Entry = undefined;
        const snapshot = calendar.snapshotCopy(&entries);
        var ready: usize = 0;
        var pending: usize = 0;
        var failed: usize = 0;
        for (entries[0..snapshot.count]) |*entry| {
            const item = calendar.posterFor(entry);
            if (item.poster_tex != null) ready += 1;
            if (item.poster_fetching) pending += 1;
            if (item.poster_failed) failed += 1;
        }
        return std.fmt.bufPrint(buf, "coming_up={d} covers={d} fetching={d} failed={d}", .{ snapshot.count, ready, pending, failed }) catch "";
    }
    if (std.mem.eql(u8, name, "tab_library") or std.mem.eql(u8, name, "browse_hub")) {
        const shell = @import("shell.zig");
        var bar_buf: [96]u8 = undefined;
        return std.fmt.bufPrint(buf, "route={s} hub={s} phone_nav={} tap=({d:.0},{d:.0} {d:.0}x{d:.0}) {s}", .{ @tagName(state.app.router.current), @tagName(shell.phoneHubOpen()), shell.phoneNavActive(), tap_rect.x, tap_rect.y, tap_rect.w, tap_rect.h, shell.phoneBarStateForTest(&bar_buf) }) catch "";
    }
    if (std.mem.eql(u8, name, "find_sources")) return std.fmt.bufPrint(buf, "sources={d}", .{@import("../services/resolver.zig").resultCount()}) catch "";
    if ((std.mem.eql(u8, name, "tv_play") or std.mem.eql(u8, name, "vq_play")) and state.app.router.current != .player) {
        // Why smart-play declined: the top candidates as its picker sees them.
        const resolver = @import("../services/resolver.zig");
        const rank = @import("../services/resolver_rank.zig");
        const count = resolver.resultCount();
        const head: []const u8 = std.fmt.bufPrint(buf, "eztv={t} torznab={t} stremio={t} torrent={t} yts={t} plugins={t} n={d} ", .{ resolver.status_eztv.load(.acquire), resolver.status_torznab.load(.acquire), resolver.status_stremio.load(.acquire), resolver.status_torrent.load(.acquire), resolver.status_yts.load(.acquire), resolver.status_plugins.load(.acquire), count }) catch "";
        var w: usize = head.len;
        resolver.results_mutex.lock();
        defer resolver.results_mutex.unlock();
        for (resolver.results[0..@min(count, 8)]) |it| {
            const line = std.fmt.bufPrint(buf[w..], "[{t} m={d} s={d} same={} {s}] ", .{ it.source, it.match_pct, it.seeds, rank.sameSeries(it.name[0..it.name_len], if (std.mem.eql(u8, name, "vq_play")) "visionquest s01e01" else "breaking bad s01e01"), it.name[0..@min(it.name_len, 40)] }) catch break;
            w += line.len;
        }
        return buf[0..w];
    }
    if ((std.mem.eql(u8, name, "tv_play") or std.mem.eql(u8, name, "vq_play")) and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        var st: [256]u8 = undefined;
        st[0] = 0;
        if (p.current_torrent_id >= 0) _ = @import("../core/c.zig").mpv.torrent_debug_status(state.torrentSession(), p.current_torrent_id, &st, st.len);
        var gate_buf: [200]u8 = undefined;
        return std.fmt.bufPrint(buf, "\"{s}\" pos={d:.1} dur={d:.0} ready={} loading={} cache_pause={} torrent={d} {s}url={s} {s}", .{ if (std.mem.eql(u8, name, "vq_play")) t.tv_name[0..@min(t.tv_name_len, t.tv_name.len)] else "Breaking Bad S01E01", p.last_seen_pos, p.cached_duration, p.torrent_is_ready, p.is_loading, p.cached_paused_for_cache, p.current_torrent_id, gateInfo(p, &gate_buf), p.current_url[0..@min(p.current_url_len, 48)], std.mem.sliceTo(&st, 0) }) catch "";
    }
    if (std.mem.eql(u8, name, "movie_torrent") and movie_pick_len == 0)
        return std.fmt.bufPrint(buf, "no magnet for \"{s}\" among the movie's sources", .{movie_title[0..movie_title_len]}) catch "no magnet for the movie among its sources";
    if ((std.mem.eql(u8, name, "player_torrent") or std.mem.eql(u8, name, "movie_torrent")) and state.app.active_player_idx < state.app.players.items.len) {
        const p = state.app.players.items[state.app.active_player_idx];
        var st: [256]u8 = undefined;
        st[0] = 0;
        if (p.current_torrent_id >= 0) _ = @import("../core/c.zig").mpv.torrent_debug_status(state.torrentSession(), p.current_torrent_id, &st, st.len);
        const pick = if (std.mem.eql(u8, name, "movie_torrent")) movie_pick[0..movie_pick_len] else "Sintel";
        var gate_buf: [200]u8 = undefined;
        const gate = gateInfo(p, &gate_buf);
        return std.fmt.bufPrint(buf, "\"{s}\" seeds={d} pos={d:.1} dur={d:.0} ready={} torrent={d} {s}{s}", .{ pick, movie_pick_seeds, p.last_seen_pos, p.cached_duration, p.torrent_is_ready, p.current_torrent_id, gate, std.mem.sliceTo(&st, 0) }) catch "";
    }
    if (std.mem.startsWith(u8, name, "player")) {
        if (state.app.active_player_idx < state.app.players.items.len) {
            const p = state.app.players.items[state.app.active_player_idx];
            return std.fmt.bufPrint(buf, "pos={d:.1} dur={d:.0} texture={} torrent={d}", .{ p.last_seen_pos, p.cached_duration, p.texture != null, p.current_torrent_id }) catch "";
        }
        return "no-player";
    }
    return std.fmt.bufPrint(buf, "route={s} results={d}", .{ @tagName(state.app.router.current), t.results.items.len }) catch "";
}

// ── Steps: each mirrors what the corresponding desktop control does ──

/// The welcome dialog's "Install starter sources", then dismiss it — what a
/// first-run user does before searching.
fn enterOnboarding() void {
    _ = @import("../services/plugin_repo.zig").installStarterPack();
    state.app.onboarded = true;
    state.markConfigDirty();
}
fn sourcesInstalled() bool {
    const sc = @import("../core/source_config.zig");
    return sc.has("yts") and sc.has("apibay");
}
fn enterHome() void {
    state.app.router.navigate(.home);
}
fn catalogLoaded() bool {
    return state.app.tmdb.results.items.len > 0 and !state.app.tmdb.is_loading.load(.acquire);
}
fn enterMovies() void {
    state.app.tmdb.media_filter = .movie;
    state.app.tmdb.view = .Trending;
    state.navigateToTabNow(.TMDB);
    @import("../services/tmdb_api.zig").fetchCurrentView(false);
}
fn enterTvCatalog() void {
    state.app.tmdb.media_filter = .tv;
    state.app.tmdb.page = 1;
    @import("../services/tmdb_api.zig").fetchCurrentView(false);
}
fn firstOfType(tv: bool) ?*state.TmdbItem {
    for (state.app.tmdb.results.items) |*item| {
        const mt = item.media_type[0..@min(item.media_type_len, item.media_type.len)];
        if (std.mem.eql(u8, mt, "tv") == tv) return item;
    }
    return null;
}
fn tvCatalogLoaded() bool {
    return catalogLoaded() and firstOfType(true) != null;
}
/// The show the user had on screen: open VisionQuest from the TV catalog
/// (same call as tapping its card) and play its first listed episode.
fn findTitle(needle: []const u8) ?*state.TmdbItem {
    for (state.app.tmdb.results.items) |*item| {
        const title = item.title[0..@min(item.title_len, item.title.len)];
        if (std.ascii.findIgnoreCase(title, needle) != null) return item;
    }
    return null;
}
fn enterVisionQuest() void {
    if (findTitle("VisionQuest")) |item| @import("../services/tmdb.zig").openOrSearch(item);
}
fn vqSeasonsLoaded() bool {
    const t = &state.app.tmdb;
    return seasonsLoaded() and std.ascii.findIgnoreCase(t.tv_name[0..@min(t.tv_name_len, t.tv_name.len)], "VisionQuest") != null;
}
fn enterOpenShowPlay() void {
    const t = &state.app.tmdb;
    if (t.tv_season_count == 0 or t.tv_episode_count == 0) return;
    const season = t.tv_seasons[@min(t.tv_sel_season, t.tv_season_count - 1)].season_number;
    @import("../services/tmdb.zig").playEpisodeOf(t.tv_id, t.tv_name[0..@min(t.tv_name_len, t.tv_name.len)], t.tv_poster_path[0..@min(t.tv_poster_path_len, t.tv_poster_path.len)], season, t.tv_episodes[0].episode_number, "");
}
fn enterTvDetail() void {
    if (firstOfType(true)) |item| @import("../services/tmdb.zig").openOrSearch(item);
}
var reopen_id: i32 = 0;
fn reopenTv() void {
    reopen_id = state.app.tmdb.tv_id;
    @import("../services/tmdb.zig").closeTvDetail();
    const t = &state.app.tmdb;
    @import("../services/tmdb.zig").openTvDetailById(reopen_id, t.tv_name[0..t.tv_name_len], t.tv_poster_path[0..t.tv_poster_path_len]);
}
fn episodesLoaded() bool {
    const t = &state.app.tmdb;
    return seasonsLoaded() and t.tv_id == reopen_id and !t.tv_episodes_loading and t.tv_episode_count > 0;
}
fn seasonsLoaded() bool {
    const t = &state.app.tmdb;
    return t.tv_detail_open and !t.tv_seasons_loading and t.tv_season_count > 0;
}
/// The episode list's Play: resolve sources for the show's first listed
/// episode and play the best one (torrent or stream).
fn enterTvPlay() void {
    // A long-running show with a deep swarm (TMDB 1396), so the check measures
    // Opal's episode pipeline rather than whether a brand-new show has releases.
    @import("../services/tmdb.zig").playEpisodeOf(1396, "Breaking Bad", "", 1, 1, "");
}
/// Real playback of a long item: frames, a running clock, a feature-length
/// duration (not the 12 s bundled clip).
fn mediaPlaying() bool {
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.cached_duration > 60 and p.texture != null and p.last_seen_pos > 0.5;
}
fn enterFindSources() void {
    const tmdb = @import("../services/tmdb.zig");
    tmdb.closeTvDetail();
    state.app.tmdb.media_filter = .movie;
    // A fixed public-domain movie, not the first trending card: a brand-new
    // trending film often has no torrent release yet (2026-11-27: "The
    // Bodyguard"), which made movie_torrent fail on the day's catalog rather
    // than on Opal. Same as typing in the omnibox and pressing Enter.
    const title = "Night of the Living Dead";
    movie_title_len = title.len;
    @memcpy(movie_title[0..title.len], title);
    @import("../services/search.zig").submitQuery("Night of the Living Dead 1968");
    state.app.router.navigate(.search);
}
fn sourcesFound() bool {
    return @import("../services/resolver.zig").resultCount() > 0;
}
/// "Find sources" → play: the best-seeded magnet among the movie's sources,
/// through the same resolver play path a source row's Play button uses.
/// The movie find_sources searched for; movie_torrent only plays a release of it.
var movie_title: [128]u8 = undefined;
var movie_title_len: usize = 0;
var movie_pick: [96]u8 = undefined;
var movie_pick_len: usize = 0;
var movie_pick_seeds: u16 = 0;
fn enterMovieTorrent() void {
    const resolver = @import("../services/resolver.zig");
    var best: ?resolver.ResolvedItem = null;
    const count = resolver.resultCount(); // takes results_mutex itself
    resolver.results_mutex.lock();
    for (resolver.results[0..@min(count, resolver.results.len)]) |item| {
        const url = item.url[0..item.url_len];
        if (!std.mem.startsWith(u8, url, "magnet:?")) continue;
        // A user plays a release of the movie they searched, not whichever
        // row has the most seeds: "the bodyguard 2026" picked an unrelated
        // 4 GB "...Brides Bodyguard (Life Selector)" upload that never started.
        const parsed = @import("../services/release_name_pure.zig").parse(item.name[0..item.name_len]);
        if (!std.ascii.eqlIgnoreCase(parsed.title[0..parsed.title_len], movie_title[0..movie_title_len])) continue;
        if (best == null or item.seeds > best.?.seeds) best = item;
    }
    resolver.results_mutex.unlock();
    const item = best orelse return;
    movie_pick_len = @min(item.name_len, movie_pick.len);
    @memcpy(movie_pick[0..movie_pick_len], item.name[0..movie_pick_len]);
    movie_pick_seeds = item.seeds;
    resolver.playResolvedItem(&item);
}
/// find_sources passes on the first result, which is rarely a torrent: the
/// native APIBay index answers a new query in ~20 s. Keep looking for a
/// magnet until one arrives instead of failing on the first empty pick.
fn movieTorrentPlaying() bool {
    if (movie_pick_len == 0) {
        enterMovieTorrent();
        return false;
    }
    return torrentPlaying();
}
fn torrentPlaying() bool {
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.current_torrent_id >= 0 and p.torrent_is_ready and p.cached_duration > 60 and p.texture != null and p.last_seen_pos > 0.5;
}
fn enterDownloads() void {
    state.app.router.navigate(.downloads);
}
fn enterComics() void {
    state.navigateToTabNow(.Comics);
}
fn comicCovers() bool {
    return @import("../services/comics.zig").coversReady() > 0;
}
fn enterSettings() void {
    state.app.router.navigate(.settings);
}
extern fn opal_ios_set_landscape(landscape: bool) void;
fn enterLandscape() void {
    state.app.router.navigate(.home);
    opal_ios_set_landscape(true);
}
fn isLandscape() bool {
    const r = dvui.windowRect();
    return r.w > r.h;
}
fn enterPortrait() void {
    opal_ios_set_landscape(false);
}
fn isPortrait() bool {
    const r = dvui.windowRect();
    return r.h > r.w;
}
fn enterBrowser() void {
    state.navigateToTabNow(.Web);
    @import("../services/browser.zig").navigate("https://example.com/");
}
/// The WKWebView finished example.com: title synced and loading cleared
/// (route alone passed with a blank "New tab" in the screenshot).
fn pageLoaded() bool {
    const b = &state.app.browser;
    const title = b.title[0..@min(b.title_len, b.title.len)];
    return !b.is_loading.load(.acquire) and std.mem.indexOf(u8, title, "Example") != null;
}
fn enterRadio() void {
    state.navigateToTabNow(.Radio);
}
fn radioLoaded() bool {
    return state.app.radio.result_count > 0;
}
fn enterRadioPlay() void {
    @import("../services/radio.zig").playStation(0);
}
fn onPlayer() bool {
    return state.app.router.current == .player;
}
/// A real touch (SDL finger events → dvui touch0) on a control (the player's
/// Back, a phone tab): press now, release on the next poll.
var tap_pending_release = false;
var tap_rect: dvui.Rect.Physical = .{};
fn tapAt(action: dvui.Event.Mouse.Action) void {
    const r = tap_rect;
    const px = dvui.windowRectPixels();
    if (r.w <= 0 or px.w <= 0) return;
    _ = dvui.currentWindow().addEventPointer(.{ .button = .touch0, .action = action, .xynorm = .{ .x = (r.x + r.w / 2) / px.w, .y = (r.y + r.h / 2) / px.h } }) catch {};
}
fn tapRect(r: dvui.Rect.Physical) void {
    tap_rect = r;
    tapAt(.press);
    tap_pending_release = true;
}
fn releaseTap() void {
    if (tap_pending_release) {
        tap_pending_release = false;
        tapAt(.release);
    }
}
fn tapBack() void {
    tapRect(@import("ios_frame.zig").back_button_rect);
}
/// Tablets keep the rail (no tab bar): navigate the way the rail would.
fn tapLibraryTab() void {
    const shell = @import("shell.zig");
    if (!shell.phoneNavActive()) return state.app.router.navigate(.library);
    tapRect(shell.phoneTabBounds(.library));
}
fn onLibrary() bool {
    releaseTap();
    return state.app.router.current == .library;
}
fn tapBrowseTab() void {
    const shell = @import("shell.zig");
    if (!shell.phoneNavActive()) return;
    tapRect(shell.phoneTabBounds(.browse));
}
fn browseHubOpen() bool {
    releaseTap();
    const shell = @import("shell.zig");
    if (!shell.phoneNavActive()) return true;
    if (shell.phoneHubOpen() != .browse) return false;
    const tiles = &shell.browse_tile_bounds;
    const viewport = dvui.windowRectPixels();
    for (tiles, 0..) |r, i| {
        if (r.w <= 0 or r.h <= 0 or r.x < -1 or r.x + r.w > viewport.w + 1) return false;
        for (tiles[0..i]) |prev| {
            if (r.x < prev.x + prev.w and prev.x < r.x + r.w and r.y < prev.y + prev.h and prev.y < r.y + r.h) return false;
        }
    }
    return true;
}
fn tapWatchingTile() void {
    tapRect(@import("shell.zig").browse_tile_bounds[0]);
}
fn watchingOpen() bool {
    releaseTap();
    return state.app.router.current == .watching and @import("shell.zig").phoneHubOpen() == .none;
}
/// Passes only if the tap left the player AND nothing re-opened it during
/// the settle window (decide() polls after 1.5 s).
fn leftPlayer() bool {
    releaseTap();
    if (state.app.router.current != .player) left_once = true;
    return state.app.router.current != .player;
}
var left_once = false;
extern fn opal_ios_open_demo() void;
fn always_enter() void {}
/// Wake the player chrome so the shot shows the bar + Back button.
fn wakeChrome() void {
    state.app.last_mouse_move_ms = io.milliTimestamp();
}
/// Chrome (bar + Back) has idled out.
fn chromeHidden() bool {
    const ml = @import("mobile_layout_pure.zig");
    return !ml.chromeVisible(io.milliTimestamp() - state.app.last_mouse_move_ms, ml.CHROME_HIDE_MS, ml.CHROME_FADE_MS);
}
var rot_to_landscape = true;
/// Flip orientation and wake the chrome so the shot shows it.
fn rotateWithChrome() void {
    const r = dvui.windowRect();
    rot_to_landscape = r.h > r.w;
    opal_ios_set_landscape(rot_to_landscape);
    state.app.last_mouse_move_ms = io.milliTimestamp();
}
fn rotatedWithChrome() bool {
    const r = dvui.windowRect();
    state.app.last_mouse_move_ms = io.milliTimestamp();
    return if (rot_to_landscape) r.w > r.h else r.h > r.w;
}
fn enterPlayerFile() void {
    opal_ios_open_demo();
}
fn playing() bool {
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.last_seen_pos >= 1 and p.texture != null;
}
var power_frames: u32 = 0;
var power_position: f64 = 0;
var power_serial: u64 = 0;

fn powerPlaying() bool {
    if (!playing() or state.app.router.current != .player) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return !p.cached_paused and p.last_seen_pos < 5 and !p.video_hidden.load(.acquire);
}

fn hideVideo() void {
    if (!powerPlaying()) return;
    const p = state.app.players.items[state.app.active_player_idx];
    power_serial = p.load_serial;
    power_position = p.last_seen_pos;
    power_frames = p.published_frames.load(.acquire);
    state.app.router.leavePlayer();
}

fn hiddenPlayback() bool {
    if (!playing() or state.app.router.current == .player) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    // Allow a frame already rendering during the route change.
    return p.load_serial == power_serial and p.video_hidden.load(.acquire) and
        p.last_seen_pos > power_position + 0.75 and p.published_frames.load(.acquire) -% power_frames <= 2;
}

fn showVideo() void {
    if (!hiddenPlayback()) return;
    const p = state.app.players.items[state.app.active_player_idx];
    power_frames = p.published_frames.load(.acquire);
    state.app.router.navigate(.player);
}

fn visiblePlayback() bool {
    if (!playing() or state.app.router.current != .player) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    return p.load_serial == power_serial and !p.video_hidden.load(.acquire) and
        p.published_frames.load(.acquire) -% power_frames >= 3;
}

/// Blender's public-domain Sintel torrent (WebTorrent test fixture).
const TEST_MAGNET = "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel&tr=udp%3A%2F%2Fexplodie.org%3A6969&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337&tr=wss%3A%2F%2Ftracker.webtorrent.dev";
fn enterTorrent() void {
    @import("../services/browser.zig").loadContent(TEST_MAGNET);
}
fn torrentStarted() bool {
    if (state.app.active_player_idx >= state.app.players.items.len) return false;
    const p = state.app.players.items[state.app.active_player_idx];
    // Ready = metadata resolved and the stream handed to mpv (not the previous file).
    // Sintel runs ~15 min; the bundled clip 12 s — a long duration plus a
    // presented frame proves the torrent stream itself is playing.
    return p.current_torrent_id >= 0 and p.torrent_is_ready and p.cached_duration > 60 and p.texture != null and p.last_seen_pos > 0.5;
}
