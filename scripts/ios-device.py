#!/usr/bin/env python3
"""Build/install Opal on a physical iOS device or an explicitly selected Simulator."""
import argparse
import datetime
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = 'com.debpalash.opal.ios'
OUTPUT = ROOT / '.zig-cache/ios-xcode/Build/Products/Release-iphoneos/Opal.app'


def simulator_device(requested=None):
    data = json.loads(capture(['xcrun', 'simctl', 'list', 'devices', 'available', '--json']))
    devices = [d for rows in data.get('devices', {}).values() for d in rows if d.get('isAvailable') and 'iPhone' in d.get('name', '')]
    if requested:
        devices = [d for d in devices if requested in (d['udid'], d['name'])]
    if not devices:
        raise RuntimeError('No installed iPhone Simulator is available.')
    devices.sort(key=lambda d: d.get('state') != 'Booted')
    return devices[0]


def run(argv, **kwargs):
    return subprocess.run([str(x) for x in argv], cwd=ROOT, check=True, **kwargs)


def capture(argv):
    return run(argv, capture_output=True, text=True).stdout


SEEK_STEPS = 'live_forward live_back live_pause live_paused_seek live_play'
LIVE_STEPS = {
    'radio': 'live_radio live_station',
    'podcasts': 'live_podcasts live_feed live_episode',
    'iptv': 'live_channels live_channel',
    'youtube-pip': f'live_youtube live_movie live_pip live_inline {SEEK_STEPS} live_home live_resume',
    'youtube': f'live_youtube live_movie {SEEK_STEPS} live_home live_resume',
    # Run 'quit' then 'restore': the app is killed between them.
    'quit': 'live_youtube live_movie live_forward live_quit',
    'restore': 'live_offer live_restore',
    'close': 'live_youtube live_close live_close_late live_movie',
    'anime': f'live_anime live_season live_animation {SEEK_STEPS}',
    'series': f'live_series {SEEK_STEPS}',
}


def playback_smoke(command, stop_command, timeout=30, *, phone_check=False, music_check=False, content_check=False, live_check=None):
    """Require an advancing shared-player clock AND a displayed video frame.

    A hung main thread cannot fire its timer. Bound that case from the host
    and always stop the test app so a failed test cannot leave it spinning.
    """
    with tempfile.TemporaryDirectory(prefix='opal-ios-smoke-') as temp, open(Path(temp) / 'console', 'w') as output, open(Path(temp) / 'console', errors='replace') as reader:
        process = subprocess.Popen([str(x) for x in command], cwd=ROOT, stdout=output, stderr=subprocess.STDOUT)
        transcript = ''
        try:
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                chunk = reader.read()
                transcript += chunk
                if 'Failed rendering OSD' in transcript:
                    raise RuntimeError('mpv could not render the subtitle or on-screen display')
                if 'after expanded child' in transcript and 'rectFor() got child' in transcript:
                    raise RuntimeError('DVUI layout error: a child was allocated no space after an expanding widget')
                if (phone_check or music_check or content_check or live_check) and 'OPAL_UITEST_DONE failures=' in transcript:
                    steps = re.findall(r'OPAL_UITEST (\w+) (pass|fail)\b', transcript)
                    for step, status in steps:
                        print(step, status, flush=True)
                    for line in transcript.splitlines():
                        if re.search(r'OPAL_UITEST \w+ fail\b', line):
                            print(line[line.index('OPAL_UITEST '):], flush=True)
                    for line in transcript.splitlines():
                        if 'OPAL_POWER thermal=' in line:
                            print(line[line.index('OPAL_POWER thermal='):], flush=True)
                    required = {'home', 'week_open', 'week_close', 'tabs_hide', 'tabs_reveal',
                                'tab_library', 'browse_hub', 'browse_tile',
                                'more_hub', 'settings', 'downloads', 'queue', 'search', 'landscape',
                                'tabs_landscape_hide', 'tabs_edge', 'browse_landscape', 'player_file',
                                'frame_toggle', 'frame_restore', 'options_landscape', 'portrait',
                                'audio_tracks', 'subtitle_tracks', 'subtitle_close',
                                'power_start', 'power_hidden', 'power_return', 'resume_home', 'seek_start', 'seek_forward', 'seek_back',
                                'seek_pause', 'seek_paused', 'seek_play'}
                    if music_check:
                        required = {'music_search', 'music_play', 'music_art', 'music_pause', 'music_seek',
                                    'music_resume', 'music_lyrics', 'music_wide', 'music_portrait', 'music_next',
                                    'music_previous', 'music_advance', 'music_shuffle', 'music_repeat',
                                    'youtube_music_search', 'youtube_music_play'}
                    if content_check:
                        required = set(('home tab_library browse_hub browse_tile search movies tv_catalog tv_detail tv_reopen '
                                        'tv_wide portrait YouTube Anime Drama Iptv Music Radio Podcasts Comics '
                                        'Novels RSS Web history downloads queue').split())
                    if live_check:
                        required = set(LIVE_STEPS[live_check].split())
                    if not required.issubset({name for name, status in steps if status == 'pass'}) or 'OPAL_UITEST_DONE failures=0' not in transcript:
                        raise RuntimeError('Phone layout or playback check failed')
                    return
                if not (phone_check or music_check or content_check or live_check) and 'OPAL_IOS_SHARED_PLAYER_OK ' in transcript:
                    for line in transcript.splitlines():
                        if 'OPAL_POWER thermal=' in line:
                            print(line[line.index('OPAL_POWER thermal='):], flush=True)
                    print(next(line for line in transcript.splitlines() if 'OPAL_IOS_SHARED_PLAYER_OK ' in line), flush=True)
                    return
                if 'OPAL_IOS_SHARED_PLAYER_FAILED ' in transcript or process.poll() is not None:
                    raise RuntimeError('Shared player playback failed:\n' + transcript[-4000:])
                time.sleep(0.05)
            raise RuntimeError('Shared player playback timed out:\n' + transcript[-4000:])
        finally:
            try:
                if callable(stop_command):
                    stop_command()
                else:
                    subprocess.run([str(x) for x in stop_command], cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()


def prepare_zig_library(source, destination):
    """Local workaround for Zig 0.17's iOS processReplace/NullFile bug.

    iOS cannot replace its process. The incorrect std.process capability flag
    otherwise instantiates Darwin spawn code and prevents ALL Threaded I/O.
    Only this build uses the overlay; the installed compiler stays untouched.
    """
    process = source / 'std/process.zig'
    text = process.read_text()
    declaration = text.split('pub const can_replace = switch (native_os) {', 1)[-1].split('};', 1)[0]
    if '.ios' in declaration:
        return source
    old = '.windows, .haiku, .wasi => false,'
    if old not in declaration:
        raise RuntimeError('Unrecognized Zig process capability declaration; review the iOS toolchain workaround.')
    patched = text.replace(old, '.windows, .haiku, .wasi, .ios, .tvos, .visionos, .watchos => false,', 1)
    destination = destination / hashlib.sha256((str(source) + text).encode()).hexdigest()[:16]
    def mirror(src, dst):
        dst.mkdir(parents=True, exist_ok=True)
        for item in src.iterdir():
            target = dst / item.name
            if item == process:
                if not target.exists() or target.read_text() != patched:
                    target.write_text(patched)
            elif item == source / 'std':
                mirror(item, target)
            elif not target.exists():
                target.symlink_to(item.resolve(), target_is_directory=item.is_dir())
    mirror(source, destination)
    return destination


def zig_library():
    environment = capture(['zig', 'env'])
    match = re.search(r'\.lib_dir = "([^"]+)"', environment)
    if not match:
        raise RuntimeError('Could not find the Zig 0.17 library directory.')
    return prepare_zig_library(Path(match[1]), ROOT / '.zig-cache/ios-zig-lib')


def patch_scroll(text):
    """Give dvui's scroll container time-based touch momentum (src/mobile/fling.zig)."""
    start = text.index('    if (!self.finger_down and self.si.velocity.nonZero()) {')
    end = text.index('    // bounce back if we went too far and finger is up', start)
    text = text[:start] + '''    const dt = dvui.secondsSinceLastFrame();
    const was_down = dvui.dataGet(null, self.data().id, "_fling_down", bool) orelse false;
    dvui.dataSet(null, self.data().id, "_fling_down", self.finger_down);
    if (self.finger_down or was_down) {
        self.si.velocity.x = fling.follow(self.si.velocity.x, self.finger_moved.x, dt, self.finger_down);
        self.si.velocity.y = fling.follow(self.si.velocity.y, self.finger_moved.y, dt, self.finger_down);
        if (!self.finger_down) dvui.refresh(null, @src(), self.data().id);
    } else if (self.si.velocity.nonZero()) {
        const before = self.si.viewport.topLeft();
        const x = fling.coast(self.si.velocity.x, dt);
        const y = fling.coast(self.si.velocity.y, dt);
        self.si.viewport.x += x.moved;
        self.si.viewport.y += y.moved;
        self.si.velocity = .{ .x = x.speed, .y = y.speed };
        if (self.si.velocity.nonZero()) {
            coasting = true;
            dvui.refresh(null, @src(), self.data().id);
        }
        if (self.init_opts.user_scroll) |us| us.* = us.*.plus(self.si.viewport.topLeft().diff(before));
    }

''' + text[end:]
    for old, new in (
        ('            self.si.velocity.y = -motion.y / rs.s;\n', '            self.finger_moved.y -= motion.y / rs.s;\n'),
        ('            self.si.velocity.x = -motion.x / rs.s;\n', '            self.finger_moved.x -= motion.x / rs.s;\n'),
        ('finger_down: bool = false,\n', '''finger_down: bool = false,
finger_moved: Point = Point{},

const fling = @import("fling.zig");
var coasting: bool = false;
/// True once per frame drawn while a flicked list is still moving.
pub fn takeCoasting() bool {
    defer coasting = false;
    return coasting;
}
'''),
    ):
        if text.count(old) != 1:
            raise RuntimeError('dvui scroll container changed; review the iOS momentum patch.')
        text = text.replace(old, new)
    return text


def patch_touch(text):
    """A touch iOS takes over (edge swipe, notification pull) is cancelled, not
    lifted. dvui ignored that, so the pressed widget swallowed the next tap.
    Releasing off the left edge ends the press without clicking anything."""
    anchor = '        if (sdl3) c.SDL_EVENT_FINGER_MOTION else c.SDL_FINGERMOTION => {'
    if text.count(anchor) != 1 or 'FINGER_CANCELED' in text:
        raise RuntimeError('dvui touch input changed; review the iOS cancelled-touch patch.')
    # Search words, links and logins are what gets typed here, so no automatic
    # capitals or corrections.
    keyboard = 'toErr(c.SDL_StartTextInput(self.window), "SDL_StartTextInput in textInputRect") catch return;'
    if text.count(keyboard) != 1:
        raise RuntimeError('dvui keyboard start changed; review the iOS keyboard patch.')
    text = text.replace(keyboard, '''const traits = c.SDL_CreateProperties();
            defer c.SDL_DestroyProperties(traits);
            _ = c.SDL_SetNumberProperty(traits, c.SDL_PROP_TEXTINPUT_CAPITALIZATION_NUMBER, c.SDL_CAPITALIZE_NONE);
            _ = c.SDL_SetBooleanProperty(traits, c.SDL_PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN, false);
            toErr(c.SDL_StartTextInputWithProperties(self.window, traits), "SDL_StartTextInputWithProperties in textInputRect") catch return;''')
    return text.replace(anchor, '''        c.SDL_EVENT_FINGER_CANCELED => {
            _, const y = self.rotation.mapPoint(event.tfinger.x, event.tfinger.y, 1, 1);
            return try win.addEventPointer(.{ .button = .touch0, .action = .release, .xynorm = .{ .x = -1, .y = y } });
        },
''' + anchor)


def patched_dvui():
    """Copy the pinned dvui with Opal's touch momentum. The pinned package,
    which every other platform builds against, is never modified."""
    pin = re.search(r'\.hash = "(dvui-[^"]+)"', (ROOT / 'build.zig.zon').read_text())[1]
    source = ROOT / 'zig-pkg' / pin
    if not source.is_dir():
        run(['zig', 'build', '--fetch'])
    scroll, touch = Path('src/widgets/ScrollContainerWidget.zig'), Path('src/backends/sdl.zig')
    text, physics = patch_scroll((source / scroll).read_text()), (ROOT / 'src/mobile/fling.zig').read_text()
    target = ROOT / '.zig-cache/ios-dvui' / pin
    if not target.is_dir():
        partial = target.with_name(pin + '.partial')
        shutil.rmtree(partial, ignore_errors=True)
        shutil.copytree(source, partial)
        partial.rename(target)
    for path, content in ((scroll, text), (touch, patch_touch((source / touch).read_text())), (scroll.with_name('fling.zig'), physics)):
        if not (target / path).exists() or (target / path).read_text() != content:
            (target / path).write_text(content)
    return target


def physical_device(requested=None):
    with tempfile.TemporaryDirectory(prefix='opal-ios-device-') as temp:
        path = Path(temp) / 'devices.json'
        run(['xcrun', 'devicectl', 'list', 'devices', '--json-output', path], stdout=subprocess.DEVNULL)
        devices = json.loads(path.read_text()).get('result', {}).get('devices', [])
    physical = [d for d in devices if d.get('hardwareProperties', {}).get('reality') == 'physical'
                and d.get('connectionProperties', {}).get('pairingState') == 'paired']
    if requested:
        physical = [d for d in physical if requested in (d['identifier'], d['hardwareProperties'].get('udid'), d.get('deviceProperties', {}).get('name'))]
    if len(physical) != 1:
        raise RuntimeError('Connect one paired iPhone/iPad, or choose it with --device.')
    item = physical[0]
    return item['identifier'], item['hardwareProperties']['udid']


def stop_physical_app(device):
    with tempfile.TemporaryDirectory(prefix='opal-ios-processes-') as temp:
        path = Path(temp) / 'processes.json'
        run(['xcrun', 'devicectl', 'device', 'info', 'processes', '--device', device, '--json-output', path], capture_output=True, timeout=10)
        for process in json.loads(path.read_text()).get('result', {}).get('runningProcesses', []):
            if process.get('executable', '').endswith('/Opal.app/Opal'):
                run(['xcrun', 'devicectl', 'device', 'process', 'terminate', '--device', device, '--pid', str(process['processIdentifier']), '--kill'], capture_output=True, timeout=10)


def matching_profile(profile, udid, identities, now=None, bundle=BUNDLE):
    now = now or datetime.datetime.utcnow()
    entitlements = profile.get('Entitlements', {})
    app_id = entitlements.get('application-identifier', '')
    prefix, _, pattern = app_id.partition('.')
    if not pattern or not fnmatch.fnmatchcase(bundle, pattern):
        return None
    if udid not in profile.get('ProvisionedDevices', []) or profile.get('ExpirationDate', now) <= now:
        return None
    if not entitlements.get('get-task-allow'):
        return None
    for certificate in profile.get('DeveloperCertificates', []):
        fingerprint = hashlib.sha1(certificate).hexdigest().upper()
        if fingerprint in identities:
            result = dict(entitlements)
            result['application-identifier'] = prefix + '.' + bundle
            if 'keychain-access-groups' in result:
                result['keychain-access-groups'] = [x.replace('*', bundle) for x in result['keychain-access-groups']]
            return fingerprint, result
    return None


def signing_profile(udid, bundle=BUNDLE, identity=None, team=None):
    identities = set(re.findall(r'\b[A-F0-9]{40}\b', capture(['security', 'find-identity', '-v', '-p', 'codesigning'])))
    for directory in [Path.home() / 'Library/Developer/Xcode/UserData/Provisioning Profiles', Path.home() / 'Library/MobileDevice/Provisioning Profiles']:
        for path in sorted(directory.glob('*.mobileprovision')):
            decoded = subprocess.run(['security', 'cms', '-D', '-i', str(path)], capture_output=True)
            if decoded.returncode:
                continue
            profile = plistlib.loads(decoded.stdout)
            matched = matching_profile(profile, udid, {identity} if identity else identities, bundle=bundle)
            if matched and team and matched[1]['application-identifier'].split('.')[0] != team:
                continue
            if matched:
                return path, matched[0], matched[1]
    raise RuntimeError('No valid development signing profile covers Opal and this device. Configure development signing in Xcode.')


def assets():
    directory = ROOT / 'zig-out/ios-assets'
    icon = directory / 'Assets.xcassets/AppIcon.appiconset'
    icon.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / 'assets/opal_logo.png', icon / 'Opal.png')
    (icon / 'Contents.json').write_text(json.dumps({'images': [{'filename': 'Opal.png', 'idiom': 'universal', 'platform': 'ios', 'size': '1024x1024'}], 'info': {'author': 'xcode', 'version': 1}}))
    shutil.copy2(ROOT / 'assets/opal_logo.png', directory / 'OpalBrand.png')
    # Mirror exactly the web companion's public asset allowlist.
    web = directory / 'web'
    if web.exists():
        shutil.rmtree(web)
    table = (ROOT / 'src/services/remote_static.zig').read_text()
    for bundled, source in re.findall(r'\.bundled = "([^"]+)", \.dev = "([^"]+)"', table):
        dest = web / bundled
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / source, dest)
    if not (web / 'index.html').is_file():
        raise RuntimeError('Web companion assets missing')
    # Source catalog: the connector endpoints Install/starter-pack writes
    # (plugin_repo.readLocalManifest reads <resource root>/plugins-manifest.json).
    shutil.copy2(ROOT / 'data/plugins-manifest.json', directory / 'plugins-manifest.json')
    # std.http has no iOS trust store; ship the build host's PEM roots.
    for source in ('/etc/ssl/cert.pem', '/opt/homebrew/etc/ca-certificates/cert.pem'):
        if Path(source).exists():
            shutil.copy2(source, directory / 'cacert.pem')
            break
    else:
        raise RuntimeError('No PEM CA bundle found on the build host (/etc/ssl/cert.pem).')
    preview = directory / 'OpalPreview.mp4'
    if not preview.exists():
        run(['ffmpeg', '-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'color=c=0x0b1510:s=640x360:r=24:d=12',
             '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100:duration=12', '-vf', 'drawbox=x=260:y=120:w=120:h=120:color=0x6bce9d:t=fill',
             '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '30', '-c:a', 'aac', '-b:a', '32k', '-af', 'volume=0.01', '-movflags', '+faststart', preview])


def app_version():
    """The desktop app version (build.zig.zon) — the IPA ships the same number."""
    return re.search(r'\.version\s*=\s*"([^"]+)"', (ROOT / 'build.zig.zon').read_text()).group(1)


def version_settings(version):
    """MARKETING_VERSION=X.Y.Z and a monotonically increasing CFBundleVersion."""
    major, minor, patch = (int(part) for part in re.match(r'(\d+)\.(\d+)\.(\d+)', version).groups())
    return [f'MARKETING_VERSION={major}.{minor}.{patch}', f'CURRENT_PROJECT_VERSION={major * 10000 + minor * 100 + patch}']


# Machine-local signing material never leaves this machine: a release IPA is
# unsigned and the user's sideloading tool signs it with their own identity.
# `install()` copies the developer's provisioning profile (team, name, device
# UDIDs) into the build product, so a later build would otherwise carry it.
PRIVATE_BUNDLE_PARTS = {'embedded.mobileprovision', '_CodeSignature', 'archived-expanded-entitlements.xcent'}


def ipa_entries(app):
    """(file, archive name) pairs for Payload/<app>, without signing material."""
    app = Path(app)
    entries = []
    for path in sorted(app.rglob('*')):
        relative = path.relative_to(app)
        if PRIVATE_BUNDLE_PARTS.intersection(relative.parts) or not path.is_file():
            continue
        entries.append((path, f'Payload/{app.name}/{relative.as_posix()}'))
    return entries


MACHO_MAGICS = {b'\xcf\xfa\xed\xfe', b'\xfe\xed\xfa\xcf', b'\xca\xfe\xba\xbe'}


def release_bytes(path, strip=None):
    """File contents for the IPA. Mach-O files lose debug/local symbols: their
    stab entries hold absolute build paths (the builder's home directory)."""
    data = Path(path).read_bytes()
    if data[:4] not in MACHO_MAGICS:
        return data
    with tempfile.TemporaryDirectory() as tmp:
        copy = Path(tmp) / Path(path).name
        copy.write_bytes(data)
        (strip or (lambda target: run(['xcrun', 'strip', '-S', '-x', target])))(copy)
        return copy.read_bytes()


def package_ipa(app, destination, strip=None):
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(destination, 'w', zipfile.ZIP_DEFLATED) as ipa:
        for path, name in ipa_entries(app):
            info = zipfile.ZipInfo(name, date_time=time.localtime(path.stat().st_mtime)[:6])
            # Windows stat cannot represent the executable bit of the app binary.
            info.create_system = 3  # Unix permissions in the ZIP directory
            mode = 0o755 if path == Path(app) / 'Opal' else path.stat().st_mode & 0o777
            info.external_attr = (mode | 0o100000) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            ipa.writestr(info, release_bytes(path, strip))
    return destination


def build(simulator=False, widgets=False):
    sdk_name = 'iphonesimulator' if simulator else 'iphoneos'
    output = 'zig-out/ios-simulator' if simulator else 'zig-out/ios'
    sdk = capture(['xcrun', '--sdk', sdk_name, '--show-sdk-path']).strip()
    run(['python3', 'scripts/ios-deps.py', *(['--simulator'] if simulator else [])])
    run(['zig', 'build', '--build-file', 'build-ios.zig', '--fork=' + str(patched_dvui()), 'lib', '--release=fast', '-Dsimulator=' + str(simulator).lower(), '-Dsdk-root=' + sdk, *(['-Dsymbols=true'] if os.environ.get('OPAL_IOS_SYMBOLS') else []), '--prefix', output], env={**os.environ, 'ZIG_LIB_DIR': str(zig_library())})
    build_host(simulator, widgets)


def build_host(simulator=False, widgets=False):
    sdk_name = 'iphonesimulator' if simulator else 'iphoneos'
    output = 'zig-out/ios-simulator' if simulator else 'zig-out/ios'
    assets()
    spec = 'project-widgets.yml' if widgets else 'project.yml'
    scheme = 'OpalWidgets' if widgets else 'Opal'
    run(['xcodegen', 'generate', '--spec', 'mobile/ios/' + spec])
    command = ['xcodebuild', '-project', 'mobile/ios/' + scheme + '.xcodeproj', '-scheme', scheme, '-configuration', 'Release', '-sdk', sdk_name,
               '-destination', 'generic/platform=iOS Simulator' if simulator else 'generic/platform=iOS',
               '-derivedDataPath', '.zig-cache/ios-simulator-xcode' if simulator else ('.zig-cache/ios-widgets-xcode' if widgets else '.zig-cache/ios-xcode'), 'CODE_SIGNING_ALLOWED=NO', *version_settings(app_version())]
    if simulator:
        command += ['SUPPORTED_PLATFORMS=iphonesimulator', 'ARCHS=arm64', 'LIBRARY_SEARCH_PATHS=' + str(ROOT / output / 'lib'), 'HEADER_SEARCH_PATHS=' + str(ROOT / output / 'include')]
    run([*command, 'build'])


WIDGET_OUTPUT = ROOT / '.zig-cache/ios-widgets-xcode/Build/Products/Release-iphoneos/Opal.app'


def sign_bundle(app, profile, target):
    path, identity, entitlements = profile
    shutil.copy2(path, app / 'embedded.mobileprovision')
    target.write_bytes(plistlib.dumps(entitlements))
    run(['codesign', '--force', '--sign', identity, '--entitlements', target, '--generate-entitlement-der', '--timestamp=none', app])
    run(['codesign', '--verify', '--strict', app])


def install(device, udid, app=OUTPUT):
    if not app.exists():
        raise RuntimeError('Build the app first.')
    profile = signing_profile(udid)
    extension = app / 'PlugIns/OpalNowPlaying.appex'
    if app == WIDGET_OUTPUT and not extension.is_dir():
        raise RuntimeError('Rebuild with --widgets to embed OpalNowPlaying.')
    if extension.is_dir():
        _, identity, ent = profile
        team = ent['application-identifier'].split('.')[0]
        widget_profile = signing_profile(udid, BUNDLE + '.widgets', identity, team)
        sign_bundle(extension, widget_profile, ROOT / '.zig-cache/ios-widget-entitlements.plist')
    sign_bundle(app, profile, ROOT / '.zig-cache/ios-entitlements.plist')
    run(['xcrun', 'devicectl', 'device', 'install', 'app', '--device', device, app])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', help='Paired physical device name, UDID or CoreDevice ID')
    parser.add_argument('--skip-build', action='store_true')
    parser.add_argument('--simulator', action='store_true', help='Use the installed arm64 iOS Simulator; never connects to the phone')
    parser.add_argument('--install', action='store_true')
    parser.add_argument('--launch', action='store_true')
    parser.add_argument('--live-check', choices=LIVE_STEPS, help='Play actual content on the paired phone. Uses data and may update history, queue or transfers.')
    parser.add_argument('--live-index', type=int, default=0, help='Zero-based catalog result for --live-check')
    parser.add_argument('--live-query', help='Search query for a YouTube or podcast playback check')
    parser.add_argument('--content-check', action='store_true', help='Open live catalog and detail pages on a paired phone without starting playback')
    parser.add_argument('--music-check', action='store_true', help='Play live JioSaavn and YouTube Music results on a paired phone')
    parser.add_argument('--phone-check', action='store_true', help='Check Home, navigation, rotation, Fit/Fill, track menus and hidden playback with the bundled sample on a paired phone')
    parser.add_argument('--smoke', action='store_true', help='Verify shared-player playback within 30 seconds, then stop the test app')
    parser.add_argument('--ipa', metavar='PATH', help='Write an unsigned, profile-free IPA of the device build (for release; sideload tools sign it)')
    parser.add_argument('--widgets', action='store_true', help='Include the Home Screen widget and Live Activities on iPhone')
    args = parser.parse_args()
    if args.widgets and args.simulator:
        parser.error('--widgets currently targets a physical device')
    app = WIDGET_OUTPUT if args.widgets else OUTPUT
    if args.live_check and (args.content_check or args.ipa or args.simulator or args.smoke or args.phone_check or args.music_check):
        parser.error('--live-check runs independently on a physical phone')
    if args.live_index < 0 or (args.live_index and not args.live_check):
        parser.error('--live-index needs a nonnegative index and --live-check')
    if args.live_query and args.live_check not in ('youtube', 'youtube-pip', 'podcasts'):
        parser.error('--live-query requires --live-check youtube or podcasts')
    if args.content_check and (args.ipa or args.simulator or args.smoke or args.phone_check or args.music_check):
        parser.error('--content-check runs independently on a physical phone')
    if args.music_check and (args.ipa or args.simulator or args.smoke or args.phone_check):
        parser.error('--music-check runs independently on a physical phone')
    if args.phone_check and (args.ipa or args.simulator or args.smoke):
        parser.error('--phone-check needs a physical phone and runs separately from --smoke or --ipa')
    if not args.skip_build:
        build(args.simulator, args.widgets)
    if args.ipa:
        if args.simulator:
            raise SystemExit('--ipa packages the physical-device build; drop --simulator.')
        print(package_ipa(app, args.ipa))
        return
    if args.simulator:
        device = simulator_device(args.device)
        identifier = device['udid']
        if device.get('state') != 'Booted':
            run(['xcrun', 'simctl', 'boot', identifier])
            run(['xcrun', 'simctl', 'bootstatus', identifier, '-b'])
        if args.install:
            run(['xcrun', 'simctl', 'install', identifier, ROOT / '.zig-cache/ios-simulator-xcode/Build/Products/Release-iphonesimulator/Opal.app'])
        if args.launch or args.smoke:
            command = ['xcrun', 'simctl', 'launch', '--terminate-running-process']
            if args.smoke: command += ['--console']
            command += [identifier, BUNDLE]
            if args.smoke: command += ['--smoke-test']
            if args.smoke:
                playback_smoke(command, ['xcrun', 'simctl', 'terminate', identifier, BUNDLE])
            else:
                run(command)
        return
    check = args.phone_check or args.music_check or args.content_check or args.live_check
    if args.install or args.launch or args.smoke or check:
        device, udid = physical_device(args.device)
        if args.install:
            install(device, udid, app)
        if args.launch or args.smoke or check:
            command = ['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', device, '--terminate-existing']
            if args.smoke or check:
                mode = '--phone-check' if args.phone_check else '--smoke-test'
                if args.music_check:
                    mode = '--music-check'
                if args.live_check:
                    env = {'OPAL_LIVE_CHECK': args.live_check, 'OPAL_LIVE_INDEX': str(args.live_index)}
                    if args.live_check == 'youtube-pip':
                        env.update(OPAL_LIVE_CHECK='youtube', OPAL_LIVE_PIP='1')
                    if args.live_query:
                        env['OPAL_LIVE_QUERY'] = args.live_query
                    command += ['-e', json.dumps(env)]
                if args.content_check or args.live_check:
                    mode = '--content-check'
                command += ['--console', BUNDLE, '--', mode]
                playback_smoke(command, lambda: stop_physical_app(device),
                               timeout=220 if check else 30, phone_check=args.phone_check,
                               music_check=args.music_check, content_check=args.content_check, live_check=args.live_check)
            else:
                run([*command, BUNDLE])


if __name__ == '__main__':
    main()
