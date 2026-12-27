//
//  DSHRootViewController.m
//  DSH
//

#import "DSHRootViewController.h"
#import "DSHHarness.h"
#import "DSHBootCoordinator.h"
#import "DSHLogViewController.h"
#import "DSHCapabilitiesViewController.h"
#import "DSHActivityViewController.h"
#import "DSHActivityLog.h"
#import "DSHTurnPresence.h"
#import "DSHBackgroundKeeper.h"
#import "DSHRootUpgrader.h"
#import "DSHStartupMetrics.h"
#import "DSHStatusOverlayView.h"
#import "TerminalViewController.h"
#import "AppDelegate.h"
#import <WebKit/WebKit.h>

static NSString *const kDSHUserAgentSuffix = @" DSH-iOS/1.0";

/// Chinese label for the harness state, used where the user reads it (About, VoiceOver).
static NSString *DSHHarnessStateDisplayName(DSHHarnessState state) {
    switch (state) {
        case DSHHarnessStateIdle: return @"空闲";
        case DSHHarnessStateStarting: return @"启动中";
        case DSHHarnessStateReady: return @"就绪";
        case DSHHarnessStateRestarting: return @"重启中";
        case DSHHarnessStateFailed: return @"失败";
        case DSHHarnessStateStopped: return @"已停止";
    }
    return @"";
}

/// Dynamic Type-aware font: the shell's fixed point sizes otherwise ignore the
/// user's text-size setting entirely.
static UIFont *DSHFont(UIFont *base) {
    return [[UIFontMetrics defaultMetrics] scaledFontForFont:base];
}

@interface DSHRootViewController () <WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate>
@property (nonatomic) WKWebView *webView;
@property (nonatomic) DSHStatusOverlayView *overlay;
@property (nonatomic) UIView *controlBar;
@property (nonatomic) NSLayoutConstraint *controlBarHeight;
@property (nonatomic) UILabel *titleLabel;
@property (nonatomic) UIView *statusDot;
@property (nonatomic) UIButton *menuButton;
@property (nonatomic) UIButton *activityIndicatorButton;
@property (nonatomic, nullable) TerminalViewController *terminalVC;
@property (nonatomic) uint16_t loadedPort;
@property (nonatomic, copy, nullable) NSString *loadedToken;
@property (nonatomic) BOOL pageLoaded;
@property (nonatomic) NSUInteger pageLoadGeneration;
@property (nonatomic) NSMutableDictionary<NSValue *, NSURL *> *downloadDestinations;
@property (nonatomic) NSMutableArray<WKWebView *> *popupWebViews;
@end

@implementation DSHRootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorNamed:@"DSHBackground"] ?: UIColor.systemBackgroundColor;
    self.downloadDestinations = [NSMutableDictionary dictionary];
    self.popupWebViews = [NSMutableArray array];

    [self buildWebView];
    [self buildControlBar];
    [self buildOverlay];

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(harnessStateChanged:) name:DSHHarnessStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(logChanged:) name:DSHLogBufferDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(bootStateChanged:) name:DSHBootStateDidChangeNotification object:nil];
    [self observeActivity];
    [DSHTurnPresence.shared start];
    [DSHBackgroundKeeper.shared start];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(turnWasInterrupted:)
                                               name:DSHTurnWasInterruptedNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(authTokenChanged:)
                                               name:DSHHarnessAuthTokenDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(modelListingAuthChanged:)
                                               name:DSHHarnessModelListingAuthDidChangeNotification object:nil];
    [self applyHarnessState];
    [self updateControlBarForTraitCollection];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

#pragma mark - Building the view

- (void)buildWebView {
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.allowsInlineMediaPlayback = YES;
    config.websiteDataStore = WKWebsiteDataStore.defaultDataStore;
    config.applicationNameForUserAgent = kDSHUserAgentSuffix;
    config.defaultWebpagePreferences.allowsContentJavaScript = YES;
    [self installWebScriptsForConfiguration:config];
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.allowsBackForwardNavigationGestures = NO;
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    self.webView.opaque = NO;
    self.webView.backgroundColor = UIColor.clearColor;
    self.webView.scrollView.backgroundColor = UIColor.clearColor;
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.accessibilityIdentifier = @"dsh.webview";
#if DEBUG
    if (@available(iOS 16.4, *))
        self.webView.inspectable = YES;
#endif
    [self.view addSubview:self.webView];
}

/// Injected at documentEnd: CSS layout/paint hints for long conversations and
/// a small JS layer that coalesces scrollIntoView storms (streaming tokens) to
/// one call per frame and scrolls a focused composer into view after the
/// keyboard has settled.
- (void)installWebScriptsForConfiguration:(WKWebViewConfiguration *)config {
    // Web P0 mobile fit: the desktop UI otherwise overflows iPhone portrait
    // (sidebar truncation, composer under the home indicator, dialogs wider
    // than the screen, horizontal scroll). Viewport meta is ensured first;
    // CSS then caps widths and respects safe areas.
    NSString *css = @"(function(){"
        "var m=document.querySelector('meta[name=viewport]');"
        "if(!m){m=document.createElement('meta');m.name='viewport';document.head&&document.head.appendChild(m);}"
        "m.content='width=device-width,initial-scale=1,viewport-fit=cover';"
        "var s=document.createElement('style');"
        "s.textContent=["
        "'html{-webkit-text-size-adjust:100%;}',"
        "'*{-webkit-tap-highlight-color:transparent;box-sizing:border-box;}',"
        "'html,body{max-width:100%;overflow-x:hidden;}',"
        "'body{font-family:-apple-system,system-ui,sans-serif;padding-left:env(safe-area-inset-left);padding-right:env(safe-area-inset-right);}',"
        "'img,video,canvas,svg{max-width:100%;height:auto;}',"
        "'pre,table{display:block;max-width:100%;overflow-x:auto;}',"
        "'[class*=sidebar],[class*=Sidebar],[class*=drawer],[class*=Drawer]{max-width:85vw !important;}',"
        "'[role=dialog],[class*=dialog],[class*=Dialog],[class*=modal],[class*=Modal]{max-width:calc(100vw - 32px) !important;max-height:calc(100dvh - 48px) !important;overflow-y:auto;}',"
        "'input,textarea,select{font-size:16px !important;}',"
        "'[class*=composer],[class*=Composer],[class*=input-area],[class*=InputArea]{padding-bottom:env(safe-area-inset-bottom);max-width:100vw;}',"
        "'button,[role=button]{min-height:44px;}',"
        "'[data-message-id],[class*=message-row],[class*=message-item]{content-visibility:auto;contain-intrinsic-size:auto 120px;max-width:100%;}'"
        "].join('');"
        "document.head&&document.head.appendChild(s);"
        "})();";
    NSString *js = @"(function(){"
        "if(window.__dshWebScriptsInstalled)return;window.__dshWebScriptsInstalled=true;"
        "var raf=window.requestAnimationFrame?window.requestAnimationFrame.bind(window):function(f){return setTimeout(f,16);};"
        "var orig=Element.prototype.scrollIntoView,queued=false,lastEl=null,lastArgs=null;"
        "Element.prototype.scrollIntoView=function(){var el=this,args=arguments;if(queued)return;queued=true;lastEl=el;lastArgs=args;"
        "raf(function(){queued=false;try{orig.apply(lastEl,lastArgs);}catch(_){}});};"
        "document.addEventListener('focusin',function(e){var t=e.target;if(!t||!t.tagName)return;"
        "var tag=t.tagName;if(tag==='INPUT'||tag==='TEXTAREA'||t.isContentEditable){"
        "setTimeout(function(){try{t.scrollIntoView({block:'center'});}catch(_){}},250);}},true);"
        "})();";
    WKUserScript *cssScript = [[WKUserScript alloc] initWithSource:css
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                  forMainFrameOnly:NO];
    WKUserScript *jsScript = [[WKUserScript alloc] initWithSource:js
                                                    injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                 forMainFrameOnly:YES];
    [config.userContentController addUserScript:cssScript];
    [config.userContentController addUserScript:jsScript];
}

- (void)buildControlBar {
    UIView *bar = [UIView new];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = [UIColor colorNamed:@"DSHBackground"] ?: UIColor.systemBackgroundColor;
    bar.accessibilityIdentifier = @"dsh.controlbar";
    self.controlBar = bar;
    [self.view addSubview:bar];

    UIView *dot = [UIView new];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.layer.cornerRadius = 4;
    dot.backgroundColor = UIColor.systemOrangeColor;
    dot.accessibilityIdentifier = @"dsh.statusdot";
    dot.isAccessibilityElement = YES;
    dot.accessibilityLabel = @"服务状态";
    self.statusDot = dot;

    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"DSH";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    title.adjustsFontForContentSizeCategory = YES;
    title.lineBreakMode = NSLineBreakByTruncatingTail;
    [title setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    title.textColor = UIColor.labelColor;
    title.accessibilityIdentifier = @"dsh.title";
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    self.titleLabel = title;
    [self updateControlBarForTraitCollection];

    // Mirrors iOS's own privacy indicator: something on the device was just
    // used, here is where to look. Hidden until it has something to say.
    UIButton *activity = [self barButtonWithSymbol:@"antenna.radiowaves.left.and.right"
                                            action:@selector(presentActivity)
                                        identifier:@"dsh.activityindicator"];
    activity.accessibilityLabel = @"最近的能力调用";
    activity.largeContentTitle = @"最近的能力调用";
    activity.showsLargeContentViewer = YES;
    activity.tintColor = UIColor.systemOrangeColor;
    activity.hidden = YES;
    self.activityIndicatorButton = activity;

    UIButton *menu = [self barButtonWithSymbol:@"ellipsis.circle" action:nil identifier:@"dsh.menu"];
    menu.tintColor = [UIColor colorNamed:@"DSHAccent"] ?: UIColor.systemBlueColor;
    menu.accessibilityLabel = @"更多";
    menu.largeContentTitle = @"更多";
    menu.showsLargeContentViewer = YES;
    menu.showsMenuAsPrimaryAction = YES;
    menu.menu = [self buildMenu];
    self.menuButton = menu;

    const CGFloat spacing = 8;
    const CGFloat minimumControlSize = 44;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[dot, title, [UIView new], activity, menu]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = spacing;
    [stack setCustomSpacing:0 afterView:title];
    [bar addSubview:stack];

    self.controlBarHeight = [bar.heightAnchor constraintGreaterThanOrEqualToConstant:minimumControlSize];
    // UIStackView collapses the activity button to zero width while hidden.
    NSLayoutConstraint *activityWidth = [activity.widthAnchor constraintGreaterThanOrEqualToConstant:minimumControlSize];
    activityWidth.priority = UILayoutPriorityRequired - 1;
    self.view.keyboardLayoutGuide.followsUndockedKeyboard = YES;
    [NSLayoutConstraint activateConstraints:@[
        [bar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [bar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        self.controlBarHeight,
        [stack.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:2 * spacing],
        [stack.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-spacing],
        [stack.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
        [dot.widthAnchor constraintEqualToConstant:8],
        [dot.heightAnchor constraintEqualToConstant:8],
        activityWidth,
        [activity.heightAnchor constraintGreaterThanOrEqualToConstant:minimumControlSize],
        [menu.widthAnchor constraintGreaterThanOrEqualToConstant:minimumControlSize],
        [menu.heightAnchor constraintGreaterThanOrEqualToConstant:minimumControlSize],

        [self.webView.topAnchor constraintEqualToAnchor:bar.bottomAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        // Keep the harness composer above the software keyboard. WKWebView's
        // own viewport updates are not reliable across iOS releases when its
        // scroll view uses contentInsetAdjustmentNever; the keyboard layout
        // guide makes the native contract explicit and is a no-op for a
        // hardware keyboard.
        [self.webView.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor],
    ]];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection == nil) return;
    if (![previousTraitCollection.preferredContentSizeCategory isEqualToString:self.traitCollection.preferredContentSizeCategory])
        [self updateControlBarForTraitCollection];
}

- (void)updateControlBarForTraitCollection {
    UIContentSizeCategory category = self.traitCollection.preferredContentSizeCategory;
    BOOL largeText = UIContentSizeCategoryCompareToCategory(category, UIContentSizeCategoryExtraLarge) != NSOrderedAscending;
    self.titleLabel.numberOfLines = largeText ? 2 : 1;
}

- (UIButton *)barButtonWithSymbol:(NSString *)symbol action:(nullable SEL)action identifier:(NSString *)identifier {
    UIButtonConfiguration *conf = [UIButtonConfiguration plainButtonConfiguration];
    conf.image = [UIImage systemImageNamed:symbol];
    conf.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    conf.contentInsets = NSDirectionalEdgeInsetsMake(8, 8, 8, 8);
    UIButton *button = [UIButton buttonWithConfiguration:conf primaryAction:nil];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.accessibilityIdentifier = identifier;
    if (action)
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIMenu *)buildMenu {
    __weak typeof(self) weakSelf = self;
    UIAction *reload = [UIAction actionWithTitle:@"重新加载" image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:@"dsh.reload" handler:^(UIAction *a) { [weakSelf reloadWebView]; }];
    UIAction *terminal = [UIAction actionWithTitle:@"终端" image:[UIImage systemImageNamed:@"terminal"] identifier:@"dsh.terminal.menu" handler:^(UIAction *a) { [weakSelf presentTerminal]; }];
    UIAction *capabilities = [UIAction actionWithTitle:@"设备能力" image:[UIImage systemImageNamed:@"switch.2"] identifier:@"dsh.capabilities" handler:^(UIAction *a) { [weakSelf presentCapabilities]; }];
    UIAction *activity = [UIAction actionWithTitle:@"活动记录" image:[UIImage systemImageNamed:@"list.bullet.rectangle"] identifier:@"dsh.activity" handler:^(UIAction *a) { [weakSelf presentActivity]; }];
    UIAction *log = [UIAction actionWithTitle:@"服务日志" image:[UIImage systemImageNamed:@"doc.text.magnifyingglass"] identifier:@"dsh.log" handler:^(UIAction *a) { [weakSelf presentLog]; }];
    UIAction *restart = [UIAction actionWithTitle:@"重启 Harness" image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"] identifier:@"dsh.restart" handler:^(UIAction *a) { [weakSelf confirmRestart]; }];
    restart.attributes = UIMenuElementAttributesDestructive;
    UIAction *repair = [UIAction actionWithTitle:@"修复 Linux 环境" image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] identifier:@"dsh.repair" handler:^(UIAction *a) { [weakSelf confirmRepair]; }];
    UIAction *safari = [UIAction actionWithTitle:@"在 Safari 中打开" image:[UIImage systemImageNamed:@"safari"] identifier:@"dsh.safari" handler:^(UIAction *a) {
        NSURL *url = DSHHarness.shared.baseURL;
        if (url) [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    }];
    UIAction *about = [UIAction actionWithTitle:@"关于 DSH" image:[UIImage systemImageNamed:@"info.circle"] identifier:@"dsh.about" handler:^(UIAction *a) { [weakSelf presentAbout]; }];
    BOOL backgroundOn = DSHBackgroundKeeper.shared.enabled;
    UIAction *background = [UIAction actionWithTitle:@"后台运行" image:[UIImage systemImageNamed:@"infinity"] identifier:@"dsh.background" handler:^(UIAction *a) {
        DSHBackgroundKeeper.shared.enabled = !DSHBackgroundKeeper.shared.enabled;
        weakSelf.menuButton.menu = [weakSelf buildMenu];
    }];
    background.state = backgroundOn ? UIMenuElementStateOn : UIMenuElementStateOff;
    NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObjects:reload, terminal, background, nil];
    [children addObjectsFromArray:@[capabilities, activity, log, [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[safari, restart, repair]], about]];
    return [UIMenu menuWithChildren:children];
}

- (void)buildOverlay {
    self.overlay = [[DSHStatusOverlayView alloc] initWithFrame:CGRectZero];
    self.overlay.translatesAutoresizingMaskIntoConstraints = NO;
    __weak typeof(self) weakSelf = self;
    self.overlay.retryHandler = ^{ [DSHHarness.shared restart]; };
    self.overlay.terminalHandler = ^{ [weakSelf presentTerminal]; };
    self.overlay.logHandler = ^{ [weakSelf presentLog]; };
    [self.view addSubview:self.overlay];
    [NSLayoutConstraint activateConstraints:@[
        [self.overlay.topAnchor constraintEqualToAnchor:self.controlBar.bottomAnchor],
        [self.overlay.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.overlay.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.overlay.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
}

#pragma mark - Harness state

- (void)harnessStateChanged:(NSNotification *)note {
    [self applyHarnessState];
}

- (void)bootStateChanged:(NSNotification *)note {
    [self applyHarnessState];
}

- (void)logChanged:(NSNotification *)note {
    [self.overlay setLogText:[DSHHarness.shared.log tail:12]];
}

- (void)applyHarnessState {
    DSHHarness *h = DSHHarness.shared;
    UIColor *dotColor;
    switch (h.state) {
        case DSHHarnessStateReady: dotColor = UIColor.systemGreenColor; break;
        case DSHHarnessStateFailed: dotColor = UIColor.systemRedColor; break;
        case DSHHarnessStateStopped: dotColor = UIColor.systemGrayColor; break;
        default: dotColor = UIColor.systemOrangeColor; break;
    }
    self.statusDot.backgroundColor = dotColor;
    self.statusDot.accessibilityValue = h.port
        ? [NSString stringWithFormat:@"%@ · 端口 %u", DSHHarnessStateDisplayName(h.state), h.port]
        : DSHHarnessStateDisplayName(h.state);
    self.titleLabel.text = @"DSH";

    // Before the guest is up, the boot coordinator owns the overlay.
    DSHBootCoordinator *boot = DSHBootCoordinator.shared;
    if (boot.phase != DSHBootPhaseReady) {
        if (boot.phase == DSHBootPhaseFailed) {
            [self.overlay showFailure:boot.statusMessage];
        } else {
            [self.overlay showStarting:boot.statusMessage];
            [self.overlay setDeterminateProgress:boot.progress
                                          detail:boot.progress >= 0
                                                 ? [NSString stringWithFormat:@"%.0f%% · 仅首次启动", boot.progress * 100]
                                                 : @"首次启动需要一点时间"];
        }
        return;
    }

    switch (h.state) {
        case DSHHarnessStateIdle:
        case DSHHarnessStateStarting:
            // Any (re)start invalidates the loaded page: a same-port
            // restart mints a new auth token, and the old page would keep
            // calling settings APIs with the dead one (welcome-notice
            // "cannot save" red text, key refill not sticking).
            self.pageLoaded = NO;
            self.loadedPort = 0;
            self.loadedToken = nil;
            [self.overlay showStarting:@"正在启动 DeepSeek Harness…"];
            [self.overlay setProgressStartedAt:h.launchStartedAt ?: NSDate.date expected:h.expectedStartupDuration];
            break;
        case DSHHarnessStateRestarting:
            [self.overlay showStarting:@"正在重启 Harness…"];
            [self.overlay setProgressStartedAt:nil expected:0];
            self.pageLoaded = NO;
            self.loadedPort = 0;
            self.loadedToken = nil;
            break;
        case DSHHarnessStateReady:
            if (!self.pageLoaded || self.loadedPort != h.port ||
                ![self.loadedToken isEqualToString:h.authToken ?: @""])
                [self loadHarness];
            else
                [self.overlay hide];
            break;
        case DSHHarnessStateFailed:
            self.pageLoaded = NO;
            self.loadedToken = nil;
            [self.overlay showFailure:h.lastError ?: @"无法启动 Harness。"];
            break;
        case DSHHarnessStateStopped:
            self.pageLoaded = NO;
            self.loadedToken = nil;
            [self.overlay showFailure:@"Harness 已停止。"];
            break;
    }
    if (h.modelListingAuthFailed && h.state == DSHHarnessStateReady)
        self.titleLabel.text = @"DSH · API key 已失效，请在 Models 页重填";
}

- (void)loadHarness {
    NSURL *url = DSHHarness.shared.baseURL;
    if (url == nil)
        return;
    [self.overlay showStarting:@"正在加载界面…"];
    [self.overlay setProgressStartedAt:nil expected:0];
    self.loadedPort = DSHHarness.shared.port;
    self.loadedToken = DSHHarness.shared.authToken ?: @"";
    self.pageLoaded = NO;
    self.pageLoadGeneration++;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [self.webView loadRequest:req];
}

/// The server's auth token can show up on stdout after the HTTP probe already
/// saw the 401 and went Ready (slow launches read pipes later than sockets).
/// Reload the page with the tokenized URL as soon as it arrives.
- (void)authTokenChanged:(NSNotification *)note {
    // Ready: reload now with the fresh token. Starting: do not drop the
    // event — applyHarnessState compares loadedToken on Ready and reloads
    // then, so a token captured mid-start is never swallowed.
    if (DSHHarness.shared.state == DSHHarnessStateReady)
        [self loadHarness];
}

- (void)modelListingAuthChanged:(NSNotification *)note {
    [self applyHarnessState];
    if (DSHHarness.shared.modelListingAuthFailed) {
        // Title alone is easy to miss while filling the key; say it once.
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"DeepSeek API key 已失效"
            message:@"模型列表拉取被拒绝（401），页面显示的是内置目录，模型版本标签可能过期。请在 Models 页重新填写有效的 key。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        UIViewController *presenter = self.presentedViewController ?: self;
        if (presenter.presentedViewController == nil)
            [presenter presentViewController:alert animated:YES completion:nil];
    }
}

- (void)sceneDidBecomeActive {
    // After a suspension the page's websocket/SSE may be gone; the client
    // reconnects on its own, but a dead server needs a restart + reload.
    if (DSHHarness.shared.state != DSHHarnessStateReady || !self.pageLoaded)
        return;
    double leftAt = [NSUserDefaults.standardUserDefaults doubleForKey:@"DSHCheckpointAt"];
    NSTimeInterval away = leftAt > 0 ? NSDate.date.timeIntervalSince1970 - leftAt : 0;
    [DSHHarness.shared.log append:@"[dsh-ios] foreground: verifying harness"];
    __weak typeof(self) weakSelf = self;
    [DSHHarness.shared verifyAliveWithCompletion:^(BOOL alive) {
        typeof(self) self = weakSelf;
        if (self == nil) return;
        if (!alive) { self.pageLoaded = NO; return; }    // harness restarts itself → state change → reload
        if (away > 30) [self loadHarness];                // long background → the stream is certainly stale
    }];
}

#pragma mark - Actions

- (void)reloadWebView {
    if (DSHHarness.shared.state == DSHHarnessStateReady)
        [self loadHarness];
    else
        [DSHHarness.shared start];
}

- (void)confirmRestart {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重启 Harness？"
                                                                   message:@"正在运行的智能体会话会被中断；会话仍保留在磁盘上。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重启" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [DSHHarness.shared restart];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmRepair {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"修复 Linux 环境？"
        message:@"下次启动时，DSH 会重新安装内置的 Linux 系统，并迁移你的会话、凭据和工作区。迁移成功前，当前系统会一直保留。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"下次启动时修复" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [DSHRootUpgrader.shared scheduleRepairOnNextLaunch];
        [DSHHarness.shared.log append:@"[dsh-ios] Linux environment repair scheduled for next launch"];
        UIAlertController *done = [UIAlertController alertControllerWithTitle:@"已安排修复"
            message:@"关闭 DSH 后重新打开。新系统启动完成后，会自动迁移你的用户数据。"
            preferredStyle:UIAlertControllerStyleAlert];
        [done addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:done animated:YES completion:nil];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentTerminal {
    // iSH's terminal offers to "install the built-in APK" on first use; our
    // guest ships with apk already, so skip that startup message.
    [NSUserDefaults.standardUserDefaults setInteger:1 forKey:@"Skip Startup Message"];
    if (self.terminalVC == nil) {
        UIStoryboard *sb = [UIStoryboard storyboardWithName:@"Terminal" bundle:nil];
        TerminalViewController *vc = [sb instantiateInitialViewController];
        vc.sceneSession = nil; // never let a shell exit tear down our scene
        vc.modalPresentationStyle = UIModalPresentationPageSheet;
        [vc startNewSession];
        self.terminalVC = vc;
    }
    if (self.terminalVC.presentingViewController != nil)
        return;
    [self presentViewController:self.terminalVC animated:YES completion:nil];
}

- (void)presentLog {
    DSHLogViewController *vc = [[DSHLogViewController alloc] initWithLog:DSHHarness.shared.log];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)presentCapabilities {
    DSHCapabilitiesViewController *vc = [DSHCapabilitiesViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)presentActivity {
    DSHActivityViewController *vc = [DSHActivityViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)presentAbout {
    DSHHarness *h = DSHHarness.shared;
    NSString *version = [NSString stringWithFormat:@"%@ (%@)",
                         [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"],
                         [NSBundle.mainBundle objectForInfoDictionaryKey:(NSString *) kCFBundleVersionKey]];
    NSString *message = [NSString stringWithFormat:
                         @"DSH %@\n\nDeepSeek Harness 运行在本 App 内的 Alpine Linux 虚拟机（iSH ARM64 模拟器）中。\n\n服务器：%@\n状态：%@\n启动：%.1f 秒 · 重启：%lu 次\n\n%@",
                         version, h.port ? [NSString stringWithFormat:@"http://127.0.0.1:%u/", h.port] : @"–", DSHHarnessStateDisplayName(h.state), h.lastStartupDuration,
                         (unsigned long) h.restartCount, DSHStartupMetrics.shared.summary];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"关于 DSH" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - A turn that did not survive the background

/// Long enough to read once, and it goes away on the next status update anyway.
static const NSTimeInterval kInterruptedNoticeVisible = 8;

- (void)turnWasInterrupted:(NSNotification *)note {
    // The bar, not an alert: the user came back to carry on, and a dialog to
    // dismiss first would be in the way of the thing they returned for.
    BOOL ready = [note.userInfo[DSHTurnRecoveryStatusKey] isEqualToString:@"server-ready"];
    self.titleLabel.text = ready ? @"DSH · 正在检查中断的回合" : @"DSH · 回合已中断";
    self.titleLabel.accessibilityLabel =
        ready ? @"DSH 离开期间一个回合被中断了。服务器可用；重试前请先查看对话。"
              : @"DSH 离开期间一个回合被中断，且服务器不可用。DSH 正在恢复。";
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(applyHarnessState) object:nil];
    [self performSelector:@selector(applyHarnessState) withObject:nil afterDelay:kInterruptedNoticeVisible];
}

#pragma mark - Capability activity indicator

/// Long enough to notice out of the corner of an eye, short enough that it
/// means "just now" rather than "at some point today".
static const NSTimeInterval kActivityIndicatorVisible = 6;

- (void)observeActivity {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(activityChanged)
                                               name:DSHActivityLogDidChangeNotification object:nil];
}

- (void)activityChanged {
    DSHActivityEntry *latest = DSHActivityLog.shared.entries.firstObject;
    // Only device capabilities light it up. A shell command in the guest is
    // recorded, but it is not the thing the user needs to be told about.
    if (latest.source != DSHActivitySourceCapability || -latest.date.timeIntervalSinceNow > kActivityIndicatorVisible)
        return;
    [self showActivityIndicatorFor:latest];
}

- (void)showActivityIndicatorFor:(DSHActivityEntry *)entry {
    self.activityIndicatorButton.tintColor = entry.outcome == DSHActivityOutcomeOK
        ? UIColor.systemOrangeColor : UIColor.systemGrayColor;
    self.activityIndicatorButton.accessibilityLabel =
        [NSString stringWithFormat:@"%@ 使用 %@", entry.name, DSHActivityOutcomeDisplayName(entry.outcome)];
    if (self.activityIndicatorButton.isHidden) {
        self.activityIndicatorButton.hidden = NO;
        self.activityIndicatorButton.alpha = 0;
        [UIView animateWithDuration:0.2 animations:^{ self.activityIndicatorButton.alpha = 1; }];
    }
    // Each new call restarts the clock, so a busy stretch stays lit throughout
    // rather than flickering once per call.
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(hideActivityIndicator) object:nil];
    [self performSelector:@selector(hideActivityIndicator) withObject:nil afterDelay:kActivityIndicatorVisible];
}

- (void)hideActivityIndicator {
    [UIView animateWithDuration:0.3 animations:^{
        self.activityIndicatorButton.alpha = 0;
    } completion:^(BOOL finished) {
        self.activityIndicatorButton.hidden = YES;
    }];
}

#pragma mark - Keyboard shortcuts

- (NSArray<UIKeyCommand *> *)keyCommands {
    UIKeyCommand *reload = [UIKeyCommand keyCommandWithInput:@"r" modifierFlags:UIKeyModifierCommand action:@selector(reloadWebView)];
    reload.discoverabilityTitle = @"重新加载";
    UIKeyCommand *terminal = [UIKeyCommand keyCommandWithInput:@"t" modifierFlags:UIKeyModifierCommand | UIKeyModifierShift action:@selector(presentTerminal)];
    terminal.discoverabilityTitle = @"终端";
    return @[reload, terminal];
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

#pragma mark - WKNavigationDelegate

- (BOOL)isHarnessURL:(NSURL *)url {
    NSURL *base = DSHHarness.shared.baseURL;
    return base != nil && [url.host isEqualToString:base.host] && [url.port isEqual:base.port ?: @80];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = action.request.URL;
    BOOL isPopup = webView != self.webView;
    if (url == nil) {
        decisionHandler(isPopup ? WKNavigationActionPolicyCancel : WKNavigationActionPolicyAllow);
        return;
    }
    NSString *scheme = url.scheme.lowercaseString;
    NSString *host = url.host.lowercaseString;
    BOOL isHTTP = [scheme isEqualToString:@"http"];
    BOOL isHTTPS = [scheme isEqualToString:@"https"];
    BOOL isLoopback = [host isEqualToString:@"localhost"] || [host isEqualToString:@"127.0.0.1"];
    // Popups share cookies with the harness page, so only https (OAuth
    // providers), loopback http (local callbacks) and inert schemes may
    // navigate in-app; file/custom schemes are blocked.
    if ([scheme isEqualToString:@"about"] || [scheme isEqualToString:@"blob"] ||
        [scheme isEqualToString:@"data"] ||
        ((isHTTP || isHTTPS) && [self isHarnessURL:url]) ||
        (isPopup && (isHTTPS || (isHTTP && isLoopback)))) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    if ([scheme isEqualToString:@"mailto"] ||
        (isPopup && [scheme isEqualToString:@"tel"]) ||
        (!isPopup && (isHTTP || isHTTPS))) {
        // External links from the main harness page open in Safari.
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    } else {
        [DSHHarness.shared.log append:[NSString stringWithFormat:
            @"[dsh-ios] blocked %@ navigation scheme=%@ host=%@",
            isPopup ? @"popup" : @"main", scheme ?: @"", host ?: @""]];
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)response decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    if (!response.canShowMIMEType) {
        decisionHandler(WKNavigationResponsePolicyDownload);
        return;
    }
    if ([response.response isKindOfClass:NSHTTPURLResponse.class]) {
        NSString *disposition = ((NSHTTPURLResponse *) response.response).allHeaderFields[@"Content-Disposition"];
        if ([disposition.lowercaseString hasPrefix:@"attachment"]) {
            decisionHandler(WKNavigationResponsePolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (webView != self.webView) return;
    self.pageLoaded = YES;
    [DSHHarness.shared.log append:[NSString stringWithFormat:@"[perf] web interface loaded (harness %.3fs)", DSHHarness.shared.lastStartupDuration]];
    [DSHStartupMetrics.shared mark:@"web_ready"];
    [self.overlay hide];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (webView != self.webView) return;
    [self handleLoadError:error];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (webView != self.webView) return;
    [self handleLoadError:error];
}

- (void)handleLoadError:(NSError *)error {
    if (error.code == NSURLErrorCancelled)
        return;
    self.pageLoaded = NO;
    NSUInteger generation = self.pageLoadGeneration;
    [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] page load failed: %@", error.localizedDescription]];
    [self.overlay showStarting:@"正在等待 Harness…"];
    // The server was answering a moment ago; give it a beat and retry, and
    // let the harness restart it if it is really gone.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self == nil || self.pageLoaded || generation != self.pageLoadGeneration)
            return;
        [DSHHarness.shared verifyAliveWithCompletion:^(BOOL alive) {
            if (alive) [self loadHarness];
        }];
    });
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (webView != self.webView) {
        [self webViewDidClose:webView];
        return;
    }
    [DSHHarness.shared.log appendCritical:@"[dsh-ios] web content process terminated; reloading"];
    self.pageLoaded = NO;
    if (DSHHarness.shared.state == DSHHarnessStateReady)
        [self loadHarness];
}

- (void)webView:(WKWebView *)webView navigationResponse:(WKNavigationResponse *)navigationResponse didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)navigationAction didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

#pragma mark - WKDownloadDelegate

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response suggestedFilename:(NSString *)suggestedFilename completionHandler:(void (^)(NSURL * _Nullable))completionHandler {
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [docs URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = suggestedFilename.length ? suggestedFilename : @"download";
    NSURL *dest = [dir URLByAppendingPathComponent:name];
    NSUInteger n = 1;
    while ([NSFileManager.defaultManager fileExistsAtPath:dest.path]) {
        NSString *stem = name.stringByDeletingPathExtension, *ext = name.pathExtension;
        NSString *alt = ext.length ? [NSString stringWithFormat:@"%@-%lu.%@", stem, (unsigned long) n++, ext] : [NSString stringWithFormat:@"%@-%lu", stem, (unsigned long) n++];
        dest = [dir URLByAppendingPathComponent:alt];
    }
    self.downloadDestinations[[NSValue valueWithNonretainedObject:download]] = dest;
    completionHandler(dest);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSValue *key = [NSValue valueWithNonretainedObject:download];
    NSURL *dest = self.downloadDestinations[key];
    [self.downloadDestinations removeObjectForKey:key];
    if (dest == nil)
        return;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[dest] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.menuButton;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    [self.downloadDestinations removeObjectForKey:[NSValue valueWithNonretainedObject:download]];
    [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] download failed: %@", error.localizedDescription]];
}

#pragma mark - WKUIDelegate

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration forNavigationAction:(WKNavigationAction *)navigationAction windowFeatures:(WKWindowFeatures *)windowFeatures {
    NSURL *url = navigationAction.request.URL;
    // Plain target=_blank links on external pages still open in Safari.
    if (navigationAction.navigationType == WKNavigationTypeLinkActivated && url != nil && ![url.scheme isEqualToString:@"about"]) {
        if ([self isHarnessURL:url])
            [webView loadRequest:navigationAction.request];
        else
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        return nil;
    }
    // Script-driven window.open() (e.g. OAuth login flow opening about:blank then redirecting):
    // present a modal WKWebView sharing the same configuration/cookies so window.opener stays intact.
    WKWebView *popup = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:configuration];
    popup.navigationDelegate = self;
    popup.UIDelegate = self;
    popup.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.popupWebViews addObject:popup];

    UIViewController *hostVC = [UIViewController new];
    hostVC.view.backgroundColor = UIColor.systemBackgroundColor;
    hostVC.title = @"账号登录";
    popup.frame = hostVC.view.bounds;
    [hostVC.view addSubview:popup];
    hostVC.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(dismissTopPopup)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:hostVC];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    UIViewController *presenter = self.presentedViewController ?: self;
    [presenter presentViewController:nav animated:YES completion:nil];
    return popup;
}

- (void)webViewDidClose:(WKWebView *)webView {
    if (webView == self.webView) return;
    [self.popupWebViews removeObject:webView];
    UIViewController *vc = (UIViewController *) webView.nextResponder;
    while (vc != nil && ![vc isKindOfClass:UIViewController.class]) {
        vc = (UIViewController *) vc.nextResponder;
    }
    UIViewController *toDismiss = vc.navigationController ?: vc;
    if (toDismiss != nil && toDismiss != self) {
        [toDismiss dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)dismissTopPopup {
    WKWebView *popup = self.popupWebViews.lastObject;
    if (popup != nil) {
        [self webViewDidClose:popup];
    } else if (self.presentedViewController != nil) {
        [self.presentedViewController dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(NO); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(YES); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString * _Nullable))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:prompt preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = defaultText; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(alert.textFields.firstObject.text); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Status bar

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleDefault;
}

@end
