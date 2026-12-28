/*
 * agent-awake-monitor: Lightweight native macOS IOKit power-assertion watcher.
 *
 * Watches macOS power assertions via the public IOPMCopyAssertionsByProcess() API,
 * matches them against user-configurable rules in ~/.config/agent-awake/assertions.json
 * (hot-reloaded on file mtime change), and calls `agent-awake sync-assertions` ONLY
 * when the matched rule set changes or needs a 60s heartbeat refresh.
 *
 * Build:
 *   clang -O2 -Wall -Wextra -fobjc-arc -framework Foundation -framework IOKit \
 *         monitor/agent-awake-monitor.m -o agent-awake-monitor
 */

#import <Foundation/Foundation.h>
#import <IOKit/IOKitKeys.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <libproc.h>
#include <notify.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

static const int kDefaultPollIntervalSec = 3;
static const int kHeartbeatIntervalSec = 60;
static const int kDebounceMs = 150;
static const int kLidDebounceMs = 300;

static NSArray<NSString *> *kDefaultSleepAssertionTypes = nil;

static NSString *gConfigPath = nil;
static NSString *gAgentAwakeBin = nil;
static NSString *gStateDir = nil;
static BOOL gOnceMode = NO;

static NSArray<NSDictionary *> *gRules = nil;
static int gPollIntervalSec = kDefaultPollIntervalSec;
static struct timespec gConfigMtimeSpec = {0, 0};
static off_t gConfigSize = -1;
static ino_t gConfigInode = 0;

static NSString *gLastSyncedKey = nil;
static NSTimeInterval gLastSyncTime = 0;

static dispatch_source_t gPollTimer = nil;
static dispatch_source_t gDebounceTimer = nil;
static dispatch_source_t gLidDebounceTimer = nil;
static int gNotifyToken = NOTIFY_TOKEN_INVALID;
static IONotificationPortRef gLidNotifyPort = NULL;
static io_service_t gRootDomain = IO_OBJECT_NULL;
static io_object_t gRootInterest = IO_OBJECT_NULL;
static BOOL gLidStateInitialized = NO;
static int gLastLidClosed = 0;

static NSString *expandTilde(NSString *path) {
    if (!path || path.length == 0) return path;
    return [path stringByExpandingTildeInPath];
}

static NSString *sanitizeId(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return nil;
    NSMutableString *out = [NSMutableString stringWithCapacity:MIN(raw.length, (NSUInteger)64)];
    for (NSUInteger i = 0; i < raw.length && out.length < 64; i++) {
        unichar c = [raw characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_') {
            [out appendFormat:@"%C", c];
        } else {
            [out appendString:@"_"];
        }
    }
    return out.length > 0 ? out : nil;
}

static NSArray<NSString *> *asStringList(id val) {
    if ([val isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)val;
        return s.length > 0 ? @[s] : @[];
    }
    if ([val isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *res = [NSMutableArray array];
        for (id item in (NSArray *)val) {
            if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                [res addObject:(NSString *)item];
            }
        }
        return res;
    }
    return @[];
}

static pid_t readOwnCaffeinatePid(void) {
    NSString *pidPath = [gStateDir stringByAppendingPathComponent:@"caffeinate.pid"];
    NSError *err = nil;
    NSString *content = [NSString stringWithContentsOfFile:pidPath
                                                  encoding:NSUTF8StringEncoding
                                                     error:&err];
    if (!content) return -1;
    NSString *trimmed = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    int v = [trimmed intValue];
    return v > 1 ? (pid_t)v : -1;
}

static NSString *processNameForPid(pid_t pid) {
    char buf[PROC_PIDPATHINFO_MAXSIZE];
    memset(buf, 0, sizeof(buf));
    if (proc_name(pid, buf, sizeof(buf)) > 0) {
        return [NSString stringWithUTF8String:buf];
    }
    return @"";
}

static NSString *processPathForPid(pid_t pid) {
    char buf[PROC_PIDPATHINFO_MAXSIZE];
    memset(buf, 0, sizeof(buf));
    if (proc_pidpath(pid, buf, sizeof(buf)) > 0) {
        return [NSString stringWithUTF8String:buf];
    }
    return @"";
}

static void updatePollTimerInterval(int seconds);

static void reloadConfigIfNeeded(void) {
    struct stat st;
    if (stat(gConfigPath.fileSystemRepresentation, &st) != 0) {
        if (gRules != nil && gRules.count > 0) {
            gRules = @[];
            gConfigMtimeSpec = (struct timespec){0, 0};
            gConfigSize = -1;
            gConfigInode = 0;
        }
        return;
    }
    if (gRules != nil &&
        st.st_mtimespec.tv_sec == gConfigMtimeSpec.tv_sec &&
        st.st_mtimespec.tv_nsec == gConfigMtimeSpec.tv_nsec &&
        st.st_size == gConfigSize &&
        st.st_ino == gConfigInode) {
        return;
    }

    NSData *data = [NSData dataWithContentsOfFile:gConfigPath];
    if (!data) return;

    NSError *err = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (err || ![parsed isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "agent-awake-monitor: failed to parse %s: %s\n",
                gConfigPath.UTF8String,
                err ? err.localizedDescription.UTF8String : "root must be JSON object");
        return;
    }

    NSDictionary *cfg = (NSDictionary *)parsed;
    id pollVal = cfg[@"poll_interval_sec"];
    int newPoll = kDefaultPollIntervalSec;
    if ([pollVal isKindOfClass:[NSNumber class]]) {
        newPoll = [pollVal intValue];
        if (newPoll < 1) newPoll = 1;
        if (newPoll > 60) newPoll = 60;
    }

    NSMutableArray<NSDictionary *> *validRules = [NSMutableArray array];
    id rulesObj = cfg[@"rules"];
    if ([rulesObj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rulesObj) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *r = (NSDictionary *)item;
            id en = r[@"enabled"];
            if ([en isKindOfClass:[NSNumber class]] && ![en boolValue]) continue;
            NSString *rid = sanitizeId(r[@"id"]);
            if (!rid) continue;
            NSMutableDictionary *copy = [r mutableCopy];
            copy[@"_sanitized_id"] = rid;
            [validRules addObject:copy];
        }
    }

    gRules = validRules;
    gConfigMtimeSpec = st.st_mtimespec;
    gConfigSize = st.st_size;
    gConfigInode = st.st_ino;

    if (newPoll != gPollIntervalSec) {
        gPollIntervalSec = newPoll;
        updatePollTimerInterval(gPollIntervalSec);
    }
}

static BOOL ruleMatches(NSDictionary *rule,
                        pid_t pid,
                        NSString *procName,
                        NSString *procPath,
                        NSString *assertType,
                        NSString *assertName,
                        pid_t ownCaffeinatePid) {
    // Always ignore ourselves and agent-awake's own caffeinate helper.
    if (pid == getpid() || (ownCaffeinatePid > 1 && pid == ownCaffeinatePid)) {
        return NO;
    }

    NSString *procLow = procName.lowercaseString;
    id allowCaff = rule[@"allow_caffeinate"];
    BOOL allowCaffeinate = [allowCaff isKindOfClass:[NSNumber class]] && [allowCaff boolValue];
    if (!allowCaffeinate && [procLow isEqualToString:@"caffeinate"]) {
        return NO;
    }

    // 1. process exact match (string or array, case-insensitive)
    NSArray<NSString *> *procList = asStringList(rule[@"process"]);
    if (procList.count > 0) {
        BOOL ok = NO;
        for (NSString *p in procList) {
            if ([procLow isEqualToString:p.lowercaseString]) {
                ok = YES;
                break;
            }
        }
        if (!ok) return NO;
    }

    // 2. process_contains
    id procContains = rule[@"process_contains"];
    if ([procContains isKindOfClass:[NSString class]] && ((NSString *)procContains).length > 0) {
        if (![procLow containsString:((NSString *)procContains).lowercaseString]) {
            return NO;
        }
    }

    // 3. path_contains
    id pathContains = rule[@"path_contains"];
    if ([pathContains isKindOfClass:[NSString class]] && ((NSString *)pathContains).length > 0) {
        if (![procPath.lowercaseString containsString:((NSString *)pathContains).lowercaseString]) {
            return NO;
        }
    }

    // 4. assertion_type (defaults to sleep-preventing assertion types if neither
    //    assertion_type nor any name_* filter is specified)
    NSArray<NSString *> *typeList = asStringList(rule[@"assertion_type"]);
    BOOL hasNameFilter =
        ([rule[@"name_equals"] isKindOfClass:[NSString class]] && ((NSString *)rule[@"name_equals"]).length > 0) ||
        ([rule[@"name_prefix"] isKindOfClass:[NSString class]] && ((NSString *)rule[@"name_prefix"]).length > 0) ||
        ([rule[@"name_contains"] isKindOfClass:[NSString class]] && ((NSString *)rule[@"name_contains"]).length > 0);
    if (typeList.count == 0 && !hasNameFilter) {
        typeList = kDefaultSleepAssertionTypes;
    }
    if (typeList.count > 0) {
        BOOL ok = NO;
        for (NSString *t in typeList) {
            if ([assertType caseInsensitiveCompare:t] == NSOrderedSame) {
                ok = YES;
                break;
            }
        }
        if (!ok) return NO;
    }

    // 5. name_equals
    id nameEq = rule[@"name_equals"];
    if ([nameEq isKindOfClass:[NSString class]] && ((NSString *)nameEq).length > 0) {
        if (![assertName isEqualToString:(NSString *)nameEq]) {
            return NO;
        }
    }

    // 6. name_prefix
    id namePref = rule[@"name_prefix"];
    if ([namePref isKindOfClass:[NSString class]] && ((NSString *)namePref).length > 0) {
        if (![assertName hasPrefix:(NSString *)namePref]) {
            return NO;
        }
    }

    // 7. name_contains
    id nameCont = rule[@"name_contains"];
    if ([nameCont isKindOfClass:[NSString class]] && ((NSString *)nameCont).length > 0) {
        if (![assertName.lowercaseString containsString:((NSString *)nameCont).lowercaseString]) {
            return NO;
        }
    }

    // 8. name_not_contains (string or array)
    NSArray<NSString *> *notContList = asStringList(rule[@"name_not_contains"]);
    if (notContList.count > 0) {
        NSString *nameLow = assertName.lowercaseString;
        for (NSString *excl in notContList) {
            if ([nameLow containsString:excl.lowercaseString]) {
                return NO;
            }
        }
    }

    return YES;
}

static NSArray<NSDictionary *> *scanActiveMatches(void) {
    reloadConfigIfNeeded();
    if (!gRules || gRules.count == 0) {
        return @[];
    }

    CFDictionaryRef rawByProcess = NULL;
    IOReturn kr = IOPMCopyAssertionsByProcess(&rawByProcess);
    if (kr != kIOReturnSuccess || !rawByProcess) {
        return @[];
    }

    NSDictionary *byProcess = CFBridgingRelease(rawByProcess);
    pid_t ownCaffPid = readOwnCaffeinatePid();

    NSMutableDictionary<NSString *, NSDictionary *> *matchedById = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSString *> *procNameCache = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSString *> *procPathCache = [NSMutableDictionary dictionary];

    BOOL anyPathRule = NO;
    for (NSDictionary *rule in gRules) {
        if ([rule[@"path_contains"] isKindOfClass:[NSString class]] &&
            ((NSString *)rule[@"path_contains"]).length > 0) {
            anyPathRule = YES;
            break;
        }
    }

    for (NSNumber *pidNum in byProcess) {
        pid_t pid = (pid_t)[pidNum intValue];
        if (pid <= 1) continue;

        id listObj = byProcess[pidNum];
        if (![listObj isKindOfClass:[NSArray class]]) continue;
        NSArray *assertions = (NSArray *)listObj;

        NSString *procName = procNameCache[pidNum];
        if (!procName) {
            procName = processNameForPid(pid);
            procNameCache[pidNum] = procName;
        }
        NSString *procPath = @"";
        if (anyPathRule) {
            procPath = procPathCache[pidNum];
            if (!procPath) {
                procPath = processPathForPid(pid);
                procPathCache[pidNum] = procPath;
            }
        }

        for (id item in assertions) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *a = (NSDictionary *)item;

            id levelObj = a[(__bridge NSString *)kIOPMAssertionLevelKey];
            if ([levelObj isKindOfClass:[NSNumber class]] && [levelObj intValue] <= 0) {
                continue;
            }
            id suspObj = a[@"AssertionIsStateSuspended"];
            if ([suspObj isKindOfClass:[NSNumber class]] && [suspObj boolValue]) {
                continue;
            }

            NSString *aType = [a[(__bridge NSString *)kIOPMAssertionTypeKey] isKindOfClass:[NSString class]]
                                  ? a[(__bridge NSString *)kIOPMAssertionTypeKey]
                                  : @"";
            NSString *aName = [a[(__bridge NSString *)kIOPMAssertionNameKey] isKindOfClass:[NSString class]]
                                  ? a[(__bridge NSString *)kIOPMAssertionNameKey]
                                  : @"";

            for (NSDictionary *rule in gRules) {
                NSString *rid = rule[@"_sanitized_id"];
                if (matchedById[rid]) continue; // First matching assertion per rule is enough
                if (ruleMatches(rule, pid, procName, procPath, aType, aName, ownCaffPid)) {
                    matchedById[rid] = @{
                        @"id": rid,
                        @"pid": @(pid),
                        @"process": procName,
                        @"assertion_type": aType,
                        @"assertion_name": aName,
                    };
                }
            }
        }
    }

    NSArray<NSString *> *sortedIds = [[matchedById allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray arrayWithCapacity:sortedIds.count];
    for (NSString *rid in sortedIds) {
        [result addObject:matchedById[rid]];
    }
    return result;
}

static NSString *buildStateKey(NSArray<NSDictionary *> *matches) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:matches.count];
    for (NSDictionary *m in matches) {
        [parts addObject:[NSString stringWithFormat:@"%@:%@", m[@"id"], m[@"pid"]]];
    }
    return [parts componentsJoinedByString:@","];
}

static void invokeAgentAwake(NSString *action, NSData *jsonData) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:gAgentAwakeBin];
    task.arguments = @[action];

    NSPipe *inPipe = jsonData ? [NSPipe pipe] : nil;
    task.standardInput = inPipe ? (id)inPipe : [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];

    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        fprintf(stderr, "agent-awake-monitor: failed to launch %s %s: %s\n",
                gAgentAwakeBin.UTF8String,
                action.UTF8String,
                launchErr.localizedDescription.UTF8String);
        return;
    }

    if (inPipe && jsonData) {
        @try {
            [inPipe.fileHandleForWriting writeData:jsonData];
            [inPipe.fileHandleForWriting closeFile];
        } @catch (NSException *ex) {
            // Ignore broken pipe if child exited early
        }
    }

    // Bounded wait (up to 7s) so monitor never hangs on a wedged child
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:7.0];
    while (task.isRunning && [deadline timeIntervalSinceNow] > 0) {
        usleep(20000);
    }
    if (task.isRunning) {
        [task terminate];
    }
}

static void invokeSyncAssertions(NSArray<NSDictionary *> *matches) {
    NSDictionary *payload = @{@"active": matches};
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (err || !jsonData) return;
    invokeAgentAwake(@"sync-assertions", jsonData);
}

static int readLidClosedState(void) {
    io_service_t service = gRootDomain;
    BOOL releaseAfter = NO;
    if (service == IO_OBJECT_NULL) {
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
        if (service == IO_OBJECT_NULL) return -1;
        releaseAfter = YES;
    }
    CFTypeRef prop = IORegistryEntryCreateCFProperty(
        service,
        CFSTR("AppleClamshellState"),
        kCFAllocatorDefault,
        0
    );
    if (releaseAfter) {
        IOObjectRelease(service);
    }
    if (!prop) return -1;
    int result = -1;
    if (CFGetTypeID(prop) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)prop) ? 1 : 0;
    }
    CFRelease(prop);
    return result;
}

static BOOL hasAnyActiveTurnFile(void) {
    NSString *activeDir = [gStateDir stringByAppendingPathComponent:@"active"];
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:activeDir error:nil];
    for (NSString *fn in files) {
        if ([fn hasSuffix:@".json"]) return YES;
    }
    return NO;
}

static void checkLidTransition(void) {
    int closed = readLidClosedState();
    if (closed < 0) return;
    if (!gLidStateInitialized) {
        gLastLidClosed = closed;
        gLidStateInitialized = YES;
        return;
    }
    if (gLastLidClosed == 0 && closed == 1) {
        gLastLidClosed = 1;
        if (hasAnyActiveTurnFile()) {
            invokeAgentAwake(@"_lid_closed", nil);
        }
    } else if (closed == 0) {
        gLastLidClosed = 0;
    }
}

static void scheduleDebouncedLidCheck(dispatch_queue_t queue) {
    if (gLidDebounceTimer) {
        dispatch_source_set_timer(
            gLidDebounceTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)kLidDebounceMs * NSEC_PER_MSEC),
            DISPATCH_TIME_FOREVER,
            50 * NSEC_PER_MSEC
        );
        return;
    }
    gLidDebounceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_event_handler(gLidDebounceTimer, ^{
        @autoreleasepool {
            checkLidTransition();
        }
    });
    dispatch_source_set_timer(
        gLidDebounceTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)kLidDebounceMs * NSEC_PER_MSEC),
        DISPATCH_TIME_FOREVER,
        50 * NSEC_PER_MSEC
    );
    dispatch_resume(gLidDebounceTimer);
}

static void rootDomainInterestCallback(void *refcon, io_service_t service, natural_t messageType, void *messageArgument) {
    (void)service;
    (void)messageType;
    (void)messageArgument;
    dispatch_queue_t queue = (__bridge dispatch_queue_t)refcon;
    if (queue) {
        scheduleDebouncedLidCheck(queue);
    }
}

static void tick(BOOL forceSync) {
    @autoreleasepool {
        checkLidTransition();
        NSArray<NSDictionary *> *matches = scanActiveMatches();
        NSString *key = buildStateKey(matches);
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];

        BOOL changed = (gLastSyncedKey == nil) || ![key isEqualToString:gLastSyncedKey];
        BOOL needsHeartbeat = (matches.count > 0) && ((now - gLastSyncTime) >= kHeartbeatIntervalSec);

        if (forceSync || changed || needsHeartbeat) {
            invokeSyncAssertions(matches);
            gLastSyncedKey = key;
            gLastSyncTime = now;
        }
    }
}

static void scheduleDebouncedCheck(dispatch_queue_t queue) {
    if (gDebounceTimer) {
        dispatch_source_set_timer(
            gDebounceTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)kDebounceMs * NSEC_PER_MSEC),
            DISPATCH_TIME_FOREVER,
            25 * NSEC_PER_MSEC
        );
        return;
    }
    gDebounceTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_event_handler(gDebounceTimer, ^{
        tick(NO);
    });
    dispatch_source_set_timer(
        gDebounceTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)kDebounceMs * NSEC_PER_MSEC),
        DISPATCH_TIME_FOREVER,
        25 * NSEC_PER_MSEC
    );
    dispatch_resume(gDebounceTimer);
}

static void updatePollTimerInterval(int seconds) {
    if (!gPollTimer) return;
    uint64_t intervalNs = (uint64_t)seconds * NSEC_PER_SEC;
    dispatch_source_set_timer(
        gPollTimer,
        dispatch_time(DISPATCH_TIME_NOW, intervalNs),
        intervalNs,
        500 * NSEC_PER_MSEC
    );
}

static void usage(void) {
    fprintf(stderr,
            "Usage: agent-awake-monitor [--config PATH] [--bin PATH] [--state-dir PATH] [--once]\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        kDefaultSleepAssertionTypes = @[
            @"NoIdleSleepAssertion",
            @"PreventUserIdleSystemSleep",
            @"PreventSystemSleep",
        ];

        const char *envCfg = getenv("AGENT_AWAKE_ASSERTIONS_CONFIG");
        const char *envState = getenv("AGENT_AWAKE_STATE_DIR");
        const char *envBin = getenv("AGENT_AWAKE_BIN");

        gConfigPath = envCfg ? [NSString stringWithUTF8String:envCfg]
                             : expandTilde(@"~/.config/agent-awake/assertions.json");
        gStateDir = envState ? [NSString stringWithUTF8String:envState]
                             : expandTilde(@"~/.local/state/agent-awake");
        gAgentAwakeBin = envBin ? [NSString stringWithUTF8String:envBin]
                                : expandTilde(@"~/.local/bin/agent-awake");

        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--config") == 0 && i + 1 < argc) {
                gConfigPath = expandTilde([NSString stringWithUTF8String:argv[++i]]);
            } else if (strcmp(argv[i], "--bin") == 0 && i + 1 < argc) {
                gAgentAwakeBin = expandTilde([NSString stringWithUTF8String:argv[++i]]);
            } else if (strcmp(argv[i], "--state-dir") == 0 && i + 1 < argc) {
                gStateDir = expandTilde([NSString stringWithUTF8String:argv[++i]]);
            } else if (strcmp(argv[i], "--once") == 0) {
                gOnceMode = YES;
            } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
                usage();
                return 0;
            } else {
                usage();
                return 1;
            }
        }

        if (gOnceMode) {
            NSArray<NSDictionary *> *matches = scanActiveMatches();
            NSDictionary *out = @{@"active": matches};
            NSData *data = [NSJSONSerialization dataWithJSONObject:out
                                                           options:NSJSONWritingPrettyPrinted
                                                             error:nil];
            if (data) {
                fwrite(data.bytes, 1, data.length, stdout);
                fputc('\n', stdout);
            }
            return 0;
        }

        dispatch_queue_t queue = dispatch_queue_create("com.local.agent-awake-monitor", DISPATCH_QUEUE_SERIAL);

        // Clean shutdown on SIGTERM / SIGINT
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, queue);
        dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, queue);
        void (^shutdownBlock)(void) = ^{
            if (gNotifyToken != NOTIFY_TOKEN_INVALID) {
                notify_cancel(gNotifyToken);
            }
            if (gRootInterest != IO_OBJECT_NULL) {
                IOObjectRelease(gRootInterest);
                gRootInterest = IO_OBJECT_NULL;
            }
            if (gRootDomain != IO_OBJECT_NULL) {
                IOObjectRelease(gRootDomain);
                gRootDomain = IO_OBJECT_NULL;
            }
            if (gLidNotifyPort != NULL) {
                IONotificationPortDestroy(gLidNotifyPort);
                gLidNotifyPort = NULL;
            }
            exit(0);
        };
        dispatch_source_set_event_handler(sigTerm, shutdownBlock);
        dispatch_source_set_event_handler(sigInt, shutdownBlock);
        dispatch_resume(sigTerm);
        dispatch_resume(sigInt);

        // Observe IOPMrootDomain for instant lid-close transitions
        gRootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"));
        if (gRootDomain != IO_OBJECT_NULL) {
            gLidNotifyPort = IONotificationPortCreate(kIOMainPortDefault);
            if (gLidNotifyPort != NULL) {
                IONotificationPortSetDispatchQueue(gLidNotifyPort, queue);
                IOServiceAddInterestNotification(
                    gLidNotifyPort,
                    gRootDomain,
                    kIOGeneralInterest,
                    rootDomainInterestCallback,
                    (__bridge void *)queue,
                    &gRootInterest
                );
            }
        }

        // Initial scan on startup: record lid state and sync assertions if active or stale
        dispatch_async(queue, ^{
            @autoreleasepool {
                checkLidTransition();
                NSArray<NSDictionary *> *initial = scanActiveMatches();
                gLastSyncedKey = buildStateKey(initial);
                gLastSyncTime = [NSDate timeIntervalSinceReferenceDate];
                BOOL hasStaleAssertionFile = NO;
                if (initial.count == 0) {
                    NSString *activeDir = [gStateDir stringByAppendingPathComponent:@"active"];
                    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:activeDir error:nil];
                    for (NSString *fn in files) {
                        if ([fn hasPrefix:@"assertion-"] && [fn hasSuffix:@".json"]) {
                            hasStaleAssertionFile = YES;
                            break;
                        }
                    }
                }
                if (initial.count > 0 || hasStaleAssertionFile) {
                    invokeSyncAssertions(initial);
                }
            }
        });

        // Instant wakeup when powerd broadcasts system-wide assertion changes
        notify_register_dispatch(
            "com.apple.system.powermanagement.assertions.anychange",
            &gNotifyToken,
            queue,
            ^(int token) {
                (void)token;
                scheduleDebouncedCheck(queue);
            }
        );

        // Low-overhead periodic poll (default 3s) for per-process assertion changes
        // that don't flip system-wide summary bits, plus config mtime hot-reload
        gPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_event_handler(gPollTimer, ^{
            tick(NO);
        });
        updatePollTimerInterval(gPollIntervalSec);
        dispatch_resume(gPollTimer);

        dispatch_main();
    }
    return 0;
}
