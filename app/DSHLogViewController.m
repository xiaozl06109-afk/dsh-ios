//
//  DSHLogViewController.m
//  DSH
//

#import "DSHLogViewController.h"

@interface DSHLogViewController ()
@property (nonatomic) DSHLogBuffer *log;
@property (nonatomic) UITextView *textView;
@end

@implementation DSHLogViewController

- (instancetype)initWithLog:(DSHLogBuffer *)log {
    if (self = [super initWithNibName:nil bundle:nil]) {
        _log = log;
        self.title = @"服务日志";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UITextView *tv = [UITextView new];
    tv.editable = NO;
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.textColor = UIColor.labelColor;
    tv.backgroundColor = UIColor.systemBackgroundColor;
    tv.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    tv.alwaysBounceVertical = YES;
    tv.accessibilityIdentifier = @"dsh.logview";
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:tv];
    self.textView = tv;
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(share:)],
    ];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空" style:UIBarButtonItemStylePlain target:self action:@selector(clear)];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh) name:DSHLogBufferDidChangeNotification object:self.log];
    [self refresh];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)refresh {
    NSString *current = [self.log.lines componentsJoinedByString:@"\n"];
    if ([current containsString:@"API key 被拒绝"] &&
        ![current containsString:@"model listing 已恢复"])
        current = [@"⚠️ DeepSeek API key 已失效（401）：请在 Models 页重填 key。\n\n" stringByAppendingString:current];
    NSString *text = current;
    if (self.log.previousLaunchTail.length) {
        // The previous launch's tail is where the death cause lives after a
        // restart; show it above this launch instead of hiding it in files.
        NSMutableString *combined = [NSMutableString string];
        if (self.log.previousLaunchAbnormal)
            [combined appendString:@"⚠️ 上次异常退出（崩溃或被系统杀掉），以下是上次启动日志尾部：\n"];
        else
            [combined appendString:@"===== 上次启动日志（尾部）=====\n"];
        [combined appendString:self.log.previousLaunchTail];
        [combined appendString:@"\n\n===== 本次启动 =====\n"];
        [combined appendString:current];
        text = combined;
    }
    BOOL atBottom = self.textView.contentOffset.y >= self.textView.contentSize.height - self.textView.bounds.size.height - 40;
    self.textView.text = text;
    if (atBottom && text.length)
        [self.textView scrollRangeToVisible:NSMakeRange(text.length - 1, 1)];
}

- (void)done {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)clear {
    [self.log clear];
}

- (void)share:(UIBarButtonItem *)sender {
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[self.log.diagnosticReport] applicationActivities:nil];
    vc.popoverPresentationController.barButtonItem = sender;
    [self presentViewController:vc animated:YES completion:nil];
}

@end
