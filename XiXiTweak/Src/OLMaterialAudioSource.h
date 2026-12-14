//
//  OLMaterialAudioSource.h
//  xixi
//
//  素材音频源：把选中素材的音轨解码成 Float32 PCM 常驻内存，
//  按「素材当前播放时间 - 音画延迟」取样，转换到 TikTok 采集链路要求的
//  ASBD（采样率/声道/位深/交织方式），并叠加音频噪声。
//  输出用 CMSampleBuffer 包装，直接顶替 AVCaptureAudioDataOutput 的麦克风帧。
//

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLMaterialAudioSource : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, getter=isReady) BOOL ready;
@property (nonatomic, readonly) double sourceSampleRate;
@property (nonatomic, readonly) NSUInteger sourceFrameCount;
@property (nonatomic, readonly) NSUInteger sourceChannels;

- (void)loadURL:(NSURL *)url;
- (void)reset;

/**
 用素材音频顶替一条采集音频帧。

 @param original      TikTok 采集链路送来的原始音频 CMSampleBuffer（作为格式/时间戳模板）
 @param materialTime 素材播放器当前时间（未减延迟，函数内部扣）
 @param delayMs      音画延迟补偿，0~200
 @param noiseAmount  噪声强度 0~1（0 = 纯净）
 @param outBuffer    成功时返回 +1 引用的新 sample buffer
 @return 是否有数据可替换（NO 时调用方应原样透传麦克风帧）
 */
- (BOOL)fillSampleBuffer:(CMSampleBufferRef)original
            materialTime:(CMTime)materialTime
               delayMs:(NSInteger)delayMs
             noiseAmount:(float)noiseAmount
               outBuffer:(CMSampleBufferRef _Nullable * _Nonnull)outBuffer;

/**
 就地填写一个 AVAudioPCMBuffer（AVAudioEngine 输入节点 tap 用）。
 素材音频直接写进回调给的 buffer，麦克风声音被覆盖，不涉及任何对象所有权。
 支持 Float32 / Int16、单声道 / 立体声。
 */
- (BOOL)fillPCMBuffer:(AVAudioPCMBuffer *)buffer
         materialTime:(CMTime)materialTime
              delayMs:(NSInteger)delayMs
          noiseAmount:(float)noiseAmount;

/**
 就地填写裸 AudioUnitRender 回调给的 AudioBufferList（dayu 式底层数字注入）。
 素材音频按 asbd 指定的采样率/声道/位深/交织方式写进每个 buffer，
 覆盖麦克风采集数据；不涉及任何对象所有权。
 */
- (BOOL)fillAudioBufferList:(AudioBufferList *)ioData
                       asbd:(const AudioStreamBasicDescription *)asbd
               materialTime:(CMTime)materialTime
                    delayMs:(NSInteger)delayMs
                noiseAmount:(float)noiseAmount;

@end

NS_ASSUME_NONNULL_END
