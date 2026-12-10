//
//  OLPreviewOverlay.h
//  xixi
//
//  预览层替换：TikTok 的本地预览用 AVCaptureVideoPreviewLayer 直接显示摄像头，
//  数据通路绕不过去，所以做法是：
//    1. hook -[AVCaptureVideoPreviewLayer setSession:]，在预览层上叠一个
//       AVSampleBufferDisplayLayer；
//    2. 「素材覆盖真机」开启且直播中时，把预览层的 connection 关掉（真机画面变黑），
//       再由 display layer 播放处理后的素材帧。
//  这样主播在 TikTok 里看到的就是素材画面，和注入到编码器的画面一致。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

// 由 OLBootstrap 调用：安装 -[AVCaptureVideoPreviewLayer setSession:] 的 swizzle
FOUNDATION_EXPORT void OLInstallPreviewHook(void);

@interface OLPreviewOverlay : NSObject

+ (instancetype)shared;

- (void)attachToPreviewLayer:(AVCaptureVideoPreviewLayer *)layer;
- (void)detachFromPreviewLayer:(AVCaptureVideoPreviewLayer *)layer;

// 设置变化 / 直播开关 / 采集启停时调用，重新决定显示哪一路
- (void)refresh;

@end

NS_ASSUME_NONNULL_END
