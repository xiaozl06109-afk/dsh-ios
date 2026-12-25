//
//  DSHTurnPresence.m
//  DSH
//

#import "DSHTurnPresence.h"
#import "DSHActivityLog.h"
#import "DSHHarness.h"
#import "DSHBackgroundKeeper.h"
#import <UIKit/UIKit.h>

NSNotificationName const DSHTurnWasInterruptedNotification = @"DSHTurnWasInterrupted";
NSString *const DSHTurnRecoveryStatusKey = @"status";
static NSString *const kInterruptedAtKey = @"DSHTurnInterruptedAt";

/// Long enough that the gap between two tool calls in one turn does not read as
/// idle, short enough that a turn finished a minute ago does not.
static const NSTimeInterval kWorkingWindow = 20;

@implementation DSHTurnPresence {
    NSDate *_lastActivity;
    UIBackgroundTaskIdentifier _backgroundTask;
    BOOL _started;
}

+ (DSHTurnPresence *)shared {
    static DSHTurnPresence *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [DSHTurnPresence new]; });
    return shared;
}

+ (NSTimeInterval)workingWindow { return kWorkingWindow; }

- (instancetype)init {
    if (self = [super init])
        _backgroundTask = UIBackgroundTaskInvalid;
    return self;
}

- (void)start {
    if (_started) return;
    _started = YES;
    NSDate *persisted = [NSUserDefaults.standardUserDefaults objectForKey:kInterruptedAtKey];
    if ([persisted isKindOfClass:NSDate.class]) {
        _leftMidTurn = YES;
        _interruptedAt = persisted;
    }
    NSNotificationCenter *centre = NSNotificationCenter.defaultCenter;
    [centre addObserver:self selector:@selector(activityChanged)
                   name:DSHActivityLogDidChangeNotification object:nil];
    [centre addObserver:self selector:@selector(willResignActive)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    [centre addObserver:self selector:@selector(didBecomeActive)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)activityChanged {
    DSHActivityEntry *latest = DSHActivityLog.shared.entries.firstObject;
    if (latest == nil) return;
    @synchronized (self) { _lastActivity = latest.date; }
}

- (BOOL)isWorking {
    NSDate *last;
    @synchronized (self) { last = _lastActivity; }
    return last != nil && -last.timeIntervalSinceNow < kWorkingWindow;
}

#pragma mark - Leaving and coming back

- (void)willResignActive {
    // Always take the short window iOS grants on the way out: it covers the
    // checkpoint write and lets an in-flight step finish.
    [self beginBackgroundTask];

    // With the silent audio loop running iOS keeps the process alive and the
    // turn simply continues in the background; nothing was interrupted.
    if (DSHBackgroundKeeper.shared.isActive) return;
    if (!self.isWorking) return;

    _leftMidTurn = YES;
    _interruptedAt = NSDate.date;
    [NSUserDefaults.standardUserDefaults setObject:_interruptedAt forKey:kInterruptedAtKey];
}

- (void)beginBackgroundTask {
    if (_backgroundTask != UIBackgroundTaskInvalid) return;
    __weak typeof(self) weakSelf = self;
    _backgroundTask = [UIApplication.sharedApplication
        beginBackgroundTaskWithName:@"dsh.bg.checkpoint"
                  expirationHandler:^{
        // Must stay quick and synchronous: the system is about to suspend us.
        typeof(self) strongSelf = weakSelf;
        if (strongSelf != nil) {
            if (strongSelf.isWorking && !strongSelf->_leftMidTurn) {
                strongSelf->_leftMidTurn = YES;
                strongSelf->_interruptedAt = NSDate.date;
                [NSUserDefaults.standardUserDefaults setObject:strongSelf->_interruptedAt forKey:kInterruptedAtKey];
            }
            [strongSelf persistCheckpointSync];
            [strongSelf endBackgroundTask];
        }
    }];
    [self persistCheckpointSync];
}

/// What a later foreground pass needs to know: which port was live, what the
/// harness state was, and when we left. Kept in UserDefaults so it survives a
/// process kill; never treated as authoritative for restart decisions.
- (void)persistCheckpointSync {
    DSHHarness *h = DSHHarness.shared;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (h.port > 0) [d setInteger:h.port forKey:@"DSHCheckpointPort"];
    [d setInteger:h.state forKey:@"DSHCheckpointState"];
    [d setDouble:NSDate.date.timeIntervalSince1970 forKey:@"DSHCheckpointAt"];
    [d synchronize];
}

- (void)didBecomeActive {
    [self endBackgroundTask];
    if (!_leftMidTurn) return;
    _leftMidTurn = NO;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kInterruptedAtKey];
    // Said on the way back rather than on the way out: leaving is a deliberate
    // act and a warning then would be one more thing between the user and the
    // app they are switching to. Coming back to a conversation that stopped is
    // where the explanation is missing.
    NSString *status = DSHHarness.shared.state == DSHHarnessStateReady ? @"server-ready" : @"server-unavailable";
    [NSNotificationCenter.defaultCenter postNotificationName:DSHTurnWasInterruptedNotification
                                                       object:self userInfo:@{DSHTurnRecoveryStatusKey: status}];
    _interruptedAt = nil;
}

- (void)resetForTesting {
    @synchronized (self) { _lastActivity = nil; }
    _leftMidTurn = NO;
    _interruptedAt = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kInterruptedAtKey];
    [self endBackgroundTask];
}

- (void)endBackgroundTask {
    if (_backgroundTask == UIBackgroundTaskInvalid) return;
    [UIApplication.sharedApplication endBackgroundTask:_backgroundTask];
    _backgroundTask = UIBackgroundTaskInvalid;
}

@end
