"""Windows desktop smoke test. Pass --binary zig-out/bin/opal.exe.

Exercise Ctrl+O, cancellation, Unicode media playback and closing the window.
Only send messages to windows owned by our isolated child.
"""
import argparse
import ctypes
from ctypes import wintypes
from pathlib import Path
import sys
import time
import unittest
import wave

import test_setup_token_live as live


@unittest.skipUnless(sys.platform == "win32", "Windows common file dialog")
class WindowsOpenTest(unittest.TestCase):
    def test_pick_and_close(self):
        if live.BINARY is None:
            self.skipTest("pass --binary to run the desktop smoke test")
        app = live.IsolatedOpal(self)
        self.addCleanup(app.stop)
        profile = app.config_root / "opal"
        profile.mkdir(parents=True)
        for folder in ("Desktop", "Documents"):
            (app.root / "home" / folder).mkdir(parents=True)
        with live.database(profile / "opal.db") as db:
            db.execute("CREATE TABLE config(key TEXT PRIMARY KEY, value TEXT)")
            db.executemany("INSERT INTO config VALUES(?,?)", [
                ("web_remote", "1"), ("web_bind", "loopback"), ("onboarded", "1"),
            ])
        media = app.root / "Café 日本語.wav"
        with wave.open(str(media), "wb") as audio:
            audio.setparams((1, 2, 8000, 0, "NONE", ""))
            audio.writeframes(bytes(8000 * 2 * 20))
        app.start(windowed=True)
        user = ctypes.windll.user32
        callback = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

        def find(class_name, parent=None, control=None):
            found = []

            @callback
            def visit(hwnd, _):
                pid = wintypes.DWORD()
                user.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
                if pid.value == app.process.pid and user.IsWindowVisible(hwnd):
                    name = ctypes.create_unicode_buffer(128)
                    user.GetClassNameW(hwnd, name, len(name))
                    if name.value == class_name and (control is None or user.GetDlgCtrlID(hwnd) == control):
                        found.append(hwnd)
                return True

            user.EnumChildWindows(parent, visit, 0)
            return next(iter(found), None)

        def wait(check):
            deadline = time.monotonic() + 6
            while time.monotonic() < deadline:
                value = check()
                if value:
                    return value
                time.sleep(.03)
            self.fail(f"Windows UI timed out\n{app.safe_log()}")

        window = wait(lambda: find("SDL_app"))

        def open_dialog():
            for key, up in [(17, False), (79, False), (79, True), (17, True)]:
                flags = 1 | (user.MapVirtualKeyW(key, 0) << 16)
                user.PostMessageW(window, 0x101 if up else 0x100, key, flags | (0xc0000000 if up else 0))
                time.sleep(.03)
            return wait(lambda: find("#32770"))

        dialog = open_dialog()
        user.PostMessageW(dialog, 0x10, 0, 0)
        wait(lambda: not user.IsWindow(dialog))
        wait(lambda: user.IsWindowEnabled(window))
        dialog = open_dialog()
        filename = wait(lambda: find("Edit", dialog, 1148))
        self.assertTrue(user.SendMessageW(filename, 0x000C, 0, ctypes.c_wchar_p(str(media))))
        user.PostMessageW(dialog, 0x111, 1, user.GetDlgItem(dialog, 1))
        wait(lambda: not user.IsWindow(dialog))
        wait(lambda: app.log_contains("file-loaded(audio-only)"))
        user.PostMessageW(window, 0x10, 0, 0)
        self.assertEqual(app.process.wait(timeout=8), 0, app.safe_log())
        self.assertFalse(app.log_contains("forcing process exit"), app.safe_log())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--port", type=int, default=41867)
    args = parser.parse_args()
    live.BINARY = args.binary.resolve()
    live.PORT = args.port
    unittest.main(argv=[__file__], verbosity=2)
