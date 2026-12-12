//
//  OLOverlayWindow.h
//  xixi
//
//  覆盖在 TikTok 之上的悬浮窗容器。
//  - 窗口本身不接管任何触摸（hitTest 回 nil），只有面板控件能收到事件；
//  - 窗口层级固定在 UIWindowLevelAlert 附近，TikTok 弹窗也不会盖住面板；
//  - 键盘/输入法不受影响（不做 key window）。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLOverlayWindow : UIWindow
@end

@interface OLOverlayManager : NSObject
+ (instancetype)shared;
- (void)presentIfNeeded;
- (void)raise;
- (void)togglePanel;
- (void)dismiss;
@end

NS_ASSUME_NONNULL_END
