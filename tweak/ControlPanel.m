//
//  ControlPanel.m
//  ipatool 注入用 dylib：应用内悬浮窗 + 小面板，操作「文件导入导出」。
//
//  设计要点：
//    1. 自己建一个高层级 UIWindow（canBecomeKeyWindow = NO）：
//       不抢 App 的 keyWindow，空白区域的触摸直接穿透给 App，不影响正常操作；面板展开时会临时铺一层透明层接住「点空白处收起」，收起后即撤掉。
//    2. 与各功能只用「通知 + NSUserDefaults」通信（见 IPATControlShared.h）：
//       三个功能默认合编在同一个 IPATool.dylib 里，通信方式不变；
//       面板可以单独注入，也允许只开其中一个功能，谁先加载都行。
//    3. 各功能把自己支持的开关注册给面板，面板按注册结果动态生成界面，
//       所以以后加新功能不用改这个文件。
//    4. 注册里除了开关(switch)、分段(segment)，还支持动作行(action)：
//       整行可点，点了收起面板并转发给功能侧（比如「导出文件」要弹系统界面，
//       面板挡在上面会点不到，所以功能侧还可以发 IPATControlVisibility 让面板先躲开）。
//
//  可通过 Info.plist 的 IPAToolControl 字典调整：
//    Enabled(bool)   默认 YES；NO 表示完全不注入悬浮窗
//    Title(string)   悬浮按钮上的文字，默认 "IPAT"
//    Expanded(bool)  默认 NO；YES 表示启动就展开面板
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "IPATControlShared.h"

/// build.sh 会把 tweak/AppIcon20x20@2x.png 转成 C 字节数组编译进 dylib
extern UIImage *IPAToolIconImage(void);

#define IPATCpLog(fmt, ...) do { \
    NSString *__ipat_line = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    NSLog(@"[ipatool-panel] %@", __ipat_line); \
    IPATAppendLogLine(__ipat_line); \
} while (0)

#pragma mark - 布局常量

static const CGFloat IPATCpButtonHeight = 34.0;
static const CGFloat IPATCpPanelWidth = 276.0;
static const CGFloat IPATCpInset = 14.0;
static const CGFloat IPATCpTitleHeight = 42.0;
static const CGFloat IPATCpHeaderHeight = 30.0;
static const CGFloat IPATCpRowHeight = 40.0;
static const CGFloat IPATCpNoteHeight = 15.0;

/// 面板行模型里额外记的「这一行属于哪个功能」，不属于跨 dylib 约定
static NSString *const IPATCpRowFeature = @"ipatool.feature";

#pragma mark - 配置

static NSDictionary *IPATCpConfig(void) {
    static NSDictionary *cfg;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id value = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"IPAToolControl"];
        cfg = [value isKindOfClass:[NSDictionary class]] ? value : @{};
    });
    return cfg;
}

static BOOL IPATCpConfigBool(NSString *key, BOOL fallback) {
    id value = IPATCpConfig()[key];
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

static NSString *IPATCpConfigString(NSString *key, NSString *fallback) {
    id value = IPATCpConfig()[key];
    return [value isKindOfClass:[NSString class]] ? value : fallback;
}

#pragma mark - NSUserDefaults 读写（面板改过的值都落在这里，功能侧来读）

static id IPATCpStored(NSString *key, id fallback) {
    if (key.length == 0) return fallback;
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return value ?: fallback;
}

static BOOL IPATCpStoredBool(NSString *key, BOOL fallback) {
    id value = IPATCpStored(key, nil);
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

static NSString *IPATCpStoredString(NSString *key, NSString *fallback) {
    id value = IPATCpStored(key, nil);
    return [value isKindOfClass:[NSString class]] ? value : fallback;
}

static void IPATCpStore(NSString *key, id value) {
    if (key.length == 0 || !value) return;
    [[NSUserDefaults standardUserDefaults] setObject:value forKey:key];
}

#pragma mark - 取当前场景（iOS 13+ 一个 App 可能有多个 scene）

/// requireActive = YES：只要已经在前台的 scene。挂到没激活的 scene 上窗口
/// 根本不显示（表现就是第一次进游戏看不到悬浮按钮，切后台再回来才出现）
static UIWindowScene *IPATCpActiveWindowScene(BOOL requireActive) {
    UIWindowScene *foreground = nil;
    UIWindowScene *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState == UISceneActivationStateForegroundActive) {
                foreground = windowScene;
                break;
            }
            if (!fallback) fallback = windowScene;
        }
    }
    if (requireActive) return foreground;
    return foreground ?: fallback;
}

#pragma mark - 悬浮窗 / 穿透视图

/// 悬浮窗：绝不能变成 keyWindow，否则 App 自己的窗口会 resignKey（游戏可能直接暂停）
@interface IPATCpWindow : UIWindow
@end

@implementation IPATCpWindow

- (BOOL)canBecomeKeyWindow {
    return NO;
}

/// 这个窗口自己绝不能吃触摸：UIWindow 的 hitTest 在「没有子视图命中」时返回的是
/// 窗口自己（不是 nil），系统于是把这个全屏透明窗口当成触摸的目标窗口，
/// 下面游戏的窗口就再也收不到任何触摸——表现就是「游戏整个点不动」，
/// 而窗口是全屏透明的，光看屏幕一点都看不出来。空白区一律返回 nil 透传下去。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

/// 诊断用：这个窗口要是吃掉了触摸，游戏就整个点不动了，而窗口是透明的，
/// 光看屏幕看不出来。命中了谁就记一句（节流，别刷屏）
- (void)sendEvent:(UIEvent *)event {
    [super sendEvent:event];
    if (event.type != UIEventTypeTouches) return;
    static CFTimeInterval lastLog = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastLog < 3.0) return;
    UITouch *touch = [event allTouches].anyObject;
    if (!touch) return;
    CGPoint point = [touch locationInView:self];
    UIView *hit = [self hitTest:point withEvent:event];
    if (!hit) return;          // 空白区：穿透了，正常
    lastLog = now;
    IPATCpLog(@"触摸命中 %@ frame=%@ hidden=%d alpha=%.2f 交互=%d",
              NSStringFromClass(hit.class), NSStringFromCGRect(hit.frame),
              hit.hidden, hit.alpha, hit.userInteractionEnabled);
}

@end

/// 根视图：空白区域返回 nil，让触摸继续落到下层（App 的）窗口
@interface IPATCpPassThroughView : UIView
@end

@implementation IPATCpPassThroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self) return nil;                    // 空白：让触摸落到下面的游戏窗口
    // 收起动画期间、或者已经隐藏的东西都不该继续吃触摸
    if (hit && (hit.hidden || !hit.userInteractionEnabled || hit.alpha < 0.01)) return nil;
    return hit;
}

@end

/// 根控制器：允许转到任意方向。不给全方向的话，横屏游戏里这个窗口
/// 会一直按竖屏渲染，悬浮按钮和面板都是「躺」着的
@interface IPATCpRootController : UIViewController
@end

@implementation IPATCpRootController

- (BOOL)shouldAutorotate { return YES; }

/// 只允许转到「游戏现在这个方向」：横屏游戏锁方向、手机竖着拿时系统界面
/// 方向是竖的，给全方向的话这个窗口会自己转成竖的，跟游戏画面错开
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return IPATAppOrientationMask(); }

@end

#pragma mark - 控制面板

@interface IPATCpController : NSObject

@property (nonatomic, strong) IPATCpWindow *window;
@property (nonatomic, strong) UIWindow *inputWindow;   // 文本输入弹窗的临时 keyWindow
@property (nonatomic, strong) IPATCpPassThroughView *hostView;
@property (nonatomic, strong) UIView *button;
@property (nonatomic, strong) UILabel *buttonLabel;
@property (nonatomic, strong) UIImageView *buttonImageView;
@property (nonatomic, strong) UIVisualEffectView *panel;
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UIView *dismissOverlay;

@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *features;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *detailLabels;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *statuses;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *rowModels;

@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) CGPoint dragStart;
@property (nonatomic, assign) CGFloat contentHeight;

@end

@implementation IPATCpController

+ (instancetype)shared {
    static IPATCpController *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[IPATCpController alloc] init]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _features = [NSMutableDictionary dictionary];
        _detailLabels = [NSMutableDictionary dictionary];
        _statuses = [NSMutableDictionary dictionary];
        _rowModels = [NSMutableArray array];

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self
                   selector:@selector(handleRegister:)
                       name:IPATControlRegisterNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleStatus:)
                       name:IPATControlStatusNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleToast:)
                       name:IPATControlToastNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleDidBecomeActive)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleVisibility:)
                       name:IPATControlVisibilityNotification
                   object:nil];
        // 屏幕一转就把悬浮窗跟着转过去（横屏游戏里默认窗口是竖的）
        [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
        [center addObserver:self
                   selector:@selector(handleOrientationChange)
                       name:UIDeviceOrientationDidChangeNotification
                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark 启动

- (void)start {
    if (!IPATCpConfigBool(@"Enabled", YES)) {
        IPATCpLog(@"面板被配置为不显示（IPAToolControl.Enabled = NO）");
        return;
    }
    [self ensureWindowWithAttempts:40];
    // 我们可能比功能 dylib 晚加载，喊一嗓子让它们重新注册
    [[NSNotificationCenter defaultCenter] postNotificationName:IPATControlDiscoverNotification object:nil];

    if (IPATCpConfigBool(@"Expanded", NO)) {
        self.expanded = YES;
    }
}

/// 等 App 的窗口场景就绪（iOS 13+ 太早建窗口会挂不到 scene 上，显示不出来）
- (void)ensureWindowWithAttempts:(NSInteger)attempts {
    if (self.window) {
        self.window.hidden = NO;
        return;
    }
    // 前 30 次（7.5 秒）只认前台 scene；实在等不到就退而求其次，别一直不显示
    UIWindowScene *scene = IPATCpActiveWindowScene(attempts > 10);
    if (scene) {
        [self attachWindowInScene:scene];
        return;
    }
    if (attempts <= 0) {
        IPATCpLog(@"没拿到 UIWindowScene，悬浮窗未显示");
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf ensureWindowWithAttempts:attempts - 1];
    });
}

- (void)attachWindowInScene:(UIWindowScene *)scene {
    IPATCpWindow *window = nil;
    if (scene && [IPATCpWindow instancesRespondToSelector:@selector(initWithWindowScene:)]) {
        window = [[IPATCpWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[IPATCpWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    window.frame = [UIScreen mainScreen].bounds;
    // 比 Alert 还高，保证浮在 App 所有界面（含弹出的全屏 VC）之上
    window.windowLevel = UIWindowLevelAlert + 100;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.hidden = YES;

    IPATCpRootController *root = [[IPATCpRootController alloc] init];
    IPATCpPassThroughView *host = [[IPATCpPassThroughView alloc] initWithFrame:window.bounds];
    host.backgroundColor = [UIColor clearColor];
    host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    root.view = host;
    window.rootViewController = root;
    // 对齐到游戏主窗口的方向/尺寸，不然横屏游戏里悬浮窗是竖的
    IPATAlignWindowToInterface(window, IPATAppKeyWindowExcluding(window));

    self.window = window;
    self.hostView = host;

    [self buildButton];
    [self buildPanel];
    [self buildDismissOverlay];
    [self rebuildContent];

    if (self.expanded) {
        [self setExpanded:YES animated:NO];
    }
    window.hidden = NO;
    IPATCpLog(@"悬浮窗已创建 frame=%@ bounds=%@ center=%@ transform=%@ host=%@ 按钮=%@",
              NSStringFromCGRect(window.frame), NSStringFromCGRect(window.bounds),
              NSStringFromCGPoint(window.center), NSStringFromCGAffineTransform(window.transform),
              NSStringFromCGRect(host.bounds), NSStringFromCGRect(self.button.frame));
    [self scheduleWindowCheck];
}

/// 建好之后复查一次：挂到没激活的 scene 上、或者被系统收走的窗口是不显示的
///（表现就是「第一次进游戏看不到按钮，切后台再回来才出现」）
- (void)scheduleWindowCheck {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf checkWindowVisibleAndRebuildIfNeeded:3];
    });
}

- (void)checkWindowVisibleAndRebuildIfNeeded:(NSInteger)rounds {
    if (!self.window) {
        [self ensureWindowWithAttempts:8];
        return;
    }
    BOOL bad = self.window.hidden || self.window.bounds.size.width <= 0;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = self.window.windowScene;
        if (!scene || scene.activationState != UISceneActivationStateForegroundActive) bad = YES;
    }
    if (!bad) return;
    if (rounds <= 0) return;
    IPATCpLog(@"悬浮窗看着没显示出来，重建（hidden=%d）", self.window.hidden);
    [self rebuildWindow];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf checkWindowVisibleAndRebuildIfNeeded:rounds - 1];
    });
}

/// 连窗口带里面的视图整个换掉。重建一律收起面板：展开状态下那层
///「点空白收起」的遮罩是全屏的，留着它游戏就整个点不动了
- (void)rebuildWindow {
    self.window = nil;
    self.hostView = nil;
    self.button = nil;
    self.buttonLabel = nil;
    self.buttonImageView = nil;
    self.panel = nil;
    self.scroll = nil;
    self.contentView = nil;
    self.dismissOverlay = nil;
    self.expanded = NO;
    [self ensureWindowWithAttempts:8];
}

#pragma mark 悬浮按钮

- (void)buildButton {
    CGFloat height = IPATCpButtonHeight;
    UIImage *icon = IPAToolIconImage();
    BOOL hasIcon = (icon && icon.size.width > 0);

    CGFloat width;
    NSString *title = nil;
    if (hasIcon) {
        // 图片按钮做成正方形小圆角胶囊
        width = height;
    } else {
        title = IPATCpConfigString(@"Title", @"IPAT");
        CGSize textSize = [title sizeWithAttributes:@{NSFontAttributeName: [self buttonFont]}];
        width = MAX(58.0, ceil(textSize.width) + 26.0);
    }

    UIView *button = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    button.layer.cornerRadius = height / 2.0;
    button.layer.borderWidth = 1.0 / [UIScreen mainScreen].scale;
    button.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    button.layer.shadowColor = [UIColor blackColor].CGColor;
    button.layer.shadowOpacity = 0.3;
    button.layer.shadowRadius = 6.0;
    button.layer.shadowOffset = CGSizeMake(0, 2);

    if (hasIcon) {
        // 图标按按钮大小裁成圆形，留 1pt 边距给边框/阴影
        CGFloat inset = 1.5;
        UIImageView *imageView = [[UIImageView alloc] initWithFrame:CGRectInset(button.bounds, inset, inset)];
        imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        imageView.image = icon;
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.layer.cornerRadius = (height - inset * 2.0) / 2.0;
        imageView.layer.borderWidth = 0;
        imageView.userInteractionEnabled = NO;
        [button addSubview:imageView];
        self.buttonImageView = imageView;
    } else {
        UILabel *label = [[UILabel alloc] initWithFrame:button.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.textAlignment = NSTextAlignmentCenter;
        label.font = [self buttonFont];
        label.textColor = [UIColor whiteColor];
        label.text = title;
        label.userInteractionEnabled = NO;
        [button addSubview:label];
        self.buttonLabel = label;
    }

    [button addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(handleButtonTap)]];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(handleButtonPan:)];
    pan.maximumNumberOfTouches = 1;
    [button addGestureRecognizer:pan];

    [self.hostView addSubview:button];
    self.button = button;

    [self restoreButtonPosition];
    [self refreshButtonAppearance];
}

- (UIFont *)buttonFont {
    return [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
}

/// 位置记在 NSUserDefaults 里，存成「相对悬浮窗的比例」而不是绝对坐标：
/// 转屏之后窗口长宽会换过来，绝对坐标经常落到屏幕外面（按钮就「飘出去」了）
- (void)restoreButtonPosition {
    CGRect host = self.hostView.bounds;
    if (host.size.width <= 0 || host.size.height <= 0) return;
    CGFloat rx = 0.85, ry = 0.32;   // 默认：右侧偏上，避开大多数 App 的底部操作区
    NSString *saved = IPATCpStoredString(IPATKeyButtonFrame, nil);
    NSArray<NSString *> *parts = saved.length > 0 ? [saved componentsSeparatedByString:@","] : nil;
    if (parts.count == 2) {
        double a = parts[0].doubleValue, b = parts[1].doubleValue;
        if (a >= 0 && a <= 1.5 && b >= 0 && b <= 1.5) {
            rx = (CGFloat)a;
            ry = (CGFloat)b;
        } else {
            // 老版本存的是绝对像素，换算成比例接着用
            rx = (CGFloat)(a / host.size.width);
            ry = (CGFloat)(b / host.size.height);
        }
    }
    self.button.center = CGPointMake(rx * host.size.width, ry * host.size.height);
    [self clampButton];
}

- (void)persistButtonPosition {
    CGRect host = self.hostView.bounds;
    if (host.size.width <= 0 || host.size.height <= 0) return;
    CGPoint center = self.button.center;
    IPATCpStore(IPATKeyButtonFrame,
                [NSString stringWithFormat:@"%.4f,%.4f",
                 center.x / host.size.width, center.y / host.size.height]);
}

- (void)clampButton {
    CGRect host = self.hostView.bounds;
    if (host.size.width <= 0 || host.size.height <= 0) return;
    UIEdgeInsets insets = UIEdgeInsetsMake(4, 4, 4, 4);
    if (@available(iOS 11.0, *)) {
        UIEdgeInsets safe = self.window.safeAreaInsets;
        insets = UIEdgeInsetsMake(MAX(4.0, safe.top), 4.0, MAX(4.0, safe.bottom), 4.0);
    }
    CGSize size = self.button.bounds.size;
    CGFloat x = MIN(MAX(insets.left, CGRectGetMinX(self.button.frame)),
                    host.size.width - size.width - insets.right);
    CGFloat y = MIN(MAX(insets.top, CGRectGetMinY(self.button.frame)),
                    host.size.height - size.height - insets.bottom);
    self.button.frame = CGRectMake(x, y, size.width, size.height);
}

/// 这个功能算不算「开着」：有总开关就看总开关；没有总开关就看下面
/// 有没有任意一个子开关开着 —— 子开关全关就等于把功能整个关掉。
/// 一行开关都没有（只有动作行，比如文件导入导出）的算常开
- (BOOL)isFeatureOn:(NSString *)featureId {
    NSDictionary *reg = self.features[featureId];
    if (![reg isKindOfClass:[NSDictionary class]]) return NO;
    NSString *masterKey = reg[IPATRegMasterKey];
    if ([masterKey isKindOfClass:[NSString class]] && masterKey.length > 0) {
        return IPATCpStoredBool(masterKey, [reg[IPATRegEnabled] boolValue]);
    }
    NSArray *rows = reg[IPATRegRows];
    if (![rows isKindOfClass:[NSArray class]]) return YES;
    NSUInteger switches = 0;
    for (NSDictionary *row in rows) {
        if (![row isKindOfClass:[NSDictionary class]]) continue;
        NSString *kind = row[IPATRowKind] ?: IPATRowKindSwitch;
        if (![kind isEqualToString:IPATRowKindSwitch]) continue;
        NSString *key = row[IPATRowKey];
        if (![key isKindOfClass:[NSString class]] || key.length == 0) continue;
        switches++;
        if (IPATCpStoredBool(key, [row[IPATRowValue] boolValue])) return YES;
    }
    return switches == 0;
}

- (void)refreshButtonAppearance {
    BOOL anyEnabled = NO;
    for (NSString *featureId in self.features) {
        if ([self isFeatureOn:featureId]) {
            anyEnabled = YES;
            break;
        }
    }
    UIColor *background = anyEnabled
        ? [UIColor colorWithRed:0.16 green:0.62 blue:0.36 alpha:0.92]   // 有功能开着：绿
        : [UIColor colorWithWhite:0.25 alpha:0.85];                    // 全关：灰
    self.button.backgroundColor = background;
    if (self.buttonLabel) {
        self.buttonLabel.textColor = [UIColor colorWithWhite:1.0 alpha:anyEnabled ? 1.0 : 0.72];
    }
}

- (void)handleButtonTap {
    [self setExpanded:!self.expanded animated:YES];
}

- (void)handleButtonPan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.hostView];
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.dragStart = self.button.center;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        self.button.center = CGPointMake(self.dragStart.x + translation.x,
                                        self.dragStart.y + translation.y);
        [self clampButton];
        if (self.expanded) [self layoutPanel];
    } else if (pan.state == UIGestureRecognizerStateEnded
               || pan.state == UIGestureRecognizerStateCancelled) {
        [self persistButtonPosition];
    }
}

#pragma mark 面板

- (void)buildPanel {
    UIBlurEffect *effect = nil;
    if (@available(iOS 13.0, *)) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark];
    } else {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
    }
    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:effect];
    panel.frame = CGRectMake(0, 0, IPATCpPanelWidth, 160);
    panel.layer.cornerRadius = 16.0;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 1.0 / [UIScreen mainScreen].scale;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.hidden = YES;

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:panel.bounds];
    scroll.showsVerticalScrollIndicator = YES;
    scroll.alwaysBounceVertical = NO;
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIView *content = [[UIView alloc] initWithFrame:CGRectMake(0, 0, IPATCpPanelWidth, 160)];
    [scroll addSubview:content];
    [panel.contentView addSubview:scroll];

    [self.hostView addSubview:panel];
    self.panel = panel;
    self.scroll = scroll;
    self.contentView = content;
}

/// 面板展开时铺在下面的一层透明视图：点它就收起面板。收起后立刻隐藏，
/// 这样平时它不参与命中测试，App 的触摸照旧穿透（见 IPATCpPassThroughView）
- (void)buildDismissOverlay {
    UIView *overlay = [[UIView alloc] initWithFrame:self.hostView.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.backgroundColor = [UIColor clearColor];
    overlay.alpha = 0.0;
    overlay.hidden = YES;
    overlay.userInteractionEnabled = NO;
    [overlay addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handleDismissTap)]];
    // 垫在面板下面：点面板本身不算「点空白」，点按钮也不算（按钮在最上层）
    [self.hostView insertSubview:overlay belowSubview:self.panel];
    self.dismissOverlay = overlay;
}

- (void)handleDismissTap {
    [self setExpanded:NO animated:YES];
}

- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    BOOL alreadyInState = (self.expanded == expanded && self.panel.hidden == !expanded);
    self.expanded = expanded;
    if (alreadyInState) return;

    __weak typeof(self) weakSelf = self;
    if (expanded) {
        [self rebuildContent];
        [self layoutPanel];
        self.panel.hidden = NO;
        self.dismissOverlay.hidden = NO;
        self.dismissOverlay.userInteractionEnabled = YES;
        [self.hostView bringSubviewToFront:self.button];
        if (!animated) {
            self.panel.alpha = 1.0;
            self.panel.transform = CGAffineTransformIdentity;
            self.dismissOverlay.alpha = 1.0;
            return;
        }
        self.panel.alpha = 0.0;
        self.panel.transform = CGAffineTransformMakeScale(0.92, 0.92);
        self.dismissOverlay.alpha = 0.0;
        [UIView animateWithDuration:0.18 animations:^{
            weakSelf.panel.alpha = 1.0;
            weakSelf.panel.transform = CGAffineTransformIdentity;
            weakSelf.dismissOverlay.alpha = 1.0;
        }];
        return;
    }

    // 先停掉「点空白收起」：收起动画期间再点一次会重复跑这段动画
    self.dismissOverlay.userInteractionEnabled = NO;
    if (!animated) {
        self.panel.hidden = YES;
        self.dismissOverlay.hidden = YES;
        self.dismissOverlay.alpha = 0.0;
        return;
    }
    [UIView animateWithDuration:0.14 animations:^{
        weakSelf.panel.alpha = 0.0;
        weakSelf.panel.transform = CGAffineTransformMakeScale(0.92, 0.92);
        weakSelf.dismissOverlay.alpha = 0.0;
    } completion:^(BOOL finished) {
        weakSelf.panel.hidden = YES;
        weakSelf.panel.alpha = 1.0;
        weakSelf.panel.transform = CGAffineTransformIdentity;
        weakSelf.dismissOverlay.hidden = YES;
    }];
}

/// 面板贴着按钮放，优先放在空间更大的那一侧
- (void)layoutPanel {
    CGRect host = self.hostView.bounds;
    CGRect button = self.button.frame;
    CGSize size = self.panel.bounds.size;

    CGFloat x;
    if (CGRectGetMidX(button) < host.size.width / 2.0) {
        x = CGRectGetMaxX(button) + 10.0;
    } else {
        x = CGRectGetMinX(button) - size.width - 10.0;
    }
    x = MAX(8.0, MIN(host.size.width - size.width - 8.0, x));

    CGFloat topInset = 8.0, bottomInset = 8.0;
    if (@available(iOS 11.0, *)) {
        UIEdgeInsets safe = self.window.safeAreaInsets;
        topInset = MAX(8.0, safe.top);
        bottomInset = MAX(8.0, safe.bottom);
    }
    CGFloat y = CGRectGetMidY(button) - size.height / 2.0;
    y = MAX(topInset, MIN(host.size.height - size.height - bottomInset, y));

    self.panel.frame = CGRectMake(x, y, size.width, size.height);
}

#pragma mark 面板内容

- (void)rebuildContent {
    [self.rowModels removeAllObjects];
    [self.detailLabels removeAllObjects];
    for (UIView *subview in [self.contentView.subviews copy]) {
        [subview removeFromSuperview];
    }

    CGFloat width = IPATCpPanelWidth;
    CGFloat y = IPATCpTitleHeight;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset, 0,
                                                              width - IPATCpInset * 2, IPATCpTitleHeight)];
    title.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor whiteColor];
    // 版本号在 build.sh 里定义（IPAT_VERSION，手动维护）；构建号不再上标题
#if defined(IPAT_VERSION)
    title.text = [NSString stringWithFormat:@"ipatool 面板  v%s", IPAT_VERSION];
#elif defined(IPAT_BUILD_NUM)
    title.text = [NSString stringWithFormat:@"ipatool 面板  build#%s", IPAT_BUILD_NUM];
#else
    title.text = @"ipatool 面板";
#endif
    [self.contentView addSubview:title];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(width - IPATCpInset - 90,
                                                              IPATCpTitleHeight - 26, 90, 18)];
    hint.font = [UIFont systemFontOfSize:11.0];
    hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    hint.textAlignment = NSTextAlignmentRight;
    hint.text = @"点空白收起";
    [self.contentView addSubview:hint];

    // 相邻功能区块之间画一条分界线：多 dylib 注入后行数一多，
    // 光靠空隙分不清哪几行是谁的
    NSArray<NSString *> *ids = [self sortedFeatureIds];
    for (NSUInteger i = 0; i < ids.count; i++) {
        y = [self addSection:self.features[ids[i]] y:y width:width];
        if (i + 1 < ids.count) {
            y = [self addFeatureDivider:y width:width];
        }
    }

    if (self.features.count == 0) {
        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset, y + 6,
                                                                   width - IPATCpInset * 2, 40)];
        empty.numberOfLines = 2;
        empty.font = [UIFont systemFontOfSize:12.0];
        empty.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
        empty.text = @"没有检测到可控制的功能。\n请确认注入了文件导入导出组件。";
        [self.contentView addSubview:empty];
        y += 52;
    } else {
        UILabel *footer = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset, y + 6,
                                                                    width - IPATCpInset * 2, 16)];
        footer.font = [UIFont systemFontOfSize:10.5];
        footer.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        footer.text = @"改动立即生效，并记住到下次启动；拖动按钮可换位置";
        [self.contentView addSubview:footer];
        y += 26;
    }

    self.contentHeight = y + 8.0;
    CGFloat maxHeight = MAX(180.0, self.hostView.bounds.size.height * 0.62);
    CGFloat panelHeight = MIN(self.contentHeight, maxHeight);

    self.contentView.frame = CGRectMake(0, 0, width, self.contentHeight);
    self.scroll.contentSize = CGSizeMake(width, self.contentHeight);
    self.scroll.frame = CGRectMake(0, 0, width, panelHeight);
    self.panel.frame = CGRectMake(self.panel.frame.origin.x, self.panel.frame.origin.y,
                                  width, panelHeight);
    [self refreshButtonAppearance];
}

/// 顺序固定一下，免得每次加载顺序不同导致界面跳来跳去：
/// QNet -> 性能浮窗 -> 文件导入，其余（如 plugins）追加最后。
- (NSArray<NSString *> *)sortedFeatureIds {
    NSArray *order = @[IPATFeatureQNet, IPATFeatureProtoX, @"solox", IPATFeatureFiles];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSString *featureId in order) {
        if (self.features[featureId]) [ids addObject:featureId];
    }
    for (NSString *featureId in self.features) {
        if (![ids containsObject:featureId]) [ids addObject:featureId];
    }
    return ids;
}

/// 功能区块之间的分界线：两端淡出的渐变亮线，上下留白充足。
/// 区块内部已不再画线，全面板只有这一种线，一眼就是「功能之间的分界」
- (CGFloat)addFeatureDivider:(CGFloat)y width:(CGFloat)width {
    UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(IPATCpInset, y + 8.0,
                                                           width - IPATCpInset * 2, 1.5)];
    sep.userInteractionEnabled = NO;
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.frame = sep.bounds;
    grad.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    grad.locations = @[@0.0, @0.5, @1.0];
    grad.startPoint = CGPointMake(0.0, 0.5);
    grad.endPoint = CGPointMake(1.0, 0.5);
    [sep.layer addSublayer:grad];
    [self.contentView addSubview:sep];
    return y + 22.0;   // 线上 8 + 线 1.5 + 线下 12.5
}

- (CGFloat)addSection:(NSDictionary *)reg y:(CGFloat)y width:(CGFloat)width {
    NSString *featureId = reg[IPATRegId] ?: @"";
    NSString *masterKey = reg[IPATRegMasterKey] ?: @"";
    // 主开关可以整块不画：比如「文件导入导出」注入即可用，没有需要关的场景
    BOOL masterHidden = [reg[IPATRegMasterHidden] respondsToSelector:@selector(boolValue)]
        ? [reg[IPATRegMasterHidden] boolValue] : NO;
    CGFloat contentWidth = width - IPATCpInset * 2;

    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset, y,
                                                              masterHidden ? contentWidth
                                                                           : contentWidth - 60,
                                                              24)];
    name.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    name.textColor = [UIColor whiteColor];
    name.text = reg[IPATRegTitle] ?: featureId;
    [self.contentView addSubview:name];

    if (!masterHidden) {
        UISwitch *master = [[UISwitch alloc] init];
        master.onTintColor = [UIColor colorWithRed:0.16 green:0.62 blue:0.36 alpha:1.0];
        master.on = IPATCpStoredBool(masterKey, [reg[IPATRegEnabled] boolValue]);
        master.tag = (NSInteger)self.rowModels.count;
        [master addTarget:self action:@selector(handleControlChanged:)
         forControlEvents:UIControlEventValueChanged];
        master.frame = CGRectMake(width - IPATCpInset - master.bounds.size.width,
                                  y + (24.0 - master.bounds.size.height) / 2.0,
                                  master.bounds.size.width, master.bounds.size.height);
        [self.contentView addSubview:master];
        [self.rowModels addObject:@{IPATRowKey: masterKey, IPATCpRowFeature: featureId}];
    }

    y += IPATCpHeaderHeight;

    // 状态行：功能侧通过 IPATControlStatusNotification 实时更新
    UILabel *detail = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset, y, contentWidth, 15)];
    detail.font = [UIFont systemFontOfSize:11.0];
    detail.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    detail.lineBreakMode = NSLineBreakByTruncatingTail;
    // 面板打开前收到的状态也要显示出来，否则只能看到静态说明
    detail.text = self.statuses[featureId] ?: (reg[IPATRegDetail] ?: @"");
    [self.contentView addSubview:detail];
    if (featureId.length > 0) self.detailLabels[featureId] = detail;

    y += 18.0;

    NSArray *rows = reg[IPATRegRows];
    if (![rows isKindOfClass:[NSArray class]] || rows.count == 0) return y + 6.0;

    for (NSDictionary *row in rows) {
        if (![row isKindOfClass:[NSDictionary class]]) continue;
        y = [self addRow:row featureId:featureId y:y width:width];
    }
    return y + 8.0;
}

- (CGFloat)addRow:(NSDictionary *)row featureId:(NSString *)featureId y:(CGFloat)y width:(CGFloat)width {
    CGFloat contentWidth = width - IPATCpInset * 2;
    NSString *key = row[IPATRowKey] ?: @"";
    NSString *kind = row[IPATRowKind] ?: IPATRowKindSwitch;
    NSString *note = row[IPATRowNote];

    if ([kind isEqualToString:IPATRowKindAction]) {
        return [self addActionRow:row key:key featureId:featureId y:y width:width note:note];
    }
    if ([kind isEqualToString:IPATRowKindText]) {
        return [self addTextRow:row key:key featureId:featureId y:y width:width note:note];
    }

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset + 2.0, y,
                                                               contentWidth - 110.0, IPATCpRowHeight)];
    title.font = [UIFont systemFontOfSize:13.0];
    title.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    title.text = row[IPATRowTitle] ?: key;
    [self.contentView addSubview:title];

    NSMutableDictionary *model = [row mutableCopy];
    model[IPATCpRowFeature] = featureId;

    UIControl *control = nil;
    if ([kind isEqualToString:IPATRowKindSegment]) {
        NSArray *options = row[IPATRowOptions];
        NSArray *values = row[IPATRowValues];
        if (![options isKindOfClass:[NSArray class]] || options.count == 0) return y + IPATCpRowHeight;
        UISegmentedControl *segmented = [[UISegmentedControl alloc] initWithItems:options];
        [segmented setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11.0]}
                                 forState:UIControlStateNormal];
        CGFloat segWidth = MIN(contentWidth - 120.0, 150.0);
        segmented.frame = CGRectMake(width - IPATCpInset - segWidth, y + 7.0, segWidth, 27.0);
        NSString *current = IPATCpStoredString(key, row[IPATRowValue]);
        NSInteger index = [values isKindOfClass:[NSArray class]] ? (NSInteger)[values indexOfObject:current]
                                                                 : NSNotFound;
        segmented.selectedSegmentIndex = (index == NSNotFound) ? 0 : index;
        control = segmented;
    } else if ([kind isEqualToString:IPATRowKindSwitch]) {
        UISwitch *toggle = [[UISwitch alloc] init];
        toggle.onTintColor = [UIColor colorWithRed:0.16 green:0.62 blue:0.36 alpha:1.0];
        toggle.on = IPATCpStoredBool(key, [row[IPATRowValue] boolValue]);
        toggle.frame = CGRectMake(width - IPATCpInset - toggle.bounds.size.width,
                                  y + (IPATCpRowHeight - toggle.bounds.size.height) / 2.0,
                                  toggle.bounds.size.width, toggle.bounds.size.height);
        control = toggle;
    } else {
        // 未知行类型（新版功能 dylib + 旧版面板，或协议演进）：按动作行渲染。
        // 千万不能默认画开关——开关会把 BOOL 写进字符串配置键，污染数据
        return [self addActionRow:row key:key featureId:featureId y:y width:width note:note];
    }

    control.tag = (NSInteger)self.rowModels.count;
    [control addTarget:self action:@selector(handleControlChanged:)
      forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:control];
    [self.rowModels addObject:model];

    y += IPATCpRowHeight;
    if ([note isKindOfClass:[NSString class]] && note.length > 0) {
        UILabel *noteLabel = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset + 2.0, y - 4.0,
                                                                      contentWidth - 110.0,
                                                                      IPATCpNoteHeight)];
        noteLabel.font = [UIFont systemFontOfSize:10.0];
        noteLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        noteLabel.text = note;
        [self.contentView addSubview:noteLabel];
        y += IPATCpNoteHeight;
    }
    return y;
}

/// 动作行：整行可点，点了收起面板，把动作转给功能侧去处理（一般要弹系统界面）
- (CGFloat)addActionRow:(NSDictionary *)row key:(NSString *)key featureId:(NSString *)featureId
                      y:(CGFloat)y width:(CGFloat)width note:(NSString *)note {
    CGFloat contentWidth = width - IPATCpInset * 2;

    UIButton *action = [UIButton buttonWithType:UIButtonTypeSystem];
    action.frame = CGRectMake(IPATCpInset, y, contentWidth, IPATCpRowHeight);
    action.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    action.titleLabel.font = [UIFont systemFontOfSize:13.0];
    action.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [action setTitle:(row[IPATRowTitle] ?: key) forState:UIControlStateNormal];
    [action setTitleColor:[UIColor colorWithRed:0.32 green:0.72 blue:1.0 alpha:1.0]
                 forState:UIControlStateNormal];
    action.tag = (NSInteger)self.rowModels.count;
    [action addTarget:self action:@selector(handleActionTap:)
     forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:action];

    // 右侧箭头示意「点了会发生点什么」；盖在按钮上层，但不能吃掉点击
    UILabel *chevron = [[UILabel alloc] initWithFrame:CGRectMake(width - IPATCpInset - 12.0, y,
                                                                12.0, IPATCpRowHeight)];
    chevron.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    chevron.textColor = [UIColor colorWithWhite:1.0 alpha:0.4];
    chevron.textAlignment = NSTextAlignmentRight;
    chevron.text = @"›";
    chevron.userInteractionEnabled = NO;
    [self.contentView addSubview:chevron];

    [self.rowModels addObject:@{IPATRowKey: key, IPATCpRowFeature: featureId}];

    y += IPATCpRowHeight;
    if ([note isKindOfClass:[NSString class]] && note.length > 0) {
        UILabel *noteLabel = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset + 2.0, y - 4.0,
                                                                      contentWidth - 110.0,
                                                                      IPATCpNoteHeight)];
        noteLabel.font = [UIFont systemFontOfSize:10.0];
        noteLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        noteLabel.text = note;
        [self.contentView addSubview:noteLabel];
        y += IPATCpNoteHeight;
    }
    return y;
}

#pragma mark 交互

/// 文本输入行：左侧标题、右侧当前值（secure 行打点显示），点整行弹输入框。
/// 保存到 NSUserDefaults（本机持久化），并通知功能侧立即重新读取。
- (CGFloat)addTextRow:(NSDictionary *)row key:(NSString *)key featureId:(NSString *)featureId
                     y:(CGFloat)y width:(CGFloat)width note:(NSString *)note {
    CGFloat contentWidth = width - IPATCpInset * 2;
    BOOL secure = [row[IPATRowSecure] boolValue];

    UIButton *tap = [UIButton buttonWithType:UIButtonTypeSystem];
    tap.frame = CGRectMake(IPATCpInset, y, contentWidth, IPATCpRowHeight);
    tap.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    tap.titleLabel.font = [UIFont systemFontOfSize:13.0];
    tap.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [tap setTitle:(row[IPATRowTitle] ?: key) forState:UIControlStateNormal];
    [tap setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.92] forState:UIControlStateNormal];
    tap.tag = (NSInteger)self.rowModels.count;
    [tap addTarget:self action:@selector(handleTextTap:)
     forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:tap];

    NSString *current = IPATCpStoredString(key, row[IPATRowValue]) ?: @"";
    UILabel *value = [[UILabel alloc] initWithFrame:CGRectMake(width - IPATCpInset - 150.0, y,
                                                              150.0, IPATCpRowHeight)];
    value.font = [UIFont systemFontOfSize:12.0];
    value.textColor = [UIColor colorWithWhite:1.0 alpha:0.5];
    value.textAlignment = NSTextAlignmentRight;
    value.lineBreakMode = NSLineBreakByTruncatingMiddle;
    value.userInteractionEnabled = NO;
    value.text = current.length ? (secure ? @"●●●●●●" : current) : @"未设置";
    [self.contentView addSubview:value];

    NSMutableDictionary *model = [row mutableCopy];
    model[IPATCpRowFeature] = featureId;
    [self.rowModels addObject:model];

    y += IPATCpRowHeight;
    if ([note isKindOfClass:[NSString class]] && note.length > 0) {
        UILabel *noteLabel = [[UILabel alloc] initWithFrame:CGRectMake(IPATCpInset + 2.0, y - 4.0,
                                                                      contentWidth - 110.0,
                                                                      IPATCpNoteHeight)];
        noteLabel.font = [UIFont systemFontOfSize:10.0];
        noteLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.42];
        noteLabel.text = note;
        [self.contentView addSubview:noteLabel];
        y += IPATCpNoteHeight;
    }
    return y;
}

/// 文本行被点：弹输入框保存配置。
///
/// 不能在面板 window 上直接 present：IPATCpWindow.canBecomeKeyWindow = NO
/// （刻意不抢游戏的 key 状态，否则游戏可能暂停），textField 因此成不了
/// first responder —— 键盘弹不出来；长按的 UIMenuController（剪切/复制）
/// 也因为面板 window 层级 UIWindowLevelAlert+100 高于系统菜单窗口而被盖住。
///
/// 解法：临时建一个「能当 keyWindow、正常 Alert 层级」的窗口单独承载这次输入，
/// 关闭后释放并把 key 状态还给原来的窗口。用户看到的还是系统弹窗，只是能打字了。
- (void)handleTextTap:(UIButton *)button {
    NSInteger index = button.tag;
    if (index < 0 || index >= (NSInteger)self.rowModels.count) return;
    NSDictionary *model = self.rowModels[(NSUInteger)index];
    NSString *key = model[IPATRowKey];
    if (key.length == 0) return;
    BOOL secure = [model[IPATRowSecure] boolValue];
    NSString *title = model[IPATRowTitle] ?: key;

    // 记下当前 keyWindow，弹窗结束后还回去
    UIWindow *previousKey = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { previousKey = w; break; }
            }
        }
    }
    if (!previousKey) previousKey = [UIApplication sharedApplication].keyWindow;

    // 临时窗口必须关联当前 foreground scene，否则 iOS 13+ 上 makeKeyAndVisible
    // 不会真正生效 —— 键盘弹不出来、UIMenuController 层级也乱。这正是上一版没修好的原因。
    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]] &&
                s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
    }
    UIWindow *inputWindow = nil;
    if (@available(iOS 13.0, *)) {
        if (scene) inputWindow = [[UIWindow alloc] initWithWindowScene:scene];
    }
    if (!inputWindow) {
        inputWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    // 比面板(Alert+100)低一级：既盖住游戏，又让 UIMenuController(Alert+1) 能显示在上面
    inputWindow.windowLevel = UIWindowLevelAlert;
    inputWindow.backgroundColor = [UIColor clearColor];
    UIViewController *host = [[UIViewController alloc] init];
    host.view.backgroundColor = [UIColor clearColor];
    inputWindow.rootViewController = host;
    [inputWindow makeKeyAndVisible];
    IPATCpLog(@"文本输入临时窗口: scene=%@ key=%d level=%.0f",
              scene ? @"有" : @"无", inputWindow.isKeyWindow, inputWindow.windowLevel);

    __weak typeof(self) weakSelf = self;
    __weak UIWindow *weakInput = inputWindow;
    __weak UIWindow *weakPrev = previousKey;
    void (^cleanup)(void) = ^{
        UIWindow *win = weakInput;
        [win resignKeyWindow];
        win.hidden = YES;
        if (weakSelf.inputWindow == win) weakSelf.inputWindow = nil;
        [weakPrev makeKeyWindow];
    };

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
                         message:@"配置保存在本机（NSUserDefaults），重启后仍生效"
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = IPATCpStoredString(key, model[IPATRowValue]) ?: @"";
        tf.placeholder = title;
        tf.secureTextEntry = secure;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.keyboardType = UIKeyboardTypeDefault;
        tf.returnKeyType = UIReturnKeyDone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *a) { cleanup(); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        IPATCpStore(key, text);
        [weakSelf notifyFeature:model[IPATCpRowFeature]];
        if (weakSelf.expanded) {
            [weakSelf rebuildContent];
            [weakSelf layoutPanel];
        }
        cleanup();
    }]];

    self.inputWindow = inputWindow;
    [host presentViewController:alert animated:YES completion:^{
        UITextField *tf = alert.textFields.firstObject;
        [tf becomeFirstResponder];
        IPATCpLog(@"输入框 present 完成: keyWindow=%d firstResponder=%d",
                  inputWindow.isKeyWindow, tf.isFirstResponder);
        // 游戏刚从后台回来 / 转屏动画未结束时，第一次抢焦点可能被系统吞掉，补一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!tf.isFirstResponder) {
                [tf becomeFirstResponder];
                IPATCpLog(@"输入框补抢焦点: firstResponder=%d", tf.isFirstResponder);
            }
        });
    }];
}

/// 功能侧发来的短提示（连接成功 / 失败等），屏幕中上部弹一条几秒消失
- (void)handleToast:(NSNotification *)note {
    if ([self onMainNotify:note sel:_cmd]) return;
    NSString *text = note.userInfo[IPATToastText];
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return;
    if (!self.window) return;

    UILabel *toast = [[UILabel alloc] initWithFrame:CGRectZero];
    toast.text = text;
    toast.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    toast.textColor = [UIColor whiteColor];
    toast.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.numberOfLines = 2;
    toast.layer.cornerRadius = 10.0;
    toast.layer.masksToBounds = YES;
    [toast sizeToFit];
    CGRect f = toast.frame;
    f.size.width = MIN(f.size.width + 32.0, self.window.bounds.size.width - 40.0);
    f.size.height = MAX(f.size.height + 20.0, 44.0);
    f.origin.x = (self.window.bounds.size.width - f.size.width) / 2.0;
    f.origin.y = self.window.bounds.size.height * 0.12;
    toast.frame = f;
    toast.alpha = 0.0;
    [self.window addSubview:toast];

    [UIView animateWithDuration:0.25 animations:^{ toast.alpha = 1.0; }
        completion:^(BOOL done) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [UIView animateWithDuration:0.4 animations:^{ toast.alpha = 0.0; }
                    completion:^(BOOL finished) { [toast removeFromSuperview]; }];
            });
        }];
}

- (void)handleControlChanged:(UIControl *)control {
    NSInteger index = control.tag;
    if (index < 0 || index >= (NSInteger)self.rowModels.count) return;
    NSDictionary *model = self.rowModels[(NSUInteger)index];
    NSString *key = model[IPATRowKey];
    if (key.length == 0) return;

    id value = nil;
    if ([control isKindOfClass:[UISwitch class]]) {
        value = @([(UISwitch *)control isOn]);
    } else if ([control isKindOfClass:[UISegmentedControl class]]) {
        UISegmentedControl *segmented = (UISegmentedControl *)control;
        NSArray *values = model[IPATRowValues];
        NSInteger selected = segmented.selectedSegmentIndex;
        if (![values isKindOfClass:[NSArray class]] || selected < 0
            || selected >= (NSInteger)values.count) {
            return;
        }
        value = values[(NSUInteger)selected];
    }
    if (!value) return;

    IPATCpStore(key, value);
    [self notifyFeature:model[IPATCpRowFeature]];
    [self refreshButtonAppearance];
}

/// 通知功能侧：配置已经落到 NSUserDefaults，请重新读取并立即生效
- (void)notifyFeature:(NSString *)featureId {
    if (featureId.length == 0) return;
    NSDictionary *reg = self.features[featureId];
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    NSArray *rows = reg[IPATRegRows];
    if ([rows isKindOfClass:[NSArray class]]) {
        for (NSDictionary *row in rows) {
            if (![row isKindOfClass:[NSDictionary class]]) continue;
            NSString *key = row[IPATRowKey];
            id stored = key.length > 0 ? [[NSUserDefaults standardUserDefaults] objectForKey:key] : nil;
            if (stored) values[key] = stored;
        }
    }
    NSDictionary *userInfo = @{
        IPATChgId: featureId,
        // 没有总开关的功能传子开关的汇总结果，别拿 nil 当 key 去查 NSUserDefaults
        IPATChgEnabled: @([self isFeatureOn:featureId]),
        IPATChgValues: values,
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:IPATControlDidChangeNotification
                                                        object:nil
                                                      userInfo:userInfo];
}

/// 动作行被点击：先收起面板（省得挡住接下来弹出的系统界面），再把动作转给功能侧
- (void)handleActionTap:(UIButton *)button {
    NSInteger index = button.tag;
    if (index < 0 || index >= (NSInteger)self.rowModels.count) return;
    NSDictionary *model = self.rowModels[(NSUInteger)index];
    NSString *key = model[IPATRowKey];
    if (key.length == 0) return;

    [self setExpanded:NO animated:YES];
    IPATCpLog(@"动作行被点击: %@", key);
    [[NSNotificationCenter defaultCenter] postNotificationName:IPATControlActionNotification
                                                        object:nil
                                                      userInfo:@{IPATChgId: model[IPATCpRowFeature] ?: @"",
                                                                 IPATActKey: key}];
}

/// 功能侧要弹系统界面（文件 App 等）时让悬浮窗先躲开，结束再喊回来
- (void)handleVisibility:(NSNotification *)note {
    if ([self onMainNotify:note sel:_cmd]) return;
    id visible = note.userInfo[IPATVisVisible];
    if (![visible respondsToSelector:@selector(boolValue)]) return;
    BOOL show = [visible boolValue];
    if (self.window.hidden == !show) return;   // 状态没变就别重复操作、重复记日志
    self.window.hidden = !show;
    IPATCpLog(@"悬浮窗%@ 窗口hidden=%d 按钮=%@", show ? @"已恢复" : @"临时隐藏",
              self.window.hidden, NSStringFromCGRect(self.button.frame));
}

#pragma mark 通知

// 功能 dylib 的通知可能从后台线程发来（openconnect 回调、连接线程），
// UIKit 一律只能在主线程碰；这里统一先跳回主线程再处理
- (BOOL)onMainNotify:(NSNotification *)note sel:(SEL)sel {
    if ([NSThread isMainThread]) return NO;
    NSNotification *n = note;
    dispatch_async(dispatch_get_main_queue(), ^{ [self performSelector:sel withObject:n]; });
    return YES;
}

- (void)handleRegister:(NSNotification *)note {
    if ([self onMainNotify:note sel:_cmd]) return;
    NSDictionary *userInfo = note.userInfo;
    if (![userInfo isKindOfClass:[NSDictionary class]]) return;
    NSString *featureId = userInfo[IPATRegId];
    if (![featureId isKindOfClass:[NSString class]] || featureId.length == 0) return;

    self.features[featureId] = userInfo;
    IPATCpLog(@"功能已注册: %@", featureId);
    if (self.expanded) {
        [self rebuildContent];
        [self layoutPanel];
    } else {
        [self refreshButtonAppearance];
    }
}

- (void)handleStatus:(NSNotification *)note {
    if ([self onMainNotify:note sel:_cmd]) return;
    NSDictionary *userInfo = note.userInfo;
    if (![userInfo isKindOfClass:[NSDictionary class]]) return;
    NSString *featureId = userInfo[IPATRegId];
    NSString *detail = userInfo[IPATStaDetail];
    if (![featureId isKindOfClass:[NSString class]] || ![detail isKindOfClass:[NSString class]]) return;

    self.statuses[featureId] = detail;
    UILabel *label = self.detailLabels[featureId];
    if (label) label.text = detail;
}

/// 屏幕方向变了：窗口跟着转过去，按钮按「记下来的比例」重新落位，
/// 别留在屏幕外面（绝对坐标转屏之后必然跑偏）
- (void)handleOrientationChange {
    [self alignToAppWindow];
    // 系统转屏动画有 0.4 秒左右，动画期间设好的 bounds/transform 会被它盖回去，
    // 所以等动画收尾再对一次
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf alignToAppWindow];
    });
}

/// 和游戏窗口绑死：位置、尺寸、旋转角一律照抄，跟游戏画面永远重合
- (void)alignToAppWindow {
    if (!self.window) return;
    IPATAlignWindowToInterface(self.window, IPATAppKeyWindowExcluding(self.window));
    [self restoreButtonPosition];
    [self layoutPanel];
}

- (void)handleDidBecomeActive {
    // App 可能重建过窗口（比如 scene 重连），窗口没了或挂不到前台 scene 上就整个重建
    BOOL orphaned = NO;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = self.window.windowScene;
        orphaned = (scene == nil) || (scene.activationState != UISceneActivationStateForegroundActive);
    }
    if (!self.window || orphaned) {
        [self rebuildWindow];
    }
    UIWindow *app = IPATAppKeyWindowExcluding(self.window);
    IPATAlignWindowToInterface(self.window, app);
    [self restoreButtonPosition];
    [self layoutPanel];
    IPATCpLog(@"回到前台 窗口=%@ transform=%@ / 游戏窗口=%@ transform=%@ 展开=%d 按钮=%@",
              NSStringFromCGRect(self.window.bounds),
              NSStringFromCGAffineTransform(self.window.transform),
              NSStringFromCGRect(app.bounds), NSStringFromCGAffineTransform(app.transform),
              self.expanded, NSStringFromCGRect(self.button.frame));
}

@end

#pragma mark - 入口

__attribute__((constructor)) static void IPATControlPanelInit(void) {
    // 等主队列起来再碰 UIKit
    dispatch_async(dispatch_get_main_queue(), ^{
        [[IPATCpController shared] start];
    });
}
