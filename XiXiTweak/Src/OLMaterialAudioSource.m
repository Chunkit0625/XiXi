//
//  OLMaterialAudioSource.m
//  xixi
//
//  Dayu 式音频源：后台提前解码 + RT 线程只读快照（RT-safe）
//
//  - 后台串行队列按「素材当前时间 currentTime」顺序解码，只保留当前位置
//    前后约 10 秒的滑动窗口，内存恒定，不 OOM，也不限制素材时长。
//  - 取样位置 = currentTime - delay，严格跟随视频 → 任意时长音画同步。
//  - 发布用双不可变快照 + 原子索引切换：音频回调（AudioUnitRender / tap /
//    AVCapture）只取现成快照做只读采样，零解码、零分配 → 消除爆音。
//
//  稳定性说明（相对上一版）：
//  - 不使用 __thread 线程私有变量：注入型 dylib 的 TLS 段在部分加载方式下
//    未初始化，音频回调首次访问会直接闪退。噪声改为无状态确定性函数。
//  - 不使用 os_unfair_lock：换回 NSLock（已验证可正常加载），且只在快照
//    切换的几条指令期间持有，不包围解码。
//

#import "OLMaterialAudioSource.h"
#import "OLMaterialProcessor.h"
#import "OLCommon.h"
#import <stdatomic.h>
#import <math.h>

static const double kOLPrerollSeconds     = 2.0;    // 当前位置之前保留
static const double kOLLookaheadSeconds   = 8.0;    // 当前位置之后预取
static const double kOLDecodeBatchSeconds = 1.0;    // 每次后台多解一点，减少解码次数

#pragma mark - 不可变 PCM 快照 + 纯 C 采样（全部 RT-safe）

typedef struct {
    const float *samples;    // 指向不可变 NSData.bytes
    size_t       frames;     // 快照帧数
    double       sr;         // 源采样率
    UInt32       ch;         // 声道数
    double       startFrame; // 快照首帧的绝对帧号
} OLPcmData;

// 采样：相对绝对帧号做线性插值，纯只读、无锁、无分配
static inline float OLSampleAtFrame(const OLPcmData *pcm, double absFrame, UInt32 c) {
    const size_t frames = pcm->frames;
    if (frames < 2) return 0.0f;
    double rel = absFrame - pcm->startFrame;
    if (rel < 0) rel = 0;
    if (rel > (double)frames - 2.0) rel = (double)frames - 2.0;
    const size_t i0 = (size_t)rel;
    const float frac = (float)(rel - (double)i0);
    const UInt32 sc = (pcm->ch > 0) ? MIN(c, pcm->ch - 1) : 0;
    const float *src = pcm->samples;
    const float a = src[i0 * pcm->ch + sc];
    const float b = src[(i0 + 1) * pcm->ch + sc];
    return a + (b - a) * frac;
}

// 无状态伪随机（基于绝对帧号 hash），相邻帧做平均近似低通。
// 彻底无可变状态、无锁、无 TLS，RT 线程安全；噪声默认关闭，收益无关紧要。
static inline float OLNoiseAtFrame(double absFrame) {
    uint64_t x = (uint64_t)(int64_t)absFrame;
    x ^= x >> 12; x *= 0x9E3779B97F4A7C15ULL; x ^= x >> 25;
    float w0 = ((float)((x >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    uint64_t y = (uint64_t)(int64_t)(absFrame - 1.0);
    y ^= y >> 12; y *= 0x9E3779B97F4A7C15ULL; y ^= y >> 25;
    float w1 = ((float)((y >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    return (w0 + w1) * 0.5f;
}

@interface OLMaterialAudioSource () {
    NSLock *_lock;              // 只保护快照槽位切换；持有时间仅几条指令
    NSData *_slots[2];          // 两个不可变 PCM 快照，双缓冲
    double _slotStart[2];
    double _slotSr[2];
    UInt32 _slotCh[2];
    atomic_int _active;         // RT 读这个槽位；后台写另一个
    atomic_bool _prepared;
    atomic_uint _generation;    // 素材代次，防止旧后台循环污染新素材

    double _sr;                 // 当前素材采样率（loadURL 设置）
    UInt32 _ch;
    dispatch_queue_t _decodeQueue;
}
- (NSData *)snapshotData:(OLPcmData *)out;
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
        atomic_init(&_active, 0);
        atomic_init(&_prepared, false);
        atomic_init(&_generation, 0);
        _decodeQueue = dispatch_queue_create("ol.audio.decode", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - 状态（RT-safe 原子读）

- (BOOL)isReady { return atomic_load(&_prepared); }

- (double)sourceSampleRate {
    [_lock lock]; double v = _slotSr[atomic_load(&_active)]; [_lock unlock];
    return (v > 0) ? v : _sr;
}
- (NSUInteger)sourceFrameCount {
    [_lock lock];
    int idx = atomic_load(&_active);
    NSData *d = _slots[idx];
    UInt32 ch = _slotCh[idx];
    NSUInteger v = (d && ch) ? (NSUInteger)(d.length / (sizeof(float) * ch)) : 0;
    [_lock unlock];
    return v;
}
- (NSUInteger)sourceChannels {
    [_lock lock]; UInt32 v = _slotCh[atomic_load(&_active)]; [_lock unlock];
    return (v > 0) ? (NSUInteger)v : (NSUInteger)_ch;
}

// 取不可变快照：锁内只读字段 + ARC retain（极短）；返回强引用给调用方，
// 保证整个采样期间 bytes 有效（后台替换槽位也不会释放它）。
- (NSData *)snapshotData:(OLPcmData *)out {
    if (!out) return nil;
    [_lock lock];
    int idx = atomic_load(&_active);
    NSData *d = _slots[idx];                 // strong，ARC retain
    if (d && d.length >= sizeof(float) * 4 && _slotCh[idx] > 0) {
        out->samples    = (const float *)d.bytes;
        out->ch         = _slotCh[idx];
        out->sr         = _slotSr[idx];
        out->startFrame = _slotStart[idx];
        out->frames     = d.length / (sizeof(float) * out->ch);
    } else {
        out->samples = NULL;
        out->frames = 0;
        out->ch = 0;
        out->sr = 0;
        out->startFrame = 0;
    }
    [_lock unlock];
    return (out->frames > 1) ? d : nil;
}

- (void)reset {
    atomic_fetch_add(&_generation, 1);
    [_lock lock];
    _slots[0] = nil;
    _slots[1] = nil;
    atomic_store(&_active, 0);
    atomic_store(&_prepared, false);
    [_lock unlock];
}

- (void)loadURL:(NSURL *)url {
    [self reset];
    if (!url) return;

    // 同步探测轨道格式（快），确定 sr/ch
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) { OLLog(@"audio: no audio track"); return; }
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
    _sr = rate;
    _ch = ch;
    OLLog(@"audio stream ready: %.0fHz ch=%u (stream decode)", rate, (unsigned)ch);

    unsigned gen = atomic_load(&_generation);
    __weak OLMaterialAudioSource *weakSelf = self;
    dispatch_async(_decodeQueue, ^{
        [weakSelf streamLoop:url generation:gen ch:ch sr:rate];
    });
}

#pragma mark - 后台流式解码（非 RT 线程）

- (BOOL)openReaderAtFrame:(double)frame
                      url:(NSURL *)url
                       sr:(double)sr
                       ch:(UInt32)ch
                   reader:(AVAssetReader **)outReader
                   output:(AVAssetReaderTrackOutput **)outOutput {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) return NO;
    AVAssetTrack *track = tracks.firstObject;

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
        AVNumberOfChannelsKey: @(ch),
        AVSampleRateKey: @(sr),
    };

    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) { OLLog(@"audio reader fail: %@", err); return NO; }
    if (frame > 0.5) {
        reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(frame / sr, 600), kCMTimePositiveInfinity);
    }
    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out] || ![reader startReading]) {
        OLLog(@"audio reader start fail: %@", reader.error);
        return NO;
    }
    *outReader = reader;
    *outOutput = out;
    return YES;
}

- (void)publishBuild:(NSData *)build start:(double)start sr:(double)sr ch:(UInt32)ch {
    [_lock lock];
    int next = atomic_load(&_active) ^ 1;
    _slots[next] = build;            // 不可变快照，ARC 持有
    _slotStart[next] = start;
    _slotSr[next] = sr;
    _slotCh[next] = ch;
    atomic_store(&_active, next);
    atomic_store(&_prepared, true);
    [_lock unlock];
}

- (void)streamLoop:(NSURL *)url generation:(unsigned)gen ch:(UInt32)ch sr:(double)sr {
    AVAssetReader *reader = nil;
    AVAssetReaderTrackOutput *out = nil;
    NSMutableData *build = [NSMutableData data];
    double buildStart = 0.0;    // 绝对帧号
    double buildEnd = 0.0;
    BOOL published = NO;

    while (atomic_load(&_generation) == gen) {
        @autoreleasepool {
            // 素材当前时间（非 RT 线程，读 AVPlayer 安全）
            double mat = CMTimeGetSeconds([[OLMaterialProcessor shared] currentTime]);
            if (!isfinite(mat) || mat < 0) mat = 0;

            double needStart = (mat - kOLPrerollSeconds) * sr;
            if (needStart < 0) needStart = 0;
            double needEnd = (mat + kOLLookaheadSeconds) * sr;

            // 是否需要重建 reader（首次 / 往回跳 / 循环 / 跳太远）
            BOOL needReset = (reader == nil) ||
                             (needStart < buildStart + 0.2 * sr) ||
                             (needStart > buildEnd + 1.0 * sr);
            if (needReset) {
                AVAssetReader *nr = nil; AVAssetReaderTrackOutput *no = nil;
                if (![self openReaderAtFrame:needStart / sr url:url sr:sr ch:ch reader:&nr output:&no]) {
                    if (reader) { [reader cancelReading]; reader = nil; out = nil; }
                    usleep(100000);
                    continue;
                }
                if (reader) [reader cancelReading];
                reader = nr;
                out = no;
                buildStart = needStart;
                buildEnd = needStart;
                [build setLength:0];
                published = NO;
            }

            // 顺序解码到 needEnd + batch
            double target = needEnd + kOLDecodeBatchSeconds * sr;
            BOOL appended = NO;
            while (buildEnd < target) {
                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                if (!sb) break;
                CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
                if (block) {
                    size_t len = CMBlockBufferGetDataLength(block);
                    len -= len % (sizeof(float) * ch);
                    if (len > 0) {
                        const size_t oldLen = build.length;
                        [build increaseLengthBy:len];
                        CMBlockBufferCopyDataBytes(block, 0, len, (uint8_t *)[build mutableBytes] + oldLen);
                        buildEnd += len / (sizeof(float) * ch);
                        appended = YES;
                    }
                }
                CFRelease(sb);
            }

            // 滑动：丢弃已经过去的帧，保持窗口恒定
            double drop = needStart - buildStart;
            if (drop > 0.5 * sr) {
                NSUInteger dropFrames = (NSUInteger)drop;
                NSUInteger dropBytes = dropFrames * ch * (NSUInteger)sizeof(float);
                if (dropBytes < build.length) {
                    [build replaceBytesInRange:NSMakeRange(0, dropBytes) withBytes:NULL length:0];
                    buildStart += dropFrames;
                }
            }

            if (build.length >= sizeof(float) * 4 && (appended || !published)) {
                NSData *snap = [build copy];   // 不可变
                if (snap) {
                    [self publishBuild:snap start:buildStart sr:sr ch:ch];
                    published = YES;
                }
            }
        }
        usleep(50000);   // 50ms tick
    }

    if (reader) [reader cancelReading];
    OLLog(@"audio stream loop exit (gen=%u)", gen);
}

#pragma mark - AVAudioPCMBuffer（AVAudioEngine tap，RT-safe）

- (BOOL)fillPCMBuffer:(AVAudioPCMBuffer *)buffer
         materialTime:(CMTime)materialTime
              delayMs:(NSInteger)delayMs
          noiseAmount:(float)noiseAmount {
    if (!buffer || buffer.frameLength == 0) return NO;
    OLPcmData pcm;
    NSData *keep = [self snapshotData:&pcm];
    if (!keep) return NO;

    const double outRate = buffer.format.sampleRate;
    const UInt32 outCh = (UInt32)buffer.format.channelCount;
    if (outRate <= 0 || outCh == 0) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    const double startFrame = seconds * pcm.sr;
    const double step = pcm.sr / outRate;
    const BOOL isFloat = (buffer.format.commonFormat == AVAudioPCMFormatFloat32);
    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;

    for (UInt32 c = 0; c < outCh; c++) {
        if (isFloat) {
            float *dst = buffer.floatChannelData ? buffer.floatChannelData[c] : NULL;
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                double af = startFrame + i * step;
                float v = OLSampleAtFrame(&pcm, af, c);
                if (noiseAmt > 0.0f) v += noiseAmt * OLNoiseAtFrame(af);
                dst[i] = OLClamp(v, -1.0f, 1.0f);
            }
        } else if (buffer.int16ChannelData) {
            int16_t *dst = buffer.int16ChannelData[c];
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                double af = startFrame + i * step;
                float v = OLSampleAtFrame(&pcm, af, c);
                if (noiseAmt > 0.0f) v += noiseAmt * OLNoiseAtFrame(af);
                dst[i] = (int16_t)lrintf(OLClamp(v, -1.0f, 1.0f) * 32767.0f);
            }
        }
    }
    (void)keep;   // 持有到函数结束，保证 samples 指针有效
    return YES;
}

#pragma mark - CMSampleBuffer（AVCaptureAudioDataOutput，RT-safe 采样）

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

    OLPcmData pcm;
    NSData *keep = [self snapshotData:&pcm];
    if (!keep) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    const double startFrame = seconds * pcm.sr;
    const double step = pcm.sr / asbd->mSampleRate;

    const size_t frameBytes = (size_t)frames * bytesPerSample;
    const size_t totalBytes = frameBytes * outCh;
    uint8_t *dst = (uint8_t *)calloc(1, totalBytes);
    if (!dst) return NO;

    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;

    for (UInt32 c = 0; c < outCh; c++) {
        uint8_t *base = nonInterleaved ? (dst + (size_t)c * frameBytes) : dst;
        for (CMItemCount i = 0; i < frames; i++) {
            double af = startFrame + i * step;
            float v = OLSampleAtFrame(&pcm, af, c);
            if (noiseAmt > 0.0f) v += noiseAmt * OLNoiseAtFrame(af);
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
    (void)keep;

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

#pragma mark - AudioBufferList（裸 AudioUnitRender dayu 式底层注入，RT-safe）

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

    OLPcmData pcm;
    NSData *keep = [self snapshotData:&pcm];
    if (!keep) return NO;

    const BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;

    UInt32 frames = 0;
    for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
        UInt32 bch = nonInterleaved ? 1 : outCh;
        if (bch == 0) bch = 1;
        UInt32 f = ioData->mBuffers[b].mDataByteSize / (bch * bytesPerSample);
        if (f > frames) frames = f;
    }
    if (frames == 0) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    const double startFrame = seconds * pcm.sr;
    const double step = pcm.sr / outRate;
    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;

    for (UInt32 c = 0; c < outCh; c++) {
        UInt32 bufIndex = nonInterleaved ? c : 0;
        if (bufIndex >= ioData->mNumberBuffers) break;
        uint8_t *base = (uint8_t *)ioData->mBuffers[bufIndex].mData;
        if (!base) continue;
        UInt32 bch = nonInterleaved ? 1 : outCh;
        UInt32 cap = ioData->mBuffers[bufIndex].mDataByteSize / (bch * bytesPerSample);
        UInt32 n = MIN(frames, cap);

        for (UInt32 i = 0; i < n; i++) {
            double af = startFrame + i * step;
            float v = OLSampleAtFrame(&pcm, af, c);
            if (noiseAmt > 0.0f) v += noiseAmt * OLNoiseAtFrame(af);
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
    (void)keep;
    return YES;
}

@end
