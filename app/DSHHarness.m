//
//  DSHHarness.m
//  DSH
//

#import "DSHHarness.h"
#import "DSHPortAllocator.h"
#import "DSHReadinessProbe.h"
#import "DSHGuestLauncher.h"
#import "DSHStartupMetrics.h"
#import <UIKit/UIApplication.h>
#import <mach/mach.h>
#import <os/proc.h>

NSNotificationName const DSHHarnessStateDidChangeNotification = @"DSHHarnessStateDidChangeNotification";
NSNotificationName const DSHHarnessAuthTokenDidChangeNotification = @"DSHHarnessAuthTokenDidChange";
NSNotificationName const DSHHarnessModelListingAuthDidChangeNotification = @"DSHHarnessModelListingAuthDidChange";

/// Exit codes above 128 are 128+signal in the guest shell convention.
/// Naming the signal turns "exit 132" into an actionable death cause
/// (132 = SIGILL: native code hit an instruction iSH does not implement).
static NSString *DSHSignalNameForExitCode(int exitCode) {
    if (exitCode <= 128 || exitCode > 128 + 64) return nil;
    switch (exitCode - 128) {
        case 4: return @"SIGILL（非法指令，原生模块与模拟器不兼容）";
        case 6: return @"SIGABRT（进程自杀，常见于 V8 OOM/断言）";
        case 9: return @"SIGKILL（被系统杀掉，常见于内存压力）";
        case 11: return @"SIGSEGV（段错误）";
        case 15: return @"SIGTERM";
        default: return [NSString stringWithFormat:@"信号 %d", exitCode - 128];
    }
}
static NSString *const kExpectedStartupKey = @"DSHExpectedStartupDuration";
static const NSTimeInterval kDefaultExpectedStartup = 25;
static NSString *const kRecentFailuresKey = @"DSHHarnessRecentFailures.1";
static const NSTimeInterval kPersistentFailureWindow = 10 * 60;

NSString *DSHHarnessStateName(DSHHarnessState state) {
    switch (state) {
        case DSHHarnessStateIdle: return @"idle";
        case DSHHarnessStateStarting: return @"starting";
        case DSHHarnessStateReady: return @"ready";
        case DSHHarnessStateRestarting: return @"restarting";
        case DSHHarnessStateFailed: return @"failed";
        case DSHHarnessStateStopped: return @"stopped";
    }
    return @"?";
}

@interface DSHHarness ()
@property (nonatomic) id<DSHGuestProcessLauncher> launcher;
@property (nonatomic, readwrite) DSHHarnessState state;
@property (nonatomic, readwrite) uint16_t port;
@property (nonatomic, readwrite) DSHLogBuffer *log;
@property (nonatomic, readwrite) NSUInteger restartCount;
@property (nonatomic, readwrite, nullable) NSString *lastError;
@property (nonatomic, readwrite) int guestPid;
@property (nonatomic, readwrite) NSTimeInterval lastStartupDuration;
@property (nonatomic) NSUInteger consecutiveCrashes;
@property (nonatomic) NSUInteger launchGeneration;
@property (nonatomic, nullable) DSHReadinessProbe *probe;
@property (nonatomic) BOOL userStopped;
@property (nonatomic) NSDate *lastLaunchAt;
@property (nonatomic) BOOL healthCheckInFlight;
@property (nonatomic) NSMutableArray<void (^)(BOOL)> *healthCheckCompletions;
@property (nonatomic) BOOL tracksPersistentFailures;
@property (nonatomic, copy, readwrite, nullable) NSString *authToken;
@property (nonatomic, readwrite) BOOL modelListingAuthFailed;
@property (nonatomic) NSUInteger tokenWaitAttempts;
/// Last guest stderr lines, flushed to the persistent log on exit: a
/// SIGILL death otherwise leaves no trace of what the guest last said.
@property (nonatomic) NSMutableArray<NSString *> *recentStderr;
@end

@implementation DSHHarness

+ (instancetype)shared {
    static DSHHarness *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[DSHHarness alloc] initWithLauncher:[DSHGuestLauncher new]];
    });
    return shared;
}

- (instancetype)initWithLauncher:(id<DSHGuestProcessLauncher>)launcher {
    if (self = [super init]) {
        _launcher = launcher;
        _log = [[DSHLogBuffer alloc] initPersistentWithCapacity:1000];
        _serverExecutable = @"/usr/local/bin/dsh-serve";
        _extraEnvironment = @{};
        _preferredPort = 3080;
        _startupTimeout = 240;
        _maxConsecutiveCrashes = 4;
        _state = DSHHarnessStateIdle;
        _healthCheckCompletions = [NSMutableArray array];
        _recentStderr = [NSMutableArray array];
        _tracksPersistentFailures = [launcher isKindOfClass:DSHGuestLauncher.class];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(didReceiveMemoryWarning:)
                                                   name:UIApplicationDidReceiveMemoryWarningNotification
                                                 object:nil];
    }
    return self;
}

- (NSTimeInterval)expectedStartupDuration {
    double stored = [NSUserDefaults.standardUserDefaults doubleForKey:kExpectedStartupKey];
    return stored > 1 ? stored : kDefaultExpectedStartup;
}

- (NSDate *)launchStartedAt {
    return self.state == DSHHarnessStateStarting ? self.lastLaunchAt : nil;
}

- (NSURL *)baseURL {
    if (self.port == 0)
        return nil;
    NSString *s = [NSString stringWithFormat:@"http://127.0.0.1:%u/", self.port];
    if (self.authToken.length > 0)
        s = [s stringByAppendingFormat:@"?token=%@", self.authToken];
    return [NSURL URLWithString:s];
}

- (void)setState:(DSHHarnessState)state {
    if (_state == state)
        return;
    _state = state;
    [self.log appendCritical:[NSString stringWithFormat:@"[dsh-ios] state -> %@", DSHHarnessStateName(state)]];
    [NSNotificationCenter.defaultCenter postNotificationName:DSHHarnessStateDidChangeNotification object:self];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self
                                                  name:UIApplicationDidReceiveMemoryWarningNotification
                                                object:nil];
}

/// Jetsam kills are silent; a memory warning with the remaining budget and
/// footprint in the persistent log is often the only death-cause breadcrumb.
- (void)didReceiveMemoryWarning:(NSNotification *)notification {
    mach_task_basic_info_data_t info = {0};
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                                     (task_info_t) &info, &count);
    const unsigned long long bytesPerMB = 1024ULL * 1024ULL;
    unsigned long long availableMB = os_proc_available_memory() / bytesPerMB;
    unsigned long long footprintMB = result == KERN_SUCCESS ? info.resident_size / bytesPerMB : 0;
    [self.log appendCritical:[NSString stringWithFormat:
        @"[dsh-ios] memory warning: available=%lluMB footprint=%lluMB state=%@ guestPid=%d",
        availableMB, footprintMB, DSHHarnessStateName(self.state), self.guestPid]];
}

#pragma mark - Control

- (void)start {
    NSAssert(NSThread.isMainThread, @"start on main");
    self.userStopped = NO;
    if (self.state == DSHHarnessStateStarting || self.state == DSHHarnessStateReady)
        return;
    if (self.recentPersistentFailureCount >= self.maxConsecutiveCrashes) {
        self.lastError = @"最近几次启动中 Harness 反复失败。请用「重启 Harness」再试；若仍然失败，请用「修复 Linux 环境」。";
        [self.log append:@"[dsh-ios] persistent crash-loop fuse is open"];
        self.state = DSHHarnessStateFailed;
        return;
    }
    self.consecutiveCrashes = 0;
    [self launch];
}

- (void)stop {
    NSAssert(NSThread.isMainThread, @"stop on main");
    self.userStopped = YES;
    self.launchGeneration++;
    [self.probe cancel];
    self.probe = nil;
    if (self.guestPid > 0) {
        [self.launcher killProcess:self.guestPid signal:SIGTERM];
        self.guestPid = 0;
    }
    self.state = DSHHarnessStateStopped;
}

- (void)restart {
    NSAssert(NSThread.isMainThread, @"restart on main");
    [self.log append:@"[dsh-ios] restart requested"];
    [self stop];
    NSUInteger generation = self.launchGeneration;
    self.userStopped = NO;
    self.consecutiveCrashes = 0;
    [self clearPersistentFailures];
    self.restartCount++;
    // Give the old process a moment to release the port.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // If start/reload launched meanwhile, generation moved on and this
        // delayed launch must not create a second guest on the same port.
        if (generation == self.launchGeneration && !self.userStopped &&
            self.state == DSHHarnessStateStopped)
            [self launch];
    });
}

- (void)launch {
    self.launchGeneration++;
    NSUInteger generation = self.launchGeneration;

    // Keep the previous port if it is still free so a restart lands on the
    // same URL; otherwise pick a fresh one.
    uint16_t port = self.port;
    if (port == 0 || ![DSHPortAllocator isLoopbackPortFree:port])
        port = [DSHPortAllocator freeLoopbackPortStartingAt:self.preferredPort span:20];
    if (port == 0) {
        self.lastError = @"3080–3099 之间没有空闲的回环端口。";
        [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
        self.state = DSHHarnessStateFailed;
        return;
    }
    self.port = port;
    self.lastError = nil;
    self.lastLaunchAt = NSDate.date;
    self.authToken = nil;
    self.tokenWaitAttempts = 0;
    self.state = DSHHarnessStateStarting;

    NSMutableDictionary *env = [self.extraEnvironment mutableCopy];
    env[@"DSH_PORT"] = [NSString stringWithFormat:@"%u", port];
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] launching %@ on port %u", self.serverExecutable, port]];

    __weak typeof(self) weakSelf = self;
    int pid = [self.launcher launchExecutable:self.serverExecutable
                                    arguments:@[]
                                  environment:env
                                         line:^(NSString *line, BOOL isStdErr) {
        [weakSelf.log append:line];
        [weakSelf noteGuestLine:line isStdErr:isStdErr generation:generation];
        [weakSelf noteServerLine:line generation:generation port:port];
    } exit:^(int exitCode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf processExitedWithCode:exitCode generation:generation];
        });
    }];
    if (pid < 0) {
        self.lastError = [NSString stringWithFormat:@"无法启动 %@（错误 %d）。", self.serverExecutable, pid];
        [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
        self.guestPid = 0;
        [self scheduleRelaunchAfterFailure];
        return;
    }
    self.guestPid = pid;
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] guest pid %d", pid]];

    // A shorter interval trims up to 250 ms from the visible startup tail
    // without adding meaningful work during the roughly 20-second guest boot.
    self.probe = [[DSHReadinessProbe alloc] initWithURL:self.baseURL interval:1.0 timeout:self.startupTimeout];
    [self.probe startWithHandler:^(BOOL ready, NSTimeInterval elapsed) {
        typeof(self) self = weakSelf;
        if (self == nil || generation != self.launchGeneration)
            return;
        if (ready) {
            [self awaitWebTokenThenBecomeReadyWithElapsed:elapsed generation:generation];
        } else if (self.state == DSHHarnessStateStarting) {
            self.lastError = [NSString stringWithFormat:@"Harness 在 %.0f 秒内没有响应。", self.startupTimeout];
            [self.log append:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
            self.launchGeneration++;   // the kill below must not count as a second failure
            if (self.guestPid > 0)
                [self.launcher killProcess:self.guestPid signal:SIGKILL];
            self.guestPid = 0;
            [self scheduleRelaunchAfterFailure];
        }
    }];
}

/// Watches guest output for death-cause breadcrumbs (stderr tail) and the
/// model-listing 401 that silently pins stale model labels.
- (void)noteGuestLine:(NSString *)line isStdErr:(BOOL)isStdErr generation:(NSUInteger)generation {
    if (isStdErr) {
        @synchronized (self.recentStderr) {
            [self.recentStderr addObject:line];
            while (self.recentStderr.count > 30)
                [self.recentStderr removeObjectAtIndex:0];
        }
    }
    BOOL authFailed = [line containsString:@"model listing"] && [line containsString:@"HTTP 401"];
    BOOL listingOK = [line containsString:@"model listing"] && [line containsString:@"loaded"];
    if (!authFailed && !listingOK) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self == nil || generation != self.launchGeneration) return;
        if (authFailed && !self.modelListingAuthFailed) {
            self.modelListingAuthFailed = YES;
            [self.log appendCritical:@"[dsh-ios] ⚠️ DeepSeek API key 被拒绝（401）：请在 Models 页重填 key，模型列表暂用内置目录"];
            [NSNotificationCenter.defaultCenter postNotificationName:DSHHarnessModelListingAuthDidChangeNotification object:self];
        } else if (listingOK && self.modelListingAuthFailed) {
            self.modelListingAuthFailed = NO;
            [self.log appendCritical:@"[dsh-ios] model listing 已恢复，API key 有效"];
            [NSNotificationCenter.defaultCenter postNotificationName:DSHHarnessModelListingAuthDidChangeNotification object:self];
        }
    });
}

/// dsh 0.2+ gates the browser UI behind a per-launch token printed on stdout
/// (`dsh web: http://127.0.0.1:PORT/?token=...`). Pick it out of the server's
/// output; dsh 0.1 never prints one, and a missing token is not an error there.
- (void)noteServerLine:(NSString *)line generation:(NSUInteger)generation port:(uint16_t)port {
    // Only the server's own banner counts. Agent/tool output echoing a
    // "http://...?token=" line must not swap the token and reload the page.
    line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![line hasPrefix:@"dsh web:"]) return;
    NSRange http = [line rangeOfString:@"http://"];
    if (http.location == NSNotFound) return;
    if ([line rangeOfString:@"token="].location == NSNotFound) return;
    NSString *tail = [line substringFromIndex:http.location];
    NSRange ws = [tail rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (ws.location != NSNotFound) tail = [tail substringToIndex:ws.location];
    NSURLComponents *comp = [NSURLComponents componentsWithString:tail];
    if (![comp.scheme isEqualToString:@"http"] ||
        ![comp.host isEqualToString:@"127.0.0.1"] ||
        ![comp.port isEqualToNumber:@(port)])
        return;
    NSString *token = nil;
    for (NSURLQueryItem *item in comp.queryItems)
        if ([item.name isEqualToString:@"token"]) { token = item.value; break; }
    if (token.length == 0) return;
    NSString *captured = [token copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self == nil || generation != self.launchGeneration) return;
        if (self.state != DSHHarnessStateStarting && self.state != DSHHarnessStateReady) return;
        if ([self.authToken isEqualToString:captured]) return;
        self.authToken = captured;
        [self.log append:@"[dsh-ios] web token captured"];
        [NSNotificationCenter.defaultCenter postNotificationName:DSHHarnessAuthTokenDidChangeNotification object:self];
    });
}

/// The HTTP probe sees the listener (401 is an answer) a beat before the token
/// line is read from stdout. Wait for it briefly before declaring Ready so the
/// first WebView load already carries the token; servers without a token simply
/// pay the short grace period.
- (void)awaitWebTokenThenBecomeReadyWithElapsed:(NSTimeInterval)elapsed generation:(NSUInteger)generation {
    if (self.authToken.length > 0 || self.tokenWaitAttempts >= 80) {
        [self becomeReadyWithElapsed:elapsed];
        return;
    }
    self.tokenWaitAttempts += 1;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self == nil || generation != self.launchGeneration || self.state != DSHHarnessStateStarting)
            return;
        [self awaitWebTokenThenBecomeReadyWithElapsed:elapsed generation:generation];
    });
}

- (void)becomeReadyWithElapsed:(NSTimeInterval)elapsed {
    self.lastStartupDuration = elapsed;
    // Smooth the estimate for next time (EMA, weight on the new sample).
    double prev = [NSUserDefaults.standardUserDefaults doubleForKey:kExpectedStartupKey];
    double next = prev > 1 ? prev * 0.5 + elapsed * 0.5 : elapsed;
    [NSUserDefaults.standardUserDefaults setDouble:next forKey:kExpectedStartupKey];
    self.consecutiveCrashes = 0;
    [self clearPersistentFailures];
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] server answered after %.1fs (token %@)",
                                   elapsed, self.authToken.length ? @"yes" : @"no"]];
    [DSHStartupMetrics.shared mark:@"harness_ready"];
    self.state = DSHHarnessStateReady;
}

- (void)processExitedWithCode:(int)exitCode generation:(NSUInteger)generation {
    if (generation != self.launchGeneration)
        return; // an older incarnation; already superseded
    self.guestPid = 0;
    // Retire this launch before cancelling its probe so the probe's handler
    // does not count the same death as a startup timeout too.
    self.launchGeneration++;
    [self.probe cancel];
    self.probe = nil;
    if (self.userStopped) {
        self.state = DSHHarnessStateStopped;
        return;
    }
    NSString *signalName = DSHSignalNameForExitCode(exitCode);
    self.lastError = signalName
        ? [NSString stringWithFormat:@"dsh-serve 被 %@ 杀死（退出码 %d）。", signalName, exitCode]
        : [NSString stringWithFormat:@"dsh-serve 退出，退出码 %d。", exitCode];
    [self.log appendCritical:[@"[dsh-ios] " stringByAppendingString:self.lastError]];
    NSArray<NSString *> *stderrTail;
    @synchronized (self.recentStderr) {
        stderrTail = [self.recentStderr copy];
        [self.recentStderr removeAllObjects];
    }
    if (stderrTail.count) {
        [self.log appendCritical:@"[dsh-ios] guest stderr 尾部："];
        for (NSString *l in stderrTail)
            [self.log appendCritical:[@"  " stringByAppendingString:l]];
    }
    // A long-lived server that dies is a fresh incident, not a crash loop.
    if (-self.lastLaunchAt.timeIntervalSinceNow > 120)
        self.consecutiveCrashes = 0;
    [self scheduleRelaunchAfterFailure];
}

- (void)scheduleRelaunchAfterFailure {
    self.consecutiveCrashes++;
    [self recordPersistentFailure];
    if (self.consecutiveCrashes > self.maxConsecutiveCrashes) {
        [self.log append:@"[dsh-ios] giving up after repeated failures"];
        self.state = DSHHarnessStateFailed;
        return;
    }
    NSTimeInterval delay = MIN(pow(2, (double) (self.consecutiveCrashes - 1)), 30);
    [self.log append:[NSString stringWithFormat:@"[dsh-ios] relaunching in %.0fs (attempt %lu/%lu)", delay,
                      (unsigned long) self.consecutiveCrashes, (unsigned long) self.maxConsecutiveCrashes]];
    self.state = DSHHarnessStateRestarting;
    self.restartCount++;
    NSUInteger generation = self.launchGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.userStopped || generation != self.launchGeneration)
            return;
        [self launch];
    });
}

- (NSArray<NSDate *> *)recentPersistentFailures {
    if (!self.tracksPersistentFailures) return @[];
    NSArray *raw = [NSUserDefaults.standardUserDefaults arrayForKey:kRecentFailuresKey] ?: @[];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-kPersistentFailureWindow];
    return [raw filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id value, NSDictionary *bindings) {
        return [value isKindOfClass:NSDate.class] && [value compare:cutoff] != NSOrderedAscending;
    }]];
}

- (NSUInteger)recentPersistentFailureCount {
    return self.recentPersistentFailures.count;
}

- (void)recordPersistentFailure {
    if (!self.tracksPersistentFailures) return;
    NSMutableArray *failures = [self.recentPersistentFailures mutableCopy];
    [failures addObject:NSDate.date];
    [NSUserDefaults.standardUserDefaults setObject:failures forKey:kRecentFailuresKey];
}

- (void)clearPersistentFailures {
    if (self.tracksPersistentFailures)
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kRecentFailuresKey];
}

- (void)verifyAliveWithCompletion:(void (^)(BOOL))completion {
    if (self.state != DSHHarnessStateReady || self.baseURL == nil) {
        if (completion) completion(NO);
        return;
    }
    // Both UIApplicationDelegate and UISceneDelegate report foregrounding.
    // Coalesce them so one resume cannot race two failed probes into two
    // restarts (or make the loopback server do duplicate work while waking).
    if (completion)
        [self.healthCheckCompletions addObject:[completion copy]];
    if (self.healthCheckInFlight)
        return;
    self.healthCheckInFlight = YES;
    [self probeAliveAttempt:1 generation:self.launchGeneration url:self.baseURL];
}

/// Foreground health check. Two signals, because one lies: the guest is
/// an emulator, so a HEAD that times out usually means "busy", while a
/// refused connection means nothing is listening. Only refused/reset on
/// every attempt (or a dead guest pid) declares death; timeouts with a
/// live pid are treated as busy and never trigger a restart.
- (void)probeAliveAttempt:(NSInteger)attempt generation:(NSUInteger)generation url:(NSURL *)url {
    // First probe waits a beat: right after foregrounding the guest may
    // still be thawing and refuse connections it would accept 2s later.
    NSTimeInterval delay = attempt == 1 ? 2.5 : 2.0;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (self == nil) return;
        if (generation != self.launchGeneration || self.state != DSHHarnessStateReady) {
            [self finishHealthCheckAlive:NO generation:generation];
            return;
        }
        if (self.guestPid <= 0) {
            [self.log append:@"[dsh-ios] health check: guest pid gone; restarting server"];
            [self finishHealthCheckAlive:NO generation:generation];
            return;
        }
        [DSHReadinessProbe checkURL:url timeout:8 completion:^(BOOL alive, DSHProbeFailure failure) {
            typeof(self) self = weakSelf;
            if (self == nil) return;
            BOOL stillCurrent = generation == self.launchGeneration && self.state == DSHHarnessStateReady;
            if (alive || !stillCurrent) {
                [self finishHealthCheckAlive:alive generation:generation];
                return;
            }
            NSString *kind = failure == DSHProbeFailureTimeout ? @"超时（guest 忙碌）"
                           : failure == DSHProbeFailureRefused ? @"连接被拒"
                           : @"其他错误";
            [self.log append:[NSString stringWithFormat:@"[dsh-ios] health check %ld/3 %@; retrying",
                              (long) attempt, kind]];
            if (attempt < 3) {
                [self probeAliveAttempt:attempt + 1 generation:generation url:url];
                return;
            }
            if (failure == DSHProbeFailureTimeout && self.guestPid > 0) {
                // Busy, not dead: restarting here was the false-positive
                // that interrupted turns after backgrounding.
                [self.log append:@"[dsh-ios] health check: 3 次超时但 guest 进程存活，按忙碌处理，不重启"];
                [self finishHealthCheckAlive:YES generation:generation];
                return;
            }
            [self finishHealthCheckAlive:NO generation:generation];
        }];
    });
}

- (void)finishHealthCheckAlive:(BOOL)alive generation:(NSUInteger)generation {
    self.healthCheckInFlight = NO;
    NSArray<void (^)(BOOL)> *completions = [self.healthCheckCompletions copy];
    [self.healthCheckCompletions removeAllObjects];
    BOOL stillCurrent = generation == self.launchGeneration && self.state == DSHHarnessStateReady;
    if (!alive && stillCurrent) {
        [self.log append:@"[dsh-ios] health check failed（连接被拒或进程已死）; restarting server"];
        [self restart];
    }
    for (void (^callback)(BOOL) in completions)
        callback(alive && stillCurrent);
}
@end
