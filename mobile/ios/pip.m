// The mpv worker supplies already scaled, captioned and graded frames. AVKit
// owns the floating window, but never creates another network or audio player.
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <math.h>

extern UIWindow *opal_audio_window(void);
extern bool opal_pip_command(int command, double seconds);
extern void opal_pip_closed(bool background, bool failed);

@interface OpalPiP : NSObject <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate> {
    CVPixelBufferPoolRef _pool;
    CMVideoFormatDescriptionRef _format;
    size_t _width, _height;
    atomic_bool _inFlight;
}
@property(nonatomic, strong) AVSampleBufferDisplayLayer *layer;
@property(nonatomic, strong) AVPictureInPictureController *controller;
@property(nonatomic) double duration;
@property(nonatomic) double rate;
@property(nonatomic) BOOL starting;
@property(nonatomic) BOOL supplied;
- (void)end:(BOOL)failed;
- (void)tryStart:(int)attempt;
- (void)submit:(const uint32_t *)pixels width:(size_t)width height:(size_t)height bgr:(BOOL)bgr;
@end

// The worker takes a temporary strong reference under this lock. It never
// reads UIKit state and never waits for AVKit or a slow main queue.
static os_unfair_lock sessionLock = OS_UNFAIR_LOCK_INIT;
static OpalPiP *session;

static OpalPiP *currentSession(void) {
    os_unfair_lock_lock(&sessionLock);
    OpalPiP *s = session;
    os_unfair_lock_unlock(&sessionLock);
    return s;
}

static CMTime secondsTime(double seconds) {
    return CMTimeMakeWithSeconds(isfinite(seconds) ? MAX(0, seconds) : 0, 600);
}

@implementation OpalPiP

- (void)dealloc {
    if (_pool) CVPixelBufferPoolRelease(_pool);
    if (_format) CFRelease(_format);
}

- (void)end:(BOOL)failed {
    os_unfair_lock_lock(&sessionLock);
    BOOL owned = session == self;
    if (owned) session = nil;
    os_unfair_lock_unlock(&sessionLock);
    if (!owned) return;
    self.controller.delegate = nil;
    if (self.starting || self.controller.pictureInPictureActive) [self.controller stopPictureInPicture];
    [self.layer.sampleBufferRenderer flush];
    [self.layer removeFromSuperlayer];
    opal_pip_closed(UIApplication.sharedApplication.applicationState == UIApplicationStateBackground, failed);
}

- (void)tryStart:(int)attempt {
    if (currentSession() != self || self.starting) return;
    if (self.supplied && self.controller.pictureInPicturePossible) {
        self.starting = YES;
        [self.controller startPictureInPicture];
        return;
    }
    if (attempt >= 30) { [self end:YES]; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self tryStart:attempt + 1];
    });
}

- (CVPixelBufferRef)copyFrame:(const uint32_t *)pixels width:(size_t)w height:(size_t)h bgr:(BOOL)bgr CF_RETURNS_RETAINED {
    if (!_pool || w != _width || h != _height) {
        if (_pool) CVPixelBufferPoolRelease(_pool);
        if (_format) CFRelease(_format);
        _pool = NULL;
        _format = NULL;
        _width = w;
        _height = h;
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &_pool) != kCVReturnSuccess) return NULL;
    }
    CVPixelBufferRef buffer = NULL;
    NSDictionary *limits = @{ (id)kCVPixelBufferPoolAllocationThresholdKey: @4 };
    if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL, _pool, (__bridge CFDictionaryRef)limits, &buffer) != kCVReturnSuccess) return NULL;
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (size_t y = 0; y < h; ++y) {
        uint32_t *out = (uint32_t *)(base + y * stride);
        const uint32_t *in = pixels + y * w;
        for (size_t x = 0; x < w; ++x) {
            uint32_t value = in[x];
            // rgb0 and bgr0 do not guarantee a valid alpha byte.
            out[x] = 0xff000000u | (bgr ? value : ((value & 0xff) << 16) |
                (value & 0xff00) | ((value >> 16) & 0xff));
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

- (void)submit:(const uint32_t *)pixels width:(size_t)w height:(size_t)h bgr:(BOOL)bgr {
    // At most one outstanding copy. A newer frame supersedes dropped frames.
    if (atomic_exchange(&_inFlight, true)) return;
    CVPixelBufferRef image = [self copyFrame:pixels width:w height:h bgr:bgr];
    if (!image) { atomic_store(&_inFlight, false); return; }
    if (!_format) CMVideoFormatDescriptionCreateForImageBuffer(NULL, image, &_format);
    CMSampleBufferRef sample = NULL;
    CMSampleTimingInfo timing = { kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid };
    if (_format) CMSampleBufferCreateReadyWithImageBuffer(NULL, image, _format, &timing, &sample);
    CVPixelBufferRelease(image);
    if (!sample) { atomic_store(&_inFlight, false); return; }
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0),
                         kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (currentSession() == self) {
            AVSampleBufferVideoRenderer *renderer = self.layer.sampleBufferRenderer;
            if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed || renderer.requiresFlushToResumeDecoding)
                [renderer flush];
            if (renderer.readyForMoreMediaData) {
                [renderer enqueueSampleBuffer:sample];
                self.supplied = YES;
            }
        }
        CFRelease(sample);
        atomic_store(&self->_inFlight, false);
    });
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.starting = NO;
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    [self end:NO];
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller failedToStartPictureInPictureWithError:(NSError *)error {
    [self end:YES];
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))completion {
    completion(currentSession() == self && opal_pip_command(3, 0));
}

- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)controller {
    return self.rate == 0;
}
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)controller {
    return CMTimeRangeMake(kCMTimeZero, self.duration > 0 ? secondsTime(self.duration) : kCMTimePositiveInfinity);
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller setPlaying:(BOOL)playing {
    if (currentSession() != self || !opal_pip_command(playing, 0)) return;
    self.rate = playing ? 1 : 0;
    CMTimebaseSetRate(self.layer.controlTimebase, self.rate);
    [controller invalidatePlaybackState];
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller skipByInterval:(CMTime)interval completionHandler:(void (^)(void))completion {
    double offset = CMTimeGetSeconds(interval);
    if (currentSession() == self && opal_pip_command(2, offset)) {
        CMTimebaseRef clock = self.layer.controlTimebase;
        double next = CMTimeGetSeconds(CMTimebaseGetTime(clock)) + offset;
        CMTimebaseSetTime(clock, secondsTime(MIN(next, self.duration)));
        [controller invalidatePlaybackState];
    }
    completion();
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller didTransitionToRenderSize:(CMVideoDimensions)size {
    // mpv supplies the same source aspect at every PiP window size.
}
@end

bool opal_pip_supported(void) {
    return [AVPictureInPictureController isPictureInPictureSupported];
}

bool opal_pip_begin(double position, double duration, double rate) {
    UIWindow *window = opal_audio_window();
    if (!window || !opal_pip_supported() || currentSession()) return false;
    CMTimebaseRef clock = NULL;
    if (CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &clock) != noErr) return false;
    CMTimebaseSetTime(clock, secondsTime(position));
    CMTimebaseSetRate(clock, rate);
    OpalPiP *s = [OpalPiP new];
    s.duration = duration;
    s.rate = rate;
    s.layer = [AVSampleBufferDisplayLayer layer];
    s.layer.controlTimebase = clock;
    CFRelease(clock);
    s.layer.videoGravity = AVLayerVideoGravityResizeAspect;
    s.layer.frame = window.bounds;
    // Attach the inline source beneath SDL. Only the detached system window
    // displays its video, never a second copy over the application controls.
    [window.layer insertSublayer:s.layer atIndex:0];
    AVPictureInPictureControllerContentSource *source =
        [[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:s.layer playbackDelegate:s];
    s.controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
    if (!s.controller) { [s.layer removeFromSuperlayer]; return false; }
    s.controller.delegate = s;
    os_unfair_lock_lock(&sessionLock);
    session = s;
    os_unfair_lock_unlock(&sessionLock);
    [s tryStart:0];
    return true;
}

void opal_pip_frame(const void *pixels, uint32_t width, uint32_t height, bool bgr) {
    @autoreleasepool {
        [currentSession() submit:pixels width:width height:height bgr:bgr];
    }
}

void opal_pip_state(double position, double duration, double rate) {
    OpalPiP *s = currentSession();
    if (!s) return;
    CMTimebaseRef clock = s.layer.controlTimebase;
    BOOL changed = s.rate != rate || s.duration != duration;
    if (s.rate != rate) CMTimebaseSetRate(clock, rate);
    if (fabs(CMTimeGetSeconds(CMTimebaseGetTime(clock)) - position) > 1.0) {
        CMTimebaseSetTime(clock, secondsTime(position));
        changed = YES;
    }
    if (changed) {
        s.rate = rate;
        s.duration = duration;
        [s.controller invalidatePlaybackState];
    }
}

void opal_pip_stop(void) {
    OpalPiP *s = currentSession();
    if (!s) return;
    if (NSThread.isMainThread) [s end:NO];
    else dispatch_async(dispatch_get_main_queue(), ^{ [s end:NO]; });
}

// The physical-device check requires AVKit's actual transition, not a request.
bool opal_pip_showing(void) {
    return currentSession().controller.isPictureInPictureActive;
}
