//
//  OLMaterialAudioSource.m
//  xixi
//
//  预解码音频源（RT-safe）：
//    素材在加载时一次性解码成连续 Float32 PCM 常驻内存；运行时（包括
//    AudioUnit render 的实时线程）只做只读采样 + 线性插值，零解码、零内存
//    分配、零系统调用、零锁等待 —— 彻底消除 RT 线程超时导致的爆音/咔哒。
//    切换素材时旧 PCM 延迟释放，避免与 RT 线程读取竞态。
//    三条注入链路（AVCapture 音频 / AVAudioEngine tap / AudioUnitRender）共用
//    同一份 PCM，对外接口不变。
//

#import "OLMaterialAudioSource.h"
#import "OLCommon.h"
#import <os/lock.h>
#import <stdatomic.h>
#import <math.h>

static const double kOLMaxDecodeSeconds = 300.0;   // 最多解码 5 分钟，超出则循环播放

#pragma mark - 不可变 PCM 快照 + 纯 C 采样（全部 RT-safe）

typedef struct {
    float  *samples;    // 交织 Float32，常驻内存
    size_t  frames;     // 总帧数
    double  sr;         // 源采样率
    UInt32  ch;         // 声道数
} OLPcmData;

// 采样：循环播放 + 线性插值，纯只读，无锁无分配
static inline float OLSampleAtFrame(const OLPcmData *pcm, double absFrame, UInt32 c) {
    const size_t frames = pcm->frames;
    if (frames < 2) return 0.0f;
    double rel = fmod(absFrame, (double)frames);
    if (rel < 0) rel += (double)frames;
    const size_t i0 = (size_t)rel;
    const float frac = (float)(rel - (double)i0);
    const UInt32 sc = (pcm->ch > 0) ? MIN(c, pcm->ch - 1) : 0;
    const float *src = pcm->samples;
    const float a = src[i0 * pcm->ch + sc];
    const float b = src[((i0 + 1) % frames) * pcm->ch + sc];
    return a + (b - a) * frac;
}

// 低通白噪声：纯 C，状态由调用方（线程局部）持有
static inline float OLNextNoise(uint32_t *seed, float *lp) {
    *seed = (*seed * 1664525u) + 1013904223u;
    const float white = ((float)((*seed >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    *lp = (*lp * 0.88f) + (white * 0.12f);
    return *lp;
}

// 噪声相位放线程局部：音频 RT 线程与 UI 线程互不干扰，彻底无锁
static __thread uint32_t tNoiseSeed = 0x9E3779B9u;
static __thread float    tNoiseLP   = 0.0f;

@interface OLMaterialAudioSource () {
    os_unfair_lock _lock;      // 仅保护 PCM 快照切换；持有时间只有几条指令
    OLPcmData _pcm;
    atomic_bool _prepared;
    atomic_uint _generation;   // 素材代次，防止旧异步解码覆盖新素材
}
- (BOOL)snapshot:(OLPcmData *)out;
- (void)retire:(OLPcmData)old;
- (void)decodeAndPublish:(NSURL *)url generation:(unsigned)gen;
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
        _lock = OS_UNFAIR_LOCK_INIT;
        memset(&_pcm, 0, sizeof(_pcm));
        atomic_init(&_prepared, false);
        atomic_init(&_generation, 0);
    }
    return self;
}

#pragma mark - 状态（RT-safe 原子读）

- (BOOL)isReady { return atomic_load(&_prepared); }

- (double)sourceSampleRate {
    os_unfair_lock_lock(&_lock); double v = _pcm.sr; os_unfair_lock_unlock(&_lock);
    return v;
}
- (NSUInteger)sourceFrameCount {
    os_unfair_lock_lock(&_lock); size_t v = _pcm.frames; os_unfair_lock_unlock(&_lock);
    return (NSUInteger)v;
}
- (NSUInteger)sourceChannels {
    os_unfair_lock_lock(&_lock); UInt32 v = _pcm.ch; os_unfair_lock_unlock(&_lock);
    return (NSUInteger)v;
}

// 取不可变快照：锁只持有几条指令，不在锁内做任何实际工作
- (BOOL)snapshot:(OLPcmData *)out {
    if (!out) return NO;
    os_unfair_lock_lock(&_lock);
    const BOOL ready = atomic_load(&_prepared);
    if (ready) *out = _pcm;
    os_unfair_lock_unlock(&_lock);
    return ready && out->samples && out->frames > 1;
}

// 延迟释放旧 PCM：RT 线程一帧最多几十 ms，2 秒足够安全
- (void)retire:(OLPcmData)old {
    if (!old.samples) return;
    float *p = old.samples;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        free(p);
    });
}

- (void)reset {
    os_unfair_lock_lock(&_lock);
    atomic_fetch_add(&_generation, 1);
    OLPcmData old = _pcm;
    memset(&_pcm, 0, sizeof(_pcm));
    atomic_store(&_prepared, false);
    os_unfair_lock_unlock(&_lock);
    [self retire:old];
}

- (void)loadURL:(NSURL *)url {
    [self reset];
    if (!url) return;
    os_unfair_lock_lock(&_lock);
    unsigned gen = atomic_load(&_generation);
    os_unfair_lock_unlock(&_lock);

    __weak OLMaterialAudioSource *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf decodeAndPublish:url generation:gen];
    });
}

// 后台线程一次性解码整条音轨，完成后原子发布不可变快照
- (void)decodeAndPublish:(NSURL *)url generation:(unsigned)gen {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) { OLLog(@"audio: no audio track"); return; }
    AVAssetTrack *track = tracks.firstObject;

    double sr = 44100.0;
    UInt32 ch = 2;
    NSArray *descs = track.formatDescriptions;
    if (descs.count) {
        const AudioStreamBasicDescription *asbd =
            CMAudioFormatDescriptionGetStreamBasicDescription((__bridge CMFormatDescriptionRef)descs.firstObject);
        if (asbd) {
            if (asbd->mSampleRate > 0) sr = asbd->mSampleRate;
            if (asbd->mChannelsPerFrame > 0) ch = MIN(asbd->mChannelsPerFrame, 2);
        }
    }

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
    if (!reader) { OLLog(@"audio reader fail: %@", err); return; }
    AVAssetReaderTrackOutput *out = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    out.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:out] || ![reader startReading]) {
        OLLog(@"audio reader start fail: %@", reader.error);
        return;
    }

    NSMutableData *buf = [NSMutableData data];
    const size_t maxBytes = (size_t)(kOLMaxDecodeSeconds * sr) * ch * sizeof(float);
    CMSampleBufferRef sb = NULL;
    while ((sb = [out copyNextSampleBuffer])) {
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
        if (block) {
            size_t len = CMBlockBufferGetDataLength(block);
            len -= len % (sizeof(float) * ch);
            if (len > 0 && buf.length + len <= maxBytes) {
                const size_t oldLen = buf.length;
                [buf increaseLengthBy:len];
                CMBlockBufferCopyDataBytes(block, 0, len, (uint8_t *)[buf mutableBytes] + oldLen);
            }
        }
        CFRelease(sb);
        if (buf.length >= maxBytes) break;
    }

    const size_t nframes = buf.length / (sizeof(float) * ch);
    if (nframes < 2) { OLLog(@"audio: no decodable frames"); return; }
    float *samples = (float *)malloc(buf.length);
    if (!samples) return;
    memcpy(samples, buf.bytes, buf.length);

    OLPcmData newData = { samples, nframes, sr, ch };
    os_unfair_lock_lock(&_lock);
    if (atomic_load(&_generation) != gen) {
        // 解码期间用户换了素材，丢弃旧结果
        os_unfair_lock_unlock(&_lock);
        free(samples);
        return;
    }
    OLPcmData old = _pcm;
    _pcm = newData;
    atomic_store(&_prepared, true);
    os_unfair_lock_unlock(&_lock);
    [self retire:old];

    OLLog(@"audio predecoded: %.0fHz ch=%u frames=%zu (%.1fs)",
          sr, (unsigned)ch, nframes, nframes / sr);
}

#pragma mark - AVAudioPCMBuffer（AVAudioEngine tap，RT-safe）

- (BOOL)fillPCMBuffer:(AVAudioPCMBuffer *)buffer
         materialTime:(CMTime)materialTime
              delayMs:(NSInteger)delayMs
          noiseAmount:(float)noiseAmount {
    if (!buffer || buffer.frameLength == 0) return NO;
    OLPcmData pcm;
    if (![self snapshot:&pcm]) return NO;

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
    uint32_t seed = tNoiseSeed;
    float lp = tNoiseLP;

    for (UInt32 c = 0; c < outCh; c++) {
        if (isFloat) {
            float *dst = buffer.floatChannelData ? buffer.floatChannelData[c] : NULL;
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                float v = OLSampleAtFrame(&pcm, startFrame + i * step, c);
                if (noiseAmt > 0.0f) v += noiseAmt * OLNextNoise(&seed, &lp);
                dst[i] = OLClamp(v, -1.0f, 1.0f);
            }
        } else if (buffer.int16ChannelData) {
            int16_t *dst = buffer.int16ChannelData[c];
            if (!dst) continue;
            for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) {
                float v = OLSampleAtFrame(&pcm, startFrame + i * step, c);
                if (noiseAmt > 0.0f) v += noiseAmt * OLNextNoise(&seed, &lp);
                dst[i] = (int16_t)lrintf(OLClamp(v, -1.0f, 1.0f) * 32767.0f);
            }
        }
    }
    tNoiseSeed = seed;
    tNoiseLP = lp;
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
    if (![self snapshot:&pcm]) return NO;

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
    uint32_t seed = tNoiseSeed;
    float lp = tNoiseLP;

    for (UInt32 c = 0; c < outCh; c++) {
        uint8_t *base = nonInterleaved ? (dst + (size_t)c * frameBytes) : dst;
        for (CMItemCount i = 0; i < frames; i++) {
            float v = OLSampleAtFrame(&pcm, startFrame + i * step, c);
            if (noiseAmt > 0.0f) v += noiseAmt * OLNextNoise(&seed, &lp);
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
    tNoiseSeed = seed;
    tNoiseLP = lp;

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
    if (![self snapshot:&pcm]) return NO;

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
    if (frames == 0) return NO;

    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;

    const double startFrame = seconds * pcm.sr;
    const double step = pcm.sr / outRate;
    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;
    uint32_t seed = tNoiseSeed;
    float lp = tNoiseLP;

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
            float v = OLSampleAtFrame(&pcm, startFrame + i * step, c);
            if (noiseAmt > 0.0f) v += noiseAmt * OLNextNoise(&seed, &lp);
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
    tNoiseSeed = seed;
    tNoiseLP = lp;
    return YES;
}

@end
