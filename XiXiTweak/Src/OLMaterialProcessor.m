//
//  OLMaterialProcessor.m
//  xixi
//

#import "OLMaterialProcessor.h"
#import "OLSettings.h"
#import "OLMaterialAudioSource.h"
#import "OLCaptureBridge.h"
#import "OLPreviewOverlay.h"
#import "OLStreamLoader.h"
#import "OLCommon.h"

#pragma mark - 工具

// 把像素缓冲内容整块拷贝（单平面 / 双平面都支持）。
// 混合模式必须用：目标缓冲既是摄像头原画面又是输出目标，读写同一块会打架。
static void OLCopyPixelBufferContents(CVPixelBufferRef src, CVPixelBufferRef dst) {
    if (!src || !dst) return;
    const size_t planes = CVPixelBufferGetPlaneCount(src);
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    if (planes == 0) {
        const size_t h = CVPixelBufferGetHeight(src);
        const size_t bpr = CVPixelBufferGetBytesPerRow(src);
        void *s = CVPixelBufferGetBaseAddress(src);
        void *d = CVPixelBufferGetBaseAddress(dst);
        if (s && d) memcpy(d, s, bpr * h);
    } else {
        for (size_t p = 0; p < planes; p++) {
            const size_t h = CVPixelBufferGetHeightOfPlane(src, p);
            const size_t sbpr = CVPixelBufferGetBytesPerRowOfPlane(src, p);
            const size_t dbpr = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
            const uint8_t *s = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
            uint8_t *d = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
            if (!s || !d) continue;
            if (sbpr == dbpr) {
                memcpy(d, s, sbpr * h);
            } else {
                const size_t rowBytes = MIN(sbpr, dbpr);
                for (size_t y = 0; y < h; y++) memcpy(d + y * dbpr, s + y * sbpr, rowBytes);
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
}

// 直通模式开关：3.5GB 以下设备（iPhone X / 8 这类）自动启用。
// 故意不依赖 OLSettings 的新属性，避免头文件版本不一致导致编译失败。
static BOOL OLDirectPassEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unsigned long long mem = [NSProcessInfo processInfo].physicalMemory;
        enabled = (mem > 0 && mem <= (3ULL * 1024ULL * 1024ULL * 1024ULL + (512ULL * 1024ULL * 1024ULL)));
    });
    return enabled;
}

// 按需创建 / 复用 CVPixelBufferPool（宽高或格式变化时重建）
static CVPixelBufferRef OLDequeuePixelBuffer(CVPixelBufferPoolRef *poolPtr,
                                             size_t *poolW, size_t *poolH, OSType *poolFmt,
                                             size_t w, size_t h, OSType fmt) {
    if (!*poolPtr || *poolW != w || *poolH != h || *poolFmt != fmt) {
        if (*poolPtr) {
            CVPixelBufferPoolFlush(*poolPtr, kCVPixelBufferPoolFlushExcessBuffers);
            CVPixelBufferPoolRelease(*poolPtr);
            *poolPtr = NULL;
        }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
            (id)kCVPixelBufferWidthKey: @(w),
            (id)kCVPixelBufferHeightKey: @(h),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferBytesPerRowAlignmentKey: @64,
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @2,
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
                                    (__bridge CFDictionaryRef)attrs, poolPtr) != kCVReturnSuccess) {
            *poolPtr = NULL;
            return NULL;
        }
        *poolW = w;
        *poolH = h;
        *poolFmt = fmt;
    }
    if (!*poolPtr) return NULL;
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, *poolPtr, &pb) != kCVReturnSuccess) return NULL;
    return pb;
}

// 以画布中心为基准做旋转（180°）
static CGAffineTransform OLTransformRotateAboutCenter(CGFloat angle, CGRect canvas) {
    CGFloat cx = CGRectGetMidX(canvas), cy = CGRectGetMidY(canvas);
    CGAffineTransform t = CGAffineTransformMakeTranslation(cx, cy);
    t = CGAffineTransformRotate(t, angle);
    return CGAffineTransformTranslate(t, -cx, -cy);
}

// 以画布中心为基准做缩放（镜像时 scaleX = -1）
static CGAffineTransform OLTransformScaleAboutCenter(CGFloat sx, CGFloat sy, CGRect canvas) {
    CGFloat cx = CGRectGetMidX(canvas), cy = CGRectGetMidY(canvas);
    CGAffineTransform t = CGAffineTransformMakeTranslation(cx, cy);
    t = CGAffineTransformScale(t, sx, sy);
    return CGAffineTransformTranslate(t, -cx, -cy);
}

// 等比填充并居中（aspect fill），消除黑边
static CIImage *OLFillToCanvas(CIImage *image, CGRect canvas) {
    CGRect extent = image.extent;
    if (extent.size.width < 1 || extent.size.height < 1) return image;

    CGFloat scale = MAX(canvas.size.width / extent.size.width,
                        canvas.size.height / extent.size.height);
    CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];

    CGRect se = scaled.extent;
    scaled = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(-se.origin.x, -se.origin.y)];

    CGRect ne = scaled.extent;
    CGFloat dx = (canvas.size.width - ne.size.width) / 2.0;
    CGFloat dy = (canvas.size.height - ne.size.height) / 2.0;
    return [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(dx, dy)];
}

// 镜头脏点贴片：一次性生成，之后每帧只做仿射位移
static CIImage *OLCreateDustImage(CGFloat size) {
    size_t w = (size_t)MAX(64.0, size), h = (size_t)MAX(64.0, size);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return nil;
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!ctx) { CGColorSpaceRelease(cs); return nil; }

    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    CGFloat comps[8] = {1.0, 0.98, 0.95, 0.0, 1.0, 0.98, 0.95, 0.0};
    for (int i = 0; i < 11; i++) {
        CGFloat x = OLRand01() * (CGFloat)w;
        CGFloat y = OLRand01() * (CGFloat)h;
        CGFloat radius = (CGFloat)w * (0.012 + 0.055 * OLRand01());
        comps[3] = 0.22 + 0.42 * OLRand01();   // 中心 alpha
        comps[7] = 0.0;                        // 边缘透明
        CGFloat locs[2] = {0.0, 1.0};
        CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 2);
        if (g) {
            CGContextDrawRadialGradient(ctx, g, CGPointMake(x, y), 0,
                                        CGPointMake(x, y), radius,
                                        kCGGradientDrawsAfterEndLocation);
            CGGradientRelease(g);
        }
    }

    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    if (!cg) return nil;
    CIImage *img = [CIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

#pragma mark - OLMaterialProcessor

@interface OLMaterialProcessor () {
    AVPlayer *_player;
    AVPlayerItem *_item;
    AVPlayerItemVideoOutput *_output;

    CIContext *_ci;
    CGColorSpaceRef _colorSpace;

    CVPixelBufferPoolRef _pool;
    size_t _poolW, _poolH;
    OSType _poolFmt;
    CVPixelBufferPoolRef _blendPool;    // 混合模式的临时缓冲（读写同一块会打架）
    size_t _blendW, _blendH;
    OSType _blendFmt;

    CVPixelBufferRef _lastOutput;
    CVPixelBufferRef _lastSourceFrame;   // 上一帧素材，供"没有新帧"时复用，避免闪回真机
    CMTime _lastPTS;
    CFTimeInterval _lastOutputHostTime;
    NSInteger _holdFrames;

    CGPoint _jitter;
    double _blurTarget, _blurCurrent, _nextBlurTime;
    double _dustPhase;
    CIImage *_dustImage;

    id _endObserver;
    BOOL _live;
    BOOL _playing;
    BOOL _streamMode;
    AVAudioPlayer *_speakerPlayer;         // 外放兜底：素材原声直接放出来，让麦克风收进去
    CFTimeInterval _liveStartTime;
    UIImage *_thumb;
    NSURL *_url;

    NSUInteger _renderedTotal;
    NSUInteger _fpsCounter;
    double _fpsWindowStart;
    double _fps;

    // 直通模式：把播放器输出对齐到摄像头尺寸，命中后零渲染
    size_t _targetW, _targetH;
    OSType _targetFmt;
    BOOL _loggedDirectHit;
}
@end

@implementation OLMaterialProcessor

+ (instancetype)shared {
    static OLMaterialProcessor *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLMaterialProcessor new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _ci = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO,
        }];
        _colorSpace = CGColorSpaceCreateDeviceRGB();
        _jitter = CGPointZero;
        _blurCurrent = 0.0;
        _blurTarget = 0.0;
        _nextBlurTime = 0.0;
        _dustImage = OLCreateDustImage(512);
        _fpsWindowStart = CACurrentMediaTime();
    }
    return self;
}

- (void)dealloc {
    [self unload];
    if (_colorSpace) CGColorSpaceRelease(_colorSpace);
}

#pragma mark - 只读状态

- (BOOL)isLive { return _live; }
- (BOOL)hasVideo { return _output != nil; }
- (BOOL)isPlaying { return _playing; }
- (NSURL *)videoURL { return _url; }
- (CMTime)duration { return _item ? _item.duration : kCMTimeZero; }
- (CMTime)currentTime { return _player ? _player.currentTime : kCMTimeZero; }
- (NSUInteger)renderedFrames { return _renderedTotal; }
- (double)renderFPS { return _fps; }
- (OSType)capturePixelFormat { return [[OLCaptureBridge shared] capturePixelFormat]; }

#pragma mark - 素材加载

- (void)loadVideoURL:(NSURL *)url completion:(void (^)(BOOL, NSString *))completion {
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *info) {
        if (!completion) return;
        OLDispatchMain(^{ completion(ok, info); });
    };
    if (!url) { finish(NO, @"素材 URL 为空"); return; }

    [self teardownPlayer];

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                            options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    __weak typeof(self) weakSelf = self;
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"duration"] completionHandler:^{
        NSError *error = nil;
        AVKeyValueStatus status = [asset statusOfValueForKey:@"tracks" error:&error];
        if (status != AVKeyValueStatusLoaded) {
            OLLog(@"asset load failed: %@", error);
            finish(NO, @"素材读取失败");
            return;
        }
        NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (videoTracks.count == 0) { finish(NO, @"该文件没有视频轨道"); return; }

        OLDispatchMain(^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf setupPlayerWithAsset:asset url:url];
            [[OLMaterialAudioSource shared] loadURL:url];
            OLSettings *st = [OLSettings shared];
            st.videoPath = url.path;
            [st persist];
            OLLog(@"video loaded: %@", url.lastPathComponent);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OLMaterialDidLoadNotification"
                                                                object:nil];
            finish(YES, url.lastPathComponent ?: @"已加载");
        });
    }];
}

- (void)setupPlayerWithAsset:(AVAsset *)asset url:(NSURL *)url {
    _url = url;
    _thumb = nil;

    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    _item = item;

    _player = [AVPlayer playerWithPlayerItem:item];
    _player.muted = YES;                    // 素材原声由 OLMaterialAudioSource 接管
    _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    if (@available(iOS 10.0, *)) {
        _player.automaticallyWaitsToMinimizeStalling = NO;
    }
    if (@available(iOS 11.0, *)) {
        // 解码分辨率封顶 720p：3GB 设备上解码缓冲直接少一半
        item.preferredMaximumResolution = CGSizeMake(1280, 720);
    }

    // 直接要 NV12（420f）：解码器不用转 BGRA，每帧省 5MB 内存和一次色彩转换
    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    _output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:settings];
    [_item addOutput:_output];

    if (_endObserver) [[NSNotificationCenter defaultCenter] removeObserver:_endObserver];
    __weak typeof(self) weakSelf = self;
    _endObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                    object:_item
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        OLSettings *st = [OLSettings shared];
        if (st.looping) {
            [strongSelf->_player seekToTime:kCMTimeZero
                            toleranceBefore:kCMTimeZero
                             toleranceAfter:kCMTimeZero];
            if (strongSelf->_playing) [strongSelf play];
        } else {
            strongSelf->_playing = NO;
        }
    }];

    if (_playing) [self play];
    else _player.rate = 0.0f;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        UIImage *thumb = [weakSelf thumbnailWithSize:CGSizeMake(160, 160)];
        if (!thumb) return;
        OLDispatchMain(^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf) strongSelf->_thumb = thumb;
        });
    });
}

- (BOOL)isStreamMode { return _streamMode; }

// 流素材：HLS(.m3u8) 或任何 AVPlayer 能播的直链。
// RTMP 由电脑端转 HLS（ffmpeg / SRS 一行命令），手机端零依赖、零额外体积。
- (void)loadStreamURL:(NSURL *)url completion:(void (^)(BOOL, NSString *))completion {
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *info) {
        if (completion) OLDispatchMain(^{ completion(ok, info); });
    };
    if (!url || url.absoluteString.length == 0) { finish(NO, @"地址为空"); return; }

    [self teardownPlayer];
    _streamMode = YES;
    _url = url;

    AVURLAsset *streamAsset = [[OLStreamLoader shared] assetWithURL:url];
    AVPlayerItem *item = streamAsset ? [AVPlayerItem playerItemWithAsset:streamAsset]
                                     : [AVPlayerItem playerItemWithURL:url];
    item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    _item = item;

    _player = [AVPlayer playerWithPlayerItem:item];
    _player.muted = YES;
    _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    if (@available(iOS 10.0, *)) {
        _player.automaticallyWaitsToMinimizeStalling = NO;
        [_player playImmediatelyAtRate:1.0f];
    } else {
        _player.rate = 1.0f;
    }
    _playing = YES;

    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    _output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:settings];
    [_item addOutput:_output];

    // 直播流没有音轨可替换，音频链路直接关掉，省内存
    [[OLMaterialAudioSource shared] reset];

    OLLog(@"stream loaded: %@", url.absoluteString);
    finish(YES, @"流已连接");
}

- (void)teardownPlayer {    if (_endObserver) [[NSNotificationCenter defaultCenter] removeObserver:_endObserver];
    _endObserver = nil;
    [_player pause];
    _playing = NO;
    _streamMode = NO;
    [self stopSpeakerPlayback];
    _player = nil;
    _item = nil;
    _output = nil;
    _url = nil;
    _thumb = nil;
    @synchronized (self) {
        if (_lastOutput) { CFRelease(_lastOutput); _lastOutput = NULL; }
        if (_lastSourceFrame) { CFRelease(_lastSourceFrame); _lastSourceFrame = NULL; }
        _holdFrames = 0;
    }
}

- (void)unload {
    _live = NO;
    [self teardownPlayer];
    [[OLMaterialAudioSource shared] reset];
    [[OLPreviewOverlay shared] refresh];
}

#pragma mark - 播放控制

- (void)play {
    if (!_player) return;
    _playing = YES;
    float rate = [OLSettings shared].playbackRate;
    if (@available(iOS 10.0, *)) {
        [_player playImmediatelyAtRate:rate];
    } else {
        _player.rate = rate;
    }
}

- (void)pause {
    if (!_player) return;
    _playing = NO;
    [_player pause];
    _player.rate = 0.0f;
}

- (void)togglePlayPause {
    if (_playing) [self pause]; else [self play];
}

- (void)seekToRatio:(double)ratio {
    if (!_item) return;
    double dur = CMTimeGetSeconds(_item.duration);
    if (!isfinite(dur) || dur <= 0) return;
    double target = OLClamp(ratio, 0, 1) * dur;
    [_player seekToTime:CMTimeMakeWithSeconds(target, 600)
        toleranceBefore:kCMTimeZero
         toleranceAfter:kCMTimeZero];
}

- (void)applyPlaybackRate:(float)rate {
    OLSettings *st = [OLSettings shared];
    st.playbackRate = (float)OLClamp(rate, 0.75, 2.0);
    [st persist];
    if (_player && _playing) {
        if (@available(iOS 10.0, *)) [_player playImmediatelyAtRate:st.playbackRate];
        else _player.rate = st.playbackRate;
    }
}

- (void)applySettingsChange {
    OLSettings *st = [OLSettings shared];
    [st persist];
    if (_player) _player.muted = YES;
    if (_player && _playing) {
        if (@available(iOS 10.0, *)) [_player playImmediatelyAtRate:st.playbackRate];
        else _player.rate = st.playbackRate;
    }
    // 声音替换/音频噪声开关变化时，按需加载或释放整条音轨（省内存）
    [self syncAudioSource];
    // 「允许外放音频」即时生效：勾选则启动外放，取消则立即停掉并恢复纯数字注入。
    // 直播未开始或没勾声音替换时，maybeStartSpeakerPlayback 内部会安全跳过。
    if (st.allowSpeaker && _live) [self maybeStartSpeakerPlayback];
    else [self stopSpeakerPlayback];
    [[OLPreviewOverlay shared] refresh];
}

#pragma mark - 直播

- (void)startLive:(void (^)(BOOL, NSString *))completion {
    void (^finish)(BOOL, NSString *) = ^(BOOL ok, NSString *info) {
        if (completion) OLDispatchMain(^{ completion(ok, info); });
    };
    if (!_output) { finish(NO, @"请先在「素材」页选择视频"); return; }
    _live = YES;
    _liveStartTime = CACurrentMediaTime();
    [self play];
    // 只有真要接管音频时才解码音轨（否则白占内存）
    [self syncAudioSource];
    [self maybeStartSpeakerPlayback];   // 外放模式：开播即放素材原声
    [[OLPreviewOverlay shared] refresh];
    finish(YES, @"已开始");
    OLLog(@"live start");
}

#pragma mark - 外放模式（素材原声直接放出来，麦克风收进去）

// 外放开关：只有用户显式勾选「允许外放音频」(allowSpeaker=YES) 才会启动扬声器播放。
// 默认关闭时本方法立即返回，音频走纯数字注入链路（fillSampleBuffer/fillPCMBuffer），
// 扬声器完全无声。勾选后素材原声从扬声器播出，同时让采集桥音频链路走直通，
// 避免"外放被麦克风收回"和"数字替换"叠成双重声音。
- (void)maybeStartSpeakerPlayback {
    OLSettings *st = [OLSettings shared];
    // 关键：未勾选「允许外放音频」时绝不外放，保持纯数字注入
    if (!st.allowSpeaker) {
        [self stopSpeakerPlayback];   // 若之前在放，取消勾选后立即停掉并恢复数字注入
        return;
    }
    if (!_live || !st.replaceAudio || !st.audioEnabled) return;
    if (!_url || _streamMode) return;

    if (_speakerPlayer) {
        if (_playing && !_speakerPlayer.isPlaying) [_speakerPlayer play];
        double matTime = CMTimeGetSeconds(_player.currentTime);
        if (isfinite(matTime) && fabs(_speakerPlayer.currentTime - matTime) > 0.8) {
            _speakerPlayer.currentTime = MAX(0.0, matTime);
        }
        return;
    }

    NSError *err = nil;
    AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:_url error:&err];
    if (!p) { OLLog(@"speaker init fail: %@", err); return; }
    p.numberOfLoops = -1;
    p.volume = 0.95;
    if (![p play]) { OLLog(@"speaker play fail"); return; }
    _speakerPlayer = p;
    [[OLCaptureBridge shared] setAudioPassthrough:YES];
    OLLog(@"speaker playback started");
}

- (void)stopSpeakerPlayback {
    if (!_speakerPlayer) return;
    [_speakerPlayer stop];
    _speakerPlayer = nil;
    [[OLCaptureBridge shared] setAudioPassthrough:NO];
    OLLog(@"speaker stopped");
}

// 按开关状态决定是否把素材音轨解码进内存
- (void)syncAudioSource {
    OLSettings *st = [OLSettings shared];
    BOOL need = (st.replaceAudio || st.audioNoise) && st.audioEnabled && _url != nil;
    if (need) {
        [[OLMaterialAudioSource shared] loadURL:_url];
    } else {
        [[OLMaterialAudioSource shared] reset];
    }
}

- (void)stopLive {
    _live = NO;
    [self stopSpeakerPlayback];
    [self pause];
    @synchronized (self) {
        if (_lastOutput) { CFRelease(_lastOutput); _lastOutput = NULL; }
        if (_lastSourceFrame) { CFRelease(_lastSourceFrame); _lastSourceFrame = NULL; }
        _holdFrames = 0;
    }
    [[OLPreviewOverlay shared] refresh];
    OLLog(@"live stop");
}

#pragma mark - 帧处理

- (float)effectiveDisturbance {
    OLSettings *st = [OLSettings shared];
    float ds = (float)OLClamp(st.disturbanceStrength, 0, 1);
    // 真实感开启：整体扰动乘 0.45，滑块仍然单调有效（不是砍成死值）
    if (st.realism) ds *= 0.45f;
    return ds;
}

- (CVPixelBufferRef)copyProcessedFrameAtHostTime:(CFTimeInterval)hostTime
                                    cameraBuffer:(CVPixelBufferRef)cameraBuffer
                                          outPTS:(CMTime *)outPTS {
    OLSettings *st = [OLSettings shared];
    if (!_live || !st.videoEnabled || !_output || !_player) return NULL;

    @synchronized (self) {
        // 预览层和采集回调会同时要帧：同一帧（30ms 内）只渲染一次，直接复用
        if (!cameraBuffer && _lastOutput && (hostTime - _lastOutputHostTime) < 0.030) {
            if (outPTS) *outPTS = _lastPTS;
            return (CVPixelBufferRef)CFRetain(_lastOutput);
        }

        // 处理帧率封顶 24fps：多出来的采集帧直接复用上一帧，省 CPU 和内存抖动
        if (cameraBuffer && _lastOutput && (hostTime - _lastOutputHostTime) < (1.0 / 24.0)) {
            if (outPTS) *outPTS = _lastPTS;
            return (CVPixelBufferRef)CFRetain(_lastOutput);
        }

        // 重复帧（frameJitter）：把上一帧原样再顶一次
        if (st.frameJitter && _lastOutput && _holdFrames > 0) {
            _holdFrames--;
            if (outPTS) *outPTS = _lastPTS;
            return (CVPixelBufferRef)CFRetain(_lastOutput);
        }

        CMTime itemTime = [_output itemTimeForHostTime:hostTime];
        if (outPTS) *outPTS = itemTime;

        CVPixelBufferRef videoPB = NULL;
        if ([_output hasNewPixelBufferForItemTime:itemTime]) {
            videoPB = [_output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        }
        if (!videoPB) {
            // 素材帧率低于采集帧率时短暂复用上一帧，超过 250ms 就放弃替换
            if (_lastOutput && (hostTime - _lastOutputHostTime) < 0.25) {
                if (outPTS) *outPTS = _lastPTS;
                return (CVPixelBufferRef)CFRetain(_lastOutput);
            }
            return NULL;
        }

        // ---- 直通模式：尺寸对上就原样顶上，一帧都不渲染 ----
        if (OLDirectPassEnabled()) {
            const size_t vw = CVPixelBufferGetWidth(videoPB);
            const size_t vh = CVPixelBufferGetHeight(videoPB);
            const size_t cw = cameraBuffer ? CVPixelBufferGetWidth(cameraBuffer) : vw;
            const size_t ch = cameraBuffer ? CVPixelBufferGetHeight(cameraBuffer) : vh;
            if (cw == vw && ch == vh) {
                if (!_loggedDirectHit) {
                    _loggedDirectHit = YES;
                    OLLog(@"direct pass-through hit: %zux%zu", vw, vh);
                }
                _renderedTotal++;
                if (_lastOutput) CFRelease(_lastOutput);
                _lastOutput = (CVPixelBufferRef)CFRetain(videoPB);
                _lastPTS = itemTime;
                _lastOutputHostTime = hostTime;
                return videoPB;      // videoPB 本身就是 +1，直接交出去
            }
        }

        OSType fmt = cameraBuffer ? CVPixelBufferGetPixelFormatType(cameraBuffer)
                                  : [[OLCaptureBridge shared] capturePixelFormat];
        fmt = OLFallbackPixelFormat(fmt);

        size_t tw = cameraBuffer ? CVPixelBufferGetWidth(cameraBuffer) : CVPixelBufferGetWidth(videoPB);
        size_t th = cameraBuffer ? CVPixelBufferGetHeight(cameraBuffer) : CVPixelBufferGetHeight(videoPB);
        if (tw < 32 || th < 32) {
            tw = CVPixelBufferGetWidth(videoPB);
            th = CVPixelBufferGetHeight(videoPB);
        }
        if (tw < 16 || th < 16) { CFRelease(videoPB); return NULL; }

        CVPixelBufferRef result = [self renderVideo:videoPB
                                             camera:cameraBuffer
                                              width:tw
                                             height:th
                                             format:fmt];
        CFRelease(videoPB);
        if (!result) return NULL;

        _renderedTotal++;
        _fpsCounter++;
        double now = CACurrentMediaTime();
        if (now - _fpsWindowStart >= 1.0) {
            _fps = (double)_fpsCounter / (now - _fpsWindowStart);
            _fpsCounter = 0;
            _fpsWindowStart = now;
        }

        // 调度下一段重复帧
        if (st.frameJitter) {
            float ds = [self effectiveDisturbance];
            if (arc4random_uniform(1000) < (uint32_t)(50 + ds * 250)) {
                _holdFrames = 1 + (NSInteger)(ds * 2.0f);
            }
        }

        if (_lastOutput) CFRelease(_lastOutput);
        _lastOutput = (CVPixelBufferRef)CFRetain(result);
        _lastPTS = itemTime;
        _lastOutputHostTime = hostTime;
        return result;
    }
}

- (CVPixelBufferRef)renderVideo:(CVPixelBufferRef)videoPB
                         camera:(CVPixelBufferRef)cameraPB
                          width:(size_t)tw
                         height:(size_t)th
                         format:(OSType)fmt {
    const CGRect canvas = CGRectMake(0, 0, (CGFloat)tw, (CGFloat)th);
    CIImage *img = [self buildImageFromVideo:videoPB camera:cameraPB canvas:canvas];

    CVPixelBufferRef out = OLDequeuePixelBuffer(&_pool, &_poolW, &_poolH, &_poolFmt, tw, th, fmt);
    if (!out) return NULL;
    [_ci render:img toCVPixelBuffer:out bounds:canvas colorSpace:_colorSpace];
    return out;
}

// 直接渲染进调用方给的像素缓冲（摄像头那一帧），不新建任何对象
- (BOOL)renderIntoTarget:(CVPixelBufferRef)target hostTime:(CFTimeInterval)hostTime {
    OLSettings *st = [OLSettings shared];
    if (!_live || !st.videoEnabled || !_output || !_player) return NO;
    if (!target) return NO;
    [self maybeStartSpeakerPlayback];

    @synchronized (self) {
        OLSettings *st = [OLSettings shared];
        const CGFloat ratio = (CGFloat)OLClamp(st.materialRatio, 0, 1);
        // 混合模式：没勾"素材覆盖真机"、占比 < 1、且素材还没完全盖住画面
        const BOOL wantBlend = (!st.coverRealCamera && ratio < 0.995);

        CMTime itemTime = [_output itemTimeForHostTime:hostTime];
        CVPixelBufferRef videoPB = NULL;
        if ([_output hasNewPixelBufferForItemTime:itemTime]) {
            videoPB = [_output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
        }
        if (!videoPB) {
            if (_lastSourceFrame) {
                videoPB = (CVPixelBufferRef)CFRetain(_lastSourceFrame);
            } else {
                return NO;
            }
        } else {
            if (_lastSourceFrame) CFRelease(_lastSourceFrame);
            _lastSourceFrame = (CVPixelBufferRef)CFRetain(videoPB);
        }

        const CGRect canvas = CGRectMake(0, 0, CVPixelBufferGetWidth(target), CVPixelBufferGetHeight(target));
        const OSType fmt = CVPixelBufferGetPixelFormatType(target);
        const size_t tw = (size_t)canvas.size.width;
        const size_t th = (size_t)canvas.size.height;

        if (wantBlend) {
            // 先按"纯素材"算好前景（含镜像/旋转/增强）
            CIImage *fg = [self buildImageFromVideo:videoPB camera:NULL canvas:canvas];
            CFRelease(videoPB);

            // 摄像头原画面（此刻还在 target 里）读出来当背景
            CIImage *bg = [CIImage imageWithCVPixelBuffer:target];
            bg = OLFillToCanvas(bg, canvas);

            CIImage *merged;
            if (ratio <= 0.005) {
                merged = bg;
            } else {
                CIFilter *alpha = [CIFilter filterWithName:@"CIColorMatrix"];
                [alpha setValue:fg forKey:kCIInputImageKey];
                [alpha setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:ratio] forKey:@"inputAVector"];
                merged = [[alpha outputImage] imageByCompositingOverImage:bg];
            }

            // 不能直接渲染回 target（读写同一块），先画到临时缓冲再拷回去
            CVPixelBufferRef scratch = OLDequeuePixelBuffer(&_blendPool, &_blendW, &_blendH, &_blendFmt, tw, th, fmt);
            if (!scratch) return NO;
            [_ci render:merged toCVPixelBuffer:scratch bounds:canvas colorSpace:_colorSpace];
            OLCopyPixelBufferContents(scratch, target);
            CVPixelBufferRelease(scratch);
        } else {
            CIImage *img = [self buildImageFromVideo:videoPB camera:NULL canvas:canvas];
            [_ci render:img toCVPixelBuffer:target bounds:canvas colorSpace:_colorSpace];
            CFRelease(videoPB);
        }

        _renderedTotal++;
        _fpsCounter++;
        double now = CACurrentMediaTime();
        if (now - _fpsWindowStart >= 1.0) {
            _fps = (double)_fpsCounter / (now - _fpsWindowStart);
            _fpsCounter = 0;
            _fpsWindowStart = now;
        }
        _lastPTS = itemTime;
        _lastOutputHostTime = hostTime;
        return YES;
    }
}

- (CIImage *)buildImageFromVideo:(CVPixelBufferRef)videoPB
                          camera:(CVPixelBufferRef)cameraPB
                          canvas:(CGRect)canvas {
    OLSettings *st = [OLSettings shared];
    const float ds = [self effectiveDisturbance];

    CIImage *img = [CIImage imageWithCVPixelBuffer:videoPB];
    img = OLFillToCanvas(img, canvas);

    // 旋转 0/180（绕画布中心，不会把画面甩出去）
    if (st.rotation == 180) {
        img = [img imageByApplyingTransform:OLTransformRotateAboutCenter(M_PI, canvas)];
    }
    // 镜像
    if (st.mirrored) {
        img = [img imageByApplyingTransform:OLTransformScaleAboutCenter(-1, 1, canvas)];
    }

    // 随机平滑位移抖动（一阶低通，避免生硬跳动）
    if (st.jitterStrength > 0.01f) {
        CGFloat amp = (canvas.size.height / 720.0) * 9.0 * st.jitterStrength * (0.55 + ds);
        CGFloat dx = OLRand11() * amp;
        CGFloat dy = OLRand11() * amp;
        _jitter.x = _jitter.x * 0.74 + dx * 0.26;
        _jitter.y = _jitter.y * 0.74 + dy * 0.26;
        img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(_jitter.x, _jitter.y)];
    }
    img = [img imageByCroppingToRect:canvas];

    // 增强链
    img = [self applyEnhancementsToImage:img canvas:canvas ds:ds];

    // 占比混合 / 纯素材
    CGFloat ratio = (CGFloat)OLClamp(st.materialRatio, 0, 1);
    if (!st.coverRealCamera && cameraPB && ratio < 0.995) {
        CIImage *cam = [CIImage imageWithCVPixelBuffer:cameraPB];
        cam = OLFillToCanvas(cam, canvas);
        if (ratio <= 0.005) {
            img = cam;                               // 0% = 完全真机
        } else {
            CIFilter *alpha = [CIFilter filterWithName:@"CIColorMatrix"];
            [alpha setValue:img forKey:kCIInputImageKey];
            [alpha setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:ratio] forKey:@"inputAVector"];
            img = [[alpha outputImage] imageByCompositingOverImage:cam];
        }
    }
    return img;
}

- (CIImage *)applyEnhancementsToImage:(CIImage *)img canvas:(CGRect)canvas ds:(float)ds {
    OLSettings *st = [OLSettings shared];
    const double now = CACurrentMediaTime();

    // ---- 随机虚焦：半径做平滑随机游走，偶发轻微失焦 ----
    if (st.randomBlur) {
        if (now >= _nextBlurTime) {
            _blurTarget = OLRand01();
            _nextBlurTime = now + 0.55 + OLRand01() * 1.6;
        }
        _blurCurrent = _blurCurrent * 0.84 + _blurTarget * 0.16;
        CGFloat radius = (0.6 + _blurCurrent * (1.8 + 4.2 * ds)) * (canvas.size.height / 720.0 + 0.35);
        if (radius > 0.3) {
            CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
            [blur setValue:img forKey:kCIInputImageKey];
            [blur setValue:@(radius) forKey:kCIInputRadiusKey];
            img = [[blur outputImage] imageByCroppingToRect:canvas];
        }
    }

    // ---- 光线漂移：双频正弦曝光 + 轻微色温 ----
    if (st.lightDrift) {
        double ev = 0.10 * ds * (sin(now * 0.55) + 0.5 * sin(now * 1.73 + 1.1));
        CIFilter *exposure = [CIFilter filterWithName:@"CIExposureAdjust"];
        [exposure setValue:img forKey:kCIInputImageKey];
        [exposure setValue:@(ev) forKey:kCIInputEVKey];
        img = [exposure outputImage];

        double drift = 0.02 * ds * sin(now * 0.31 + 0.6);
        CIFilter *temp = [CIFilter filterWithName:@"CITemperatureAndTint"];
        [temp setValue:img forKey:kCIInputImageKey];
        [temp setValue:[CIVector vectorWithX:6500 Y:0] forKey:@"inputNeutral"];
        [temp setValue:[CIVector vectorWithX:6500 + drift * 4000 Y:0] forKey:@"inputTargetNeutral"];
        if (temp.outputImage) img = temp.outputImage;
    }

    // ---- 去重扰动：微缩放 + 色相漂移 + 逐帧细噪，专门打断逐帧哈希 ----
    if (st.deWeight) {
        CGFloat s = 1.0 + 0.0028 * ds * OLRand11();
        img = [img imageByApplyingTransform:OLTransformScaleAboutCenter(s, s, canvas)];
        img = [img imageByCroppingToRect:canvas];

        CIFilter *hue = [CIFilter filterWithName:@"CIHueAdjust"];
        [hue setValue:img forKey:kCIInputImageKey];
        [hue setValue:@(OLRand11() * (0.9 * ds) * M_PI / 180.0) forKey:kCIInputAngleKey];
        img = [hue outputImage];

        CIFilter *noise = [CIFilter filterWithName:@"CIRandomGenerator"];
        CIImage *raw = [[noise outputImage] imageByCroppingToRect:CGRectMake(0, 0, 512, 512)];
        raw = [raw imageByApplyingTransform:CGAffineTransformMakeScale(canvas.size.width / 512.0,
                                                                       canvas.size.height / 512.0)];
        CIFilter *dim = [CIFilter filterWithName:@"CIColorMatrix"];
        [dim setValue:raw forKey:kCIInputImageKey];
        CGFloat amp = 0.010 + 0.030 * ds;
        [dim setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:amp] forKey:@"inputAVector"];
        [dim setValue:[CIVector vectorWithX:0.5 Y:0.5 Z:0.5 W:0] forKey:@"inputBiasVector"];
        img = [[dim outputImage] imageByCompositingOverImage:img];
    }

    // ---- 镜头脏点：缓慢漂移的半透明油渍 ----
    if (st.lensDust && _dustImage) {
        _dustPhase += 0.006 + 0.01 * ds;
        CGFloat drift = (CGFloat)sin(_dustPhase) * canvas.size.width * 0.02;
        CIImage *dust = [_dustImage imageByApplyingTransform:
                         CGAffineTransformMakeScale(canvas.size.width / 512.0,
                                                    canvas.size.height / 512.0)];
        dust = [dust imageByApplyingTransform:CGAffineTransformMakeTranslation(drift, -drift * 0.7)];
        CIFilter *dim = [CIFilter filterWithName:@"CIColorMatrix"];
        [dim setValue:dust forKey:kCIInputImageKey];
        [dim setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:(0.25 + 0.55 * ds)] forKey:@"inputAVector"];
        img = [[dim outputImage] imageByCompositingOverImage:img];
    }

    return img;
}

#pragma mark - 缩略图

- (UIImage *)thumbnailWithSize:(CGSize)size {
    if (!_url) return _thumb;
    AVAsset *asset = [AVAsset assetWithURL:_url];
    AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    gen.appliesPreferredTrackTransform = YES;
    gen.maximumSize = size;
    NSError *error = nil;
    CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds(0.3, 600)
                                actualTime:NULL
                                     error:&error];
    if (!cg) {
        OLLog(@"thumbnail failed: %@", error);
        return _thumb;
    }
    UIImage *image = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    _thumb = image;
    return image;
}

@end
