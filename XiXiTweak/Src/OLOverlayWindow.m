//
//  OLOverlayWindow.m
//  xixi
//

#import "OLOverlayWindow.h"
#import "OLPanelViewController.h"
#import "OLCommon.h"

@implementation OLOverlayWindow

- (BOOL)_canBecomeKeyWindow { return NO; }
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
    if (!_window || note.object == _window) return;
    [self raise];
}

- (void)raise {
    if (!_window) return;
    // 用层级抖一下强制重排到最前，避免 makeKeyAndVisible 抢走输入焦点
    _window.windowLevel = UIWindowLevelAlert + 99;
    _window.windowLevel = UIWindowLevelAlert + 100;
}

- (void)togglePanel {
    [_panelVC togglePanelVisible];
}

- (void)dismiss {
    _window.hidden = YES;
}

@end
