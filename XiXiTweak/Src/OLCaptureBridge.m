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
#import <stdatomic.h>

// 枚举可能的音频采集类，用来定位 TikTok 直播麦克风走的是哪一路
static NSString *OLAudioClassCandidates(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *names = [NSMutableArray array];
        int count = objc_getClassList(NULL, 0);
        if (count > 0) {
            Class *classes = (__unsafe_unretained Class *)malloc(sizeof(Class) * (size_t)count);
            if (classes) {
                count = objc_getClassList(classes, count);
                for (int i = 0; i < count; i++) {
                    const char *n = class_getName(classes[i]);
                    if (!n) continue;
                    NSString *nm = [NSString stringWithUTF8String:n];
                    if ([nm containsString:@"Audio"] || [nm containsString:@"Recorder"] || [nm containsString:@"CaptureKit"]) {
                        [names addObject:nm];
                        if (names.count >= 10) break;
                    }
                }
                free(classes);
            }
        }
        cached = names.count ? [names componentsJoinedByString:@","] : @"-";
    });
    return cached;
}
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

// format description 缓存（多槽位）
// 关键：热路径里**不做任何 CFRetain / CFRelease**，只在第一次见到某个
// 「宽×高×像素格式」组合时创建一次，之后永远复用，永不释放。
//
// 为什么必须多槽位：预览通路走素材尺寸（718x1280），采集通路走摄像头尺寸
// （1080x1920），两者交替出现。单槽位缓存会每帧 release+create 一次，
// 一旦 CMSampleBufferCreateReadyWithImageBuffer 失败就会连带释放 format，
// 我们随后再释放 → 二次释放 → 崩溃栈里那个 CFRelease trap。
#define OL_FMT_SLOTS 4

typedef struct {
    size_t w;
    size_t h;
    OSType pf;
    CMVideoFormatDescriptionRef fmt;
} OLFmtSlot;

static OLFmtSlot gOLFmtSlots[OL_FMT_SLOTS];
static int gOLFmtCount = 0;
static NSLock *gOLFormatLock = nil;

CMSampleBufferRef OLCreateVideoSampleBuffer(CVPixelBufferRef pb,
                                            CMSampleBufferRef template,
                                            CMTime pts) {
    if (!pb) return NULL;

    static dispatch_once_t once;
    dispatch_once(&once, ^{ gOLFormatLock = [NSLock new]; });

    CMSampleBufferRef sb = NULL;
    [gOLFormatLock lock];

    const size_t w = CVPixelBufferGetWidth(pb);
    const size_t h = CVPixelBufferGetHeight(pb);
    const OSType pf = CVPixelBufferGetPixelFormatType(pb);

    CMVideoFormatDescriptionRef fmt = NULL;
    for (int i = 0; i < gOLFmtCount; i++) {
        if (gOLFmtSlots[i].w == w && gOLFmtSlots[i].h == h && gOLFmtSlots[i].pf == pf) {
            fmt = gOLFmtSlots[i].fmt;
            break;
        }
    }
    if (!fmt && gOLFmtCount < OL_FMT_SLOTS) {
        CMVideoFormatDescriptionRef fresh = NULL;
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fresh) == noErr && fresh) {
            gOLFmtSlots[gOLFmtCount].w = w;
            gOLFmtSlots[gOLFmtCount].h = h;
            gOLFmtSlots[gOLFmtCount].pf = pf;
            gOLFmtSlots[gOLFmtCount].fmt = fresh;
            gOLFmtCount++;
            fmt = fresh;
            OLLog(@"format slot[%d]: %zux%zu pf=%u", gOLFmtCount - 1, w, h, (unsigned)pf);
        }
    }

    if (fmt) {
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
        OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pb,
                                                                   fmt, &timing, &sb);
        if (status != noErr) sb = NULL;     // 失败就透传原始帧，不释放任何东西
    }
    [gOLFormatLock unlock];

    if (!sb) return NULL;
    OLCopySampleAttachments(template, sb);
    return sb;
}

#pragma mark - 代理

// ---- 底层 hook 基础设施 --------------------------------------------------
// 采用与 dayu 一致的 method_setImplementation 方案：直接改写目标 selector 的 IMP，
// 并把原始 IMP 存进全局槽位；category 实现里通过原始 IMP 的函数指针回调。
//
// 相比 method_exchangeImplementations：
//   1. 不在两个 selector 之间做"成对交换"，只动目标 selector 一个槽位，痕迹更小；
//   2. 回调走 IMP 函数指针直调，不经过 objc_msgSend 二次分发；
//   3. 原实现指针集中保存，便于统一做幂等/自检。
//
// 说明：dlsym 在这里用不上——它只能定位导出的 C 符号（如 AudioUnitRender），
// Objective-C 方法不是 C 符号，取原实现的正确做法是 method_getImplementation。
// 若将来要 hook AudioUnitRender 一类 C 函数做 interpose，再引入 dlsym/fishhook。
static IMP gOriginVideoSetDelegate      = NULL;  // AVCaptureVideoDataOutput setSampleBufferDelegate:queue:
static IMP gOriginVideoSetVideoSettings = NULL;  // AVCaptureVideoDataOutput setVideoSettings:
static IMP gOriginAudioSetDelegate      = NULL;  // AVCaptureAudioDataOutput  setSampleBufferDelegate:queue:
static IMP gOriginSessionStartRunning   = NULL;  // AVCaptureSession startRunning
static IMP gOriginSessionStopRunning    = NULL;  // AVCaptureSession stopRunning
static IMP gOriginAudioInstallTap       = NULL;  // AVAudioInputNode installTapOnBus:...

// 取 category 里 olb_ 方法的 IMP，作为替换用的新实现。
static IMP OLCategoryImplementation(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    return m ? method_getImplementation(m) : NULL;
}

// 用 newIMP 覆盖 cls 上 sel 的实现，同时把原实现存入 originSlot。
// 幂等：originSlot 已有值或原实现就是 newIMP 时跳过，防止重复安装把
// 我们自己的 IMP 当成"原实现"存回去造成递归。
static void OLReplaceImplementation(Class cls, SEL sel, IMP newIMP, IMP *originSlot) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || !newIMP || !originSlot) {
        OLLog(@"hook skipped: %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        return;
    }
    IMP origin = method_getImplementation(m);
    if (*originSlot || origin == newIMP) return;   // 已安装 / 防止自替换
    *originSlot = origin;
    method_setImplementation(m, newIMP);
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
    if (!st.audioEnabled || (!st.replaceAudio && !st.audioNoise) || [[OLCaptureBridge shared] audioPassthrough]) {
        [[OLCaptureBridge shared] noteAudioSampleBuffer:NO];
        return NULL;
    }

    CMTime materialTime = [[OLMaterialProcessor shared] currentTime];
    if (![[OLMaterialProcessor shared] isLive]) materialTime = kCMTimeZero;

    float noise = st.audioNoise ? MAX(0.15f, st.disturbanceStrength) : 0.0f;
    CMSampleBufferRef out = NULL;
    BOOL ok = [[OLMaterialAudioSource shared] fillSampleBuffer:sampleBuffer
                                                  materialTime:materialTime
                                                       delayMs:st.audioDelayMs
                                                   noiseAmount:noise
                                                     outBuffer:&out];
    [[OLCaptureBridge shared] noteAudioSampleBuffer:ok];
    return ok ? out : NULL;
}

// 就地改写摄像头那一帧的像素内容：
// 不新建 CMSampleBuffer、不新建 CVPixelBuffer、不做任何 retain/release，
// 因此不存在"所有权被 VESDK 接管"导致的二次释放问题。
- (BOOL)patchVideoBufferInPlace:(CMSampleBufferRef)sampleBuffer {
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return NO;
    CGSize size = CGSizeMake((CGFloat)CVPixelBufferGetWidth(pb), (CGFloat)CVPixelBufferGetHeight(pb));
    if (CVPixelBufferLockBaseAddress(pb, 0) != kCVReturnSuccess) {
        [[OLCaptureBridge shared] notePatchResult:NO lockFailed:YES size:size];
        return NO;
    }
    BOOL ok = NO;
    @try {
        ok = [[OLMaterialProcessor shared] renderIntoTarget:pb hostTime:CACurrentMediaTime()];
    } @catch (NSException *e) {
        OLLog(@"renderIntoTarget exception: %@", e.reason);
        ok = NO;
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    [[OLCaptureBridge shared] notePatchResult:ok lockFailed:NO size:size];
    return ok;
}

- (void)captureOutput:(AVCaptureOutput *)output
  didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
         fromConnection:(AVCaptureConnection *)connection {
    id target = self.target;
    if (!target) return;

    // 视频：就地改写像素，然后把**原始** sample buffer 原样转发。
    // 对象所有权始终在 TikTok 手里，不存在重复释放的可能。
    if (self.kind == 0) {
        [[OLCaptureBridge shared] noteVideoFrame];
        [self patchVideoBufferInPlace:sampleBuffer];
        if ([target respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) {
            [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)target captureOutput:output
                                                             didOutputSampleBuffer:sampleBuffer
                                                                    fromConnection:connection];
        }
        return;
    }

    // 音频：仍然换 sample buffer（这条链没有"接管释放"行为）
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
    NSInteger _failCount;
    CFAbsoluteTime _pauseUntil;

    // 诊断计数（面板里实时显示，用来判断"开播那条链路有没有经过我们"）
    NSUInteger _videoFrames;
    NSUInteger _patchOK;
    NSUInteger _patchFail;
    NSUInteger _lockFail;
    size_t _lastPatchW, _lastPatchH;
    NSMutableSet<NSString *> *_delegateNames;

    // 音频诊断
    NSUInteger _audioFrames;
    NSUInteger _audioOK;
    NSUInteger _audioSkipped;
    NSUInteger _tapInstalls;
    NSUInteger _audioSBFrames;
    NSUInteger _audioSBOK;
    atomic_bool _audioPassthrough;   // RT 线程无锁读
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
        _delegateNames = [NSMutableSet set];
        _pixelFormat = (OSType)kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    }
    return self;
}

- (NSString *)diagnostics {
    @synchronized (self) {
        return [NSString stringWithFormat:
                @"帧=%lu 补丁=%lu/%lu 锁失败=%lu 最近=%zux%zu\n"
                 "音频: tap注册=%lu tap帧=%lu 替换=%lu 跳过=%lu | 采集帧=%lu 替换=%lu\n"
                 "delegate=%@\n音频类候选=%@",
                (unsigned long)_videoFrames,
                (unsigned long)_patchOK,
                (unsigned long)_patchFail,
                (unsigned long)_lockFail,
                _lastPatchW, _lastPatchH,
                (unsigned long)_tapInstalls,
                (unsigned long)_audioFrames,
                (unsigned long)_audioOK,
                (unsigned long)_audioSkipped,
                (unsigned long)_audioSBFrames,
                (unsigned long)_audioSBOK,
                _delegateNames.count ? [_delegateNames.allObjects componentsJoinedByString:@","] : @"-",
                OLAudioClassCandidates()];
    }
}

- (void)noteTapInstall {
    @synchronized (self) { _tapInstalls++; }
}

- (void)noteAudioFrame:(BOOL)replaced {
    @synchronized (self) {
        _audioFrames++;
        if (replaced) _audioOK++;
    }
}

- (void)noteAudioFrameSkipped {
    @synchronized (self) { _audioSkipped++; }
}

- (void)setAudioPassthrough:(BOOL)on {
    atomic_store(&_audioPassthrough, on);
}

- (BOOL)audioPassthrough {
    return atomic_load(&_audioPassthrough);
}

- (NSUInteger)audioReplacementFrames {
    @synchronized (self) { return _audioOK + _audioSBOK; }
}

- (void)noteAudioSampleBuffer:(BOOL)replaced {
    @synchronized (self) {
        _audioSBFrames++;
        if (replaced) _audioSBOK++;
    }
}

- (void)noteDelegateName:(NSString *)name {
    if (!name) return;
    @synchronized (self) { [_delegateNames addObject:name]; }
}

- (void)noteVideoFrame {
    @synchronized (self) { _videoFrames++; }
}

- (void)notePatchResult:(BOOL)ok lockFailed:(BOOL)lockFailed size:(CGSize)size {
    @synchronized (self) {
        if (lockFailed) _lockFail++;
        else if (ok) { _patchOK++; _lastPatchW = (size_t)size.width; _lastPatchH = (size_t)size.height; }
        else _patchFail++;
    }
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
        [self noteDelegateName:NSStringFromClass([delegate class])];
        return proxy;
    }
}

- (void)install {
    @synchronized (self) {
        if (_installed) return;
        _installed = YES;
    }

    // 视频 delegate：目标 selector 的 IMP 直接换成我们的 olb_ 实现。
    OLReplaceImplementation([AVCaptureVideoDataOutput class],
                            @selector(setSampleBufferDelegate:queue:),
                            OLCategoryImplementation([AVCaptureVideoDataOutput class],
                                                     @selector(olb_setSampleBufferDelegate:queue:)),
                            &gOriginVideoSetDelegate);
    OLReplaceImplementation([AVCaptureVideoDataOutput class],
                            @selector(setVideoSettings:),
                            OLCategoryImplementation([AVCaptureVideoDataOutput class],
                                                     @selector(olb_setVideoSettings:)),
                            &gOriginVideoSetVideoSettings);
    OLReplaceImplementation([AVCaptureAudioDataOutput class],
                            @selector(setSampleBufferDelegate:queue:),
                            OLCategoryImplementation([AVCaptureAudioDataOutput class],
                                                     @selector(olb_setSampleBufferDelegate:queue:)),
                            &gOriginAudioSetDelegate);
    OLReplaceImplementation([AVCaptureSession class],
                            @selector(startRunning),
                            OLCategoryImplementation([AVCaptureSession class],
                                                     @selector(olb_startRunning)),
                            &gOriginSessionStartRunning);
    OLReplaceImplementation([AVCaptureSession class],
                            @selector(stopRunning),
                            OLCategoryImplementation([AVCaptureSession class],
                                                     @selector(olb_stopRunning)),
                            &gOriginSessionStopRunning);

    // 直播的麦克风多半走 AVAudioEngine 输入 tap，而不是 AVCaptureAudioDataOutput。
    // 拦 tap 的 block，把素材音频就地写进回调 buffer（不动任何对象所有权）。
    OLReplaceImplementation([AVAudioInputNode class],
                            @selector(installTapOnBus:bufferSize:format:block:),
                            OLCategoryImplementation([AVAudioInputNode class],
                                                     @selector(olb_installTapOnBus:bufferSize:format:block:)),
                            &gOriginAudioInstallTap);

    OLLog(@"capture bridge installed");
}

@end

#pragma mark - Swizzle 实现

@implementation AVCaptureVideoDataOutput (OLBridge)

- (void)olb_setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                              queue:(dispatch_queue_t)queue {
    id proxy = delegate ? [[OLCaptureBridge shared] proxyForDelegate:delegate kind:0] : nil;
    void (*orig)(id, SEL, id, dispatch_queue_t) = (void (*)(id, SEL, id, dispatch_queue_t))gOriginVideoSetDelegate;
    if (orig) orig(self, _cmd, proxy, queue);
}

- (void)olb_setVideoSettings:(NSDictionary *)videoSettings {
    NSNumber *format = videoSettings[(id)kCVPixelBufferPixelFormatTypeKey];
    if (format) [[OLCaptureBridge shared] noteCapturePixelFormat:(OSType)format.unsignedIntValue];
    void (*orig)(id, SEL, NSDictionary *) = (void (*)(id, SEL, NSDictionary *))gOriginVideoSetVideoSettings;
    if (orig) orig(self, _cmd, videoSettings);
}

@end

@implementation AVCaptureAudioDataOutput (OLBridge)

- (void)olb_setSampleBufferDelegate:(id<AVCaptureAudioDataOutputSampleBufferDelegate>)delegate
                              queue:(dispatch_queue_t)queue {
    id proxy = delegate ? [[OLCaptureBridge shared] proxyForDelegate:delegate kind:1] : nil;
    void (*orig)(id, SEL, id, dispatch_queue_t) = (void (*)(id, SEL, id, dispatch_queue_t))gOriginAudioSetDelegate;
    if (orig) orig(self, _cmd, proxy, queue);
}

@end

@implementation AVCaptureSession (OLBridge)

- (void)olb_startRunning {
    void (*orig)(id, SEL) = (void (*)(id, SEL))gOriginSessionStartRunning;
    if (orig) orig(self, _cmd);
    [[OLPreviewOverlay shared] refresh];
}

- (void)olb_stopRunning {
    void (*orig)(id, SEL) = (void (*)(id, SEL))gOriginSessionStopRunning;
    if (orig) orig(self, _cmd);
    [[OLPreviewOverlay shared] refresh];
}

@end

#pragma mark - AVAudioEngine 输入 tap 拦截（直播麦克风走这条路）

@implementation AVAudioInputNode (OLTapHook)

- (void)olb_installTapOnBus:(AVAudioNodeBus)bus
                 bufferSize:(AVAudioFrameCount)bufferSize
                     format:(AVAudioFormat *)format
                      block:(AVAudioNodeTapBlock)block {
    [[OLCaptureBridge shared] noteTapInstall];

    typedef void (*OLInstallTapIMP)(id, SEL, AVAudioNodeBus, AVAudioFrameCount, AVAudioFormat *, AVAudioNodeTapBlock);
    OLInstallTapIMP orig = (OLInstallTapIMP)gOriginAudioInstallTap;

    if (!block) {
        if (orig) orig(self, _cmd, bus, bufferSize, format, block);
        return;
    }

    // 永远包一层：开不开关、哪个时刻开，都在回调里现场判断，
    // 免得"开播后才打开声音替换"时 tap 没被包到。
    AVAudioNodeTapBlock wrapped = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        OLSettings *s = [OLSettings shared];
        if (s.audioEnabled && (s.replaceAudio || s.audioNoise) && buffer.frameLength > 0 && ![[OLCaptureBridge shared] audioPassthrough]) {
            float noise = s.audioNoise ? MAX(0.15f, s.disturbanceStrength) : 0.0f;
            BOOL ok = [[OLMaterialAudioSource shared] fillPCMBuffer:buffer
                                                      materialTime:[[OLMaterialProcessor shared] currentTime]
                                                           delayMs:s.audioDelayMs
                                                       noiseAmount:noise];
            [[OLCaptureBridge shared] noteAudioFrame:ok];
        } else {
            [[OLCaptureBridge shared] noteAudioFrameSkipped];
        }
        if (block) block(buffer, when);
    };

    OLLog(@"tap hooked on input node (bus %u, %u frames, %.0fHz ch=%u)",
          (unsigned)bus, (unsigned)bufferSize,
          format.sampleRate, (unsigned)format.channelCount);
    if (orig) orig(self, _cmd, bus, bufferSize, format, wrapped);
}

@end
