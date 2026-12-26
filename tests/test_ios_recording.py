"""Exercise the iOS remux worker against a local stream with host FFmpeg."""
import ctypes
import functools
import http.server
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Source(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


@unittest.skipUnless(all(shutil.which(tool) for tool in ('clang', 'ffmpeg', 'ffprobe', 'pkg-config')),
                     'needs clang and FFmpeg development libraries')
class Recording(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if subprocess.call(['pkg-config', '--exists', 'libavformat', 'libavcodec', 'libavutil']):
            raise unittest.SkipTest('missing FFmpeg development libraries')
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        flags = subprocess.check_output(['pkg-config', '--cflags', '--libs', 'libavformat',
                                         'libavcodec', 'libavutil'], text=True)
        stub = cls.root / 'cancel.c'
        stub.write_text('#include <stddef.h>\n_Bool opal_ios_record_cancelled(size_t slot) { return slot == 1; }')
        lib = cls.root / 'recorder.so'
        subprocess.run(['clang', '-shared', '-fPIC', '-Wall', '-Werror', str(ROOT / 'mobile/ios/recording.c'),
                        str(stub), '-o', str(lib), *shlex.split(flags)], check=True)
        cls.record = ctypes.CDLL(str(lib)).opal_ios_record
        cls.record.argtypes = [ctypes.c_size_t, *([ctypes.c_char_p] * 4), ctypes.c_uint]
        cls.record.restype = ctypes.c_int
        subprocess.run(['ffmpeg', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=s=160x90:r=24:d=6',
                        '-f', 'lavfi', '-i', 'sine=duration=6', '-c:v', 'mpeg2video', '-c:a', 'aac',
                        str(cls.root / 'live.ts')], check=True)
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), functools.partial(Source, directory=temp.name))
        cls.addClassCleanup(server.server_close)
        cls.addClassCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cls.url = f'http://127.0.0.1:{server.server_port}/live.ts'.encode()

    def test_time_limit_and_stream_copy(self):
        out = self.root / 'out.ts'
        self.assertEqual(self.record(0, self.url, b'Opal', b'', bytes(out), 2), 1)
        meta = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams',
                                                  '-show_format', '-of', 'json', str(out)]))
        self.assertEqual([s['codec_name'] for s in meta['streams']], ['mpeg2video', 'aac'])
        self.assertAlmostEqual(float(meta['format']['duration']), 2, delta=0.25)

    def test_no_overwrite(self):
        path = self.root / 'already.ts'
        path.write_bytes(b'prior recording')
        self.assertEqual(self.record(0, self.url, b'', b'', bytes(path), 1), -1)
        self.assertEqual(path.read_bytes(), b'prior recording')

    def test_cancel_and_missing_stream_leave_no_output(self):
        path = self.root / 'cancelled.ts'
        for slot, url in [(1, self.url), (0, self.url + b'.missing')]:
            self.assertEqual(self.record(slot, url, b'', b'', bytes(path), 1), -1)
            self.assertFalse(path.exists())


if __name__ == '__main__':
    unittest.main()
