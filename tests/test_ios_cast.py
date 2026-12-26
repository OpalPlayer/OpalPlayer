"""Run the AVFoundation cast export on macOS without contacting a receiver."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin' and all(shutil.which(t) for t in ('clang', 'ffmpeg', 'ffprobe')),
                     'requires Apple frameworks, clang and FFmpeg')
class CastExport(unittest.TestCase):
    def test_mp4_export_and_cancellation(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            src = folder / 'sample.mov'
            subprocess.run(['ffmpeg', '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=s=320x180:r=24:d=2',
                            '-f', 'lavfi', '-i', 'sine=duration=2', '-c:v', 'mpeg4', '-c:a', 'aac', src], check=True)
            stub = folder / 'probe.m'
            stub.write_text("""
#import <Foundation/Foundation.h>
extern size_t opal_ios_export_mp4(const char *, size_t, char *, size_t, uint64_t);
bool opal_ios_conversion_cancelled(uint64_t generation) { return generation != 1; }
int main(int argc, char **argv) {
    @autoreleasepool {
        char output[2048] = {0};
        if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) return 77;
        if (opal_ios_export_mp4(argv[1], strlen(argv[1]), output, sizeof output, 2)) return 2;
        if (*output && [NSFileManager.defaultManager fileExistsAtPath:@(output)]) return 3;
        if (!opal_ios_export_mp4(argv[1], strlen(argv[1]), output, sizeof output, 1)) return 4;
        puts(output);
    }
}
""")
            exe = folder / 'probe'
            subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'AVFoundation',
                            ROOT / 'mobile/ios/cast.m', stub, '-o', exe], check=True)
            probe = subprocess.run([exe, src], capture_output=True,
                                   text=True, timeout=45)
            if probe.returncode == 77:
                self.skipTest('host is under thermal pressure')
            self.assertEqual(probe.returncode, 0, probe.stderr)
            out = Path(probe.stdout.strip())
            self.assertEqual(out.parent.resolve(), folder.parent.resolve())
            self.assertTrue(out.match('opal-cast-*.mp4'))
            self.addCleanup(out.unlink, missing_ok=True)
            streams = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams',
                                                          '-of', 'json', out]))['streams']
            self.assertEqual({stream['codec_name'] for stream in streams}, {'h264', 'aac'})
