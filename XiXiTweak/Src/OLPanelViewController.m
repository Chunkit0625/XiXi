//
//  OLPanelViewController.m
//  xixi
//
//  四页签悬浮控制面板（UIKit 重写原 SwiftUI 版 OwnLiveControlPanel）：
//    直播页：开始/结束直播、画面/音频/真实感、素材占比、音画延迟显示、结束确认
//    素材页：相册+文件选择、取消素材、缩略图、播放/暂停+实时进度、面板内流地址输入、
//            循环/镜像/覆盖真机/声音替换/允许外放音频、旋转 0/180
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
                                     UITextFieldDelegate,
                                     UIGestureRecognizerDelegate> {
    UIView *_card;
    UIView *_header;
    UIButton *_floatingButton;

    UILabel *_titleLabel;
    UILabel *_headerStatusLabel;      // 顶栏常驻直播状态（所有页签可见）
    UILabel *_statusLabel;
    UILabel *_infoLabel;
    UILabel *_liveSourceLabel;
    UILabel *_footerLabel;
    UILabel *_capDiagLabel;

    UIButton *_collapseButton;
    UIButton *_liveButton;
    UIButton *_playButton;

    UISegmentedControl *_tabControl;
    UISegmentedControl *_rotationControl;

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
    UILabel *_thumbEmptyLabel;
    UIImageView *_thumbView;
    UITextField *_streamField;
    UIButton *_streamToggleBtn;
    UIView *_streamExpandView;

    NSTimer *_timer;
    NSInteger _tab;
    BOOL _collapsed;
    BOOL _draggingProgress;
    BOOL _streamExpanded;
    BOOL _vcKeyboardActive;
    CGFloat _keyboardTop;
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
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKeyboardChange:)
                                                 name:UIKeyboardWillChangeFrameNotification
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

- (void)onKeyboardChange:(NSNotification *)note {
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    _keyboardTop = (endFrame.origin.y < screenH - 10.0) ? CGRectGetMinY(endFrame) : 0;
    [self layoutCard];
    if (_keyboardTop > 0 && _streamField.isEditing && _scroll) {
        CGRect r = [_streamField convertRect:_streamField.bounds toView:_scroll];
        [_scroll scrollRectToVisible:CGRectInset(r, 0, -24) animated:YES];
    }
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

    // 顶栏常驻状态胶囊：切到任何页签都能看到是否在播
    _headerStatusLabel = [UILabel new];
    _headerStatusLabel.text = @"待机";
    _headerStatusLabel.textColor = [UIColor whiteColor];
    _headerStatusLabel.backgroundColor = [UIColor colorWithRed:0.20 green:0.80 blue:0.42 alpha:0.22];
    _headerStatusLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
    _headerStatusLabel.textAlignment = NSTextAlignmentCenter;
    _headerStatusLabel.layer.cornerRadius = 10;
    _headerStatusLabel.clipsToBounds = YES;
    [_header addSubview:_headerStatusLabel];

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

// 小球位置优先用用户拖过并保存的坐标；没拖过才跟随面板顶边。
// 避免 layoutCard / 收起面板时把已拖走的小球强行拉回右上角。
- (CGPoint)ballCenter {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    CGPoint saved = CGPointMake([d doubleForKey:@"xixi.ballX"], [d doubleForKey:@"xixi.ballY"]);
    if (saved.x > 0 && saved.y > 0) return saved;
    return CGPointMake(CGRectGetMidX(_card.frame) + _cardWidth / 2 - 26,
                       CGRectGetMinY(_card.frame) + 26);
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

    // 输入流地址时若被键盘遮挡，临时压低面板高度，让输入框始终可见
    CGFloat visibleHeight = height;
    if (_vcKeyboardActive && _keyboardTop > 0) {
        visibleHeight = MIN(height, MAX(280.0, _keyboardTop - _cardOrigin.y - 16.0));
    }

    _card.frame = CGRectMake(_cardOrigin.x, _cardOrigin.y, width, visibleHeight);
    _header.frame = CGRectMake(0, 0, width, 46);

    UIView *dot = [_header viewWithTag:1001];
    dot.frame = CGRectMake(16, 19, 9, 9);
    _titleLabel.frame = CGRectMake(31, 12, width - 180, 22);
    _headerStatusLabel.frame = CGRectMake(width - 152, 13, 96, 20);
    _collapseButton.frame = CGRectMake(width - 50, 8, 42, 30);

    _tabControl.frame = CGRectMake(12, 48, width - 24, 34);
    CGFloat scrollTop = 90;
    _scroll.frame = CGRectMake(0, scrollTop, width, visibleHeight - scrollTop);

    if (_collapsed) {
        _floatingButton.center = [self ballCenter];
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
        // 同步面板锚点：展开面板时从球体所在位置展开，而不是跳回右上角
        _cardOrigin = CGPointMake(center.x - _cardWidth / 2 + 26, center.y - 26);
        [d setDouble:_cardOrigin.x forKey:@"xixi.panelX"];
        [d setDouble:_cardOrigin.y forKey:@"xixi.panelY"];
        [d synchronize];
        [self layoutCard];
        _floatingButton.center = center;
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
            self->_floatingButton.center = [self ballCenter];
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
        _floatingButton.center = [self ballCenter];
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
    _videoNameLabel = nil; _videoMetaLabel = nil; _thumbView = nil; _thumbEmptyLabel = nil;
    _streamField = nil; _streamToggleBtn = nil; _streamExpandView = nil; _streamExpanded = NO;
    _liveButton = nil; _playButton = nil; _statusLabel = nil; _infoLabel = nil;
    _liveSourceLabel = nil;
    _rotationControl = nil; _footerLabel = nil;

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

- (UILabel *)sectionTitle:(NSString *)text {
    return [self label:text size:13 color:[UIColor colorWithWhite:0.86 alpha:1.0] weight:UIFontWeightSemibold];
}

- (UILabel *)sectionNote:(NSString *)text {
    return [self label:text size:11 color:[UIColor colorWithWhite:0.55 alpha:1.0] weight:UIFontWeightRegular];
}

- (UIView *)cardWithViews:(NSArray<UIView *> *)views spacing:(CGFloat)spacing padding:(CGFloat)pad {
    UIStackView *inner = [[UIStackView alloc] initWithArrangedSubviews:views];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = spacing;
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *card = [UIView new];
    card.backgroundColor = OLRowBG();
    card.layer.cornerRadius = 14;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:pad],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-pad],
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:pad],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-pad],
    ]];
    return card;
}

- (UIView *)switchRow:(NSString *)title note:(NSString *)note value:(BOOL)on action:(void (^)(BOOL on))action {
    UISwitch *sw = [UISwitch new];
    sw.on = on;
    sw.onTintColor = OLGreen();
    __block void (^handler)(BOOL) = [action copy];
    [sw addAction:[UIAction actionWithHandler:^(__kindof UIAction * _Nonnull act) {
        UISwitch *sender = (UISwitch *)act.sender;
        if (handler) handler(sender.isOn);
    }] forControlEvents:UIControlEventValueChanged];
    [sw setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [sw setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *left = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:title size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular],
        [self sectionNote:note]
    ]];
    left.axis = UILayoutConstraintAxisVertical;
    left.spacing = 2.0;
    [left setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[left, sw]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10.0;
    return row;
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
    // 主操作卡：状态 + 当前素材 + 开播按钮
    _statusLabel = [self label:@"已就绪" size:15 color:OLGreen() weight:UIFontWeightSemibold];
    _liveSourceLabel = [self label:@"未选择视频" size:12 color:[UIColor colorWithWhite:0.58 alpha:1.0] weight:UIFontWeightRegular];
    _liveButton = [self button:@"开始直播" color:OLGreen() action:^{
        [self onLiveTapped];
    }];
    _liveButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [_stack addArrangedSubview:[self cardWithViews:@[_statusLabel, _liveSourceLabel, _liveButton]
                                           spacing:10 padding:14]];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self sectionTitle:@"画面与音频"]];
    [_stack addArrangedSubview:[self switchRow:@"画面" note:@"关闭时透传真机摄像头" value:st.videoEnabled action:^(BOOL on) {
        [OLSettings shared].videoEnabled = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"音频" note:@"素材音轨 / 麦克风输出" value:st.audioEnabled action:^(BOOL on) {
        [OLSettings shared].audioEnabled = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"真实感" note:@"扰动整体压到 45%，画面更自然" value:st.realism action:^(BOOL on) {
        [OLSettings shared].realism = on;
        [[OLMaterialProcessor shared] applySettingsChange];
        [self refreshDynamic];
    }]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"素材占比"]];
    UIView *row = [self sliderRow:@"混合比例"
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
    [_stack addArrangedSubview:[self sectionNote:@"100% = 纯素材；调低可与真机画面叠加（需关闭「素材覆盖真机」）。"]];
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
    [_stack addArrangedSubview:[self sectionTitle:@"素材来源"]];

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
    _thumbEmptyLabel = [self label:@"点下方选视频，或展开网络流地址"
                              size:12
                             color:[UIColor colorWithWhite:0.45 alpha:1.0]
                            weight:UIFontWeightRegular];
    _thumbEmptyLabel.textAlignment = NSTextAlignmentCenter;
    _thumbEmptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [thumbBox addSubview:_thumbEmptyLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_thumbView.leadingAnchor constraintEqualToAnchor:thumbBox.leadingAnchor],
        [_thumbView.trailingAnchor constraintEqualToAnchor:thumbBox.trailingAnchor],
        [_thumbView.topAnchor constraintEqualToAnchor:thumbBox.topAnchor],
        [_thumbView.bottomAnchor constraintEqualToAnchor:thumbBox.bottomAnchor],
        [_thumbEmptyLabel.centerXAnchor constraintEqualToAnchor:thumbBox.centerXAnchor],
        [_thumbEmptyLabel.centerYAnchor constraintEqualToAnchor:thumbBox.centerYAnchor],
    ]];
    [_stack addArrangedSubview:thumbBox];

    // 素材名右侧放次级「取消素材」，不占主按钮排
    UIButton *clearBtn = [self button:@"取消素材" color:OLRowBG() action:^{ [self clearMaterial]; }];
    clearBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [clearBtn setTitleColor:OLRed() forState:UIControlStateNormal];
    clearBtn.contentEdgeInsets = UIEdgeInsetsMake(6, 6, 6, 6);
    [clearBtn.widthAnchor constraintEqualToConstant:72.0].active = YES;
    _videoNameLabel = [self label:@"未选择视频" size:14 color:[UIColor whiteColor] weight:UIFontWeightMedium];
    UIStackView *nameRow = [[UIStackView alloc] initWithArrangedSubviews:@[_videoNameLabel, clearBtn]];
    nameRow.axis = UILayoutConstraintAxisHorizontal;
    nameRow.alignment = UIStackViewAlignmentCenter;
    nameRow.spacing = 8.0;
    [_stack addArrangedSubview:nameRow];

    _videoMetaLabel = [self label:@"--:-- · -- MB" size:12 color:[UIColor colorWithWhite:0.6 alpha:1.0] weight:UIFontWeightRegular];
    [_stack addArrangedSubview:_videoMetaLabel];

    UIButton *albumBtn = [self button:@"相册视频" color:OLBlue() action:^{ [self presentPhotoPicker]; }];
    UIButton *fileBtn = [self button:@"文件选择" color:[UIColor colorWithRed:0.16 green:0.62 blue:0.36 alpha:1.0] action:^{ [self presentFilePicker]; }];
    albumBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    fileBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    UIStackView *pickRow = [[UIStackView alloc] initWithArrangedSubviews:@[albumBtn, fileBtn]];
    pickRow.axis = UILayoutConstraintAxisHorizontal;
    pickRow.spacing = 8.0;
    pickRow.distribution = UIStackViewDistributionFillEqually;
    [_stack addArrangedSubview:pickRow];

    // 网络流地址：默认折叠成一行，展开后才显示输入框（低频功能不挤占播放控制）
    _streamToggleBtn = [self button:@"网络流地址 ▸ 粘贴 / 手输" color:OLRowBG() action:^{
        [self setStreamExpanded:!self->_streamExpanded];
    }];
    _streamToggleBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _streamToggleBtn.contentEdgeInsets = UIEdgeInsetsMake(10, 0, 10, 0);
    [_stack addArrangedSubview:_streamToggleBtn];

    UIView *streamRow = [UIView new];
    streamRow.backgroundColor = OLRowBG();
    streamRow.layer.cornerRadius = 10;
    [streamRow.heightAnchor constraintEqualToConstant:40.0].active = YES;
    _streamField = [UITextField new];
    _streamField.placeholder = @"手输或粘贴 http://.../live.m3u8";
    _streamField.textColor = [UIColor whiteColor];
    _streamField.font = [UIFont systemFontOfSize:13];
    _streamField.keyboardType = UIKeyboardTypeURL;
    _streamField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _streamField.autocorrectionType = UITextAutocorrectionTypeNo;
    _streamField.spellCheckingType = UITextSpellCheckingTypeNo;
    _streamField.returnKeyType = UIReturnKeyGo;
    _streamField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _streamField.delegate = self;
    _streamField.translatesAutoresizingMaskIntoConstraints = NO;
    [streamRow addSubview:_streamField];
    [NSLayoutConstraint activateConstraints:@[
        [_streamField.leadingAnchor constraintEqualToAnchor:streamRow.leadingAnchor constant:10.0],
        [_streamField.trailingAnchor constraintEqualToAnchor:streamRow.trailingAnchor constant:-10.0],
        [_streamField.topAnchor constraintEqualToAnchor:streamRow.topAnchor],
        [_streamField.bottomAnchor constraintEqualToAnchor:streamRow.bottomAnchor],
    ]];

    UIButton *connBtn = [self button:@"连接" color:OLBlue() action:^{ [self connectStreamFromField]; }];
    connBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    __weak typeof(self) weakSelf = self;
    __weak UIButton *weakPasteBtn = nil;
    UIButton *pasteBtn = [self button:@"粘贴剪贴板" color:OLRowBG() action:^{
        OLPanelViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSString *clip = [UIPasteboard generalPasteboard].string;
        if (!clip.length) { [strongSelf toast:@"剪贴板里没有文本"]; return; }
        NSString *url = [clip stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        strongSelf->_streamField.text = url;
        UIButton *strongPasteBtn = weakPasteBtn;
        [strongPasteBtn setTitle:@"已粘贴 ✓" forState:UIControlStateNormal];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [strongPasteBtn setTitle:@"粘贴剪贴板" forState:UIControlStateNormal];
        });
    }];
    weakPasteBtn = pasteBtn;
    pasteBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    UIStackView *streamBtns = [[UIStackView alloc] initWithArrangedSubviews:@[connBtn, pasteBtn]];
    streamBtns.axis = UILayoutConstraintAxisHorizontal;
    streamBtns.spacing = 8.0;
    streamBtns.distribution = UIStackViewDistributionFillEqually;

    UIStackView *streamExpand = [[UIStackView alloc] initWithArrangedSubviews:@[
        streamRow, streamBtns,
        [self sectionNote:@"支持 .m3u8 / http 直链，输完点「连接」或键盘「前往」。"],
    ]];
    streamExpand.axis = UILayoutConstraintAxisVertical;
    streamExpand.spacing = 10.0;
    streamExpand.hidden = YES;
    _streamExpandView = streamExpand;
    [_stack addArrangedSubview:streamExpand];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"播放"]];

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

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"画面与声音"]];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self switchRow:@"循环播放" note:@"播完自动从头开始" value:st.looping action:^(BOOL on) {
        [OLSettings shared].looping = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"镜像" note:@"与前置摄像头方向一致" value:st.mirrored action:^(BOOL on) {
        [OLSettings shared].mirrored = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"素材覆盖真机" note:@"完全用素材画面，不混摄像头" value:st.coverRealCamera action:^(BOOL on) {
        [OLSettings shared].coverRealCamera = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"声音替换" note:@"用素材原声顶掉麦克风" value:st.replaceAudio action:^(BOOL on) {
        [OLSettings shared].replaceAudio = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    // 允许外放音频：默认关，勾选后素材原声才从扬声器播出（让麦克风收回）。
    // 不勾时音频走纯数字注入，扬声器完全无声。applySettingsChange 会即时启停外放。
    [_stack addArrangedSubview:[self switchRow:@"允许外放音频" note:@"勾选后素材原声从扬声器播出" value:st.allowSpeaker action:^(BOOL on) {
        [OLSettings shared].allowSpeaker = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"画面变换"]];

    [_stack addArrangedSubview:[self label:@"旋转" size:14 color:[UIColor whiteColor] weight:UIFontWeightRegular]];
    _rotationControl = [self segmentedWithItems:@[@"0°", @"180°"]
                                       selected:(st.rotation == 180 ? 1 : 0)
                                         action:^(NSInteger index) {
        [OLSettings shared].rotation = (index == 1) ? 180 : 0;
        [[OLMaterialProcessor shared] applySettingsChange];
    }];
    [_stack addArrangedSubview:_rotationControl];

    // 播放速度选择已移除，素材固定按 1.0 播放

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
        _thumbEmptyLabel.hidden = NO;
        return;
    }
    _thumbEmptyLabel.hidden = YES;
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
    [_stack addArrangedSubview:[self sectionTitle:@"自然系"]];
    [_stack addArrangedSubview:[self sectionNote:@"模拟手持拍摄的轻微不规则；全部默认关闭。"]];

    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self switchRow:@"随机虚焦" note:@"偶尔短暂失焦，像自动对焦" value:st.randomBlur action:^(BOOL on) {
        [OLSettings shared].randomBlur = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"轻微抖动" note:@"固定强度 0.25；全局强度在「高级」页" value:(st.jitterStrength > 0.05f) action:^(BOOL on) {
        [OLSettings shared].jitterStrength = on ? 0.25f : 0.0f;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"光线漂移" note:@"亮度与色温缓慢起伏" value:st.lightDrift action:^(BOOL on) {
        [OLSettings shared].lightDrift = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"镜头脏点" note:@"画面边缘叠加少量灰尘" value:st.lensDust action:^(BOOL on) {
        [OLSettings shared].lensDust = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"去重系"]];
    [_stack addArrangedSubview:[self sectionNote:@"用于平台重复内容比对，画质会略降。"]];
    [_stack addArrangedSubview:[self switchRow:@"去重扰动" note:@"像素级微小扰动" value:st.deWeight action:^(BOOL on) {
        [OLSettings shared].deWeight = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];
    [_stack addArrangedSubview:[self switchRow:@"帧抖动（重复帧）" note:@"偶发重复上一帧" value:st.frameJitter action:^(BOOL on) {
        [OLSettings shared].frameJitter = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"音频"]];
    [_stack addArrangedSubview:[self switchRow:@"音频噪声" note:@"给素材音轨叠加设备底噪" value:st.audioNoise action:^(BOOL on) {
        [OLSettings shared].audioNoise = on;
        [[OLMaterialProcessor shared] applySettingsChange];
    }]];

    __weak typeof(self) weakSelf = self;
    UIButton *gotoAdvBtn = [self button:@"去「高级」页调强度与延迟 →" color:OLRowBG() action:^{
        OLPanelViewController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_tabControl.selectedSegmentIndex = 3;
        [strongSelf onTabChanged];
    }];
    gotoAdvBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [_stack addArrangedSubview:gotoAdvBtn];
}

#pragma mark - 高级页

- (void)buildAdvancedTab {
    OLSettings *st = [OLSettings shared];
    [_stack addArrangedSubview:[self sectionTitle:@"强度"]];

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
    [_stack addArrangedSubview:[self cardWithViews:@[
        dsRow,
        [self sectionNote:@"同时作用于「增强」页各开关；开「真实感」时再乘 0.45。"],
    ] spacing:8 padding:12]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"音画同步"]];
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
    [_stack addArrangedSubview:[self cardWithViews:@[
        delayRow,
        [self sectionNote:@"口型不同步就 ±10ms 微调。"],
    ] spacing:8 padding:12]];

    [_stack addArrangedSubview:[self divider]];
    [_stack addArrangedSubview:[self sectionTitle:@"诊断"]];

    UIButton *copyBtn = [self button:@"复制诊断" color:OLBlue() action:^{
        [self copyDiagnostics];
    }];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];

    // 采集链路实时计数：开播时看这里，就知道推流那条路有没有经过我们
    _capDiagLabel = [self label:@"采集诊断：-"
                           size:11
                          color:[UIColor colorWithWhite:0.65 alpha:1.0]
                         weight:UIFontWeightRegular];
    _capDiagLabel.numberOfLines = 0;
    [_stack addArrangedSubview:[self cardWithViews:@[
        copyBtn, _capDiagLabel,
        [self sectionNote:@"点「复制诊断」导出完整参数与采集链路信息。"],
    ] spacing:10 padding:12]];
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

    // 顶栏指示灯 + 常驻状态胶囊（所有页签都能看到是否在播）
    UIView *dot = [_header viewWithTag:1001];
    if (dot) dot.backgroundColor = proc.isLive ? OLRed() : OLGreen();
    if (_headerStatusLabel) {
        NSString *hs = proc.isLive
            ? [NSString stringWithFormat:@"直播中 · %.0ffps", proc.renderFPS]
            : @"待机";
        if (![_headerStatusLabel.text isEqualToString:hs]) _headerStatusLabel.text = hs;
        _headerStatusLabel.backgroundColor = proc.isLive
            ? [UIColor colorWithRed:0.95 green:0.26 blue:0.26 alpha:0.22]
            : [UIColor colorWithRed:0.20 green:0.80 blue:0.42 alpha:0.22];
    }

    if (_statusLabel) {
        NSString *s = proc.isLive ? @"直播中" : (proc.hasVideo ? @"已就绪" : @"等待素材");
        if (![_statusLabel.text isEqualToString:s]) _statusLabel.text = s;
        _statusLabel.textColor = proc.isLive ? OLRed() : OLGreen();
    }
    if (_liveSourceLabel) {
        NSString *src = @"当前：未选择视频";
        if (proc.isStreamMode && proc.videoURL) {
            src = [NSString stringWithFormat:@"当前：流 %@", proc.videoURL.absoluteString];
        } else if (proc.videoURL.lastPathComponent) {
            src = [NSString stringWithFormat:@"当前：%@", proc.videoURL.lastPathComponent];
        }
        if (![_liveSourceLabel.text isEqualToString:src]) _liveSourceLabel.text = src;
    }
    if (_liveButton) {
        [_liveButton setTitle:(proc.isLive ? @"结束直播" : @"开始直播") forState:UIControlStateNormal];
        _liveButton.backgroundColor = proc.isLive ? OLRed() : OLGreen();
    }
    if (_infoLabel) {
        _infoLabel.text = [NSString stringWithFormat:@"画面 %@ · 音频 %@ · 占比 %d%% · +%ldms",
                           st.videoEnabled ? @"开" : @"关",
                           st.audioEnabled ? @"开" : @"关",
                           (int)lroundf(st.materialRatio * 100),
                           (long)st.audioDelayMs];
    }
    if (_ratioValueLabel) {
        _ratioValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf(st.materialRatio * 100)];
    }
    if (_ratioSlider && fabsf(_ratioSlider.value - st.materialRatio) > 0.001f && !_ratioSlider.isTracking) {
        _ratioSlider.value = st.materialRatio;
    }

    // 素材页（仅文本变化时赋值，避免 0.25s 定时刷新造成重绘抖动）
    if (_videoNameLabel) {
        NSString *name = (proc.isStreamMode && proc.videoURL)
            ? [NSString stringWithFormat:@"流: %@", proc.videoURL.absoluteString]
            : (proc.videoURL.lastPathComponent ?: @"未选择视频");
        if (![_videoNameLabel.text isEqualToString:name]) _videoNameLabel.text = name;
    }
    if (_streamField && !_streamField.isEditing && proc.isStreamMode && proc.videoURL) {
        NSString *text = proc.videoURL.absoluteString;
        if (![_streamField.text isEqualToString:text]) _streamField.text = text;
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
        NSString *meta = [NSString stringWithFormat:@"%@ · %@", duration, size];
        if (![_videoMetaLabel.text isEqualToString:meta]) _videoMetaLabel.text = meta;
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
        NSString *diag = [@"采集诊断：" stringByAppendingString:[[OLCaptureBridge shared] diagnostics]];
        if (![_capDiagLabel.text isEqualToString:diag]) _capDiagLabel.text = diag;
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

#pragma mark - 流地址输入 / 素材清除

- (void)setStreamExpanded:(BOOL)expanded {
    _streamExpanded = expanded;
    if (!expanded) {
        [_streamField resignFirstResponder];
        [[OLOverlayManager shared] setKeyboardInputActive:NO];
    }
    _streamExpandView.hidden = !expanded;
    [_streamToggleBtn setTitle:(expanded ? @"网络流地址 ▾ 收起" : @"网络流地址 ▸ 粘贴 / 手输")
                      forState:UIControlStateNormal];
}

// 必须在成为第一响应者之前放开 keyWindow，否则 UITextField 会拒绝弹出键盘
- (BOOL)textFieldShouldBeginEditing:(UITextField *)textField {
    _vcKeyboardActive = YES;
    [[OLOverlayManager shared] setKeyboardInputActive:YES];
    return YES;
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    _vcKeyboardActive = YES;
    [[OLOverlayManager shared] setKeyboardInputActive:YES];
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    _vcKeyboardActive = NO;
    _keyboardTop = 0;
    [self layoutCard];
    [[OLOverlayManager shared] setKeyboardInputActive:NO];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    [self connectStreamFromField];
    return YES;
}

// 面板内输入/粘贴的流地址 → 拉流播放
- (void)connectStreamFromField {
    [_streamField resignFirstResponder];
    [[OLOverlayManager shared] setKeyboardInputActive:NO];
    NSString *text = _streamField.text;
    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!text.length) { [self toast:@"请先输入或粘贴流地址"]; return; }
    if ([text.lowercaseString hasPrefix:@"rtmp://"]) {
        [self toast:@"RTMP 需先在电脑端转成 HLS（.m3u8）后再连接"];
        return;
    }
    if (![text containsString:@"://"]) text = [@"http://" stringByAppendingString:text];
    NSURL *url = [NSURL URLWithString:text];
    if (!url || !url.scheme.length || !url.host.length) { [self toast:@"地址无效，请检查后重试"]; return; }
    __weak typeof(self) weakSelf = self;
    [[OLMaterialProcessor shared] loadStreamURL:url completion:^(BOOL ok, NSString *info) {
        if (!ok) { [weakSelf toast:info ?: @"连接失败"]; return; }
        [weakSelf setStreamExpanded:NO];   // 连上后自动收起，素材页恢复紧凑
        [weakSelf refreshDynamic];
        [weakSelf loadThumbnail];
        [weakSelf toast:@"已连接流地址"];
    }];
}

// 取消已选择的视频/流素材；直播中先确认，避免误点直接断播
- (void)clearMaterial {
    if ([OLMaterialProcessor shared].isLive) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"取消素材"
                             message:@"当前正在直播，取消素材会同时结束直播并切回真机画面，继续？"
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"继续直播" style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消并结束"
                                                 style:UIAlertActionStyleDestructive
                                               handler:^(UIAlertAction *a) {
            [weakSelf doClearMaterial];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self doClearMaterial];
}

- (void)doClearMaterial {
    [[OLMaterialProcessor shared] unload];
    OLSettings *st = [OLSettings shared];
    st.videoPath = nil;
    [st persist];
    [self loadThumbnail];
    [self refreshDynamic];
    [self toast:@"已取消已选素材"];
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
