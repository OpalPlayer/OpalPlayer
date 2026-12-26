"""Verify Opal's iOS navigation and playback surfaces without signing or a phone."""
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / "mobile" / "ios"


class SurfaceTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "requires macOS Swift")
    def test_navigation_allowlist_and_shared_playback_lifetime(self):
        with tempfile.TemporaryDirectory() as temp:
            main = Path(temp) / "main.swift"
            main.write_text("""
import Foundation
for (i, destination) in OpalDestination.allCases.enumerated() {
    precondition(destination.action == i + 1)
    precondition(OpalDestination(link: destination.url.absoluteString) == destination)
}
for unsafe in ["opal://open/pause", "opal://open/play", "opal://open/search?q=abc",
               "opal://open/player#fragment", "opal://user@open/home", "opal://open/%68ome",
               "opal://open/library/", "https://open/home", "file:///tmp/media"] {
    precondition(OpalDestination(link: unsafe) == nil)
}
let t = Date(timeIntervalSince1970: 100)
func sample(_ name: String?, _ pos: Double, _ dt: Double, playing: Bool = true,
            duration: Double = 60) -> OpalPlayback? {
    OpalPlayback(title: name, playing: playing, elapsed: pos, duration: duration, now: t.addingTimeInterval(dt))
}
precondition(sample(nil, 0, 0) == nil && sample("  ", 0, 0) == nil)
for raw in ["https://user:password@server/file", "/private/movie", "magnet:?xt=token"] {
    precondition(sample(raw, 0, 0)?.title == "Opal")
}
let initial = sample("Show", 20, 0)!
precondition(initial.expiry == t.addingTimeInterval(40))
precondition(!sample("Show", 21, 1)!.requiresUpdate(after: initial))
precondition(sample("Show", 45, 1)!.requiresUpdate(after: initial))
precondition(sample("Show", 21, 1, playing: false)!.requiresUpdate(after: initial))
precondition(sample("New item", 21, 1)!.requiresUpdate(after: initial))
precondition(sample("Live", .nan, 0, duration: .infinity)!.playbackInterval == nil)
precondition(sample("Show", -2, 0)!.position == 0 && sample("Show", 999, 0)!.position == 60)
""")
            executable = Path(temp) / "verify"
            subprocess.run(["swiftc", "-D", "OPAL_WIDGETS", IOS / "OpalSurface.swift", main, "-o", executable],
                           check=True, timeout=90)
            subprocess.run([executable], check=True, timeout=10)

    @unittest.skipUnless(shutil.which("xcodegen"), "requires XcodeGen")
    def test_extension_is_isolated_from_basic_project(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            mobile = root / "mobile" / "ios"
            mobile.mkdir(parents=True)
            for path in IOS.iterdir():
                if path.is_file() and path.name != "native-libraries.yml":
                    shutil.copyfile(path, mobile / path.name)
            (mobile / "native-libraries.yml").write_text("targets: {}\n")
            for path in ["src/macos/media_remote.m", "zig-out/ios/lib/libopal_ios.a", "zig-out/ios/lib/libSDL3.a"]:
                item = root / path
                item.parent.mkdir(parents=True, exist_ok=True)
                item.touch()
            assets = root / "zig-out" / "ios-assets"
            for folder in ["web", "Assets.xcassets"]:
                (assets / folder).mkdir(parents=True)
            for filename in ["OpalPreview.mp4", "OpalBrand.png", "cacert.pem", "plugins-manifest.json"]:
                (assets / filename).touch()
            for spec in ["project.yml", "project-widgets.yml", "project-shared-widgets.yml"]:
                subprocess.run(["xcodegen", "generate", "--quiet", "--spec", mobile / spec], check=True, timeout=30)
            base = (mobile / "Opal.xcodeproj/project.pbxproj").read_text()
            full = (mobile / "OpalWidgets.xcodeproj/project.pbxproj").read_text()
            shared = (mobile / "OpalSharedWidgets.xcodeproj/project.pbxproj").read_text()
            for project in [base, full, shared]:
                self.assertIn("OpalShortcuts.swift in Sources", project)
                self.assertIn("pip.m in Sources", project)
            self.assertNotIn("OpalNowPlaying.appex", base)
            self.assertNotIn("OPAL_WIDGETS", base)
            self.assertNotIn("CODE_SIGN_ENTITLEMENTS", base)
            self.assertIn("OpalNowPlaying.appex in Embed", full)
            self.assertIn("OPAL_WIDGETS", full)
            self.assertNotIn("CODE_SIGN_ENTITLEMENTS", full)
            self.assertIn("CODE_SIGN_ENTITLEMENTS = OpalWidgets.entitlements", shared)
            basic = plistlib.loads((assets / "Info.plist").read_bytes())
            app = plistlib.loads((assets / "OpalWithWidgets-Info.plist").read_bytes())
            extension = plistlib.loads((assets / "OpalNowPlaying-Info.plist").read_bytes())
            for info in [basic, app]:
                self.assertIn("opal", info["CFBundleURLTypes"][0]["CFBundleURLSchemes"])
            self.assertNotIn("NSSupportsLiveActivities", basic)
            self.assertTrue(app["NSSupportsLiveActivities"])
            self.assertNotIn("OpalAppGroup", app)
            self.assertNotIn("OpalAppGroup", extension)
            shared_app = plistlib.loads((assets / "OpalShared-Info.plist").read_bytes())
            shared_extension = plistlib.loads((assets / "OpalSharedNowPlaying-Info.plist").read_bytes())
            self.assertTrue(shared_app["NSSupportsLiveActivities"])
            self.assertEqual(shared_app["OpalAppGroup"], shared_extension["OpalAppGroup"])
            self.assertEqual(extension["NSExtension"]["NSExtensionPointIdentifier"], "com.apple.widgetkit-extension")
