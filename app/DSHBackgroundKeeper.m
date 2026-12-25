//
//  DSHBackgroundKeeper.m
//  DSH
//

#import "DSHBackgroundKeeper.h"
#import "DSHHarness.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

NSNotificationName const DSHBackgroundKeeperDidChangeNotification = @"DSHBackgroundKeeperDidChange";

static NSString *const kBackgroundKeeperKey = @"DSHBackgroundKeepAlive";

@interface DSHBackgroundKeeper ()
@property (nonatomic, strong, nullable) AVAudioPlayer *player;
@property (nonatomic) BOOL started;
@end

@implementation DSHBackgroundKeeper

+ (DSHBackgroundKeeper *)shared {
    static DSHBackgroundKeeper *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [DSHBackgroundKeeper new]; });
    return shared;
}

- (instancetype)init {
    if (self = [super init]) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if ([defaults objectForKey:kBackgroundKeeperKey] == nil)
            [defaults setBool:YES forKey:kBackgroundKeeperKey];   // on by default
        _enabled = [defaults boolForKey:kBackgroundKeeperKey];
    }
    return self;
}

- (BOOL)isActive {
    return self.player.isPlaying;
}

- (void)setEnabled:(BOOL)enabled {
    if (_enabled == enabled) return;
    _enabled = enabled;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kBackgroundKeeperKey];
    if (enabled)
        [self activate];
    else
        [self deactivate];
    [NSNotificationCenter.defaultCenter postNotificationName:DSHBackgroundKeeperDidChangeNotification object:self];
}

- (void)start {
    if (self.started) return;
    self.started = YES;
    NSNotificationCenter *centre = NSNotificationCenter.defaultCenter;
    [centre addObserver:self
               selector:@selector(willResignActive)
                   name:UIApplicationWillResignActiveNotification
                 object:nil];
    [centre addObserver:self
               selector:@selector(didEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
    [centre addObserver:self
               selector:@selector(audioInterruption:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
    [centre addObserver:self
               selector:@selector(audioRouteChanged:)
                   name:AVAudioSessionRouteChangeNotification
                 object:nil];
    if (self.enabled)
        [self activate];
}

- (void)audioInterruption:(NSNotification *)note {
    if (!self.enabled) return;
    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue != AVAudioSessionInterruptionTypeEnded) return;
    NSNumber *opts = note.userInfo[AVAudioSessionInterruptionOptionKey];
    if (opts && !(opts.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume)) {
        [DSHHarness.shared.log append:@"[dsh-ios] keepalive: interruption ended without ShouldResume; waiting"];
        return;
    }
    [self activateWithRetryAttempt:1];
}

- (void)audioRouteChanged:(NSNotification *)note {
    if (!self.enabled || self.player.isPlaying) return;
    NSNumber *reason = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    NSUInteger r = reason.unsignedIntegerValue;
    if (r == AVAudioSessionRouteChangeReasonOldDeviceUnavailable ||
        r == AVAudioSessionRouteChangeReasonNewDeviceAvailable)
        [self activateWithRetryAttempt:1];
}

/// Reactivate the silent loop with bounded backoff (1 s, 2 s). Audio sessions
/// taken away by a call or another app do not always come back on the first
/// try; each failure is logged so a lost keep-alive is visible in 服务日志.
- (void)activateWithRetryAttempt:(NSInteger)attempt {
    if (!self.enabled) return;
    [self activate];
    if (self.player.isPlaying) {
        if (attempt > 1)
            [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] keepalive: resumed on attempt %ld", (long) attempt]];
        return;
    }
    if (attempt >= 3) {
        [DSHHarness.shared.log append:@"[dsh-ios] keepalive: audio session reactivation failed"];
        [NSNotificationCenter.defaultCenter postNotificationName:DSHBackgroundKeeperDidChangeNotification object:self];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (1.0 * attempt * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [weakSelf activateWithRetryAttempt:attempt + 1]; });
}

- (void)willResignActive {
    // Pre-activate before entering background so iOS does not reject setActive:YES.
    if (self.enabled && !self.player.isPlaying)
        [self activate];
}

- (void)didEnterBackground {
    // If the loop died (a call, another app taking the session) bring it back
    // before iOS decides we are a plain suspended app.
    if (self.enabled && !self.player.isPlaying)
        [self activateWithRetryAttempt:1];
}

- (void)activate {
    if (self.player.isPlaying) return;

    NSError *error = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    // MixWithOthers: the silent loop must not stop the user's music.
    if (![session setCategory:AVAudioSessionCategoryPlayback
                  withOptions:AVAudioSessionCategoryOptionMixWithOthers
                        error:&error]) {
        [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] keepalive: setCategory failed: %@", error.localizedDescription]];
    }
    error = nil;
    if (![session setActive:YES error:&error]) {
        [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] keepalive: setActive failed: %@", error.localizedDescription]];
    }

    if (self.player == nil) {
        error = nil;
        NSData *wav = [self silentWAVData];
        self.player = [[AVAudioPlayer alloc] initWithData:wav error:&error];
        if (self.player == nil) {
            [DSHHarness.shared.log append:[NSString stringWithFormat:@"[dsh-ios] keepalive: AVAudioPlayer init failed: %@", error.localizedDescription]];
            return;
        }
        self.player.numberOfLoops = -1;   // loop forever
    }
    [self.player prepareToPlay];
    if (![self.player play]) {
        [DSHHarness.shared.log append:@"[dsh-ios] keepalive: AVAudioPlayer play returned NO"];
    }
}

- (void)deactivate {
    [self.player stop];
    self.player = nil;
    [AVAudioSession.sharedInstance setActive:NO
                                 withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                       error:nil];
}

#pragma mark - Silent WAV

/// One second of silence: 8 kHz, mono, 16-bit PCM.
- (NSData *)silentWAVData {
    const uint32_t sampleRate = 8000;
    const uint16_t channels = 1;
    const uint16_t bitsPerSample = 16;
    const uint32_t frames = sampleRate;                       // 1 second
    const uint32_t dataSize = frames * channels * bitsPerSample / 8;
    const uint32_t riffSize = 36 + dataSize;

    NSMutableData *d = [NSMutableData dataWithCapacity:44 + dataSize];
    uint32_t v;
    uint16_t w;

    [d appendBytes:"RIFF" length:4];
    v = riffSize;                                  [d appendBytes:&v length:4];
    [d appendBytes:"WAVE" length:4];
    [d appendBytes:"fmt " length:4];
    v = 16;                                        [d appendBytes:&v length:4];
    w = 1;                                         [d appendBytes:&w length:2];   // PCM
    w = channels;                                  [d appendBytes:&w length:2];
    v = sampleRate;                                [d appendBytes:&v length:4];
    v = sampleRate * channels * bitsPerSample / 8; [d appendBytes:&v length:4];
    w = channels * bitsPerSample / 8;              [d appendBytes:&w length:2];
    w = bitsPerSample;                             [d appendBytes:&w length:2];
    [d appendBytes:"data" length:4];
    v = dataSize;                                  [d appendBytes:&v length:4];
    [d appendData:[NSMutableData dataWithLength:dataSize]];
    return d;
}

@end
