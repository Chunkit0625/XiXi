//
//  OLPanelViewController.m
//  xixi
//
//  四页签悬浮控制面板（UIKit 重写原 SwiftUI 版 OwnLiveControlPanel）：
//    直播页：开始/结束直播、画面/音频/真实感、素材占比、音画延迟显示、结束确认
//    素材页：相册+文件选择、缩略图、播放/暂停+实时进度、循环/镜像/覆盖真机/声音替换、
//            旋转 0/180、速度 0.75~2.0
//    增强页：随机虚焦、轻微抖动、光线漂移、去重扰动、帧抖动、镜头脏点、音频噪声
//    高级页：扰动强度、抖动/去重/光照扰动、音画延迟目标 0~200ms、复制诊断
//

#import "OLPanelViewController.h"
#import "OLMaterialProcessor.h"
#import "OLMaterialAudioSource.h"
#import "OLCaptureBridge.h"
#import "OLSettings.h"
#import "OLOverlayWindow.h"
#import "OLCommon.h"

#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static UIColor *OLBlue(void)  { return [UIColor colorWithRed:0.18 green:0.48 blue:1.0 alpha:1.0]; }
static UIColor *OLGreen(void) { return [UIColor colorWithRed:0.20 green:0.80 blue:0.42 alpha:1.0]; }
static UIColor *OLRed(void)   { return [UIColor colorWithRed:0.95 green:0.26 blue:0.26 alpha:1.0]; }
static UIColor *OLCardBG(void){ return [UIColor colorWithRed:0.05 green:0.05 blue:0.06 alpha:0.92]; }
static UIColor *OLRowBG(void) { return [UIColor colorWithWhite:1.0 alpha:0.08]; }

@interface OLPanelViewController () <PHPickerViewControllerDelegate,
                                     UIDocumentPickerDelegate,
                                     UIGestureRecognizerDelegate> {
    UIView *_card;
    UIView *_header;
    UIButton *_floatingButton;

    UILabel *_titleLabel;
    UILabel *_statusLabel;
    UILabel *_infoLabel;
    UILabel *_footerLabel;
    UILabel *_capDiagLabel;

    UIButton *_collapseButton;
    UIButton *_liveButton;
    UIButton *_playButton;

    UISegmentedControl *_tabControl;
    UISegmentedControl *_rotationControl;
    UISegmentedControl *_speedControl;

    UIScrollView *_scroll;
    UIStackView *_stack;

    UISlider *_ratioSlider;
    UISlider *_progressSlider;
    UISlider *_disturbanceSlider;
    UISlider *_delaySlider;

    UILabel *_ratioValueLabel;
    UILabel *_progressValueLabel;
    UILabel *_disturbanceValueLabel;
    UILabel *_delayValueLabel;
    UILabel *_videoNameLabel;
    UILabel *_videoMetaLabel;
    UIImageView *_thumbView;

    NSTimer *_timer;
    NSInteger _tab;
    BOOL _collapsed;
    BOOL _draggingProgress;
    CGPoint _cardOrigin;
    CGFloat _cardWidth;
    CGFloat _cardHeight;
}
@end

@implementation OLPanelViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    _tab = 0;
    [self buildCard];
    [self rebuildContent];
    [self refreshDynamic];

    // 默认收起成小球：不再每次启动都弹出来挡画面
    [self setPanelCollapsed:YES animated:NO];
    [self layoutCard];

    _timer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                              target:self
                                            selector:@selector(onTick)
                                            userInfo:nil
                                             repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAssetLoaded:)
                                                 name:@"OLMaterialDidLoadNotification"
                                               object:nil];
}

- (void)dealloc {
    [_timer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)onAssetLoaded:(NSNotification *)note {
    [self loadThumbnail];
    [self refreshDynamic];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutCard];
}

#pragma mark - 布局

- (void)buildCard {
    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.backgroundColor = OLCardBG();
    _card.layer.cornerRadius = 20;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    _card.layer.borderWidth = 1.0;
    _card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    _card.clipsToBounds = YES;
    [self.view addSubview:_card];

    // ---- 顶栏 ----
    _header = [[UIView alloc] initWithFrame:CGRectZero];
    [_card addSubview:_header];

    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(16, 0, 9, 9)];
    dot.layer.cornerRadius = 4.5;
    dot.backgroundColor = OLGreen();
    dot.tag = 1001;
    [_header addSubview:dot];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = @"XiXi";
    _titleLabel.textColor = [UIColor whiteColor];
    _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _titleLabel.tag = 1002;
    [_header addSubview:_titleLabel];

    _collapseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_collapseButton setTitle:@"—" forState:UIControlStateNormal];
    [_collapseButton setTitleColor:[UIColor colorWithWhite:0.7 alpha:1.0] forState:UIControlStateNormal];
    _collapseButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
    [_collapseButton addTarget:self action:@selector(toggleCollapse) forControlEvents:UIControlEventTouchUpInside];
    _collapseButton.tag = 1003;
    [_header addSubview:_collapseButton];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    pan.delegate = self;
    [_header addGestureRecognizer:pan];

    // ---- 页签 ----
    _tabControl = [[UISegmentedControl alloc] initWithItems:@[@"直播", @"素材", @"增强", @"高级"]];
    _tabControl.selectedSegmentIndex = 0;
    _tabControl.selectedSegmentTintColor = OLBlue();
    _tabControl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [_tabControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor],
                                          NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]}
                               forState:UIControlStateSelected];
    [_tabControl setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.7 alpha:1.0],
                                          NSFontAttributeName: [UIFont systemFontOfSize:13]}
                               forState:UIControlStateNormal];
    [_tabControl addTarget:self action:@selector(onTabChanged) forControlEvents:UIControlEventValueChanged];
    [_card addSubview:_tabControl];

    // ---- 滚动内容 ----
    _scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scroll.showsVerticalScrollIndicator = YES;
    _scroll.alwaysBounceVertical = YES;
    _scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [_card addSubview:_scroll];

    // ---- 收起后的悬浮球 ----
    _floatingButton = [[UIButton alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
    _floatingButton.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.9];
    _floatingButton.layer.cornerRadius = 26;
    _floatingButton.layer.borderWidth = 1.5;
    _floatingButton.layer.borderColor = OLGreen().CGColor;
    [_floatingButton setTitle:@"XiXi" forState:UIControlStateNormal];
    [_floatingButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _floatingButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    _floatingButton.hidden = YES;
    [_floatingButton addTarget:self action:@selector(toggleCollapse) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_floatingButton];

    UIPanGestureRecognizer *floatPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleFloatPan:)];
    [_floatingButton addGestureRecognizer:floatPan];
}

- (void)layoutCard {
    CGRect bounds = self.view.bounds;
    CGFloat width = MIN(364.0, bounds.size.width - 20.0);
    CGFloat height = MIN(566.0, bounds.size.height - 120.0);

    if (_cardWidth == 0) {
        _cardWidth = width;
        _cardHeight = height;

        // 恢复上次拖到的位置（没有就用默认右上角）
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        CGPoint saved = CGPointMake([d doubleForKey:@"xixi.panelX"], [d doubleForKey:@"xixi.panelY"]);
        if (saved.x > 0 || saved.y > 0) {
            _cardOrigin = saved;
        } else {
            _cardOrigin = CGPointMake(bounds.size.width - width - 10.0, 60.0);
        }
        if (_cardOrigin.y + height > bounds.size.height - 20.0) {
            _cardOrigin.y = MAX(40.0, bounds.size.height - height - 20.0);
        }

        // 小球位置也恢复
        CGPoint ball = CGPointMake([d doubleForKey:@"xixi.ballX"], [d doubleForKey:@"xixi.ballY"]);
        if (ball.x > 0 && ball.y > 0) {
            _floatingButton.center = ball;
        }
    }
    _cardWidth = width;
    _cardHeight = height;

    // 拖拽后越界纠正
    _cardOrigin.x = MAX(6.0, MIN(_cardOrigin.x, bounds.size.width - width - 6.0));
    _cardOrigin.y = MAX(28.0, MIN(_cardOrigin.y, bounds.size.height - height - 12.0));

    _card.frame = CGRectMake(_cardOrigin.x, _cardOrigin.y, width, height);
    _header.frame = CGRectMake(0, 0, width, 46);

    UIView *dot = [_header viewWithTag:1001];
    dot.frame = CGRectMake(16, 19, 9, 9);
    _titleLabel.frame = CGRectMake(31, 12, width - 100, 22);
    _collapseButton.frame = CGRectMake(width - 50, 8, 42, 30);

    _tabControl.frame = CGRectMake(12, 48, width - 24, 34);
    CGFloat scrollTop = 90;
    _scroll.frame = CGRectMake(0, scrollTop, width, height - scrollTop);

    if (_collapsed) {
        _floatingButton.center = CGPointMake(CGRectGetMidX(_card.frame) + width / 2 - 26,
                                             CGRectGetMinY(_card.frame) + 26);
    }
}

#pragma mark - 手势

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.view];
    if (pan.state == UIGestureRecognizerStateBegan) {
        _cardOrigin = _card.frame.origin;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        _cardOrigin.x += translation.x;
        _cardOrigin.y += translation.y;
        [pan setTranslation:CGPointZero inView:self.view];
        [self layoutCard];
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        // 记住位置，下次打开还在原地
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setDouble:_cardOrigin.x forKey:@"xixi.panelX"];
        [d setDouble:_cardOrigin.y forKey:@"xixi.panelY"];
        [d synchronize];
    }
}

- (void)handleFloatPan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.view];
    CGPoint center = _floatingButton.center;
    center.x += translation.x;
    center.y += translation.y;
    [pan setTranslation:CGPointZero inView:self.view];
    CGRect bounds = self.view.bounds;
    center.x = MAX(30, MIN(center.x, bounds.size.width - 30));
    center.y = MAX(40, MIN(center.y, bounds.size.height - 40));
    _floatingButton.center = center;

    if (pan.state == UIGestureRecognizerStateEnded ||
        pan.state == UIGestureRecognizerStateCancelled) {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        [d setDouble:center.x forKey:@"xixi.ballX"];
        [d setDouble:center.y forKey:@"xixi.ballY"];
        [d synchronize];
    }
}

#pragma mark - 外部控制（音量键 / 其他触发）

- (void)setPanelCollapsed:(BOOL)collapsed animated:(BOOL)animated {
    if (_collapsed == collapsed) return;
    void (^apply)(void) = ^{
        self->_collapsed = collapsed;
        self->_card.hidden = collapsed;
        self->_floatingButton.hidden = !collapsed;
        if (collapsed) {
            self->_floatingButton.center = CGPointMake(CGRectGetMidX(self->_card.frame) + self->_cardWidth / 2 - 26,
                                                       CGRectGetMinY(self->_card.frame) + 26);
        }
    };
    if (animated) {
        [UIView transitionWithView:self.view duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)togglePanelVisible {
    [self setPanelCollapsed:!_collapsed animated:YES];
}

- (void)toggleCollapse {
    _collapsed = !_collapsed;
    _card.hidden = _collapsed;
    _floatingButton.hidden = !_collapsed;
    if (_collapsed) {
        _floatingButton.center = CGPointMake(CGRectGetMidX(_card.frame) + _cardWidth / 2 - 26,
                                             CGRectGetMinY(_card.frame) + 26);
    }
}

#pragma mark - 页签

- (void)onTabChanged {
    _tab = _tabControl.selectedSegmentIndex;
    [self rebuildContent];
    [self refreshDynamic];
}

- (void)rebuildContent {
    for (UIView *v in _stack.arrangedSubviews) {
        [_stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [_stack removeFromSuperview];
    _stack = nil;

    _ratioSlider = nil; _progressSlider = nil; _disturbanceSlider = nil; _delaySlider = nil;
    _ratioValueLabel = nil; _progressValueLabel = nil; _disturbanceValueLabel = nil; _delayValueLabel = nil;
    _capDiagLabel = nil;
    _videoNameLabel = nil; _videoMetaLabel = nil; _thumbView = nil;
    _liveButton = nil; _playButton = nil; _statusLabel = nil; _infoLabel = nil;
    _rotationControl = nil; _speedControl = nil; _footerLabel = nil;

    _stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    _stack.axis = UILayoutConstraintAxisVertical;
    _stack.spacing = 12.0;
    _stack.alignment = UIStackViewAlignmentFill;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_scroll addSubview:_stack];

    [NSLayoutConstraint activateConstraints:@[
        [_stack.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:16.0],
        [_stack.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-16.0],
        [_stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:12.0],
        [_stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-16.0],
        [_stack.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-32.0],
    ]];

    switch (_tab) {
        case 0: [self buildLiveTab]; break;
        case 1: [self buildMaterialTab]; break;
        case 2: [self buildEnhanceTab]; break;
        default: [self buildAdvancedTab]; break;
    }
}

#pragma mark - 通用控件

- (UILabel *)label:(NSString *)text size:(CGFloat)size color:(UIColor *)color weight:(UIFontWeight)weight {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.numberOfLines = 0;
    return l;
}

- (UIView *)switchRow:(NSString *)title value:(BOOL)on action:(void (^)(BOOL on))action {
    UILabel *label = [self label:title size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular];
    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.onTintColor = OLGreen();
    __block void (^handler)(BOOL) = [action copy];
    [sw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull act) {
        UISwitch *sender = (UISwitch *)act.sender;
        if (handler) handler(sender.isOn);
    }] forControlEvents:UIControlEventValueChanged];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, sw]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.distribution = UIStackViewDistributionEqualSpacing;
    row.spacing = 10.0;
    [label setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [sw setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return row;
}

- (UIView *)sliderRow:(NSString *)title
                value:(float)value
                  min:(float)minValue
                  max:(float)maxValue
                 step:(float)step
            valueText:(NSString *)valueText
            sliderOut:(UISlider * __strong *)sliderOut
             valueOut:(UILabel * __strong *)valueOut
               action:(void (^)(float value))action {
    UILabel *titleLabel = [self label:title size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular];
    UILabel *valueLabel = [self label:valueText size:13 color:[UIColor colorWithWhite:0.72 alpha:1.0] weight:UIFontWeightRegular];
    valueLabel.textAlignment = NSTextAlignmentRight;

    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, valueLabel]];
    head.axis = UILayoutConstraintAxisHorizontal;
    head.distribution = UIStackViewDistributionEqualSpacing;

    UISlider *slider = [UISlider new];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = value;
    slider.minimumTrackTintColor = OLBlue();

    __block void (^handler)(float) = [action copy];
    __block float blockStep = step;
    [slider addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull act) {
        UISlider *sender = (UISlider *)act.sender;
        float v = sender.value;
        if (blockStep > 0) {
            v = roundf(v / blockStep) * blockStep;
            sender.value = v;
        }
        if (handler) handler(v);
    }] forControlEvents:UIControlEventValueChanged];

    if (sliderOut) *sliderOut = slider;
    if (valueOut) *valueOut = valueLabel;

    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[head, slider]];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = 6.0;
    return column;
}

- (UISegmentedControl *)segmentedWithItems:(NSArray<NSString *> *)items selected:(NSInteger)index action:(void (^)(NSInteger index))action {
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentIndex = index;
    seg.selectedSegmentTintColor = OLBlue();
    seg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor whiteColor],
                                  NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightMedium]}
                       forState:UIControlStateSelected];
    [seg setTitleTextAttributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:0.7 alpha:1.0],
                                  NSFontAttributeName: [UIFont systemFontOfSize:12]}
                       forState:UIControlStateNormal];
    __block void (^handler)(NSInteger) = [action copy];
    __block UISegmentedControl *blockSeg = seg;
    [seg addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull act) {
        if (handler) handler(blockSeg.selectedSegmentIndex);
    }] forControlEvents:UIControlEventValueChanged];
    return seg;
}

- (UIButton *)button:(NSString *)title color:(UIColor *)color action:(void (^)(void))action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    b.backgroundColor = color;
    b.layer.cornerRadius = 11;
    b.contentEdgeInsets = UIEdgeInsetsMake(13, 0, 13, 0);
    __block void (^handler)(void) = [action copy];
    [b addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull act) {
        if (handler) handler();
    }] forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIView *)divider {
    UIView *v = [UIView new];
    v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    [v.heightAnchor constraintEqualToConstant:1.0].active = YES;
    return v;
}

#pragma mark - 直播页

- (void)buildLiveTab {
    _statusLabel = [self label:@"已就绪" size:15 color:OLGreen() weight:UIFontWeightSemibold];
    [_stack addArrangedSubview:_statusLabel];

    _infoLabel = [self label:@"" size:12 color:[UIColor colorWithWhite:0.62 alpha:1.0] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_infoLabel];

    _liveButton = [self button:@"开始直播" color:OLGreen() action:^{
        [self onLiveTapped];
    }];
    [_stack addArrangedSubview:_liveButton];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self switchRow:@"画面" value:st.videoEnabled action:^(BOOL on) {
        [OLSettings shared].videoEnabled = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"音频" value:st.audioEnabled action:^(BOOL on) {
        [OLSettings shared].audioEnabled = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"真实感" value:st.realism action:^(BOOL on) {
        [OLSettings shared].realism = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];

    [_stack addArrangedSubview:[self divider]];

    UIView *row = [self sliderRow:@"素材占比"
                            value:st.materialRatio
                              min:0.0f
                              max:1.0f
                             step:0.01f
                        valueText:[NSString stringWithFormat:@"%d%%", (int)lroundf(st.materialRatio * 100)]
                        sliderOut:&_ratioSlider
                         valueOut:&_ratioValueLabel
                           action:^(float v) {
        [OLSettings shared].materialRatio = v;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }];
    [_stack addArrangedSubview:row];

    _footerLabel = [self label:@"结束直播走「结束直播 → 立即结束」，和远程同一条路，会弹一次确认。"
                         size:11
                        color:[UIColor colorWithWhite:0.55 alpha:1.0]
                       weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_footerLabel];
}

- (void)onLiveTapped {
    OLMaterialProcessor *proc = [OLMaterialProcessor shared];
    if (proc.isLive) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"结束直播"
                                                                       message:@"确认结束本次素材直播？结束瞬间会切回真机画面。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"继续直播" style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"立即结束"
                                                 style:UIAlertActionStyleDestructive
                                               handler:^(UIAlertAction *a) {
            [[OLMaterialProcessor shared] stopLive];
            [weakSelf refreshDynamic];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [proc startLive:^(BOOL ok, NSString *info) {
        if (!ok) {
            [weakSelf toast:info ?: @"启动失败"];
        }
        [weakSelf refreshDynamic];
        [weakSelf loadThumbnail];
    }];
}

#pragma mark - 素材页

- (void)buildMaterialTab {
    UIView *thumbBox = [[UIView alloc] initWithFrame:CGRectZero];
    thumbBox.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    thumbBox.layer.cornerRadius = 10;
    thumbBox.clipsToBounds = YES;
    [thumbBox.heightAnchor constraintEqualToConstant:96.0].active = YES;

    _thumbView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _thumbView.contentMode = UIViewContentModeScaleAspectFill;
    _thumbView.clipsToBounds = YES;
    _thumbView.translatesAutoresizingMaskIntoConstraints = NO;
    [thumbBox addSubview:_thumbView];
    [NSLayoutConstraint activateConstraints:@[
        [_thumbView.leadingAnchor constraintEqualToAnchor:thumbBox.leadingAnchor],
        [_thumbView.trailingAnchor constraintEqualToAnchor:thumbBox.trailingAnchor],
        [_thumbView.topAnchor constraintEqualToAnchor:thumbBox.topAnchor],
        [_thumbView.bottomAnchor constraintEqualToAnchor:thumbBox.bottomAnchor],
    ]];
    [_stack addArrangedSubview:thumbBox];

    _videoNameLabel = [self label:@"未选择视频" size:14 color:[UIColor whiteColor] weight:UIFontWeightMedium];
    [_stack addArrangedSubview:_videoNameLabel];

    _videoMetaLabel = [self label:@"--:-- · -- MB" size:12 color:[UIColor colorWithWhite:0.6 alpha:1.0] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_videoMetaLabel];

    UIStackView *pickRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self button:@"相册视频" color:OLBlue() action:^{ [self presentPhotoPicker]; }],
        [self button:@"文件选择" color:[UIColor colorWithRed:0.16 green:0.62 blue:0.36 alpha:1.0] action:^{ [self presentFilePicker]; }],
    ]];
    pickRow.axis = UILayoutConstraintAxisHorizontal;
    pickRow.spacing = 10.0;
    pickRow.distribution = UIStackViewDistributionFillEqually;
    [_stack addArrangedSubview:pickRow];

    // 流地址：手机端拉 HLS（RTMP 请在电脑端转 HLS，或 USB 隧道转发过来）
    [_stack addArrangedSubview:[self button:@"流地址（RTMP→HLS）" color:OLRowBG() action:^{
        [self promptStreamURL];
    }]];

    // 还原（对齐参考面板里的「还原」）
    [_stack addArrangedSubview:[self button:@"还原画面参数" color:OLRowBG() action:^{
        [self resetLookSettings];
    }]];

    [_stack addArrangedSubview:[self divider]];

    // 播放控制 + 实时进度
    OLMaterialProcessor *proc = [OLMaterialProcessor shared];
    _playButton = [self button:(proc.isPlaying ? @"暂停" : @"播放") color:OLRowBG() action:^{
        [[OLMaterialProcessor shared] togglePlayPause];
        [self refreshDynamic];
    }];
    _playButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [_stack addArrangedSubview:_playButton];

    _progressValueLabel = [self label:@"00:00 / 00:00" size:12 color:[UIColor colorWithWhite:0.62 alpha:1.0] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_progressValueLabel];

    _progressSlider = [UISlider new];
    _progressSlider.minimumValue = 0.0f;
    _progressSlider.maximumValue = 1.0f;
    _progressSlider.minimumTrackTintColor = OLBlue();
    [_progressSlider addTarget:self action:@selector(onProgressTouchDown) forControlEvents:UIControlEventTouchDown];
    [_progressSlider addTarget:self action:@selector(onProgressTouchUp) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [_stack addArrangedSubview:_progressSlider];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self switchRow:@"循环播放" value:st.looping action:^(BOOL on) {
        [OLSettings shared].looping = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"镜像" value:st.mirrored action:^(BOOL on) {
        [OLSettings shared].mirrored = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"素材覆盖真机" value:st.coverRealCamera action:^(BOOL on) {
        [OLSettings shared].coverRealCamera = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"声音替换" value:st.replaceAudio action:^(BOOL on) {
        [OLSettings shared].replaceAudio = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    // 允许外放音频：默认关，勾选后素材原声才从扬声器播出（让麦克风收回）。
    // 不勾时音频走纯数字注入，扬声器完全无声。applySettingsChange 会即时启停外放。
    [_stack addArrangedSubview:[self switchRow:@"允许外放音频" value:st.allowSpeaker action:^(BOOL on) {
        [OLSettings shared].allowSpeaker = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    UILabel *rotLabel = [self label:@"旋转" size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:rotLabel];
    _rotationControl = [self segmentedWithItems:@[@"0°", @"180°"]
                                       selected:(st.rotation == 180 ? 1 : 0)
                                         action:^(NSInteger index) {
        [OLSettings shared].rotation = (index == 1) ? 180 : 0;
        [[OLMaterialProcessor shared] applySettingsChange];
    }];
    [_stack addArrangedSubview:_rotationControl];

    UILabel *speedLabel = [self label:@"播放速度" size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:speedLabel];

    NSArray<NSNumber *> *speeds = @[@0.75, @1.0, @1.25, @1.5, @2.0];
    NSInteger selected = 1;
    for (NSInteger i = 0; i < speeds.count; i++) {
        if (fabs(speeds[i].floatValue - st.playbackRate) < 0.01) { selected = i; break; }
    }
    _speedControl = [self segmentedWithItems:@[@"0.75", @"1.0", @"1.25", @"1.5", @"2.0"]
                                    selected:selected
                                      action:^(NSInteger index) {
        [[OLMaterialProcessor shared] applyPlaybackRate:speeds[index].floatValue];
        [self refreshDynamic];
    }];
    [_stack addArrangedSubview:_speedControl];

    [self loadThumbnail];
}

- (void)onProgressTouchDown {
    _draggingProgress = YES;
}

- (void)onProgressTouchUp {
    _draggingProgress = NO;
    if (_progressSlider) {
        [[OLMaterialProcessor shared] seekToRatio:_progressSlider.value];
    }
    [self refreshDynamic];
}

- (void)loadThumbnail {
    if (!_thumbView) return;
    OLMaterialProcessor *proc = [OLMaterialProcessor shared];
    if (!proc.hasVideo) {
        _thumbView.image = nil;
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIImage *image = [proc thumbnailWithSize:CGSizeMake(480, 270)];
        if (!image) return;
        OLDispatchMain(^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf && strongSelf->_thumbView) strongSelf->_thumbView.image = image;
        });
    });
}

#pragma mark - 增强页

- (void)buildEnhanceTab {
    UILabel *title = [self label:@"画面增强 · 去重模式" size:15 color:[UIColor whiteColor] weight:UIFontWeightSemibold];
    [_stack addArrangedSubview:title];
    [_stack addArrangedSubview:[self label:@"全部默认关闭；每一项都直接作用到像素/音频，不是空开关。"
                                     size:11
                                    color:[UIColor colorWithWhite:0.58 alpha:1.0]
                                   weight:UIFontWeightRegular]];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self switchRow:@"随机虚焦" value:st.randomBlur action:^(BOOL on) {
        [OLSettings shared].randomBlur = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"轻微抖动" value:(st.jitterStrength > 0.05f) action:^(BOOL on) {
        [OLSettings shared].jitterStrength = on ? 0.25f : 0.0f;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"光线漂移" value:st.lightDrift action:^(BOOL on) {
        [OLSettings shared].lightDrift = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"去重扰动" value:st.deWeight action:^(BOOL on) {
        [OLSettings shared].deWeight = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"帧抖动（重复帧）" value:st.frameJitter action:^(BOOL on) {
        [OLSettings shared].frameJitter = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"镜头脏点" value:st.lensDust action:^(BOOL on) {
        [OLSettings shared].lensDust = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"音频噪声" value:st.audioNoise action:^(BOOL on) {
        [OLSettings shared].audioNoise = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
}

#pragma mark - 高级页

- (void)buildAdvancedTab {
    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self label:@"扰动" size:15 color:[UIColor whiteColor] weight:UIFontWeightSemibold]];

    UIView *dsRow = [self sliderRow:@"扰动强度"
                              value:st.disturbanceStrength
                                min:0.0f
                                max:1.0f
                               step:0.01f
                          valueText:[NSString stringWithFormat:@"%.2f", st.disturbanceStrength]
                          sliderOut:&_disturbanceSlider
                           valueOut:&_disturbanceValueLabel
                             action:^(float v) {
        [OLSettings shared].disturbanceStrength = v;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }];
    [_stack addArrangedSubview:dsRow];

    [_stack addArrangedSubview:[self switchRow:@"抖动" value:(st.jitterStrength > 0.05f) action:^(BOOL on) {
        [OLSettings shared].jitterStrength = on ? 0.25f : 0.0f;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"去重" value:st.deWeight action:^(BOOL on) {
        [OLSettings shared].deWeight = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"光照扰动" value:st.lightDrift action:^(BOOL on) {
        [OLSettings shared].lightDrift = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    [_stack addArrangedSubview:[self divider]];

    UIView *delayRow = [self sliderRow:@"音画延迟目标"
                                 value:(float)st.audioDelayMs
                                   min:0.0f
                                   max:200.0f
                                  step:10.0f
                             valueText:[NSString stringWithFormat:@"%ldms", (long)st.audioDelayMs]
                             sliderOut:&_delaySlider
                              valueOut:&_delayValueLabel
                                action:^(float v) {
        NSInteger ms = (NSInteger)lroundf(v / 10.0f) * 10;
        ms = (NSInteger)OLClamp((CGFloat)ms, 0, 200);
        [OLSettings shared].audioDelayMs = ms;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }];
    [_stack addArrangedSubview:delayRow];

    [_stack addArrangedSubview:[self button:@"复制诊断" color:OLRowBG() action:^{
        [self copyDiagnostics];
    }]];

    // 采集链路实时计数：开播时看这里，就知道推流那条路有没有经过我们
    _capDiagLabel = [self label:@"采集诊断：-"
                           size:10
                          color:[UIColor colorWithWhite:0.55 alpha:1.0]
                         weight:UIFontWeightRegular];
    _capDiagLabel.numberOfLines = 0;
    [_stack addArrangedSubview:_capDiagLabel];

    _footerLabel = [self label:@"延迟链：素材解码 → 语音取样点后移 → 采集时间戳对齐。目标值与实际值误差 < 1 个音频回调周期。"
                         size:11
                        color:[UIColor colorWithWhite:0.55 alpha:1.0]
                       weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_footerLabel];
}

- (void)copyDiagnostics {
    OLSettings *st = [OLSettings shared];
    NSMutableString *text = [[NSMutableString alloc] initWithString:[st diagnostics]];
    OLMaterialProcessor *proc = [OLMaterialProcessor shared];
    [text appendFormat:@"live: %d  playing: %d  hasVideo: %d\n", proc.isLive, proc.isPlaying, proc.hasVideo];
    [text appendFormat:@"renderFPS: %.1f  frames: %lu\n", proc.renderFPS, (unsigned long)proc.renderedFrames];
    [text appendFormat:@"position: %@ / %@\n", OLFormatTime(proc.currentTime), OLFormatTime(proc.duration)];
    [text appendFormat:@"capturePixelFormat: %u\n", (unsigned)proc.capturePixelFormat];
    [text appendFormat:@"audioSourceReady: %d  srcRate: %.0f  srcCh: %lu\n",
     [[OLMaterialAudioSource shared] isReady],
     [[OLMaterialAudioSource shared] sourceSampleRate],
     (unsigned long)[[OLMaterialAudioSource shared] sourceChannels]];
    [text appendString:@"\n---- 采集桥 ----\n"];
    [text appendString:[[OLCaptureBridge shared] diagnostics]];
    [text appendString:@"\n"];
    [UIPasteboard generalPasteboard].string = text;
    [self toast:@"诊断信息已复制到剪贴板"];
}

#pragma mark - 刷新

- (void)onTick {
    [self refreshDynamic];
}

- (void)refreshDynamic {
    OLSettings *st = [OLSettings shared];
    OLMaterialProcessor *proc = [OLMaterialProcessor shared];

    // 顶栏指示灯
    UIView *dot = [_header viewWithTag:1001];
    if (dot) dot.backgroundColor = proc.isLive ? OLRed() : OLGreen();

    if (_statusLabel) {
        _statusLabel.text = proc.isLive ? @"直播中" : (proc.hasVideo ? @"已就绪" : @"等待素材");
        _statusLabel.textColor = proc.isLive ? OLRed() : OLGreen();
    }
    if (_liveButton) {
        [_liveButton setTitle:(proc.isLive ? @"结束直播" : @"开始直播") forState:UIControlStateNormal];
        _liveButton.backgroundColor = proc.isLive ? OLRed() : OLGreen();
    }
    if (_infoLabel) {
        _infoLabel.text = [NSString stringWithFormat:@"画面 %@ · 音频 %@ · 音画 +%ldms · 素材 %d%% · %.1ffps",
                           st.videoEnabled ? @"开" : @"关",
                           st.audioEnabled ? @"开" : @"关",
                           (long)st.audioDelayMs,
                           (int)lroundf(st.materialRatio * 100),
                           proc.renderFPS];
    }
    if (_ratioValueLabel) {
        _ratioValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(st.materialRatio * 100)];
    }
    if (_ratioSlider && fabsf(_ratioSlider.value - st.materialRatio) > 0.001f && !_ratioSlider.isTracking) {
        _ratioSlider.value = st.materialRatio;
    }

    // 素材页
    if (_videoNameLabel) {
        if (proc.isStreamMode && proc.videoURL) {
            _videoNameLabel.text = [NSString stringWithFormat:@"流: %@", proc.videoURL.absoluteString];
        } else {
            _videoNameLabel.text = proc.videoURL.lastPathComponent ?: @"未选择视频";
        }
    }
    if (_videoMetaLabel) {
        CMTime dur = proc.duration;
        double seconds = CMTimeGetSeconds(dur);
        NSString *duration = (isfinite(seconds) && seconds > 0) ? OLFormatTime(dur) : @"--:--";
        NSString *size = @"-- MB";
        NSURL *url = proc.videoURL;
        if (url) {
            NSNumber *fileSize = nil;
            [url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:NULL];
            if (fileSize) size = [NSString stringWithFormat:@"%.1f MB", fileSize.doubleValue / 1024.0 / 1024.0];
        }
        _videoMetaLabel.text = [NSString stringWithFormat:@"%@ · %@", duration, size];
    }
    if (_playButton) {
        [_playButton setTitle:(proc.isPlaying ? @"暂停" : @"播放") forState:UIControlStateNormal];
    }
    if (_progressSlider) {
        double total = CMTimeGetSeconds(proc.duration);
        double current = CMTimeGetSeconds(proc.currentTime);
        if (isfinite(total) && total > 0) {
            if (!_draggingProgress) {
                _progressSlider.value = (float)OLClamp(current / total, 0, 1);
            }
        } else {
            _progressSlider.value = 0.0f;
        }
        if (_progressValueLabel) {
            _progressValueLabel.text = [NSString stringWithFormat:@"%@ / %@",
                                        OLFormatTime(proc.currentTime),
                                        (isfinite(total) && total > 0) ? OLFormatTime(proc.duration) : @"--:--"];
        }
    }
    if (_disturbanceValueLabel) {
        _disturbanceValueLabel.text = [NSString stringWithFormat:@"%.2f", st.disturbanceStrength];
    }
    if (_delayValueLabel) {
        _delayValueLabel.text = [NSString stringWithFormat:@"%ldms", (long)st.audioDelayMs];
    }
    if (_capDiagLabel) {
        _capDiagLabel.text = [@"采集诊断：" stringByAppendingString:[[OLCaptureBridge shared] diagnostics]];
    }
}

- (void)toast:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                  message:text
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 素材选择

// 网络拉流：手机端拉 HLS（电脑端把 RTMP 转 HLS，或 USB 隧道转发过来）
- (void)promptStreamURL {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"网络拉流"
                         message:@"填 HLS 地址（.m3u8）。电脑端一行命令即可把 RTMP 转 HLS：\nffmpeg -i rtmp://... -f hls -hls_time 1 out.m3u8"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"http://192.168.1.10:8080/live/x.m3u8";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"连接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *text = alert.textFields.firstObject.text;
        text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSURL *url = text.length ? [NSURL URLWithString:text] : nil;
        if (!url) { [weakSelf toast:@"地址无效"]; return; }
        [[OLMaterialProcessor shared] loadStreamURL:url completion:^(BOOL ok, NSString *info) {
            if (!ok) [weakSelf toast:info ?: @"连接失败"];
            [weakSelf refreshDynamic];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 还原：把画面相关参数复位（不动素材本身）
- (void)resetLookSettings {
    OLSettings *st = [OLSettings shared];
    st.mirrored = YES;
    st.rotation = 0;
    st.materialRatio = 1.0f;
    st.jitterStrength = 0.25f;
    st.playbackRate = 1.0f;
    st.randomBlur = NO;
    st.lightDrift = NO;
    st.deWeight = NO;
    st.frameJitter = NO;
    st.lensDust = NO;
    st.audioNoise = NO;
    st.disturbanceStrength = 0.55f;
    st.audioDelayMs = 40;
    [[OLMaterialProcessor shared] applySettingsChange];
    [self refreshDynamic];
    [self toast:@"画面参数已还原"];
}

- (void)presentPhotoPicker {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter videosFilter];
    config.selectionLimit = 1;
    config.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (results.count == 0) return;

    PHPickerResult *result = results.firstObject;
    NSItemProvider *provider = result.itemProvider;
    __weak typeof(self) weakSelf = self;

    void (^handle)(NSURL *, NSError *) = ^(NSURL *url, NSError *error) {
        if (!url) {
            OLDispatchMain(^{ [weakSelf toast:@"读取相册视频失败"]; });
            return;
        }
        NSURL *local = OLImportVideoURL(url, provider.suggestedName);
        OLDispatchMain(^{
            if (!local) { [weakSelf toast:@"导入素材失败"]; return; }
            [[OLMaterialProcessor shared] loadVideoURL:local completion:^(BOOL ok, NSString *info) {
                if (!ok) [weakSelf toast:info ?: @"加载失败"];
                [weakSelf refreshDynamic];
                [weakSelf loadThumbnail];
            }];
        });
    };

    if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier completionHandler:handle];
    } else if ([provider hasItemConformingToTypeIdentifier:@"public.movie"]) {
        [provider loadFileRepresentationForTypeIdentifier:@"public.movie" completionHandler:handle];
    }
}

- (void)presentFilePicker {
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeMovie] asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    NSURL *local = OLImportVideoURL(url, url.lastPathComponent);
    if (!local) { [self toast:@"导入素材失败"]; return; }
    __weak typeof(self) weakSelf = self;
    [[OLMaterialProcessor shared] loadVideoURL:local completion:^(BOOL ok, NSString *info) {
        if (!ok) [weakSelf toast:info ?: @"加载失败"];
        [weakSelf refreshDynamic];
        [weakSelf loadThumbnail];
    }];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    OLLog(@"file picker cancelled");
}

@end
