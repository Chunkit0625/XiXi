//
//  OLCaptureBridge.h
//  xixi
//
//  采集桥：把 TikTok 的 AVCaptureVideoDataOutput / AVCaptureAudioDataOutput
//  的 delegate 换成我们的代理对象，在回调里把 CMSampleBuffer 换成
//  OLMaterialProcessor 处理后的像素缓冲（视频）和素材音轨（音频）。
//
//  为什么 hook delegate 而不是 hook 具体业务类：
//    - 不依赖 TikTok 内部类名/版本，抖音/TikTok/火山都走同一套 AVFoundation；
//    - 只 swizzle 系统类，不改动 TikTok 自身二进制，过完整性校验风险最低。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/**
 用像素缓冲 + 模板时间戳造一条新的视频 CMSampleBuffer（+1 引用，调用方负责 CFRelease）。
 @param template 原始采集帧，用于继承 duration / decodeTimeStamp / 附件（可为 NULL）
 */
FOUNDATION_EXPORT CMSampleBufferRef _Nullable OLCreateVideoSampleBuffer(CVPixelBufferRef pb,
                                                                        CMSampleBufferRef _Nullable template,
                                                                        CMTime pts) CF_RETURNS_RETAINED;

@interface OLCaptureBridge : NSObject

+ (instancetype)shared;

// 安装全部 swizzle（constructor 里调用，幂等）
- (void)install;

// TikTok 当前采集像素格式（由 setVideoSettings: 记录，默认 420v）
- (OSType)capturePixelFormat;
- (void)noteCapturePixelFormat:(OSType)format;

// 按 delegate 复用代理对象，避免反复 set 时套娃
- (id _Nullable)proxyForDelegate:(id _Nullable)delegate kind:(NSInteger)kind;

// 连续造帧失败时的自保护：暂停替换 3 秒，只透传原始帧
- (BOOL)replacementPaused;
- (void)noteReplacementFailure;
- (void)noteReplacementSuccess;

// 面板实时诊断：判断"开播那条链路"到底有没有经过我们
- (NSString *)diagnostics;
- (void)noteDelegateName:(NSString *)name;
- (void)noteVideoFrame;
- (void)notePatchResult:(BOOL)ok lockFailed:(BOOL)lockFailed size:(CGSize)size;

// 音频诊断
- (void)noteTapInstall;
- (void)noteAudioFrame:(BOOL)replaced;
- (void)noteAudioFrameSkipped;
- (void)noteAudioSampleBuffer:(BOOL)replaced;
- (NSUInteger)audioReplacementFrames;

// 外放模式：音频链路完全直通，不再替换（避免和扬声器外放叠成双重声音）
- (void)setAudioPassthrough:(BOOL)on;
- (BOOL)audioPassthrough;

@end

NS_ASSUME_NONNULL_END
