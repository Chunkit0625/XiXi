//
//  OLCommon.h
//  xixi
//
//  公共工具：日志、主线程派发、随机数、像素格式转换、素材文件导入。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

// ---- 日志（release 下由 OLSettings.debugLog 控制，默认完全静默）--------------
FOUNDATION_EXPORT void OLSetLogEnabled(BOOL enabled);
FOUNDATION_EXPORT void OLLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// ---- 主线程派发 ------------------------------------------------------------
static inline void OLDispatchMain(void (^block)(void)) {
    if (!block) return;
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// ---- 随机 ----------------------------------------------------------------
static inline CGFloat OLRand11(void) {              // -1.0 ~ 1.0
    return ((CGFloat)arc4random_uniform(2001) / 1000.0) - 1.0;
}
static inline CGFloat OLRand01(void) {              //  0.0 ~ 1.0
    return (CGFloat)arc4random_uniform(1001) / 1000.0;
}
static inline CGFloat OLLerp(CGFloat a, CGFloat b, CGFloat t) { return a + (b - a) * t; }
static inline CGFloat OLClamp(CGFloat v, CGFloat lo, CGFloat hi) { return v < lo ? lo : (v > hi ? hi : v); }

// ---- 像素格式 ------------------------------------------------------------
// CoreImage 能直接渲染的目标格式；其它格式回退到 BGRA。
FOUNDATION_EXPORT BOOL OLIsRenderablePixelFormat(OSType format);
FOUNDATION_EXPORT OSType OLFallbackPixelFormat(OSType format);

// ---- 素材文件导入 ---------------------------------------------------------
// 把 PHAsset / 文件 App 给出的临时 URL 拷进 dylib 私有目录（名字已中立化）。
FOUNDATION_EXPORT NSURL * _Nullable OLImportVideoURL(NSURL *sourceURL, NSString * _Nullable preferredName);
FOUNDATION_EXPORT NSString * OLFormatTime(CMTime time);

NS_ASSUME_NONNULL_END
