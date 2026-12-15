//
//  OLMaterialAudioSource.m
//  xixi
//
//  流式音频源（边播边解）：
//    不再把整条音轨解码进内存，只保留"当前位置前后约 20 秒"的窗口。
//    解码器用 AVAssetReader 顺序读；需要向后跳（循环回到开头）时重建 reader。
//    对外接口不变：fillSampleBuffer（AVCaptureAudioDataOutput 链路）
//                  fillPCMBuffer（AVAudioEngine tap 链路）
//

#import "OLMaterialAudioSource.h"
#import "OLMaterialProcessor.h"
#import "OLCommon.h"
#import <stdatomic.h>
#import <math.h>
#import <unistd.h>

static const double kOLWindowSeconds    = 20.0;   // 内存窗口长度
static const double kOLPrefetchSeconds  = 2.0;    // 需求之外的预取余量
static const double kOLBgPrefetchAhead  = 8.0;    // 后台预取：比播放位置提前多少秒解码好

@interface OLMaterialAudioSource () {
    NSLock *_lock;

    NSURL *_url;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_readerOut;

    double _sr;                 // 源采样率
    UInt32 _ch;                 // 源声道数
    double _totalFrames;        // 探测到的总帧数（0 = 未知）
    BOOL _eof;

    NSMutableData *_win;        // float32 交织窗口
    double _winStart;           // 窗口起始帧（绝对帧号）
    BOOL _prepared;

    uint32_t _noiseSeed;
    float _noiseLP;

    // 时间平滑：抹平 currentTime 的量化跳格，消除取样点不连续导致的咔哒
    double _smoothSeconds;
    BOOL _smoothValid;
    BOOL _smoothPaused;

    // 后台预取：把解码从出声线程挪走，消除爆音。仅用 NSLock + 普通串行队列，
    // 不引入 __thread / os_unfair_lock / 双缓冲等挑环境的写法。
    dispatch_queue_t _prefetchQueue;
    atomic_uint _prefetchGen;      // 代次：换素材时让旧的预取循环退出
    BOOL _prefetchRunning;
}
- (void)startPrefetch;
- (void)prefetchLoop:(unsigned)gen;
- (double)smoothMaterialSeconds:(double)raw paused:(BOOL)paused;
@end

@implementation OLMaterialAudioSource

+ (instancetype)shared {
    static OLMaterialAudioSource *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLMaterialAudioSource new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _win = [NSMutableData data];
        _noiseSeed = 0x9E3779B9u;
        _sr = 44100.0;
        _ch = 2;
        _prefetchQueue = dispatch_queue_create("ol.audio.prefetch", DISPATCH_QUEUE_SERIAL);
        atomic_init(&_prefetchGen, 0);
        _prefetchRunning = NO;
        _smoothValid = NO;
        _smoothPaused = YES;
    }
    return self;
}

// 时间平滑：currentTime 是跳格更新（约 30ms 一跳），直接拿来取样会让相邻帧
// 取样位置忽停忽跳 → 咔哒。这里用单调推进的平滑值：
//  - 播放推进：平滑值朝 raw 缓慢跟进（alpha），把"跳格"摊成斜坡；
//  - 若 raw 倒退或大幅跳变（换素材/循环）：立即重置，避免长时间错位；
//  - paused（未开播）：重置平滑，下次开播从当前位置重新开始。
// 多次调用只是重复收敛，不会累加跑偏（幂等），故多条链路共用也安全。
- (double)smoothMaterialSeconds:(double)raw paused:(BOOL)paused {
    [_lock lock];
    double out;
    if (paused || !isfinite(raw)) {
        _smoothValid = NO;
        out = isfinite(raw) ? raw : 0.0;
    } else if (!_smoothValid || raw < _smoothSeconds - 0.25 || raw > _smoothSeconds + 0.5) {
        // 首次 / 明显倒退 / 向前跳变太大：重置到 raw
        _smoothSeconds = raw;
        _smoothValid = YES;
        out = raw;
    } else {
        // 单调平滑跟进：只前进、每帧只追一小步，抹平跳格
        const double alpha = 0.35;
        _smoothSeconds += (raw - _smoothSeconds) * alpha;
        if (_smoothSeconds > raw) _smoothSeconds = raw;   // 不超前于真实时间
        out = _smoothSeconds;
    }
    _smoothPaused = paused;
    [_lock unlock];
    return out;
}

- (BOOL)isReady {
    [_lock lock];
    BOOL r = _prepared;
    [_lock unlock];
    return r;
}

- (double)sourceSampleRate { [_lock lock]; double v = _sr; [_lock unlock]; return v; }
- (NSUInteger)sourceFrameCount { [_lock lock]; NSUInteger v = (NSUInteger)_totalFrames; [_lock unlock]; return v; }
- (NSUInteger)sourceChannels { [_lock lock]; UInt32 v = _ch; [_lock unlock]; return v; }

- (void)reset {
    // 让旧的后台预取循环退出（换代次），并标记暂停
    atomic_fetch_add(&_prefetchGen, 1);
    [_lock lock];
    _prefetchRunning = NO;
    [self closeReaderLocked];
    _prepared = NO;
    _url = nil;
    _totalFrames = 0;
    _eof = NO;
    [_win setLength:0];
    _winStart = 0;
    [_lock unlock];
}

- (void)loadURL:(NSURL *)url {
    [_lock lock];
    [self closeReaderLocked];
    _url = url;
    _prepared = NO;
    _totalFrames = 0;
    _eof = NO;
    [_win setLength:0];
    _winStart = 0;
    [_lock unlock];

    if (!url) return;

    // 只探测轨道信息（采样率/声道），不解码
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) {
        OLLog(@"audio: no audio track");
        return;
    }
    AVAssetTrack *track = tracks.firstObject;
    double rate = 44100.0;
    UInt32 ch = 2;
    NSArray *descs = track.formatDescriptions;
    if (descs.count) {
        const AudioStreamBasicDescription *asbd =
            CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMFormatDescriptionRef)descs.firstObject);
        if (asbd) {
            if (asbd->mSampleRate > 0) rate = asbd->mSampleRate;
            if (asbd->mChannelsPerFrame > 0) ch = MIN(asbd->mChannelsPerFrame, 2);
        }
    }

    [_lock lock];
    _sr = rate;
    _ch = ch;
    _prepared = YES;
    [_lock unlock];
    OLLog(@"audio stream ready: %.0fHz ch=%u (bg prefetch)", rate, (unsigned)ch);

    // 关键：启动后台预取，把解码从出声线程挪走（消爆音的核心，只此一处新增）
    [self startPrefetch];
}

#pragma mark - 后台预取（消爆音：解码不在出声线程做）

// 周期性把窗口向前解码到「播放位置 + kOLBgPrefetchAhead 秒」。
// 出声回调到来时窗口已备好，ensureWindowCoversFrame 里的 while 循环基本不执行 → 不做解码。
- (void)startPrefetch {
    unsigned gen = atomic_load(&_prefetchGen);
    [_lock lock];
    _prefetchRunning = YES;
    [_lock unlock];

    __weak OLMaterialAudioSource *weakSelf = self;
    dispatch_async(_prefetchQueue, ^{
        [weakSelf prefetchLoop:gen];
    });
}

- (void)prefetchLoop:(unsigned)gen {
    while (gen == atomic_load(&_prefetchGen)) {
        @autoreleasepool {
            [_lock lock];
            BOOL running = _prefetchRunning;
            [_lock unlock];
            if (!running) break;

            // 素材当前播放时间（后台线程读 AVPlayer 是安全的）
            double mat = CMTimeGetSeconds([[OLMaterialProcessor shared] currentTime]);
            if (isfinite(mat) && mat >= 0) {
                double needStart = mat * _sr;
                double needFrames = kOLBgPrefetchAhead * _sr;
                // 预取时若窗口不够，会在本后台线程完成解码；出声线程只读现成窗口
                [self ensureWindowCoversFrame:needStart frames:needFrames];
            }
        }
        usleep(80000);   // 80ms 一次，CPU 开销很小
    }
    OLLog(@"audio prefetch loop exit (gen=%u)", gen);
}

#pragma mark - AVAssetReader 管理

- (void)closeReaderLocked {
    if (_reader) { [_reader cancelReading]; _reader = nil; }
    _readerOut = nil;
}

- (BOOL)openReaderFromFrameLocked:(double)startFrame {
    [self closeReaderLocked];
    if (!_url) return NO;

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:_url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) return NO;
    AVAssetTrack *track = tracks.firstObject;

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
        AVNumberOfChannelsKey: @(_ch),
        AVSampleRateKey: @(_sr),
    };

    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) { OLLog(@"audio reader fail: %@", err); return NO; }

    if (startFrame > 1.0) {
        CMTime start = CMTimeMakeWithSeconds(startFrame / _sr, 600);
        reader.timeRange = CMTimeRangeMake(start, kCMTimePositiveInfinity);
    }

    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out]) return NO;
    [reader addOutput:out];
    if (![reader startReading]) { OLLog(@"audio reader start fail: %@", reader.error); return NO; }

    _reader = reader;
    _readerOut = out;
    _eof = NO;
    return YES;
}

- (void)appendLocked:(CMBlockBufferRef)block length:(size_t)len {
    if (!len) return;
    void *tmp = malloc(len);
    if (!tmp) return;
    if (CMBlockBufferCopyDataBytes(block, 0, len, tmp) == kCMBlockBufferNoErr) {
        [_win appendBytes:tmp length:len];
    }
    free(tmp);
}

- (BOOL)ensureWindowCoversFrame:(double)needStart frames:(double)needFrames {
    [_lock lock];

    if (!_prepared || !_url) { [_lock unlock]; return NO; }

    // 需要往回跳（循环回到开头）：重建 reader
    if (needStart + 1.0 < _winStart) {
        if (![self openReaderFromFrameLocked:needStart]) { [_lock unlock]; return NO; }
        [_win setLength:0];
        _winStart = needStart;
    }

    const double needEnd = needStart + needFrames + kOLPrefetchSeconds * _sr;
    BOOL ok = YES;

    while (_winStart + (_win.length / sizeof(float) / _ch) < needEnd) {
        if (!_readerOut && ![self openReaderFromFrameLocked:_winStart + (_win.length / sizeof(float) / _ch)]) { ok = NO; break; }
        if (_eof) { ok = NO; break; }

        CMSampleBufferRef sb = [_readerOut copyNextSampleBuffer];
        if (!sb) { _eof = YES; ok = NO; break; }

        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
        if (block) {
            size_t len = CMBlockBufferGetDataLength(block);
            // 只接受完整帧
            len -= len % (sizeof(float) * _ch);
            [self appendLocked:block length:len];
        }
        CFRelease(sb);
    }

    // 窗口过大：丢弃前面已经用不到的部分
    const double totalFrames = _win.length / sizeof(float) / _ch;
    const double keepFrom = needStart - 0.5 * _sr;
    if (totalFrames > kOLWindowSeconds * _sr && keepFrom > _winStart) {
        const double dropFrames = keepFrom - _winStart;
        const NSUInteger dropBytes = (NSUInteger)dropFrames * _ch * sizeof(float);
        if (dropBytes < _win.length) {
            [_win replaceBytesInRange:NSMakeRange(0, dropBytes) withBytes:NULL length:0];
            _winStart += dropFrames;
        }
    }

    [_lock unlock];
    return ok || (_win.length > 0);
}

#pragma mark - 采样

- (float)sampleAtFrameLocked:(double)absFrame channel:(UInt32)c {
    const double totalFrames = _win.length / sizeof(float) / _ch;
    if (totalFrames <= 0) return 0.0f;

    double rel = absFrame - _winStart;
    if (rel < 0) rel = 0;
    if (rel > totalFrames - 2) rel = totalFrames - 2;
    if (rel < 0) return 0.0f;

    const float *src = (const float *)_win.bytes;
    const NSUInteger i0 = (NSUInteger)rel;
    const double frac = rel - (double)i0;
    const UInt32 sc = (_ch > 0) ? MIN(c, _ch - 1) : 0;
    const float a = src[i0 * _ch + sc];
    const float b = src[(i0 + 1) * _ch + sc];
    return a + (b - a) * (float)frac;
}

- (float)nextNoiseWithSeed:(uint32_t *)seed lp:(float *)lp {
    *seed = (*seed * 1664525u) + 1013904223u;
    float white = ((float)((*seed >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    *lp = (*lp * 0.88f) + (white * 0.12f);
    return *lp;
}

#pragma mark - AVAudioPCMBuffer（AVAudioEngine tap）

- (BOOL)fillPCMBuffer:(AVAudioPCMBuffer *)buffer
         materialTime:(CMTime)materialTime
              delayMs:(NSInteger)delayMs
          noiseAmount:(float)noiseAmount {
    if (!buffer || buffer.frameLength == 0) return NO;

    AVAudioFormat *fmt = buffer.format;
    const double outRate = fmt.sampleRate;
    const UInt32 outCh = (UInt32)fmt.channelCount;
    if (outRate <= 0 || outCh == 0) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    BOOL paused = ![[OLMaterialProcessor shared] isLive];
    seconds = [self smoothMaterialSeconds:seconds paused:paused];
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    [_lock lock];
    const double sr = _sr;
    [_lock unlock];

    const double startFrame = seconds * sr;
    const double needFrames = (double)buffer.frameLength * (sr / outRate) + 2.0;
    if (![self ensureWindowCoversFrame:startFrame frames:needFrames]) return NO;

    const BOOL isFloat = (fmt.commonFormat == AVAudioPCMFormatFloat32);
    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;

    [_lock lock];
    uint32_t seed = _noiseSeed;
    float lp = _noiseLP;
    const double step = sr / outRate;

    for (UInt32 c = 0; c < outCh; c++) {
        if (isFloat) {
            float *dst = buffer.floatChannelData ? buffer.floatChannelData[c] : NULL;
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                float v = [self sampleAtFrameLocked:startFrame + i * step channel:c];
                if (noiseAmt > 0.0f) v += noiseAmt * [self nextNoiseWithSeed:&seed lp:&lp];
                dst[i] = OLClamp(v, -1.0f, 1.0f);
            }
        } else if (buffer.int16ChannelData) {
            int16_t *dst = buffer.int16ChannelData[c];
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                float v = [self sampleAtFrameLocked:startFrame + i * step channel:c];
                if (noiseAmt > 0.0f) v += noiseAmt * [self nextNoiseWithSeed:&seed lp:&lp];
                dst[i] = (int16_t)lrintf(OLClamp(v, -1.0f, 1.0f) * 32767.0f);
            }
        }
    }
    _noiseSeed = seed;
    _noiseLP = lp;
    [_lock unlock];
    return YES;
}

#pragma mark - CMSampleBuffer（AVCaptureAudioDataOutput）

- (BOOL)fillSampleBuffer:(CMSampleBufferRef)original
            materialTime:(CMTime)materialTime
               delayMs:(NSInteger)delayMs
             noiseAmount:(float)noiseAmount
               outBuffer:(CMSampleBufferRef *)outBuffer {
    if (!original || !outBuffer) return NO;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(original);
    if (!fmt || CMFormatDescriptionGetMediaType(fmt) != kCMMediaType_Audio) return NO;
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription((CMAudioFormatDescriptionRef)fmt);
    if (!asbd || asbd->mBitsPerChannel == 0 || asbd->mSampleRate <= 0) return NO;

    CMItemCount frames = CMSampleBufferGetNumSamples(original);
    if (frames <= 0) return NO;

    const BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 outCh = asbd->mChannelsPerFrame ? asbd->mChannelsPerFrame : 1;
    const UInt32 bytesPerSample = asbd->mBitsPerChannel / 8;
    if (bytesPerSample != 2 && bytesPerSample != 4) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    BOOL paused = ![[OLMaterialProcessor shared] isLive];
    seconds = [self smoothMaterialSeconds:seconds paused:paused];
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    [_lock lock];
    const double sr = _sr;
    [_lock unlock];

    const double startFrame = seconds * sr;
    const double needFrames = (double)frames * (sr / asbd->mSampleRate) + 2.0;
    if (![self ensureWindowCoversFrame:startFrame frames:needFrames]) return NO;

    const size_t frameBytes = (size_t)frames * bytesPerSample;
    const size_t totalBytes = frameBytes * outCh;
    uint8_t *dst = (uint8_t *)calloc(1, totalBytes);
    if (!dst) return NO;

    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;
    const double step = sr / asbd->mSampleRate;

    [_lock lock];
    uint32_t seed = _noiseSeed;
    float lp = _noiseLP;

    for (UInt32 c = 0; c < outCh; c++) {
        uint8_t *base = nonInterleaved ? (dst + (size_t)c * frameBytes) : dst;
        for (CMItemCount i = 0; i < frames; i++) {
            float v = [self sampleAtFrameLocked:startFrame + i * step channel:c];
            if (noiseAmt > 0.0f) v += noiseAmt * [self nextNoiseWithSeed:&seed lp:&lp];
            v = OLClamp(v, -1.0f, 1.0f);
            const size_t offset = nonInterleaved ? ((size_t)i * bytesPerSample)
                                                 : (((size_t)i * outCh + c) * bytesPerSample);
            if (isFloat) {
                *(float *)(base + offset) = v;
            } else {
                *(int16_t *)(base + offset) = (int16_t)lrintf(v * 32767.0f);
            }
        }
    }
    _noiseSeed = seed;
    _noiseLP = lp;
    [_lock unlock];

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, totalBytes,
                                                     kCFAllocatorDefault, NULL, 0, totalBytes,
                                                     kCMBlockBufferAssureMemoryNowFlag, &block);
    if (st != kCMBlockBufferNoErr || !block) { free(dst); return NO; }
    CMBlockBufferReplaceDataBytes(dst, block, 0, totalBytes);
    free(dst);

    CMSampleTimingInfo timing = {kCMTimeInvalid, kCMTimeInvalid, kCMTimeInvalid};
    CMSampleBufferGetSampleTimingInfo(original, 0, &timing);
    if (!CMTIME_IS_VALID(timing.presentationTimeStamp)) {
        timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(original);
    }
    if (!CMTIME_IS_VALID(timing.duration)) {
        timing.duration = CMTimeMake((int64_t)frames, (int32_t)asbd->mSampleRate);
    }

    CMSampleBufferRef out = NULL;
    st = CMSampleBufferCreate(kCFAllocatorDefault, block, true, NULL, NULL, fmt,
                              (CMItemCount)frames, 1, &timing, 0, NULL, &out);
    CFRelease(block);
    if (st != noErr || !out) return NO;

    *outBuffer = out;
    return YES;
}

#pragma mark - AudioBufferList（裸 AudioUnitRender dayu 式底层注入）

- (BOOL)fillAudioBufferList:(AudioBufferList *)ioData
                       asbd:(const AudioStreamBasicDescription *)asbd
               materialTime:(CMTime)materialTime
                    delayMs:(NSInteger)delayMs
                noiseAmount:(float)noiseAmount {
    if (!ioData || !asbd) return NO;

    const double outRate = asbd->mSampleRate;
    const UInt32 outCh = asbd->mChannelsPerFrame ? asbd->mChannelsPerFrame : 1;
    const UInt32 bytesPerSample = asbd->mBitsPerChannel / 8;
    if (outRate <= 0 || (bytesPerSample != 2 && bytesPerSample != 4)) return NO;

    const BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;

    // 从 buffer 的实际字节数推出帧数（AudioUnitRender 之前系统已填好 mDataByteSize）
    UInt32 frames = 0;
    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        UInt32 bch = nonInterleaved ? 1 : outCh;
        if (bch == 0) bch = 1;
        UInt32 f = ioData->mBuffers[b].mDataByteSize / (bch * bytesPerSample);
        if (f > frames) frames = f;
    }
    if (frames == 0) {
        // 某些 unit 在 render 前 mDataByteSize 为容量，若仍为 0 则放弃
        return NO;
    }

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    BOOL paused = ![[OLMaterialProcessor shared] isLive];
    seconds = [self smoothMaterialSeconds:seconds paused:paused];
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    [_lock lock];
    const double sr = _sr;
    [_lock unlock];

    const double startFrame = seconds * sr;
    const double needFrames = (double)frames * (sr / outRate) + 2.0;
    if (![self ensureWindowCoversFrame:startFrame frames:needFrames]) return NO;

    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;
    const double step = sr / outRate;

    [_lock lock];
    uint32_t seed = _noiseSeed;
    float lp = _noiseLP;

    for (UInt32 c = 0; c < outCh; c++) {
        // 非交织：第 c 个声道在第 c 个 buffer；交织：所有声道在 buffer 0
        UInt32 bufIndex = nonInterleaved ? c : 0;
        if (bufIndex >= ioData->mNumberBuffers) break;
        uint8_t *base = (uint8_t *)ioData->mBuffers[bufIndex].mData;
        if (!base) continue;
        UInt32 bch = nonInterleaved ? 1 : outCh;
        UInt32 cap = ioData->mBuffers[bufIndex].mDataByteSize / (bch * bytesPerSample);
        UInt32 n = MIN(frames, cap);

        for (UInt32 i = 0; i < n; i++) {
            float v = [self sampleAtFrameLocked:startFrame + i * step channel:c];
            if (noiseAmt > 0.0f) v += noiseAmt * [self nextNoiseWithSeed:&seed lp:&lp];
            v = OLClamp(v, -1.0f, 1.0f);
            size_t offset = nonInterleaved ? ((size_t)i * bytesPerSample)
                                           : (((size_t)i * outCh + c) * bytesPerSample);
            if (isFloat) {
                *(float *)(base + offset) = v;
            } else {
                *(int16_t *)(base + offset) = (int16_t)lrintf(v * 32767.0f);
            }
        }
    }
    _noiseSeed = seed;
    _noiseLP = lp;
    [_lock unlock];
    return YES;
}

@end
