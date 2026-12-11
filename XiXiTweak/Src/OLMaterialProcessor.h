//
//  OLMaterialProcessor.h
//  xixi
//
//  素材直播处理引擎（原 Swift 版 MaterialLiveProcessor 的 ObjC 移植 + 补全）。
//  与 Swift 版最大差异：
//    1. 去掉 @Published / Combine，改成读 OLSettings 普通属性；
//    2. 帧不再由 CADisplayLink 推到 onFrameProcessed，而是由 TikTok 的采集回调
//       「拉着走」：copyProcessedFrameAtHostTime:cameraBuffer:outPTS:
//       这样帧率天然与目标 App 的采集时钟一致，不会出现两套时基漂移。
//    3. 所有增强项（randomBlur / lightDrift / deWeight / frameJitter /
//       lensDust / audioNoise / disturbanceStrength / coverRealCamera /
//       audioDelayMs）都在这里真实作用到像素或音频。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLMaterialProcessor : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly, getter=isLive) BOOL live;
@property (nonatomic, readonly, getter=hasVideo) BOOL hasVideo;
@property (nonatomic, readonly, getter=isPlaying) BOOL playing;
@property (nonatomic, readonly, nullable) NSURL *videoURL;
@property (nonatomic, readonly) CMTime duration;
@property (nonatomic, readonly) CMTime currentTime;
@property (nonatomic, readonly) NSUInteger renderedFrames;
@property (nonatomic, readonly) double renderFPS;
@property (nonatomic, readonly) OSType capturePixelFormat;   // 目标 App 采集格式

// 素材加载（相册 / 文件 App 的 URL 都已经过 OLImportVideoURL 拷到本地）
- (void)loadVideoURL:(NSURL *)url completion:(void (^ _Nullable)(BOOL ok, NSString *info))completion;

// 流素材：HLS（.m3u8）或任何 AVPlayer 能播的地址。
// RTMP 请由源端转成 HLS（ffmpeg/SRS 一行命令），手机端零依赖。
- (void)loadStreamURL:(NSURL *)url completion:(void (^ _Nullable)(BOOL ok, NSString *info))completion;
@property (nonatomic, readonly, getter=isStreamMode) BOOL streamMode;

// 直播开关：开始即起播素材、准备音频源；结束则停播、停音频、清帧缓存
- (void)startLive:(void (^ _Nullable)(BOOL ok, NSString *info))completion;
- (void)stopLive;

// 播放控制
- (void)play;
- (void)pause;
- (void)togglePlayPause;
- (void)seekToRatio:(double)ratio;
- (void)applyPlaybackRate:(float)rate;
- (void)applySettingsChange;

- (UIImage * _Nullable)thumbnailWithSize:(CGSize)size;

/**
 核心：取一帧处理后的画面。

 @param hostTime      采集回调发生的时间（CFAbsolute 时基，传 CACurrentMediaTime()）
 @param cameraBuffer  TikTok 这一帧采到的真机画面（可 NULL）；用于占比混合
 @param outPTS        输出帧的显示时间戳（沿用素材帧的 itemTime）
 @return +1 引用的 CVPixelBuffer；返回 NULL 表示本次不替换（调用方透传原始帧）
 */
- (CVPixelBufferRef _Nullable)copyProcessedFrameAtHostTime:(CFTimeInterval)hostTime
                                              cameraBuffer:(CVPixelBufferRef _Nullable)cameraBuffer
                                                    outPTS:(CMTime *)outPTS CF_RETURNS_RETAINED;

/**
 就地渲染：把处理后的画面直接画进调用方提供的像素缓冲（摄像头那一帧），
 不新建 CMSampleBuffer、不新建像素缓冲、不涉及任何所有权转移。
 返回 YES 表示已写入（调用方应把**原始** sample buffer 原样转发）。
 */
- (BOOL)renderIntoTarget:(CVPixelBufferRef _Nonnull)target
                hostTime:(CFTimeInterval)hostTime;

- (void)unload;

@end

NS_ASSUME_NONNULL_END
