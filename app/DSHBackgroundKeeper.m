//
//  DSHBackgroundKeeper.m
//  DSH
//

#import "DSHBackgroundKeeper.h"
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
               selector:@selector(didEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
    [centre addObserver:self
               selector:@selector(audioInterruption:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
    if (self.enabled)
        [self activate];
}

- (void)audioInterruption:(NSNotification *)note {
    if (!self.enabled) return;
    NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded)
        [self activate];
}

- (void)didEnterBackground {
    // If the loop died (a call, another app taking the session) bring it back
    // before iOS decides we are a plain suspended app.
    if (self.enabled && !self.player.isPlaying)
        [self activate];
}

- (void)activate {
    if (self.player.isPlaying) return;

    NSError *error = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    // MixWithOthers: the silent loop must not stop the user's music.
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    [session setActive:YES error:&error];

    if (self.player == nil) {
        NSData *wav = [self silentWAVData];
        self.player = [[AVAudioPlayer alloc] initWithData:wav error:&error];
        self.player.numberOfLoops = -1;   // loop forever
    }
    [self.player prepareToPlay];
    [self.player play];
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
