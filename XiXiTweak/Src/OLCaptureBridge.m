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

// format description 缓存：只在 宽×高×像素格式 变化时重建。
// 崩溃根因就是每帧新建 + CFRelease 造成的重复释放，这里彻底绕开。
static CMVideoFormatDescriptionRef gOLCachedFormat = NULL;
static size_t gOLCachedW = 0, gOLCachedH = 0;
static OSType gOLCachedPF = 0;
static NSLock *gOLFormatLock = nil;

static CMVideoFormatDescriptionRef OLCreateCachedFormatForBuffer(CVPixelBufferRef pb) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gOLFormatLock = [NSLock new]; });

    const size_t w = CVPixelBufferGetWidth(pb);
    const size_t h = CVPixelBufferGetHeight(pb);
    const OSType pf = CVPixelBufferGetPixelFormatType(pb);

    [gOLFormatLock lock];
    if (!gOLCachedFormat || gOLCachedW != w || gOLCachedH != h || gOLCachedPF != pf) {
        if (gOLCachedFormat) {
            CFRelease(gOLCachedFormat);
            gOLCachedFormat = NULL;
        }
        CMVideoFormatDescriptionRef fresh = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fresh) == noErr && fresh) {
            gOLCachedFormat = fresh;
            gOLCachedW = w;
            gOLCachedH = h;
            gOLCachedPF = pf;
            OLLog(@"format cache: %zux%zu pf=%u", w, h, (unsigned)pf);
        }
    }
    // 交出一份 +1 引用，调用方负责释放；缓存本身继续持有原引用
    CMVideoFormatDescriptionRef out = gOLCachedFormat ? (CMVideoFormatDescriptionRef)CFRetain(gOLCachedFormat) : NULL;
    [gOLFormatLock unlock];
    return out;
}

CMSampleBufferRef OLCreateVideoSampleBuffer(CVPixelBufferRef pb,
                                            CMSampleBufferRef template,
                                            CMTime pts) {
    if (!pb) return NULL;

    // 只要拿不到/造不出合法的 format 就直接放弃（调用方会透传原始帧）
    CMVideoFormatDescriptionRef format = OLCreateCachedFormatForBuffer(pb);
    if (!format) return NULL;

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
    // 只释放我们自己 retain 的那一份，缓存里的引用不受影响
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

@implementation OLCaptureProxy {
    // 最近交出去的 3 块 buffer：TikTok 是异步消费的，不能一交出去就释放
    CMSampleBufferRef _parked[3];
    int _parkedIdx;
}

- (void)dealloc {
    for (int i = 0; i < 3; i++) {
        if (_parked[i]) { CFRelease(_parked[i]); _parked[i] = NULL; }
    }
}

- (void)retireOldestIfNeeded {
    CMSampleBufferRef old = _parked[_parkedIdx];
    if (old) {
        CFRelease(old);
        _parked[_parkedIdx] = NULL;
    }
}

- (void)parkReplacement:(CMSampleBufferRef)sb {
    if (!sb) return;
    _parked[_parkedIdx] = (CMSampleBufferRef)CFRetain(sb);   // 3 帧后再由 retire 释放
    _parkedIdx = (_parkedIdx + 1) % 3;
    CFRelease(sb);                                           // 丢掉我们创建时的那份引用
}

- (CMSampleBufferRef)replacementForBuffer:(CMSampleBufferRef)sampleBuffer {
    OLSettings *st = [OLSettings shared];
    if (self.kind == 0) {
        if (!st.videoEnabled) return NULL;
        if ([[OLCaptureBridge shared] replacementPaused]) return NULL;

        CVPixelBufferRef camera = CMSampleBufferGetImageBuffer(sampleBuffer);
        // 拿不到真机像素（预热阶段/格式异常）就透传，绝不拿素材尺寸硬顶
        if (!camera) return NULL;

        // 时间戳一律沿用 TikTok 这一帧的 PTS：
        // 我们复用上一帧时 PTS 不会重复/倒退，编码器不会因为时序错乱报错
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        CMTime unusedPTS = kCMTimeInvalid;   // 头文件声明为非空，这里给个占位避免 -Wnonnull
        CVPixelBufferRef processed = [[OLMaterialProcessor shared]
                                      copyProcessedFrameAtHostTime:CACurrentMediaTime()
                                                      cameraBuffer:camera
                                                            outPTS:&unusedPTS];
        if (!processed) return NULL;

        CMSampleBufferRef out = OLCreateVideoSampleBuffer(processed, sampleBuffer, pts);
        CFRelease(processed);
        if (out) {
            [[OLCaptureBridge shared] noteReplacementSuccess];
        } else {
            [[OLCaptureBridge shared] noteReplacementFailure];
        }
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

    // 先回收 3 帧之前交出去的那块，保证字节飞（VESDK 异步消费）时内存还在
    [self retireOldestIfNeeded];

    CMSampleBufferRef replacement = [self replacementForBuffer:sampleBuffer];
    if (replacement) {
        if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)target captureOutput:output
                                                             didOutputSampleBuffer:replacement
                                                                    fromConnection:connection];
        }
        [self parkReplacement:replacement];   // 延迟 3 帧再释放，不再立即 CFRelease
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
    NSInteger _failCount;
    CFAbsoluteTime _pauseUntil;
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

- (BOOL)replacementPaused {
    @synchronized (self) {
        return CFAbsoluteTimeGetCurrent() < _pauseUntil;
    }
}

- (void)noteReplacementFailure {
    @synchronized (self) {
        _failCount++;
        if (_failCount >= 3) {
            _pauseUntil = CFAbsoluteTimeGetCurrent() + 3.0;
            _failCount = 0;
            OLLog(@"replacement paused 3s (3 consecutive failures)");
        }
    }
}

- (void)noteReplacementSuccess {
    @synchronized (self) {
        _failCount = 0;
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
