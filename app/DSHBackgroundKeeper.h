//
//  DSHBackgroundKeeper.h
//  DSH
//
//  Keeps the process running while the app is in the background by looping a
//  silent audio file and declaring the "audio" background mode. iOS suspends a
//  normal app the moment it leaves the screen — and the iSH guest is threads
//  inside this process — so without this an agent turn stops mid-flight.
//
//  This is a self-signed build (never submitted to the App Store), so the
//  review rules that forbid the silent-audio trick do not apply here.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const DSHBackgroundKeeperDidChangeNotification;

@interface DSHBackgroundKeeper : NSObject

@property (class, nonatomic, readonly) DSHBackgroundKeeper *shared;

/// Persisted preference; defaults to YES on first launch.
@property (nonatomic, assign, getter=isEnabled) BOOL enabled;

/// YES while the silent audio loop is playing — i.e. the app is allowed to
/// keep running off screen.
@property (nonatomic, readonly, getter=isActive) BOOL active;

/// Starts the keeper if enabled. Safe to call more than once.
- (void)start;

@end

NS_ASSUME_NONNULL_END
