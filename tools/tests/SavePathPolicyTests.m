#import <Foundation/Foundation.h>
#import "SavePathPolicy.h"
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>

static unsigned passed;
static void check(BOOL condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        exit(1);
    }
    passed++;
    printf("PASS: %s\n", message);
}
static int deniedLink(const char *target, const char *link) {
    (void)target; (void)link; errno = EACCES; return -1;
}

int main(void) {
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *root = [base stringByAppendingPathComponent:@"Documents/Data/Application"];
        NSString *guest = [root stringByAppendingPathComponent:@"12345678-1234-4321-9876-123456789ABC"];
        NSString *support = [guest stringByAppendingPathComponent:@"Library/Application Support"];
        NSError *error = nil;
        check([fm createDirectoryAtPath:support withIntermediateDirectories:YES attributes:nil error:&error], "temporary guest fixture");
        NSString *home = nil, *alias = nil;
        check(MSSavePathLocate(support, &home, &alias) && [home isEqual:guest], "recognise V2 guest layout");
        NSString *expected = [[root stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"s-1234567812344321"];
        check([alias isEqual:expected] && alias.length < home.length, "preserve V2 alias naming");
        check(!MSSavePathLocate(@"/var/mobile/Containers/Data/Application/12345678-1234-4321-9876-123456789ABC/Library/Application Support", NULL, NULL), "ordinary standalone layout excluded");
        check(!MSSavePathLocate([root stringByAppendingPathComponent:@"not-a-uuid/Library/Application Support"], NULL, NULL), "malformed guest ID excluded");
        check(!MSSavePathLocate([guest stringByAppendingPathComponent:@"Documents"], NULL, NULL), "incorrect support suffix excluded");
        check(!MSSavePathLocate(nil, NULL, NULL), "missing path excluded");
        NSString *privateAlias = nil;
        check(MSSavePathLocate(@"/private/var/mobile/Containers/Data/Application/ABC/Documents/Data/Application/12345678-1234-4321-9876-123456789ABC/Library/Application Support", NULL, &privateAlias)
              && [privateAlias hasPrefix:@"/var/"], "private var normalization preserved");

        NSString *suite = [@"CyPortTests-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        [defaults removePersistentDomainForName:suite];
        [defaults setBool:NO forKey:@"CyPortShortSavePath"];
        check(MSSavePathEnabled(defaults), "V3 defaults ON despite old V2 OFF");
        [defaults setBool:NO forKey:@"CyPortLiveContainerSaveFix"];
        check(!MSSavePathEnabled(defaults), "explicit V3 OFF persists");
        [defaults setBool:YES forKey:@"CyPortLiveContainerSaveFix"];
        check(MSSavePathEnabled(defaults), "explicit V3 ON persists");
        [defaults removePersistentDomainForName:suite];

        check(MSSavePathEvaluate(@"/tmp/standalone/Library/Application Support", NO, YES, lstat, stat, symlink, NULL, NULL) == MSSavePathStandard, "standalone uses normal path");
        check(MSSavePathEvaluate(@"/tmp/standalone/Library/Application Support", YES, YES, lstat, stat, symlink, NULL, NULL) == MSSavePathUnavailable, "unknown LiveContainer layout fails safe");
        check(MSSavePathEvaluate(support, YES, NO, lstat, stat, symlink, NULL, NULL) == MSSavePathDisabled, "override disables compatibility");
        struct stat st;
        check(lstat(alias.fileSystemRepresentation, &st) != 0 && errno == ENOENT, "OFF creates no alias");
        check(MSSavePathEvaluate(support, YES, YES, lstat, stat, deniedLink, NULL, NULL) == MSSavePathUnavailable, "permission failure falls back");
        check(MSSavePathEvaluate(support, NO, YES, lstat, stat, symlink, NULL, NULL) == MSSavePathReady, "known layout works without class marker");
        check(lstat(alias.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), "verified alias is a symlink");
        check(MSSavePathEvaluate(support, YES, YES, lstat, stat, symlink, NULL, NULL) == MSSavePathReady, "restart reuses verified alias");

        NSString *save = [support stringByAppendingPathComponent:@"sentinel.dat"];
        NSData *sentinel = [@"original save bytes" dataUsingEncoding:NSUTF8StringEncoding];
        check([sentinel writeToFile:save atomically:YES], "write fixture in original home");
        NSString *viaAlias = [alias stringByAppendingPathComponent:@"Library/Application Support/sentinel.dat"];
        check([[NSData dataWithContentsOfFile:viaAlias] isEqual:sentinel], "alias reads exact original bytes");
        NSData *updated = [@"new save bytes" dataUsingEncoding:NSUTF8StringEncoding];
        check([updated writeToFile:viaAlias atomically:YES] && [[NSData dataWithContentsOfFile:save] isEqual:updated], "writes through alias reach original storage");
        check(unlink(alias.fileSystemRepresentation) == 0, "remove test alias only");
        check([sentinel writeToFile:alias atomically:YES], "create colliding regular file");
        check(!MSSavePathVerify(guest, alias, lstat, stat, symlink) && [[NSData dataWithContentsOfFile:alias] isEqual:sentinel], "collision file not overwritten");
        check(unlink(alias.fileSystemRepresentation) == 0, "remove test collision");
        NSString *other = [base stringByAppendingPathComponent:@"other"];
        check([fm createDirectoryAtPath:other withIntermediateDirectories:YES attributes:nil error:nil], "second directory fixture");
        check(symlink(other.fileSystemRepresentation, alias.fileSystemRepresentation) == 0, "wrong-target symlink fixture");
        check(!MSSavePathVerify(guest, alias, lstat, stat, symlink) && lstat(alias.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode), "wrong target rejected without replacement");
        check(unlink(alias.fileSystemRepresentation) == 0, "remove wrong-target fixture");
        check(symlink("/nonexistent-cyport-guest", alias.fileSystemRepresentation) == 0, "dangling link fixture");
        check(!MSSavePathVerify(guest, alias, lstat, stat, symlink), "dangling link rejected");
        check([[NSData dataWithContentsOfFile:save] isEqual:updated], "original save remains intact");
        [fm removeItemAtPath:base error:nil];
        printf("SavePathPolicy: %u checks passed\n", passed);
    }
    return 0;
}
