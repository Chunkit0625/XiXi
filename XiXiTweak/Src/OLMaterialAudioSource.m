//
//  OLMaterialAudioSource.m
//  xixi
//

#import "OLMaterialAudioSource.h"
#import "OLCommon.h"

static const NSInteger kOLMaxDecodeSeconds = 90;    // 常驻内存上限（90 秒，照顾 3GB 内存设备）

// 一阶低通白噪，听感更接近设备底噪而不是纯白噪声
static inline float OLNextNoise(uint32_t *seed, float *lp) {
    *seed = (*seed * 1664525u) + 1013904223u;
    float white = ((float)((*seed >> 9) & 0x7FFFFF) / 4194304.0f) - 1.0f;
    *lp = (*lp * 0.88f) + (white * 0.12f);
    return *lp;
}

@interface OLMaterialAudioSource () {
    NSLock *_lock;
    dispatch_queue_t _decodeQueue;
    NSURL *_url;
    NSData *_pcm;              // Float32 交织，_channels 声道
    double _sr;
    UInt32 _ch;
    NSUInteger _frames;
    BOOL _ready;
    NSUInteger _generation;
    // 噪声发生器状态
    uint32_t _noiseSeed;
    float _noiseLP;
}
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
        _decodeQueue = dispatch_queue_create("ol.audio.decode", DISPATCH_QUEUE_SERIAL);
        _noiseSeed = 0x9E3779B9u;
    }
    return self;
}

- (BOOL)isReady { [_lock lock]; BOOL r = _ready; [_lock unlock]; return r; }
- (double)sourceSampleRate { [_lock lock]; double v = _sr; [_lock unlock]; return v; }
- (NSUInteger)sourceFrameCount { [_lock lock]; NSUInteger v = _frames; [_lock unlock]; return v; }
- (NSUInteger)sourceChannels { [_lock lock]; UInt32 v = _ch; [_lock unlock]; return v; }

- (void)reset {
    [_lock lock];
    _ready = NO;
    _pcm = nil;
    _frames = 0;
    _generation++;
    [_lock unlock];
}

- (void)loadURL:(NSURL *)url {
    if (!url) { [self reset]; return; }

    [_lock lock];
    _url = url;
    _ready = NO;
    _pcm = nil;
    _frames = 0;
    NSUInteger gen = ++_generation;
    [_lock unlock];

    __weak typeof(self) weakSelf = self;
    dispatch_async(_decodeQueue, ^{
        [weakSelf decodeURL:url generation:gen];
    });
}

- (void)decodeURL:(NSURL *)url generation:(NSUInteger)gen {
    @autoreleasepool {
        NSError *error = nil;
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (tracks.count == 0) {
            OLLog(@"audio: no audio track");
            return;
        }
        AVAssetTrack *track = tracks.firstObject;

        // 记录素材原始采样率/声道，用于输出重采样
        double srcRate = 44100.0;
        UInt32 srcChannels = 2;
        NSArray *descriptions = track.formatDescriptions;
        if (descriptions.count) {
            CMFormatDescriptionRef desc = (__bridge CMFormatDescriptionRef)descriptions.firstObject;
            const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc);
            if (asbd) {
                if (asbd->mSampleRate > 0) srcRate = asbd->mSampleRate;
                if (asbd->mChannelsPerFrame > 0) srcChannels = asbd->mChannelsPerFrame;
            }
        }
        if (srcChannels > 2) srcChannels = 2;

        NSDictionary *settings = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: @32,
            AVLinearPCMIsFloatKey: @YES,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
            AVNumberOfChannelsKey: @(srcChannels),
            AVSampleRateKey: @(srcRate),
        };

        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
        if (!reader) { OLLog(@"audio: reader init failed %@", error); return; }

        AVAssetReaderTrackOutput *output =
            [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
        output.alwaysCopiesSampleData = NO;
        if (![reader canAddOutput:output]) { OLLog(@"audio: cannot add output"); return; }
        [reader addOutput:output];
        if (![reader startReading]) {
            OLLog(@"audio: startReading failed %@", reader.error);
            return;
        }

        NSUInteger capacity = (NSUInteger)(kOLMaxDecodeSeconds * srcRate) * srcChannels * sizeof(float);
        NSMutableData *accum = [NSMutableData dataWithCapacity:MIN(capacity, (NSUInteger)32 * 1024 * 1024)];

        while (reader.status == AVAssetReaderStatusReading) {
            @autoreleasepool {
                CMSampleBufferRef sb = [output copyNextSampleBuffer];
                if (!sb) break;
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                if (bb) {
                    size_t len = CMBlockBufferGetDataLength(bb);
                    NSUInteger remain = capacity > accum.length ? capacity - accum.length : 0;
                    if (remain > len) remain = len;
                    if (remain > 0) {
                        void *tmp = malloc(remain);
                        if (tmp) {
                            if (CMBlockBufferCopyDataBytes(bb, 0, remain, tmp) == kCMBlockBufferNoErr) {
                                [accum appendBytes:tmp length:remain];
                            }
                            free(tmp);
                        }
                    }
                }
                CFRelease(sb);
                if (accum.length >= capacity) { [reader cancelReading]; break; }
            }
        }

        NSUInteger totalSamples = accum.length / sizeof(float);
        NSUInteger frameCount = srcChannels ? (totalSamples / srcChannels) : 0;
        if (frameCount == 0) {
            OLLog(@"audio: decoded 0 frames");
            return;
        }

        [_lock lock];
        if (gen != _generation) {           // 期间换了素材，丢弃这次结果
            [_lock unlock];
            return;
        }
        _pcm = [accum copy];
        _sr = srcRate;
        _ch = srcChannels;
        _frames = frameCount;
        _ready = YES;
        [_lock unlock];

        OLLog(@"audio: ready %.1fs @%.0fHz ch=%u", (double)frameCount / srcRate, srcRate, (unsigned)srcChannels);
    }
}

#pragma mark - 采样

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

    [_lock lock];
    BOOL ready = _ready;
    NSData *pcm = _pcm;
    double srcRate = _sr;
    UInt32 srcCh = _ch;
    NSUInteger srcFrames = _frames;
    [_lock unlock];

    if (!ready || !pcm.length || srcFrames == 0) return NO;

    const BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const BOOL nonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 outCh = asbd->mChannelsPerFrame ? asbd->mChannelsPerFrame : 1;
    const UInt32 bytesPerSample = asbd->mBitsPerChannel / 8;
    if (bytesPerSample != 2 && bytesPerSample != 4) return NO;

    const float *src = (const float *)pcm.bytes;
    const double clipSeconds = (double)srcFrames / srcRate;

    // 素材时间 - 音画延迟
    double seconds = CMTimeGetSeconds(materialTime);
    if (!isfinite(seconds)) seconds = 0;
    seconds -= (double)delayMs / 1000.0;
    if (seconds < 0) seconds = 0;
    if (clipSeconds > 0.05 && seconds >= clipSeconds) {
        seconds = fmod(seconds, clipSeconds);
    }

    const double srcStart = seconds * srcRate;
    const double step = srcRate / asbd->mSampleRate;
    const float noiseAmt = OLClamp(noiseAmount, 0, 1) * 0.09f;

    const size_t frameBytes = (size_t)frames * bytesPerSample;
    const size_t totalBytes = frameBytes * outCh;   // 交织/非交织总字节数一致
    uint8_t *dst = (uint8_t *)calloc(1, totalBytes);
    if (!dst) return NO;

    uint32_t seed = _noiseSeed;
    float lp = _noiseLP;

    for (UInt32 c = 0; c < outCh; c++) {
        const UInt32 sc = (srcCh > 0) ? MIN(c, srcCh - 1) : 0;
        uint8_t *base = dst;
        if (nonInterleaved) base = dst + (size_t)c * frameBytes;

        for (CMItemCount i = 0; i < frames; i++) {
            double pos = srcStart + (double)i * step;
            double wrapped = pos;
            if (pos >= (double)srcFrames) wrapped = fmod(pos, (double)srcFrames);
            if (wrapped < 0) wrapped = 0;

            NSUInteger i0 = (NSUInteger)wrapped;
            NSUInteger i1 = i0 + 1;
            if (i1 >= srcFrames) i1 = 0;
            const double frac = wrapped - (double)i0;

            const float a = src[i0 * srcCh + sc];
            const float b = src[i1 * srcCh + sc];
            float v = a + (float)((b - a) * frac);

            if (noiseAmt > 0.0f) {
                v += noiseAmt * OLNextNoise(&seed, &lp);
            }
            if (v > 1.0f) v = 1.0f;
            if (v < -1.0f) v = -1.0f;

            // 交织：L R L R…；非交织：先整段 L，再整段 R
            const size_t offset = nonInterleaved
                ? (size_t)i * bytesPerSample
                : ((size_t)i * outCh + c) * bytesPerSample;

            if (isFloat) {
                *(float *)(base + offset) = v;
            } else {
                int32_t s32 = (int32_t)lrintf(v * 32767.0f);
                if (s32 > 32767) s32 = 32767;
                if (s32 < -32768) s32 = -32768;
                *(int16_t *)(base + offset) = (int16_t)s32;
            }
        }
    }

    _noiseSeed = seed;
    _noiseLP = lp;

    // ---- 组装 CMBlockBuffer + CMSampleBuffer ----
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, totalBytes,
                                                     kCFAllocatorDefault, NULL, 0, totalBytes,
                                                     kCMBlockBufferAssureMemoryNowFlag, &block);
    if (st != kCMBlockBufferNoErr || !block) {
        free(dst);
        return NO;
    }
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

    // 继承原始 buffer 上的附件（例如 not-sync 标记），保持链路语义
    CFArrayRef srcAttachments = CMSampleBufferGetSampleAttachmentsArray(original, false);
    if (srcAttachments && CFArrayGetCount(srcAttachments) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(srcAttachments, 0);
        if (dict) {
            CFIndex n = CFDictionaryGetCount(dict);
            const void **keys = malloc(sizeof(void *) * (size_t)MAX((CFIndex)1, n));
            const void **values = malloc(sizeof(void *) * (size_t)MAX((CFIndex)1, n));
            if (keys && values) {
                CFDictionaryGetKeysAndValues(dict, keys, values);
                for (CFIndex i = 0; i < n; i++) {
                    CMSetAttachment(out, (CFStringRef)keys[i], (CFTypeRef)values[i],
                                    kCMAttachmentMode_ShouldPropagate);
                }
            }
            free(keys);
            free(values);
        }
    }

    *outBuffer = out;
    return YES;
}

@end
