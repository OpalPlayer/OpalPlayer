"""Check the actual iOS Picture in Picture buffer path without launching a UI."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('clang'), 'Apple frameworks required')
class PictureInPicture(unittest.TestCase):
    def test_ios_avkit_interfaces(self):
        if not shutil.which('xcrun') or subprocess.run(
                ['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], capture_output=True).returncode:
            self.skipTest('iPhone SDK required')
        subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios17.0',
                        '-fsyntax-only', '-Wall', '-Werror', '-fobjc-arc', ROOT / 'mobile/ios/pip.m'], check=True)

    def test_opaque_colors_padding_resize_and_pool_limit(self):
        # Host only stubs for the two UIKit references. All pixel pool and
        # copy operations run through the production Objective-C code.
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            stub = folder / 'probe.m'
            stub.write_text(r"""
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
@interface UIWindow : NSObject
@property (readonly) CGRect bounds;
@property (readonly) CALayer *layer;
@end
@interface UIApplication : NSObject
+ (instancetype)sharedApplication;
- (NSInteger)applicationState;
@end
@implementation UIApplication
+ (instancetype)sharedApplication { return nil; }
- (NSInteger)applicationState { return 0; }
@end
enum { UIApplicationStateBackground = 2 };
#import "pip.m"
UIWindow *opal_audio_window(void) { return nil; }
bool opal_pip_command(int cmd, double seconds) { return false; }
void opal_pip_closed(bool background, bool failed) {}
int main(void) {
    @autoreleasepool {
        OpalPiP *s = [OpalPiP new];
        const uint32_t rgb[] = {0x00332211, 0x00554433, 0x00776655, 0x00221100, 0x00aa9988, 0x00ccbbaa};
        for (int bgr = 0; bgr < 2; bgr++) {
            CVPixelBufferRef frame = [s copyFrame:rgb width:3 height:2 bgr:bgr];
            if (!frame || CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly)) return 1;
            uint8_t *base = CVPixelBufferGetBaseAddress(frame);
            uint32_t *second = (uint32_t *)(base + CVPixelBufferGetBytesPerRow(frame));
            if (*(uint32_t *)base != (bgr ? 0xff332211 : 0xff112233)) return 2;
            if (second[2] != (bgr ? 0xffccbbaa : 0xffaabbcc)) return 3;
            CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferRelease(frame);
        }
        CVPixelBufferRef held[4];
        for (int i = 0; i < 4; i++) {
            held[i] = [s copyFrame:rgb width:2 height:3 bgr:true];
            if (!held[i] || CVPixelBufferGetHeight(held[i]) != 3 || CVPixelBufferGetWidth(held[i]) != 2) return 4;
        }
        if ([s copyFrame:rgb width:2 height:3 bgr:false]) return 5;
        for (int i = 0; i < 4; i++) CVPixelBufferRelease(held[i]);
        CVPixelBufferRef next = [s copyFrame:rgb width:2 height:3 bgr:true];
        if (!next) return 6;
        CVPixelBufferRelease(next);
    }
}
""")
            exe = folder / 'probe'
            subprocess.run(['clang', '-fobjc-arc', '-mmacosx-version-min=14.0', '-I', ROOT / 'mobile/ios',
                            '-framework', 'AVKit', '-framework', 'AVFoundation', '-framework', 'CoreMedia',
                            '-framework', 'CoreVideo', '-framework', 'Foundation', '-framework', 'QuartzCore',
                            '-framework', 'CoreFoundation', stub, '-o', exe], check=True)
            subprocess.run([exe], check=True)
