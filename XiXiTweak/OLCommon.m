//
//  OLCommon.m
//  xixi
//

#import "OLCommon.h"

static BOOL gOLLogEnabled = NO;
static NSLock *gOLLogLock = nil;

void OLSetLogEnabled(BOOL enabled) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gOLLogLock = [NSLock new]; });
    gOLLogEnabled = enabled;
}

void OLLog(NSString *format, ...) {
    if (!gOLLogEnabled) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [gOLLogLock lock];
    NSLog(@"[xixi] %@", msg);
    [gOLLogLock unlock];
}

BOOL OLIsRenderablePixelFormat(OSType format) {
    switch (format) {
        case kCVPixelFormatType_32BGRA:
        case kCVPixelFormatType_32ARGB:
        case kCVPixelFormatType_32RGBA:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8Planar:
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
            return YES;
        default:
            return NO;
    }
}

OSType OLFallbackPixelFormat(OSType format) {
    return OLIsRenderablePixelFormat(format) ? format : (OSType)kCVPixelFormatType_32BGRA;
}

NSURL *OLImportVideoURL(NSURL *sourceURL, NSString *preferredName) {
    if (!sourceURL) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];

    // 目录名刻意普通，避免沙盒里出现 OwnLive/Tweak 之类可疑字符串。
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"media_cache"];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    }

    NSString *ext = sourceURL.pathExtension.length ? sourceURL.pathExtension : @"mp4";
    NSString *base = preferredName.length ? preferredName : sourceURL.lastPathComponent;
    if (!base.length) base = @"clip";
    if (![base.pathExtension.lowercaseString isEqualToString:ext.lowercaseString]) {
        base = [base stringByAppendingPathExtension:ext];
    }
    NSString *name = [NSString stringWithFormat:@"%@_%u.%@",
                      [base stringByDeletingPathExtension],
                      (unsigned)arc4random_uniform(999999),
                      ext];
    NSURL *dst = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];

    NSError *err = nil;
    if ([fm fileExistsAtPath:dst.path]) [fm removeItemAtURL:dst error:NULL];
    if (![fm copyItemAtURL:sourceURL toURL:dst error:&err]) {
        OLLog(@"import video failed: %@", err);
        return nil;
    }
    return dst;
}

NSString *OLFormatTime(CMTime time) {
    double sec = CMTimeGetSeconds(time);
    if (!isfinite(sec) || sec < 0) sec = 0;
    int total = (int)llround(sec);
    return [NSString stringWithFormat:@"%02d:%02d", total / 60, total % 60];
}
