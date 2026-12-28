#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <stdint.h>

typedef struct {
    const char *url, *method, *headers_json;
    const uint8_t *payload; size_t payload_len;
    uint8_t *body; size_t body_capacity, body_len;
    uint8_t *headers; size_t header_capacity, header_len;
    uint32_t timeout_seconds;
    uint16_t status;
    bool follow_redirects, https_only;
    bool (*cancelled)(void *); void *cancel_context;
} OpalHttpRequest;

@interface OpalHttpTransfer : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) OpalHttpRequest *request;
@property(nonatomic) dispatch_semaphore_t finished;
@property(atomic) int failure;
@property(atomic) BOOL reused, dropped;
@end

static BOOL same_origin(NSURL *a, NSURL *b) {
    return [a.scheme.lowercaseString isEqual:b.scheme.lowercaseString] && [a.host.lowercaseString isEqual:b.host.lowercaseString] &&
        [(a.port ?: ([a.scheme.lowercaseString isEqual:@"https"] ? @443 : @80)) isEqual:(b.port ?: ([b.scheme.lowercaseString isEqual:@"https"] ? @443 : @80))];
}

@implementation OpalHttpTransfer
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    self.request->status = (uint16_t)http.statusCode;
    NSMutableString *headers = [NSMutableString stringWithFormat:@"HTTP/1.1 %ld\r\n", (long)http.statusCode];
    [http.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) { [headers appendFormat:@"%@: %@\r\n", key, value]; }];
    [headers appendString:@"\r\n"];
    NSData *encoded = [headers dataUsingEncoding:NSUTF8StringEncoding];
    self.request->header_len = MIN(encoded.length, self.request->header_capacity);
    if (self.request->header_len) memcpy(self.request->headers, encoded.bytes, self.request->header_len);
    if (response.expectedContentLength > 0 && (uint64_t)response.expectedContentLength > self.request->body_capacity) {
        self.failure = 2; completion(NSURLSessionResponseCancel); return;
    }
    completion(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    size_t available = self.request->body_capacity - self.request->body_len;
    if (data.length > available) { self.failure = 2; [task cancel]; return; }
    memcpy(self.request->body + self.request->body_len, data.bytes, data.length);
    self.request->body_len += data.length;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completion {
    if (!self.request->follow_redirects) { completion(nil); return; }
    if (self.request->https_only && ![request.URL.scheme.lowercaseString isEqual:@"https"]) { self.failure = 1; completion(nil); [task cancel]; return; }
    NSMutableURLRequest *next = [request mutableCopy];
    if (same_origin(task.originalRequest.URL, request.URL)) {
        for (NSString *key in @[@"Authorization", @"Cookie"]) {
            NSString *value = [task.originalRequest valueForHTTPHeaderField:key];
            if (value) [next setValue:value forHTTPHeaderField:key];
        }
    } else {
        for (NSString *key in @[@"Authorization", @"Cookie", @"Proxy-Authorization", @"Origin"]) [next setValue:nil forHTTPHeaderField:key];
    }
    completion(next);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    self.reused = metrics.transactionMetrics.lastObject.reusedConnection;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    self.dropped = error.code == NSURLErrorNetworkConnectionLost;
    if (error && !self.failure) self.failure = error.code == NSURLErrorTimedOut ? 3 : 1;
    dispatch_semaphore_signal(self.finished);
}
@end

// One session for every request, so connections (and their TLS handshakes) are
// reused. Callbacks go to each task's own delegate.
static NSURLSession *shared_session(void) {
    static NSURLSession *session; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.defaultSessionConfiguration;
        configuration.HTTPMaximumConnectionsPerHost = 8;
        session = [NSURLSession sessionWithConfiguration:configuration];
    });
    return session;
}

// Google's video servers start refusing ranges after a few of them arrive on
// one pooled connection, which cut YouTube videos short.
bool opal_apple_http_pools(const char *host) {
    NSString *name = [NSString stringWithUTF8String:host].lowercaseString;
    return ![name isEqual:@"googlevideo.com"] && ![name hasSuffix:@".googlevideo.com"];
}

int opal_apple_http_request(OpalHttpRequest *request) {
    @autoreleasepool {
        // Shared source functions are blocking worker operations. Refuse a
        // main-thread network wait instead of freezing touch/navigation.
        if (NSThread.isMainThread) return 4;
        request->body_len = request->header_len = request->status = 0;
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:request->url]];
        if (!url.host.length || ![@[@"http", @"https"] containsObject:url.scheme.lowercaseString] || (request->https_only && ![url.scheme.lowercaseString isEqual:@"https"])) return 1;
        NSMutableURLRequest *native = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:request->timeout_seconds];
        native.HTTPMethod = [NSString stringWithUTF8String:request->method];
        NSData *json = [[NSString stringWithUTF8String:request->headers_json] dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *headers = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        for (NSDictionary *header in headers) [native setValue:header[@"value"] forHTTPHeaderField:header[@"name"]];
        if (request->payload_len) native.HTTPBody = [NSData dataWithBytes:request->payload length:request->payload_len];
        // The whole transfer is bounded here; the request's own timeout only
        // covers idle time. Poll only when the caller can cancel. The request
        // belongs to the caller, so always wait for the final callback.
        const dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)request->timeout_seconds * NSEC_PER_SEC);
        const bool pooled = opal_apple_http_pools(url.host.UTF8String);
        NSURLSession *session = pooled ? shared_session() : [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration];
        for (int attempt = 0;; attempt++) {
            OpalHttpTransfer *transfer = [OpalHttpTransfer new];
            transfer.request = request; transfer.finished = dispatch_semaphore_create(0);
            NSURLSessionDataTask *task = [session dataTaskWithRequest:native];
            task.delegate = transfer;
            [task resume];
            bool stopped = false;
            while (true) {
                dispatch_time_t until = stopped ? DISPATCH_TIME_FOREVER : deadline;
                if (!stopped && request->cancelled) until = MIN(deadline, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC));
                if (!dispatch_semaphore_wait(transfer.finished, until)) break;
                if (request->cancelled && request->cancelled(request->cancel_context)) transfer.failure = 5;
                else if (dispatch_time(DISPATCH_TIME_NOW, 0) >= deadline) transfer.failure = 3;
                else continue;
                stopped = true;
                [task cancel];
            }
            // The server closed an idle connection just as it was reused, and
            // never answered. That says nothing about the request: send it
            // once more, as browsers do.
            if (attempt == 0 && !stopped && transfer.reused && transfer.dropped && request->status == 0) continue;
            if (!pooled) [session finishTasksAndInvalidate];
            return transfer.failure;
        }
    }
}
