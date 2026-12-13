# Helper tools

Opal runs a handful of outside programs. This page says what each one is for,
where Opal looks for it, and how to install it. In the app, everything here is
on **Settings › Tools**.

| Tool | Used for | Opal installs it | If you install it yourself |
| --- | --- | --- | --- |
| yt-dlp | Playing and downloading web video | Yes (verified release binary) | Any copy on `PATH` |
| Deno | The JavaScript runtime yt-dlp needs for YouTube | Yes (~45 MB, verified) | `brew install deno`, `winget install DenoLand.Deno` |
| FFmpeg | Clip export, Live TV recording, thumbnails, the web player | Ships with the Windows build | `brew install ffmpeg`, `apt install ffmpeg` |
| gallery-dl | Image galleries and wallpaper sources | Yes (into Opal's Python environment) | `pipx install gallery-dl` |
| Java 21+ | The Suwayomi manga server | Yes (~50 MB Eclipse Temurin runtime, pinned) | `brew install openjdk`, `winget install EclipseAdoptium.Temurin.21.JRE` |
| Python | Voice features, the stealth browser, gallery-dl | Windows: yes (through the bundled `uv`) | Any Python 3 that starts |

## Where Opal looks

For every tool, in this order:

1. **Your own path**, if you set one with the pencil button in Settings › Tools.
2. **Opal's own copy**, under the config folder (`%APPDATA%\opal`,
   `~/Library/Application Support/opal`, `~/.config/opal`): `bin/` for yt-dlp
   and Deno, `tools/jre/` for Java, `venv/` for Python and gallery-dl.
3. **Beside the Opal executable** (FFmpeg on Windows).
4. **Well-known system folders** (`/opt/homebrew/bin`, `/usr/local/bin`,
   `/usr/bin`, …). An app launched from the Dock or a desktop shortcut does not
   inherit your shell's `PATH`, so these are checked directly.
5. **`PATH`.**

A tool that is found is also run once with its version flag. One that does not
start, or a Java older than 21, is shown as not working instead of being used.

## Installs

Nothing is downloaded until you press **Install** (or **Start server** on the
Suwayomi card, which fetches Java when the computer has none). Each install:

- downloads over HTTPS into a staging file beside the final location;
- checks the SHA-256 (pinned in the source for Java and the Suwayomi server,
  from the release's checksum file for yt-dlp and Deno);
- runs the staged program to confirm it works;
- then swaps it into place, keeping the previous copy until the new one runs.

gallery-dl is installed with `pip` into Opal's Python environment, because its
release binaries publish no checksums; `pip` checks the package against the
hash PyPI lists for it.

To remove everything Opal installed, use **Settings › Storage**: *Helper
binaries*, *Java runtime* and *Python environment*.

## Servers

Jackett and Suwayomi are servers Opal can download and run for you. Settings ›
Tools shows whether each is running and links to its page.

**Suwayomi** keeps its library in `suwayomi-data/` inside Opal's config folder
and listens on this computer only (`127.0.0.1:4567`). If an earlier Opal already
ran the embedded server against Suwayomi's default folder, that folder stays in
use so your library does not move. A server you left running starts again with
Opal; pressing **Stop** turns that off.

If something else already answers on port 4567 as a Suwayomi server, Opal uses
it instead of starting a second one. If another program holds the port, Start
says so.

## Remote API

`GET /api/tools` returns the same status as the settings page.
`POST /api/tools?action=install&id=<tool>` and `action=recheck` need an admin
session or the machine token. `action=set-path` makes the host run a program you
name, so it takes the machine token only.

Tool ids: `yt-dlp`, `deno`, `ffmpeg`, `gallery-dl`, `java`, `python`.
