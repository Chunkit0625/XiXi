//
//  OLCaptureBridge.m
//  xixi
//

#import "OLCaptureBridge.h"
#import "OLMaterialProcessor.h"
#import "OLMaterialAudioSource.h"
#import "OLPreviewOverlay.h"
#import "OLSettings.h"
#import "OLCommon.h"
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - CMSampleBuffer 构造

static void OLCopySampleAttachments(CMSampleBufferRef from, CMSampleBufferRef to) {
    if (!from || !to) return;
    CFArrayRef src = CMSampleBufferGetSampleAttachmentsArray(from, false);
    if (!src || CFArrayGetCount(src) == 0) return;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(src, 0);
    if (!dict) return;
    CFIndex count = CFDictionaryGetCount(dict);
    if (count <= 0) return;

    const void **keys = (const void **)malloc(sizeof(void *) * (size_t)count);
    const void **values = (const void **)malloc(sizeof(void *) * (size_t)count);
    if (!keys || !values) { free(keys); free(values); return; }
    CFDictionaryGetKeysAndValues(dict, keys, values);
    for (CFIndex i = 0; i < count; i++) {
        CMSetAttachment(to, (CFStringRef)keys[i], (CFTypeRef)values[i], kCMAttachmentMode_ShouldPropagate);
    }
    free(keys);
    free(values);
}

CMSampleBufferRef OLCreateVideoSampleBuffer(CVPixelBufferRef pb,
                                            CMSampleBufferRef template,
                                            CMTime pts) {
    if (!pb) return NULL;

    CMVideoFormatDescriptionRef format = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &format) != noErr || !format) {
        return NULL;
    }

    CMSampleTimingInfo timing;
    timing.presentationTimeStamp = CMTIME_IS_VALID(pts) ? pts : kCMTimeZero;
    timing.decodeTimeStamp = kCMTimeInvalid;
    timing.duration = template ? CMSampleBufferGetDuration(template) : CMTimeMake(1, 30);
       if (!CMTIME_IS_VALID(timing.duration) ||
        CMTimeCompare(timing.duration, kCMTimeZero) < 0 ||
        CMTimeCompare(timing.duration, kCMTimeZero) == 0) {
        timing.duration = CMTimeMake(1, 30);
    }
    if (template) {
        CMTime dts = CMSampleBufferGetDecodeTimeStamp(template);
        if (CMTIME_IS_VALID(dts)) timing.decodeTimeStamp = dts;
    }

    CMSampleBufferRef sb = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pb, format,
                                                               &timing, &sb);
    CFRelease(format);
    if (status != noErr || !sb) return NULL;

    OLCopySampleAttachments(template, sb);
    return sb;
}

#pragma mark - 代理

// 交换两个实例方法实现（不使用 substrate，保证 dylib 无外部依赖）
static void OLExchangeInstanceMethods(Class cls, SEL original, SEL replacement) {
    Method m1 = class_getInstanceMethod(cls, original);
    Method m2 = class_getInstanceMethod(cls, replacement);
    if (m1 && m2) {
        method_exchangeImplementations(m1, m2);
    } else {
        OLLog(@"swizzle skipped: %@ %@", NSStringFromClass(cls), NSStringFromSelector(original));
    }
}

@interface OLCaptureProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate,
                                      AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, strong, nullable) id target;
@property (nonatomic, assign) NSInteger kind;   // 0 = 视频, 1 = 音频
@end

@implementation OLCaptureProxy

- (CMSampleBufferRef)replacementForBuffer:(CMSampleBufferRef)sampleBuffer {
    OLSettings *st = [OLSettings shared];
    if (self.kind == 0) {
        if (!st.videoEnabled) return NULL;

        CVPixelBufferRef camera = CMSampleBufferGetImageBuffer(sampleBuffer);
        CMTime pts = kCMTimeInvalid;
        CVPixelBufferRef processed = [[OLMaterialProcessor shared]
                                      copyProcessedFrameAtHostTime:CACurrentMediaTime()
                                                      cameraBuffer:camera
                                                            outPTS:&pts];
        if (!processed) return NULL;

        if (!CMTIME_IS_VALID(pts)) pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        CMSampleBufferRef out = OLCreateVideoSampleBuffer(processed, sampleBuffer, pts);
        CFRelease(processed);
        return out;
    }

    // 音频：只有「声音替换」或「音频噪声」开启时才接管
    if (!st.audioEnabled) return NULL;
    if (!st.replaceAudio && !st.audioNoise) return NULL;

    CMTime materialTime = [[OLMaterialProcessor shared] currentTime];
    if (![[OLMaterialProcessor shared] isLive]) materialTime = kCMTimeZero;

    float noise = st.audioNoise ? MAX(0.15f, st.disturbanceStrength) : 0.0f;
    CMSampleBufferRef out = NULL;
    if ([[OLMaterialAudioSource shared] fillSampleBuffer:sampleBuffer
                                            materialTime:materialTime
                                                 delayMs:st.audioDelayMs
                                             noiseAmount:noise
                                               outBuffer:&out]) {
        return out;
    }
    return NULL;
}

- (void)captureOutput:(AVCaptureOutput *)output
  didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection *)connection {
    id target = self.target;
    if (!target) return;

    CMSampleBufferRef replacement = [self replacementForBuffer:sampleBuffer];
    if (replacement) {
        if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)target captureOutput:output
                                                             didOutputSampleBuffer:replacement
                                                                    fromConnection:connection];
        }
        CFRelease(replacement);
        return;
    }
    if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
        [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)target captureOutput:output
                                                         didOutputSampleBuffer:sampleBuffer
                                                                fromConnection:connection];
    }
}

- (void)captureOutput:(AVCaptureOutput *)output
    didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection *)connection {
    id target = self.target;
    if ([target respondsToSelector:@selector(captureOutput:didDropSampleBuffer:fromConnection:)]) {
        [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)target captureOutput:output
                                                            didDropSampleBuffer:sampleBuffer
                                                                 fromConnection:connection];
    }
}

@end

#pragma mark - Bridge

@interface OLCaptureBridge () {
    BOOL _installed;
    OSType _pixelFormat;
    NSMutableDictionary<NSString *, OLCaptureProxy *> *_proxies;
}
@end

@implementation OLCaptureBridge

+ (instancetype)shared {
    static OLCaptureBridge *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLCaptureBridge new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _proxies = [NSMutableDictionary dictionary];
        _pixelFormat = (OSType)kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }
    return self;
}

- (OSType)capturePixelFormat { return _pixelFormat; }
- (void)noteCapturePixelFormat:(OSType)format {
    if (format != 0 && format != _pixelFormat) {
        _pixelFormat = format;
        OLLog(@"capture pixel format -> %u", (unsigned)format);
    }
}

- (id)proxyForDelegate:(id)delegate kind:(NSInteger)kind {
    if (!delegate) return nil;
    NSString *key = [NSString stringWithFormat:@"%ld:%p", (long)kind, delegate];
    @synchronized (self) {
        OLCaptureProxy *proxy = _proxies[key];
        if (proxy && proxy.target == delegate) return proxy;
        proxy = [OLCaptureProxy new];
        proxy.target = delegate;
        proxy.kind = kind;
        _proxies[key] = proxy;
        return proxy;
    }
}

- (void)install {
    @synchronized (self) {
        if (_installed) return;
        _installed = YES;
    }

    OLExchangeInstanceMethods([AVCaptureVideoDataOutput class],
                              @selector(setSampleBufferDelegate:queue:),
                              @selector(olb_setSampleBufferDelegate:queue:));
    OLExchangeInstanceMethods([AVCaptureVideoDataOutput class],
                              @selector(setVideoSettings:),
                              @selector(olb_setVideoSettings:));
    OLExchangeInstanceMethods([AVCaptureAudioDataOutput class],
                              @selector(setSampleBufferDelegate:queue:),
                              @selector(olb_setSampleBufferDelegate:queue:));
    OLExchangeInstanceMethods([AVCaptureSession class],
                              @selector(startRunning),
                              @selector(olb_startRunning));
    OLExchangeInstanceMethods([AVCaptureSession class],
                              @selector(stopRunning),
                              @selector(olb_stopRunning));

    OLLog(@"capture bridge installed");
}

@end

#pragma mark - Swizzle 实现

@implementation AVCaptureVideoDataOutput (OLBridge)

- (void)olb_setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                              queue:(dispatch_queue_t)queue {
    id proxy = delegate ? [[OLCaptureBridge shared] proxyForDelegate:delegate kind:0] : nil;
    [self olb_setSampleBufferDelegate:proxy queue:queue];   // 交换后 = 原始实现
}

- (void)olb_setVideoSettings:(NSDictionary *)videoSettings {
    NSNumber *format = videoSettings[(id)kCVPixelBufferPixelFormatTypeKey];
    if (format) [[OLCaptureBridge shared] noteCapturePixelFormat:(OSType)format.unsignedIntValue];
    [self olb_setVideoSettings:videoSettings];
}

@end

@implementation AVCaptureAudioDataOutput (OLBridge)

- (void)olb_setSampleBufferDelegate:(id<AVCaptureAudioDataOutputSampleBufferDelegate>)delegate
                              queue:(dispatch_queue_t)queue {
    id proxy = delegate ? [[OLCaptureBridge shared] proxyForDelegate:delegate kind:1] : nil;
    [self olb_setSampleBufferDelegate:proxy queue:queue];
}

@end

@implementation AVCaptureSession (OLBridge)

- (void)olb_startRunning {
    [self olb_startRunning];
    [[OLPreviewOverlay shared] refresh];
}

- (void)olb_stopRunning {
    [self olb_stopRunning];
    [[OLPreviewOverlay shared] refresh];
}

@end
