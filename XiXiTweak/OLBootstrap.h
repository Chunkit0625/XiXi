//
//  OLBootstrap.h
//  xixi
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 注入入口：安装 swizzle、延迟拉起悬浮面板、恢复上次素材。
/// 由 Tweak.xm 的 __attribute__((constructor)) 调用，幂等。
FOUNDATION_EXPORT void OLBootstrapInstall(void);

NS_ASSUME_NONNULL_END
