//
//  OLOverlayWindow.h
//  xixi
//
//  覆盖在 TikTok 之上的悬浮窗容器。
//  - 窗口本身不接管任何触摸（hitTest 回 nil），只有面板控件能收到事件；
//  - 窗口层级固定在 UIWindowLevelAlert 附近，TikTok 弹窗也不会盖住面板；
//  - 平时不做 key window，避免影响宿主输入法；面板内需要打字时临时放开并降层，
//    让系统键盘显示在面板之上，打完立刻恢复原状。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLOverlayWindow : UIWindow
@property (nonatomic, assign) BOOL allowKeyWindow;   // 仅面板内输入框编辑期间为 YES
@end

@interface OLOverlayManager : NSObject
+ (instancetype)shared;
- (void)presentIfNeeded;
- (void)raise;
- (void)togglePanel;
- (void)dismiss;
- (void)setKeyboardInputActive:(BOOL)active;         // 输入框开始/结束编辑时调用
@end

NS_ASSUME_NONNULL_END
