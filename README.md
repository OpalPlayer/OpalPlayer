<div align="center">

<img src="assets/logo.svg" width="72" alt="Opal open-source media player logo" />

# Opal

### The open-source media player that streams everything — a Stremio and Kodi alternative, and a Plex, Jellyfin and Emby client, in one native binary.

#### Movies, TV, anime, live TV, YouTube, torrents, manga, comics, music, podcasts, radio and local AI

`Torrent streamer · Movie & TV hub · Anime player · YouTube client · Live TV / IPTV · Stremio add-ons`<br>
`Manga & comic reader · Plex, Jellyfin & Emby client · Casting · Watch parties · Subtitles · Translation`<br>
`Downloads · RSS · Plugins · Web browser · Local AI · Voice control · MCP agent tools`

[![Latest release](https://img.shields.io/github/v/release/OpalPlayer/OpalPlayer?label=release&color=8b5cf6)](https://github.com/OpalPlayer/OpalPlayer/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/OpalPlayer/OpalPlayer/total?color=8b5cf6)](https://github.com/OpalPlayer/OpalPlayer/releases)
[![Stars](https://img.shields.io/github/stars/OpalPlayer/OpalPlayer?color=8b5cf6)](https://github.com/OpalPlayer/OpalPlayer/stargazers)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-8b5cf6)](LICENSE)
[![CI](https://github.com/OpalPlayer/OpalPlayer/actions/workflows/ci.yml/badge.svg)](https://github.com/OpalPlayer/OpalPlayer/actions/workflows/ci.yml)

**macOS · Linux · Windows · iOS · Android (preview)**

**[Download](https://github.com/OpalPlayer/OpalPlayer/releases/latest)** · [Website](https://opal.palash.dev) · [Features](#everything-in-one-app) · [Compare](#opal-vs-stremio-kodi-plex-and-jellyfin) · [Install](#get-it) · [FAQ](#faq) · [What’s new](CHANGELOG.md)

</div>

![Opal media player showing the Comics tab with an icon beside each comic and manga source.](assets/releases/v0.9.10/comic-sources.png)

<sub>Every comic source has its own icon in the Comics bar. Native UI capture with staged data.</sub>

## What is Opal?

**Opal is a free, open-source (GPL-3.0) media player and streaming hub for macOS, Linux and Windows, with iOS and Android previews.** One native app searches and plays movies, TV shows, anime, live TV, YouTube, torrents, manga, music and podcasts from the sources you choose, and connects to your existing Plex, Jellyfin and Emby libraries.

- **One app instead of a dozen.** A torrent streamer, IPTV player, anime player, YouTube client, manga reader and media-server client behind one search box.
- **No server, no account, no subscription, no telemetry.** Watch history and settings live in a local SQLite file on your machine.
- **Stream torrents while they download.** Open a magnet and playback starts as the first pieces arrive.
- **Works with Stremio add-ons.** Install stream add-ons, with optional Real-Debrid or AllDebrid.
- **You choose the sources.** Opal hosts no media and ships no catalog of titles. The bundled catalog lists 190+ optional sources, and every one starts disabled.
- **Native, not Electron.** Written in Zig with mpv for playback: one binary, no web runtime.
- **Agent-ready.** 100+ MCP tools let Claude Code, Codex or any MCP client search, play, queue and download.

## Opal vs Stremio, Kodi, Plex and Jellyfin

Streaming is split across subscriptions, servers and add-on stacks. Opal puts the playing side in one app.

| | **Opal** | Stremio | Kodi | Plex | Jellyfin |
| --- | :---: | :---: | :---: | :---: | :---: |
| Free and fully open source | ✅ GPL-3.0 | Partly | ✅ | ❌ | ✅ |
| Works without running a server | ✅ | ✅ | ✅ | ❌ | ❌ |
| No account needed | ✅ | Account to sync | ✅ | ❌ | ✅ |
| Torrent streaming | ✅ Built in | ✅ | Add-ons | ❌ | ❌ |
| One search across every source | ✅ | ✅ | Add-ons | Own library | Own library |
| Live TV / IPTV | ✅ | Add-ons | ✅ | ✅ | ✅ |
| Manga and comic reader | ✅ | ❌ | ❌ | ❌ | ❌ |
| On-device AI and MCP agent tools | ✅ | ❌ | ❌ | ❌ | ❌ |
| Plays Plex and Jellyfin libraries | ✅ Both | Add-ons | Add-ons | Plex only | Jellyfin only |
| Native TV apps | ❌ Not yet | ✅ | ✅ | ✅ | ✅ |
| Serves your library to other devices | LAN web UI | ❌ | UPnP | ✅ | ✅ |

<sub>Opal is a player and source hub. It ships no catalog and no Netflix titles; it connects to Plex and Jellyfin servers rather than replacing them. Detailed comparisons: [Opal vs Stremio](https://opal.palash.dev/compare/stremio/) · [Opal vs Kodi](https://opal.palash.dev/compare/kodi/) · [Opal vs Plex](https://opal.palash.dev/compare/plex/) · [Opal vs Jellyfin](https://opal.palash.dev/compare/jellyfin/) · [Opal vs qBittorrent](https://opal.palash.dev/compare/qbittorrent/)</sub>

## Everything in one app

| | |
| --- | --- |
| 🎬 **Movie & TV hub** | Netflix-style discovery, details, watchlists, and resume, all from your own files and sources. Browse works without an API key. |
| 🧲 **Torrent streamer** | Stream a magnet while it downloads, with queues, transfers, and an optional in-memory buffer. |
| 🧩 **Stremio add-ons** | Add stream add-ons as sources, with optional Real-Debrid or AllDebrid. |
| 🌸 **Anime player** | Anime sources, airing schedules, AniList sync, and subtitle tracks. |
| ▶️ **YouTube client** | Search and play, with SponsorBlock and browser handoff. |
| 📺 **Live TV** | IPTV and M3U channels from the sources you enable, with a programme guide. |
| 📚 **Manga & comics** | A built-in reader with MangaDex, Suwayomi and Mihon/Tachiyomi extensions. |
| 🎵 **Music, podcasts & radio** | Open music catalogs, your Subsonic, Jellyfin or Plex music, podcast directories, and internet radio. |
| 🗂️ **Plex, Jellyfin & Emby client** | Browse and play your existing server libraries, with resume synced back to the server. |
| 🌐 **Web browser** | Tabs, extensions, and send-to-player (macOS). |
| 📡 **Casting & watch parties** | Cast to another screen or watch in sync with friends. |
| 💬 **Subtitles & translation** | Pick tracks, fetch subtitles, and translate them on the fly. |
| ⬇️ **Downloads & RSS** | Download queues, plus RSS feeds for torrents and podcasts. |
| 🔌 **Plugins** | Install only the sources you want; every source starts disabled. |
| 🧠 **Local AI & voice** | Optional on-device recommendations, voice control, and OCR. |
| 🤖 **Agent automation** | 100+ MCP tools so Claude Code, Codex, or any MCP client can search, play, queue, and download. |

[Source coverage](docs/browse-sources.md) · [Roadmap](ROADMAP.md)

### Search your library and dialogue

Use **All content** in the desktop search bar. Type `scene: blue sky` to find
timestamped matches in indexed subtitles. Choose **Play at** to jump to a
match. Type `semantic: quiet coastal mysteries` to search indexed titles and
scenes by meaning. Opal uses keyword matching when local embeddings are
unavailable. Both prefixes bypass the usual source search.

### Playback and sources

Choose **Settings → General → Interface language** to preview language names
and sample labels before switching. **System** follows your device locale.
Opal includes 22 language packs for shared interface strings. Some screens
still contain English text. The picker uses [Flagpedia country icons](https://flagpedia.net/download/api)
stored locally, so opening it works offline.

To inspect a paused video frame on desktop, open **More (⋮) → Hide controls**.
Move the pointer or press a key to bring the controls back. During playback,
small pointer movements leave the picture clear and **Tab** reveals the controls.
Double-click the video to enter or leave fullscreen.

In **Wallpapers**, open an image or motion preview and press **F** to hide
the surrounding interface. Use **←** and **→** to browse, **S** to save a
favorite, and **Esc** to return to the toolbar and thumbnails.

Under **Settings → Playback → Skip intros & credits**, choose **Show button**
or **Auto-skip**. Automatic skipping uses your category choices and requires
a confident marker. Press **Tab** while watching Live TV to toggle channel details.

In **Plugins → Sources**, select **Install all plugins** or filter the list and
choose **Install matching**. Review the count before confirming. **Cancel**
keeps sources already installed. A request in progress can take a few seconds
to stop. Use **Retry failed** to retry only the sources that failed.

## See it

<table>
<tr>
<td width="50%"><img src="assets/readme/bunny-player.webp" alt="Big Buck Bunny playing in Opal’s native mpv-based video player." /></td>
<td width="50%"><img src="assets/readme/connections.webp" alt="Opal’s Connect screen for Plex, Jellyfin, Emby and other services." /></td>
</tr>
<tr>
<td align="center"><sub><b>Native player.</b> Big Buck Bunny © 2008 Blender Foundation, CC BY 3.0.</sub></td>
<td align="center"><sub><b>Connect.</b> Plex, Jellyfin, indexers, and more.</sub></td>
</tr>
<tr>
<td width="50%"><a href="assets/media/stream-a-torrent.mp4"><img src="assets/readme/torrent.webp" alt="Sintel streaming from a torrent in Opal while it downloads." /></a></td>
<td width="50%"><img src="assets/releases/v0.9.3/browser.png" alt="Opal’s native web browser with tabs and extensions." /></td>
</tr>
<tr>
<td align="center"><sub><b>Torrent streaming</b> (<a href="assets/media/stream-a-torrent.mp4">watch</a>). Sintel © Blender Foundation, CC BY 3.0.</sub></td>
<td align="center"><sub><b>Built-in browser</b> with tabs and extensions.</sub></td>
</tr>
</table>

<a id="get-it"></a>

## Get Opal

One command detects your platform and verifies the download:

```sh
curl -fsSL https://raw.githubusercontent.com/OpalPlayer/OpalPlayer/main/scripts/install.sh | sh
```

Or grab a package from [Releases](https://github.com/OpalPlayer/OpalPlayer/releases/latest):

| Platform | Install |
| --- | --- |
| **macOS** (Apple silicon) | `.dmg`, or `brew install debpalash/tap/opal` |
| **Linux** | AppImage, `.deb`, `.rpm`, or AUR `opal-media-player-bin` |
| **Windows** (alpha) | `.msi` or portable `.zip` |
| **iOS** (preview) | Sideload the `.ipa`, or [build for your device](docs/ios.md) |
| **Android** (preview) | Sideload the `.apk`, or [build it](docs/android.md) |
| **Docker** (headless, web UI) | `ghcr.io/opalplayer/opal` — [deploy guide](docs/headless-deploy.md) |

<details>
<summary><b>Install notes</b></summary>

- **macOS:** if an unnotarized DMG shows “damaged,” run `sudo xattr -cr /Applications/Opal.app`. Intel Macs need a source build with `HOMEBREW_PREFIX=/usr/local`.
- **Linux:** standard builds need glibc 2.38+. Ubuntu 20.04/22.04, Debian 12, and Mint 21 should use `_compat_amd64.deb` (glibc 2.31+); the installer picks it for you. [Compatibility details](packaging/linux-compat/README.md).
- **Windows:** expect SmartScreen prompts and rough edges. [Report an issue](https://github.com/OpalPlayer/OpalPlayer/issues).
- **Updates:** Opal checks for updates and installs them in place on macOS. Package-managed installs update through their package manager.

</details>

**First launch:** choose **Open a file** or **Browse movies & TV**. On desktop, open a film to check availability or connect a source. Opal checks that film again after setup.

## Control it from anywhere

- **From your phone:** enable **Settings → Web UI**, set **Network** to **LAN**, and scan the QR code. [Phone guide](docs/web-companion.md)
- **From your browser:** the [Opal Connect](https://github.com/OpalPlayer/extension) extension for Chrome, Edge, and Firefox sends videos to Opal and controls playback.
- **From an AI agent:** turn on **Settings → Agent Access** and connect `opal-mcp` to Claude Code, Codex, Gemini CLI, or any MCP client. Destructive tools are off until you opt in. [Agent guide](docs/mcp.md)

## FAQ

### What is Opal?

Opal is a free, open-source media player and streaming hub. It plays local files, torrents, YouTube, live TV, anime, manga, music and podcasts, and signs into Plex, Jellyfin and Emby servers, all from one native app with one search box.

### Is Opal free?

Yes. Opal is free and licensed under GPL-3.0. There is no account, no subscription, no paid tier and no telemetry.

### Is Opal a Stremio alternative?

Yes. Like Stremio, Opal puts many sources behind one search and streams torrents while they download. Unlike Stremio, the whole stack is open source, no account is involved, and torrents, live TV and manga are built in. Opal also loads Stremio stream add-ons. Stremio is still ahead on TV apps.

### Is Opal a Kodi alternative?

On a desktop, yes. Opal covers search, torrent streaming, live TV and manga without assembling add-ons. Kodi remains the better choice for a living-room box driven by a remote.

### Does Opal work with Plex, Jellyfin and Emby?

Yes, as a client. Sign into your server and Opal browses and plays your library next to every other source, and reports resume position back to the server. Emby connects through the Jellyfin sign-in and has had less testing than Plex and Jellyfin.

### Is Opal a media server like Plex or Jellyfin?

Not a full one yet. A headless Docker build serves your library and a web UI to browsers on your network, but there are no TV apps and it is not tuned for remote streaming to a household. For that, keep your Plex or Jellyfin server and connect Opal to it.

### Is Opal a Netflix alternative?

Opal gives you a Netflix-style interface (discovery, watchlists, resume, profiles) over your own files and the sources you enable. It is not a licensed streaming service: it includes no catalog of titles and no Netflix content.

### Can I watch anime in Opal instead of Crunchyroll?

Opal has an anime tab with airing schedules, AniList sync and installable anime sources, and it plays anime torrents. It is not a licensed service like Crunchyroll, and third-party source availability varies by region and over time.

### Can Opal play music like Spotify?

Opal plays music from open catalogs such as Audius, Openverse and the Internet Archive, from YouTube, and from your own Subsonic, Navidrome, Jellyfin or Plex library, with synced lyrics. It does not have Spotify's licensed catalog.

### Can Opal stream torrents without waiting for the download?

Yes. Opal treats a magnet link as playable media and starts playback while the pieces are still arriving, with seek-aware piece prioritisation. BitTorrent shares your IP address with peers.

### Does Opal support Real-Debrid?

Yes. Add a Real-Debrid or AllDebrid key and Opal passes it to the Stremio add-ons that support debrid.

### Which platforms does Opal run on? Is there a TV app?

macOS on Apple silicon, Linux, and Windows (alpha), with iOS and Android previews. There is no native Android TV, Apple TV or smart-TV app yet. Opal can cast to Chromecast and DLNA devices and has a web UI for phones.

### Is Opal legal and safe?

Opal is a player. It hosts no media, and every source is off until you install it. What you access is your responsibility: only use content you have the right to use. See the [content policy](docs/CONTENT_POLICY.md) and [privacy notes](docs/PRIVACY.md).

### How do AI agents control Opal?

Opal ships an MCP server, `opal-mcp`, with 100+ tools. Turn on **Settings → Agent Access** and Claude Code, Codex, Gemini CLI or any MCP client can search, play, queue and download. [Agent guide](docs/mcp.md)

<a id="building-from-source"></a>

## Build from source

**Zig 0.17 · dvui · mpv**: one native binary with no Electron and no web runtime.

```sh
brew install mpv sqlite sdl2 libtorrent-rasterbar webp
git clone --recurse-submodules https://github.com/OpalPlayer/OpalPlayer.git
cd OpalPlayer
zig build run
```

Desktop development launches with `zig build run` or `./dev.sh` install the
bundled source plugins in the active configuration. Each new source is added
once, so removing it later sticks. This does not install executable add-ons.
Set `OPAL_DEV_PLUGINS=0` to skip automatic installation. Use
`zig build -Ddev-plugins=true` for a standalone development binary with the
same default. Normal packaged builds keep manual installation. Use a separate
development configuration if you also run a release against the same account.

<details>
<summary><b>Linux and development</b></summary>

**Linux / Wayland:** run `./scripts/install-deps.sh`, then `make run`. Minimums: libmpv **0.34** (0.38+ recommended), libtorrent-rasterbar 2.0, SDL 2.0.22.

| Command | Purpose |
| --- | --- |
| `./dev.sh` | Hot reload |
| `just release` | ReleaseFast build |
| `zig build test` | Unit tests |
| `just test-all` | Full feature suite |

</details>

[Architecture](docs/architecture.md) · [Contributing](.github/CONTRIBUTING.md)

## Support

If Opal replaces a subscription for you, [star the repo](https://github.com/OpalPlayer/OpalPlayer/stargazers) to help others find it.

[Report a bug](.github/SUPPORT.md) · [Discussions](https://github.com/OpalPlayer/OpalPlayer/discussions) · [Ko-fi](https://ko-fi.com/debpalash) · [PayPal](https://paypal.me/palashCoder)

---

<sub>**GPL-3.0.** [License](LICENSE) · [Notices](docs/NOTICE.md). Opal plays sources you configure; it hosts no media and provides no Netflix titles. Not affiliated with Netflix, Spotify, Crunchyroll, Stremio, Kodi, Plex, Jellyfin, or Emby. Only access content you have the right to use. BitTorrent shares your IP with peers. [Content policy](docs/CONTENT_POLICY.md) · [Privacy](docs/PRIVACY.md) · [DMCA](docs/DMCA.md)</sub>
