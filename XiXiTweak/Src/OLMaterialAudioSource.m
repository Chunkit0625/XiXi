//
//  OLMaterialAudioSource.m
//  xixi
//
//  Dayu 式音频源：加载时一次性解码整段 PCM 常驻内存（RT-safe）
//
//  - 素材加载后，后台线程一次性把整条音轨解码成 Float32 PCM 常驻内存。
//  - 音频回调（AudioUnitRender / tap / AVCapture）只做只读采样：零解码、
//    零分配、零系统调用 → 消除爆音/咔哒。
//  - 取样位置 = currentTime - delay，严格跟随视频 → 任意时长音画同步。
//  - 不做 5 分钟截断、不做循环：素材多长就解多长。
//
//  稳定性（回到已验证能打开的"一次性预解码"架构）：
//  - 不使用 __thread / os_unfair_lock：换回 NSLock + 无状态噪声，
//    避免注入型 dylib 在部分加载方式下访问 TLS / unfair lock 崩溃。
//  - 旧 PCM 延迟 2 秒释放，避免 RT 线程读取到已释放内存。
//

#import "OLMaterialAudioSource.h"
#import "OLMaterialProcessor.h"
#import "OLCommon.h"
#import <stdatomic.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

@interface OLMaterialAudioSource () {
    NSLock *_lock;              // 只保护 PCM 快照切换；持有时间仅几条指令
    OLPcmData _pcm;             // 常驻 PCM（samples 为 malloc 的 Float32 交织数据）
    atomic_bool _prepared;
    atomic_uint _generation;    // 素材代次，防止旧异步解码覆盖新素材
    double _sr;                 // 探测到的采样率
    UInt32 _ch;                 // 探测到的声道数
}
- (BOOL)snapshot:(OLPcmData *)out;
- (void)decodeAndPublish:(NSURL *)url generation:(unsigned)gen;
- (void)retire:(OLPcmData)old;
@end

// 采样：绝对帧号线性插值，纯只读、无锁、无分配
static inline float OLSampleAtFrame(const OLPcmData *pcm, double absFrame, UInt32 c) {
    const size_t frames = pcm->frames;
    if (frames < 2) return 0.0f;
    double rel = absFrame;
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

// 无状态伪随机噪声（基于绝对帧号 hash）：无锁、无 TLS，RT 安全
static inline float OLNoiseAtFrame(double absFrame) {
    uint64_t x = (uint64_t)(int64_t)absFrame;
    x ^= x >> 12; x *= 0x9E3779B97F4A7C15ULL; x ^= x >> 25;
    float w0 = ((float)((x >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    uint64_t y = (uint64_t)(int64_t)(absFrame - 1.0);
    y ^= y >> 12; y *= 0x9E3779B97F4A7C15ULL; y ^= y >> 25;
    float w1 = ((float)((y >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    return (w0 + w1) * 0.5f;
}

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
        memset(&_pcm, 0, sizeof(_pcm));
        atomic_init(&_prepared, false);
        atomic_init(&_generation, 0);
        _sr = 44100.0;
        _ch = 2;
    }
    return self;
}

- (void)dealloc {
    if (_pcm.samples) free((void *)_pcm.samples);
}

#pragma mark - 状态（RT-safe）

- (BOOL)isReady { return atomic_load(&_prepared); }

- (double)sourceSampleRate {
    [_lock lock]; double v = _pcm.sr; [_lock unlock];
    return (v > 0) ? v : _sr;
}
- (NSUInteger)sourceFrameCount {
    [_lock lock]; size_t v = _pcm.frames; [_lock unlock];
    return (NSUInteger)v;
}
- (NSUInteger)sourceChannels {
    [_lock lock]; UInt32 v = _pcm.ch; [_lock unlock];
    return (v > 0) ? (NSUInteger)v : (NSUInteger)_ch;
}

- (BOOL)snapshot:(OLPcmData *)out {
    if (!out) return NO;
    [_lock lock];
    const BOOL ready = atomic_load(&_prepared);
    if (ready) *out = _pcm;
    [_lock unlock];
    return ready && out->samples && out->frames > 1;
}

- (void)retire:(OLPcmData)old {
    if (!old.samples) return;
    float *p = (float *)old.samples;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        free(p);
    });
}

- (void)reset {
    [_lock lock];
    atomic_fetch_add(&_generation, 1);
    OLPcmData old = _pcm;
    memset(&_pcm, 0, sizeof(_pcm));
    atomic_store(&_prepared, false);
    [_lock unlock];
    [self retire:old];
}

- (void)loadURL:(NSURL *)url {
    [self reset];
    if (!url) return;
    unsigned gen = atomic_load(&_generation);
    __weak OLMaterialAudioSource *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf decodeAndPublish:url generation:gen];
    });
}

// 后台线程一次性解码整条音轨（不截断、不循环），完成后原子发布不可变快照
- (void)decodeAndPublish:(NSURL *)url generation:(unsigned)gen {
    @autoreleasepool {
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
        CMSampleBufferRef sb = NULL;
        while ((sb = [out copyNextSampleBuffer])) {
            CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
            if (block) {
                size_t len = CMBlockBufferGetDataLength(block);
                len -= len % (sizeof(float) * ch);
                if (len > 0) {
                    const size_t oldLen = buf.length;
                    [buf increaseLengthBy:len];
                    CMBlockBufferCopyDataBytes(block, 0, len, (uint8_t *)[buf mutableBytes] + oldLen);
                }
            }
            CFRelease(sb);
        }

        const size_t nframes = buf.length / (sizeof(float) * ch);
        if (nframes < 2) { OLLog(@"audio: no decodable frames"); return; }
        float *samples = (float *)malloc(buf.length);
        if (!samples) return;
        memcpy(samples, buf.bytes, buf.length);

        OLPcmData newData = { samples, nframes, sr, ch, 0.0 };
        [_lock lock];
        if (atomic_load(&_generation) != gen) {
            [_lock unlock];
            free(samples);
            return;
        }
        OLPcmData old = _pcm;
        _pcm = newData;
        atomic_store(&_prepared, true);
        [_lock unlock];
        [self retire:old];

        OLLog(@"audio predecoded: %.0fHz ch=%u frames=%zu (%.1fs)",
              sr, (unsigned)ch, nframes, nframes / sr);
    }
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
    return YES;
}

@end
