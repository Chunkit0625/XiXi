//
//  Tweak.xm
//  xixi (XiXi v136 注入版)
//
//  说明：本文件是 Theos 工程的注入入口。为了让 dylib 在无越狱设备（全能签）
//  上也能加载，这里不使用 Logos 的 %hook（那会展开成 CydiaSubstrate 调用），
//  全部 hook 都在 Src/OLCaptureBridge.m / Src/OLPreviewOverlay.m 里用
//  method_exchangeImplementations 自实现。
//
//  文件名保留 Tweak.xm 以符合 Theos tweak 工程约定，编译时按 ObjC++ 处理。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "Src/OLBootstrap.h"

__attribute__((constructor))
static void OLInjectionEntry(void) {
    @autoreleasepool {
        // 注入点：TikTok 进程内 constructor，早于 UIApplicationMain。
        // 这里只做 swizzle 安装（轻量、无 UI），悬浮窗延迟到主 runloop 再建。
        OLBootstrapInstall();
    }
}
