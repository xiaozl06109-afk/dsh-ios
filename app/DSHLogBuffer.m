//
//  DSHLogBuffer.m
//  DSH
//

#import "DSHLogBuffer.h"
#import <UIKit/UIKit.h>
#import "DSHStartupMetrics.h"

NSNotificationName const DSHLogBufferDidChangeNotification = @"DSHLogBufferDidChangeNotification";

static const NSUInteger DSHLogSizeLimit = 5 * 1024 * 1024;
static const NSUInteger DSHLogRetainedSize = 1024 * 1024;
static const NSUInteger DSHPreviousLogReadLimit = 256 * 1024;

static NSData *DSHReadLogTail(NSFileHandle *handle, NSUInteger limit) {
    unsigned long long end = [handle seekToEndOfFile];
    NSUInteger length = (NSUInteger)MIN(end, limit);
    [handle seekToFileOffset:end - length];
    NSData *data = [handle readDataOfLength:length];
    if (data.length != length) {
        [handle seekToEndOfFile];
        return nil;
    }

    // A byte window can start partway through a UTF-8 character.
    const unsigned char *bytes = data.bytes;
    NSUInteger start = 0;
    while (start < data.length && (bytes[start] & 0xC0) == 0x80)
        start++;
    return start ? [data subdataWithRange:NSMakeRange(start, data.length - start)] : data;
}

@interface DSHLogBuffer ()
@property (nonatomic) NSMutableArray<NSString *> *storage;
@property (nonatomic) NSUInteger head;   // index of the oldest line when full
@property (nonatomic) BOOL notifyPending;
@property (nonatomic) NSURL *persistentDirectory;
@property (nonatomic) NSURL *persistentFile;
@property (nonatomic) NSFileHandle *persistentHandle;
@property (nonatomic) unsigned long long persistentBytes;
@property (nonatomic) NSURL *markerFile;
@property (nonatomic, copy) NSString *startTimestamp;
@property (nonatomic) NSDate *startedAt;
@end

@implementation DSHLogBuffer

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    if (self = [super init]) {
        _capacity = MAX(capacity, 1);
        _storage = [NSMutableArray arrayWithCapacity:_capacity];
    }
    return self;
}

- (instancetype)initPersistentWithCapacity:(NSUInteger)capacity {
    if (self = [self initWithCapacity:capacity]) {
        _startedAt = NSDate.date;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *support = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        _persistentDirectory = [support URLByAppendingPathComponent:@"Diagnostics" isDirectory:YES];
        if (![fm createDirectoryAtURL:_persistentDirectory withIntermediateDirectories:YES attributes:nil error:nil])
            return self;

        _previousLaunchTail = [[self readPreviousLaunchTail] copy];
        _markerFile = [_persistentDirectory URLByAppendingPathComponent:@"running.marker"];
        _previousLaunchAbnormal = [fm fileExistsAtPath:_markerFile.path];
        _startTimestamp = [NSISO8601DateFormatter stringFromDate:_startedAt timeZone:NSTimeZone.localTimeZone
                                                  formatOptions:NSISO8601DateFormatWithInternetDateTime];
        [self markRunning:nil];

        NSDateFormatter *name = [NSDateFormatter new];
        name.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        name.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        name.dateFormat = @"yyyyMMdd-HHmmss-SSS";
        NSString *stamp = [name stringFromDate:_startedAt];
        NSString *filename = [NSString stringWithFormat:@"launch-%@.log", stamp];
        _persistentFile = [_persistentDirectory URLByAppendingPathComponent:filename];
        for (NSUInteger i = 1; [fm fileExistsAtPath:_persistentFile.path]; i++) {
            filename = [NSString stringWithFormat:@"launch-%@_%06lu.log", stamp, (unsigned long)i];
            _persistentFile = [_persistentDirectory URLByAppendingPathComponent:filename];
        }
        NSDictionary *attributes = @{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
        if ([fm createFileAtPath:_persistentFile.path contents:nil attributes:attributes])
            _persistentHandle = [NSFileHandle fileHandleForUpdatingAtPath:_persistentFile.path];

        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        UIDevice *device = UIDevice.currentDevice;
        NSString *header = [NSString stringWithFormat:
            @"DSH startup diagnostics\n"
             "started: %@\n"
             "app: %@ (%@)\n"
             "device: %@\n"
             "system: %@ %@\n"
             "locale: %@\n\n",
            _startTimestamp,
            info[@"CFBundleShortVersionString"] ?: @"?", info[(NSString *)kCFBundleVersionKey] ?: @"?",
            device.model ?: @"?", device.systemName ?: @"iOS", device.systemVersion ?: @"?",
            NSLocale.currentLocale.localeIdentifier ?: @"?"];
        @synchronized (self) {
            [self writePersistentString:[DSHLogBuffer redactedLine:header]];
        }
        [self prunePersistentLogs];

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(checkpoint:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [center addObserver:self selector:@selector(checkpoint:) name:UIApplicationWillTerminateNotification object:nil];
        [center addObserver:self selector:@selector(markRunning:) name:UIApplicationWillEnterForegroundNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_persistentHandle closeFile];
}

- (void)markRunning:(NSNotification *)notification {
    @synchronized (self) {
        [_startTimestamp writeToURL:_markerFile atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

- (void)checkpoint:(NSNotification *)notification {
    @synchronized (self) {
        [_persistentHandle synchronizeFile];
        [NSFileManager.defaultManager removeItemAtURL:_markerFile error:NULL];
    }
}

- (NSArray<NSURL *> *)persistentLogFiles {
    if (self.persistentDirectory == nil)
        return @[];
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:self.persistentDirectory
                                                          includingPropertiesForKeys:nil options:0 error:nil];
    return [[files filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) {
        return [url.lastPathComponent hasPrefix:@"launch-"] && [url.pathExtension isEqualToString:@"log"];
    }]] sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [b.lastPathComponent compare:a.lastPathComponent];
    }];
}

- (void)prunePersistentLogs {
    NSArray<NSURL *> *files = [self persistentLogFiles];
    for (NSUInteger i = 10; i < files.count; i++)
        [NSFileManager.defaultManager removeItemAtURL:files[i] error:nil];
}

- (NSString *)readPreviousLaunchTail {
    NSURL *url = [self persistentLogFiles].firstObject;
    if (!url)
        return nil;
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:url.path];
    if (!file)
        return nil;
    NSData *data = DSHReadLogTail(file, DSHPreviousLogReadLimit);
    [file closeFile];
    if (!data.length)
        return nil;

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length)
        return nil;
    NSUInteger start = text.length, end = text.length;
    for (NSUInteger i = 0; i < 500 && start > 0; i++) {
        [text getLineStart:&start end:NULL contentsEnd:(i == 0 ? &end : NULL)
                  forRange:NSMakeRange(start - 1, 1)];
    }
    return [DSHLogBuffer redactedLine:[text substringWithRange:NSMakeRange(start, end - start)]];
}

+ (NSString *)redactedLine:(NSString *)line {
    static NSRegularExpression *secrets;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Capture the label and separator for named credentials.
        // Standalone sk- keys have no label, so both captures are empty.
        NSString *pattern =
            @"((?:DEEPSEEK_API_KEY|DSH_HOST_BRIDGE_TOKEN|Authorization[ \\t]*:[ \\t]*Bearer)[\"']?[ \\t:=]*)"
             "(?:\"[^\"\\r\\n]*\"|'[^'\\r\\n]*'|\\S*)"
             "|([?&]token=[ \\t]*|(?:api_key|apikey)[\"']?[ \\t:=]+)"
             "(?:\"[^\"\\r\\n]*\"|'[^'\\r\\n]*'|[^\\s&#,;]*)"
             "|\\bsk-[^\\s&#\"',;]+";
        secrets = [NSRegularExpression regularExpressionWithPattern:pattern
                                                           options:NSRegularExpressionCaseInsensitive
                                                             error:NULL];
    });
    return [secrets stringByReplacingMatchesInString:line options:0 range:NSMakeRange(0, line.length)
                                       withTemplate:@"$1$2<redacted>"];
}

+ (BOOL)isNoiseLine:(NSString *)line {
    if (line.length == 0)
        return YES;
    if ([line containsString:@"disabling flag --expose_wasm"])
        return YES;
    return NO;
}

// Called under the same lock as updates to the in-memory ring.
- (void)writePersistentString:(NSString *)text {
    NSFileHandle *handle = _persistentHandle;
    if (!handle)
        return;

    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    [handle writeData:data];
    _persistentBytes += data.length;
    if (_persistentBytes <= DSHLogSizeLimit)
        return;

    NSData *tail = DSHReadLogTail(handle, DSHLogRetainedSize);
    if (!tail)
        return;
    [handle seekToFileOffset:0];
    [handle writeData:tail];
    [handle truncateFileAtOffset:tail.length];
    _persistentBytes = tail.length;
}

- (void)append:(NSString *)rawLine {
    NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
    if ([DSHLogBuffer isNoiseLine:line])
        return;
    @synchronized (self) {
        line = [DSHLogBuffer redactedLine:line];
        if (self.storage.count < self.capacity) {
            [self.storage addObject:line];
        } else {
            self.storage[self.head] = line;
            self.head = (self.head + 1) % self.capacity;
        }
        if (self.persistentHandle != nil) {
            NSTimeInterval elapsed = -self.startedAt.timeIntervalSinceNow;
            NSString *record = [NSString stringWithFormat:@"+%8.3fs %@\n", elapsed, line];
            [self writePersistentString:record];
        }
        if (self.notifyPending)
            return;
        self.notifyPending = YES;
    }
    // Coalesce bursts of lines into one UI update per run-loop turn.
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) { self.notifyPending = NO; }
        [NSNotificationCenter.defaultCenter postNotificationName:DSHLogBufferDidChangeNotification object:self];
    });
}

- (void)appendCritical:(NSString *)line {
    @synchronized (self) {
        [self append:line];
        [_persistentHandle synchronizeFile];
    }
}

- (void)clear {
    @synchronized (self) {
        [self.storage removeAllObjects];
        self.head = 0;
        if (_persistentHandle) {
            [_persistentHandle seekToFileOffset:0];
            [_persistentHandle truncateFileAtOffset:0];
            _persistentBytes = 0;
            [self writePersistentString:@"[log cleared]\n"];
            [_persistentHandle synchronizeFile];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:DSHLogBufferDidChangeNotification object:self];
    });
}

- (NSUInteger)count {
    @synchronized (self) { return self.storage.count; }
}

- (NSArray<NSString *> *)lines {
    @synchronized (self) {
        if (self.storage.count < self.capacity || self.head == 0)
            return [self.storage copy];
        NSMutableArray *ordered = [NSMutableArray arrayWithCapacity:self.capacity];
        [ordered addObjectsFromArray:[self.storage subarrayWithRange:NSMakeRange(self.head, self.capacity - self.head)]];
        [ordered addObjectsFromArray:[self.storage subarrayWithRange:NSMakeRange(0, self.head)]];
        return ordered;
    }
}

- (NSString *)tail:(NSUInteger)n {
    NSArray<NSString *> *all = self.lines;
    if (all.count > n)
        all = [all subarrayWithRange:NSMakeRange(all.count - n, n)];
    return [all componentsJoinedByString:@"\n"];
}

- (NSString *)diagnosticReport {
    if (self.persistentDirectory == nil)
        return [self.lines componentsJoinedByString:@"\n"];
    NSMutableString *report = [NSMutableString stringWithString:
        @"DSH diagnostic report\nRecent launches, newest first. Review before sharing.\n"];
    [report appendFormat:@"\n%@\n", DSHStartupMetrics.shared.summary];
    for (NSURL *url in [self persistentLogFiles]) {
        NSString *contents;
        if ([url.lastPathComponent isEqualToString:self.persistentFile.lastPathComponent]) {
            @synchronized (self) {
                [_persistentHandle synchronizeFile];
                contents = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
            }
        } else {
            contents = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
            if (contents.length)
                contents = [DSHLogBuffer redactedLine:contents];
        }
        if (contents.length)
            [report appendFormat:@"\n===== %@ =====\n%@", url.lastPathComponent, contents];
    }
    return report;
}

@end
