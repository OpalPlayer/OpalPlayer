#import <Foundation/Foundation.h>
#import <arpa/inet.h>

// Run a bounded Bonjour search on the existing cast worker's run loop.
// iOS mediates LAN discovery. Never browse in the background between scans.
typedef struct {
    char name[128], ip[46];
    uint16_t port;
} OpalReceiver;

@interface OpalCastScan : NSObject <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@property(nonatomic, strong) NSMutableArray<NSNetService *> *resolving;
@property(nonatomic) OpalReceiver *receivers;
@property(nonatomic) size_t count, capacity;
@end

@implementation OpalCastScan
- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)more {
    if (self.resolving.count >= self.capacity) return;
    [self.resolving addObject:service];
    service.delegate = self;
    [service resolveWithTimeout:2.0];
}
- (void)netServiceDidResolveAddress:(NSNetService *)service {
    if (self.count >= self.capacity || service.port <= 0 || service.port > UINT16_MAX) return;
    for (NSData *data in service.addresses) {
        if (data.length < sizeof(struct sockaddr_in)) continue;
        const struct sockaddr_in *addr = data.bytes;
        if (addr->sin_family != AF_INET) continue;
        OpalReceiver *r = &self.receivers[self.count];
        if (!inet_ntop(AF_INET, &addr->sin_addr, r->ip, sizeof r->ip)) continue;
        for (size_t i = 0; i < self.count; i++)
            if (!strcmp(r->ip, self.receivers[i].ip) && self.receivers[i].port == service.port) return;
        r->port = (uint16_t)service.port;
        NSData *txt = service.TXTRecordData;
        NSData *friendly = txt ? [NSNetService dictionaryFromTXTRecordData:txt][@"fn"] : nil;
        NSString *name = friendly ? [[NSString alloc] initWithData:friendly encoding:NSUTF8StringEncoding] : nil;
        if (![(name.length ? name : service.name) getCString:r->name maxLength:sizeof r->name encoding:NSUTF8StringEncoding])
            strcpy(r->name, "Chromecast");
        self.count++;
        return;
    }
}
@end

size_t opal_ios_discover_cast(OpalReceiver *out, size_t capacity) {
    @autoreleasepool {
        OpalCastScan *scan = [OpalCastScan new];
        scan.receivers = out;
        scan.capacity = capacity;
        scan.resolving = [NSMutableArray array];
        NSNetServiceBrowser *browser = [NSNetServiceBrowser new];
        browser.delegate = scan;
        [browser searchForServicesOfType:@"_googlecast._tcp." inDomain:@"local."];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3.5]];
        [browser stop];
        browser.delegate = nil;
        for (NSNetService *s in scan.resolving) { s.delegate = nil; [s stop]; }
        return scan.count;
    }
}

#import <AVFoundation/AVFoundation.h>
// Accessed only from the cast worker. AVFoundation selects the hardware
// encoder where supported. Never start an export merely to discover devices.
extern bool opal_ios_conversion_cancelled(uint64_t generation);
size_t opal_ios_export_mp4(const char *input, size_t length, char *dest, size_t capacity, uint64_t generation) {
    @autoreleasepool {
        NSString *source = [[NSString alloc] initWithBytes:input length:length encoding:NSUTF8StringEncoding];
        if (!source.isAbsolutePath || NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) return 0;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:source] options:nil];
        AVAssetExportSession *job = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPreset1280x720];
        if (![job.supportedFileTypes containsObject:AVFileTypeMPEG4]) return 0;
        NSString *name = [NSString stringWithFormat:@"opal-cast-%@.mp4",NSUUID.UUID.UUIDString];
        NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
        if (![file.path getCString:dest maxLength:capacity encoding:NSUTF8StringEncoding]) return 0;
        job.outputURL = file;
        job.outputFileType = AVFileTypeMPEG4;
        job.shouldOptimizeForNetworkUse = YES;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [job exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
        while (dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC))) {
            if (opal_ios_conversion_cancelled(generation) || NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) {
                [job cancelExport];
                dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
                break;
            }
        }
        if (job.status == AVAssetExportSessionStatusCompleted && !opal_ios_conversion_cancelled(generation))
            return strlen(dest);
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        return 0;
    }
}
