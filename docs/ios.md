# Opal for iPhone and iPad — shared-code development build

iPhone/iPad run the desktop application, not a separate mobile app. The iOS
host (`src/ios.zig`, `src/ui/ios_frame.zig`) calls the desktop `coreInit`, the
shared per-frame service ticks (`src/app_services.zig`, also used by
`main.zig`), and the desktop page shell (`ui/shell.zig`) inside the safe area.
The host provides the following platform integrations.

- safe-area/keyboard insets (`shell.host_insets`) and touch-sized player chrome
- the UIKit document picker and link dialog. Both feed the desktop universal
  open (`browser.loadContent`), so files, URLs, magnets, `.torrent`, comics and
  playlists route the same way as a desktop drop.
- Foundation HTTP for `http.fetch` / `reliable_fetch`. `std.http` users load the
  bundled `cacert.pem`.
- the UIKit port of the WebKit browser (`mobile/ios/native_browser.m`), which
  implements the macOS `opal_browser_*` C API
- config/session save when the app enters the background

All pages share their implementation with desktop: Home shelves, Movies & TV
(catalog, TV seasons/episodes, Find sources), universal source search, torrent
playback through libtorrent, Downloads, readers, the browser and Settings.

These are compiled out on mobile: managed helper processes (yt-dlp bootstrap,
Python engines, voice CLIs, Jackett, agents/PTY) and DPI
bypass. Sources that need them report unavailable at runtime. Downloads go to
`Documents/Downloads`, which is visible in the Files app.

## Desktop changes on iOS

See the [commit audit](ios-parity.md) for the scope and platform differences.
Home uses the shared Continue, This Week, Coming Up and recommendation shelves.
The host checks for an unfinished session at launch and saves navigation state
when backgrounded. The Assistant needs a provider that works without a local
helper process.

During Live TV playback the player menu offers channel navigation, the guide
and a return to live playback. Scheduled recordings copy compressed audio and
video directly into a file. Keep Opal open for scheduled recordings. iOS can
suspend the app and Opal cannot wake the phone to start a recording.

To record with the phone locked, pair your desktop in **Settings > Device sync**
and enable **Record on paired desktop** in the channel's recording panel.
This sends the channel URL and schedule to the first configured peer. It must
have the same URL in its Live TV catalog, an admin token and FFmpeg. Leave
desktop Opal running. The job and resulting file belong to that desktop.
Check the desktop list before resubmitting an unconfirmed request.

**Settings > Device sync** also includes an optional Web UI server. It defaults
to off. Loopback restricts it to this device. For LAN access, use a trusted
network and configure the account and binding on that page. The iOS host stops
listening when backgrounded and restarts on return if enabled.

Choose **AirPlay audio** for the system route picker or **Find cast devices**
to search for Chromecast and DLNA receivers on demand. Allow local network
access. Direct playback requires a compatible receiver. **Convert local video
to MP4** optionally exports a temporary 720p copy through AVFoundation before
casting. This uses battery and disk space and requires an Apple-supported
source. Conversion stops under serious thermal pressure. Network isolation
or multicast restrictions can prevent discovery. Desktop FFmpeg HLS encoding
and pyatv PIN pairing are unavailable.

## Playback on iPhone and iPad

On iPhone, landscape playback defaults to **Fill**. It crops equally from the
two opposite edges without stretching. Tap the diagonal arrows next to Back
to switch to **Fit** and see the whole frame. Portrait and landscape remember
their choices independently.

Choose **Ask Opal** in the player menu to type a command or use the iOS
keyboard microphone. Review the text and tap Send. Scene requests use the
shared Recall index, so the scene must already be indexed. This is one
request at a time. There is no always-listening microphone.

The player uses the shared synced lyrics layout. Open the three-dot menu for
playback speed, mute, media information, playback statistics and language
learning. With subtitles active, tap a word or **Speak line** for iOS speech
synthesis. **Save flashcard** appends to `anki_export.csv` in the configured
save folder. Speech speed is under Settings > Language. Desktop Python
translation, transcription and dubbing are unavailable on iOS.

With an external keyboard, use Command-K for the launcher, Command-O to open
a file, Command-L for language learning, and Shift-I for the shortcuts sheet.
The system Now Playing card provides pause, resume, scrub and 10-second skips.
Disconnecting an audio output or starting an audio interruption pauses playback.

## Power and thermal behavior

When no video surface is visible, the software renderer skips pixel conversion
and stops publishing textures. Background audio also deselects the video track
during playback. Audio alone allows the screen to lock. The display link
requests 20 Hz for idle UI, 15 Hz in Low Power Mode and 10 Hz under critical
thermal pressure. Active video is paced separately. Software render targets
are bounded at 1920×1080 normally and 1280×720 in Low Power Mode. For sources
with a long edge of at least 3840 pixels, the limit drops to 960×540 at fair
thermal pressure and 768×432 at serious. Other sources use 1280×720 and
960×540 respectively. Critical pressure limits all sources to 640×360.
These limits affect local rendering only. Stream bandwidth and source
resolution are unchanged.

On supported codecs, mpv requests VideoToolbox with copy-back. Software
decoding remains available for unsupported formats or when the user disables
hardware decoding. With a picture preset or manual adjustments, Metal grades
the display-sized opaque BGRX buffer after scaling. This also affects subtitles
composited by mpv. Neutral settings skip the pass. The software filter remains
available when the Metal pipeline cannot be created. The iOS demuxer limits
compressed packets to 80 MiB ahead and 16 MiB behind. The blocking torrent
proxy can buffer up to 128 MiB ahead and waits for three seconds of media
when buffering, which can add startup time on slow connections. These limits
exclude decoder surfaces, transfer buffers and artwork.

For a development run, set `OPAL_PLAYBACK_STATS=1` in the launch environment.
Check `hwdec`, `drop_vo`, `drop_dec` and `vid_frames` in the two-second
performance reports. With grading enabled, `OPAL_METAL grade complete`
confirms GPU execution. Compare the same local file and orientation at the
same thermal state before adding network or transfer traffic.

### Hardware decoder recovery

One damaged HEVC reference can cause VideoToolbox to reject several dependent
frames. On iOS, mpv waits for 48 consecutive decode failures before falling
back to software. This gives the decoder time to reach another keyframe.
Picture loss is still possible during recovery. If the stream stays damaged,
the longer threshold can delay fallback. Check the render rate and buffered
seconds along with the drop counters. A stalled stream can report zero drops.

After building for a paired development phone, run
`python3 tests/ios_decoder_recovery.py --device DEVICE_ID` on macOS.
This replaces the installed app with a temporary test copy, plays generated
4K Main 10 video with a damaged keyframe, and reinstalls the regular build.
The test requires a reported hardware decode error followed by sustained
VideoToolbox playback. It stops on serious thermal pressure or backgrounding.

### Local 4K playback check

On an iPhone 18 Pro at fair thermal pressure, the 0.9.10 release builds
played matching local 3840×2160 HEVC clips at 24 fps with picture adjustments
enabled. Each run sampled Opal for 26–31 seconds after startup. CPU is a
percentage of one core. Memory is peak sampled process footprint in decimal MB.

| Source | CPU before | CPU after | MB before | MB after |
| --- | ---: | ---: | ---: | ---: |
| 8-bit | 63.4% | 48.6% | 580 | 415 |
| 10-bit | 102.8% | 56.3% | 807 | 576 |

Both builds used VideoToolbox. The updated builds reported zero decoder
and video output drops and used shared Metal buffers for grading. The
comparison includes cache changes. These short USB tests do not measure
sustained heating, battery life or streaming performance.

To check an installed development build on a paired, unlocked iPhone, run
the following command. The check expands and collapses the Home calendar,
checks the icon bar in portrait and landscape, and visits Library, Browse,
More, Settings, Downloads, Queue and Search. On Browse, it checks that the
staggered cards fit horizontally without overlapping in both orientations
and taps Watching to verify navigation. Swiping up hides the bar.
Swiping down or tapping the bottom edge reveals it. The check then plays
the bundled clip, taps the framing button twice and opens Playback options. It checks that the panel stays still
above the transport buttons in landscape and after rotating to portrait.
It switches from audio to subtitles, closes the picker with a second tap,
and verifies that hiding the video stops frame publication while audio
continues. It skips onboarding and stops the app after the check.

```sh
python3 scripts/ios-device.py --skip-build --phone-check
```

To review content screens on a paired iPhone, use the live catalog walk.
It opens Home, Library, Watching, Search, Movies & TV, the TV detail page
in both orientations, the other public catalogs, History, Downloads and Queue.
The check confirms navigation and waits for the movie, show and season data.
It does not check every provider’s network response or start playback.

```sh
python3 scripts/ios-device.py --skip-build --content-check
```

To check Browse → Music on a paired phone, run the separate live test.
It searches JioSaavn and YouTube Music for “Kesariya”, plays the first
result from each, and requires a new audio session and advancing playback.
The check also exercises the native player’s artwork, pause, seek, resume,
synced lyrics, rotation, shuffle, repeat, next track, remote previous track
and automatic advance at the end of a song. It uses network data,
can produce audible sound and stops Opal afterward.

```sh
python3 scripts/ios-device.py --skip-build --music-check
```

After building for the Simulator, check hidden playback with the bundled clip.

```sh
python3 scripts/ios-uitest.py --only power_start,power_hidden,power_return
```

For physical measurements compare release builds on the same device at fixed
brightness and volume, using the same downloaded media. Profile idle browsing,
visible video, browsing with audio, and locked audio separately in Instruments.
Record CPU, wakeups, energy use, dropped frames and `OPAL_POWER` transitions.
Repeat with Low Power Mode enabled. Check headphone disconnect, lock-screen
controls and video restoration after unlocking. Simulator results cannot
establish battery drain or device temperature.

## Offline downloads

Downloads > Offline saves files from your desktop Opal to the device. Pair it
first under Settings > Device sync (the desktop's address and API
token). Files go to `Downloads/Offline` and count against the storage limit
you pick in the panel. An interrupted transfer resumes with an HTTP Range
request, and a finished file is checked against the server's size before it
can be played. Watch progress from offline playback is sent to the desktop's
`/api/offline/progress` when it is reachable. The record with the higher
per-item version wins, and a tie goes to the later write. The rules live in
`src/services/offline_pure.zig`. Offline sync has not been verified on hardware.

## Install a release IPA

Each release attaches `Opal-X.Y.Z-ios.ipa`. It is **unsigned** and carries no
provisioning profile: install it with a sideloading tool (AltStore, Sideloadly or
similar) that signs it with your own Apple ID. Build one yourself with
`python3 scripts/ios-device.py --ipa dist/Opal-X.Y.Z-ios.ipa`; the version comes
from `build.zig.zon`, and local signing material is left out.

## Requirements

- The repository's Zig 0.17 toolchain, Xcode, XcodeGen, CMake and FFmpeg.
- Boost headers (Homebrew's `boost` package).
- An installed iOS Simulator runtime for simulator testing.
- For physical devices: Developer Mode, pairing and an existing valid development
  profile covering the device and `com.debpalash.opal.ios`, with its private
  signing identity available locally.

Native media dependencies are downloaded with pinned checksums. The build
selects the appropriate arm64 device or Simulator slices and compiles libtorrent
and Opal's torrent wrapper from source. Downloaded artifacts remain in ignored
build caches. Device and Simulator outputs are separate.

## Simulator

```sh
python3 scripts/ios-device.py --simulator --install --launch
# Run the bounded playback check against the installed build:
python3 scripts/ios-device.py --simulator --skip-build --smoke
# Select a specific installed simulator:
python3 scripts/ios-device.py --simulator --device '<name or UDID>' --install --launch
```

`--simulator` never connects to a physical device. It reuses an installed runtime
and boots an available iPhone simulator. Outputs go to `zig-out/ios-simulator`,
`.zig-cache/ios-native-simulator` and `.zig-cache/ios-simulator-xcode`.

## Physical device

```sh
python3 scripts/ios-device.py --install --launch
python3 scripts/ios-device.py --device '<device name or UDID>' --install --launch
python3 scripts/ios-device.py --skip-build --smoke
```

The default selects only paired physical devices and requires explicit selection
when several are connected. It uses an existing development profile without
changing keychain permissions or committing identities. Outputs go to
`zig-out/ios`, `.zig-cache/ios-native` and `.zig-cache/ios-xcode`.

## Playback verification

The bundled test clip is generated locally. The smoke check requires
`OPAL_IOS_SHARED_PLAYER_OK`, emitted only after the shared player's clock advances
and SDL receives a video texture. A launch alone is not a pass. The host fails
after 30 seconds and always stops the test app, including on freezes. Launch
normally afterward to explore the app. No screenshots are required by this check.

## Headless UI/feature walk

```sh
python3 scripts/ios-device.py --simulator   # build
python3 scripts/ios-uitest.py               # headless walk + screenshots
```

The runner reinstalls the app, so every run starts from a clean container. It
launches the app with `--ui-test` and never opens Simulator.app. The in-app
driver (`src/ui/ios_uitest.zig`) drives the shared pages with the same state
calls their buttons make, and checks real outcomes:

- catalog rows
- TV seasons and episodes
- source results
- comic covers
- a decoded frame from the bundled clip
- a frame from a streaming public-domain torrent (Sintel)

Each step prints `OPAL_UITEST <step> pass|fail`. The runner saves
`zig-out/ios-uitest/<step>.png`, `report.json` and `console.log`. On iOS,
`pushLog` and native HTTP failures are mirrored to that console.

## Toolchain workaround

Zig 0.17 incorrectly advertises `std.process.can_replace` on iOS, which prevents
the Threaded I/O backend from compiling. The build creates a local standard
library overlay changing only that capability. The installed compiler is not
modified; an upstream version with the correct capability needs no overlay.

## iPhone playback and continuity

- In **Playback options → Video**, Picture in Picture uses AVKit with the
  rendered frames of the existing mpv session. It becomes available after the
  first video frame on supported devices. The system window can play, pause,
  skip and return to Opal. Audio-only streams have no floating video.
- For YouTube HLS video, **Stream quality → Auto** uses available renditions.
  Low Power Mode, an unplugged battery at 20% or less, serious thermal pressure
  or five seconds of buffering can lower the quality. A stable 90 seconds at
  nominal temperature permits a return to 1080p when available. A manual
  selection turns off automatic switching. A quality change reopens the
  selected stream at the saved playback position and may briefly buffer.
- **Playback statistics** shows the decoder, output and decoder drops,
  buffer duration, thermal state and Low Power Mode. Recent drops cover
  up to a minute while the panel is open. Seeking or switching items can
  reset the counters.
- Pair an Opal peer in **Settings → Device sync**. With the other device
  reachable and playing a shareable source, use **Continue from** on Home.
  To move playback in the opposite direction, use **Continue on** in the
  player's cast menu. The Home shortcut uses the authenticated handoff
  service on demand and stays hidden for private and kid profiles.
- **Downloads → Offline → Auto-download next episode** is off by default.
  After ten seconds of a saved episode, Opal looks in that paired server
  folder for an unambiguous next episode using S01E02 or 1x02 numbering.
  This can use cellular data. Incomplete listings and ambiguous matches
  are skipped. The storage limit applies before writes and existing downloads
  are retained when the limit is reduced.
- See [Shortcuts, widgets and Live Activities](../mobile/ios/Widgets.md)
  for build variants, signing requirements and Siri commands.

The following device check uses a real YouTube result. It checks whether the
AVKit window actually opens and playback advances, returns to the inline
player and exercises seeks and resume. It consumes data and can change history.

```sh
python3 scripts/ios-device.py --widgets --install --live-check youtube-pip
```
