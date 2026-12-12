//
//  OLPanelViewController.h
//  xixi
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLPanelViewController : UIViewController
- (void)togglePanelVisible;
- (void)setPanelCollapsed:(BOOL)collapsed animated:(BOOL)animated;
@end

NS_ASSUME_NONNULL_END
