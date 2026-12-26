# iOS desktop commit audit

This inventory covers all 188 commits after the first device port at `ea818a4d`
through `1a6f1ede` on main, including 156 ordinary commits and 32 merges.
It describes the source tree with the current iOS changes applied. The range
starts at the device port, independent of the version previously installed.

**Shared source** means the commit touches common code. It does not certify
that every branch runs on iOS. The paths are examples from the commit, not
a list of files tested. Merge rows use the combined diff against both parents.
A blank path means there were no files in that combined diff.

## Device-specific boundaries

- The iOS frame now drives resume, navigation restoration, pending writes,
  handoff and recording. The shared Home view includes the calendar. Desktop
  operator jobs and managed executables remain unavailable.
- The player menu exposes TV controls and on-demand receiver discovery.
  Network policy, receiver formats and multicast access affect casting.
  Native MP4 export is limited to files supported by AVFoundation.
  iOS suspension can interrupt local recordings. A paired desktop can own
  scheduled recordings independently. Web hosting requires foreground use.
- Power management limits frame rate and render size and skips hidden video
  work. The [device measurement plan](ios.md#power-and-thermal-behavior)
  covers sustained playback. A startup playback check cannot establish
  battery life, thermal behavior, external receiver support or offline sync.

## History

| Commit | Change | iOS scope | Sample changed path |
|---|---|---|---|
| `1a6f1ede` | Merge Windows lyrics shaping, wrapping and player clearance | Merge |  |
| `1cd2d47f` | Merge audio disconnect branch already incorporated via fix/audio-device-pause | Merge |  |
| `765e529d` | Shape and wrap Windows lyrics with native fonts and keep lyrics clear of player controls | Shared lyrics layout, Windows font backend is platform specific | `src/services/music_subsonic.zig` |
| `35242f9f` | Merge pull request #296 from OpalPlayer/fix/remote-first-load | Merge |  |
| `e71229bb` | Restore Windows Snap after leaving fullscreen playback | Other OS | `src/ui/titlebar.zig` |
| `7d66a03b` | Pair Continue with a responsive weekly calendar and align Home shelves | Shared Home on iOS, including Continue and the calendar | `src/services/tmdb.zig` |
| `3c4d1b4f` | Bound playlist filtering and reuse unchanged Home and Library results | Shared Home on iOS, including Continue and the calendar | `src/player/playlist.zig` |
| `a3f2fef7` | Use a Unicode Windows picker, reduce gallery work and fix slow shutdown | Shared optimizations, Windows launch and picker are platform specific | `src/services/release_calendar.zig` |
| `61dbe07d` | Forward Windows opens before window creation and keep streaming torrents connected | Shared optimizations, Windows launch and picker are platform specific | `src/player/player.zig` |
| `16ec4ecd` | Start playback on the first remote load in an empty session | Opt-in foreground Web UI and API | `src/services/remote.zig` |
| `efc0a803` | Merge pull request #295 from OpalPlayer/fix/comics-find-rank-weebcentral | Merge |  |
| `1b8d7676` | Comics: Find elsewhere ranks by series name; Weeb Central reads chapter to chapter | Shared source | `src/services/comic_info_pure.zig` |
| `7bac543c` | Merge pull request #294 from OpalPlayer/fix/shelf-continue-series-name | Merge |  |
| `d20ff01f` | Comics: Continue from the shelf keeps the series name | Shared source | `src/services/comic_chapter_list.zig` |
| `f2236b91` | Merge pull request #293 from OpalPlayer/test/madara-heancms-preload | Merge |  |
| `f7228684` | Comics live test: a Madara site's next chapter is preloaded with its Referer | Test or fixture changes | `tests/test_comic_chapters_live.py` |
| `13992a66` | Merge pull request #292 from OpalPlayer/fix/glyph-palette-checks | Merge |  |
| `f24a428c` | Clear main's two failing feature checks: palette hint glyphs, stale fills check | Shared source | `src/ui/command_palette.zig` |
| `d9cafb5c` | Merge pull request #291 from OpalPlayer/feat/comics-polish | Merge |  |
| `3889d6ba` | Comics: read marks save at once, "new" means new, web loads keep cover and name | Shared source | `src/services/comic_chapter_list.zig` |
| `36ce9773` | Merge pull request #290 from OpalPlayer/fix/comics-wake-ui | Merge |  |
| `e99d9e01` | Comics: wake the UI for API loads, fix scraped series names, AniList 404 | Shared source | `src/services/comic_chapter_list.zig` |
| `737494eb` | Merge pull request #289 from OpalPlayer/feat/comics-followups-2 | Merge |  |
| `96f8837a` | Comics: preload more sources, cleaner name matching, ComicVine key on the web | Shared source | `src/services/access_pure.zig` |
| `d2df401c` | Merge pull request #288 from OpalPlayer/feat/comics-followups | Merge |  |
| `068a5030` | Comics: faster page downloads, next-chapter preload, wider shelf refresh, ComicVine | Shared source | `src/core/config.zig` |
| `174b5f5d` | Merge pull request #287 from OpalPlayer/feat/comics-phase5 | Merge |  |
| `218f213e` | Comics: About this series from AniList, with chapter coverage and related titles | Shared source | `src/services/comic_info.zig` |
| `7a47af55` | Merge pull request #286 from OpalPlayer/feat/comics-phase4 | Merge |  |
| `4a2d99ef` | Comics: find a chapter on other sources, and open the series there at it | Shared source | `src/services/comic_chapter_list.zig` |
| `f588596f` | Merge pull request #285 from OpalPlayer/feat/comics-phase3 | Merge |  |
| `1626be36` | Comics: a Reading shelf with new-chapter counts and background refresh | Shared source | `src/services/comic_chapter_list.zig` |
| `182c9689` | Merge pull request #284 from OpalPlayer/feat/comics-phase2 | Merge |  |
| `8f361183` | Comics reader v2: end-of-chapter card, continue where you stopped, chapter place | Shared source | `src/services/ai_tools.zig` |
| `ff2bf7a3` | Merge pull request #283 from OpalPlayer/feat/comics-phase1 | Merge |  |
| `c1febe5b` | Comics: save what was read per chapter, 400-page chapters, HeanCMS on the shared chapter list | Shared source | `src/services/comic_chapter_list.zig` |
| `0791001d` | Merge pull request #282 from OpalPlayer/fix/mangadex-external-chapters | Merge |  |
| `60abe529` | MangaDex: say why a licensed series won't open | Shared source | `src/services/comic_sources/mangadex.zig` |
| `5d4c6337` | Merge pull request #281 from OpalPlayer/fix/audio-device-pause | Merge with combined changes | `tests/features/test_player.py` |
| `8c16651b` | Merge pull request #280 from OpalPlayer/feat/reliability-sprint | Merge |  |
| `3944e9db` | Merge remote-tracking branch 'origin/main' into feat/reliability-sprint | Merge with combined changes | `src/player/player.zig` |
| `16b4506e` | Merge pull request #279 from OpalPlayer/feat/helper-tools | Merge |  |
| `7b12780c` | Merge remote-tracking branch 'origin/main' into feat/helper-tools | Merge with combined changes | `CHANGELOG.md` |
| `cd3f24c4` | Merge pull request #278 from OpalPlayer/feat/comics-v2 | Merge |  |
| `08b5f732` | Locale picker uses the theme dialog tokens; skip tooltip without a missing glyph; poster wake check accepts state.wakeUi | Shared source | `src/ui/footer.zig` |
| `a9b6d2a5` | Audio output: keep playing when a device connects, pause when it disconnects | AVAudioSession pauses on output loss | `src/ui/audio_connection.zig` |
| `0f191cab` | Posters: fixed staging slots for legacy fetches, cap cached blobs, keep now-playing art across metadata updates | Shared source | `src/core/http_transport.zig` |
| `072c6701` | Tools: fix the web tool row tooltip, and teach the parity, rate-limit and Suwayomi checks about the Tools tab | Test or fixture changes | `tests/features/test_mihon.py` |
| `d54f42ea` | Settings → Tools: find, check and install helper programs in one place | Desktop helper or installation workflow unavailable | `src/app_services.zig` |
| `d1ae1083` | Comic toolbar test: publish the series' chapter list as the MangaDex loader does | Test or fixture changes | `src/ui/comics/reader_view.zig` |
| `1150f06b` | Comics: chapter-to-chapter reading on every listed source, split comics.zig | Shared source | `src/core/config.zig` |
| `3c66aedd` | Install bundled source plugins by default on desktop development launches | Desktop helper or installation workflow unavailable | `src/services/plugin_repo.zig` |
| `841f0c66` | Improve immersive playback and wallpaper previews and add 20 UI languages | Shared UI and locales, no desktop wallpaper control | `src/core/i18n.zig` |
| `9c3b4cb3` | Refine the playback bar, align seeking and keep controls legible over bright video | Adaptive touch layout and player menu | `src/ui/footer.zig` |
| `ea09ff47` | Improve playback recovery, source installs, local search and device handoff | Device sync settings, offline service and handoff | `src/core/artwork_requests_pure.zig` |
| `9e432336` | Merge pull request #277 from OpalPlayer/ui/pie-polish | Merge |  |
| `4bc25c4c` | Keep Live TV clear, recover archived podcasts and install source plugins in batches | Live TV menu and keyboard shortcuts, limited previews | `src/core/secret_file.zig` |
| `5b152ef5` | Center episode stream lookup and remove duplicate playback toast | Shared source | `src/services/tmdb.zig` |
| `2ea7c084` | Merge pull request #274 from OpalPlayer/feat/native-browser-parity | Merge |  |
| `967f4931` | Merge pull request #275 from OpalPlayer/fix/architecture-boundaries | Merge |  |
| `e99922ec` | Scope Live TV shortcut handling inside explicit modifier and key guards | Live TV menu and keyboard shortcuts, limited previews | `src/ui/input.zig` |
| `81a56448` | Merge pull request #276 from OpalPlayer/docs/positioning | Merge |  |
| `a56c777f` | Search v2 check: match the resultSummaryProgress renderer call (#273) | Test or fixture changes | `tests/features/test_search_v2.py` |
| `16002c31` | Audio output: keep playing when a device connects, pause when it disconnects | AVAudioSession pauses on output loss | `src/ui/audio_connection.zig` |
| `66317a15` | Reposition Opal as a Stremio/Kodi alternative and Plex/Jellyfin/Emby client | Build, documentation or distribution | `README.md` |
| `09e87eef` | Embed WebView2 as the native browser on Windows | UIKit WKWebView host | `src/services/browser_privacy.zig` |
| `516099dc` | Keep presentation imports out of the YouTube preview and Live TV services | Shared source | `src/services/inline_preview.zig` |
| `2fcf75d1` | Embed WebKitGTK as the native browser on Linux | UIKit WKWebView host | `src/linux/browser_security.c` |
| `d9bac41e` | Merge feat/now-playing-button | Merge |  |
| `3da5d98f` | Merge feat/live-tv-categories | Merge |  |
| `786d009b` | Now playing pill with live hover card; audio prompt as a toast | Touch controls and Now Playing replace mouse hover | `src/ui/audio_connection.zig` |
| `9380959d` | Live TV: extend the category filter | Shared source | `src/services/iptv.zig` |
| `8a68a656` | Merge origin/main into main | Merge with combined changes | `src/ui/footer.zig` |
| `f3662db9` | YouTube feed: keep artwork across refreshes, faster thumbnails, hover prefetch and preview (#272) | Shared source | `src/app_services.zig` |
| `aa162e85` | Lay out the full player's controls like the docked bar (#271) | Adaptive touch layout and player menu | `src/ui/footer.zig` |
| `a664247f` | Search: episode-aware top result, relevance-ranked sections, type chips (#267) | Shared source | `src/services/search.zig` |
| `fedf8672` | Cache Zig packages in CI and retry codeberg fetches (#270) | Build, documentation or distribution | `.github/actions/zig-packages/action.yml` |
| `aa4d3798` | Load the system CJK title font on a worker (#269) | Shared title layout with bundled CJK fallback | `src/ui/theme.zig` |
| `c444da05` | Correct the distribution checklist after the organization move (#268) | Build, documentation or distribution | `docs/DISTRIBUTION.md` |
| `ec9c1ec9` | Update the Homebrew tap from each release (#266) | Build, documentation or distribution | `.github/workflows/release.yml` |
| `de86253c` | Merge feat/home-calendar: This week release calendar, compact Home, calendar fixes | Merge with combined changes | `src/services/anime.zig` |
| `d6d53be8` | Merge feat/live-tv-zapping: channel zapping, banner, live previews, best-first order | Merge with combined changes | `src/ui/footer.zig` |
| `ae4533ba` | Home: "This week" release calendar, compact shelves, calendar fixes | Shared Home on iOS, including Continue and the calendar | `src/services/anime.zig` |
| `e8d20e8b` | Merge title bar into top nav row and polish UI consistency (#264) | Shared source | `src/assets/fonts/README.md` |
| `5fb9e658` | Live TV: channel zapping, banner, live previews and best-first order | Live TV menu and keyboard shortcuts, limited previews | `src/player/playback_load_pure.zig` |
| `32a4f567` | Point the Homebrew formula at v0.9.10 (#265) | Build, documentation or distribution | `Formula/opal.rb` |
| `ad077911` | Use a lowercase GHCR image name (#263) | Build, documentation or distribution | `.github/workflows/docker.yml` |
| `fe422a99` | Prepare Opal v0.9.10 (#262) | Build, documentation or distribution | `src/services/comics.zig` |
| `287a354c` | Bundle Lightpanda and migrate the Opal repositories (#260) | Desktop helper or installation workflow unavailable | `src/core/app_meta.zig` |
| `d4f2f37f` | Close dead torrent streams from the playback overlay (#258) | Shared source | `src/ui/grid.zig` |
| `2c9f90a6` | Improve YouTube playback recovery and expand torrent search (#257) | Shared source | `src/app_services.zig` |
| `96658184` | Fix Comics source discovery and reader compatibility (#261) | Shared source | `src/services/comicfury_pure.zig` |
| `cc03fd69` | Add comic source icons and repair reader loading (#259) | Shared source | `src/core/http_std.zig` |
| `ad368cdf` | Fix Opal release update verification (#256) | Build, documentation or distribution | `src/services/reliable_fetch.zig` |
| `ec3e12e4` | Prepare Opal v0.9.9 (#255) | Build, documentation or distribution | `src/player/player.zig` |
| `7937feed` | Open movie posters directly in Search and stream matching sources (#254) | Shared source | `src/services/resolver.zig` |
| `f1e854b1` | Find movie sources from search, add palette search, and fit scrolling grids (#253) | Shared source | `src/core/source_config_pure.zig` |
| `14f5852c` | Compact the phone UI: island-strip chrome, bottom-sheet dialogs, tighter cards (#252) | Adaptive touch layout and player menu | `src/services/search.zig` |
| `b107cba8` | Premium UI pass, reading-mode chrome, release-aware details, power policy and phone UI (#251) | Adaptive touch layout and player menu | `src/app_services.zig` |
| `e59599f2` | Only auto-load subtitles that match the title, and strip provider ads (#250) | Shared source | `src/services/subtitles.zig` |
| `0d43ecd0` | Add low-power previews to visible Live TV channels (#249) | No continuous channel preview decoding on iOS | `src/core/config.zig` |
| `968ada90` | Simplify desktop navigation around Home, Search, and Library (#248) | Shared source | `src/core/config.zig` |
| `471ccaa7` | Resume rotating podcast links from Continue and refine the episode list (#247) | Shared source | `src/player/player.zig` |
| `14351a08` | Fix podcast playback and improve library setup and Continue (#246) | Shared source | `src/core/config.zig` |
| `e8bf3e4b` | Default to software video rendering on Linux (#245) | Other OS | `src/player/gpu_video_pure.zig` |
| `8c290317` | Live TV recording: daily/weekly series, JSON API, web UI, headless (#244) | Native while executing or scheduled on a paired desktop | `src/headless.zig` |
| `889f4e3c` | Android: decode in software so opening a file can't freeze the app (#229) (#243) | Other OS | `src/player/hwdec_feedback_pure.zig` |
| `4d2e6f5e` | Record live TV: schedule a channel and a period (#240) (#242) | Native while executing or scheduled on a paired desktop | `src/services/iptv.zig` |
| `5a411d98` | Fix Linux abort when logging after an environment change (#235) | Other OS | `src/main.zig` |
| `b7512db7` | iOS torrent playback: EOF pause, APIBay timeout, reliable walk (#241) | Includes iOS fixes or build support | `src/player/playback_load_pure.zig` |
| `df4ac469` | Fixes found verifying in the running app (#239) | Shared source | `src/player/torrent_pane_pure.zig` |
| `1c0a6188` | Drop glotorrents from the onboarding starter pack (#238) | Shared source | `src/services/plugin_repo.zig` |
| `9674849b` | rutor and torrentdownloads: read multi-digit leecher counts (#237) | Source catalog or tooling | `engines/engines/rutor.py` |
| `f9dc8163` | Stop torrent searches hanging on bitsearch; make nova2's deadline GIL-proof (#236) | Desktop helper or installation workflow unavailable | `engines/engines/bitsearch.py` |
| `987ee8d6` | Give proxied torrent searches a longer deadline; watchexec dev builds try incremental (#234) | Shared source | `src/services/dpi_bypass_pure.zig` |
| `3018ec3f` | Keep fake/exe torrents out of lists and episode playback (#230) | Shared source | `src/player/player.zig` |
| `6090b054` | Port remaining fixes from packaging-and-search-fixes (#232) | Shared source | `src/core/bounded_process.zig` |
| `eabfb4d4` | Restore UI position across restarts; incremental dev.sh rebuilds (#233) | Resume prompt, restore tick and background save | `src/core/ui_restore_pure.zig` |
| `6134644f` | Fix two stale feature checks (#231) | Test or fixture changes | `tests/features/test_media_identity.py` |
| `5bd5f99b` | Tick the shipped v2 items in ROADMAP (#227) | Build, documentation or distribution | `ROADMAP.md` |
| `75d4869f` | Mobile player chrome: 44pt touch targets, touch seek, symmetric letterbox (#228) | Adaptive touch layout and player menu | `src/ui/components.zig` |
| `5538258b` | Add a Settings toggle for browser extraction (#225) | Desktop helper or installation workflow unavailable | `src/ui/settings/network.zig` |
| `43e7a431` | Follow the macOS language when LANG is unset (#226) | Other OS | `src/core/i18n.zig` |
| `350ef7b7` | Make extraction private and helper installs recoverable (#209) | Desktop helper or installation workflow unavailable | `src/core/config.zig` |
| `4007668d` | Redesign the Downloads Wanted list and Assistant model rows (#224) | Shared UI, local model helpers unavailable | `src/services/wanted_pure.zig` |
| `ea358155` | Open local .cbz files in the comic reader (#223) | Shared source | `src/services/browser.zig` |
| `08b80eb8` | Add Settings controls for the transfer policy and TheTVDB key (#222) | Shared source | `src/services/transfer_policy_pure.zig` |
| `19761241` | Keep offline sync inside the service boundaries (#221) | Device sync settings, offline service and handoff | `src/services/offline.zig` |
| `69e8cd9e` | Native Chromecast/DLNA casting with a couch-mode picker, and voice scene jumps (#215) | Direct cast, optional MP4 export and keyboard dictation for scene jumps | `src/cast_probe_main.zig` |
| `b73a2b41` | Add an opt-in XMLTV programme guide to Live TV (#214) | Shared source | `src/core/db.zig` |
| `57c51a92` | Add an i18n string table and a community add-on index (#218) | Shared source | `src/core/config.zig` |
| `bdc1bb93` | Show a themed one-time permission grant in the native Plugins view (#220) | Shared source | `src/services/plugin_permissions_pure.zig` |
| `89ea9ca6` | Scale build-heavy feature check timeouts with machine load (#219) | Test or fixture changes | `tests/features/harness.py` |
| `cb7d564d` | Bound comic reader memory, add spread/RTL/zoom, and read CBZ archives safely (#217) | Shared source | `src/services/cbz_pure.zig` |
| `898bb83e` | Add offline downloads with progress sync, a desktop drag handle, and two iOS fixes (#216) | Device sync settings, offline service and handoff | `src/app_services.zig` |
| `6605bd6b` | Split Settings into per-tab modules; move layout tokens to theme_pure (#210) | Shared source | `src/ui/settings.zig` |
| `8d1d2fa4` | Enforce kid maturity caps server-side and add a TheTVDB fallback (#213) | Shared source | `src/core/config.zig` |
| `574d9183` | Share one media identity across native and web; verify private deploys (#212) | Shared source | `src/core/paths.zig` |
| `cc728715` | Add measured reliability budgets, a 300-cycle soak, and an independent-server matrix (#211) | Test or fixture changes | `src/headless.zig` |
| `a3560bfc` | Gate plugin requires behind a one-time grant and rate-limit outbound scrapers (#206) | Shared source | `src/core/rate_limit.zig` |
| `c48a7a68` | Remove stale plans, specs and audits; track v2 in ROADMAP.md (#208) | Build, documentation or distribution | `src/core/router.zig` |
| `c691ec11` | Add a MockIo test seam and route all tracker updates through a scrobble bus (#205) | Shared source | `src/core/io_global.zig` |
| `186b5a44` | Perceptual duplicate detection and automatic chapters (Roadmap 7.2) (#207) | Shared source | `src/application/playback_update.zig` |
| `909ec2a5` | Plan torrent seek deadlines in Zig and add a transfer policy (#204) | Shared source | `src/app_services.zig` |
| `e0d17817` | Declare fixture_seams in the iOS and Android builds (#203) | Includes iOS fixes or build support | `.github/workflows/android-apk.yml` |
| `0606e234` | chore(release): prepare v0.9.8 (#202) | Build, documentation or distribution | `CHANGELOG.md` |
| `02983ada` | Speed up HTTP fetches, poster decoding/caching, SQLite reads, and Jellyfin UI (#199) | Shared source | `src/core/db.zig` |
| `d923a6a7` | Sandbox plugins in an OS container and pin download dials (#201) | Desktop helper or installation workflow unavailable | `src/services/download_engine.zig` |
| `c7bbc541` | Prefetch Zig packages with retries in release builds (#200) | Build, documentation or distribution | `.github/workflows/android-apk.yml` |
| `da2543ec` | Vendor ONNX Runtime from Microsoft's NuGet package in release jobs (#198) | Build, documentation or distribution | `.github/workflows/release.yml` |
| `fb4a2656` | Refuse private host fetches, and stop torrent status from stalling the UI (#197) | Shared source | `src/core/download_safety_pure.zig` |
| `a0abad72` | Build MINGW64 libtorrent from pinned source if the package disappears (#195) | Build, documentation or distribution | `scripts/install-mingw64-libtorrent.sh` |
| `c3874a93` | Blocklist malware torrents and mark finished downloads (#188) | Shared source | `src/core/download_safety_pure.zig` |
| `0c0543d3` | Find shows typed without their space; stop featuring empty covers (#196) | Shared source | `src/services/resolver.zig` |
| `6aba813f` | Render video on the GPU through libmpv's OpenGL API (#192) | VideoToolbox copy and capped software output on iOS | `src/player/gpu_video.zig` |
| `4361f9ed` | Build dvui optimized in Debug app builds (#191) | Build, documentation or distribution | `src/core/build_optimize_pure.zig` |
| `6a181b56` | Retry Docker dependency fetches before compiling (#194) | Build, documentation or distribution | `Dockerfile` |
| `87ebab08` | Log each macOS native fixture test by name (#190) | Test or fixture changes | `.github/workflows/ci.yml` |
| `ecd92362` | Install pinned MINGW64 libtorrent; MSYS2 dropped it from the index (#189) | Build, documentation or distribution | `.github/workflows/ci.yml` |
| `3cefff39` | Keep fake-release torrents away from mpv on every source (#187) | Shared source | `src/core/media_ext.zig` |
| `a7a78fd0` | Release notes and visuals for v0.9.7 (#186) | Build, documentation or distribution | `CHANGELOG.md` |
| `6b061826` | Explain pyatv's Python 3.14 crash; fix extension-rule race in privacy fixture (#184) | Desktop helper or installation workflow unavailable | `src/services/cast.zig` |
| `c7d89d32` | Add cover art to the Music and Home For You rails (#185) | Shared Home on iOS, including Continue and the calendar | `src/services/activity.zig` |
| `c6454a6c` | Seed Live TV, Radio and Drama screenshot fixtures; drop unused reading grid (#183) | Test or fixture changes | `src/services/drama.zig` |
| `39743558` | Shared media card everywhere, Home redesign, artwork for played files, AirPlay + pairing, Iken paging (#182) | Shared cards and Home, AirPlay via system audio routing | `src/core/config.zig` |
| `b70142e3` | Fix podcast picker widget IDs and shutdown leak (#181) | Shared source | `src/ui/country_filter.zig` |
| `c466130e` | Prepare v0.9.7 and fix download retries (#180) | Shared source | `src/download_engine_native_test.zig` |
| `9f84b428` | Repair and expand sources across all content types (#179) | Shared source | `src/core/db.zig` |
| `c323646b` | Fix development app launches and polish catalog navigation | Shared source | `src/services/tmdb.zig` |
| `fa3b245d` | Show swarm health and upload date on compact torrent rows (#172) | Shared source | `src/services/eztv_api_pure.zig` |
| `3a9d38e0` | Fix comics loading beyond the first pages (#171) | Shared source | `src/services/comics.zig` |
| `b4189b08` | chore(release): prepare v0.9.6 (#170) | Build, documentation or distribution | `CHANGELOG.md` |
| `f39d1e20` | Improve direct streaming reliability and source recovery (#169) | Shared source | `src/application/playback_update.zig` |
| `5d523387` | Polish consumer playback and fix browsing, progress, and reading workflows (#168) | Shared source | `src/services/library_pure.zig` |
| `92ee0493` | Picture grade: lutyuv instead of eq (iOS has no eq) (#166) | Includes iOS fixes or build support | `src/player/av_pure.zig` |
| `7e6984cd` | Release v0.9.5 (#163) | Build, documentation or distribution | `CHANGELOG.md` |
| `f24b76cf` | Fix picture presets and video sliders (no-ops under SW render) (#165) | Shared source | `src/player/av_pure.zig` |
| `9f889fd9` | secure_temp: open workspace dir without O_PATH so fchmod works on Linux/Android (#164) | Other OS | `src/core/secure_temp.zig` |
| `8e3d130d` | Android: launch crash, fullscreen, decoding, subtitles, faster torrent start (#162) | Android host, shared code where applicable | `src/android.zig` |
| `e01b4dd0` | Update README.md | Build, documentation or distribution | `README.md` |
| `9b0746ab` | android: fix on-device crashes and dead fetches found on a real phone (#161) | Android host, shared code where applicable | `src/core/http_std.zig` |
| `a3b86baf` | Android preview: shared desktop app in an SDL3 host (#160) | Android host, shared code where applicable | `src/android.zig` |
| `434e0f15` | docs: full README — comparison, features, gallery, install (#159) | Build, documentation or distribution | `README.md` |
| `2c46476b` | docs: cut README to the one-binary Netflix/Plex/Jellyfin positioning (#158) | Build, documentation or distribution | `src/ui/media_native_test.zig` |
| `efe36837` | Release abandoned smart-play torrents; build the iOS IPA in CI (#156) | Includes iOS fixes or build support | `src/services/tmdb.zig` |
| `c870bda7` | Fix CI failures on main (#155) | Test or fixture changes | `src/macos/browser_integration.m` |
| `affe7af6` | docs: refresh Opal positioning and licensed README previews (#157) | Build, documentation or distribution | `README.md` |
| `a0d79c4c` | Release v0.9.4 with an unsigned iOS IPA | Build, documentation or distribution | `CHANGELOG.md` |
