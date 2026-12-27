//
//  OLOverlayWindow.m
//  xixi
//

#import "OLOverlayWindow.h"
#import "OLPanelViewController.h"
#import "OLCommon.h"

@implementation OLOverlayWindow

// 平时不抢宿主输入焦点；面板内 UITextField 编辑时临时允许成为 key window，
// 否则键盘无法弹出（手写/粘贴地址失效）。
- (BOOL)_canBecomeKeyWindow { return self.allowKeyWindow; }
- (BOOL)canBecomeFirstResponder { return NO; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit) return nil;
    // 只有面板自身及其子控件接收事件，其余区域全部透传给 TikTok
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}

@end

@interface OLOverlayManager () {
    OLPanelViewController *_panelVC;
    OLOverlayWindow *_window;
    BOOL _observing;
    BOOL _keyboardActive;
    UIWindow *_savedKeyWindow;
}
@end

@implementation OLOverlayManager

+ (instancetype)shared {
    static OLOverlayManager *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [OLOverlayManager new]; });
    return inst;
}

- (void)presentIfNeeded {
    if (@available(iOS 11.0, *)) {
        NSAssert([NSThread isMainThread], @"presentIfNeeded must run on main thread");
    }
    if (_window) {
        _window.hidden = NO;
        return;
    }

    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }

    OLOverlayWindow *window = nil;
    if (scene) {
        window = [[OLOverlayWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[OLOverlayWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    _panelVC = [OLPanelViewController new];
    window.rootViewController = _panelVC;
    window.hidden = NO;
    _window = window;

    if (!_observing) {
        _observing = YES;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleKeyWindowChange:)
                                                     name:UIWindowDidBecomeKeyNotification
                                                   object:nil];
    }
    OLLog(@"overlay window presented");
}

- (void)handleKeyWindowChange:(NSNotification *)note {
    if (!_window || note.object == _window || _keyboardActive) return;
    [self raise];
}

- (void)setKeyboardInputActive:(BOOL)active {
    if (!_window) return;
    if (active) {
        if (_keyboardActive) return;
        _keyboardActive = YES;
        _savedKeyWindow = [UIApplication sharedApplication].keyWindow;
        _window.allowKeyWindow = YES;
        // 输入期间临时降层，确保系统键盘在面板之上，不会被面板挡住
        _window.windowLevel = UIWindowLevelStatusBar + 100;
        [_window makeKeyWindow];
    } else {
        if (!_keyboardActive) return;
        _keyboardActive = NO;
        _window.allowKeyWindow = NO;
        if (_savedKeyWindow && _savedKeyWindow != _window) {
            [_savedKeyWindow makeKeyWindow];
        }
        _savedKeyWindow = nil;
        [self raise];
    }
}

- (void)raise {
    if (!_window) return;
    // 输入期间维持低层级，避免把键盘盖住；平时用层级抖一下强制重排到最前，
    // 避免 makeKeyAndVisible 抢走输入焦点
    CGFloat base = _keyboardActive ? (UIWindowLevelStatusBar + 100) : (UIWindowLevelAlert + 100);
    _window.windowLevel = base - 1;
    _window.windowLevel = base;
}

- (void)togglePanel {
    [_panelVC togglePanelVisible];
}

- (void)dismiss {
    _window.hidden = YES;
}

@end
