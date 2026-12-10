//
//  OLBootstrap.m
//  xixi
//

#import "OLBootstrap.h"
#import "OLCaptureBridge.h"
#import "OLMaterialProcessor.h"
#import "OLOverlayWindow.h"
#import "OLPreviewOverlay.h"
#import "OLSettings.h"
#import "OLCommon.h"

static void OLTPresentPanel(void) {
    [[OLOverlayManager shared] presentIfNeeded];

    // 恢复上次使用的素材（文件可能被系统清理，存在才加载）
    NSString *path = [OLSettings shared].videoPath;
    if (path.length && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[OLMaterialProcessor shared] loadVideoURL:[NSURL fileURLWithPath:path] completion:nil];
    }
}

void OLBootstrapInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            // 1) 参数（同时决定是否打开调试日志）
            [OLSettings shared];

            // 2) 采集桥：视频/音频 delegate 代理 + videoSettings 记录 + session 起停
            [[OLCaptureBridge shared] install];

            // 3) 预览层：setSession: 上挂 AVSampleBufferDisplayLayer
            OLInstallPreviewHook();

            // 4) 悬浮面板：延后 1.2s，等 TikTok 自己的 window 就位，
            //    同时避开部分版本启动阶段的注入自检窗口。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                OLTPresentPanel();
            });

            // 5) 进程进后台/回前台时重挂面板，防止 window 被回收
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                [[OLOverlayManager shared] presentIfNeeded];
                [[OLOverlayManager shared] raise];
            }];
        }
    });
}
