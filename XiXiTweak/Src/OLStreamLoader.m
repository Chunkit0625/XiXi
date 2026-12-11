//
//  OLStreamLoader.m
//  xixi
//

#import "OLStreamLoader.h"
#import "OLCommon.h"

@interface OLStreamLoader () {
    NSMutableDictionary<NSString *, NSURL *> *_map;      // uuid -> 真实 URL
    NSMutableDictionary<NSString *, NSURLSessionDataTask *> *_tasks;
    NSLock *_lock;
    NSURLSession *_session;
}
@end

@implementation OLStreamLoader

+ (instancetype)shared {
    static OLStreamLoader *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLStreamLoader new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _map = [NSMutableDictionary dictionary];
        _tasks = [NSMutableDictionary dictionary];
        _lock = [NSLock new];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 30.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (AVURLAsset *)assetWithURL:(NSURL *)url {
    if (!url) return nil;
    NSString *uuid = [[NSUUID UUID] UUIDString];
    [_lock lock];
    _map[uuid] = url;
    [_lock unlock];

    NSURLComponents *c = [NSURLComponents new];
    c.scheme = @"xixi";
    c.host = uuid;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:c.URL options:nil];
    [asset.resourceLoader setDelegate:self queue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)];
    OLLog(@"stream proxy: %@ -> xixi://%@", url.absoluteString, uuid);
    return asset;
}

- (NSURL * _Nullable)realURLForCustomURL:(NSURL *)custom {
    if (!custom.host) return nil;
    [_lock lock];
    NSURL *real = _map[custom.host];
    [_lock unlock];
    return real;
}

// 把 m3u8 里的分片/子播放列表地址改写成 xixi:// 形式
- (NSData *)rewritePlaylist:(NSData *)data baseURL:(NSURL *)base {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return data;

    NSMutableString *out = [NSMutableString stringWithCapacity:text.length + 256];
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) {
            [out appendFormat:@"%@\n", rawLine];
            continue;
        }
        NSURL *segment = [NSURL URLWithString:line relativeToURL:base];
        if (!segment) {
            [out appendFormat:@"%@\n", rawLine];
            continue;
        }
        NSString *uuid = [[NSUUID UUID] UUIDString];
        [_lock lock];
        _map[uuid] = segment.absoluteURL;
        [_lock unlock];
        [out appendFormat:@"xixi://%@\n", uuid];
    }
    return [out dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

- (BOOL)isPlaylistURL:(NSURL *)url data:(NSData *)data {
    if ([url.pathExtension.lowercaseString isEqualToString:@"m3u8"]) return YES;
    const char *bytes = (const char *)data.bytes;
    NSUInteger n = MIN((NSUInteger)16, data.length);
    return n >= 7 && (strncmp(bytes, "#EXTM3U", 7) == 0);
}

- (NSString *)contentTypeForURL:(NSURL *)url {
    NSString *ext = url.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"m3u8"]) return @"application/vnd.apple.mpegurl";
    if ([ext isEqualToString:@"ts"]) return @"video/mp2t";
    if ([ext isEqualToString:@"mp4"] || [ext isEqualToString:@"m4s"]) return @"video/mp4";
    if ([ext isEqualToString:@"aac"]) return @"audio/aac";
    if ([ext isEqualToString:@"key"]) return @"application/octet-stream";
    return @"application/octet-stream";
}

#pragma mark - AVAssetResourceLoaderDelegate

- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {

    NSURL *custom = loadingRequest.request.URL;
    NSURL *real = [self realURLForCustomURL:custom];
    if (!real) { [loadingRequest finishLoadingWithError:nil]; return NO; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:real];
    req.timeoutInterval = 15.0;

    NSString *key = custom.host;
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(self) self_ = weakSelf;
        if (!self_) return;
        [self_->_lock lock];
        [self_->_tasks removeObjectForKey:key];
        [self_->_lock unlock];

        if (error || data.length == 0) {
            if (error) OLLog(@"stream fetch failed: %@ (%@)", real.absoluteString, error.localizedDescription);
            [loadingRequest finishLoadingWithError:error];
            return;
        }

        NSData *payload = data;
        if ([self_ isPlaylistURL:real data:data]) {
            payload = [self_ rewritePlaylist:data baseURL:real];
        }

        AVAssetResourceLoadingContentInformationRequest *info = loadingRequest.contentInformationRequest;
        if (info) {
            info.contentType = [self_ contentTypeForURL:real];
            info.contentLength = (long long)payload.length;
            info.byteRangeAccessSupported = NO;
        }
        [loadingRequest.dataRequest respondWithData:payload];
        [loadingRequest finishLoading];
    }];

    [_lock lock];
    _tasks[key] = task;
    [_lock unlock];
    [task resume];
    return YES;
}

- (void)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSString *key = loadingRequest.request.URL.host;
    [_lock lock];
    NSURLSessionDataTask *task = _tasks[key];
    [_tasks removeObjectForKey:key];
    [_lock unlock];
    [task cancel];
}

@end
