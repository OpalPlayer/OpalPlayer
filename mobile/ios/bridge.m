#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <NaturalLanguage/NaturalLanguage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdatomic.h>
#include <pthread.h>
#import "OpalShortcuts.h"
#include <sqlite3.h>
void opal_ios_prepare_environment(void) {
    // Immersive: the home indicator fades out until the bottom edge is touched.
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "1");
    SDL_SetHint(SDL_HINT_VIDEO_ALLOW_SCREENSAVER, "1");
    // Catalog, queue and offline playback bypass the UIKit file picker.
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:nil];
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *support = [files URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *cache = [files URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *config = [support URLByAppendingPathComponent:@"opal" isDirectory:YES];
    [files createDirectoryAtURL:config withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
    // Torrents keep writing while the phone is locked (background audio):
    // downloads must not use the "Complete" class, which denies I/O when locked.
    NSURL *downloads = [[files URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    [files createDirectoryAtURL:downloads withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
    [files setAttributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:downloads.path error:nil];
    setenv("XDG_CONFIG_HOME", support.path.UTF8String, 1);
    setenv("XDG_CACHE_HOME", cache.path.UTF8String, 1);
    NSURL *legacy = [support URLByAppendingPathComponent:@"opal.db"];
    NSURL *current = [config URLByAppendingPathComponent:@"opal.db"];
    if ([files fileExistsAtPath:legacy.path] && ![files fileExistsAtPath:current.path]) {
        sqlite3 *from = NULL, *to = NULL;
        if (sqlite3_open_v2(legacy.path.UTF8String, &from, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK && sqlite3_open(current.path.UTF8String, &to) == SQLITE_OK) {
            sqlite3_backup *backup = sqlite3_backup_init(to, "main", from, "main");
            if (backup) { sqlite3_backup_step(backup, -1); sqlite3_backup_finish(backup); }
        }
        if (from) sqlite3_close(from);
        if (to) sqlite3_close(to);
    }
}
// Read from worker threads (TLS setup): copy once, never an autoreleased pointer.
const char *opal_ios_resource_dir(void) {
    static char *dir; static dispatch_once_t once;
    dispatch_once(&once, ^{ @autoreleasepool { dir = strdup(NSBundle.mainBundle.resourcePath.fileSystemRepresentation ?: ""); } });
    return dir;
}
void opal_ios_log(const unsigned char *bytes, size_t len) { fwrite(bytes, 1, len, stderr); fputc('\n', stderr); fflush(stderr); }
void opal_ios_metadata(void) { SDL_SetAppMetadata("Opal", "0.1.0", "com.debpalash.opal.ios"); }

// ImageIO supplies the shared image decoder's WebP seam on iOS.
int opal_webp_info(const unsigned char *bytes, size_t length, int *width, int *height) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)[NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO], NULL);
    if (!source) return 0;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    CFRelease(source);
    NSNumber *w = properties[(NSString *)kCGImagePropertyPixelWidth], *h = properties[(NSString *)kCGImagePropertyPixelHeight];
    if (w.longLongValue <= 0 || h.longLongValue <= 0 || w.longLongValue > INT_MAX || h.longLongValue > INT_MAX) return 0;
    *width = w.intValue; *height = h.intValue; return 1;
}
unsigned char *opal_webp_decode_rgba(const unsigned char *bytes, size_t length, int width, int height, size_t rgba_bytes) {
    if (width <= 0 || height <= 0 || (uint64_t)width * height * 4 != rgba_bytes) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)[NSData dataWithBytesNoCopy:(void *)bytes length:length freeWhenDone:NO], NULL);
    if (!source) return NULL;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) return NULL;
    if (CGImageGetWidth(image) != width || CGImageGetHeight(image) != height) { CGImageRelease(image); return NULL; }
    unsigned char *pixels = calloc(1, rgba_bytes);
    CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = pixels ? CGBitmapContextCreate(pixels, width, height, 8, width * 4, color, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big) : NULL;
    CGColorSpaceRelease(color);
    if (!context) { free(pixels); CGImageRelease(image); return NULL; }
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    CGContextRelease(context); CGImageRelease(image);
    for (size_t i = 0; i < rgba_bytes; i += 4) {
        unsigned alpha = pixels[i + 3];
        if (alpha && alpha < 255) for (size_t channel = 0; channel < 3; ++channel) pixels[i + channel] = MIN(255, (pixels[i + channel] * 255 + alpha / 2) / alpha);
    }
    return pixels;
}

static NSString *status_text = @"Ready to play";
static BOOL smoke_test;
static void wake_ui(void) { SDL_Event event = { .type = SDL_EVENT_USER }; SDL_PushEvent(&event); }
static atomic_int shortcut;
void opal_ios_shortcut(int action) {
    if (action < 1 || action > 7) return;
    atomic_store(&shortcut, action);
    dispatch_async(dispatch_get_main_queue(), ^{ wake_ui(); });
}
int opal_ios_take_shortcut(void) { return atomic_exchange(&shortcut, 0); }

// SDL translates UIKit openURL: callbacks into file drops, including
// custom widget URLs. Only handle Opal's own navigation links here.
static bool SDLCALL opal_shortcut_event(void *context, SDL_Event *event) {
    if (event->type == SDL_EVENT_DROP_FILE && event->drop.data &&
        !strncmp(event->drop.data, "opal://open/", 12))
        opal_ios_widget_url(event->drop.data);
    return true;
}

static UIWindow *app_window(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) if (window.isKeyWindow) return window;
    }
    // SDL also supports UIKit's legacy app-delegate lifecycle.
    for (UIWindow *window in UIApplication.sharedApplication.windows) if (window.isKeyWindow) return window;
    return nil;
}
static UIViewController *presenter(void) {
    UIViewController *root = app_window().rootViewController;
    while (root.presentedViewController && !root.presentedViewController.isBeingDismissed) root = root.presentedViewController;
    return root;
}
static void set_status(NSString *value) { status_text = value; wake_ui(); }
static void play(NSURL *url) {
    extern bool opal_ios_valid_media_url(const char *raw);
    if (!url || (!url.isFileURL && !opal_ios_valid_media_url(url.absoluteString.UTF8String)) || url.user.length || url.password.length) {
        set_status(@"Enter a valid media URL."); return;
    }
    extern bool opal_ios_open_media(const char *raw);
    NSError *audio_error = nil;
    [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeMoviePlayback options:0 error:&audio_error];
    [AVAudioSession.sharedInstance setActive:YES error:&audio_error];
    if (audio_error) { set_status(@"Could not open audio output."); return; }
    const char *location = url.isFileURL ? url.path.UTF8String : url.absoluteString.UTF8String;
    if (!opal_ios_open_media(location)) { set_status(@"Could not open media."); return; }
    set_status(@"Playing");
    if (smoke_test) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        extern bool opal_ios_player_probe(double *time, bool *video);
        double time = 0; bool video = false;
        bool ok = opal_ios_player_probe(&time, &video);
        fprintf(stderr, "OPAL_IOS_SHARED_PLAYER_%s time=%.2f texture=%d\n", ok ? "OK" : "FAILED", time, video); fflush(stderr);
    });

}
void opal_ios_safe_area(float *top, float *bottom, float *left, float *right, float *keyboard) {
    static CGFloat keyboard_overlap;
    static id observer;
    if (!observer) observer = [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        UIWindow *window = app_window();
        CGRect frame = [window convertRect:[notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromCoordinateSpace:window.windowScene.screen.coordinateSpace];
        CGRect overlap = CGRectIntersection(window.bounds, frame);
        keyboard_overlap = CGRectIsNull(overlap) ? 0 : overlap.size.height;
        wake_ui();
    }];
    UIEdgeInsets insets = app_window().safeAreaInsets;
    *top = insets.top; *bottom = MAX(insets.bottom, keyboard_overlap); *left = insets.left; *right = insets.right;
    *keyboard = keyboard_overlap;
}
// UI walk: rotate the scene like the user turning the phone.
void opal_ios_set_landscape(bool landscape) {
    UIWindowScene *scene = app_window().windowScene;
    UIInterfaceOrientationMask mask = landscape ? UIInterfaceOrientationMaskLandscapeRight : UIInterfaceOrientationMaskPortrait;
    [app_window().rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
    [scene requestGeometryUpdateWithPreferences:[[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask] errorHandler:^(NSError *error) {
        fprintf(stderr, "opal: rotate failed: %s\n", error.localizedDescription.UTF8String);
    }];
}
void opal_ios_open_demo(void) { play([NSBundle.mainBundle URLForResource:@"OpalPreview" withExtension:@"mp4"]); }

@interface OpalDocuments : NSObject <UIDocumentPickerDelegate>
@end
static OpalDocuments *documents;
@implementation OpalDocuments
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *source = urls.firstObject; if (!source) return;
    BOOL scoped = [source startAccessingSecurityScopedResource];
    set_status(@"Importing media…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *files = NSFileManager.defaultManager;
        NSURL *directory = [[files URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Media" isDirectory:YES];
        [files createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil];
        NSURL *target = [directory URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString, source.lastPathComponent]];
        NSError *error = nil; BOOL copied = [files copyItemAtURL:source toURL:target error:&error];
        if (scoped) [source stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{ if (copied) play(target); else set_status(@"Could not import this file. Try another file."); });
    });
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller { set_status(@"Ready to play"); }
@end
void opal_ios_import(void) {
    if (!documents) documents = [OpalDocuments new];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie, UTTypeAudio, UTTypePDF, UTTypeEPUB, UTTypeZIP, UTTypePlaylist,
        [UTType typeWithFilenameExtension:@"torrent"] ?: UTTypeData, [UTType typeWithFilenameExtension:@"cbz"] ?: UTTypeZIP,
        [UTType typeWithFilenameExtension:@"cbr"] ?: UTTypeData] asCopy:YES];
    picker.delegate = documents; picker.allowsMultipleSelection = NO;
    [presenter() presentViewController:picker animated:YES completion:nil];
}
bool opal_ios_music_check(void) {
    static int cached = -1;
    if (cached < 0) cached = [NSProcessInfo.processInfo.arguments containsObject:@"--music-check"];
    return cached;
}
bool opal_ios_content_check(void) {
    static int cached = -1;
    if (cached < 0) cached = [NSProcessInfo.processInfo.arguments containsObject:@"--content-check"];
    return cached;
}
bool opal_ios_phone_check(void) {
    static int cached = -1;
    if (cached < 0) cached = opal_ios_music_check() || opal_ios_content_check() || [NSProcessInfo.processInfo.arguments containsObject:@"--phone-check"];
    return cached;
}
bool opal_ios_ui_test(void) {
    static int cached = -1;
    if (cached < 0) cached = opal_ios_phone_check() || [NSProcessInfo.processInfo.arguments containsObject:@"--ui-test"];
    return cached;
}
// ── Power: display-link pacing, Low Power Mode, thermal state ──
// SDL's main-callback CADisplayLink runs the app every vsync (asking for up to
// 120 Hz on ProMotion); dvui skips idle ticks, but the link's rate is the real
// ceiling on how often the whole UI repaints. core/power.zig picks the range
// each frame (power_policy_pure.zig); the hook applies it on the link's own
// main-thread callback, so no extra synchronisation is needed.
static int frame_min, frame_max, frame_preferred; // 0 = SDL's default range
static int applied_min = -1, applied_max = -1, applied_preferred = -1;
static void (*sdl_app_iteration)(id, SEL, CADisplayLink *);
static void opal_app_iteration(id target, SEL cmd, CADisplayLink *link) {
    if (frame_max > 0 && (frame_min != applied_min || frame_max != applied_max || frame_preferred != applied_preferred)) {
        link.preferredFrameRateRange = CAFrameRateRangeMake(frame_min, frame_max, frame_preferred);
        applied_min = frame_min; applied_max = frame_max; applied_preferred = frame_preferred;
    }
    sdl_app_iteration(target, cmd, link);
}
void opal_ios_set_frame_rate(int min, int max, int preferred) {
    frame_min = min; frame_max = max; frame_preferred = preferred;
}
static void hook_display_link(void) {
    if (sdl_app_iteration) return;
    // SDL3 src/main/ios/SDL_sysmain_callbacks.m; the link is private to SDL.
    Class cls = NSClassFromString(@"SDLIosMainCallbacksDisplayLink");
    Method method = cls ? class_getInstanceMethod(cls, NSSelectorFromString(@"appIteration:")) : NULL;
    if (!method) { fprintf(stderr, "opal: display-link pacing unavailable (SDL changed)\n"); return; }
    sdl_app_iteration = (void (*)(id, SEL, CADisplayLink *))method_setImplementation(method, (IMP)opal_app_iteration);
}
static void publish_power_state(void) {
    extern void opal_ios_power_changed(bool low_power, int thermal);
    NSProcessInfo *info = NSProcessInfo.processInfo;
    opal_ios_power_changed(info.isLowPowerModeEnabled, (int)info.thermalState);
}
bool opal_ios_battery_low(void) {
    UIDevice *device = UIDevice.currentDevice;
    float level = device.batteryLevel;
    return device.batteryState == UIDeviceBatteryStateUnplugged && level >= 0 && level <= 0.20f;
}
static void observe_power(void) {
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    publish_power_state();
    for (NSNotificationName name in @[NSProcessInfoPowerStateDidChangeNotification, NSProcessInfoThermalStateDidChangeNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { publish_power_state(); wake_ui(); }];
}

static NSUInteger music_generation;
void opal_music_schedule(void) {
    NSUInteger ticket = ++music_generation;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) return;
    extern double opal_ios_music_background_tick(void);
    double delay = opal_ios_music_background_tick();
    if (delay > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay*NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (ticket == music_generation) opal_music_schedule();
    });
}

void opal_ios_haptic(int kind) {
    static UISelectionFeedbackGenerator *selection;
    static UIImpactFeedbackGenerator *tap;
    if (kind == 0) {
        if (!selection) selection = [UISelectionFeedbackGenerator new];
        [selection selectionChanged];
        [selection prepare];
    } else {
        if (!tap) tap = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [tap impactOccurred];
        [tap prepare];
    }
}

// Swipe from the left edge = the on-screen Back button. Recognising it cancels
// the touch SDL saw, so a card under the finger is not also tapped.
static atomic_bool back_pending;
bool opal_ios_take_back(void) { return atomic_exchange(&back_pending, false); }
@interface OpalEdgeBack : NSObject
@end
@implementation OpalEdgeBack
- (void)swipe:(UIScreenEdgePanGestureRecognizer *)pan {
    if (pan.state != UIGestureRecognizerStateEnded) return;
    CGFloat moved = [pan translationInView:pan.view].x, speed = [pan velocityInView:pan.view].x;
    if (moved < 60 && speed < 500) return;
    if (speed < -100) return; // dragged back to the edge: changed their mind
    atomic_store(&back_pending, true);
    wake_ui();
}
@end
static void install_edge_back(void) {
    static OpalEdgeBack *target;
    UIView *view = app_window().rootViewController.view;
    if (target || !view) return;
    target = [OpalEdgeBack new];
    UIScreenEdgePanGestureRecognizer *pan = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:target action:@selector(swipe:)];
    pan.edges = UIRectEdgeLeft;
    [view addGestureRecognizer:pan];
}

void opal_ios_ready(void) {
    install_edge_back();
    opal_ios_activity(NULL, false, 0, 0);
    SDL_AddEventWatch(opal_shortcut_event, NULL);
    SDL_Event pending[8];
    int count = SDL_PeepEvents(pending, 8, SDL_PEEKEVENT, SDL_EVENT_DROP_FILE, SDL_EVENT_DROP_FILE);
    for (int i = 0; i < count; i++) opal_shortcut_event(NULL, &pending[i]);
    extern void opal_ios_background(void);
    extern void opal_ios_foreground(void);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (getenv("OPAL_PLAYBACK_STATS")) fprintf(stderr, "OPAL_VISIBILITY background\n");
        opal_ios_background();
        opal_music_schedule();
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (getenv("OPAL_PLAYBACK_STATS")) fprintf(stderr, "OPAL_VISIBILITY foreground\n");
        ++music_generation;
        opal_ios_foreground();
    }];
    hook_display_link();
    observe_power();
    fprintf(stderr, "OPAL_IOS_UI_READY Zig/DVUI device build stack=%zuK\n", pthread_get_stacksize_np(pthread_self()) / 1024); fflush(stderr);
    smoke_test = [NSProcessInfo.processInfo.arguments containsObject:@"--smoke-test"];
    if (smoke_test) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ opal_ios_open_demo(); });
}


void opal_ios_open_link(void) {
    UIAlertController *dialog = [UIAlertController alertControllerWithTitle:@"Play a link" message:@"Open a compatible video or audio URL." preferredStyle:UIAlertControllerStyleAlert];
    [dialog addTextFieldWithConfigurationHandler:^(UITextField *field) { field.placeholder = @"https://…"; field.keyboardType = UIKeyboardTypeURL; field.autocapitalizationType = UITextAutocapitalizationTypeNone; field.autocorrectionType = UITextAutocorrectionTypeNo; }];
    [dialog addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [dialog addAction:[UIAlertAction actionWithTitle:@"Play" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *value = dialog.textFields.firstObject.text;
        dispatch_async(dispatch_get_main_queue(), ^{ play([NSURL URLWithString:[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]]); });
    }]];
    [presenter() presentViewController:dialog animated:YES completion:nil];
}


// User-initiated subtitle speech. Detect language from the whole line even
// when the user taps one short word. New taps replace queued speech.
void opal_ios_speak(const unsigned char *text, size_t length, const unsigned char *line, size_t lineLength, float speed) {
    static AVSpeechSynthesizer *synth;
    NSString *phrase = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    if (!phrase.length) return;
    NSString *context = [[NSString alloc] initWithBytes:line length:lineLength encoding:NSUTF8StringEncoding];
    NSString *language = [NLLanguageRecognizer dominantLanguageForString:context ?: phrase];
    AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:phrase];
    if (language) utterance.voice = [AVSpeechSynthesisVoice voiceWithLanguage:language];
    utterance.rate = MIN(AVSpeechUtteranceMaximumSpeechRate, MAX(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * speed));
    if (!synth) synth = [[AVSpeechSynthesizer alloc] init];
    [synth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    [synth speakUtterance:utterance];
}

#import <AVKit/AVKit.h>
void opal_ios_route_picker(void) {
    UIViewController *sheet = [UIViewController new];
    sheet.view.backgroundColor = UIColor.systemBackgroundColor;
    AVRoutePickerView *picker = [AVRoutePickerView new];
    picker.tintColor = UIColor.systemBlueColor;
    UILabel *label = [UILabel new];
    label.text = @"Choose an AirPlay audio output";
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label, picker]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [picker.widthAnchor constraintEqualToConstant:72],
        [picker.heightAnchor constraintEqualToConstant:72],
        [stack.centerYAnchor constraintEqualToAnchor:sheet.view.safeAreaLayoutGuide.centerYAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:sheet.view.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:sheet.view.trailingAnchor constant:-16]
    ]];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    sheet.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent mediumDetent]];
    sheet.sheetPresentationController.prefersGrabberVisible = YES;
    [presenter() presentViewController:sheet animated:YES completion:nil];
}

// Use the system keyboard's Dictation key. The user can review the
// transcript before submitting it and Opal never owns a microphone session.
void opal_ios_dictate(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *dialog = [UIAlertController alertControllerWithTitle:@"Ask Opal"
            message:@"Type or use the keyboard microphone. Try “Jump to the scene where…”"
            preferredStyle:UIAlertControllerStyleAlert];
        [dialog addTextFieldWithConfigurationHandler:nil];
        [dialog addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [dialog addAction:[UIAlertAction actionWithTitle:@"Send" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            extern void opal_ios_assistant_input(const char *);
            NSString *line = [dialog.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (line.length) opal_ios_assistant_input(line.UTF8String);
            wake_ui();
        }]];
        [presenter() presentViewController:dialog animated:YES completion:nil];
    });
}

// VideoToolbox decodes into mpv. Apply the picture preset to the smaller
// display buffer, avoiding a full-resolution NV12 → planar YUV filter pass.
#import <Metal/Metal.h>
#import <unistd.h>

static id<MTLComputePipelineState> gradePipeline;
static id<MTLCommandQueue> gradeQueue;

bool opal_ios_grade_available(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return;
        NSString *source = @"#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "kernel void grade(device uchar4 *pixels [[buffer(0)]], constant float4 &adjust [[buffer(1)]],"
        " constant uint &bgra [[buffer(2)]], uint i [[thread_position_in_grid]]) {"
        "    uchar4 pixel = pixels[i];"
        "    float3 rgb = float3(pixel.xyz) / 255.0f;"
        "    float3 weights = bgra ? float3(0.0722f,0.7152f,0.2126f) : float3(0.2126f,0.7152f,0.0722f);"
        "    float y = dot(rgb, weights);"
        "    float luma = pow(saturate((y-0.5f)*adjust.y + 0.5f + adjust.x), adjust.w);"
        "    float3 outColor = saturate((rgb-y)*adjust.z + luma);"
        "    pixels[i] = uchar4(uchar3(outColor*255.0f + 0.5f),pixel.a);"
        "}";
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        id<MTLFunction> kernel = [library newFunctionWithName:@"grade"];
        if (kernel) gradePipeline = [device newComputePipelineStateWithFunction:kernel error:&error];
        if (gradePipeline) gradeQueue = [device newCommandQueue];
        if (!gradeQueue) NSLog(@"Opal Metal picture filter unavailable: %@", error);
        else if (getenv("OPAL_PLAYBACK_STATS")) fprintf(stderr,"OPAL_METAL grade ready\n");
    });
    return gradeQueue != nil;
}

void opal_ios_grade(void *pixels, uint32_t count, uint32_t packed, bool bgra) {
    if (!count || !gradeQueue) return;
    @autoreleasepool {
        const size_t page = (size_t)getpagesize();
        const size_t length = ((size_t)count * 4 + page - 1) & ~(page - 1);
        // The Zig page allocator owns this range. The worker retains sole
        // access until GPU completion, before swapping front and back.
        id<MTLBuffer> buffer = [gradeQueue.device newBufferWithBytesNoCopy:pixels length:length
            options:MTLResourceStorageModeShared deallocator:nil];
        const BOOL copied = !buffer;
        if (copied) buffer = [gradeQueue.device newBufferWithBytes:pixels length:(size_t)count * 4 options:MTLResourceStorageModeShared];
        if (!buffer) return;
        const float params[4] = { (int8_t)packed * .01f, 1.f + (int8_t)(packed >> 8) * .01f,
            1.f + (int8_t)(packed >> 16) * .01f, exp2f(-.03f * (int8_t)(packed >> 24)) };
        const uint32_t blueFirst = bgra;
        id<MTLCommandBuffer> command = [gradeQueue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        [encoder setComputePipelineState:gradePipeline];
        [encoder setBuffer:buffer offset:0 atIndex:0];
        [encoder setBytes:params length:sizeof(params) atIndex:1];
        [encoder setBytes:&blueFirst length:sizeof(blueFirst) atIndex:2];
        [encoder dispatchThreads:MTLSizeMake(count,1,1)
            threadsPerThreadgroup:MTLSizeMake(gradePipeline.threadExecutionWidth * 4,1,1)];
        [encoder endEncoding];
        [command commit];
        [command waitUntilCompleted];
        if (command.status != MTLCommandBufferStatusCompleted) return;
        if (copied) memcpy(pixels, buffer.contents, (size_t)count * 4);
        static dispatch_once_t first;
        dispatch_once(&first, ^{
            if (getenv("OPAL_PLAYBACK_STATS")) fprintf(stderr, "OPAL_METAL grade complete pixels=%u copy=%d\n", count, copied);
        });
    }
}

UIWindow *opal_audio_window(void) { return app_window(); }
void opal_audio_wake(void) { wake_ui(); }
