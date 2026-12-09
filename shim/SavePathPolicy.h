// Shared V3 short-home policy. Foundation + injected POSIX calls make this
// testable on macOS without loading the game or iOS frameworks.
#pragma once
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <errno.h>

typedef NS_ENUM(int, MSSavePathState) {
    MSSavePathStandard = 0,
    MSSavePathDisabled = 1,
    MSSavePathReady = 2,
    MSSavePathUnavailable = 3
};

// The layout and alias naming are deliberately identical to the device-tested V2.
// Do not use the host bundle identifier alone: LiveContainer can spoof it.
static inline BOOL MSSavePathLocate(NSString *support, NSString *__autoreleasing *homeOut,
                                     NSString *__autoreleasing *aliasOut) {
    if (![support hasSuffix:@"/Library/Application Support"]) return NO;
    NSString *home = [[support stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *parent = [home stringByDeletingLastPathComponent], *guestID = home.lastPathComponent;
    if (![parent hasSuffix:@"/Documents/Data/Application"] || ![[NSUUID alloc] initWithUUIDString:guestID]) return NO;
    NSString *token = [[guestID stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    if (token.length != 32) return NO;
    NSString *alias = [[parent stringByDeletingLastPathComponent] stringByAppendingPathComponent:
                       [@"s-" stringByAppendingString:[token substringToIndex:16]]];
    if ([alias hasPrefix:@"/private/var/"]) alias = [alias substringFromIndex:8];
    if (alias.length >= home.length) return NO;
    if (homeOut) *homeOut = home;
    if (aliasOut) *aliasOut = alias;
    return YES;
}

static inline BOOL MSSavePathEnabled(NSUserDefaults *defaults) {
    // A new key intentionally does not inherit V2's default-off experiment.
    // Missing preference means automatic; explicit V3 OFF is persistent.
    id value = [defaults objectForKey:@"CyPortLiveContainerSaveFix"];
    return value == nil || [defaults boolForKey:@"CyPortLiveContainerSaveFix"];
}

typedef int (*MSSavePathStat)(const char *, struct stat *);
typedef int (*MSSavePathLink)(const char *, const char *);

// Only create a link to the existing guest home. Never replace an existing
// file/link, move any save, or create a second save location.
static inline BOOL MSSavePathVerify(NSString *home, NSString *alias,
                                    MSSavePathStat lst, MSSavePathStat st,
                                    MSSavePathLink makeLink) {
    if (!home || !alias || !lst || !st || !makeLink) return NO;
    const char *hp = home.fileSystemRepresentation, *ap = alias.fileSystemRepresentation;
    struct stat actual, entry, target;
    if (st(hp, &actual) != 0 || !S_ISDIR(actual.st_mode)) return NO;
    if (lst(ap, &entry) != 0) {
        if (errno != ENOENT) return NO;
        if (makeLink(hp, ap) != 0 && errno != EEXIST) return NO;
        if (lst(ap, &entry) != 0) return NO;
    }
    return S_ISLNK(entry.st_mode) && st(ap, &target) == 0 && S_ISDIR(target.st_mode)
        && target.st_dev == actual.st_dev && target.st_ino == actual.st_ino;
}

static inline MSSavePathState MSSavePathEvaluate(NSString *support, BOOL runtimeLC, BOOL enabled,
                                                   MSSavePathStat lst, MSSavePathStat st,
                                                   MSSavePathLink makeLink,
                                                   NSString *__autoreleasing *homeOut,
                                                   NSString *__autoreleasing *aliasOut) {
    NSString *home = nil, *alias = nil;
    BOOL recognised = MSSavePathLocate(support, &home, &alias);
    if (!recognised && !runtimeLC) return MSSavePathStandard;
    if (!enabled) return MSSavePathDisabled;
    if (!recognised || !MSSavePathVerify(home, alias, lst, st, makeLink)) return MSSavePathUnavailable;
    if (homeOut) *homeOut = home;
    if (aliasOut) *aliasOut = alias;
    return MSSavePathReady;
}
