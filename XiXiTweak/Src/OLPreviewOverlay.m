//
//  OLPreviewOverlay.m
//  xixi
//

#import "OLPreviewOverlay.h"
#import "OLCaptureBridge.h"
#import "OLMaterialProcessor.h"
#import "OLSettings.h"
#import "OLCommon.h"

#import <objc/runtime.h>

@interface OLPreviewOverlay () {
    __weak AVCaptureVideoPreviewLayer *_previewLayer;
    AVSampleBufferDisplayLayer *_displayLayer;
    CADisplayLink *_link;
    BOOL _weDisabledConnection;
    BOOL _attached;
}
@end

@implementation OLPreviewOverlay

+ (instancetype)shared {
    static OLPreviewOverlay *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLPreviewOverlay new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _displayLayer = [AVSampleBufferDisplayLayer layer];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        _displayLayer.backgroundColor = [UIColor blackColor].CGColor;
        _displayLayer.hidden = YES;
    }
    return self;
}

- (BOOL)wantsCover {
    OLSettings *st = [OLSettings shared];
    return st.coverRealCamera && st.videoEnabled && [[OLMaterialProcessor shared] isLive];
}

- (void)attachToPreviewLayer:(AVCaptureVideoPreviewLayer *)layer {
    if (!layer) return;
    OLDispatchMain(^{
        self->_previewLayer = layer;
        self->_attached = YES;
        if (self->_displayLayer.superlayer != layer) {
            [self->_displayLayer removeFromSuperlayer];
            [layer addSublayer:self->_displayLayer];
        }
        self->_displayLayer.frame = layer.bounds;
        [self startLink];
        [self refresh];
    });
}

- (void)detachFromPreviewLayer:(AVCaptureVideoPreviewLayer *)layer {
    OLDispatchMain(^{
        if (layer && self->_previewLayer != layer) return;
        [self stopLink];
        [self->_displayLayer removeFromSuperlayer];
        self->_previewLayer = nil;
        self->_attached = NO;
    });
}

- (void)startLink {
    if (_link) return;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    _link.preferredFramesPerSecond = 30;
    [_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopLink {
    [_link invalidate];
    _link = nil;
}

- (void)refresh {
    OLDispatchMain(^{
        AVCaptureVideoPreviewLayer *layer = self->_previewLayer;
        if (!layer) return;

        BOOL cover = [self wantsCover];
        if (cover && !self->_attached) {
            [layer addSublayer:self->_displayLayer];
            self->_attached = YES;
        }
        self->_displayLayer.frame = layer.bounds;
        self->_displayLayer.hidden = !cover;

        // 只有真要覆盖真机时才让 display link 跑，其余时间彻底停掉
        // （否则 30fps 常驻会被系统记成 excessive wakeups）
        if (cover) {
            [self startLink];
        } else {
            [self stopLink];
        }

        AVCaptureConnection *connection = layer.connection;
        if (cover) {
            if (connection.isEnabled) {
                connection.enabled = NO;
                self->_weDisabledConnection = YES;
            }
        } else if (self->_weDisabledConnection) {
            connection.enabled = YES;
            self->_weDisabledConnection = NO;
        }
    });
}

- (void)tick {
    AVCaptureVideoPreviewLayer *layer = _previewLayer;
    if (!layer || !_displayLayer) {
        [self stopLink];
        return;
    }

    if (![self wantsCover]) {
        [self stopLink];          // 状态变了就退出，不再空转
        return;
    }
    _displayLayer.frame = layer.bounds;

    CMTime pts = kCMTimeInvalid;
    CVPixelBufferRef buffer = [[OLMaterialProcessor shared] copyProcessedFrameAtHostTime:CACurrentMediaTime()
                                                                            cameraBuffer:NULL
                                                                                  outPTS:&pts];
    if (!buffer) return;

    CMSampleBufferRef sampleBuffer = OLCreateVideoSampleBuffer(buffer, NULL, pts);
    CFRelease(buffer);
    if (!sampleBuffer) return;

    if (_displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [_displayLayer flush];
    }
    [_displayLayer enqueueSampleBuffer:sampleBuffer];
    CFRelease(sampleBuffer);
}

@end

#pragma mark - Hook：预览层拿到 session 时挂 overlay

@implementation AVCaptureVideoPreviewLayer (OLBridge)

// 保存 setSession: 的原始 IMP（method_setImplementation 方案）
static IMP gOriginPreviewSetSession = NULL;

- (void)olb_setSession:(AVCaptureSession *)session {
    void (*orig)(id, SEL, AVCaptureSession *) = (void (*)(id, SEL, AVCaptureSession *))gOriginPreviewSetSession;
    if (orig) orig(self, _cmd, session);
    if (session) {
        [[OLPreviewOverlay shared] attachToPreviewLayer:self];
    } else {
        [[OLPreviewOverlay shared] detachFromPreviewLayer:self];
    }
}

@end

// 安装入口由 OLCaptureBridge 统一调度，这里只暴露一个 C 函数给 bootstrap 调用。
void OLInstallPreviewHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [AVCaptureVideoPreviewLayer class];
        Method original = class_getInstanceMethod(cls, @selector(setSession:));
        Method replacement = class_getInstanceMethod(cls, @selector(olb_setSession:));
        if (original && replacement && !gOriginPreviewSetSession) {
            IMP newIMP = method_getImplementation(replacement);
            IMP origin = method_getImplementation(original);
            if (origin == newIMP) return;             // 防止自替换
            gOriginPreviewSetSession = origin;
            method_setImplementation(original, newIMP);
            OLLog(@"preview hook installed");
        }
    });
}
