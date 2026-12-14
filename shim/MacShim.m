/*
 * MacShim.m - AppKit stand-ins on top of UIKit, so the unmodified macOS build of Cyberpunk 2077
 * (which is a thin Cocoa shell around Metal) can run as an iPadOS app.
 *
 * Provides: NSApplication, NSWindow, NSWindowController, NSView, NSScreen, NSEvent, NSCursor,
 *           NSImage, NSMenu, NSWorkspace, NSTrackingArea (+ notification names, NSApp global)
 * Plus:     keyboard / pointer / touch -> NSEvent bridge, pointer lock + hide,
 *           dyld-interposed _NSGetExecutablePath (data folder) and sysctlbyname (Mac-like values).
 *
 * Unknown AppKit selectors are logged and answered with 0/nil instead of crashing (MSBase).
 * NOT compiled or run by the author on a device - treat as a first draft to iterate on.
 */
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <malloc/malloc.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <dlfcn.h>
#include <pthread.h>
#include <execinfo.h>
#include <signal.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include "PadLayout.h"
#import "SavePathPolicy.h"

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* ---------------------------------------------------------------- constants / globals */
NSString *const NSWindowDidBecomeKeyNotification   = @"NSWindowDidBecomeKeyNotification";
NSString *const NSWindowDidResignKeyNotification   = @"NSWindowDidResignKeyNotification";
NSString *const NSWindowDidResizeNotification      = @"NSWindowDidResizeNotification";
NSString *const NSWindowWillCloseNotification      = @"NSWindowWillCloseNotification";
NSString *const NSWindowWillExitFullScreenNotification = @"NSWindowWillExitFullScreenNotification";
NSString *const NSApplicationDidChangeScreenParametersNotification = @"NSApplicationDidChangeScreenParametersNotification";
NSString *const NSApplicationDidResignActiveNotification = @"NSApplicationDidResignActiveNotification";
NSString *const NSEventTrackingRunLoopMode         = @"UITrackingRunLoopMode";
NSString *const NSImageHintInterpolation           = @"NSImageHintInterpolation";
id NSApp = nil;
static void MSStartReadProgress(void);
static _Atomic BOOL g_memWarnPending;
static NSString *MSShaderCacheReport(void);
static _Atomic size_t g_memAvail;          /* os_proc_available_memory at the last progress tick (0 = not sampled yet) */
static void MSPrepareShortSaveHome(void);
static BOOL MSIsLiveContainer(void);
static _Atomic long long g_noCopyN, g_noCopyBytes, g_bufTexN, g_bufTexBad;
static double MSCfgD(NSString *k, double def);
void MSPassMergeFlush(id cb); BOOL MSPassMergeInstall(id<MTLDevice> dev, BOOL wanted); NSString *MSPassMergeStats(void);   /* PassMerge.m */
static NSString *MSQuarantineStats(void);
static NSDictionary *MSConfig(void);
static NSInteger MSPref(NSString *k, NSInteger def);
static void MSStatusCreate(void);
static void MSTouchPadCreate(UIWindowScene *sc);
static void MSTVRoute(void); static void MSTVObserve(void);
static void MSBanner(NSString *text); static BOOL MSBannerIs(NSString *text); static void MSScrollInput(double y, double notch); static void MSReleaseHeldInput(const char *why);
static void MSLowLatencyWait(void); static void MSInputReport(void); static void MSPollBegin(void); static void MSFxReport(void); static void MSRumReport(void); static void MSHookControllerEffects(void);
/* TV out: the phone shows the picture too (TVMirror = NO: phone stays black, saves a little power) */
@class CAMetalLayer; static CAMetalLayer *g_mirrorLayer; static _Atomic BOOL g_mirrorOn;
/* CET overlay (see "CET overlay" below): Cyber Engine Tweaks' ImGui layer, the "CET" touch button's handler, overlay open */
static CAMetalLayer *g_overlayLayer; static void (*g_ovToggle)(void); static _Atomic BOOL g_ovCapture;
static BOOL MSIsOverlayDrawable(id d);
static BOOL MSMirrorFit(UIView *v, CGRect *r);
@class NSWindow; static __weak NSWindow *g_gameWin;

static void MSLogf(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static BOOL g_cursorHidden = NO, g_pointerLocked = NO;
static CGPoint g_mouse;                                  /* Cocoa coords: origin bottom-left, points */
static NSUInteger g_modFlags = 0;

enum { MSLDown = 1, MSLUp, MSRDown, MSRUp, MSMouseMoved, MSLDrag, MSRDrag, MSEnter, MSExit, MSKeyDown, MSKeyUp, MSFlagsChanged,
       MSScroll = 22, MSODown = 25, MSOUp, MSODrag };
enum { MSFlagCaps = 1 << 16, MSFlagShift = 1 << 17, MSFlagCtrl = 1 << 18, MSFlagOpt = 1 << 19, MSFlagCmd = 1 << 20 };
enum { MSStyleFullScreen = 1 << 14 };

static void MSOnMain(dispatch_block_t b) { if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
/* The game runs inside a main-queue block (boot path) and pumps the run loop itself, so blocks queued on the main
 * dispatch queue never run. Run-loop blocks do: they fire on the game's next nextEventMatchingMask poll. */
/* GameController delivers controller input (and connect events) on the main dispatch queue. The game runs its loop
 * inside one run-loop callout on the main thread; g_mqBeat shows whether the main queue still gets serviced, and
 * nextEventMatchingMask: drains it itself when it falls behind. */
static _Atomic double g_mqBeat, g_mqAsked;
/* In the background the game is frozen: its loop waits in nextEventMatchingMask (UIKit keeps running, so iOS can
   suspend the app as usual) and its AVAudioEngines are paused - before, it kept simulating and playing sound after
   the user went to the Home Screen, slowing the phone down. Opening the app again continues where it was (unless iOS
   needed the memory and closed it). */
static _Atomic BOOL g_inBackground;
static NSHashTable *g_audioEngines;
static BOOL MSMacOS26On(void); static int g_mac26;
static _Atomic BOOL g_smoothStop;              /* frame generation went on while playing: smooth pacing stops now */
static void MSAudioSessionSetup(const char *why); static void MSAudioBufferRecheck(void); static NSString *MSPSOReport(void);
extern void _dispatch_main_queue_callback_4CF(void *msg);
static void MSMainAsync(dispatch_block_t b) { CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, b); CFRunLoopWakeUp(CFRunLoopGetMain()); }
/* Game on its own thread (GameThread, default on; start screen "Smooth controls"). The Mac game runs its whole loop on
 * the thread that calls main(), and only lets the run loop turn once per frame (nextEventMatchingMask). On the iOS main
 * thread that meant touches, controller input and the on-screen controls were only handled once per game frame - the
 * controls ran at the game's frame rate and froze in every hitch. Like MeloNX / nxnative, the game now runs on a thread
 * of its own (its own run loop, 64 MB stack) and the main thread stays free for UIKit. Everything that calls into the
 * game - controller handlers, NSEvents, notifications, activation - is queued on the game's run loop (MSGameAsync)
 * and runs at its next poll, in order; the AppKit stand-ins hop to the main thread for UIKit work (MSOnMain). */
static BOOL g_offMain;                         /* decided at PLAY, before the game starts */
static pthread_t g_gameThread; static CFRunLoopRef g_gameRL;
static BOOL MSOnGameThread(void) { return g_offMain ? (g_gameRL && pthread_equal(pthread_self(), g_gameThread)) : pthread_main_np() != 0; }
static void MSGameAsync(dispatch_block_t b) {           /* runs on the game's thread at its next event poll */
    CFRunLoopRef rl = g_offMain && g_gameRL ? g_gameRL : CFRunLoopGetMain();
    CFRunLoopPerformBlock(rl, kCFRunLoopCommonModes, b); CFRunLoopWakeUp(rl);
}
/* Notifications the game observes (controller / mouse connect, screen changes, ...) arrive on the thread that posts
   them - mostly the main thread. Observers the game registers from its own thread get them there instead: selector
   observers through a proxy, block observers wrapped (queue nil or the main queue, which the game meant as its own). */
@interface MSGameObs : NSObject { @public __weak id target; SEL sel; } @end
@implementation MSGameObs
- (void)fire:(NSNotification *)n {
    id t = target; SEL s = sel; if (!t) return;
    if (MSOnGameThread()) { ((void (*)(id, SEL, id))objc_msgSend)(t, s, n); return; }
    __weak id wt = t; MSGameAsync(^{ id tt = wt; if (tt) ((void (*)(id, SEL, id))objc_msgSend)(tt, s, n); });
}
@end
static NSMapTable *g_gameObs;                           /* game's observer (weak) -> its proxies */
static IMP g_ncAdd, g_ncAddBlock, g_ncRemove, g_ncRemoveNamed;
static void ms_ncAdd(id self, SEL _cmd, id obs, SEL sel, NSNotificationName name, id obj) {
    if (g_offMain && obs && MSOnGameThread()) {
        MSGameObs *p = [MSGameObs new]; p->target = obs; p->sel = sel;
        @synchronized (g_gameObs) {
            NSMutableArray *a = [g_gameObs objectForKey:obs]; if (!a) { a = [NSMutableArray array]; [g_gameObs setObject:a forKey:obs]; }
            [a addObject:p];
        }
        obs = p; sel = @selector(fire:);
    }
    ((void (*)(id, SEL, id, SEL, id, id))g_ncAdd)(self, _cmd, obs, sel, name, obj);
}
static id ms_ncAddBlock(id self, SEL _cmd, NSNotificationName name, id obj, NSOperationQueue *q, void (^b)(NSNotification *)) {
    if (g_offMain && b && (!q || q == NSOperationQueue.mainQueue) && MSOnGameThread()) {
        void (^inner)(NSNotification *) = [b copy];
        b = ^(NSNotification *n) { if (MSOnGameThread()) inner(n); else MSGameAsync(^{ inner(n); }); };
        q = nil;
    }
    return ((id (*)(id, SEL, id, id, id, id))g_ncAddBlock)(self, _cmd, name, obj, q, b);
}
static NSArray *MSGameObsOf(id obs, BOOL drop) {
    if (!obs || !g_gameObs) return nil;
    @synchronized (g_gameObs) { NSArray *a = [[g_gameObs objectForKey:obs] copy]; if (drop) [g_gameObs removeObjectForKey:obs]; return a; }
}
static void ms_ncRemove(id self, SEL _cmd, id obs) {
    for (id p in MSGameObsOf(obs, YES)) ((void (*)(id, SEL, id))g_ncRemove)(self, _cmd, p);
    ((void (*)(id, SEL, id))g_ncRemove)(self, _cmd, obs);
}
static void ms_ncRemoveNamed(id self, SEL _cmd, id obs, NSNotificationName name, id obj) {
    for (id p in MSGameObsOf(obs, NO)) ((void (*)(id, SEL, id, id, id))g_ncRemoveNamed)(self, _cmd, p, name, obj);
    ((void (*)(id, SEL, id, id, id))g_ncRemoveNamed)(self, _cmd, obs, name, obj);
}
static void MSHookNotificationsForGame(void) {
    static BOOL done; if (done) return; done = YES;
    g_gameObs = [NSMapTable weakToStrongObjectsMapTable];
    Class c = NSNotificationCenter.class;
    g_ncAdd = method_setImplementation(class_getInstanceMethod(c, @selector(addObserver:selector:name:object:)), (IMP)ms_ncAdd);
    g_ncAddBlock = method_setImplementation(class_getInstanceMethod(c, @selector(addObserverForName:object:queue:usingBlock:)), (IMP)ms_ncAddBlock);
    g_ncRemove = method_setImplementation(class_getInstanceMethod(c, @selector(removeObserver:)), (IMP)ms_ncRemove);
    g_ncRemoveNamed = method_setImplementation(class_getInstanceMethod(c, @selector(removeObserver:name:object:)), (IMP)ms_ncRemoveNamed);
}

/* ---------------------------------------------------------------- screen info (C side uses this) */
static double g_sw = 1366, g_sh = 1024, g_ss = 2, g_fps = 120;
static double g_tvAspect;                    /* > 0: a TV was connected at launch, the game gets its shape (TV out) */
static BOOL g_sizeLocked;                    /* the game is running: the size it was told never changes (see MSTVRoute) */
static UIWindowScene *MSAppScene(void);
/* The screen the app is shown on. On an iPhone Duo UIScreen.mainScreen stays the outer (folded) screen; unfolded, the
   app's scene is on the inner screen, which UIKit lists as a second screen. */
static UIScreen *MSPhoneScreen(void) { UIScreen *s = MSAppScene().screen; return s ?: UIScreen.mainScreen; }
static int MSIsDuo(void) { static int d = -1; if (d < 0) { struct utsname u; d = uname(&u) == 0 && !strcmp(u.machine, "iPhone19,4"); } return d; }
/* landscape, except on an iPhone Duo: there the phone may be held upright too, folded or unfolded (start screen: title,
   options, PLAY at the bottom - shim/Launcher.swift; game: picture at the top, controller below it - shim/PadLayout.c).
   Otherwise iOS keeps the app sideways and shrinks it into the inner screen. */
static UIInterfaceOrientationMask MSAllowedOrientations(void) {
    return MSIsDuo() ? UIInterfaceOrientationMaskAllButUpsideDown : UIInterfaceOrientationMaskLandscape;
}
int MacShimAllowUpright(void) { return MSIsDuo(); }       /* for the SwiftUI start screen */
/* a view on the phone's screen described for shim/PadLayout.c (main thread). The iPhone Duo's outer screen: iOS keeps an
   84 pt strip free along the whole side with the camera, but the camera only takes that side's corner (measured:
   sideways top-left or bottom-right; upright the top-right corner, with the status pill below it down to ~156 pt) - the
   layout keeps just that corner clear, and upright the picture starts below it. */
static MSPadScreen MSPadScreenFor(UIView *v, double gw, double gh) {
    CGSize S = v.bounds.size; UIEdgeInsets in = v.safeAreaInsets; UIScreen *scr = v.window.screen;
    int inner = scr && scr == MSPhoneScreen() && scr != UIScreen.mainScreen;
    MSPadScreen sc = { S.width, S.height, in.top, in.left, in.bottom, in.right, gw, gh, inner };
    if (MSIsDuo() && !inner) {
        if (S.width > S.height) {
            if (in.left > 0)  { sc.left = 0;  sc.cutX0 = 0; sc.cutY0 = 0; sc.cutX1 = 95; sc.cutY1 = 72; }
            else if (in.right > 0) { sc.right = 0; sc.cutX0 = S.width - 95; sc.cutY0 = S.height - 72; sc.cutX1 = S.width; sc.cutY1 = S.height; }
        } else { sc.right = 0; sc.left = 0; sc.cutX0 = S.width - 81; sc.cutY0 = 0; sc.cutX1 = S.width; sc.cutY1 = 160; }   /* camera + status pill */
    }
    return sc;
}
/* a TV / external display: a screen that is neither the app's screen nor the main screen (an unfolded Duo also lists
   its outer screen) and not a phone panel */
static UIScreen *MSExternalScreen(void) {
    UIScreen *p = MSPhoneScreen();
    for (UIScreen *s in UIScreen.screens)
        if (s != p && s != UIScreen.mainScreen && s.traitCollection.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return s;
    return nil;
}
static void MSLogScreens(NSString *why) {        /* main thread; logs only when something changed */
    static NSString *last; UIScreen *p = MSPhoneScreen();
    NSMutableArray *a = [NSMutableArray array];
    for (UIScreen *s in UIScreen.screens)
        [a addObject:[NSString stringWithFormat:@"%.0fx%.0f@%.0fx idiom %ld%@%@", s.bounds.size.width, s.bounds.size.height, s.nativeScale,
                      (long)s.traitCollection.userInterfaceIdiom, s == UIScreen.mainScreen ? @" main" : @"", s == p ? @" app" : @""]];
    NSString *line = [NSString stringWithFormat:@"%@ | game %.0fx%.0f pt%@", [a componentsJoinedByString:@", "], g_sw, g_sh, g_sizeLocked ? @" (fixed)" : @""];
    if ([line isEqualToString:last]) return; last = line;
    MSLogf(@"screen (%@): %@", why, line);
}
static void MSRefreshScreen(void) {
    MSOnMain(^{
        UIScreen *s = MSPhoneScreen(); g_fps = (double)s.maximumFramesPerSecond;
        if (!g_sizeLocked) {                          /* the scale is part of the size the game was told: fixed too */
            double w = s.bounds.size.width, h = s.bounds.size.height; g_ss = s.nativeScale;
            g_sw = MAX(w, h); g_sh = MIN(w, h);          /* landscape only */
        }
        /* decided once, so the size the game was told never changes under it: same height (= same pixel cost) as
           the phone, the TV's width:height. TVOut = NO / TVShape = NO in macshim.plist turn it off. */
        static dispatch_once_t o; dispatch_once(&o, ^{
            UIScreen *x = MSExternalScreen();
            if (x && x.bounds.size.height > 0 && MSCfgD(@"TVOut", 1) != 0 && MSCfgD(@"TVShape", 1) != 0) g_tvAspect = x.bounds.size.width / x.bounds.size.height;
        });
        if (g_tvAspect > 0 && !g_sizeLocked) g_sw = round(g_sh * g_tvAspect);
        MSLogScreens(@"refresh");
    });
}
/* the game starts: from now on it keeps this size; folding/unfolding scales the picture to fit (MSTVRoute) */
static void MSLockScreenSize(void) { MSRefreshScreen(); g_sizeLocked = YES; MSOnMain(^{ MSLogScreens(@"game starts"); }); }
/* the phone's own window scene; with a second screen UIKit adds a scene for it, which must never get the game's
   windows (iOS only sends touches to windows in the app's scene) */
static UIWindowScene *g_appScene;               /* set by MSSceneDelegate when the app's scene connects */
static UIWindowScene *MSAppScene(void) {
    if (g_appScene) return g_appScene;
    NSSet *all = UIApplication.sharedApplication.connectedScenes;
    for (UIScene *x in all)
        if ([x isKindOfClass:UIWindowScene.class] && [x.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return (UIWindowScene *)x;
    for (UIScene *x in all)
        if ([x isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)x).screen == UIScreen.mainScreen) return (UIWindowScene *)x;
    return nil;
}
void MacShimScreenInfo(double *w, double *h, double *s, double *f) {
    static dispatch_once_t once; dispatch_once(&once, ^{ MSRefreshScreen(); });
    if (w) *w = g_sw; if (h) *h = g_sh; if (s) *s = g_ss; if (f) *f = g_fps;
}

/* ---------------------------------------------------------------- base: unknown selector -> log + 0 */
@interface MSBase : NSObject @end
@implementation MSBase
static void MSLogMissing(id self, SEL sel) {
    static NSMutableSet *seen; static dispatch_once_t o; dispatch_once(&o, ^{ seen = [NSMutableSet set]; });
    NSString *k = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(object_getClass(self)), NSStringFromSelector(sel)];
    @synchronized (seen) { if ([seen containsObject:k]) return; [seen addObject:k]; }
    MSLogf(@"unimplemented AppKit selector: %@", k);
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *m = [super methodSignatureForSelector:sel];
    return m ?: [NSMethodSignature signatureWithObjCTypes:"q@:"];
}
- (void)forwardInvocation:(NSInvocation *)inv { MSLogMissing(self, inv.selector); long long z = 0; if (inv.methodSignature.methodReturnLength >= sizeof z) [inv setReturnValue:&z]; }
+ (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *m = [super methodSignatureForSelector:sel];
    return m ?: [NSMethodSignature signatureWithObjCTypes:"q@:"];
}
+ (void)forwardInvocation:(NSInvocation *)inv { MSLogMissing(self, inv.selector); long long z = 0; if (inv.methodSignature.methodReturnLength >= sizeof z) [inv setReturnValue:&z]; }
@end

@interface NSResponder : MSBase
@property(nonatomic, weak) NSResponder *nextResponder;
@end
@implementation NSResponder
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return YES; }
- (BOOL)resignFirstResponder { return YES; }
@end

/* ---------------------------------------------------------------- AppKit coordinate space
 * The engine sizes its output as min(chosen display mode, screen size in points x 2): it assumes a 2x Retina Mac.
 * With the iPhone's real 956x440 pt @3x it never went above 1912x880. So AppKit sees a 2x display of the same
 * pixel size: points = UIKit points x (nativeScale / 2) (1434x660 on a 16 Pro Max), backingScaleFactor 2. Every
 * AppKit <-> UIKit conversion (view frames, mouse positions) goes through MSAKScale(). Retina2x = NO turns it off. */
int MacShimCurrentMode(void); double MacShimModeScale(int i);
static double MSAKScale(void) {
    /* AppKit screen size (points) = the resolution chosen on the start screen. Measured over several runs: with one
       display mode the engine's output is exactly the screen size it is told, in points (backing scale ignored):
       956x440 pt -> 956x440, 1434x660 -> 1434x660, 597x275 -> 597x275 (half was wrong) */
    static double k = 0;
    if (!k) k = [MSConfig()[@"Retina2x"] isEqual:@NO] ? 1 : MacShimModeScale(MacShimCurrentMode());
    return k;
}
double MacShimAppKitScale(void) { return MSAKScale(); }
static CGRect MSAKFromUI(CGRect r) { double k = MSAKScale(); return CGRectMake(r.origin.x * k, r.origin.y * k, r.size.width * k, r.size.height * k); }
static CGRect MSUIFromAK(CGRect r) { double k = MSAKScale(); return CGRectMake(r.origin.x / k, r.origin.y / k, r.size.width / k, r.size.height / k); }

/* ---------------------------------------------------------------- NSScreen */
@interface NSScreen : MSBase
+ (NSScreen *)mainScreen; + (NSArray *)screens;
@end
@implementation NSScreen
+ (NSScreen *)mainScreen { static NSScreen *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [NSScreen new]; }); return s; }
+ (NSArray *)screens { return @[ [self mainScreen] ]; }
- (CGRect)frame { double w, h; MacShimScreenInfo(&w, &h, 0, 0); return MSAKFromUI(CGRectMake(0, 0, w, h)); }
- (CGRect)visibleFrame { return [self frame]; }
- (CGFloat)backingScaleFactor { double s; MacShimScreenInfo(0, 0, &s, 0); return [MSConfig()[@"Retina2x"] isEqual:@NO] ? s : 2; }
- (NSInteger)maximumFramesPerSecond { double f; MacShimScreenInfo(0, 0, 0, &f); return (NSInteger)f; }
/* The game asks for these every frame (macOS 12+ NSScreen). Unimplemented, each call went through message forwarding,
   whose NSInvocation / NSMethodSignature are autoreleased - and this runs on the game thread outside any pool, so they
   were never freed: system malloc grew ~7 MB a minute until iOS killed the game. It also returned garbage in d0. Both
   report the screen's current rate (min = max: fixed refresh, no variable refresh rate; CyPort paces frames itself). */
- (NSTimeInterval)minimumRefreshInterval { double f = 0; MacShimScreenInfo(0, 0, 0, &f); return f > 0 ? 1.0 / f : 1.0 / 60; }
- (NSTimeInterval)maximumRefreshInterval { double f = 0; MacShimScreenInfo(0, 0, 0, &f); return f > 0 ? 1.0 / f : 1.0 / 60; }
- (NSTimeInterval)displayUpdateGranularity { return 0; }
- (CGFloat)maximumExtendedDynamicRangeColorComponentValue {
    __block CGFloat v = 1; MSOnMain(^{ id n = [MSPhoneScreen() valueForKey:@"currentEDRHeadroom"]; if ([n respondsToSelector:@selector(doubleValue)]) v = [n doubleValue]; }); return v < 1 ? 1 : v; }
- (CGFloat)maximumPotentialExtendedDynamicRangeColorComponentValue {
    __block CGFloat v = 1; MSOnMain(^{ id n = [MSPhoneScreen() valueForKey:@"potentialEDRHeadroom"]; if ([n respondsToSelector:@selector(doubleValue)]) v = [n doubleValue]; }); return v < 1 ? 1 : v; }
- (NSString *)localizedName { return @"iPad Display"; }
- (NSDictionary *)deviceDescription {
    CGRect f = [self frame]; CGFloat s = [self backingScaleFactor];
    return @{ @"NSScreenNumber": @(1u), @"NSDeviceSize": [NSValue valueWithCGSize:f.size],
              @"NSDeviceResolution": [NSValue valueWithCGSize:CGSizeMake(72 * s, 72 * s)] };
}
@end

/* ---------------------------------------------------------------- NSEvent + keyboard map */
@interface NSEvent : MSBase
@property(nonatomic) NSUInteger type, modifierFlags; @property(nonatomic) NSInteger buttonNumber, clickCount;
@property(nonatomic) CGPoint locationInWindow; @property(nonatomic) unsigned short keyCode;
@property(nonatomic) CGFloat scrollingDeltaX, scrollingDeltaY, deltaX, deltaY; @property(nonatomic) BOOL hasPreciseScrollingDeltas, isARepeat;
@property(nonatomic) NSTimeInterval timestamp; @property(nonatomic, copy) NSString *characters, *charactersIgnoringModifiers;
@property(nonatomic, weak) id window; @property(nonatomic) BOOL msTyped;   /* from the ⌨ keyboard: passes controller-only mode */
+ (CGPoint)mouseLocation;
+ (id)addLocalMonitorForEventsMatchingMask:(unsigned long long)mask handler:(NSEvent *(^)(NSEvent *))h;
+ (void)removeMonitor:(id)m;
+ (void)setMouseCoalescingEnabled:(BOOL)b;
@end

@interface MSMonitor : NSObject @property unsigned long long mask; @property(copy) NSEvent *(^handler)(NSEvent *); @end
@implementation MSMonitor @end
static NSMutableArray *g_monitors;

@implementation NSEvent
+ (CGPoint)mouseLocation { return g_mouse; }
+ (id)addLocalMonitorForEventsMatchingMask:(unsigned long long)mask handler:(NSEvent *(^)(NSEvent *))h {
    static dispatch_once_t o; dispatch_once(&o, ^{ g_monitors = [NSMutableArray array]; });
    MSMonitor *m = [MSMonitor new]; m.mask = mask; m.handler = h; @synchronized (g_monitors) { [g_monitors addObject:m]; } return m; }
+ (void)removeMonitor:(id)m { @synchronized (g_monitors) { [g_monitors removeObject:m]; } }
+ (void)setMouseCoalescingEnabled:(BOOL)b {}
@end

/* GCKeyCode (USB HID usage) -> macOS virtual key code */
static NSDictionary *MSKeyMap(void) {   /* GCKeyCode (USB HID usage) -> macOS virtual key code; built at runtime (GCKeyCode* are not compile-time constants) */
    static NSDictionary *m; static dispatch_once_t o;
    dispatch_once(&o, ^{ m = @{
 @((NSInteger)GCKeyCodeKeyA): @0,
 @((NSInteger)GCKeyCodeKeyS): @1,
 @((NSInteger)GCKeyCodeKeyD): @2,
 @((NSInteger)GCKeyCodeKeyF): @3,
 @((NSInteger)GCKeyCodeKeyH): @4,
 @((NSInteger)GCKeyCodeKeyG): @5,
 @((NSInteger)GCKeyCodeKeyZ): @6,
 @((NSInteger)GCKeyCodeKeyX): @7,
 @((NSInteger)GCKeyCodeKeyC): @8,
 @((NSInteger)GCKeyCodeKeyV): @9,
 @((NSInteger)GCKeyCodeKeyB): @11,
 @((NSInteger)GCKeyCodeKeyQ): @12,
 @((NSInteger)GCKeyCodeKeyW): @13,
 @((NSInteger)GCKeyCodeKeyE): @14,
 @((NSInteger)GCKeyCodeKeyR): @15,
 @((NSInteger)GCKeyCodeKeyY): @16,
 @((NSInteger)GCKeyCodeKeyT): @17,
 @((NSInteger)GCKeyCodeOne): @18,
 @((NSInteger)GCKeyCodeTwo): @19,
 @((NSInteger)GCKeyCodeThree): @20,
 @((NSInteger)GCKeyCodeFour): @21,
 @((NSInteger)GCKeyCodeSix): @22,
 @((NSInteger)GCKeyCodeFive): @23,
 @((NSInteger)GCKeyCodeEqualSign): @24,
 @((NSInteger)GCKeyCodeNine): @25,
 @((NSInteger)GCKeyCodeSeven): @26,
 @((NSInteger)GCKeyCodeHyphen): @27,
 @((NSInteger)GCKeyCodeEight): @28,
 @((NSInteger)GCKeyCodeZero): @29,
 @((NSInteger)GCKeyCodeCloseBracket): @30,
 @((NSInteger)GCKeyCodeKeyO): @31,
 @((NSInteger)GCKeyCodeKeyU): @32,
 @((NSInteger)GCKeyCodeOpenBracket): @33,
 @((NSInteger)GCKeyCodeKeyI): @34,
 @((NSInteger)GCKeyCodeKeyP): @35,
 @((NSInteger)GCKeyCodeReturnOrEnter): @36,
 @((NSInteger)GCKeyCodeKeyL): @37,
 @((NSInteger)GCKeyCodeKeyJ): @38,
 @((NSInteger)GCKeyCodeQuote): @39,
 @((NSInteger)GCKeyCodeKeyK): @40,
 @((NSInteger)GCKeyCodeSemicolon): @41,
 @((NSInteger)GCKeyCodeBackslash): @42,
 @((NSInteger)GCKeyCodeComma): @43,
 @((NSInteger)GCKeyCodeSlash): @44,
 @((NSInteger)GCKeyCodeKeyN): @45,
 @((NSInteger)GCKeyCodeKeyM): @46,
 @((NSInteger)GCKeyCodePeriod): @47,
 @((NSInteger)GCKeyCodeTab): @48,
 @((NSInteger)GCKeyCodeSpacebar): @49,
 @((NSInteger)GCKeyCodeGraveAccentAndTilde): @50,
 @((NSInteger)GCKeyCodeDeleteOrBackspace): @51,
 @((NSInteger)GCKeyCodeEscape): @53,
 @((NSInteger)GCKeyCodeRightGUI): @54,
 @((NSInteger)GCKeyCodeLeftGUI): @55,
 @((NSInteger)GCKeyCodeLeftShift): @56,
 @((NSInteger)GCKeyCodeCapsLock): @57,
 @((NSInteger)GCKeyCodeLeftAlt): @58,
 @((NSInteger)GCKeyCodeLeftControl): @59,
 @((NSInteger)GCKeyCodeRightShift): @60,
 @((NSInteger)GCKeyCodeRightAlt): @61,
 @((NSInteger)GCKeyCodeRightControl): @62,
 @((NSInteger)GCKeyCodeF5): @96,
 @((NSInteger)GCKeyCodeF6): @97,
 @((NSInteger)GCKeyCodeF7): @98,
 @((NSInteger)GCKeyCodeF3): @99,
 @((NSInteger)GCKeyCodeF8): @100,
 @((NSInteger)GCKeyCodeF9): @101,
 @((NSInteger)GCKeyCodeF11): @103,
 @((NSInteger)GCKeyCodeF10): @109,
 @((NSInteger)GCKeyCodeF12): @111,
 @((NSInteger)GCKeyCodeHome): @115,
 @((NSInteger)GCKeyCodePageUp): @116,
 @((NSInteger)GCKeyCodeDeleteForward): @117,
 @((NSInteger)GCKeyCodeF4): @118,
 @((NSInteger)GCKeyCodeEnd): @119,
 @((NSInteger)GCKeyCodeF2): @120,
 @((NSInteger)GCKeyCodePageDown): @121,
 @((NSInteger)GCKeyCodeF1): @122,
 @((NSInteger)GCKeyCodeLeftArrow): @123,
 @((NSInteger)GCKeyCodeRightArrow): @124,
 @((NSInteger)GCKeyCodeDownArrow): @125,
 @((NSInteger)GCKeyCodeUpArrow): @126,
 @((NSInteger)GCKeyCodeKeypadEnter): @76,
 @((NSInteger)GCKeyCodeKeypadPeriod): @65,
 @((NSInteger)GCKeyCodeKeypadAsterisk): @67,
 @((NSInteger)GCKeyCodeKeypadPlus): @69,
 @((NSInteger)GCKeyCodeKeypadHyphen): @78,
 @((NSInteger)GCKeyCodeKeypadSlash): @75,
 @((NSInteger)GCKeyCodeKeypad0): @82,
 @((NSInteger)GCKeyCodeKeypad1): @83,
 @((NSInteger)GCKeyCodeKeypad2): @84,
 @((NSInteger)GCKeyCodeKeypad3): @85,
 @((NSInteger)GCKeyCodeKeypad4): @86,
 @((NSInteger)GCKeyCodeKeypad5): @87,
 @((NSInteger)GCKeyCodeKeypad6): @88,
 @((NSInteger)GCKeyCodeKeypad7): @89,
 @((NSInteger)GCKeyCodeKeypad8): @91,
 @((NSInteger)GCKeyCodeKeypad9): @92,
 /* ISO keyboards (most of Europe): the extra key left of Z, and # next to Enter (a Mac reads that one as \) */
 @((NSInteger)GCKeyCodeNonUSBackslash): @10,
 @((NSInteger)GCKeyCodeNonUSPound): @42,
 @((NSInteger)GCKeyCodeKeypadEqualSign): @81,
 @((NSInteger)GCKeyCodeKeypadNumLock): @71,
 @((NSInteger)GCKeyCodeInsert): @114,
 @((NSInteger)GCKeyCodeApplication): @110,
 /* PC keys a Mac keyboard names F13-F15 */
 @((NSInteger)GCKeyCodePrintScreen): @105,
 @((NSInteger)GCKeyCodeScrollLock): @107,
 @((NSInteger)GCKeyCodePause): @113,
 @((NSInteger)GCKeyCodeF13): @105,
 @((NSInteger)GCKeyCodeF14): @107,
 @((NSInteger)GCKeyCodeF15): @113,
 @((NSInteger)GCKeyCodeF16): @106,
 @((NSInteger)GCKeyCodeF17): @64,
 @((NSInteger)GCKeyCodeF18): @79,
 @((NSInteger)GCKeyCodeF19): @80,
 @((NSInteger)GCKeyCodeF20): @90,
 /* Japanese keyboards */
 @((NSInteger)GCKeyCodeInternational1): @94,
 @((NSInteger)GCKeyCodeInternational3): @93,
 @((NSInteger)GCKeyCodeLANG1): @104,
 @((NSInteger)GCKeyCodeLANG2): @102
    }; });
    return m;
}
static NSUInteger MSFlagForMac(unsigned short k) {
    switch (k) { case 56: case 60: return MSFlagShift; case 59: case 62: return MSFlagCtrl; case 58: case 61: return MSFlagOpt;
                 case 55: case 54: return MSFlagCmd; case 57: return MSFlagCaps; default: return 0; }
}

/* ---------------------------------------------------------------- forward decls */
@class NSWindow, NSView;
@interface NSApplication : MSBase
@property(nonatomic, strong) id delegate;
@property(nonatomic) NSUInteger presentationOptions;
@property(nonatomic, readonly) BOOL isActive, isHidden, isRunning;
@property(nonatomic, strong) NSMutableArray *windows;
@property(nonatomic, weak) NSWindow *keyWindow, *mainWindow;
@property(nonatomic, strong) id mainMenu;
+ (NSApplication *)sharedApplication;
- (void)run; - (void)sendEvent:(NSEvent *)e; - (void)msBecomeActive:(BOOL)a;
@end

static void MSDispatch(NSEvent *e);
static BOOL g_activePending;
static _Atomic int g_galaxyFailures;

/* ---------------------------------------------------------------- NSTrackingArea / NSCursor / NSImage / NSMenu / NSWorkspace */
@interface NSTrackingArea : MSBase
- (instancetype)initWithRect:(CGRect)r options:(NSUInteger)o owner:(id)owner userInfo:(NSDictionary *)u; @end
@implementation NSTrackingArea - (instancetype)initWithRect:(CGRect)r options:(NSUInteger)o owner:(id)owner userInfo:(NSDictionary *)u { return [super init]; } @end

@interface NSCursor : MSBase @end
@implementation NSCursor
+ (NSCursor *)arrowCursor { static NSCursor *c; static dispatch_once_t o; dispatch_once(&o, ^{ c = [NSCursor new]; }); return c; }
+ (NSCursor *)currentCursor { return [self arrowCursor]; }
+ (NSCursor *)pointingHandCursor { return [self arrowCursor]; } + (NSCursor *)IBeamCursor { return [self arrowCursor]; }
+ (void)hide   { if (!g_cursorHidden) { static int n; if (n++ < 20) MSLogf(@"cursor hidden (gameplay?)"); } g_cursorHidden = YES; }
+ (void)unhide { if (g_cursorHidden) { static int n; if (n++ < 20) MSLogf(@"cursor shown"); } g_cursorHidden = NO; }
+ (void)setHiddenUntilMouseMoves:(BOOL)b {}
- (void)set {} - (void)push {} + (void)pop {}
@end

@interface NSImage : MSBase
@property(nonatomic) CGSize size;
- (instancetype)initWithSize:(CGSize)s; - (instancetype)initWithCGImage:(CGImageRef)i size:(CGSize)s; @end
@implementation NSImage
- (instancetype)initWithSize:(CGSize)s { self = [super init]; _size = s; return self; }
- (instancetype)initWithCGImage:(CGImageRef)i size:(CGSize)s { self = [super init]; _size = s; return self; }
- (void)lockFocus {} - (void)unlockFocus {}
@end

@interface NSMenu : MSBase @end
@implementation NSMenu + (void)setMenuBarVisible:(BOOL)v {} + (BOOL)menuBarVisible { return NO; } @end

@interface NSWorkspace : MSBase + (NSWorkspace *)sharedWorkspace; - (BOOL)openURL:(NSURL *)u; @end
@implementation NSWorkspace
+ (NSWorkspace *)sharedWorkspace { static NSWorkspace *w; static dispatch_once_t o; dispatch_once(&o, ^{ w = [NSWorkspace new]; }); return w; }
- (BOOL)openURL:(NSURL *)u { MSMainAsync(^{ [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil]; }); return YES; }
@end

/* ---------------------------------------------------------------- UIKit side: host view + root VC */
@interface MSHostView : UIView <UIPointerInteractionDelegate, UIGestureRecognizerDelegate>
@property(nonatomic, weak) NSView *owner;
- (void)msClick:(CGPoint)p right:(BOOL)r;
- (void)msScrollBy:(CGPoint)d at:(CGPoint)p;
- (void)msMouseDelta:(CGPoint)d;
- (NSEvent *)msEvent:(NSUInteger)type at:(CGPoint)p;
- (void)msButton:(BOOL)down right:(BOOL)r at:(CGPoint)p;
- (void)msTouches:(NSSet<UITouch *> *)ts phase:(int)ph event:(UIEvent *)ev;
@end
static _Atomic int g_gcmCount;                   /* GameController mice that are really in use (see MSAttachMouse) */
static _Atomic int g_gcmAttached;                /* GameController mice attached at all (AssistiveTouch's virtual one too) */
static UIPointerInteraction *g_pointerIx;        /* the game view's: asked again (invalidate) when the pointer should show / hide */
@interface MSRootVC : UIViewController @end
@implementation MSRootVC
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)prefersPointerLocked { return g_pointerLocked || g_gcmAttached > 0; }   /* a locked pointer is what makes iOS send raw mouse motion */
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return MSAllowedOrientations(); }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; if (g_gameWin) MSMainAsync(^{ MSTVRoute(); }); }
- (void)viewSafeAreaInsetsDidChange { [super viewSafeAreaInsetsDidChange]; if (g_gameWin) MSMainAsync(^{ MSTVRoute(); }); }
@end
/* Inside LiveContainer the scene's key window belongs to LiveContainer, and UIKit asks ITS root view controller whether
   the pointer is locked (and about the home indicator / screen-edge gestures) - never CyPort's MSRootVC. So the mouse
   stayed a pointer that stops at the screen edges: no 360-degree turns, and the game's cursor drifted from the real one
   (issue #37, DerickCreations' PointerLockFix tweak showed where). In LiveContainer, a window's root view controller that
   isn't CyPort's answers these with the game window's MSRootVC, and UIKit is asked again when the game window appears
   (0.5, 1.5 and 4 s later - LiveContainer's window can become key after ours) and whenever the lock changes. */
static UIWindow *g_tvWin;                         /* the TV / external screen window (defined with the TV code) */
static __weak UIViewController *g_gameRootVC;
static IMP g_oPrefLocked, g_oPrefHome, g_oPrefEdges;
static UIViewController *MSLCAnswerer(UIViewController *vc) {
    UIViewController *g = g_gameRootVC;
    if (!g || vc == g || [vc isKindOfClass:MSRootVC.class] || !g.viewIfLoaded.window) return nil;
    UIWindow *w = vc.viewIfLoaded.window;
    return w && w.rootViewController == vc ? g : nil;
}
static BOOL ms_lcPrefLocked(UIViewController *self, SEL c) { UIViewController *g = MSLCAnswerer(self); return g ? g.prefersPointerLocked : ((BOOL (*)(id, SEL))g_oPrefLocked)(self, c); }
static BOOL ms_lcPrefHome(UIViewController *self, SEL c) { UIViewController *g = MSLCAnswerer(self); return g ? YES : ((BOOL (*)(id, SEL))g_oPrefHome)(self, c); }
static UIRectEdge ms_lcPrefEdges(UIViewController *self, SEL c) { UIViewController *g = MSLCAnswerer(self); return g ? UIRectEdgeAll : ((UIRectEdge (*)(id, SEL))g_oPrefEdges)(self, c); }
static void MSPointerLockAskAgain(void) {                     /* main thread */
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            UIViewController *r = w.rootViewController; if (!r) continue;
            [r setNeedsUpdateOfPrefersPointerLocked];
            if (g_oPrefLocked) { [r setNeedsUpdateOfHomeIndicatorAutoHidden]; [r setNeedsUpdateOfScreenEdgesDeferringSystemGestures]; }
        }
    }
}
static void MSLCPointerLockInstall(void) {
    static BOOL done; if (done) return; done = YES;
    if (!MSIsLiveContainer() || [MSConfig()[@"LCPointerLock"] isEqual:@NO]) return;
    Class vc = UIViewController.class;
    g_oPrefLocked = method_setImplementation(class_getInstanceMethod(vc, @selector(prefersPointerLocked)), (IMP)ms_lcPrefLocked);
    g_oPrefHome = method_setImplementation(class_getInstanceMethod(vc, @selector(prefersHomeIndicatorAutoHidden)), (IMP)ms_lcPrefHome);
    g_oPrefEdges = method_setImplementation(class_getInstanceMethod(vc, @selector(preferredScreenEdgesDeferringSystemGestures)), (IMP)ms_lcPrefEdges);
    MSLogf(@"LiveContainer: pointer lock, home indicator and edge gestures answered by the game window");
}
@implementation MSRootVC (Appear)
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.view.window == g_tvWin) return;
    g_gameRootVC = self; MSLCPointerLockInstall();
    for (NSNumber *t in @[ @0.0, @0.5, @1.5, @4.0 ])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ MSPointerLockAskAgain(); [g_pointerIx invalidate]; });
}
@end
void MacShimLogC(const char *what, const char *detail) { MSLogf(@"%s: %s", what, detail); }   /* for MacShimC.c */
void MacShimSetPointerLocked(int locked) {
    if ((locked != 0) != g_pointerLocked) { static int n; if (n++ < 20) MSLogf(@"pointer %@", locked ? @"locked (gameplay)" : @"unlocked"); }
    g_pointerLocked = locked != 0;
    MSMainAsync(^{
        for (id w in [(NSApplication *)NSApp windows]) {
            UIWindow *uw = [w valueForKey:@"uiWindow"]; [uw.rootViewController setNeedsUpdateOfPrefersPointerLocked];
        }
        if (g_oPrefLocked) MSPointerLockAskAgain();
        [g_pointerIx invalidate];
    });
}

/* ---------------------------------------------------------------- NSView (plain object that owns a UIView) */
@interface NSView : NSResponder
@property(nonatomic) CGRect frame; @property(nonatomic, readonly) CGRect bounds;
@property(nonatomic, weak) NSWindow *window; @property(nonatomic, weak) NSView *superview; @property(nonatomic, strong) NSMutableArray *subviews;
@property(nonatomic) BOOL wantsLayer, hidden; @property(nonatomic, strong) CALayer *layer; @property(nonatomic, strong) NSMutableArray *trackingAreas;
@property(nonatomic, strong, readonly) MSHostView *host;
- (instancetype)initWithFrame:(CGRect)f;
- (void)msLayoutFromHost;
@end

static CGPoint MSToCocoa(CGPoint p, UIView *v) { double k = MSAKScale(); return CGPointMake(p.x * k, (v.bounds.size.height - p.y) * k); }

/* The game's mouse gate: GameView's mouseDown:/mouseMoved:/scrollWheel: drop every event unless a byte in the engine's
 * global input state (0x10853fac0 + 0x39, getter 0x102e2c184) is set. On a Mac it is set once a real mouse is in use;
 * nothing on the phone sets it, so touches never moved the cursor. The shim sets it whenever a touch acts as the mouse. */
/* The game's own Mach-O. A one-version app runs the game as its executable; the several-versions app (Games/<version>/
   in the bundle) runs a small starter and loads the game as CyberpunkGame.dylib (MacShimMain sets g_gameHeader). */
static const struct mach_header *g_gameHeader; static NSString *g_gameDir;
static const struct mach_header *MSGameHeader(void) {
    if (g_gameHeader) return g_gameHeader;
    for (uint32_t k = 0; k < _dyld_image_count(); k++) { const struct mach_header *x = _dyld_get_image_header(k); if (x && x->filetype == MH_EXECUTE) return x; }
    return NULL;
}
static intptr_t MSGameSlide(void) {
    const struct mach_header *h = MSGameHeader();
    for (uint32_t k = 0; k < _dyld_image_count(); k++) if (_dyld_get_image_header(k) == h) return _dyld_get_image_vmaddr_slide(k);
    return 0;
}
static intptr_t MSExeSlide(void) {                 /* cached per game image (the starter's own image doesn't count) */
    static const struct mach_header *for_; static intptr_t s;
    const struct mach_header *h = MSGameHeader();
    if (h != for_) { s = MSGameSlide(); for_ = h; }
    return s;
}
/* Addresses inside one exact game program (they move with every game version). build.sh stores the original
 * executable's md5 in Info.plist (CyPortGameExe); an unknown game program gets 0 for each, and the code that needs one
 * stays off (logged) instead of writing into the wrong place. */
typedef struct {
    const char *exeMD5, *name;
    uint64_t mouseGate, playerInputs, freeEntry, medOwns;
    /* Per-version REDengine 4 read-only addresses for automatic Car / Weapon-in-hand HUD & Auto-ADS */
    uint64_t gameEngine, playerSysCls, mountFacCls, transSysCls, weaponCls;
    uint32_t frameworkOff, psMainOff, getItemInSlotVOff;
    uint64_t mountArrAlloc;   /* allocator vtable an empty DynArray<MountingInfo> starts with (MountingFacility wrapper's local) */
} MSGameAddrs;
static const MSGameAddrs kMSGames[] = {
    { "97345cfb45e7e5a03c5ca8d7adb1733f", "2.31a (GOG Mac)", 0x10853faf9, 0x10853fac0, 0x100012cac, 0x10000f434,
      0x1090f2f60, 0x10750dc40, 0x1088cf1f0, 0x108931bb8, 0x108a42418, 0x338, 0x604c0, 0x428, 0x107206548 },
    /* 2.5: the input state is a function-local static now (getter 0x10190339c, built on first use; gate getter
       0x101903ecc = ldrb [x0,#0x39] as before). Free hook not ported (Quarantine is an opt-in debug aid). */
    { "02276ae5fd350073a0dd7babf0839145", "2.5 (GOG Mac)", 0x108601f91, 0x108601f58, 0, 0,
      0x109a2a658, 0x1084be290, 0x1087a2080, 0x10880d218, 0x108926638, 0x378, 0x60580, 0x430, 0x107beb540 },
    /* 2.51: same input-state getter / gate accessor pair (0x103befa6c, 0x103bf059c - 0xb30 apart, as in 2.5) */
    { "fa166be42ed493e6731425d91a975aa6", "2.51 (GOG Mac)", 0x109117cd1, 0x109117c98, 0, 0,
      0x109c4ec10, 0x109269980, 0x1093b99b0, 0x109425888, 0x10953df68, 0x378, 0x60580, 0x430, 0x107b94d88 },
};
static BOOL MSIsMultiGame(void) {                         /* Games/<version>/ in the bundle: the starter picks one */
    static int m = -1;
    if (m < 0) m = [NSFileManager.defaultManager fileExistsAtPath:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Games"]];
    return m;
}
static const MSGameAddrs *MSGame(void) {
    static const MSGameAddrs *g; static BOOL done;
    static const MSGameAddrs pending = { "", "not loaded yet" };
    if (done) return g;
    if (MSIsMultiGame() && !g_gameDir) return &pending;      /* the starter hasn't picked the game yet: nothing to touch */
    done = YES;
    NSString *md5 = g_gameDir ? [NSDictionary dictionaryWithContentsOfFile:[g_gameDir stringByAppendingPathComponent:@"game.plist"]][@"CyPortGameExe"] : nil;
    if (!md5) md5 = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CyPortGameExe"];
    for (size_t i = 0; i < sizeof kMSGames / sizeof *kMSGames; i++) if ([md5 isEqualToString:@(kMSGames[i].exeMD5)]) g = &kMSGames[i];
    if (!g) {
        /* Steam 2.5.0 (Mac): recognised by its mouse-gate getter at 0x103091cf0 (ldrb [0x109cd3458] & ldrb [0x109cd3459];
           found by AltDoug, PR #9), since its md5 isn't known here. Player inputs not known -> the 8 s wait fallback. */
        static const uint32_t steam250[] = { 0xd0036208, 0x39516108, 0xd0036209, 0x39516529, 0x0a090108, 0x12000100, 0xd65f03c0 };
        static const MSGameAddrs steam = { "", "2.5.0 (Steam Mac)", 0x109cd3459, 0, 0, 0 };
        const void *at = (const void *)(0x103091cf0ULL + MSGameSlide()); Dl_info di;
        if (dladdr(at, &di) && di.dli_fbase == (void *)MSGameHeader() && !memcmp(at, steam250, sizeof steam250)) g = &steam;
    }
    if (!g && !md5) g = &kMSGames[0];                        /* built before the key existed: that was always 2.31a */
    static const MSGameAddrs none = { "", "unknown" };
    if (!g) g = &none;
    MSLogf(@"game program: %s%@", g->name, g == &none ? [NSString stringWithFormat:@" (md5 %@) - mouse gate, controller-ready check and free hook are off", md5] : @"");
    return g;
}
#define MS_MOUSE_GATE (MSGame()->mouseGate)
static int MSMouseGate(void) { return MS_MOUSE_GATE ? *(volatile uint8_t *)(MS_MOUSE_GATE + MSExeSlide()) : 1; }
static BOOL MSPadOnly(void);
static void MSOpenMouseGate(void) {
    if (MSPadOnly() || !MS_MOUSE_GATE) return;
    volatile uint8_t *g = (volatile uint8_t *)(MS_MOUSE_GATE + MSExeSlide());
    if (!*g) { *g = 1; static int n; if (n++ < 5) MSLogf(@"mouse gate opened (touch = mouse)"); }
}
static _Atomic long long g_gcmMoves, g_gcmHovers; static _Atomic double g_gcmLastMoveAt;
static CGPoint g_gcmCursor; static BOOL g_gcmCursorSet;  /* where menu mouse events point (view points) */
static void MSGCMouseMove(MSHostView *h, CGPoint d);
static CGPoint MSGCMouseAt(MSHostView *h);
static CGPoint g_gcmPending; static BOOL g_gcmLeft, g_gcmRight;
static __weak MSHostView *g_hostView;           /* the game's view, for the AutoKeys test aid */
/* camera swipe -> mouse look. Touches come in bursts (whenever the game's loop lets the run loop turn), so sending
   them as they arrive gave the camera uneven steps (jitter). The pad adds all finger movement (coalesced touches,
   full touch rate) here; the game's event poll hands it over once per frame, smoothed: a share of what's pending
   goes out each frame and the rest follows, so no movement is lost. LookSmooth (0-0.9, default 0.35) = how much
   is held back per frame. */
static CGPoint g_lookPending; static os_unfair_lock g_lookLock = OS_UNFAIR_LOCK_INIT;
static int g_lookStick = -1;                          /* 1: swipe drives the right stick, 0: mouse look */
static double g_lookFingerAt;                         /* last time the look finger moved */
/* Camera on the touch pad: 2 = floating right stick (default, like DK Bananza / Mario Kart World: centred where the
   thumb lands, dragged along past its edge, the tilt is the camera speed - the same at any frame rate), 1 = swipe
   (finger speed -> right stick), 0 = mouse look. Start screen "Camera" (CyPortLookMode), plist LookMode
   stick / swipe / mouse overrides. */
static int MSLookMode(void) {
    static int m = -1; if (m >= 0) return m;
    id v = MSConfig()[@"LookMode"];
    if ([v isEqual:@"mouse"] || [v isEqual:@"drag"]) m = 0; else if ([v isEqual:@"swipe"]) m = 1; else if ([v isEqual:@"stick"]) m = 2;
    else m = 0;                      /* the start screen has no camera choice any more: drag (the right stick switch is separate) */
    g_lookStick = m != 0;
    MSLogf(@"touch pad: camera = %@", m == 2 ? @"floating right stick" : m == 1 ? @"swipe" : @"drag (mouse look, resampled)");
    return m;
}
/* at app start (before the start screen reads it): Drag became the default camera, once; Swipe (finger speed -> right
   stick) is folded into Drag - the game caps a stick's turn speed, so its sensitivity stopped mattering past a point */
__attribute__((constructor)) static void MSLookDragDefault(void) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    if (![u boolForKey:@"CyPortLookDragDefault"]) { [u setInteger:0 forKey:@"CyPortLookMode"]; [u setBool:YES forKey:@"CyPortLookDragDefault"]; }
    if ([u integerForKey:@"CyPortLookMode"] == 1) [u setInteger:0 forKey:@"CyPortLookMode"];   /* Swipe is gone from the start screen: Drag */
}
static void MSLookFlushStick(double dt);
static void MSPadFlushCoalesced(void);
static void MSGCMouseFlush(void);
static double MSLookSensitivity(void);
static void MSLookAdd(CGPoint d) { os_unfair_lock_lock(&g_lookLock); g_lookPending.x += d.x; g_lookPending.y += d.y; os_unfair_lock_unlock(&g_lookLock); }
/* Drag camera (Touch camera "Drag", mouse look): the finger moves the camera like a mouse, as in other mobile shooters.
   Touches come at 120 Hz in bursts and the game's frames at 30-60 Hz, never lined up, so handing over "what arrived
   since the last frame" gave uneven steps - 2 samples one frame, 4 the next: the jank. Instead every touch sample is
   kept with its own timestamp, and each game frame gets the finger's path up to a moment a few ms back (LookResampleMs,
   default 8), interpolated between samples: equal time, equal share of the movement, nothing lost or added. */
/* mouse units per finger point for the Drag camera: LookMouseScale (2) at the default Look sensitivity (1.5), in proportion
   to the slider - read again at most every 0.5 s, so a change on the start screen always counts (it used to be read once) */
static double MSLookSensitivity(void);
static double MSDragScale(void) {
    static double k, at; double now = CACurrentMediaTime();
    if (!k || now - at > 0.5) { k = MSCfgD(@"LookMouseScale", 2.0) * MSLookSensitivity() / 1.5; at = now; }
    return k;
}
typedef struct { double t, x, y; } MSLookSamp;
static MSLookSamp g_lsBuf[256]; static int g_lsN; static double g_lsX, g_lsY, g_lsSentX, g_lsSentY;
static void MSLookSampleAt(double t, CGPoint d) {                 /* any thread; d already scaled */
    os_unfair_lock_lock(&g_lookLock);
    g_lsX += d.x; g_lsY += d.y;
    if (g_lsN == 256) { memmove(g_lsBuf, g_lsBuf + 128, 128 * sizeof *g_lsBuf); g_lsN = 128; }
    if (g_lsN && t <= g_lsBuf[g_lsN - 1].t) t = g_lsBuf[g_lsN - 1].t + 1e-6;
    g_lsBuf[g_lsN++] = (MSLookSamp){ t, g_lsX, g_lsY };
    os_unfair_lock_unlock(&g_lookLock);
}
static CGPoint MSLookResampled(double now) {                      /* game thread, once per frame: the movement to send */
    static double lat = -1; if (lat < 0) { lat = MSCfgD(@"LookResampleMs", 8) / 1000.0; if (lat < 0) lat = 0; if (lat > 0.05) lat = 0.05; }
    double T = now - lat, x, y;
    os_unfair_lock_lock(&g_lookLock);
    if (!g_lsN) { os_unfair_lock_unlock(&g_lookLock); return CGPointZero; }
    MSLookSamp *b = g_lsBuf; int n = g_lsN;
    if (T >= b[n - 1].t) { x = b[n - 1].x; y = b[n - 1].y; }
    else if (T <= b[0].t) { x = g_lsSentX; y = g_lsSentY; }
    else {
        int i = n - 2; while (i > 0 && b[i].t > T) i--;
        double f = (T - b[i].t) / (b[i + 1].t - b[i].t);
        x = b[i].x + (b[i + 1].x - b[i].x) * f; y = b[i].y + (b[i + 1].y - b[i].y) * f;
        if (i > 0) { memmove(b, b + i, (n - i) * sizeof *b); g_lsN = n - i; }   /* keep one sample before T */
    }
    CGPoint d = CGPointMake(x - g_lsSentX, y - g_lsSentY); g_lsSentX = x; g_lsSentY = y;
    os_unfair_lock_unlock(&g_lookLock);
    return d;
}

/* a touch's position on the game's view. A touch on another screen (the phone while the picture is on a TV) maps
   by position: the whole phone screen covers the whole picture. */
static CGPoint MSTouchIn(UITouch *t, UIView *host) {
    UIView *v = t.view;
    if (!v || !host || v.window.screen == host.window.screen) return [t locationInView:host];
    CGPoint p = [t locationInView:v]; CGSize s = v.bounds.size, h = host.bounds.size;
    if (s.width < 1 || s.height < 1) return p;
    CGRect r;     /* the phone shows the picture too: a touch maps onto where the picture is drawn */
    if (MSMirrorFit(v, &r)) return CGPointMake(fmin(fmax((p.x - r.origin.x) / r.size.width, 0), 1) * h.width,
                                               fmin(fmax((p.y - r.origin.y) / r.size.height, 0), 1) * h.height);
    return CGPointMake(p.x / s.width * h.width, p.y / s.height * h.height);
}
/* ================================================================ CET overlay: begin
 * Cyber Engine Tweaks (a RED4ext plugin, CyPort-red4ext/cet, branch ios-overlay) draws its ImGui overlay (console, mod
 * windows) into a transparent CAMetalLayer of its own, over the game's picture. It finds these four functions with dlsym:
 *   MSRegisterOverlayLayer(layer)   the shim puts CET's CAMetalLayer over the game view, keeps it the view's size, and
 *                                   leaves it out of frame pacing, low latency, the frame counters and the TV mirror
 *                                   (ms_nextDrawable and the present hooks). NULL takes it away again. Returns 1.
 *   MSOverlaySetToggleHandler(fn)   the touch pad gets a "CET" button; a tap calls fn on the main thread (CET opens or
 *                                   closes its overlay). With a controller or mouse connected (pad hidden) the button
 *                                   stays on screen alone. NULL removes the button.
 *   MSOverlaySetCapture(on)         overlay open: the touch pad hides (only "CET" and the keyboard button stay), so every
 *                                   finger reaches the game view and becomes mouse events (tap = click, drag = scroll,
 *                                   hold then drag = mouse drag, two-finger tap = right click); keyboard and mouse
 *                                   events also pass controller-only mode. CET takes them in its NSEvent local monitor
 *                                   and keeps them from the game.
 *   MSOverlayShowKeyboard(show)     opens / closes the iPhone keyboard (the pad's keyboard button does the same).
 * All four may be called from any thread. */
static __weak UIView *g_ovKeyInput;                 /* the pad's MSKeyInput */
static BOOL MSIsOverlayDrawable(id d) {
    CAMetalLayer *l = g_overlayLayer;
    return l && d && [d respondsToSelector:@selector(layer)] && [(id<CAMetalDrawable>)d layer] == l;
}
static void MSOverlayAttach(void) {                 /* main thread: over the game's layer, the size of the game view */
    CAMetalLayer *l = g_overlayLayer; UIView *h = (UIView *)g_hostView; if (!l || !h) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    if (l.superlayer != h.layer) { [l removeFromSuperlayer]; [h.layer addSublayer:l]; MSLogf(@"CET overlay: layer on the game view (%.0fx%.0f pt)", h.bounds.size.width, h.bounds.size.height); }
    l.zPosition = 1000; l.frame = h.bounds;
    [CATransaction commit];
}
__attribute__((visibility("default"))) int MSRegisterOverlayLayer(void *layer) {
    CAMetalLayer *l = (__bridge CAMetalLayer *)layer, *old = g_overlayLayer;
    g_overlayLayer = l;                              /* exempt from pacing before its first nextDrawable */
    dispatch_block_t b = ^{ if (old && old != l) [old removeFromSuperlayer]; MSOverlayAttach(); };
    if (NSThread.isMainThread) b(); else MSMainAsync(b);
    return 1;
}
__attribute__((visibility("default"))) void MSOverlaySetToggleHandler(void (*fn)(void)) {
    g_ovToggle = fn; MSLogf(@"CET overlay: touch button %@", fn ? @"on" : @"off");
}
__attribute__((visibility("default"))) void MSOverlaySetCapture(int on) {
    if (g_ovCapture == (on != 0)) return;
    g_ovCapture = on != 0; MSLogf(@"CET overlay: %@", on ? @"open - touches, mouse and keys go to it" : @"closed");
}
__attribute__((visibility("default"))) void MSOverlayShowKeyboard(int show) {
    MSMainAsync(^{ UIView *k = g_ovKeyInput; if (!k) return; if (show) [k becomeFirstResponder]; else [k resignFirstResponder]; });
}
/* ================================================================ CET overlay: end */
@implementation MSHostView
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f]; if (!self) return nil;
    g_hostView = self;
    self.multipleTouchEnabled = YES; self.backgroundColor = UIColor.blackColor; self.opaque = YES;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    g_pointerIx = [[UIPointerInteraction alloc] initWithDelegate:self]; [self addInteraction:g_pointerIx];
    UIHoverGestureRecognizer *hv = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(msHover:)]; [self addGestureRecognizer:hv];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(msScroll:)];
    pan.allowedScrollTypesMask = UIScrollTypeMaskAll; pan.allowedTouchTypes = @[]; pan.minimumNumberOfTouches = 0; [self addGestureRecognizer:pan];
    return self;
}
- (void)layoutSubviews { [super layoutSubviews]; [self.owner msLayoutFromHost]; MSOverlayAttach(); /* CET overlay */ }
/* The system pointer (iPad pointer, iPhone AssistiveTouch pointer) is hidden in gameplay and whenever a mouse is in use:
   the game draws its own cursor in menus. The game never calls [NSCursor hide], so waiting for that left the pointer up
   for good. A trackpad / mouse that only reaches UIKit (no GCMouse) keeps it in menus - it's the only cursor there. */
static BOOL MSHideSystemPointer(void) { return g_cursorHidden || g_pointerLocked || g_gcmCount > 0; }
- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)i styleForRegion:(UIPointerRegion *)r { return MSHideSystemPointer() ? [UIPointerStyle hiddenPointerStyle] : nil; }

- (NSEvent *)msEvent:(NSUInteger)type at:(CGPoint)p {
    NSEvent *e = [NSEvent new]; e.type = type; e.locationInWindow = MSToCocoa(p, self); e.modifierFlags = g_modFlags;
    e.timestamp = CACurrentMediaTime(); e.window = self.owner.window; g_mouse = e.locationInWindow; return e;
}
/* A finger on the game (menus; in gameplay the touch pad takes the screen): tap = move the cursor there, click a few
 * frames later (the game's UI only takes a click on what it already shows as hovered, and it reads input once per
 * frame); drag = scroll wheel (the user agreement must be scrolled to the end); hold still 0.35 s, then drag = mouse
 * drag (sliders); two-finger tap = right click. ScrollSpeed (default 1.5) scales the scrolling. */
static UITouch *g_fTouch; static CGPoint g_fStart, g_fLast; static int g_fMode, g_fFingers; static unsigned g_fGen; static BOOL g_fEntered;
/* a touch whose end never reached us (its view was hidden or covered mid-touch): without this check the finger it
   belonged to stayed "down" for good and every later touch was ignored - stick dead, menu taps dead */
static BOOL MSTouchGone(UITouch *t) { return !t || t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled; }
static BOOL g_realPad;                /* defined with the controller code below */
static double g_fBeganAt, g_gcmButtonAt;          /* AssistiveTouch: a mouse click also arrives as a tap - keep only the click */
static void MSAfter(double s, dispatch_block_t b) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ MSMainAsync(b); });
}
- (void)msButton:(BOOL)down right:(BOOL)r at:(CGPoint)p {
    NSEvent *e = [self msEvent:(r ? (down ? MSRDown : MSRUp) : (down ? MSLDown : MSLUp)) at:p]; e.clickCount = 1; e.buttonNumber = r; MSDispatch(e);
}
- (void)msScrollBy:(CGPoint)d at:(CGPoint)p {        /* finger movement in points: down = content moves down */
    static double speed; if (!speed) speed = MSCfgD(@"ScrollSpeed", 1.5);
    if (fabs(d.y) < 0.01) return;                    /* the game reads a scroll with no vertical part as a step down */
    NSEvent *e = [self msEvent:MSScroll at:p];
    e.scrollingDeltaX = d.x * speed; e.scrollingDeltaY = d.y * speed; e.deltaX = d.x * speed / 10; e.deltaY = d.y * speed / 10;
    e.hasPreciseScrollingDeltas = NO; MSDispatch(e);
}
- (void)msMouseDelta:(CGPoint)d {                    /* relative mouse motion (camera look), cursor stays put */
    MSOpenMouseGate();
    CGPoint c = CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2);
    NSEvent *e = [self msEvent:MSMouseMoved at:c]; e.deltaX = d.x; e.deltaY = d.y; MSDispatch(e);
}
- (void)msClick:(CGPoint)p right:(BOOL)r {
    MSDispatch([self msEvent:MSMouseMoved at:p]);
    MSAfter(0.07, ^{ [self msButton:YES right:r at:p]; MSAfter(0.07, ^{ [self msButton:NO right:r at:p]; }); });
}
/* iPhone + mouse: iOS passes a mouse on only through AssistiveTouch. The left button reaches the app either as a real
   GameController button or as a tap at AssistiveTouch's pointer (not where the game's blue cursor is) - seen both ways.
   Either one presses the left button at the blue cursor (screen centre in gameplay); when both come for one click,
   the first wins. A press is held at least 80 ms (the game reads buttons once per frame and missed shorter ones). */
static UITouch *g_atTouch; static BOOL g_atIgnore; static double g_leftDownAt; static int g_leftBy;   /* 1 = tap, 2 = GC */
static void MSLeftPress(int by, BOOL down) {
    MSHostView *h = g_hostView; if (!h) return;
    if (down) {
        if (g_leftBy) return;                              /* already down (the other source's twin) */
        g_leftBy = by; g_leftDownAt = CACurrentMediaTime(); g_gcmLeft = YES;
        MSOpenMouseGate(); MSGCMouseFlush(); [h msButton:YES right:NO at:MSGCMouseAt(h)];
        return;
    }
    if (g_leftBy != by) return;
    g_leftBy = 0;
    double held = CACurrentMediaTime() - g_leftDownAt;
    dispatch_block_t up = ^{ if (g_leftBy) return; g_gcmLeft = NO; MSHostView *hh = g_hostView; if (hh) [hh msButton:NO right:NO at:MSGCMouseAt(hh)]; };
    if (held < 0.08) MSAfter(0.08 - held, up); else up();
}
- (void)msMouseTap:(UITouch *)t phase:(int)ph {
    if (ph == 0) {
        if (g_atTouch && MSTouchGone(g_atTouch)) { g_atTouch = nil; if (!g_atIgnore) MSLeftPress(1, NO); }
        if (g_atTouch) return;
        g_atTouch = t; g_atIgnore = g_leftBy != 0;          /* the GC button got this click first */
        static int n; if (n++ < 6) MSLogf(@"mouse: tap (left click)%@", g_atIgnore ? @" - twin of a button press, ignored" : @"");
        if (!g_atIgnore) MSLeftPress(1, YES);
        return;
    }
    if (t != g_atTouch || ph == 1) return;                 /* movement comes from the mouse itself */
    g_atTouch = nil; if (!g_atIgnore) MSLeftPress(1, NO);
}
- (void)msFinger:(UITouch *)t phase:(int)ph event:(UIEvent *)ev {
    if (g_gcmCount) { [self msMouseTap:t phase:ph]; return; }
    CGPoint p = MSTouchIn(t, self);
    if (ph == 0 && g_fTouch && MSTouchGone(g_fTouch)) {           /* its end got lost: let go of it first */
        if (g_fMode == 2) [self msButton:NO right:NO at:g_fLast];
        g_fTouch = nil; g_fGen++;
    }
    /* Playing with a controller, the screen is not an input: a palm or thumb resting on it used to reach the game as
       the mouse (hold = left click = shooting, drag = scroll wheel = weapon switching) and flipped the game over to
       keyboard + mouse - prompts changed and the pad seemed to stop working. Menus still take taps.
       TouchWithController = YES brings the old behaviour back. */
    static int touchPad = -1; if (touchPad < 0) touchPad = MSCfgD(@"TouchWithController", 0) != 0;
    if (ph == 0 && g_realPad && g_pointerLocked && !touchPad && !g_ovCapture /* CET overlay */) {
        static int n; if (n++ < 3) MSLogf(@"touch: ignored in gameplay while a controller is connected");
        return;
    }
    if (ph == 0) {
        g_fBeganAt = CACurrentMediaTime();
        if (!g_ovCapture /* CET overlay: the game's mouse state stays as it is */) MSOpenMouseGate();
        if (!g_fEntered) { g_fEntered = YES; MSDispatch([self msEvent:MSEnter at:p]); }     /* the game tracks "cursor in view" */
        if (g_fTouch) { if (g_fMode == 0) g_fFingers = 2; return; }                         /* second finger: right click on release */
        g_fTouch = t; g_fStart = g_fLast = p; g_fMode = 0; g_fFingers = 1; unsigned gen = ++g_fGen;
        MSDispatch([self msEvent:MSMouseMoved at:p]);
        MSAfter(0.35, ^{
            if (gen != g_fGen || !g_fTouch || g_fMode != 0 || g_fFingers != 1) return;
            g_fMode = 2; [self msButton:YES right:NO at:g_fLast];
        });
        return;
    }
    if (t != g_fTouch) return;
    if (ph == 1) {
        CGFloat dx = p.x - g_fLast.x, dy = p.y - g_fLast.y;
        if (g_fMode == 0 && hypot(p.x - g_fStart.x, p.y - g_fStart.y) > 8) g_fMode = 1;
        if (g_fMode == 1) [self msScrollBy:CGPointMake(dx, dy) at:g_fStart];
        else if (g_fMode == 2) MSDispatch([self msEvent:MSLDrag at:p]);
        g_fLast = p; return;
    }
    g_fTouch = nil; g_fGen++;
    if (g_fMode == 2) [self msButton:NO right:NO at:p];
    else if (g_fMode == 0) [self msClick:g_fStart right:g_fFingers >= 2];
}
- (void)msTouches:(NSSet<UITouch *> *)ts phase:(int)ph event:(UIEvent *)ev {
    for (UITouch *f in ts) if (f.type == UITouchTypeDirect) [self msFinger:f phase:ph event:ev];
    UITouch *t = nil; for (UITouch *x in ts) if (x.type == UITouchTypeIndirectPointer) t = x;
    if (!t || g_gcmCount) return; CGPoint p = MSTouchIn(t, self);  /* mouse / trackpad: straight through (unless GCMouse has it) */
    MSOpenMouseGate();
    BOOL right = (t.type == UITouchTypeIndirectPointer) && (ev.buttonMask & UIEventButtonMaskSecondary);
    NSUInteger down = right ? MSRDown : MSLDown, up = right ? MSRUp : MSLUp, drag = right ? MSRDrag : MSLDrag;
    if (ph == 0 && t.type != UITouchTypeIndirectPointer) MSDispatch([self msEvent:MSMouseMoved at:p]);
    NSEvent *e = [self msEvent:(ph == 0 ? down : ph == 1 ? drag : up) at:p]; e.clickCount = 1; e.buttonNumber = right ? 1 : 0; MSDispatch(e);
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [self msTouches:t phase:0 event:e]; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [self msTouches:t phase:1 event:e]; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [self msTouches:t phase:2 event:e]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self msTouches:t phase:2 event:e]; }
- (void)msHover:(UIHoverGestureRecognizer *)g {
    CGPoint p = [g locationInView:self];
    if (g_gcmCount) {                   /* a mouse is connected: raw motion moves the cursor; if none arrives (AssistiveTouch
                                           keeps it for its own pointer), follow that pointer instead */
        if (CACurrentMediaTime() - g_gcmLastMoveAt < 1.0 || g_pointerLocked) return;
        static CGPoint last; static BOOL have;
        if (g.state == UIGestureRecognizerStateBegan || !have) { last = p; have = YES; }
        CGPoint d = CGPointMake(p.x - last.x, p.y - last.y); last = p; g_gcmHovers++;
        if (g.state == UIGestureRecognizerStateEnded) have = NO;
        if (d.x != 0 || d.y != 0) MSGCMouseMove(self, d);
        return;
    }
    MSOpenMouseGate();
    if (g.state == UIGestureRecognizerStateBegan) MSDispatch([self msEvent:MSEnter at:p]);
    if (g.state == UIGestureRecognizerStateChanged) MSDispatch([self msEvent:MSMouseMoved at:p]);
    if (g.state == UIGestureRecognizerStateEnded) MSDispatch([self msEvent:MSExit at:p]);
}
- (void)msScroll:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged) return;
    CGPoint tr = [g translationInView:self]; [g setTranslation:CGPointZero inView:self];
    if (g_gcmCount) return;                          /* the GCMouse wheel handler has it (it came twice) */
    /* trackpad / wheel through UIKit (iPad): in points - every ScrollNotchPoints (default 25) is one game step */
    static double notch; if (!notch) { notch = MSCfgD(@"ScrollNotchPoints", 25); if (notch <= 0) notch = 25; }
    MSScrollInput(tr.y, notch);
}
@end

@implementation NSView
@synthesize layer = _layer;
- (instancetype)initWithFrame:(CGRect)f {
    self = [super init]; if (!self) return nil;
    _subviews = [NSMutableArray array]; _trackingAreas = [NSMutableArray array];
    __block MSHostView *h; MSOnMain(^{ h = [[MSHostView alloc] initWithFrame:MSUIFromAK(f)]; }); _host = h; _host.owner = self; _frame = f; return self;
}
- (instancetype)init { return [self initWithFrame:CGRectMake(0, 0, 100, 100)]; }
- (CGRect)bounds { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
- (void)setFrame:(CGRect)f { _frame = f; MSOnMain(^{ if (self.superview) self.host.frame = MSUIFromAK(f); }); }
- (void)setFrameSize:(CGSize)s { [self setFrame:CGRectMake(_frame.origin.x, _frame.origin.y, s.width, s.height)]; }
- (void)setFrameOrigin:(CGPoint)p { [self setFrame:CGRectMake(p.x, p.y, _frame.size.width, _frame.size.height)]; }
- (void)addSubview:(NSView *)v { [_subviews addObject:v]; v.superview = self; MSOnMain(^{ [self.host addSubview:v.host]; v.host.frame = MSUIFromAK(v.frame); }); }
- (void)removeFromSuperview { NSView *s = _superview; [s.subviews removeObject:self]; _superview = nil; MSOnMain(^{ [self.host removeFromSuperview]; }); }
- (void)setWantsLayer:(BOOL)b { _wantsLayer = b; }
- (CALayer *)layer { return _layer ?: _host.layer; }
- (void)setLayer:(CALayer *)l {
    _layer = l; if (!l) return;
    MSOnMain(^{ l.contentsScale = MSPhoneScreen().nativeScale; l.frame = self.host.bounds; [self.host.layer addSublayer:l]; });
    /* start screen "Performance overlay: Detailed" also turns on Apple's Metal HUD for the game's layer */
    if ([l isKindOfClass:CAMetalLayer.class] && MSPref(@"MacShimOverlay", 1) == 2 && [l respondsToSelector:NSSelectorFromString(@"setDeveloperHUDProperties:")])
        [l setValue:@{ @"mode": @"default" } forKey:@"developerHUDProperties"];
}
- (void)setHidden:(BOOL)h { _hidden = h; MSOnMain(^{ self.host.hidden = h; }); }
- (void)msLayoutFromHost {
    if (g_offMain && !NSThread.isMainThread) { MSOnMain(^{ [self msLayoutFromHost]; }); return; }   /* UIKit part on the main thread */
    CGRect b = _host.bounds, ab = MSAKFromUI(b); BOOL changed = !CGSizeEqualToSize(ab.size, _frame.size);
    if (_layer) { [CATransaction begin]; [CATransaction setDisableActions:YES]; _layer.frame = b; [CATransaction commit]; }
    if (changed) {
        _frame.size = ab.size;
        dispatch_block_t tell = ^{                           /* the game's part on the game's thread */
            if ([self respondsToSelector:@selector(viewDidChangeBackingProperties)]) ((void (*)(id, SEL))objc_msgSend)(self, @selector(viewDidChangeBackingProperties));
            id w = self.window; if (w && [w valueForKey:@"contentView"] == self) ((void (*)(id, SEL))objc_msgSend)(w, NSSelectorFromString(@"msContentResized"));
        };
        if (MSOnGameThread()) tell(); else MSGameAsync(tell);
    }
}
- (void)addTrackingArea:(NSTrackingArea *)a { [_trackingAreas addObject:a]; }
- (void)removeTrackingArea:(NSTrackingArea *)a { [_trackingAreas removeObject:a]; }
- (NSArray *)trackingAreas { return _trackingAreas; }
- (void)updateTrackingAreas {} - (void)resetCursorRects {} - (void)discardCursorRects {} - (void)addCursorRect:(CGRect)r cursor:(id)c {}
- (void)viewDidMoveToWindow {} - (void)setNeedsDisplay:(BOOL)b {} - (void)lockFocus {} - (void)unlockFocus {}
- (CGPoint)convertPoint:(CGPoint)p fromView:(NSView *)v { return p; } - (CGPoint)convertPoint:(CGPoint)p toView:(NSView *)v { return p; }
- (CGRect)convertRectToBacking:(CGRect)r { CGFloat s = [NSScreen.mainScreen backingScaleFactor]; return CGRectMake(r.origin.x * s, r.origin.y * s, r.size.width * s, r.size.height * s); }
- (CGRect)convertRectFromBacking:(CGRect)r { CGFloat s = [NSScreen.mainScreen backingScaleFactor]; return CGRectMake(r.origin.x / s, r.origin.y / s, r.size.width / s, r.size.height / s); }
- (BOOL)isHidden { return _hidden; }
- (BOOL)canBecomeKeyView { return YES; } - (BOOL)mouseDownCanMoveWindow { return NO; } - (BOOL)isFlipped { return NO; }
@end

/* AppKit pieces the 2.5 game program links (2.31a didn't): text attributes, NSRectFill and a few controls the game
   subclasses (NSButton, NSScroller) or creates for Mac-only windows. Plain stand-ins: unknown calls are logged and
   return 0 (MSBase), views behave like NSView. */
NSString *const NSFontAttributeName = @"NSFont";
NSString *const NSForegroundColorAttributeName = @"NSColor";
__attribute__((visibility("default"))) void NSRectFill(CGRect r) { (void)r; }
@interface NSColor : MSBase @end
@implementation NSColor @end
@interface NSFont : MSBase @end
@implementation NSFont @end
@interface NSBezierPath : MSBase @end
@implementation NSBezierPath @end
@interface NSButton : NSView @end
@implementation NSButton @end
@interface NSScroller : NSView @end
@implementation NSScroller @end
@interface NSScrollView : NSView @end
@implementation NSScrollView @end
@interface NSTextView : NSView @end
@implementation NSTextView @end

/* ---------------------------------------------------------------- NSWindow / NSWindowController */
@interface NSWindow : NSResponder
@property(nonatomic, strong) NSView *contentView; @property(nonatomic, weak) id delegate; @property(nonatomic, weak) id windowController;
@property(nonatomic) NSUInteger styleMask; @property(nonatomic, copy) NSString *title; @property(nonatomic, strong) NSResponder *firstResponder;
@property(nonatomic) BOOL isVisible, isKeyWindow, isMainWindow, acceptsMouseMovedEvents;
- (instancetype)initWithContentRect:(CGRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d;
- (instancetype)initWithContentRect:(CGRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d screen:(id)s;
- (void)makeKeyAndOrderFront:(id)s; - (void)msBecameKey; - (void)msResignedKey;
@end

@implementation NSWindow {
    UIWindow *_uiWindow; CGRect _frame;
}
- (instancetype)initWithContentRect:(CGRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d screen:(id)s {
    self = [super init]; if (!self) return nil;
    _styleMask = m; _frame = [NSScreen.mainScreen frame];
    MSOnMain(^{
        /* in the app's window scene: iOS only delivers touches to windows that belong to a scene (one made with
           initWithFrame: is drawn but never gets a touch - touch-as-mouse never reached the game) */
        UIWindowScene *sc = MSAppScene();
        self->_uiWindow = sc ? [[UIWindow alloc] initWithWindowScene:sc] : [[UIWindow alloc] initWithFrame:MSPhoneScreen().bounds];
        MSLogf(@"game window created %@", sc ? @"in the app's scene" : @"WITHOUT a scene (no touches)");
        self->_uiWindow.rootViewController = [MSRootVC new]; self->_uiWindow.backgroundColor = UIColor.blackColor;
    });
    NSApplication *app = [NSApplication sharedApplication]; [app.windows addObject:self];
    return self;
}
- (instancetype)initWithContentRect:(CGRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d { return [self initWithContentRect:r styleMask:m backing:b defer:d screen:nil]; }
- (UIWindow *)uiWindow { return _uiWindow; }
- (void)setContentView:(NSView *)v {
    _contentView = v; v.window = self; v.superview = nil;
    MSOnMain(^{
        UIView *root = self->_uiWindow.rootViewController.view; v.host.frame = root.bounds; [root addSubview:v.host];
        v.host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    });
    MSOnMain(^{ MSTVRoute(); });
    [v msLayoutFromHost];
    if ([v respondsToSelector:@selector(viewDidMoveToWindow)]) ((void (*)(id, SEL))objc_msgSend)(v, @selector(viewDidMoveToWindow));
}
- (CGRect)frame { return _frame; } - (CGRect)contentLayoutRect { return CGRectMake(0, 0, _frame.size.width, _frame.size.height); }
- (CGRect)contentRectForFrameRect:(CGRect)r { return r; } - (CGRect)frameRectForContentRect:(CGRect)r { return r; }
- (void)setFrame:(CGRect)f display:(BOOL)d animate:(BOOL)a {} - (void)setFrame:(CGRect)f display:(BOOL)d {} - (void)setContentSize:(CGSize)s {} - (void)setFrameOrigin:(CGPoint)p {}
- (void)setContentAspectRatio:(CGSize)s {} - (void)center {} - (void)setOpaque:(BOOL)b {} - (void)setLevel:(NSInteger)l {} - (void)setCollectionBehavior:(NSUInteger)c {}
- (id)screen { return NSScreen.mainScreen; } - (CGFloat)backingScaleFactor { return [NSScreen.mainScreen backingScaleFactor]; }
- (CGPoint)convertPointFromScreen:(CGPoint)p { return p; } - (CGPoint)convertPointToScreen:(CGPoint)p { return p; }
- (BOOL)canBecomeKeyWindow { return YES; } - (BOOL)canBecomeMainWindow { return YES; }
- (BOOL)makeFirstResponder:(NSResponder *)r { if (_firstResponder == r) return YES; [_firstResponder resignFirstResponder]; _firstResponder = r; [r becomeFirstResponder]; return YES; }
- (void)makeKeyAndOrderFront:(id)s {
    MSLogf(@"window makeKeyAndOrderFront");
    _isVisible = YES; MSOnMain(^{
        if (!self->_uiWindow.windowScene) self->_uiWindow.windowScene = MSAppScene();
        [self->_uiWindow makeKeyAndVisible];
        g_gameWin = self; MSTVObserve(); MSTVRoute();
    });
    [self msBecameKey];
}
- (void)orderOut:(id)s { _isVisible = NO; MSOnMain(^{ self->_uiWindow.hidden = YES; }); }
- (void)makeMainWindow { _isMainWindow = YES; ((NSApplication *)NSApp).mainWindow = self; }
- (void)msBecameKey {
    if (_isKeyWindow) return; _isKeyWindow = YES; _isMainWindow = YES; NSApplication *a = NSApp; a.keyWindow = self; a.mainWindow = self;
    if (!_firstResponder) _firstResponder = _contentView;
    NSNotification *n = [NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:self];
    [NSNotificationCenter.defaultCenter postNotification:n];
    if ([_delegate respondsToSelector:@selector(windowDidBecomeKey:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(windowDidBecomeKey:), n);
    if ([_delegate respondsToSelector:@selector(windowDidBecomeMain:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(windowDidBecomeMain:), n);
}
- (void)msResignedKey {
    if (!_isKeyWindow) return; _isKeyWindow = NO;
    NSNotification *n = [NSNotification notificationWithName:NSWindowDidResignKeyNotification object:self];
    [NSNotificationCenter.defaultCenter postNotification:n];
    if ([_delegate respondsToSelector:@selector(windowDidResignKey:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(windowDidResignKey:), n);
}
- (void)msContentResized {
    NSNotification *n = [NSNotification notificationWithName:NSWindowDidResizeNotification object:self];
    [NSNotificationCenter.defaultCenter postNotification:n];
    if ([_delegate respondsToSelector:@selector(windowDidResize:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(windowDidResize:), n);
}
- (void)toggleFullScreen:(id)sender {
    /* iPadOS apps are always full screen: walk the delegate through the Cocoa full-screen callbacks */
    BOOL enter = !(_styleMask & MSStyleFullScreen);
    SEL will = enter ? NSSelectorFromString(@"windowWillEnterFullScreen:") : NSSelectorFromString(@"windowWillExitFullScreen:");
    SEL did  = enter ? NSSelectorFromString(@"windowDidEnterFullScreen:")  : NSSelectorFromString(@"windowDidExitFullScreen:");
    NSNotification *n = [NSNotification notificationWithName:(enter ? @"NSWindowWillEnterFullScreenNotification" : NSWindowWillExitFullScreenNotification) object:self];
    if ([_delegate respondsToSelector:will]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, will, n);
    [NSNotificationCenter.defaultCenter postNotification:n];
    _styleMask = enter ? (_styleMask | MSStyleFullScreen) : (_styleMask & ~MSStyleFullScreen);
    MSGameAsync(^{
        if ([self->_delegate respondsToSelector:did]) ((void (*)(id, SEL, id))objc_msgSend)(self->_delegate, did, n);
    });
}
- (void)close {
    NSNotification *n = [NSNotification notificationWithName:NSWindowWillCloseNotification object:self];
    [NSNotificationCenter.defaultCenter postNotification:n];
    if ([_delegate respondsToSelector:@selector(windowWillClose:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(windowWillClose:), n);
    [self orderOut:nil]; [((NSApplication *)NSApp).windows removeObject:self];
}
- (void)miniaturize:(id)s {} - (void)deminiaturize:(id)s {} - (void)zoom:(id)s {}
@end


/* ---------------------------------------------------------------- TV out (AirPlay screen mirroring, USB-C/HDMI)
 * With a second screen the game's view moves into a window on that screen, scaled to fill it. The phone keeps the
 * touch controls (their own window, on top) and the rest of its screen becomes a touch surface for the cursor
 * (MSTouchIn: the phone screen maps onto the whole picture). Connected before Play: the game renders in the TV's shape
 * (g_tvAspect); connected later, the picture keeps the phone's shape, letterboxed. Unplugging brings it back. The
 * view keeps its bounds (the size AppKit was told), only a transform scales it, so the engine never sees a resize.
 * TVOut = NO in macshim.plist turns this off. */
static UIWindow *g_tvWin; static UIView *g_tvPad;
static CGFloat g_stickR = 60;                    /* on-screen stick radius (PadLayout: smaller on small screens) */
static double g_stBottomGap = 4;                 /* the FPS overlay's distance from the bottom edge (above a home bar) */
/* Mirror: every frame the game presents is also copied (one GPU blit, same command queue, right after the game's
   command buffer) into a Metal layer on the phone, so the picture is on both screens. Touches map onto the picture. */
static BOOL MSMirrorFit(UIView *v, CGRect *r) {
    if (!g_mirrorOn || !v) return NO;
    CGSize b = v.bounds.size, d = g_mirrorLayer.drawableSize; double a = d.width > 0 && d.height > 0 ? d.width / d.height : g_sw / g_sh;
    if (b.width < 1 || b.height < 1 || !(a > 0)) return NO;
    double w = b.width, h = w / a; if (h > b.height) { h = b.height; w = h * a; }
    *r = CGRectMake((b.width - w) / 2, (b.height - h) / 2, w, h); return YES;
}
@interface MSTVPadView : UIView @property(strong) UILabel *note; @end
@implementation MSTVPadView
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f]; if (!self) return nil;
    self.multipleTouchEnabled = YES; self.backgroundColor = UIColor.blackColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if (MSCfgD(@"TVMirror", 1) != 0) {
        CAMetalLayer *m = [CAMetalLayer layer]; m.device = MTLCreateSystemDefaultDevice(); m.framebufferOnly = NO; m.opaque = YES;
        m.contentsGravity = kCAGravityResizeAspect; m.maximumDrawableCount = 3; m.contentsScale = MSPhoneScreen().scale; m.frame = self.bounds;
        [self.layer insertSublayer:m atIndex:0]; g_mirrorLayer = m;
    }
    UILabel *l = [UILabel new]; l.numberOfLines = 2; l.textAlignment = NSTextAlignmentCenter; self.note = l;
    l.text = @"Playing on the external display\nTouch here to move the cursor";
    l.textColor = [UIColor colorWithWhite:1 alpha:0.35]; l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    l.translatesAutoresizingMaskIntoConstraints = NO; [self addSubview:l];
    [l.centerXAnchor constraintEqualToAnchor:self.centerXAnchor].active = YES;
    [l.topAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.topAnchor constant:16].active = YES;
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (g_mirrorLayer) { [CATransaction begin]; [CATransaction setDisableActions:YES]; g_mirrorLayer.frame = self.bounds; [CATransaction commit]; }
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [g_hostView msTouches:t phase:0 event:e]; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [g_hostView msTouches:t phase:1 event:e]; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e     { [g_hostView msTouches:t phase:2 event:e]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [g_hostView msTouches:t phase:2 event:e]; }
@end
/* where the picture goes in a view (shim/PadLayout.c): scaled to fit, centred; upright on an unfolded iPhone Duo at the top,
   below the camera / status pill, with the controller below it */
static CGRect MSPictureRect(UIView *into, double w, double h) {
    MSRect r = MSPadPicture(MSPadScreenFor(into, w, h)); return CGRectMake(r.x, r.y, r.w, r.h);
}
static BOOL MSHostFitted(UIView *host, UIView *into) {
    double w, h; MacShimScreenInfo(&w, &h, 0, 0); CGRect r = MSPictureRect(into, w, h);
    return host.superview == into && host.autoresizingMask == UIViewAutoresizingNone && fabs(host.center.x - CGRectGetMidX(r)) < 0.5 &&
           fabs(host.center.y - CGRectGetMidY(r)) < 0.5 && fabs(host.transform.a - r.size.width / w) < 0.001;
}
static void MSFitHost(UIView *host, UIView *into) {
    double w, h; MacShimScreenInfo(&w, &h, 0, 0);
    if (host.superview != into) [into insertSubview:host atIndex:0];
    host.autoresizingMask = UIViewAutoresizingNone; host.transform = CGAffineTransformIdentity;
    host.bounds = CGRectMake(0, 0, w, h);
    CGRect r = MSPictureRect(into, w, h); CGFloat k = r.size.width / w; if (!(k > 0)) k = 1;
    host.center = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)); host.transform = CGAffineTransformMakeScale(k, k);
}
static void MSTVRoute(void) {                                     /* main thread */
    NSWindow *gw = g_gameWin; MSHostView *host = gw.contentView.host; UIView *phone = gw.uiWindow.rootViewController.view;
    if (!host || !phone || MSCfgD(@"TVOut", 1) == 0) return;
    UIScreen *ext = MSExternalScreen();
    if (ext) {
        if (!g_tvWin || g_tvWin.screen != ext) {
            g_tvWin.hidden = YES; g_tvWin = nil;
            UIWindowScene *sc = nil;
            for (UIScene *x in UIApplication.sharedApplication.connectedScenes)
                if ([x isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)x).screen == ext) sc = (UIWindowScene *)x;
            if (sc) g_tvWin = [[UIWindow alloc] initWithWindowScene:sc];
            else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                g_tvWin = [[UIWindow alloc] initWithFrame:ext.bounds]; g_tvWin.screen = ext;     /* no scene for it (yet) */
#pragma clang diagnostic pop
            }
            g_tvWin.backgroundColor = UIColor.blackColor; g_tvWin.userInteractionEnabled = NO;
            g_tvWin.rootViewController = [MSRootVC new]; g_tvWin.rootViewController.view.backgroundColor = UIColor.blackColor;
            g_tvWin.hidden = NO;
            MSLogf(@"TV out: external display %.0fx%.0f pt @%.0fx, %@, game picture %.0fx%.0f moved there", ext.bounds.size.width, ext.bounds.size.height,
                   ext.scale, sc ? @"own scene" : @"no scene (screen property)", g_sw, g_sh);
        }
        UIView *root = g_tvWin.rootViewController.view; root.frame = g_tvWin.bounds;
        MSFitHost(host, root);
        if (!g_tvPad) g_tvPad = [[MSTVPadView alloc] initWithFrame:phone.bounds];
        if (g_tvPad.superview != phone) {
            g_tvPad.frame = phone.bounds; [phone addSubview:g_tvPad];
            if (g_mirrorLayer) {           /* the picture is on the phone too: the note only shows for a moment */
                UILabel *l = ((MSTVPadView *)g_tvPad).note; l.text = @"Also on the external display"; l.alpha = 1;
                MSAfter(4, ^{ [UIView animateWithDuration:0.6 animations:^{ l.alpha = 0; }]; });
                MSLogf(@"TV out: picture mirrored on the phone too");
            }
        }
        g_mirrorOn = g_mirrorLayer != nil;
    } else if (g_tvWin || host.superview != phone || (g_tvAspect > 0 && host.autoresizingMask != UIViewAutoresizingNone)) {
        g_mirrorOn = NO; [g_tvPad removeFromSuperview];
        MSFitHost(host, phone);
        g_tvWin.hidden = YES; g_tvWin = nil;
        MSLogf(@"TV out: external display gone, game back on the phone");
    } else if (g_sizeLocked && !MSHostFitted(host, phone)) {
        /* the phone's screen changed under the running game (iPhone Duo folded/unfolded, turned upright): same picture,
           scaled to fit */
        MSFitHost(host, phone);
        MSLogf(@"screen: game picture %.0fx%.0f pt fitted to the phone's %.0fx%.0f pt at %.0f,%.0f (scale %.3f)", g_sw, g_sh,
               phone.bounds.size.width, phone.bounds.size.height, host.frame.origin.x, host.frame.origin.y, host.transform.a);
    }
    g_stBottomGap = phone.safeAreaInsets.bottom > 0 ? 16 : 4;
    MSLogScreens(@"route");
}
static void MSTVObserve(void) {
    static BOOL done; if (done) return; done = YES;
    /* the screen and its scene arrive one after the other; route again shortly after each */
    for (NSString *n in @[ UIScreenDidConnectNotification, UIScreenDidDisconnectNotification, UIScreenModeDidChangeNotification,
                           UISceneWillConnectNotification, UISceneDidDisconnectNotification ])
        [NSNotificationCenter.defaultCenter addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *x) {
            MSMainAsync(^{ MSTVRoute(); });
            MSAfter(0.5, ^{ MSTVRoute(); });
        }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *x) {
        if (MSCfgD(@"TVOut", 1) != 0) MSLogf(@"TV out: display connected"); }];
}

@interface NSWindowController : MSBase
@property(nonatomic, strong) NSWindow *window;
- (instancetype)initWithWindow:(NSWindow *)w; - (void)showWindow:(id)s; - (void)windowDidLoad;
@end
@implementation NSWindowController
- (instancetype)initWithWindow:(NSWindow *)w { self = [super init]; _window = w; w.windowController = self; return self; }
- (void)setWindow:(NSWindow *)w { _window = w; w.windowController = self; }
- (void)showWindow:(id)s { [_window makeKeyAndOrderFront:s]; }
- (void)windowDidLoad {} - (void)close { [_window close]; }
@end


/* ---------------------------------------------------------------- NSApplication + UIKit app delegate */
static NSApplication *g_app;
static BOOL g_uikitUp;                          /* UIApplicationMain is already running (MSBootUIKit) */
static void MSBootUIKit(void);
static BOOL MSCalledFromGameMain(void *ret);
@interface MSUIDelegate : UIResponder <UIApplicationDelegate> @property(nonatomic, strong) UIWindow *window; @end

@implementation NSApplication {
    BOOL _active; NSInteger _activationPolicy;
}
- (NSInteger)activationPolicy { return _activationPolicy; }
+ (NSApplication *)sharedApplication {
    /* First thing the game's main() does is [NSApplication sharedApplication]. Its loading (seconds to minutes, all on
       the main thread) used to happen before [NSApp run] started UIKit, so iOS showed nothing and killed the app after
       20 s (0x8BADF00D process-launch). Start UIKit here instead and re-enter main() once launching has finished. */
    if (!g_uikitUp && [NSThread isMainThread] && MSCalledFromGameMain(__builtin_return_address(0))) MSBootUIKit();
    static dispatch_once_t o; dispatch_once(&o, ^{ g_app = [self new]; g_app.windows = [NSMutableArray array]; NSApp = g_app; });
    return g_app;
}
- (BOOL)isActive { return _active; } - (BOOL)isHidden { return NO; } - (BOOL)isRunning { return YES; }
- (BOOL)setActivationPolicy:(NSInteger)p { _activationPolicy = p; return YES; }
- (void)activateIgnoringOtherApps:(BOOL)f {} - (void)stop:(id)s {}
static void MSHookGameMice(id delegate);
static void MSPadOnlyCheck(void);
static void MSAnnounceEarlyPads(void);
/* The game runs its own loop and calls [NSApp finishLaunching] itself; AppKit answers with the delegate's
 * applicationWill/DidFinishLaunching:. That's where the game registers for controller and mouse connect notifications
 * (-> setupController: installs its gamepad callbacks), its key monitor and a timer. This was an empty stub, so no
 * controller - real or on-screen - and no mouse ever got wired up. Runs once (-run also gets here when UIKit is up). */
- (void)finishLaunching {
    static BOOL done; if (done) return;
    id d = self.delegate; if (!d) { MSLogf(@"finishLaunching before the game set a delegate - later"); return; }
    done = YES;
    MSLogf(@"finishLaunching: calling the game's applicationDidFinishLaunching (delegate %@)", NSStringFromClass([d class]));
    NSNotification *n = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:self];
    if ([d respondsToSelector:@selector(applicationWillFinishLaunching:)]) ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(applicationWillFinishLaunching:), n);
    [NSNotificationCenter.defaultCenter postNotificationName:@"NSApplicationWillFinishLaunchingNotification" object:self];
    MSHookGameMice(d);
    if ([d respondsToSelector:@selector(applicationDidFinishLaunching:)]) ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(applicationDidFinishLaunching:), n);
    [NSNotificationCenter.defaultCenter postNotification:n];
    MSLogf(@"finishLaunching: done");
    MSAnnounceEarlyPads();
} - (void)hide:(id)s {} - (void)unhide:(id)s {} - (void)hideOtherApplications:(id)s {}
- (void)setMainMenu:(id)m { _mainMenu = m; }
- (NSArray *)orderedWindows { return [_windows copy]; }
- (void)terminate:(id)s {
    if ([_delegate respondsToSelector:@selector(applicationWillTerminate:)]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, @selector(applicationWillTerminate:), nil);
    exit(0);
}
- (void)run {
    if (g_uikitUp) {                            /* UIKit already running: do what MSUIDelegate's launch callback does */
        MSLogf(@"[NSApp run] with UIKit up; entering the game's applicationDidFinishLaunching");
        NSNotification *n = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:self];
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
            MSGameAsync(^{ [self msBecomeActive:YES]; });     /* delivered on the game's first event poll */
        (void)n; [self finishLaunching];
        for (;;) CFRunLoopRun();
    }
    char **argv = *_NSGetArgv(); int argc = *_NSGetArgc();
    @autoreleasepool { UIApplicationMain(argc, argv, nil, NSStringFromClass([MSUIDelegate class])); }
}
- (NSEvent *)nextEventMatchingMask:(unsigned long long)mask untilDate:(NSDate *)d inMode:(NSString *)mode dequeue:(BOOL)dq {
    /* The game polls this every frame (usually with a past date). Spin the main run loop once so UIKit can deliver
       touches, key presses, display-link and scene callbacks; our input arrives through MSDispatch, so return nil. */
    NSTimeInterval t = d ? [d timeIntervalSinceNow] : 0; if (t < 0) t = 0; if (t > 0.1) t = 0.1;
    if (MSOnGameThread()) {
        if (g_inBackground) {
            MSLogf(@"background: game frozen");
            while (g_inBackground) @autoreleasepool { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false); }
            MSLogf(@"foreground: game continues");
        }
        static BOOL awake; if (!awake) { awake = YES; MSOnMain(^{ UIApplication.sharedApplication.idleTimerDisabled = YES; }); }  /* a controller doesn't count as touching the screen: don't auto-lock mid-game */
        MSLowLatencyWait();
        MSPollBegin();
        MSPadOnlyCheck();
        /* Handle EVERY pending run-loop source, not just one: returnAfterSourceHandled made it one source per game frame,
           so touches queued up behind display-link / timer / block sources and reached the game late - the laggy
           buttons and sticks. Bounded so a flood can't stall the frame. */
        SInt32 rr = CFRunLoopRunInMode(kCFRunLoopDefaultMode, t, true);
        for (int n = 0; rr == kCFRunLoopRunHandledSource && n < 64; n++) rr = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
        {   /* camera swipe: hand the pending movement to the game, at most once per ~frame */
            static double lastFlush, keep = -1; double tn = CACurrentMediaTime();
            if (keep < 0) { keep = MSCfgD(@"LookSmooth", 0.35); if (keep < 0) keep = 0; if (keep > 0.9) keep = 0.9; }
            int lm = MSLookMode();
            if (lm == 2) {}                              /* floating stick: set straight from the touches */
            else if (g_lookStick && tn - lastFlush > 0.006) { MSLookFlushStick(lastFlush ? tn - lastFlush : 1 / 30.0); lastFlush = tn; }
            else if (!g_lookStick && tn - lastFlush > 0.004) {           /* drag camera: resampled finger path (MSLookResampled) */
                (void)keep; CGPoint d = MSLookResampled(tn);
                if (fabs(d.x) > 1e-4 || fabs(d.y) > 1e-4) { MSHostView *h = g_hostView; if (h) [h msMouseDelta:d]; lastFlush = tn; }
            }
            MSGCMouseFlush();
        }
        MSPadFlushCoalesced();                           /* sticks / analog triggers: newest value, once per frame */
        MSInputReport();
        double now = CACurrentMediaTime();
        if (!g_offMain && g_mqAsked > g_mqBeat && now - g_mqAsked > 0.25) {         /* main queue starved: run its blocks here */
            static int n; if (n++ < 3) MSLogf(@"main dispatch queue not serviced for %.1f s - draining it from the game loop", now - g_mqAsked);
            _dispatch_main_queue_callback_4CF(NULL);
        }
        if (!g_offMain && now - g_mqAsked > 0.5) { g_mqAsked = now; dispatch_async(dispatch_get_main_queue(), ^{ g_mqBeat = CACurrentMediaTime(); }); }
    }
    else if (t > 0) [NSThread sleepForTimeInterval:t];
    return nil;
}
- (void)postEvent:(NSEvent *)e atStart:(BOOL)a { MSDispatch(e); }
- (void)sendEvent:(NSEvent *)e {
    SEL s = NULL;
    switch (e.type) {
        case MSLDown: s = @selector(mouseDown:); break;          case MSLUp: s = @selector(mouseUp:); break;
        case MSRDown: s = @selector(rightMouseDown:); break;     case MSRUp: s = @selector(rightMouseUp:); break;
        case MSMouseMoved: s = @selector(mouseMoved:); break;    case MSLDrag: s = @selector(mouseDragged:); break;
        case MSRDrag: s = @selector(rightMouseDragged:); break;  case MSEnter: s = @selector(mouseEntered:); break; case MSExit: s = @selector(mouseExited:); break;
        case MSKeyDown: s = @selector(keyDown:); break;          case MSKeyUp: s = @selector(keyUp:); break;
        case MSFlagsChanged: s = @selector(flagsChanged:); break; case MSScroll: s = @selector(scrollWheel:); break;
        case MSODown: s = @selector(otherMouseDown:); break;     case MSOUp: s = @selector(otherMouseUp:); break; case MSODrag: s = @selector(otherMouseDragged:); break;
        default: return;
    }
    NSWindow *w = _keyWindow ?: _windows.firstObject; id t = w.firstResponder ?: w.contentView;
    if (e.type != MSKeyDown && e.type != MSKeyUp && e.type != MSFlagsChanged) {
        /* AppKit sends mouse events to the view under the pointer, not to the first responder (which may be the window) */
        NSView *v = w.contentView, *hit = [v respondsToSelector:s] ? v : nil;
        for (BOOL deeper = YES; deeper && v; ) {
            deeper = NO;
            for (NSView *sub in [v.subviews reverseObjectEnumerator]) if (!sub.isHidden && CGRectContainsPoint(sub.frame, e.locationInWindow)) {
                v = sub; if ([v respondsToSelector:s]) hit = v; deeper = YES; break;
            }
        }
        if (hit) t = hit;
    }
    static int logged; if (logged < 12 && e.type != MSKeyDown && e.type != MSKeyUp && e.type != MSFlagsChanged) { logged++;
        MSLogf(@"event %@ -> %@ (responds %d, window %@, content %@)", NSStringFromSelector(s), NSStringFromClass([t class]), [t respondsToSelector:s], NSStringFromClass([w class]), NSStringFromClass([w.contentView class])); }
    if ([t respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(t, s, e);
}
- (void)setDelegate:(id)d {
    _delegate = d;
    /* activation that arrived before the game had a delegate (UIKit boots first) is delivered now */
    if (d && g_activePending) { g_activePending = NO; MSGameAsync(^{ [self msBecomeActive:YES]; }); }
}
- (void)msBecomeActive:(BOOL)a {
    if (!MSOnGameThread()) { MSGameAsync(^{ [self msBecomeActive:a]; }); return; }
    if (a && !_delegate) { g_activePending = YES; MSLogf(@"app active before the game set its delegate - held back"); return; }
    if (!a) g_activePending = NO;
    if (a == _active) return; _active = a; MSLogf(@"game told: app %@ (delegate %@)", a ? @"active" : @"inactive", NSStringFromClass([_delegate class]));
    SEL will = a ? @selector(applicationWillBecomeActive:) : @selector(applicationWillResignActive:);
    SEL did  = a ? @selector(applicationDidBecomeActive:)  : @selector(applicationDidResignActive:);
    NSNotification *n = [NSNotification notificationWithName:(a ? @"NSApplicationDidBecomeActiveNotification" : NSApplicationDidResignActiveNotification) object:self];
    if ([_delegate respondsToSelector:will]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, will, n);
    for (NSWindow *w in [_windows copy]) { if (a) { if (w == _keyWindow || _windows.count == 1) [w msBecameKey]; } else [w msResignedKey]; }
    [NSNotificationCenter.defaultCenter postNotification:n];
    if ([_delegate respondsToSelector:did]) ((void (*)(id, SEL, id))objc_msgSend)(_delegate, did, n);
}
@end

@implementation MSUIDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    MSLogf(@"UIKit launched; calling the game's applicationDidFinishLaunching");
    NSApplication *a = [NSApplication sharedApplication];
    NSNotification *n = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:a];
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *x) {
        [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidChangeScreenParametersNotification object:a]; }];
    /* The game's applicationDidFinishLaunching: runs the whole game loop on the main thread and never returns (it pumps
       events itself via nextEventMatchingMask:). iOS kills an app whose didFinishLaunching takes > 20 s (0x8BADF00D),
       so let UIKit finish launching first and enter the game on the next turn of the main queue. */
    MSMainAsync(^{
        id d = a.delegate;
        MSLogf(@"entering the game's applicationDidFinishLaunching (delegate %@)", NSStringFromClass([d class]));
        if ([d respondsToSelector:@selector(applicationWillFinishLaunching:)]) ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(applicationWillFinishLaunching:), n);
        if ([d respondsToSelector:@selector(applicationDidFinishLaunching:)])  ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(applicationDidFinishLaunching:), n);
        MSLogf(@"game's applicationDidFinishLaunching returned");
    });
    return YES;
}
- (void)applicationDidBecomeActive:(UIApplication *)app { MSLogf(@"app became active"); MSRefreshScreen(); if (NSApp) [(NSApplication *)NSApp msBecomeActive:YES]; }
- (void)applicationWillResignActive:(UIApplication *)app { MSReleaseHeldInput("app lost focus"); [(NSApplication *)NSApp msBecomeActive:NO]; }
- (BOOL)msWaitForScene { return NO; }
- (void)applicationWillTerminate:(UIApplication *)app {
    /* Swiping the app away while the game runs on its own thread (frozen in the background): the game's
       applicationWillTerminate: ran the engine shutdown here on the main thread and the engine trapped in it (SIGTRAP,
       a crash report on every swipe-close). Saves are already on disk when the game writes them; just leave. */
    if (g_offMain) { MSLogf(@"app closed by the user - leaving without the engine's shutdown"); _exit(0); }
    id d = [(NSApplication *)NSApp delegate];
    if ([d respondsToSelector:@selector(applicationWillTerminate:)]) ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(applicationWillTerminate:), nil);
}
- (UIInterfaceOrientationMask)application:(UIApplication *)a supportedInterfaceOrientationsForWindow:(UIWindow *)w { return MSAllowedOrientations(); }
@end

/* ---------------------------------------------------------------- keyboard -> NSEvent */
/* hardware keys the game was told are down (main thread). A key whose release never arrives - the app lost focus
   (notification, Control Centre, app switcher) or the keyboard went away mid-press - stayed down in the game: V kept
   running forward on W. MSReleaseHeldInput lets go of them. */
static uint8_t g_keyHeld[256];
static void MSKeyEvent(GCKeyCode code, BOOL pressed, NSString *chars, BOOL typed) {
    NSNumber *mk = MSKeyMap()[@((NSInteger)code)]; if (!mk) return; unsigned short mac = mk.unsignedShortValue;
    if (!typed && (NSInteger)code >= 0 && (NSInteger)code < 256) {
        if (!pressed && !g_keyHeld[code]) return;               /* already released by MSReleaseHeldInput */
        g_keyHeld[code] = pressed;
    }
    /* Cmd+Q: the game quits itself like on a Mac (engine shutdown, then exit) - on a phone that is a crash-like close
       with unsaved progress gone. CmdQ = YES lets it through. */
    if (pressed && mac == 12 && (g_modFlags & MSFlagCmd) && ![MSConfig()[@"CmdQ"] boolValue]) {
        static int n; if (n++ < 3) MSLogf(@"keyboard: Cmd+Q not sent to the game (it would quit)");
        if (!typed && (NSInteger)code < 256) g_keyHeld[code] = 0;
        return;
    }
    NSUInteger f = MSFlagForMac(mac); NSEvent *e = [NSEvent new]; e.keyCode = mac; e.timestamp = CACurrentMediaTime(); e.locationInWindow = g_mouse;
    if (chars) e.characters = e.charactersIgnoringModifiers = chars;
    e.msTyped = typed;
    if (f) { if (pressed) g_modFlags |= f; else g_modFlags &= ~f; e.type = MSFlagsChanged; }
    else   { e.type = pressed ? MSKeyDown : MSKeyUp; }
    e.modifierFlags = g_modFlags; MSDispatch(e);
}
static void MSKey(GCKeyCode code, BOOL pressed) { MSKeyEvent(code, pressed, nil, NO); }
static void MSKeyChars(GCKeyCode code, BOOL pressed, NSString *chars) { MSKeyEvent(code, pressed, chars, YES); }   /* ⌨ only */
static void MSTypedKey(GCKeyCode code, BOOL pressed) { MSKeyEvent(code, pressed, nil, YES); }
/* Codeware asks whether Shift is down when it turns a key into text (its WidgetInputService). */
__attribute__((visibility("default"))) int MSKeyboardShiftDown(void) { return (g_modFlags & (1u << 17)) != 0; }   /* NSEventModifierFlagShift */
/* The ⌨ touch button's iPhone keyboard: every typed character becomes the key press a US keyboard would make (Shift
   held for capitals and shifted symbols), so the game's and the mods' text fields get it like a hardware keyboard. */
static void MSTypeChar(unichar ch) {
    static const char *plain = "abcdefghijklmnopqrstuvwxyz1234567890", *shiftSym = "!@#$%^&*()";
    static const char sym[] = "-=[]\\;'`,./", symShift[] = "_+{}|:\"~<>?";   /* 11 keys each, HID 45..56 without 50 */
    static const int symHid[] = { 45, 46, 47, 48, 49, 51, 52, 53, 54, 55, 56 };
    NSInteger hid = 0; BOOL shift = NO;
    /* the iPhone keyboard types typographic quotes and dashes even with smart punctuation off in some layouts:
       code (CET console, Lua) needs the plain ones */
    switch (ch) { case 0x2018: case 0x2019: case 0x201B: case 0x2032: ch = '\''; break;
                  case 0x201C: case 0x201D: case 0x201F: case 0x2033: ch = '"'; break;
                  case 0x2013: case 0x2014: ch = '-'; break; case 0x2026: MSTypeChar('.'); MSTypeChar('.'); ch = '.'; break;
                  case 0x00A0: ch = ' '; break; default: break; }
    if (ch >= 'A' && ch <= 'Z') { shift = YES; ch = ch - 'A' + 'a'; }
    const char *q = ch < 128 ? strchr(plain, (int)ch) : NULL;
    if (q && ch) { long i = q - plain; hid = i < 26 ? 4 + i : 30 + (i - 26); }
    else if (ch < 128 && ch && (q = strchr(shiftSym, (int)ch))) { hid = 30 + (q - shiftSym); shift = YES; }
    else if (ch == ' ') hid = 44;
    else if (ch == '\n') hid = 40;
    else if (ch == '\t') hid = 43;
    else for (int i = 0; i < 11 && !hid; i++) { if (ch == (unichar)sym[i]) hid = symHid[i]; else if (ch == (unichar)symShift[i]) { hid = symHid[i]; shift = YES; } }
    if (!hid) return;                                             /* not on a US keyboard (accents, emoji): skipped */
    NSString *chars = ch == '\n' ? @"\r" : [NSString stringWithCharacters:&ch length:1];
    if (shift) { MSTypedKey((GCKeyCode)225, YES); chars = chars.uppercaseString; }   /* Left Shift */
    MSKeyChars((GCKeyCode)hid, YES, chars); MSKeyChars((GCKeyCode)hid, NO, chars);
    if (shift) MSTypedKey((GCKeyCode)225, NO);
}
@interface MSKeyInput : UIView <UIKeyInput>
@property(nonatomic) UITextAutocorrectionType autocorrectionType; @property(nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property(nonatomic) UITextSpellCheckingType spellCheckingType; @property(nonatomic) UIKeyboardType keyboardType;
@property(nonatomic) UITextSmartQuotesType smartQuotesType; @property(nonatomic) UITextSmartDashesType smartDashesType;
@end
@implementation MSKeyInput
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f]; self.userInteractionEnabled = NO; self.alpha = 0.01;
    _autocorrectionType = UITextAutocorrectionTypeNo; _autocapitalizationType = UITextAutocapitalizationTypeNone;
    _spellCheckingType = UITextSpellCheckingTypeNo; _keyboardType = UIKeyboardTypeASCIICapable;
    _smartQuotesType = UITextSmartQuotesTypeNo; _smartDashesType = UITextSmartDashesTypeNo;
    return self;
}
- (BOOL)canBecomeFirstResponder { return YES; }
/* a row above the iPhone keyboard with the keys it lacks: Esc, Tab, F1-F12 (mods' hotkeys, e.g. F2/F3) */
- (UIView *)inputAccessoryView {
    static UIScrollView *bar; if (bar) return bar;
    bar = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    bar.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.95]; bar.showsHorizontalScrollIndicator = NO;
    NSArray *keys = @[ @"Paste", @"Esc", @"Tab", @"F1", @"F2", @"F3", @"F4", @"F5", @"F6", @"F7", @"F8", @"F9", @"F10", @"F11", @"F12" ];
    CGFloat x = 6;
    for (NSUInteger i = 0; i < keys.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:keys[i] forState:UIControlStateNormal]; b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15]; b.layer.cornerRadius = 6;
        CGFloat w = i == 0 ? 64 : 50; b.frame = CGRectMake(x, 6, w, 32); x += w + 6;
        b.tag = i == 0 ? -1 : i == 1 ? 41 : i == 2 ? 43 : 58 + (NSInteger)(i - 3);   /* Paste; HID: Escape, Tab, F1..F12 */
        [b addTarget:self action:@selector(msAccessoryKey:) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:b];
    }
    bar.contentSize = CGSizeMake(x, 44);
    return bar;
}
- (void)msAccessoryKey:(UIButton *)b {
    if (b.tag == -1) {                                   /* Paste: types the iPhone clipboard's text (first 4000 characters) */
        NSString *t = UIPasteboard.generalPasteboard.string ?: @"";
        if (t.length > 4000) t = [t substringToIndex:4000];
        MSLogf(@"touch pad: pasting %lu characters", (unsigned long)t.length);
        [self insertText:t]; return;
    }
    MSTypedKey((GCKeyCode)b.tag, YES); MSTypedKey((GCKeyCode)b.tag, NO);
}
- (BOOL)hasText { return YES; }                                   /* so Backspace always reaches the game */
- (void)insertText:(NSString *)t { for (NSUInteger i = 0; i < t.length; i++) MSTypeChar([t characterAtIndex:i]); }
- (void)deleteBackward { MSKeyChars((GCKeyCode)42, YES, @"\b"); MSKeyChars((GCKeyCode)42, NO, @"\b"); }   /* Backspace */
@end
static void MSAttachKeyboard(GCKeyboard *kb) {
    kb.keyboardInput.keyChangedHandler = ^(GCKeyboardInput *k, GCControllerButtonInput *b, GCKeyCode code, BOOL pressed) { MSKey(code, pressed); };
}
/* hardware mouse through GameController (GCMouse): an iPhone has no UIKit pointer, so this is the only way a mouse reaches
   the game there. Gameplay (pointer locked): relative motion for the camera, sent once per game frame. Menus: moves a
   cursor over the game view (buttons held = drag). Left/middle/right button and the wheel go to the game view. Speed =
   the start screen's Mouse speed (CyPortMouseSpeed, default 1) times MouseSpeed (plist, default 1); the game's own
   mouse sensitivity setting applies on top. While a GCMouse is connected, UIKit pointer events (iPad) are ignored so
   nothing arrives twice. */
static os_unfair_lock g_gcmLock = OS_UNFAIR_LOCK_INIT;
static _Atomic double g_gcmGap;                  /* average time between the mouse's motion reports (s) */
static double g_gcmDrainUntil;                   /* pending motion is handed out evenly until then (under g_gcmLock) */
static BOOL g_gcmMiddle;
static double MSMouseSpeed(void) {
    static double s; if (s) return s;
    double ui = [NSUserDefaults.standardUserDefaults doubleForKey:@"CyPortMouseSpeed"]; if (ui < 0.1 || ui > 10) ui = 1;
    s = ui * MSCfgD(@"MouseSpeed", 1.0); if (s <= 0) s = 1;
    MSLogf(@"mouse speed %.2fx", s);
    return s;
}
static CGPoint MSGCMouseAt(MSHostView *h) {
    if (g_pointerLocked && !g_ovCapture /* CET overlay: the mouse points at its windows */) return CGPointMake(h.bounds.size.width / 2, h.bounds.size.height / 2);
    if (!g_gcmCursorSet) { g_gcmCursor = CGPointMake(h.bounds.size.width / 2, h.bounds.size.height / 2); g_gcmCursorSet = YES; }
    return g_gcmCursor;
}
/* menus: the game hides the system cursor and moves its own (blue) cursor by the event's deltaX/deltaY, so every
   menu mouse event carries the motion as well as a position */
static void MSGCMouseMove(MSHostView *h, CGPoint d) {
    CGPoint c = MSGCMouseAt(h);
    c.x = fmin(fmax(c.x + d.x, 0), h.bounds.size.width - 1); c.y = fmin(fmax(c.y + d.y, 0), h.bounds.size.height - 1);
    g_gcmCursor = c; MSOpenMouseGate();
    NSEvent *e = [h msEvent:(g_gcmLeft ? MSLDrag : g_gcmRight ? MSRDrag : g_gcmMiddle ? MSODrag : MSMouseMoved) at:c];
    double k = MSAKScale(); e.deltaX = d.x * k; e.deltaY = d.y * k;
    MSDispatch(e);
}
/* the game moved the (hidden) system cursor - e.g. centred it for a menu. Its blue cursor is there now, so the shim's
   mouse position (where clicks go) follows. Global display coordinates, top-left origin, AppKit points. */
void MacShimWarpCursor(double x, double y) {
    static int n; if (n++ < 6) MSLogf(@"mouse: game moved the cursor to %.0f,%.0f", x, y);
    MSMainAsync(^{
        MSHostView *h = g_hostView; if (!h) return;
        double k = MSAKScale(); CGPoint c = CGPointMake(x / k, y / k);
        c.x = fmin(fmax(c.x, 0), h.bounds.size.width - 1); c.y = fmin(fmax(c.y, 0), h.bounds.size.height - 1);
        g_gcmCursor = c; g_gcmCursorSet = YES; g_mouse = MSToCocoa(c, h);
    });
}
static void MSGCMouseFlush(void) {
    if (!g_gcmCount) return;
    MSHostView *h = g_hostView; if (!h) return;
    /* AssistiveTouch (iPhone) reports mouse motion only every 20-40 ms, unevenly; the game takes it once per frame. Sent
       as it came, one frame got two reports and the next none - jitter, worst at 30 FPS. So each report is played out
       evenly over the time until the next one is due (the mouse's average report gap, see the motion handler): every
       frame gets its share. A real mouse (iPad, 125-1000 reports a second) has a gap of a few ms - its motion goes out
       at once. */
    static double last;
    double now = CACurrentMediaTime(), prev = last ? last : now - 1 / 60.0; last = now;
    os_unfair_lock_lock(&g_gcmLock);
    double left = g_gcmDrainUntil - prev, f = (now >= g_gcmDrainUntil || left <= 0) ? 1 : fmin((now - prev) / left, 1);
    CGPoint all = g_gcmPending, d = CGPointMake(all.x * f, all.y * f);
    if (fabs(all.x) < 0.5 && fabs(all.y) < 0.5) d = all;  /* the tail: send the rest */
    g_gcmPending.x -= d.x; g_gcmPending.y -= d.y;
    os_unfair_lock_unlock(&g_gcmLock);
    if (d.x == 0 && d.y == 0) return;
    if (g_pointerLocked) [h msMouseDelta:d]; else MSGCMouseMove(h, d);
}
static _Atomic long long g_gcmClicks; static _Atomic double g_gcmConnectAt;
static void MSGCMouseButton(BOOL right, BOOL down) {
    if (down) g_gcmClicks++;
    BOOL stray = !right && down && CACurrentMediaTime() - g_gcmConnectAt < 0.5;   /* AssistiveTouch's virtual mouse sends a
                                                                                  left-down (never released) as it appears */
    static int n; if (n++ < 10) MSLogf(@"mouse: %@ button %@%@", right ? @"right" : @"left", down ? @"down" : @"up", stray ? @" (stray, ignored)" : @"");
    if (stray) return;
    if (!right) { MSMainAsync(^{ MSLeftPress(2, down); }); return; }
    MSMainAsync(^{
        MSHostView *h = g_hostView; if (!h) return;
        MSGCMouseFlush();                                     /* motion first, so the click lands where the cursor is */
        if (down) g_gcmButtonAt = CACurrentMediaTime();
        if (right) g_gcmRight = down; else g_gcmLeft = down;
        MSOpenMouseGate(); [h msButton:down right:right at:MSGCMouseAt(h)];
    });
}
/* middle button (wheel click): the game's otherMouseDown: treats any other button as the middle one */
static void MSGCMouseMiddle(BOOL down) {
    MSMainAsync(^{
        MSHostView *h = g_hostView; if (!h || down == g_gcmMiddle) return;
        MSGCMouseFlush(); g_gcmMiddle = down; MSOpenMouseGate();
        NSEvent *e = [h msEvent:(down ? MSODown : MSOUp) at:MSGCMouseAt(h)]; e.clickCount = 1; e.buttonNumber = 2; MSDispatch(e);
    });
}
/* Scrolling. The game's scrollWheel: takes ONE step per event in the sign of scrollingDeltaY (0 counts as a step
   down) and drops any event that comes within 33 ms of the last one it took. Sending the mouse's scroll values
   straight on lost steps on a fast spin and made a trackpad or free-spinning wheel jump through the weapons. Here:
   the first value of a scroll (or a change of direction) is one step at once; after that every ScrollNotch (plist,
   default 1 - one wheel notch) of scrolling is a step. Steps go out at most one per 40 ms, at most 3 waiting, so none
   is dropped and a long trackpad flick doesn't keep scrolling after the fingers stop. No event without a vertical part. */
static int g_scrollWaiting, g_scrollDir; static double g_scrollAcc, g_scrollLastIn, g_scrollLastOut; static BOOL g_scrollPumping;
static void MSScrollPump(void) {                             /* main thread */
    MSHostView *h = g_hostView; if (!h || !g_scrollWaiting) { g_scrollPumping = NO; return; }
    double now = CACurrentMediaTime(), wait = 0.04 - (now - g_scrollLastOut);
    if (wait > 0) { g_scrollPumping = YES; MSAfter(wait, ^{ MSScrollPump(); }); return; }
    g_scrollWaiting--; g_scrollLastOut = now; MSOpenMouseGate();
    NSEvent *e = [h msEvent:MSScroll at:MSGCMouseAt(h)];
    e.scrollingDeltaY = e.deltaY = g_scrollDir; e.scrollingDeltaX = e.deltaX = 0; e.hasPreciseScrollingDeltas = NO;
    MSDispatch(e);
    if (g_scrollWaiting) { g_scrollPumping = YES; MSAfter(0.04, ^{ MSScrollPump(); }); } else g_scrollPumping = NO;
}
static void MSScrollInput(double y, double notch) {          /* main thread; y > 0 = wheel turned away from you */
    if (fabs(y) < 1e-6) return;
    static int logged; if (logged++ < 12) MSLogf(@"mouse: scroll %+.3f", y);
    int dir = y > 0 ? 1 : -1; double now = CACurrentMediaTime();
    BOOL fresh = now - g_scrollLastIn > 0.15 || dir != g_scrollDir; g_scrollLastIn = now;
    int steps = 0;
    if (fresh) { if (dir != g_scrollDir) g_scrollWaiting = 0; g_scrollDir = dir; g_scrollAcc = 0; steps = 1; }
    else { g_scrollAcc += fabs(y); while (g_scrollAcc >= notch) { g_scrollAcc -= notch; steps++; } }
    if (!steps) return;
    g_scrollWaiting = MIN(g_scrollWaiting + steps, 3);
    if (!g_scrollPumping) MSScrollPump();
}
static double MSScrollNotch(void) { static double n; if (!n) { n = MSCfgD(@"ScrollNotch", 1.0); if (n <= 0) n = 1; } return n; }
/* Mice are counted once each (iOS can announce one that GCMouse.mice already listed, and AssistiveTouch's virtual mouse
   comes and goes every few seconds - the old plain counter crept up and never got back to 0). A mouse only takes over
   (touch controls hidden, taps = clicks) once it has really been moved or its right button / wheel used: with
   AssistiveTouch switched on and no mouse plugged in, iOS still reports a mouse, and that used to leave the phone with
   no touch controls and every tap turned into a click. */
static NSHashTable<GCMouse *> *g_gcmMice, *g_gcmUsed;
static void MSGCMouseRecount(void) {                          /* main thread */
    int was = g_gcmCount;
    g_gcmAttached = (int)g_gcmMice.count; g_gcmCount = (int)g_gcmUsed.count;
    if (was != g_gcmCount) MacShimSetPointerLocked(g_pointerLocked);
}
static void MSGCMouseUsed(GCMouse *m) {                       /* any thread */
    MSMainAsync(^{
        if (!m || ![g_gcmMice containsObject:m] || [g_gcmUsed containsObject:m]) return;
        [g_gcmUsed addObject:m];
        os_unfair_lock_lock(&g_gcmLock); g_gcmPending = CGPointZero; os_unfair_lock_unlock(&g_gcmLock);
        MSGCMouseRecount();
        MSLogf(@"mouse: %@ is in use - touch controls hidden while it's connected", m.vendorName ?: @"mouse");
    });
}
static void MSAttachMouse(GCMouse *m) {                       /* main thread */
    GCMouseInput *in = m.mouseInput; if (!in) return;
    if (!g_gcmMice) { g_gcmMice = [NSHashTable weakObjectsHashTable]; g_gcmUsed = [NSHashTable weakObjectsHashTable]; }
    if ([g_gcmMice containsObject:m]) return;                  /* already attached */
    [g_gcmMice addObject:m]; g_gcmConnectAt = CACurrentMediaTime();
    static dispatch_queue_t q; if (!q) q = dispatch_queue_create("cyport.mouse", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    m.handlerQueue = q;                                    /* handlers run at once, off the busy main thread */
    __weak GCMouse *wm = m; __block int moved = 0;
    in.mouseMovedHandler = ^(GCMouseInput *mi, float dx, float dy) {
        double k = MSMouseSpeed(), now = CACurrentMediaTime(), gap = now - g_gcmLastMoveAt;
        /* time between reports; pauses don't count, nor reports < 2 ms apart (AssistiveTouch hands several over in one
           burst, then nothing for 50 ms - it's the gap between bursts that needs smoothing) */
        if (gap > 0.002 && gap < 0.25) g_gcmGap = g_gcmGap > 0 ? g_gcmGap * 0.95 + gap * 0.05 : gap;
        g_gcmMoves++; g_gcmLastMoveAt = now;
        static int logged; if (logged++ < 3) MSLogf(@"mouse: motion %+.1f %+.1f", dx, dy);
        if ((dx != 0 || dy != 0) && ++moved == 3) MSGCMouseUsed(wm);
        /* play this report out over one report gap (MouseSmoothMs = fixed time instead, 0 = at once); at most 50 ms */
        static double fixed = -2; if (fixed == -2) { id v = MSConfig()[@"MouseSmoothMs"]; fixed = v ? fmax([v doubleValue], 0) / 1000 : -1; }
        double spread = fixed >= 0 ? fixed : (g_gcmGap > 0.006 ? fmin(g_gcmGap, 0.05) : 0);
        os_unfair_lock_lock(&g_gcmLock); g_gcmPending.x += dx * k; g_gcmPending.y -= dy * k;   /* GC: +y is up */
        g_gcmDrainUntil = now + spread; os_unfair_lock_unlock(&g_gcmLock);
    };
    in.leftButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) { MSGCMouseButton(NO, pressed); };
    in.rightButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) { if (pressed) MSGCMouseUsed(wm); MSGCMouseButton(YES, pressed); };
    in.middleButton.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) { if (pressed) MSGCMouseUsed(wm); MSGCMouseMiddle(pressed); };
    [in.auxiliaryButtons enumerateObjectsUsingBlock:^(GCControllerButtonInput *b, NSUInteger i, BOOL *stop) {
        b.pressedChangedHandler = ^(GCControllerButtonInput *bb, float v, BOOL pressed) {      /* the game has no use for them */
            static int n; if (pressed && n++ < 3) MSLogf(@"mouse: side button %lu (the game doesn't use side buttons)", (unsigned long)i + 4);
        };
    }];
    in.scroll.valueChangedHandler = ^(GCControllerDirectionPad *pad, float x, float y) {
        if (x == 0 && y == 0) return;
        MSGCMouseUsed(wm);
        MSMainAsync(^{ MSScrollInput(y, MSScrollNotch()); });
    };
    MSGCMouseRecount();
    MacShimSetPointerLocked(g_pointerLocked);                 /* re-evaluates prefersPointerLocked */
    MSLogf(@"mouse connected: %@ (GameController%s) - it takes over from the touch controls once it's moved", m.vendorName ?: @"mouse",
           in.middleButton ? ", middle button" : "");
    /* iPhone: iOS passes a mouse on to apps only while AssistiveTouch is on (iPad always does). Without it the mouse
       connects but nothing ever arrives - say so instead of leaving a dead mouse. */
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone && !UIAccessibilityIsAssistiveTouchRunning()) {
        long long movesAt = g_gcmMoves;
        MSAfter(2, ^{
            if (g_gcmMoves != movesAt || UIAccessibilityIsAssistiveTouchRunning()) return;
            static NSString *const tip = @"Mouse connected - on iPhone it needs AssistiveTouch:\nSettings › Accessibility › Touch › AssistiveTouch";
            MSLogf(@"mouse: AssistiveTouch is off - the iPhone keeps the mouse from apps; told the player");
            MSBanner(tip);
            MSAfter(10, ^{ if (MSBannerIs(tip)) MSBanner(nil); });
        });
    }
}
/* everything the game was told is held (keys, mouse buttons) is let go - when the app loses focus or a keyboard /
   mouse goes away mid-press, the release never comes. Main thread. */
static void MSReleaseHeldInput(const char *why) {
    int n = 0;
    for (int c = 0; c < 256; c++) if (g_keyHeld[c]) { MSKey((GCKeyCode)c, NO); n++; }
    MSHostView *h = g_hostView;
    if (h && g_gcmRight) { g_gcmRight = NO; [h msButton:NO right:YES at:MSGCMouseAt(h)]; n++; }
    if (g_gcmMiddle) { MSGCMouseMiddle(NO); n++; }
    if (g_leftBy) { int by = g_leftBy; MSLeftPress(by, NO); n++; }
    g_scrollWaiting = 0;
    if (n) MSLogf(@"input: %s - let go of %d held key(s)/button(s)", why, n);
}
/* Controller only: while a real controller is connected, no mouse, scroll or keyboard event reaches the game. The game
   switches its whole input mode (prompts, camera, menu cursor) to keyboard + mouse on any such event and back on the
   next pad input - a resting palm, an AssistiveTouch pointer or a stray key flipped it back and forth (tester: "the
   right stick sometimes acts like a mouse", "START takes a long time"). Start screen switch "Touch + mouse with
   controller" (CyPortKBMWithController) or plist KeyboardMouseWithController / TouchWithController = YES turn it off. */
static _Atomic long long g_padOnlyDropped;
static BOOL MSIsKBMEvent(NSUInteger t) { return (t >= MSLDown && t <= MSFlagsChanged) || t == MSScroll || (t >= MSODown && t <= MSODrag); }
static void MSDispatch(NSEvent *e) {
    if (!MSOnGameThread()) { MSGameAsync(^{ MSDispatch(e); }); return; }    /* touch / mouse / keys come from the main thread */
    if (MSIsKBMEvent(e.type) && MSPadOnly() && !e.msTyped && !g_ovCapture /* CET overlay */) {
        if (g_padOnlyDropped++ < 3) MSLogf(@"controller only: event type %lu not sent to the game (a controller is connected)", (unsigned long)e.type);
        return;
    }
    NSArray *ms; @synchronized (g_monitors) { ms = [g_monitors copy]; }
    for (MSMonitor *m in ms) if (m.mask & (1ULL << e.type)) {
        NSEvent *in = e; e = m.handler(e);
        if (!e) { static int n; if (n++ < 12) MSLogf(@"event type %lu swallowed by the game's event monitor", (unsigned long)in.type); return; }
    }
    [(NSApplication *)NSApp sendEvent:e];
}

/* ---------------------------------------------------------------- Metal: macOS-only multi-GPU observer API (iPad has exactly one GPU) */
NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id<NSObject> __autoreleasing *observer, void (^handler)(id<MTLDevice>, NSString *)) {
    if (observer) *observer = [NSObject new];
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); return d ? @[ d ] : @[];
}
void MTLRemoveDeviceObserver(id<NSObject> observer) {}

/* ---------------------------------------------------------------- data folder + Mac-like system values (dyld interpose) */
/* The retargeting tool re-points the game's imports of _NSGetExecutablePath and _sysctlbyname at the two functions below. */

static NSString *const kBookmarkKey = @"MacShimDataBookmark2";      /* "play from SSD" choice */
static NSString *const kImportSrcKey = @"MacShimImportSource";       /* folder being imported, to resume */
static NSString *g_root; static NSURL *g_scopedURL; static BOOL g_external, g_hadBookmark;

static BOOL MSLooksLikeGameFolder(NSString *p) {
    NSFileManager *fm = NSFileManager.defaultManager; BOOL isDir = NO;
    for (NSString *n in @[ @"archive", @"engine", @"r6" ])
        if (![fm fileExistsAtPath:[p stringByAppendingPathComponent:n] isDirectory:&isDir] || !isDir) return NO;
    return YES;
}
static NSString *MSInternalRoot(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Cyberpunk 2077"];
}
/* an import writes here and is renamed to MSInternalRoot() only once every file is complete */
static NSString *MSImportRoot(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"Cyberpunk 2077 (importing)"];
}
/* the saved external folder with access started, or nil while it can't be reached (SSD unplugged / still mounting) */
static NSURL *MSResolveBookmarkKey(NSString *key) {
    NSData *bm = [NSUserDefaults.standardUserDefaults dataForKey:key]; if (!bm) return nil;
    BOOL stale = NO; NSURL *u = [NSURL URLByResolvingBookmarkData:bm options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    if (!u) return nil;
    [u startAccessingSecurityScopedResource];             /* keep access for the whole session */
    if (!MSLooksLikeGameFolder(u.path)) { [u stopAccessingSecurityScopedResource]; return nil; }
    if (stale) { NSData *nb = [u bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil]; if (nb) [NSUserDefaults.standardUserDefaults setObject:nb forKey:key]; }
    return u;
}
static NSURL *MSResolveBookmark(void) { return MSResolveBookmarkKey(kBookmarkKey); }
static NSString *MSDataRoot(void) {            /* nil => setup screen (import / pick SSD folder) */
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        g_hadBookmark = [NSUserDefaults.standardUserDefaults dataForKey:kBookmarkKey] != nil;
        /* a copy in the app's own Documents (imported, or copied in with the Files app) wins: no drive to drop off the bus */
        if (MSLooksLikeGameFolder(MSInternalRoot())) { g_root = MSInternalRoot(); return; }
        if ([NSFileManager.defaultManager fileExistsAtPath:MSImportRoot()]) return;     /* unfinished import: setup resumes it */
        /* right after the SSD is plugged in (or re-enumerates) iOS needs a few seconds to mount it */
        for (int i = 0; g_hadBookmark && i < 16; i++) {
            NSURL *u = MSResolveBookmark();
            if (u) { g_scopedURL = u; g_root = u.path; g_external = YES; break; }
            usleep(500000);
        }
    });
    return g_root;
}
static NSDictionary *MSConfig(void) {
    static NSDictionary *c; static dispatch_once_t o;
    dispatch_once(&o, ^{
        NSString *p = [(MSDataRoot() ?: MSInternalRoot()) stringByAppendingPathComponent:@"macshim.plist"];
        c = [NSDictionary dictionaryWithContentsOfFile:p];
        if (!c) c = [NSDictionary dictionaryWithContentsOfFile:[MSInternalRoot() stringByAppendingPathComponent:@"macshim.plist"]] ?: @{};
    });
    return c;
}

/* ---- first-run screen: import the game into the app (copy), or play it from a folder on an external SSD ---- */
static uint64_t MSFreeBytes(NSString *path) {
    NSDictionary *v = [[NSURL fileURLWithPath:path] resourceValuesForKeys:@[ NSURLVolumeAvailableCapacityForImportantUsageKey ] error:nil];
    NSNumber *n = v[NSURLVolumeAvailableCapacityForImportantUsageKey];
    if (n.longLongValue > 0) return n.unsignedLongLongValue;
    return [[NSFileManager.defaultManager attributesOfFileSystemForPath:path error:nil][NSFileSystemFreeSize] unsignedLongLongValue];
}
static NSString *MSGB(uint64_t b) { return [NSString stringWithFormat:@"%.1f GB", b / 1e9]; }

@interface MSSetupVC : UIViewController <UIDocumentPickerDelegate>
@property(nonatomic, strong) UILabel *info, *status; @property(nonatomic, strong) UIProgressView *bar;
@property(nonatomic, strong) UIButton *importBtn, *ssdBtn, *storeBtn; @property(nonatomic) BOOL pickForSSD, copying;
@end
@implementation MSSetupVC
- (void)viewDidLoad {
    [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor;
    UILabel *title = [UILabel new]; title.text = @"CyPort"; title.font = [UIFont boldSystemFontOfSize:30]; title.textColor = UIColor.whiteColor;
    _info = [UILabel new]; _info.numberOfLines = 0; _info.textColor = [UIColor colorWithWhite:0.8 alpha:1]; _info.font = [UIFont systemFontOfSize:17];
    _importBtn = [UIButton buttonWithType:UIButtonTypeSystem]; _importBtn.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [_importBtn addTarget:self action:@selector(importTapped) forControlEvents:UIControlEventTouchUpInside];
    _ssdBtn = [UIButton buttonWithType:UIButtonTypeSystem]; [_ssdBtn setTitle:@"Play from the SSD instead (no copy, experimental)…" forState:UIControlStateNormal];
    _ssdBtn.titleLabel.font = [UIFont systemFontOfSize:15]; [_ssdBtn addTarget:self action:@selector(ssdTapped) forControlEvents:UIControlEventTouchUpInside];
    _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault]; _bar.hidden = YES;
    _status = [UILabel new]; _status.numberOfLines = 0; _status.textColor = UIColor.systemOrangeColor; _status.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
    /* sign in to Steam / GOG / Epic and download the game data (shim/StoresUI.swift) */
    _storeBtn = [UIButton buttonWithType:UIButtonTypeSystem]; _storeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:20];
    [_storeBtn setTitle:@"Download from Steam, GOG or Epic…" forState:UIControlStateNormal];
    [_storeBtn addTarget:self action:@selector(storeTapped) forControlEvents:UIControlEventTouchUpInside];
    _storeBtn.hidden = NSClassFromString(@"MSStoreUI") == nil;
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[ title, _info, _storeBtn, _importBtn, _ssdBtn, _bar, _status ]];   /* "play from SSD" is back (tester #23: fine on 2.5); reads from it stay throttled */
    st.axis = UILayoutConstraintAxisVertical; st.spacing = 20; st.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor], [st.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [st.widthAnchor constraintLessThanOrEqualToConstant:560], [st.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24] ]];
    BOOL resume = [NSFileManager.defaultManager fileExistsAtPath:MSImportRoot()];
    _info.text = resume
        ? @"The game import didn't finish. Plug in the SSD and tap Continue - files that are already copied are skipped."
        : @"Download the game from the store you bought it on (Steam, GOG or Epic), or import it: pick the \"Cyberpunk 2077\" folder (with archive, engine and r6 inside), e.g. on your SSD. "
          @"It is copied to this iPhone (about 61 GB). Keep the app open while it copies.\n\n"
          @"You can also copy the \"Cyberpunk 2077\" folder yourself with the Files app into On My iPhone > this app.";
    [_importBtn setTitle:resume ? @"Continue import" : @"Import game…" forState:UIControlStateNormal];
    _ssdBtn.hidden = resume;
}
- (void)importTapped {
    if (_copying) return;
    NSURL *src = [NSFileManager.defaultManager fileExistsAtPath:MSImportRoot()] ? MSResolveBookmarkKey(kImportSrcKey) : nil;
    if (src) { [self startImportFrom:src]; return; }      /* resume without asking again */
    _pickForSSD = NO; [self pick];
}
- (void)storeTapped {
    if (_copying) return;
    Class c = NSClassFromString(@"MSStoreUI"); if (!c) return;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    UIViewController *vc = ((UIViewController *(*)(id, SEL, NSString *, NSString *, NSString *))objc_msgSend)(c,
        NSSelectorFromString(@"makeWithDownloadRoot:internalRoot:bookmarkKey:"),
        [docs stringByAppendingPathComponent:@"Cyberpunk 2077 (downloading)"], MSInternalRoot(), kBookmarkKey);
    MSLogf(@"store screen opened");
    [self presentViewController:vc animated:YES completion:nil];
}
- (void)ssdTapped { if (!_copying) { _pickForSSD = YES; [self pick]; } }
- (void)pick {
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeFolder ]];
    p.delegate = self; p.allowsMultipleSelection = NO; [self presentViewController:p animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *u = urls.firstObject; if (!u) return; [u startAccessingSecurityScopedResource];
    if (!MSLooksLikeGameFolder(u.path)) {
        NSString *sub = [u.path stringByAppendingPathComponent:@"Cyberpunk 2077"];     /* user picked the parent by mistake */
        if (MSLooksLikeGameFolder(sub)) u = [NSURL fileURLWithPath:sub isDirectory:YES];
        else { _status.text = @"That folder doesn't contain archive, engine and r6. Pick the \"Cyberpunk 2077\" folder itself."; [u stopAccessingSecurityScopedResource]; return; }
    }
    {   /* a Windows copy (Steam / GOG / Epic for PC): a different build, and no Mac shaders - the game can't run it */
        NSFileManager *fm = NSFileManager.defaultManager;
        if ([fm fileExistsAtPath:[u.path stringByAppendingPathComponent:@"archive/pc"]] && ![fm fileExistsAtPath:[u.path stringByAppendingPathComponent:@"archive/Mac"]]) {
            MSLogf(@"setup: picked folder is a Windows copy (archive/pc, no archive/Mac) - not imported");
            _status.text = @"That's the Windows version of the game. CyPort needs the Mac version's files, which come with your Steam or GOG purchase: tap \"Download from Steam, GOG or Epic…\", or copy the Mac version from a Mac.";
            [u stopAccessingSecurityScopedResource]; return;
        }
    }
    NSError *e = nil; NSData *bm = [u bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&e];
    if (!_pickForSSD) {
        if (bm) [NSUserDefaults.standardUserDefaults setObject:bm forKey:kImportSrcKey];
        [self startImportFrom:u]; return;
    }
    if (!bm) { _status.text = [NSString stringWithFormat:@"Couldn't remember that folder: %@", e.localizedDescription]; return; }
    [NSUserDefaults.standardUserDefaults setObject:bm forKey:kBookmarkKey]; [NSUserDefaults.standardUserDefaults synchronize];
    [self done:@"Folder saved" msg:@"Open the app again to start the game."];
}
- (void)done:(NSString *)t msg:(NSString *)m {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { exit(0); }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)ui:(void (^)(void))b { MSMainAsync(b); }
- (void)startImportFrom:(NSURL *)src {
    _copying = YES; _importBtn.enabled = NO; _ssdBtn.hidden = YES; _bar.hidden = NO; _status.textColor = UIColor.lightGrayColor;
    _status.text = @"Scanning the game folder…";
    UIApplication.sharedApplication.idleTimerDisabled = YES;              /* screen lock would suspend the copy */
    NSString *from = src.path, *to = MSImportRoot();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = [self copyFrom:from to:to];
        [self ui:^{
            self.copying = NO; UIApplication.sharedApplication.idleTimerDisabled = NO;
            if (!err) { [self done:@"Game imported" msg:@"Open the app again to start the game. You can unplug the SSD."]; return; }
            self.status.textColor = UIColor.systemOrangeColor; self.status.text = err;
            self.importBtn.enabled = YES; [self.importBtn setTitle:@"Continue import" forState:UIControlStateNormal];
        }];
    });
}
/* returns nil on success, else a message for the user; resumable: complete files are skipped, partial ones appended */
- (NSString *)copyFrom:(NSString *)from to:(NSString *)to {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *rel = [NSMutableArray array]; NSMutableArray<NSNumber *> *sizes = [NSMutableArray array];
    uint64_t total = 0, have = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:from];
    for (NSString *r in en) {
        if ([r.lastPathComponent isEqualToString:@".DS_Store"] || [r.lastPathComponent hasPrefix:@"._"]) continue;
        NSDictionary *a = en.fileAttributes;
        if (![a.fileType isEqualToString:NSFileTypeRegular]) continue;
        uint64_t sz = a.fileSize; [rel addObject:r]; [sizes addObject:@(sz)]; total += sz;
        NSDictionary *d = [fm attributesOfItemAtPath:[to stringByAppendingPathComponent:r] error:nil];
        if (d) have += MIN(d.fileSize, sz);
    }
    if (!rel.count) return @"Couldn't read the game folder. Is the SSD still plugged in?";
    uint64_t freeB = MSFreeBytes(NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject);
    if (total - have > freeB)                  /* no margin: iOS frees purgeable space as we write, and ENOSPC below stops cleanly + resumes */
        return [NSString stringWithFormat:@"Not enough space on this iPhone: the game needs %@ more, only %@ free.", MSGB(total - have), MSGB(freeB)];
    MSLogf(@"import: %lu files, %.1f GB, %.1f GB already there", (unsigned long)rel.count, total / 1e9, have / 1e9);
    [fm createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:nil];

    const size_t CH = 8 << 20; char *buf = malloc(CH);
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent(), lastUI = 0; uint64_t start = have; NSString *err = nil;
    for (NSUInteger i = 0; i < rel.count && !err; i++) @autoreleasepool {
        NSString *s = [from stringByAppendingPathComponent:rel[i]], *d = [to stringByAppendingPathComponent:rel[i]];
        uint64_t sz = sizes[i].unsignedLongLongValue;
        uint64_t off = [[fm attributesOfItemAtPath:d error:nil] fileSize];
        if (off == sz && [fm fileExistsAtPath:d]) continue;
        if (off > sz) { [fm removeItemAtPath:d error:nil]; have -= sz; off = 0; }
        [fm createDirectoryAtPath:d.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        int in = open(s.fileSystemRepresentation, O_RDONLY), out = open(d.fileSystemRepresentation, O_WRONLY | O_CREAT, 0644);
        if (in < 0 || out < 0) { err = [NSString stringWithFormat:@"Couldn't open %@ (%s). Is the SSD still plugged in?", rel[i].lastPathComponent, strerror(errno)]; }
        else {
            fcntl(in, F_NOCACHE, 1); fcntl(out, F_NOCACHE, 1);
            lseek(in, off, SEEK_SET); lseek(out, off, SEEK_SET);
            while (off < sz) {
                ssize_t n = read(in, buf, (size_t)MIN((uint64_t)CH, sz - off));
                if (n <= 0) { err = [NSString stringWithFormat:@"Reading %@ failed (%s) - the SSD probably disconnected. Plug it back in and tap Continue.", rel[i].lastPathComponent, n < 0 ? strerror(errno) : "end of file"]; break; }
                ssize_t w = 0; while (w < n) { ssize_t k = write(out, buf + w, n - w); if (k <= 0) break; w += k; }
                if (w < n) { err = [NSString stringWithFormat:@"Writing failed (%s). Is the iPhone full?", strerror(errno)]; break; }
                off += n; have += n;
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - lastUI > 0.5) {
                    lastUI = now; double rate = (have - start) / MAX(now - t0, 0.1);
                    int eta = rate > 0 ? (int)((total - have) / rate) : 0;
                    NSString *t = [NSString stringWithFormat:@"%@ of %@  ·  %.0f MB/s  ·  %d min left\n%@", MSGB(have), MSGB(total), rate / 1e6, eta / 60 + 1, rel[i].lastPathComponent];
                    float p = (float)((double)have / total);
                    [self ui:^{ self.status.text = t; self.bar.progress = p; }];
                }
            }
        }
        if (in >= 0) close(in);
        if (out >= 0) { fsync(out); close(out); }
    }
    free(buf);
    if (err) { MSLogf(@"import stopped: %@", err); return err; }
    NSError *e = nil;
    if ([fm fileExistsAtPath:MSInternalRoot()]) [fm removeItemAtPath:MSInternalRoot() error:nil];      /* incomplete leftovers */
    if (![fm moveItemAtPath:to toPath:MSInternalRoot() error:&e]) return [NSString stringWithFormat:@"Couldn't finish: %@", e.localizedDescription];
    [@"ok\n" writeToFile:[MSInternalRoot() stringByAppendingPathComponent:@".copy-complete"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kImportSrcKey];
    MSLogf(@"import complete");
    return nil;
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }  /* laid out sideways (Info.plist also lists upright, for the Duo) */
@end
@interface MSSetupDelegate : UIResponder <UIApplicationDelegate> @property(nonatomic, strong) UIWindow *window; @end
@implementation MSSetupDelegate
- (BOOL)msWaitForScene { return YES; }
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)o {
    if (!MSAppScene()) return YES;                    /* MSSceneDelegate calls this again once the scene is there */
    self.window = [[UIWindow alloc] initWithWindowScene:MSAppScene()]; self.window.rootViewController = [MSSetupVC new]; [self.window makeKeyAndVisible]; return YES;
}
@end
static void MSRunSetup(void) {                  /* replaces the game's startup; the user reopens the app afterwards */
    MSLogf(@"showing first-run folder picker");
    int argc = *_NSGetArgc(); char **argv = *_NSGetArgv();
    @autoreleasepool { UIApplicationMain(argc, argv, nil, NSStringFromClass([MSSetupDelegate class])); }
    exit(0);
}
/* ---- UIKit first, game second ---- */
static void *g_gameMain;                        /* main() of the game, from LC_MAIN */
static BOOL MSCalledFromGameMain(void *ret) {
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        const struct mach_header_64 *h = (const struct mach_header_64 *)MSGameHeader();
        const struct load_command *lc = (const struct load_command *)(h + 1);
        if (!g_gameMain) for (uint32_t i = 0; h && i < h->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize))
            if (lc->cmd == LC_MAIN) g_gameMain = (char *)h + ((const struct entry_point_command *)lc)->entryoff;
    });
    return g_gameMain && (char *)ret >= (char *)g_gameMain && (char *)ret < (char *)g_gameMain + 0x80;
}
@interface MSBootVC : UIViewController @end
@implementation MSBootVC
- (void)viewDidLoad {
    [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor;
    UILabel *l = [UILabel new]; l.text = @"Loading…"; l.textColor = [UIColor colorWithWhite:0.7 alpha:1]; l.font = [UIFont systemFontOfSize:17];
    UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    sp.color = UIColor.whiteColor; [sp startAnimating];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[ sp, l ]]; st.axis = UILayoutConstraintAxisVertical; st.spacing = 12;
    st.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:st];
    [NSLayoutConstraint activateConstraints:@[ [st.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor], [st.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor] ]];
}
- (BOOL)prefersStatusBarHidden { return YES; }
@end
/* call main(argc, argv, envp, NULL) with sp = stackTop; restores sp afterwards */
static int MSMainTrampoline(void *gameMain) {
    return ((int (*)(int, char **, char **, const char **))gameMain)(*_NSGetArgc(), *_NSGetArgv(), *_NSGetEnviron(), NULL);
}
int MSSwitchStack(void *arg, void *top, int (*fn)(void *));
__asm__(".text\n.p2align 2\n.globl _MSSwitchStack\n_MSSwitchStack:\n"
        "  stp x29, x30, [sp, #-32]!\n  str x19, [sp, #16]\n  mov x29, sp\n"
        "  mov x19, sp\n  mov sp, x1\n  blr x2\n  mov sp, x19\n"
        "  ldr x19, [sp, #16]\n  ldp x29, x30, [sp], #32\n  ret\n");
static int MSCallOnStack(void *top, void *gameMain) { return MSSwitchStack(gameMain, (void *)((uintptr_t)top & ~(uintptr_t)15), MSMainTrampoline); }

/* ---------------------------------------------------------------- start screen: resolution + Play
 * The game no longer starts by itself: this screen comes first. Resolution = render size offered to the game as the
 * display mode (screen size x 1, 1.5, 2 or 3 = native) and written into its UserSettings.json; dynamic resolution is
 * the game's own DRS (it renders at 50-65 % of the resolution while on). Choices are kept in NSUserDefaults. */
static const double g_modeScales[] = { 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3 };
#define MS_NMODES 8
#define MS_DEFAULT_MODE 3                                  /* 1.5x = 1434x660 on a 16 Pro Max (first run: low settings) */
int MacShimModeCount(void) { return MS_NMODES; }
double MacShimModeScale(int i) { return i >= 0 && i < MS_NMODES ? g_modeScales[i] : 1; }
int MacShimCurrentMode(void) {
    NSNumber *n = MSConfig()[@"ResMode"] ?: [NSUserDefaults.standardUserDefaults objectForKey:@"MacShimResMode2"];   /* plist override for tests */
    int i = n ? n.intValue : MS_DEFAULT_MODE; return i >= 0 && i < MS_NMODES ? i : MS_DEFAULT_MODE;
}
static NSString *MSModeName(int i) {
    double w, h; MacShimScreenInfo(&w, &h, 0, 0);
    return [NSString stringWithFormat:@"%zux%zu", (size_t)(w * g_modeScales[i] + 0.5), (size_t)(h * g_modeScales[i] + 0.5)];   /* rounded like the game */
}
/* start-screen choices (NSUserDefaults) */
static NSArray *g_upscalers, *g_upQuality, *g_fpsChoices;
static NSInteger MSPref(NSString *k, NSInteger def) { NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:k]; return n ? n.integerValue : def; }
static void MSInitChoices(void) {
    static dispatch_once_t o; dispatch_once(&o, ^{
        g_upscalers = @[ @"Off", @"FSR2", @"FSR3", @"MetalFX" ];
        g_upQuality = @[ @"Auto", @"Quality", @"Balanced", @"Performance" ];
        g_fpsChoices = @[ @30, @40, @60 ];
    });
}
/* set a UserSettings.json option: value, and index when the option lists its values */
static void MSSetOpt(NSMutableDictionary *o, id value) {
    o[@"value"] = value;
    NSArray *vals = o[@"values"];
    if ([vals isKindOfClass:NSArray.class] && [value isKindOfClass:NSString.class]) { NSUInteger k = [vals indexOfObject:value]; if (k != NSNotFound) o[@"index"] = @(k); }
}
/* keys: which start-screen choices to write ("up" "q" "fps" "fg" "drs"; nil = all). The resolution is always written
   (the game is offered only that mode). Everything else stays as the game saved it, so in-game settings survive a
   restart. First run (no UserSettings.json yet): the bundled DefaultUserSettings.json (every graphics option at its
   lowest) is copied in first and all choices are written. */
/* text edit of one option in UserSettings.json: its "value" (and "index" when >= 0); value nil = only read. NO if the
   option or its value isn't there. The current value is returned through `was`. */
static BOOL MSTextSetOption(NSMutableString *txt, NSString *name, NSString *value, NSInteger index, NSString **was) {
    NSRange nr = [txt rangeOfString:[NSString stringWithFormat:@"\"name\"\\s*:\\s*\"%@\"", name] options:NSRegularExpressionSearch];
    if (nr.location == NSNotFound) return NO;
    NSRange open = [txt rangeOfString:@"{" options:NSBackwardsSearch range:NSMakeRange(0, nr.location)];
    NSRange close = [txt rangeOfString:@"}" options:0 range:NSMakeRange(nr.location, txt.length - nr.location)];
    if (open.location == NSNotFound || close.location == NSNotFound) return NO;
    NSRange obj = NSMakeRange(open.location, close.location - open.location + 1);
    NSRegularExpression *vre = [NSRegularExpression regularExpressionWithPattern:@"(\"value\"\\s*:\\s*\")([^\"]*)(\")" options:0 error:nil];
    NSTextCheckingResult *vm = [vre firstMatchInString:txt options:0 range:obj];
    if (!vm) return NO;
    if (was) *was = [txt substringWithRange:[vm rangeAtIndex:2]];
    if (!value) return YES;
    if (index >= 0) {                                          /* the index first: it sits after the value, ranges stay valid */
        NSRegularExpression *ire = [NSRegularExpression regularExpressionWithPattern:@"(\"index\"\\s*:\\s*)(\\d+)" options:0 error:nil];
        NSTextCheckingResult *im = [ire firstMatchInString:txt options:0 range:obj];
        if (im && [im rangeAtIndex:2].location > [vm rangeAtIndex:2].location) [txt replaceCharactersInRange:[im rangeAtIndex:2] withString:[NSString stringWithFormat:@"%ld", (long)index]];
    }
    [txt replaceCharactersInRange:[vm rangeAtIndex:2] withString:value];
    return YES;
}
/* ---------------------------------------------------------------- frame pacing
 * The frame rate is the game's own setting (Settings > Graphics: VSync / Maximum FPS). macshim.plist FrameRate = 30 / 40 / 60
 * makes CyPort hold it instead (a test aid).
 * 30/40/60 are whole multiples of the 120 Hz ProMotion refresh (4/3/2 refreshes), so every frame stays on screen
 * equally long - an uncapped 45-55 FPS looks less smooth than a steady 40 and heats the phone up faster.
 * Two parts: the game's render thread is held to the beat in nextDrawable (a frame limiter: less CPU/GPU work, less
 * heat), and each present asks Metal to keep the previous frame up for one beat (even frame times on the display). */
static _Atomic double g_paceT;                      /* seconds per frame CyPort holds the game to, 0 = not pacing */
static int g_paceMode = -1;                         /* 0 game, 1 auto, 30/40/60 fixed */
static _Atomic int g_paceFPS;                       /* what g_paceT means, for the overlay/log */
static int MSFrameRateChoice(void) {
    id c = MSConfig()[@"FrameRate"]; return [c respondsToSelector:@selector(intValue)] ? [c intValue] : 0;
}
static void MSPaceSet(int fps, NSString *why) {
    double t = fps > 0 ? 1.0 / fps : 0; if (t == g_paceT) return;
    g_paceT = t; g_paceFPS = fps;
    MSLogf(@"frame pacing: %@ (%@)", fps > 0 ? [NSString stringWithFormat:@"%d FPS", fps] : @"off", why);
}
/* Menus at most 60 FPS. With VSync Off / 120 (what smooth pacing's first run sets) the main menu, pause menu, map and
 * inventory ran at 120 FPS: logs showed the phone thermal HOT (throttling) 40 s after launch, before a save had even
 * loaded, so every session started its gameplay already throttled. A menu gains nothing from 120 FPS. While the game
 * has the pointer free (not gameplay: menus, map, loading screens) CyPort holds it to MenuFPS (macshim.plist, default
 * 60, 0 = off) when the game's own cap is faster; the screen drops to 60 Hz too. Gameplay keeps the game's / smooth
 * pacing's frame rate. */
static _Atomic double g_gameMinDur;
/* thermal state, read from iOS at most every 0.5 s (callers run every frame, on several threads) */
static int MSThermalLevel(void) {
    static _Atomic double at = -1; static _Atomic int v;
    double now = CACurrentMediaTime();
    if (now - at > 0.5) { at = now; v = (int)NSProcessInfo.processInfo.thermalState; }
    return v;
}
/* GPU time per frame from the last GPU sample (every 30 s) and the pacing step it was taken at - smooth pacing reads it */
static _Atomic double g_gpuFrameMs, g_gpuFrameAt, g_gpuPrevMs, g_gpuPrevAt; static _Atomic int g_gpuFramePace, g_gpuPrevPace;
/* Hot phone (thermal serious or worse): menus at most MenuFPSHot (default 30) instead of MenuFPS - the pause menu,
   map and loading screens are where a throttling phone can cool down a little. */
static double MSMenuCapT(void) {
    static double t = -1, th = -1;
    if (t < 0) { double f = MSCfgD(@"MenuFPS", 60), fh = MSCfgD(@"MenuFPSHot", 30); t = f >= 10 ? 1.0 / f : 0; th = fh >= 10 ? 1.0 / fh : t; }
    if (t <= 0 || th <= t || MSThermalLevel() < NSProcessInfoThermalStateSerious) return t;
    return th;
}
static double MSPaceNow(void) {                      /* the frame time CyPort holds the game to right now (0 = none) */
    double T = g_paceT, m = MSMenuCapT();
    if (m <= 0 || g_pointerLocked || g_inBackground) return T;
    if (g_gameMinDur >= m - 0.0005) return T;       /* the game's own cap (VSync 60/40/30) is already that slow */
    return T > m ? T : m;
}
static void MSPaceWait(void) {                      /* nextDrawable, on the game's render thread */
    double T = MSPaceNow(); static __thread uint64_t next;
    static int menu = -1, said; int nowMenu = T > 0 && T != g_paceT ? (int)lround(1 / T) : 0;
    if (nowMenu != menu) { if (menu >= 0 && said++ < 30) MSLogf(@"frame pacing: %@", nowMenu ? [NSString stringWithFormat:@"menu - at most %d FPS%s", nowMenu, MSThermalLevel() >= NSProcessInfoThermalStateSerious ? " (phone is hot)" : ""] : (g_pointerLocked ? @"gameplay - menu cap off" : @"menu cap not needed (the game's own cap is lower)")); menu = nowMenu; }
    if (T <= 0) { next = 0; return; }
    static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
    uint64_t per = (uint64_t)(T * 1e9 * tb.denom / tb.numer), early = (uint64_t)(0.0007 * 1e9 * tb.denom / tb.numer);
    uint64_t now = mach_absolute_time();
    if (!next || now > next + per) next = now;      /* first frame, or more than a frame late: new beat from now */
    else if (now + early < next) mach_wait_until(next - early);
    next += per;
}

/* unquoted values (bool/int): "value": true / "value": 30 */
static BOOL MSTextSetRaw(NSMutableString *txt, NSString *name, NSString *value, NSString **was) {
    NSRange nr = [txt rangeOfString:[NSString stringWithFormat:@"\"name\"\\s*:\\s*\"%@\"", name] options:NSRegularExpressionSearch];
    if (nr.location == NSNotFound) return NO;
    NSRange open = [txt rangeOfString:@"{" options:NSBackwardsSearch range:NSMakeRange(0, nr.location)];
    NSRange close = [txt rangeOfString:@"}" options:0 range:NSMakeRange(nr.location, txt.length - nr.location)];
    if (open.location == NSNotFound || close.location == NSNotFound) return NO;
    NSRegularExpression *vre = [NSRegularExpression regularExpressionWithPattern:@"(\"value\"\\s*:\\s*)([^,\\s}\"]+)" options:0 error:nil];
    NSTextCheckingResult *vm = [vre firstMatchInString:txt options:0 range:NSMakeRange(open.location, close.location - open.location + 1)];
    if (!vm) return NO;
    NSString *old = [txt substringWithRange:[vm rangeAtIndex:2]]; if (was) *was = old;
    if (!value || [old isEqualToString:value]) return NO;
    [txt replaceCharactersInRange:[vm rangeAtIndex:2] withString:value]; return YES;
}
/* at Play: pick the pacing mode and set the game's own frame limiter to match (it sleeps early in the frame, which
   keeps input latency low; CyPort's limiter only steps in below it, e.g. Auto dropping to 30). Frame generation
   presents made-up frames in between, so with it on CyPort leaves pacing to the game. */
static BOOL MSApplyFrameRate(NSMutableString *txt) {
    int c = MSFrameRateChoice(); if (c != 30 && c != 40 && c != 60) c = 0;
    NSString *fg = nil, *fg3 = nil; MSTextSetOption(txt, @"FrameGeneration", nil, -1, &fg); MSTextSetRaw(txt, @"FSR3_FrameGeneration", nil, &fg3);
    BOOL frameGen = (fg && ![fg isEqualToString:@"Off"]) || [fg3 isEqualToString:@"true"];
    if (frameGen && c) { MSLogf(@"frame rate: frame generation is on - pacing left to the game"); c = 0; }
    g_paceMode = c;
    if (!c) { MSPaceSet(0, @"the game's own setting"); return NO; }
    BOOL ch = MSTextSetRaw(txt, @"MaximumFPS_OnOff", @"true", NULL);
    ch |= MSTextSetRaw(txt, @"MaximumFPS_Value", [NSString stringWithFormat:@"%d", c], NULL);
    MSPaceSet(c, @"macshim.plist FrameRate");
    return ch;
}
/* ---------------------------------------------------------------- open-world streaming (engine/config/platform/mac/user.ini)
 * The engine streams the city in on the game thread: by default up to 12 ms and 300 nodes per frame (Streaming/
 * TimeLimitStreamedPerFrame, MaxNodesPerFrame - defaults read from the exe's config table at 0x106b47af0). Tuned for a
 * desktop CPU; on a phone (throttled, at 30 FPS = 33 ms per frame) that much in one frame is the FPS drop you see while
 * driving. Spread over more frames instead: steadier frame times, things appear a little later. Loading screens keep
 * the engine's own limits. The file is CyPort's while its first line says so; StreamingTweaks = NO removes it. */
static void MSWriteStreamingIni(void) {
    NSString *root = g_root; if (!root) return;
    NSString *dir = [root stringByAppendingPathComponent:@"engine/config/platform/mac"], *p = [dir stringByAppendingPathComponent:@"user.ini"];
    NSString *mark = @"; CyPort performance settings";
    NSString *old = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    if (old && ![old hasPrefix:mark]) { MSLogf(@"streaming: %@ is the user's own - left alone", p.lastPathComponent); return; }
    if ([MSConfig()[@"StreamingTweaks"] isEqual:@NO]) { if (old) [NSFileManager.defaultManager removeItemAtPath:p error:nil]; MSLogf(@"streaming: engine defaults (StreamingTweaks = NO)"); return; }
    double ms = MSCfgD(@"StreamingMsPerFrame", 6); long nodes = (long)MSCfgD(@"StreamingNodesPerFrame", 200);
    NSMutableString *ini = [NSMutableString stringWithFormat:@"%@ (written by CyPort at every start - delete this line to keep your own edits)\n"
                     "; engine defaults 12 ms / 300 nodes per frame; spread over more frames for steadier FPS in the open world\n"
                     "[Streaming]\nTimeLimitStreamedPerFrame = %.1f\nMaxNodesPerFrame = %ld\n", mark, ms, nodes];
    /* "Extra performance" on the start screen (CyPortGraphicsTrim, plist GraphicsTrim): effects the game's own Low
       still draws, off through the engine's feature switches. GPU time each one saved in a city scene, measured by
       CyPort-Android (same Mac build, Adreno GPU): volumetric fog + clouds ~6.7 ms, SSAO + GI ~4.7 ms, post effects
       ~1.2 ms, screen-space reflections ~1 ms, the sharpening pass after TAA ~0.3 ms. GI off also saves ~150 MB of
       GPU memory. 1 = Lighter, 2 = Potato. */
    long trim = (long)MSCfgD(@"GraphicsTrim", [NSUserDefaults.standardUserDefaults integerForKey:@"CyPortGraphicsTrim"]);
    if (trim > 0) {
        NSMutableArray *off = [@[ @"VolumetricFog", @"SSAO", @"ConstrastAdaptiveSharpening" ] mutableCopy];    /* (sic: the engine's spelling) */
        if (trim > 1) [off addObjectsFromArray:@[ @"DistantVolFog", @"VolumetricClouds", @"DistantGI", @"ScreenSpaceReflection",
                                                   @"ScreenSpacePlanarReflection", @"Bloom", @"DepthOfField", @"MotionBlur",
                                                   @"ChromaticAberration", @"FilmGrain", @"Vignette", @"ImageBasedFlares",
                                                   @"DistantShadows", @"ContactShadows",
                                                   /* 2026-12: shadows of street lamps / signs (the ~20 64x64 + 12 128x128 shadow
                                                      passes per city frame), heat haze and screen-space rain, skin
                                                      subsurface scattering - all drawn every frame */
                                                   @"LocalShadows", @"ScreenSpaceHeatHaze", @"ScreenSpaceRain", @"CharacterSubsurfaceScattering" ]];
        /* 3 = Lowest: no sun shadows either - on Potato the cascade map (2048x2048) was still loaded + stored ~6 times a
           frame (~190 MB of memory traffic, log 2026-12-14) */
        /* ... and dynamic decals (bullet holes, blood, scorch marks): in heavy frames they added up to ~38 pairs of
           full-screen G-buffer passes (log 2026-12-14: 39 ms frames, ~250 MB extra traffic) - the FPS drops in fights */
        if (trim > 2) [off addObjectsFromArray:@[ @"CascadeShadows", @"DynamicDecals" ]];
        NSString *tier = trim > 2 ? @"Lowest" : trim > 1 ? @"Potato" : @"Lighter";
        [ini appendFormat:@"; Extra performance: %@\n[Developer/FeatureToggles]\n", tier];
        for (NSString *k in off) [ini appendFormat:@"%@ = false\n", k];
        MSLogf(@"extra performance: %@ - off: %@", tier, [off componentsJoinedByString:@", "]);
    }
    /* Start screen "Fewer parked cars" (CyPortFewerCars, plist ParkedCars = share): the game parks a car on 80 % of its
       parking spots; fewer cars = less to stream in, draw and simulate while driving. Your Crowd Density (the game's
       menu) still decides pedestrians and traffic. */
    double parked = MSCfgD(@"ParkedCars", [NSUserDefaults.standardUserDefaults boolForKey:@"CyPortFewerCars"] ? 0.3 : -1);
    if (parked >= 0) { [ini appendFormat:@"[Crowd]\nBaseParkedCarProbability = %.2f\n", parked]; MSLogf(@"crowd: parked cars on %.0f%% of spots (game: 80%%)", parked * 100); }
    /* Start screen "Lighter textures" (CyPortLighterTextures, plist MipBias): with MetalFX the game reads textures up to
       2-3 mip levels sharper than the screen shows (bias log2(render/output) - 1); 0 = mips that fit the screen, less
       memory traffic per pixel (CyPort-Android: the game's frame reads Editor/MipBias every frame). */
    double mip = MSCfgD(@"MipBias", [NSUserDefaults.standardUserDefaults boolForKey:@"CyPortLighterTextures"] ? 0 : -99);
    if (mip > -99) { [ini appendFormat:@"[Editor/MipBias]\nEnableCustomMipBias = true\nForceCustomMipBias = %.2f\n", mip]; MSLogf(@"textures: mip bias %.2f (screen sharpness, no extra sharpening)", mip); }
    if ([old isEqualToString:ini]) return;
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if ([ini writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]) MSLogf(@"streaming: at most %.1f ms and %ld nodes per frame (user.ini)", ms, nodes);
    else MSLogf(@"streaming: could not write %@", p);
}
/* ---------------------------------------------------------------- steady 30 (the game's dynamic resolution)
 * Hot, the A18 Pro's GPU slows to ~1/3 of its cool speed: at a fixed MetalFX Performance (50 %) the city then takes
 * 30-40 ms of GPU per frame and drops under 30. The engine's own DRS lowers the render size every frame to hold its
 * target FPS - but the Mac build's menu stops it at 50 %, exactly where Performance already is, so it could only make
 * things heavier. Its options.json limit goes down to 25 % (DRSMinLimit), and once (CyPortSteady30) the settings are
 * set to: MetalFX Dynamic, DRS on, target 30 FPS, 35-50 % (DRSMin / DRSMax). Never above Performance (60 % made the GPU
 * hotter while the CPU was the limit, and DRS only lowers it when the GPU is); MetalFX refuses input under 1/3 of output. Changed later in the game's menu, the player's choice stays.
 * Steady30 = NO leaves all of it alone. */
static void MSPatchDRSRange(void) {
    NSString *root = g_root; if (!root) return;
    NSString *p = [root stringByAppendingPathComponent:@"r6/config/settings/platform/mac/options.json"];
    NSMutableString *t = [NSMutableString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil]; if (!t) return;
    int lim = (int)MSCfgD(@"DRSMinLimit", 25); if (lim < 10) lim = 10; if (lim > 50) lim = 50;
    NSRange nr = [t rangeOfString:@"\"name\"\\s*:\\s*\"DRS_MinResolution\"" options:NSRegularExpressionSearch]; if (nr.location == NSNotFound) return;
    NSRange close = [t rangeOfString:@"}" options:0 range:NSMakeRange(nr.location, t.length - nr.location)]; if (close.location == NSNotFound) return;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(\"min_value\"\\s*:\\s*)(\\d+)" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(nr.location, close.location - nr.location)]; if (!m) return;
    NSString *want = [NSString stringWithFormat:@"%d", lim], *old = [t substringWithRange:[m rangeAtIndex:2]];
    if ([old isEqualToString:want]) return;
    [t replaceCharactersInRange:[m rangeAtIndex:2] withString:want];
    if ([t writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]) MSLogf(@"steady 30: dynamic resolution may now go down to %@ %% (was %@ %%, options.json)", want, old);
}
static void MSRestoreDRSRange(void) {
    NSString *root = g_root; if (!root) return;
    NSString *p = [root stringByAppendingPathComponent:@"r6/config/settings/platform/mac/options.json"];
    NSMutableString *t = [NSMutableString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil]; if (!t) return;
    NSRange nr = [t rangeOfString:@"\"name\"\\s*:\\s*\"DRS_MinResolution\"" options:NSRegularExpressionSearch]; if (nr.location == NSNotFound) return;
    NSRange close = [t rangeOfString:@"}" options:0 range:NSMakeRange(nr.location, t.length - nr.location)]; if (close.location == NSNotFound) return;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(\"min_value\"\\s*:\\s*)(\\d+)" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(nr.location, close.location - nr.location)]; if (!m) return;
    if ([[t substringWithRange:[m rangeAtIndex:2]] isEqualToString:@"50"]) return;
    [t replaceCharactersInRange:[m rangeAtIndex:2] withString:@"50"]; [t writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static BOOL MSApplySteady30(NSMutableString *txt) {
    /* Measured over 4 hot city drives (2026-10-16): fixed MetalFX Performance 26.2 FPS avg (47 % of the time 28+), with the
       game's DRS 21-23 FPS even at a smaller render size - DRS itself costs frames here. So it is opt-in (Steady30 = YES),
       and the one CyPort switched on is switched back off once (CyPortDRSReverted). */
    if (![MSConfig()[@"Steady30"] boolValue]) {
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults; BOOL ch = NO;
        if ([u boolForKey:@"CyPortSteady30v2"] && ![u boolForKey:@"CyPortDRSReverted"]) {
            ch |= MSTextSetRaw(txt, @"DynamicResolutionScaling", @"false", NULL);
            NSString *q = nil; MSTextSetOption(txt, @"MetalFX", nil, -1, &q);
            if ([q isEqualToString:@"Dynamic"]) { MSTextSetOption(txt, @"MetalFX", @"Performance", 3, NULL); ch = YES; }
            ch |= MSTextSetRaw(txt, @"DRS_MinResolution", @"50", NULL);
            MSRestoreDRSRange();
            [u setBool:YES forKey:@"CyPortDRSReverted"]; [u removeObjectForKey:@"CyPortSteady30v2"];
            MSLogf(@"steady 30: dynamic resolution switched back off, MetalFX Performance (measured faster)");
        }
        return ch;
    }
    MSPatchDRSRange();
    NSString *up = nil; MSTextSetOption(txt, @"ResolutionScaling", nil, -1, &up);
    if (![up isEqualToString:@"FSR2"]) { MSLogf(@"steady 30: upscaler is %@, not MetalFX - left alone", up); return NO; }
    int lo = (int)MSCfgD(@"DRSMin", 35), hi = (int)MSCfgD(@"DRSMax", 50); lo = MAX(34, MIN(lo, 100)); hi = MAX(lo, MIN(hi, 100));   /* MetalFX: input >= 1/3 of output */
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults; BOOL ch = NO;
    if (![u boolForKey:@"CyPortSteady30v2"]) {
        ch |= MSTextSetRaw(txt, @"DynamicResolutionScaling", @"true", NULL);
        NSString *q = nil; MSTextSetOption(txt, @"MetalFX", nil, -1, &q);
        if (![q isEqualToString:@"Dynamic"]) { MSTextSetOption(txt, @"MetalFX", @"Dynamic", 5, NULL); ch = YES; }
        ch |= MSTextSetRaw(txt, @"DRS_TargetFPS", @"30", NULL);
        ch |= MSTextSetRaw(txt, @"DRS_MaxResolution", [NSString stringWithFormat:@"%d", hi], NULL);
        ch |= MSTextSetRaw(txt, @"DRS_MinResolution", [NSString stringWithFormat:@"%d", lo], NULL);
        [u setBool:YES forKey:@"CyPortSteady30v2"];
        MSLogf(@"steady 30: MetalFX dynamic resolution on, target 30 FPS, %d-%d %%", lo, hi);
    } else {                                                   /* the game clamps to its old 50 % limit when it saves */
        NSString *on = nil, *mn = nil; MSTextSetRaw(txt, @"DynamicResolutionScaling", nil, &on); MSTextSetRaw(txt, @"DRS_MinResolution", nil, &mn);
        if ([on isEqualToString:@"true"] && mn.intValue >= 50 && lo < 50) ch |= MSTextSetRaw(txt, @"DRS_MinResolution", [NSString stringWithFormat:@"%d", lo], NULL);
        MSLogf(@"steady 30: dynamic resolution %@, min %@ %%", [on isEqualToString:@"true"] ? @"on" : @"off (player's choice)", ch ? @(lo) : mn);
    }
    return ch;
}
static BOOL MSSmoothOn(void);
/* "Restore defaults" on the start screen (CyPortResetGameGraphics, set by the launcher): at the next Play the game's
   graphics and display settings go back to the bundled DefaultUserSettings.json (the phone-tuned first-run settings),
   then the first-run tweaks run again (VSync / FPS cap off for smooth pacing, MetalFX Performance, frame generation off).
   Audio, controls, key bindings, gameplay, language and subtitles are left alone. Text edits only, group by group
   (option names repeat across groups, and re-serialising the file made the game reset it - see MSApplyGameSettings). */
static NSRange MSJSONGroupRange(NSString *t, NSString *group) {            /* the {...} of the group with that group_name */
    NSRange g = [t rangeOfString:[NSString stringWithFormat:@"\"group_name\"\\s*:\\s*\"%@\"", [NSRegularExpression escapedPatternForString:group]] options:NSRegularExpressionSearch];
    if (g.location == NSNotFound) return g;
    NSUInteger n = t.length, stack[64]; int sp = 0; BOOL str = NO, esc = NO; NSUInteger open = NSNotFound; int depth = 0;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [t characterAtIndex:i];
        if (str) { if (esc) esc = NO; else if (c == '\\') esc = YES; else if (c == '"') str = NO; continue; }
        if (i == g.location && open == NSNotFound) { if (!sp) return NSMakeRange(NSNotFound, 0); open = stack[sp - 1]; depth = sp; }
        if (c == '"') str = YES;
        else if (c == '{') { if (sp < 64) stack[sp] = i; sp++; }
        else if (c == '}') { if (open != NSNotFound && sp == depth) return NSMakeRange(open, i - open + 1); sp--; if (sp < 0) return NSMakeRange(NSNotFound, 0); }
    }
    return NSMakeRange(NSNotFound, 0);
}
static int MSResetGameGraphics(NSMutableString *txt) {
    NSString *dp = [NSBundle.mainBundle pathForResource:@"DefaultUserSettings" ofType:@"json"];
    NSString *dt = dp ? [NSString stringWithContentsOfFile:dp encoding:NSUTF8StringEncoding error:nil] : nil;
    NSDictionary *dj = dt ? [NSJSONSerialization JSONObjectWithData:[dt dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
    if (![dj isKindOfClass:NSDictionary.class]) { MSLogf(@"restore defaults: no DefaultUserSettings.json in the app"); return 0; }
    NSSet *groups = [NSSet setWithArray:@[ @"/graphics/presets", @"/graphics/raytracing", @"/graphics/advanced", @"/graphics/basic", @"/graphics/performance", @"/video/display" ]];
    NSSet *skip = [NSSet setWithArray:@[ @"Resolution", @"FrameGeneration",              /* written below / by the start screen */
                                         @"MaxMonitorBrightness", @"MinMonitorBrightness", @"PaperWhiteLevel" ]];   /* HDR calibration: scales differ by version */
    int n = 0;
    for (NSDictionary *grp in dj[@"data"]) {
        NSString *gn = grp[@"group_name"]; if (![groups containsObject:gn]) continue;
        NSRange ur = MSJSONGroupRange(txt, gn), dr = MSJSONGroupRange(dt, gn);
        if (ur.location == NSNotFound || dr.location == NSNotFound) continue;
        NSMutableString *ug = [[txt substringWithRange:ur] mutableCopy], *dg = [[dt substringWithRange:dr] mutableCopy];
        for (NSDictionary *o in grp[@"options"]) {
            NSString *name = o[@"name"]; if (![name isKindOfClass:NSString.class] || [skip containsObject:name]) continue;
            NSString *was = nil;
            if ([o[@"value"] isKindOfClass:NSString.class]) {
                if (MSTextSetOption(dg, name, nil, -1, &was) && was) {
                    NSString *cur = nil; MSTextSetOption(ug, name, nil, -1, &cur);
                    if (cur && ![cur isEqualToString:was] && MSTextSetOption(ug, name, was, o[@"index"] ? [o[@"index"] integerValue] : -1, NULL)) n++;
                }
            } else if (MSTextSetRaw(dg, name, nil, &was) || was) {
                if (was && MSTextSetRaw(ug, name, was, NULL)) n++;
            }
        }
        [txt replaceCharactersInRange:ur withString:ug];
    }
    MSTextSetOption(txt, @"FrameGeneration", @"Off", 0, NULL);
    MSTextSetRaw(txt, @"FSR3_FrameGeneration", @"false", NULL); MSTextSetRaw(txt, @"MetalFX_FrameGeneration", @"false", NULL);
    MSLogf(@"restore defaults: %d graphics / display settings back to the phone defaults", n);
    return n;
}
/* Frame generation + smooth pacing: pacing measures the frames the game presents, and with made-up frames in between it
   judged the game too slow and stepped down to 30 almost at once (user: "very fast to 30"); off, the frame rate is far
   higher. So when frame generation gets switched ON (start screen switch, or Apple's / FSR3's in the game's menu),
   "Smooth frame pacing" is turned off - once, on that change: whoever turns pacing back on keeps it.
   CyPortFGWasOn remembers the last state seen. */
static void MSFrameGenPacing(BOOL fgOn, const char *where) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    BOOL was = [u boolForKey:@"CyPortFGWasOn"];
    if (fgOn && !was && MSPref(@"CyPortSmoothPacing", 1) != 0 && !MSConfig()[@"SmoothPacing"]) {
        [u setBool:NO forKey:@"CyPortSmoothPacing"]; g_smoothStop = YES;
        MSLogf(@"frame generation switched on (%s) - smooth frame pacing turned off (it can be turned on again on the start screen)", where);
    }
    if (fgOn != was) [u setBool:fgOn forKey:@"CyPortFGWasOn"];
}
static void MSApplyGameSettings(NSSet *keys) {
    MSWriteStreamingIni();
    /* Only the resolution is written, as a text edit of its "value" (the game is offered only that one mode); the rest of
       the file stays byte for byte as the game wrote it. Re-serialising the whole file (NSJSONSerialization escapes every
       "/" as "\/" and reorders keys) made the game report corrupt settings at every start and reset them.
       First run (no file yet): the bundled DefaultUserSettings.json (every graphics option at its lowest) is copied in. */
    (void)keys; BOOL firstRun = NO, firstChanged = NO;
    NSString *p = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                   stringByAppendingPathComponent:@"CD Projekt Red/Cyberpunk 2077/UserSettings.json"];
    if (![NSFileManager.defaultManager fileExistsAtPath:p]) {
        NSString *t = [NSBundle.mainBundle pathForResource:@"DefaultUserSettings" ofType:@"json"];
        [NSFileManager.defaultManager createDirectoryAtPath:[p stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        if (t && [NSFileManager.defaultManager copyItemAtPath:t toPath:p error:nil]) { MSLogf(@"first run: lowest graphics settings installed"); firstRun = YES; }
    }
    NSMutableString *txt = [NSMutableString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    /* first run with smooth frame pacing on (the default): the template caps the game at 30 twice (VSync 30, Maximum FPS
       30), which leaves smooth pacing nothing to do. VSync Off (index 0 of the game's runtime list Off/120/60/40/30) and
       Maximum FPS off: smooth pacing then holds the highest even rate the phone keeps up with. Later launches keep
       whatever the player sets in the game. */
    BOOL resetGfx = txt && [NSUserDefaults.standardUserDefaults boolForKey:@"CyPortResetGameGraphics"];
    if (resetGfx) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"CyPortResetGameGraphics"];
        MSResetGameGraphics(txt); firstChanged = YES;
    }
    if ((firstRun || resetGfx) && txt && MSSmoothOn()) {
        BOOL a = MSTextSetOption(txt, @"VSync", @"UI-Settings-Video-QualitySetting-Off", 0, NULL);
        BOOL b = MSTextSetRaw(txt, @"MaximumFPS_OnOff", @"false", NULL);
        if (a || b) { firstChanged = YES; MSLogf(@"first run: VSync Off, Maximum FPS off - smooth frame pacing picks the frame rate"); }
    }
    if (!txt) { MSLogf(@"start screen: no UserSettings.json yet (the game starts in %@)", MSModeName(MacShimCurrentMode())); return; }
    NSUInteger unesc = [txt replaceOccurrencesOfString:@"\\/" withString:@"/" options:0 range:NSMakeRange(0, txt.length)];  /* undo the old escaping */
    NSString *want = MSModeName(MacShimCurrentMode()); BOOL changed = unesc > 0 || firstChanged;
    NSRange nr = [txt rangeOfString:@"\"name\"\\s*:\\s*\"Resolution\"" options:NSRegularExpressionSearch];
    if (nr.location != NSNotFound) {
        NSRange open = [txt rangeOfString:@"{" options:NSBackwardsSearch range:NSMakeRange(0, nr.location)];
        NSRange close = [txt rangeOfString:@"}" options:0 range:NSMakeRange(nr.location, txt.length - nr.location)];
        if (open.location != NSNotFound && close.location != NSNotFound) {
            NSRange obj = NSMakeRange(open.location, close.location - open.location + 1);
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(\"value\"\\s*:\\s*\")([^\"]*)(\")" options:0 error:nil];
            NSTextCheckingResult *m = [re firstMatchInString:txt options:0 range:obj];
            if (m && ![[txt substringWithRange:[m rangeAtIndex:2]] isEqualToString:want]) { [txt replaceCharactersInRange:[m rangeAtIndex:2] withString:want]; changed = YES; }
        }
    }
    /* Upscaler: Apple's MetalFX, Performance - on a first start, after "Restore defaults", and once for older installs.
       The value that means MetalFX differs by version: 2.3.1 has its names swapped (value "FSR2" is MetalFX in its menu
       and engine, "MetalFX" is FSR 3.1); 2.5 names them right ("MetalFX" = MetalFX: its menu shows MetalFX and the
       MetalFX scaler is made for it; "FSR2" is FSR). The old one-time fix-up and the first-run template used 2.3.1's
       names, so 2.5 players got FSR - put back on MetalFX once (CyPortUpscaler25Fixed). */
    {
        BOOL swapped = !strncmp(MSGame()->name, "2.31a", 5);
        NSString *mfx = swapped ? @"FSR2" : @"MetalFX", *fsr = swapped ? @"MetalFX" : @"FSR2";
        NSInteger mfxIdx = swapped ? 1 : 2;
        NSUserDefaults *u = NSUserDefaults.standardUserDefaults; NSString *was = nil;
        MSTextSetOption(txt, @"ResolutionScaling", nil, -1, &was);
        BOOL force = firstRun || resetGfx;
        BOOL once = swapped ? ![u boolForKey:@"CyPortUpscalerNamesFixed"] : ![u boolForKey:@"CyPortUpscaler25Fixed"];
        if (was && (force || (once && [was isEqualToString:fsr])) && (![was isEqualToString:mfx] || force)) {
            MSTextSetOption(txt, @"ResolutionScaling", mfx, mfxIdx, NULL);
            MSTextSetOption(txt, mfx, @"Performance", 3, NULL);
            changed = YES; MSLogf(@"upscaler: Apple MetalFX, Performance (value \"%@\" in %s; was \"%@\")", mfx, MSGame()->name, was);
        }
        [u setBool:YES forKey:swapped ? @"CyPortUpscalerNamesFixed" : @"CyPortUpscaler25Fixed"];
    }
    /* start screen "Apple frame generation" on: Apple's MetalFX frame generation switched on in the game too (before,
       the switch only made the option appear and it still had to be turned on in Graphics). FSR3's goes off - one
       interpolator at a time. Written as the game saves it: FrameGeneration "MetalFX" (index 2 of Off/FSR3/MetalFX),
       MetalFX_FrameGeneration true. Switch off: left as the game has it (the option is hidden then anyway). */
    if (!MSMacOS26On() && txt) {                                  /* switch off: Apple's off in the game too (FSR3 left alone) */
        NSString *was = nil, *b1 = nil;
        MSTextSetOption(txt, @"FrameGeneration", nil, -1, &was); MSTextSetRaw(txt, @"MetalFX_FrameGeneration", nil, &b1);
        BOOL ch = NO;
        if ([was isEqualToString:@"MetalFX"]) ch |= MSTextSetOption(txt, @"FrameGeneration", @"Off", 0, NULL);
        if ([b1 isEqualToString:@"true"]) ch |= MSTextSetRaw(txt, @"MetalFX_FrameGeneration", @"false", NULL);
        if (ch) { changed = YES; MSLogf(@"frame generation: Apple MetalFX switched off in the game's settings (start screen switch off)"); }
    }
    if (MSMacOS26On() && txt) {
        NSString *was = nil, *b1 = nil, *b2 = nil;
        MSTextSetOption(txt, @"FrameGeneration", nil, -1, &was); MSTextSetRaw(txt, @"MetalFX_FrameGeneration", nil, &b1); MSTextSetRaw(txt, @"FSR3_FrameGeneration", nil, &b2);
        if (![was isEqualToString:@"MetalFX"] || ![b1 isEqualToString:@"true"] || [b2 isEqualToString:@"true"]) {
            BOOL a = MSTextSetOption(txt, @"FrameGeneration", @"MetalFX", 2, NULL);
            BOOL m = MSTextSetRaw(txt, @"MetalFX_FrameGeneration", @"true", NULL);
            MSTextSetRaw(txt, @"FSR3_FrameGeneration", @"false", NULL);
            if (a || m) { changed = YES; MSLogf(@"frame generation: Apple MetalFX switched on in the game's settings (was %@, FSR3 %@)", was ?: @"not set", b2 ?: @"-"); }
            else MSLogf(@"frame generation: the game's settings have no frame generation options yet - set it once in Graphics");
        }
    }
    {   /* frame generation on after the edits above (switch, or set in the game)? then pacing steps aside once */
        NSString *fg = nil, *f3 = nil, *fa = nil;
        MSTextSetOption(txt, @"FrameGeneration", nil, -1, &fg); MSTextSetRaw(txt, @"FSR3_FrameGeneration", nil, &f3); MSTextSetRaw(txt, @"MetalFX_FrameGeneration", nil, &fa);
        MSFrameGenPacing((fg && ![fg isEqualToString:@"Off"]) || [f3 isEqualToString:@"true"] || [fa isEqualToString:@"true"], "at Play");
    }
    if (MSApplyFrameRate(txt)) changed = YES;
    if (MSApplySteady30(txt)) changed = YES;
    if (changed && [txt writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil])
        MSLogf(@"start screen: resolution %@ (text edit%@)", want, unesc ? [NSString stringWithFormat:@", %lu escaped slashes repaired", (unsigned long)unesc] : @"");
}
static NSDictionary *MSRestartSettingsSnapshot(void); static void MSSyncStartScreenFrom(NSDictionary *v);
@interface MSLauncherVC : UIViewController @property(copy) void (^onPlay)(void); @end
@implementation MSLauncherVC { UIButton *_res, *_play; UISegmentedControl *_ov; UILabel *_hint; }
/* Start screen: resolution and performance overlay only. Everything else is set in the game's own settings menu
   (kept across restarts; the restart popup says when a change needs one). */
- (UILabel *)msLabel:(NSString *)t size:(CGFloat)sz color:(UIColor *)c bold:(BOOL)b {
    UILabel *l = [UILabel new]; l.text = t; l.textColor = c; l.font = b ? [UIFont boldSystemFontOfSize:sz] : [UIFont systemFontOfSize:sz]; l.numberOfLines = 0; return l;
}
- (UIStackView *)msRow:(NSString *)title control:(UIView *)v {
    UILabel *l = [self msLabel:title size:15 color:[UIColor colorWithWhite:0.75 alpha:1] bold:NO];
    [l.widthAnchor constraintEqualToConstant:170].active = YES;
    UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[ l, v ]]; r.spacing = 12; r.alignment = UIStackViewAlignmentCenter; return r;
}
- (void)msBuildResMenu {
    NSMutableArray *acts = [NSMutableArray array]; int cur = MacShimCurrentMode();
    NSArray *notes = @[ @"fastest", @"", @"", @"recommended", @"sharper, warmer", @"gets hot", @"very hot", @"native, very hot" ];
    for (int i = MacShimModeCount() - 1; i >= 0; i--) {
        NSString *t = [MSModeName(i) stringByReplacingOccurrencesOfString:@"x" withString:@" × "];
        if ([notes[i] length]) t = [t stringByAppendingFormat:@"  (%@)", notes[i]];
        UIAction *a = [UIAction actionWithTitle:t image:nil identifier:nil handler:^(UIAction *x) {
            [NSUserDefaults.standardUserDefaults setInteger:i forKey:@"MacShimResMode2"]; [self msBuildResMenu]; [self msChanged]; }];
        if (i == cur) a.state = UIMenuElementStateOn;
        [acts addObject:a];
    }
    _res.menu = [UIMenu menuWithTitle:@"Resolution" children:acts]; _res.showsMenuAsPrimaryAction = YES;
    [_res setTitle:[[MSModeName(cur) stringByReplacingOccurrencesOfString:@"x" withString:@" × "] stringByAppendingString:@"  ▾"] forState:UIControlStateNormal];
}
- (void)viewDidLoad {
    [super viewDidLoad]; MSInitChoices(); self.view.backgroundColor = UIColor.blackColor;
    UIColor *yellow = [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1];
    UILabel *title = [self msLabel:@"CYPORT" size:28 color:yellow bold:YES];
    _res = [UIButton buttonWithType:UIButtonTypeSystem]; _res.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [_res setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _res.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1]; _res.layer.cornerRadius = 8; _res.contentEdgeInsets = UIEdgeInsetsMake(6, 14, 6, 14);
    [self msBuildResMenu];
    _ov = [[UISegmentedControl alloc] initWithItems:@[ @"Off", @"FPS", @"Detailed" ]]; _ov.selectedSegmentIndex = MSPref(@"MacShimOverlay", 1);
    _ov.selectedSegmentTintColor = yellow;
    [_ov setTitleTextAttributes:@{ NSForegroundColorAttributeName: UIColor.blackColor } forState:UIControlStateSelected];
    [_ov setTitleTextAttributes:@{ NSForegroundColorAttributeName: UIColor.whiteColor } forState:UIControlStateNormal];
    [_ov addTarget:self action:@selector(msChanged) forControlEvents:UIControlEventValueChanged];
    _hint = [self msLabel:@"Other graphics settings: in the game's own Settings menu." size:12 color:[UIColor colorWithWhite:0.6 alpha:1] bold:NO];
    _hint.textAlignment = NSTextAlignmentCenter;
    _play = [UIButton buttonWithType:UIButtonTypeSystem];
    [_play setTitle:@"PLAY" forState:UIControlStateNormal]; _play.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [_play setTitleColor:UIColor.blackColor forState:UIControlStateNormal]; _play.backgroundColor = yellow; _play.layer.cornerRadius = 10;
    [_play.widthAnchor constraintEqualToConstant:220].active = YES; [_play.heightAnchor constraintEqualToConstant:48].active = YES;
    [_play addTarget:self action:@selector(msPlay) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[ title, [self msRow:@"Resolution" control:_res],
                                                                        [self msRow:@"Performance overlay" control:_ov], _hint, _play ]];
    st.axis = UILayoutConstraintAxisVertical; st.spacing = 14; st.alignment = UIStackViewAlignmentCenter;
    [st setCustomSpacing:22 afterView:title]; [st setCustomSpacing:18 afterView:_hint];
    st.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:st];
    [NSLayoutConstraint activateConstraints:@[ [st.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor], [st.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
                                               [st.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-32] ]];
}
- (void)msChanged { [NSUserDefaults.standardUserDefaults setInteger:_ov.selectedSegmentIndex forKey:@"MacShimOverlay"]; }
- (void)msPlay {
    [self msChanged]; _play.enabled = NO; [_play setTitle:@"STARTING…" forState:UIControlStateNormal];
    MSApplyGameSettings([NSSet set]);                               /* resolution only (first run: lowest settings) */
    if (self.onPlay) self.onPlay();
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
@end
/* ---------------------------------------------------------------- in-game settings that need a restart
 * Resolution, upscaler, frame generation, VSync/FPS, dynamic resolution, texture quality and window mode only take
 * effect at the next start (the game is offered one display mode, chosen on the start screen). While the game runs,
 * UserSettings.json is watched: when one of these changes in the game's menu, the start screen's choices are updated
 * to match (so Play doesn't overwrite them) and a popup offers to quit the app so it can be started again. Changes in
 * the first 30 s only set the baseline (the game rewrites the file while it starts). */
extern _Atomic long long g_frames;
static void (^g_settingsPoke)(void);                  /* "the game just applied graphics settings": check soon */
static NSString *MSUserSettingsPath(void) {
    return [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"CD Projekt Red/Cyberpunk 2077/UserSettings.json"];
}
static NSDictionary *MSRestartSettingsSnapshot(void) {
    NSData *d = [NSData dataWithContentsOfFile:MSUserSettingsPath()]; if (!d) return nil;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil]; if (![j isKindOfClass:NSDictionary.class]) return nil;
    NSSet *watch = [NSSet setWithArray:@[ @"Resolution", @"WindowMode", @"ResolutionScaling", @"MetalFX", @"FSR2", @"FSR3", @"FrameGeneration",
                                          @"FSR3_FrameGeneration", @"MetalFX_FrameGeneration", @"VSync", @"DynamicResolutionScaling", @"TextureQuality",
                                          @"MaximumFPS_OnOff", @"MaximumFPS_Value", @"QuickPresets" ]];
    NSMutableDictionary *snap = [NSMutableDictionary dictionary];
    for (NSDictionary *grp in j[@"data"]) if ([grp isKindOfClass:NSDictionary.class]) for (NSDictionary *o in grp[@"options"])
        if ([o isKindOfClass:NSDictionary.class] && [watch containsObject:o[@"name"]] && o[@"value"]) snap[o[@"name"]] = o[@"value"];
    return snap;
}
/* the game's values -> the start screen's choices */
static void MSSyncStartScreenFrom(NSDictionary *v) {
    MSInitChoices(); NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    NSUInteger up = [g_upscalers indexOfObject:v[@"ResolutionScaling"] ?: @""];
    if (up != NSNotFound) {
        [u setInteger:up forKey:@"MacShimUpscaler"];
        NSString *qk = @[ @"", @"FSR2", @"FSR3", @"MetalFX" ][up];
        NSUInteger q = qk.length ? [g_upQuality indexOfObject:v[qk] ?: @""] : NSNotFound;
        if (q != NSNotFound) [u setInteger:q forKey:@"MacShimUpQuality"];
    }
    BOOL fg = [v[@"FrameGeneration"] isEqual:@"FSR3"]; [u setBool:fg forKey:@"MacShimFrameGen"];
    /* Apple frame generation: the start screen switch follows the game's menu - turned off (or switched to FSR3) in the
       game = switch off; on in the game = switch on. */
    if (v[@"FrameGeneration"] || v[@"FSR3_FrameGeneration"] || v[@"MetalFX_FrameGeneration"])
        MSFrameGenPacing((v[@"FrameGeneration"] && ![v[@"FrameGeneration"] isEqual:@"Off"]) || [v[@"FSR3_FrameGeneration"] boolValue] || [v[@"MetalFX_FrameGeneration"] boolValue], "in the game's menu");
    if (v[@"FrameGeneration"] || v[@"MetalFX_FrameGeneration"]) {
        BOOL apple = [v[@"FrameGeneration"] isEqual:@"MetalFX"] && [v[@"MetalFX_FrameGeneration"] boolValue];
        if (apple != (MSPref(@"CyPortAppleFrameGen", 0) != 0)) {
            [u setBool:apple forKey:@"CyPortAppleFrameGen"];
            MSLogf(@"Apple frame generation turned %@ in the game - start screen switch set %@", apple ? @"on" : @"off", apple ? @"on" : @"off");
        }
    }
    if (v[@"DynamicResolutionScaling"]) [u setBool:[v[@"DynamicResolutionScaling"] boolValue] forKey:@"MacShimDRS"];
    int vs = [v[@"MaximumFPS_OnOff"] boolValue] ? [v[@"MaximumFPS_Value"] intValue] : [v[@"VSync"] intValue];
    if (vs > 0) { int fps = fg ? vs / 2 : vs, best = 0, bd = 1000;
        for (int i = 0; i < (int)g_fpsChoices.count; i++) { int dd = abs([g_fpsChoices[i] intValue] - fps); if (dd < bd) { bd = dd; best = i; } }
        [u setInteger:best forKey:@"MacShimFPS"]; }
}
@interface MSRestartVC : UIViewController @end
@implementation MSRestartVC
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return MSAllowedOrientations(); }
@end
static UIWindow *g_restartWin;
static void MSShowRestartPopup(NSArray *changed) {
    if (g_restartWin) return;                                    /* already showing */
    UIWindowScene *sc = MSAppScene();
    g_restartWin = sc ? [[UIWindow alloc] initWithWindowScene:sc] : [[UIWindow alloc] initWithFrame:MSPhoneScreen().bounds];
    g_restartWin.windowLevel = UIWindowLevelAlert + 20; g_restartWin.backgroundColor = UIColor.clearColor;
    g_restartWin.rootViewController = [MSRestartVC new]; g_restartWin.rootViewController.view.backgroundColor = UIColor.clearColor;
    g_restartWin.hidden = NO;
    NSDictionary *names = @{ @"Resolution": @"resolution", @"WindowMode": @"window mode", @"ResolutionScaling": @"upscaler", @"MetalFX": @"MetalFX quality",
                             @"FSR2": @"FSR 2 quality", @"FSR3": @"FSR 3 quality", @"FrameGeneration": @"frame generation", @"FSR3_FrameGeneration": @"frame generation", @"MetalFX_FrameGeneration": @"frame generation",
                             @"VSync": @"FPS limit / VSync", @"DynamicResolutionScaling": @"dynamic resolution", @"TextureQuality": @"texture quality" };
    NSMutableOrderedSet *list = [NSMutableOrderedSet orderedSet]; for (NSString *k in changed) [list addObject:names[k] ?: k];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Restart to apply settings"
        message:[NSString stringWithFormat:@"You changed: %@.\n\nThese settings take effect after restarting the game. Restart closes the app; open it again from the Home Screen.",
                 [list.array componentsJoinedByString:@", "]] preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { g_restartWin.hidden = YES; g_restartWin = nil; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Restart" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        MSLogf(@"restart popup: quitting so the new settings apply at the next start");
        [NSUserDefaults.standardUserDefaults synchronize];
        exit(0);
    }]];
    a.preferredAction = a.actions.lastObject;
    [g_restartWin.rootViewController presentViewController:a animated:YES completion:nil];
    MSLogf(@"restart popup shown (%@)", [changed componentsJoinedByString:@", "]);
}
static void MSWatchGameSettings(void) {
    if ([MSConfig()[@"RestartPopup"] isEqual:@NO]) return;
    static NSDictionary *base; static double t0, drawingSince; static BOOL pending;
    t0 = CACurrentMediaTime(); base = MSRestartSettingsSnapshot();
    NSString *dir = [MSUserSettingsPath() stringByDeletingLastPathComponent];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open(dir.fileSystemRepresentation, O_EVTONLY); if (fd < 0) return;
    dispatch_queue_t q = dispatch_queue_create("settings-watch", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd, DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_ATTRIB, q);
    static NSDate *lastMod;
    void (^check)(void) = ^{
        pending = NO;
        /* the grace clock starts when the game draws, checked on every tick: it used to start at the first SAVE, so the
           first change made in the game's menu only moved the baseline and was ignored (no restart popup, no switch sync) */
        if (g_frames > 60 && !drawingSince) drawingSince = CACurrentMediaTime();
        NSDate *mod = [NSFileManager.defaultManager attributesOfItemAtPath:MSUserSettingsPath() error:nil].fileModificationDate;
        if (mod && lastMod && [mod isEqualToDate:lastMod]) return;         /* not saved again */
        BOOL saved = lastMod != nil; lastMod = mod;
        NSDictionary *now = MSRestartSettingsSnapshot(); if (!now) return;
        if (saved) { NSMutableArray *d = [NSMutableArray array]; for (NSString *k in now) if (![now[k] isEqual:base[k]]) [d addObject:[NSString stringWithFormat:@"%@ %@ -> %@", k, base[k], now[k]]];
            MSLogf(@"game saved its settings (%.0f s after start)%@", CACurrentMediaTime() - t0, d.count ? [@": " stringByAppendingString:[d componentsJoinedByString:@", "]] : @" - nothing that needs a restart"); }
        /* startup grace: the game rewrites (normalises) the file while it loads; until it has drawn for 5 s only
           the baseline moves */
        if (!base || !drawingSince || CACurrentMediaTime() - drawingSince < 5) { base = now; return; }
        if (base && g_paceMode > 0 && (![now[@"MaximumFPS_OnOff"] isEqual:base[@"MaximumFPS_OnOff"]] || ![now[@"MaximumFPS_Value"] isEqual:base[@"MaximumFPS_Value"]] || ![now[@"VSync"] isEqual:base[@"VSync"]])) {
            static int said; if (!said++) MSLogf(@"frame rate changed in the game's menu - CyPort keeps pacing at %d FPS (macshim.plist FrameRate)", (int)g_paceFPS);
        }
        NSMutableArray *changed = [NSMutableArray array];
        NSSet *live = [NSSet setWithArray:@[ @"MaximumFPS_OnOff", @"MaximumFPS_Value", @"QuickPresets" ]];   /* apply without a restart */
        for (NSString *k in now) if (![now[k] isEqual:base[k]] && ![live containsObject:k]) [changed addObject:k];
        if (!changed.count) return;
        base = now;
        MSSyncStartScreenFrom(now);
        MSLogf(@"in-game settings changed: %@", now);
        MSMainAsync(^{ MSShowRestartPopup(changed); });
    };
    dispatch_source_set_event_handler(src, ^{
        if (pending) return; pending = YES;                       /* the game writes in bursts: look a moment later */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), q, check);
    });
    /* the file also changes in place (no directory event on every write): check its modification time every 0.5 s
       (only a stat; the JSON is read when it changed) */
    dispatch_source_t tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(tick, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), NSEC_PER_SEC / 2, NSEC_PER_SEC / 20);
    g_settingsPoke = ^{                                            /* applying settings: the save follows within ~2 s */
        for (int i = 1; i <= 12; i++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.25 * NSEC_PER_SEC)), q, ^{ if (!pending) check(); });
    };
    dispatch_source_set_event_handler(tick, ^{ if (!pending) check(); });
    static dispatch_source_t keep1, keep2; keep1 = src; keep2 = tick;
    dispatch_resume(src); dispatch_resume(tick);
    MSLogf(@"watching in-game settings for changes that need a restart");
}
@interface MSBootDelegate : MSUIDelegate @end
/* the game's thread: its own run loop (a far-off timer keeps it from being empty, so polls can wait), then main() */
static void *MSGameThreadMain(void *ready) {
    pthread_setname_np("Game main");
    @autoreleasepool {
        g_gameRL = CFRunLoopGetCurrent();
        CFRunLoopTimerRef keep = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0, ^(CFRunLoopTimerRef t) {});
        CFRunLoopAddTimer(g_gameRL, keep, kCFRunLoopCommonModes);
    }
    dispatch_semaphore_signal((__bridge dispatch_semaphore_t)ready);
    int r = ((int (*)(int, char **, char **, const char **))g_gameMain)(*_NSGetArgc(), *_NSGetArgv(), *_NSGetEnviron(), NULL);
    MSLogf(@"game main() returned %d", r); exit(r);
}
@implementation MSBootDelegate
- (BOOL)msWaitForScene { return YES; }
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    if (!MSAppScene()) { MSLogf(@"UIKit launched before the game (boot); start screen waits for the app's scene"); return YES; }
    MSLogf(@"UIKit launched before the game (boot)");
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *x) {
        [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidChangeScreenParametersNotification object:NSApp]; }];
    self.window = [[UIWindow alloc] initWithWindowScene:MSAppScene()];
    MSLauncherVC *lv = nil;
    __block void (^playAction)(void) = nil;            /* set below, once `go` exists */
    /* the SwiftUI start screen (Launcher.swift); the UIKit one stays as a fallback */
    Class sw = NSClassFromString(@"MSSwiftLauncher"); UIViewController *svc = nil;
    if (sw) {
        if (MSDataRoot() && [sw respondsToSelector:NSSelectorFromString(@"setGameRoot:")])          /* Update Cyberpunk works on it */
            ((void (*)(id, SEL, id))objc_msgSend)(sw, NSSelectorFromString(@"setGameRoot:"), MSDataRoot());
        NSMutableArray *names = [NSMutableArray array], *notes = [NSMutableArray array];
        NSArray *n8 = @[ @"fastest", @"", @"", @"recommended", @"sharper, warmer", @"gets hot", @"very hot", @"native, very hot" ];
        for (int i = 0; i < MacShimModeCount(); i++) { [names addObject:[MSModeName(i) stringByReplacingOccurrencesOfString:@"x" withString:@" × "]]; [notes addObject:i < (int)n8.count ? n8[i] : @""]; }
        void (^onPlay)(NSInteger, NSInteger) = ^(NSInteger res, NSInteger ov) {
            [NSUserDefaults.standardUserDefaults setInteger:res forKey:@"MacShimResMode2"];
            [NSUserDefaults.standardUserDefaults setInteger:ov forKey:@"MacShimOverlay"];
            g_mac26 = -1;                                        /* "Apple frame generation" may have been switched */
            MSApplyGameSettings([NSSet set]);
            if (playAction) playAction();
        };
        svc = ((UIViewController *(*)(id, SEL, NSArray *, NSArray *, NSInteger, NSInteger, id))objc_msgSend)(sw,
              NSSelectorFromString(@"makeWithResolutions:notes:current:overlay:onPlay:"), names, notes, (NSInteger)MacShimCurrentMode(), MSPref(@"MacShimOverlay", 1), onPlay);
    }
    if (svc) self.window.rootViewController = svc;
    else { lv = [MSLauncherVC new]; self.window.rootViewController = lv; }
    [self.window makeKeyAndVisible];
    /* Leave a few run loop turns so the first frame is committed and iOS marks the launch finished, then run the game.
       main() starts over from the top; the only thing before sharedApplication is an autorelease pool push.
       Started from a run-loop timer, not the main dispatch queue: the game never returns, and the main queue can't run
       anything else while one of its blocks is running - GameController, NSOperationQueue.mainQueue observers and
       every dispatch to the main queue would be stuck for the whole game. */
    void (^start)(void) = ^{
        MSPrepareShortSaveHome();
        MSAudioSessionSetup("play");
        MSLogf(@"Apple frame generation: %@", MSMacOS26On() ? @"on (the game sees macOS 26)" : @"off (the game sees macOS 15.5)");
        /* game on its own thread: start screen "Smooth controls" (CyPortGameThread, default on), plist GameThread */
        id gt = MSConfig()[@"GameThread"]; NSNumber *pref = [NSUserDefaults.standardUserDefaults objectForKey:@"CyPortGameThread"];
        if (gt ? [gt boolValue] : (pref ? pref.boolValue : YES)) {
            g_offMain = YES; MSHookNotificationsForGame();
            double mb = MSCfgD(@"MainStackMB", 64); if (mb < 8) mb = 8;
            pthread_attr_t at; pthread_attr_init(&at);
            pthread_attr_setstacksize(&at, ((size_t)(mb * 1048576) + 0x3fff) & ~(size_t)0x3fff);
            pthread_attr_set_qos_class_np(&at, QOS_CLASS_USER_INTERACTIVE, 0);
            static dispatch_semaphore_t ready; ready = dispatch_semaphore_create(0);
            int e = pthread_create(&g_gameThread, &at, MSGameThreadMain, (__bridge void *)ready);
            pthread_attr_destroy(&at);
            if (e == 0) {
                dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
                MSLogf(@"launch finished; the game's main() runs on its own thread (%.0f MB stack) - the main thread stays free for touches and controllers", mb);
                return;
            }
            MSLogf(@"couldn't start the game thread (%d) - the game runs on the main thread", e); g_offMain = NO;
        }
        MSLogf(@"launch finished; starting the game's main()");
        MSLockScreenSize();
        /* iOS gives the main thread a 1 MB stack, macOS 8 MB, and the game runs its whole loop on the main thread.
           Run it on a big stack of its own (still the main thread) with a no-access guard below. */
        double mb = MSCfgD(@"MainStackMB", 64); int r;
        if (mb > 1) {
            size_t sz = (size_t)(mb * 1048576) & ~(size_t)0x3fff, guard = 64 << 10;
            vm_address_t va = 0; char *st = MAP_FAILED;
            if (vm_allocate(mach_task_self(), &va, sz + guard, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) st = (char *)va;
            if (st != MAP_FAILED) {
                vm_protect(mach_task_self(), va, guard, FALSE, VM_PROT_NONE);
                MSLogf(@"game main thread runs on a %.0f MB stack at %p", mb, st + guard);
                r = MSCallOnStack(st + sz + guard, g_gameMain);
            } else r = ((int (*)(int, char **, char **, const char **))g_gameMain)(*_NSGetArgc(), *_NSGetArgv(), *_NSGetEnviron(), NULL);
        } else r = ((int (*)(int, char **, char **, const char **))g_gameMain)(*_NSGetArgc(), *_NSGetArgv(), *_NSGetEnviron(), NULL);
        MSLogf(@"game main() returned %d", r); exit(r);
    };
    __weak UIWindow *win = self.window;
    void (^go)(void) = ^{
        win.rootViewController = [MSBootVC new];
        MSStatusCreate();
        MSWatchGameSettings();
        if ([MSConfig()[@"BootFromMainQueue"] boolValue]) { MSLogf(@"(test) starting the game from the main queue"); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), start); }
        else [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:NO block:^(NSTimer *t) { start(); }];
    };
    /* start screen first (AutoPlay = YES in macshim.plist skips it, for unattended tests) */
    if ([MSConfig()[@"AutoPlay"] boolValue]) { MSApplyGameSettings([NSSet set]); go(); }
    else { playAction = go; lv.onPlay = go; MSLogf(@"start screen shown (%@)", svc ? @"SwiftUI" : @"UIKit"); }
    return YES;
}
@end
/* Scene life cycle (UIApplicationSceneManifest in Info.plist). iOS 27 only starts an app built with the iOS 27 SDK if it
 * uses scenes, and only that SDK gets an iPhone Duo's real screen sizes instead of a zoomed 16:9 window. The app
 * delegates build their UI once the app's scene has connected (so the start screen knows which screen it is on), and
 * the scene's active / resign callbacks go on to the app delegate, which UIKit no longer calls itself. */
@interface MSSceneDelegate : UIResponder <UIWindowSceneDelegate> @property(nonatomic, strong) UIWindow *window; @end
@implementation MSSceneDelegate
static BOOL MSIsAppScene(UIScene *s) { return [s isKindOfClass:UIWindowScene.class] && [s.session.role isEqualToString:UIWindowSceneSessionRoleApplication]; }
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)o {
    if (!MSIsAppScene(scene)) return;                 /* a TV's scene: MSTVRoute puts a window on it */
    UIWindowScene *ws = (UIWindowScene *)scene; g_appScene = ws;
    UIApplication *app = UIApplication.sharedApplication; id d = app.delegate;
    MSLogf(@"app scene connected (%.0fx%.0f pt)", ws.coordinateSpace.bounds.size.width, ws.coordinateSpace.bounds.size.height);
    MSRefreshScreen();
    UIWindow *w = [d respondsToSelector:@selector(window)] ? [d window] : nil;
    if (!w && [d respondsToSelector:@selector(msWaitForScene)] && [d msWaitForScene])
        [d application:app didFinishLaunchingWithOptions:@{}];      /* builds the UI now, in this scene */
    w = [d respondsToSelector:@selector(window)] ? [d window] : nil;
    if (w) { if (w.windowScene != ws) w.windowScene = ws; self.window = w; [w makeKeyAndVisible]; }
}
- (void)sceneDidDisconnect:(UIScene *)s { if (s == g_appScene) g_appScene = nil; }
- (void)sceneDidBecomeActive:(UIScene *)s {
    id d = UIApplication.sharedApplication.delegate;
    if (MSIsAppScene(s) && [d respondsToSelector:@selector(applicationDidBecomeActive:)]) [d applicationDidBecomeActive:UIApplication.sharedApplication];
}
- (void)sceneWillResignActive:(UIScene *)s {
    id d = UIApplication.sharedApplication.delegate;
    if (MSIsAppScene(s) && [d respondsToSelector:@selector(applicationWillResignActive:)]) [d applicationWillResignActive:UIApplication.sharedApplication];
}
@end
static void MSBootUIKit(void) {
    g_uikitUp = YES; MSLogf(@"game main() reached sharedApplication; booting UIKit first");
    if (!MSDataRoot()) MSRunSetup();            /* no game folder: folder picker instead of the game (never returns) */
    MSLogf(@"starting UIKit before the game");
    @autoreleasepool { UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), nil, NSStringFromClass([MSBootDelegate class])); }
    exit(0);
}
/* the game's own Mach-O: found by type, not as image 0 - on iOS 27 image 0 is not the game, so this said "no" to every
   game call (the engine's pool reservations never reached the compact layout below) */
static const struct mach_header *MSMainExeHeader(void) { return MSGameHeader(); }
static BOOL MSCallerIsMainExe(void *ret) {
    Dl_info i; if (!dladdr(ret, &i)) return NO;
    if (i.dli_fbase == (void *)MSMainExeHeader()) return YES;
    /* several-versions app: the game's own initialisers (the three 8 GB pools) run while the starter is still in dlopen,
       before g_gameHeader is set - recognise the game by its file name then */
    if (!g_gameHeader && i.dli_fname) { const char *n = strrchr(i.dli_fname, '/'); return n && !strcmp(n + 1, "CyberpunkGame.dylib"); }
    return NO;
}

int ms_NSGetExecutablePath(char *buf, uint32_t *size) __asm("__NSGetExecutablePath");
int ms_NSGetExecutablePath(char *buf, uint32_t *size) {
    NSString *root = MSDataRoot();
    if (!root) {
        if (MSCallerIsMainExe(__builtin_return_address(0))) MSRunSetup();      /* the game itself asked: show the folder picker instead */
        root = MSInternalRoot();
    }
    const char *p = [[root stringByAppendingPathComponent:@"Cyberpunk2077.app/Contents/MacOS/Cyberpunk2077"] fileSystemRepresentation];
    uint32_t n = (uint32_t)strlen(p) + 1; if (*size < n) { *size = n; return -1; } memcpy(buf, p, n);
    static int logged; if (logged++ < 3) MSLogf(@"_NSGetExecutablePath -> %s", p);
    return 0;
}

/* How this copy was installed, so a tester's log says it at once: which memory entitlements the app really got
   (what the signer granted, not what the IPA asked for), the signing account (free = profile valid 7 days),
   SideStore / AltStore (bundle id with a team suffix) and LiveContainer (the game inside another app's process). */
static BOOL MSIsLiveContainer(void) {
    NSString *path = NSBundle.mainBundle.bundlePath;
    return (path && [path rangeOfString:@"LiveContainer" options:NSCaseInsensitiveSearch].location != NSNotFound)
        || NSClassFromString(@"LCSharedUtils") != nil;
}
static void MSLogInstallInfo(void) {
    typedef CFTypeRef (*TaskCreate)(CFAllocatorRef); typedef CFTypeRef (*TaskEnt)(CFTypeRef, CFStringRef, CFErrorRef *);
    TaskCreate tc = (TaskCreate)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf"); TaskEnt te = (TaskEnt)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    NSString *(^ent)(NSString *) = ^NSString *(NSString *k) {
        if (!tc || !te) return @"?";
        CFTypeRef t = tc(NULL); if (!t) return @"?";
        CFTypeRef v = te(t, (__bridge CFStringRef)k, NULL); CFRelease(t);
        BOOL on = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)v); if (v) CFRelease(v);
        return on ? @"yes" : @"NO";
    };
    NSString *acct = @"no profile (ad-hoc / TrollStore / jailbreak)";
    NSData *raw = [NSData dataWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"]];
    if (raw) {
        NSData *open = [@"<?xml" dataUsingEncoding:NSUTF8StringEncoding], *close = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange a = [raw rangeOfData:open options:0 range:NSMakeRange(0, raw.length)];
        NSRange z = a.location == NSNotFound ? a : [raw rangeOfData:close options:0 range:NSMakeRange(a.location, raw.length - a.location)];
        NSDictionary *pl = z.location == NSNotFound ? nil : [NSPropertyListSerialization propertyListWithData:[raw subdataWithRange:NSMakeRange(a.location, NSMaxRange(z) - a.location)] options:0 format:NULL error:NULL];
        NSDate *c = pl[@"CreationDate"], *e = pl[@"ExpirationDate"]; double days = c && e ? [e timeIntervalSinceDate:c] / 86400 : 0;
        acct = [NSString stringWithFormat:@"%@ account (profile valid %.0f days, expires %@)", days > 0 && days <= 8 ? @"FREE" : @"paid", days, e ?: @"?"];
    }
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"?";
    BOOL lc = MSIsLiveContainer();
    extern size_t os_proc_available_memory(void);
    MSLogf(@"install: increased memory limit %@, extended virtual addressing %@, %@, bundle %@%@%@, %.0f MB available to the app now",
           ent(@"com.apple.developer.kernel.increased-memory-limit"), ent(@"com.apple.developer.kernel.extended-virtual-addressing"), acct, bid,
           [bid componentsSeparatedByString:@"."].lastObject.length == 10 ? @" (SideStore/AltStore style)" : @"", lc ? @", inside LiveContainer" : @"",
           os_proc_available_memory() / 1048576.0);
    if ([ent(@"com.apple.developer.kernel.increased-memory-limit") isEqual:@"NO"])
        MSLogf(@"install: WARNING - no increased memory limit: iOS will end the game early (free Apple ID: enable it with GetMoreRam, then reinstall in SideStore)");
}
/* The engine sizes its memory use from hw.memsize: below 10 GB it runs a low-memory configuration (47 places check
   memsize >> 30 < 10, fn 0x10001e0b4), and one budget is 75% of it (0x1027095dc). An iPhone 17 Pro Max has 12 GB, so
   the game took the big-Mac path and planned for ~9 GB - but iOS ends an app at its per-app limit (~8 GB there, 6 GB
   on a 16 Pro Max): testers saw memory climb to 8 GB in the open world and the game killed. Measured: 16 Pro Max (6 GB
   limit) told 7.25 GB peaked at 5.86 GB (280 MB left); 17 Pro Max told 8 GB still reached ~7.6 GB after a long drive,
   told 7 GB no more kills (issue #10 / PR #12). Reported now: the per-app limit + 1 GB, at most 7 GB, never more than
   the phone has. MemSizeGB (plist) sets it by hand; MemoryFit = NO reports the real size. */
extern size_t os_proc_available_memory(void);
static unsigned long long g_realMemBytes;                    /* the phone's real RAM (physicalMemory before the swizzle) */
static double g_memLimitGB;                                   /* iOS's per-app limit, measured at the first ask */
/* "Memory headroom" (start screen, CyPortMemoryHeadroom, default off) / plist MemoryHeadroom: the game is told 6 GB of RAM
   and at most 5 GB for the GPU - the values testers on 12 GB phones (8 GB per-app limit, or 6 GB inside LiveContainer)
   played long sessions with (#10, #16, #19): Metal recommends 8 GB there, more than iOS lets the app use. MemSizeGB /
   GPUBudgetGB in the plist still win. */
static BOOL MSHeadroomOn(void) { id v = MSConfig()[@"MemoryHeadroom"]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortMemoryHeadroom", 0) != 0; }
static double MSFitMemSizeGB(void) {
    static double fit = -1;
    if (fit >= 0) return fit;
    fit = 0;
    if ([MSConfig()[@"MemoryFit"] isEqual:@NO]) return 0;
    uint64_t real = 0; size_t rl = sizeof real;
    static int (*rs)(const char *, void *, size_t *, void *, size_t); if (!rs) rs = (int (*)(const char *, void *, size_t *, void *, size_t))dlsym(RTLD_NEXT, "sysctlbyname");
    if (!rs || rs("hw.memsize", &real, &rl, NULL, 0) != 0 || !real) return 0;
    size_t avail = os_proc_available_memory(); if (!avail) return 0;          /* no limit (debugger, Mac): leave it */
    task_vm_info_data_t v; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n) != KERN_SUCCESS) return 0;
    g_memLimitGB = (avail + v.phys_footprint) / 1073741824.0;
    /* a 6 GB limit (8 GB phones): +0.5 instead of +1 - told 7 GB the game planned close to the limit (5.86 GB peaks
       measured, a stream of iOS memory warnings from 4.9 GB on); 6.5 GB keeps its budgets ~0.4 GB lower */
    double over = g_memLimitGB <= 6.5 ? MSCfgD(@"MemoryFitOverGB", 0.5) : 1.0;
    double gb = fmin(fmin(g_memLimitGB + over, MSCfgD(@"MemoryFitMaxGB", MSHeadroomOn() ? 6 : 7)), real / 1073741824.0);
    gb = fmax(floor(gb * 4) / 4, 4);
    fit = gb;
    MSLogf(@"memory: iOS lets this app use ~%.2f GB of the phone's %.1f GB; the game is told %.2f GB", g_memLimitGB, real / 1073741824.0, gb);
    return fit;
}
/* @available(macOS 26, *) in the game -> _availability_version_check({macOS, 26.0}). On iOS dyld only answers for iOS,
 * so every macOS question came back NO: the game hid Apple's MetalFX frame generation (MTLFXFrameInterpolator, needs
 * macOS 26) and only offered FSR3's, which is laggy. Since 2025 Apple numbers macOS and iOS alike (26 = 26), so a macOS
 * question is now asked as the same iOS version; macOS 10-15 count as iOS 13 (always true here). Other platforms pass
 * through. Start screen "Apple frame generation" (CyPortAppleFrameGen, default OFF) / plist MacOS26 = NO: the old answer. */
typedef struct { uint32_t platform, version; } MSBuildVersion;
static int g_mac26 = -1;                       /* -1: read again (at launch, and at PLAY: the switch may have changed) */
static BOOL MSMacOS26On(void) {
    int on = g_mac26;
    if (on < 0) { id v = MSConfig()[@"MacOS26"]; on = [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortAppleFrameGen", 0) != 0; g_mac26 = on; }
    return on;
}
bool ms_availability(uint32_t count, MSBuildVersion *versions) __asm("__availability_version_check");
bool ms_availability(uint32_t count, MSBuildVersion *versions) {
    static bool (*real)(uint32_t, MSBuildVersion *);
    if (!real) { void *ls = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY | RTLD_NOLOAD); real = (bool (*)(uint32_t, MSBuildVersion *))dlsym(ls ?: RTLD_DEFAULT, "_availability_version_check");
                 if ((void *)real == (void *)ms_availability) real = NULL; }
    if (!real) return false;
    BOOL anyMac = NO; for (uint32_t i = 0; i < count; i++) if (versions[i].platform == 1) anyMac = YES;
    if (!anyMac || count > 8) return real(count, versions);           /* the shim's own iOS checks: untouched */
    static _Thread_local int depth; if (depth) return real(count, versions);
    depth++; BOOL on = MSMacOS26On(); depth--;
    if (!on) return real(count, versions);
    MSBuildVersion v[8]; uint32_t n = count; BOOL mac = NO;
    for (uint32_t i = 0; i < n; i++) {
        v[i] = versions[i];
        if (v[i].platform == 1 /* PLATFORM_MACOS */) {
            mac = YES; v[i].platform = 2 /* PLATFORM_IOS */;
            if ((v[i].version >> 16) < 26) v[i].version = 13 << 16;
        }
    }
    bool r = real(n, v);
    if (mac) { static int said; if (said++ < 12) MSLogf(@"availability: game asked for macOS %u.%u - %@", versions[0].version >> 16, (versions[0].version >> 8) & 0xff, r ? @"yes" : @"no"); }
    return r;
}
int ms_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) __asm("_sysctlbyname");
int ms_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    NSDictionary *c = MSConfig(); const char *fake = NULL;
    if (!strcmp(name, "machdep.cpu.brand_string")) fake = [(c[@"CPUBrand"] ?: @"Apple M4") UTF8String];
    else if (!strcmp(name, "hw.model"))            fake = [(c[@"Model"] ?: @"Mac16,1") UTF8String];
    else if (!strcmp(name, "kern.osproductversion")) fake = [(c[@"OSVersion"] ?: (MSMacOS26On() ? @"26.5" : @"15.5")) UTF8String];   /* matches the availability answer */
    double memGB = [c[@"MemSizeGB"] doubleValue];             /* MemSizeGB: what hw.memsize reports (engine memory budgets) */
    if (memGB <= 0 && !newp && oldp && oldlenp && !strcmp(name, "hw.memsize")) memGB = MSFitMemSizeGB();
    if (memGB > 0 && !newp && oldp && oldlenp && *oldlenp >= sizeof(uint64_t) && !strcmp(name, "hw.memsize")) {
        uint64_t v = (uint64_t)(memGB * 1073741824.0); memcpy(oldp, &v, sizeof v); *oldlenp = sizeof v;
        static int said; if (!said++) MSLogf(@"sysctl hw.memsize -> %.2f GB (%@)", memGB, [c[@"MemSizeGB"] doubleValue] > 0 ? @"MemSizeGB" : @"fitted to iOS's per-app limit");
        return 0;
    }
    int cpus = [c[@"CPUCount"] intValue];
    if (cpus > 0 && !newp && oldp && oldlenp && *oldlenp >= sizeof(int) &&
        (!strcmp(name, "hw.ncpu") || !strcmp(name, "hw.physicalcpu") || !strcmp(name, "hw.logicalcpu") || !strcmp(name, "hw.activecpu") ||
         !strcmp(name, "hw.physicalcpu_max") || !strcmp(name, "hw.logicalcpu_max"))) {
        if (*oldlenp >= sizeof(long long)) { long long v = cpus; memcpy(oldp, &v, sizeof v); *oldlenp = sizeof v; } else { memcpy(oldp, &cpus, sizeof cpus); *oldlenp = sizeof cpus; }
        return 0;
    }
    /* A18 Pro: perflevel0 = 2 performance cores, perflevel1 = 4 efficiency cores; with CPUCount keep them consistent */
    if (cpus > 0 && !newp && oldp && oldlenp && *oldlenp >= sizeof(int) && !strncmp(name, "hw.perflevel", 12) &&
        (strstr(name, "logicalcpu") || strstr(name, "physicalcpu"))) {
        int real = 0; size_t rl = sizeof real;
        static int (*rs)(const char *, void *, size_t *, void *, size_t); if (!rs) rs = (int (*)(const char *, void *, size_t *, void *, size_t))dlsym(RTLD_NEXT, "sysctlbyname");
        if (rs && rs("hw.perflevel0.logicalcpu", &real, &rl, NULL, 0) != 0) real = 2;
        int p0 = MIN(real, cpus), v = name[12] == '0' ? p0 : MAX(0, cpus - p0);
        if (*oldlenp >= sizeof(long long)) { long long w = v; memcpy(oldp, &w, sizeof w); *oldlenp = sizeof w; } else { memcpy(oldp, &v, sizeof v); *oldlenp = sizeof v; }
        static int said; if (said++ < 4) MSLogf(@"sysctl %s -> %d (CPUCount %d)", name, v, cpus);
        return 0;
    }
    if (fake && !newp) {
        size_t n = strlen(fake) + 1;
        if (oldp && oldlenp) { if (*oldlenp < n) { *oldlenp = n; errno = ENOMEM; return -1; } memcpy(oldp, fake, n); }
        if (oldlenp) *oldlenp = n; return 0;
    }
    static int (*real)(const char *, void *, size_t *, void *, size_t); if (!real) real = (int (*)(const char *, void *, size_t *, void *, size_t))dlsym(RTLD_NEXT, "sysctlbyname");
    size_t inLen = oldlenp ? *oldlenp : 0;
    int r = real ? real(name, oldp, oldlenp, newp, newlen) : -1; int e = errno;
    static NSMutableSet *seen; static dispatch_once_t o; dispatch_once(&o, ^{ seen = [NSMutableSet set]; });
    NSString *k = @(name); BOOL first; @synchronized (seen) { first = ![seen containsObject:k]; if (first) [seen addObject:k]; }
    if (first) {
        unsigned long long v = 0; if (r == 0 && oldp && oldlenp) memcpy(&v, oldp, MIN(*oldlenp, sizeof v));
        MSLogf(@"sysctl %s -> %d%s, buf %zu, len %zu, value %#llx", name, r, r ? [NSString stringWithFormat:@" errno %d", e].UTF8String : "", inLen, oldlenp ? *oldlenp : 0, v);
    }
    errno = e; return r;
}


/* the shim exports _mmap & co itself, so a plain call here would recurse: use libsystem's directly */
static void *(*kmmap)(void *, size_t, int, int, int, off_t); static int (*kmunmap)(void *, size_t);
static int (*kmadvise)(void *, size_t, int); static int (*kmprotect)(void *, size_t, int);
__attribute__((constructor(101))) static void MSResolveVM(void) {
    void *h = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOLOAD | RTLD_LAZY);
    kmmap = dlsym(h, "mmap"); kmunmap = dlsym(h, "munmap"); kmadvise = dlsym(h, "madvise"); kmprotect = dlsym(h, "mprotect");
}
/* ---------------------------------------------------------------- thread priority (QoS)
 * The engine sets its worker threads' QoS itself (pthread_set_qos_class_self_np, rerouted here by ios_retarget.py).
 * Values tuned for a Mac's 8+ performance cores make iOS park job/render threads on the 4 efficiency cores of an
 * A18 Pro. Default/utility requests become user-initiated (background stays background: streaming IO, shader
 * caches). ThreadQoS = NO keeps the game's values. */
static pthread_t g_slowWorker[8]; static _Atomic int g_slowWorkerN;   /* workers cool mode put on the efficiency cores */
int ms_pthread_set_qos_class_self_np(qos_class_t q, int rel) __asm("_pthread_set_qos_class_self_np");
int ms_pthread_set_qos_class_self_np(qos_class_t q, int rel) {
    static int (*real)(qos_class_t, int); static int boost = -1;
    if (!real) real = dlsym(dlopen("/usr/lib/system/libsystem_pthread.dylib", RTLD_NOLOAD | RTLD_LAZY), "pthread_set_qos_class_self_np");
    if (boost < 0) boost = ![MSConfig()[@"ThreadQoS"] isEqual:@NO];
    qos_class_t want = q;
    if (boost && (q == QOS_CLASS_UTILITY || q == QOS_CLASS_DEFAULT || q == QOS_CLASS_UNSPECIFIED)) want = QOS_CLASS_USER_INITIATED;
    /* Cool mode (always on; macshim.plist CoolMode = NO turns it off): the 5 job
       workers (redDispatcher*) ask for user-interactive QoS, which keeps them on the A18 Pro's 2 performance cores
       next to the game and render threads - the phone throttles within a minute or two. At utility QoS iOS runs them
       on the 4 efficiency cores, which do the same parallel work for a fraction of the power; the game and render
       threads keep the performance cores. All 5 there made frame times uneven (the game thread waits for their jobs every
       frame, and the slow cores answer late), while the 2 performance cores still had room: workers 1-2 stay on
       them, the rest go to the efficiency cores (CoolFastWorkers, default 2). */
    char nm[64] = ""; pthread_getname_np(pthread_self(), nm, sizeof nm);
    static int cool = -1;
    if (cool < 0) cool = ![MSConfig()[@"CoolMode"] isEqual:@NO];
    static int fastW = -1; if (fastW < 0) fastW = (int)MAX(0, MSCfgD(@"CoolFastWorkers", 2));
    if (cool && !strncmp(nm, "redDispatcher", 13) && q > QOS_CLASS_UTILITY) want = atoi(nm + 13) <= fastW ? QOS_CLASS_USER_INITIATED : QOS_CLASS_UTILITY;
    if (want == QOS_CLASS_UTILITY && !strncmp(nm, "redDispatcher", 13)) { int i = g_slowWorkerN; if (i < 8) { g_slowWorker[i] = pthread_self(); g_slowWorkerN = i + 1; } }
    static _Atomic int n; if (n++ < 40) {
        MSLogf(@"thread '%s' asks QoS %#x%@", nm, q, want != q ? [NSString stringWithFormat:@" -> %#x", want] : @""); }
    return real ? real(want, rel) : 0;
}
/* ---------------------------------------------------------------- job wake-ups: spin a little before sleeping
 * Profile of a hot phone in the city (~20 FPS, GPU half idle): the game thread spends 70-95 % of its time waiting for the
 * frame's jobs (os_sync_wait_on_address from red::Atomic::Wait, 0x10000754c), and the 5 job workers sleep in
 * dispatch_semaphore_wait as soon as their queue is empty (red job queue 0x103974e34 never spins) and are woken by
 * dispatch_semaphore_signal for the next job - hundreds of times a frame. On a Mac a wake-up costs microseconds; on a
 * throttled iPhone, waking a sleeping core costs far more, and 7-15 % of every worker's samples were the sleep/wake itself.
 * Now workers and the game thread first watch for the new job / the changed value for a few tens of microseconds and
 * only then sleep. The spin time adapts every 30 s: longer while spins catch the wake-up, shorter while they don't.
 * Result on the phone: 70-77 % of worker waits caught, hot-city FPS unchanged (22.6 vs 21.3) -> opt-in, JobSpin = YES;
 * WorkerSpinUs / GameSpinUs set the starting times (default 40 / 60 us). */
static _Atomic uint64_t g_spinTicks[3];                 /* [1] workers, [2] game thread; mach ticks */
static _Atomic long long g_spinWaits[3], g_spinHits[3];
static double g_spinUs[3];
static __thread int t_spinKind = -1, t_spinCheck;
static void MSSpinInit(void);
static int MSSpinKind(void) {
    if (t_spinKind > 0) return t_spinKind;
    if (t_spinKind == 0 && (++t_spinCheck & 255)) return 0;        /* not (yet) named: look again now and then */
    char nm[64] = ""; pthread_getname_np(pthread_self(), nm, sizeof nm);
    t_spinKind = !strncmp(nm, "redDispatcher", 13) ? 1 : !strcmp(nm, "GameThread") ? 2 : 0;
    if (t_spinKind) { static dispatch_once_t o; dispatch_once(&o, ^{ MSSpinInit(); }); }
    return t_spinKind;
}
static uint64_t MSUsToTicks(double us) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (uint64_t)(us * 1000.0 * tb.denom / tb.numer); }
static void MSSpinInit(void) {                      /* first wait of a worker / the game thread (the config is readable by then) */
    if (![MSConfig()[@"JobSpin"] boolValue]) return;            /* opt-in: caught 70 % of waits but no FPS gain (22.6 vs 21.3), costs power */
    g_spinUs[1] = MSCfgD(@"WorkerSpinUs", 40); g_spinUs[2] = MSCfgD(@"GameSpinUs", 60);
    for (int k = 1; k < 3; k++) g_spinTicks[k] = g_spinUs[k] > 0 ? MSUsToTicks(g_spinUs[k]) : 0;
    MSLogf(@"job wake-ups: workers spin %.0f us, game thread %.0f us before sleeping", g_spinUs[1], g_spinUs[2]);
}
static void MSSpinPause(void) { for (int i = 0; i < 8; i++) __asm__ volatile("isb" ::: "memory"); }
long ms_dispatch_semaphore_wait(dispatch_semaphore_t s, dispatch_time_t t) __asm("_dispatch_semaphore_wait");
long ms_dispatch_semaphore_wait(dispatch_semaphore_t s, dispatch_time_t t) {
    static long (*real)(dispatch_semaphore_t, dispatch_time_t);
    if (!real) real = (long (*)(dispatch_semaphore_t, dispatch_time_t))dlsym(dlopen("/usr/lib/system/libdispatch.dylib", RTLD_NOLOAD | RTLD_LAZY), "dispatch_semaphore_wait");
    uint64_t spin;
    if (t == DISPATCH_TIME_FOREVER && MSSpinKind() == 1 && (spin = g_spinTicks[1])) {
        g_spinWaits[1]++;
        if (real(s, DISPATCH_TIME_NOW) == 0) { g_spinHits[1]++; return 0; }
        uint64_t end = mach_absolute_time() + spin;
        do { MSSpinPause(); if (real(s, DISPATCH_TIME_NOW) == 0) { g_spinHits[1]++; return 0; } } while (mach_absolute_time() < end);
    }
    return real(s, t);
}
int ms_os_sync_wait_on_address(void *a, uint64_t v, size_t sz, uint32_t fl) __asm("_os_sync_wait_on_address");
int ms_os_sync_wait_on_address(void *a, uint64_t v, size_t sz, uint32_t fl) {
    static int (*real)(void *, uint64_t, size_t, uint32_t);
    if (!real) real = (int (*)(void *, uint64_t, size_t, uint32_t))dlsym(dlopen("/usr/lib/system/libsystem_platform.dylib", RTLD_NOLOAD | RTLD_LAZY), "os_sync_wait_on_address");
    uint64_t spin;
    if ((sz == 4 || sz == 8) && MSSpinKind() == 2 && (spin = g_spinTicks[2])) {
        g_spinWaits[2]++;
        uint64_t end = mach_absolute_time() + spin;
        do {                                                  /* the caller re-checks its condition: returning early is allowed */
            uint64_t cur = sz == 4 ? __atomic_load_n((uint32_t *)a, __ATOMIC_ACQUIRE) : __atomic_load_n((uint64_t *)a, __ATOMIC_ACQUIRE);
            if (cur != (sz == 4 ? (uint32_t)v : v)) { g_spinHits[2]++; return 0; }
            MSSpinPause();
        } while (mach_absolute_time() < end);
    }
    return real(a, v, sz, fl);
}
/* every 30 s: log, and adapt each spin time to what it catches */
static NSString *MSSpinReport(double dt) {
    if (!g_spinTicks[1] && !g_spinTicks[2]) return nil;
    static long long lw[3], lh[3]; NSMutableArray *parts = [NSMutableArray array];
    const char *names[3] = { "", "workers", "game thread" };
    for (int k = 1; k < 3; k++) {
        long long w = g_spinWaits[k] - lw[k], h = g_spinHits[k] - lh[k]; lw[k] = g_spinWaits[k]; lh[k] = g_spinHits[k];
        if (!g_spinTicks[k] || w <= 0) continue;
        double rate = (double)h / w, was = g_spinUs[k];
        if (rate > 0.5 && g_spinUs[k] < 60) g_spinUs[k] = MIN(60, g_spinUs[k] * 1.25);
        else if (rate < 0.15 && g_spinUs[k] > 10) g_spinUs[k] = MAX(10, g_spinUs[k] * 0.7);
        g_spinTicks[k] = MSUsToTicks(g_spinUs[k]);
        [parts addObject:[NSString stringWithFormat:@"%s %.0f waits/s, %.0f%% caught by a %.0f us spin%@", names[k], w / dt, 100 * rate, was,
                          was != g_spinUs[k] ? [NSString stringWithFormat:@" (now %.0f us)", g_spinUs[k]] : @""]];
    }
    return parts.count ? [@"job wake-ups: " stringByAppendingString:[parts componentsJoinedByString:@"; "]] : nil;
}

/* ---------------------------------------------------------------- sched_yield back-off
 * The engine's spinlocks (~800 sites) spin 16 times, then call sched_yield in a loop while they wait. On a Mac that
 * is cheap; on an iPhone the 5 job workers (each ~43% CPU, evenly - the spinning signature) burn power and heat while
 * waiting, the phone throttles, and FPS drops. A thread that keeps yielding back to back now sleeps a little instead:
 * 20 us after 32 yields in a row, 100 us after 256. The count resets once the thread stops yielding for 1 ms (it got
 * the lock / found work), so real work never waits. YieldBackoff = NO turns it off. */
_Atomic long long g_yields, g_yieldSleeps;
/* engine threads ask for SCHED_RR (fixed "real-time" priority 41-47, see the priority table at 0x104a4c9f0). On a Mac
   with 8+ cores that's fine; on the iPhone's 6 they fill every core above the system threads that deliver mouse and
   keyboard input, so above ~30 FPS input arrived late and jittery. They run as normal (timeshare) threads at the same
   priority instead, which the scheduler shares fairly. RealtimeThreads = YES keeps the Mac policy. */
static int MSThreadPolicy(int policy) {
    static int keep = -1; if (keep < 0) keep = [MSConfig()[@"RealtimeThreads"] boolValue];
    if (keep || (policy != SCHED_RR && policy != SCHED_FIFO)) return policy;
    static _Atomic int n; if (n++ < 3) MSLogf(@"threads: engine asked for %s scheduling - using normal scheduling at the same priority", policy == SCHED_RR ? "round-robin real-time" : "FIFO real-time");
    return SCHED_OTHER;
}
int ms_pthread_attr_setschedpolicy(pthread_attr_t *a, int policy) __asm("_pthread_attr_setschedpolicy");
int ms_pthread_attr_setschedpolicy(pthread_attr_t *a, int policy) {
    static int (*real)(pthread_attr_t *, int); if (!real) real = (int (*)(pthread_attr_t *, int))dlsym(RTLD_NEXT, "pthread_attr_setschedpolicy");
    return real(a, MSThreadPolicy(policy));
}
int ms_pthread_setschedparam(pthread_t t, int policy, const struct sched_param *p) __asm("_pthread_setschedparam");
int ms_pthread_setschedparam(pthread_t t, int policy, const struct sched_param *p) {
    static int (*real)(pthread_t, int, const struct sched_param *); if (!real) real = (int (*)(pthread_t, int, const struct sched_param *))dlsym(RTLD_NEXT, "pthread_setschedparam");
    return real(t, MSThreadPolicy(policy), p);
}
int ms_sched_yield(void) __asm("_sched_yield");
int ms_sched_yield(void) {
    static int (*real)(void); static int on = -1;
    if (!real) real = dlsym(dlopen("/usr/lib/system/libsystem_c.dylib", RTLD_NOLOAD | RTLD_LAZY), "sched_yield");
    if (on < 0) on = ![MSConfig()[@"YieldBackoff"] isEqual:@NO];
    static __thread unsigned run; static __thread uint64_t last;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    run = now - last > 1000000 ? 1 : run + 1; last = now; g_yields++;
    if (on && run > 32) {
        struct timespec ts = { 0, run > 256 ? 100000 : 20000 }; g_yieldSleeps++;
        nanosleep(&ts, NULL); return 0;
    }
    return real ? real() : 0;
}
/* ---------------------------------------------------------------- address-space budget (mmap/munmap/madvise/mprotect)
 * Before main() the engine reserves ~118 GB of anonymous address space (16+64+32+4+1+1+0.5 GB). With the
 * extended-virtual-addressing entitlement an iPhone 16 Pro Max gets one 64 GB region (0x70_0000_0000-0x80_0000_0000)
 * plus ~1 GB, so the 64 GB reservation fails and the engine writes through the NULL it gets back.
 * The engine finds a pointer's pool by address range [base, base+requested), so ranges must never overlap: simply
 * shrinking every pool breaks frees. Instead every reservation the kernel can satisfy is left alone, and the one
 * that can't is placed at the very TOP of the address space with a smaller real backing (TopRealGB, default 1):
 * the unbacked rest of its range lies above the highest mappable address, where no other pointer can ever be.
 * The pools are bump allocators that only touch what they hand out; munmap/madvise/mprotect are clipped to what
 * is really mapped. Tunable in macshim.plist: TopRealGB. */
typedef struct { uintptr_t base, real, asked; } MSRegion;
static MSRegion g_regions[8]; static int g_nregions; static os_unfair_lock g_reglock = OS_UNFAIR_LOCK_INIT;
static NSString *MSCallerStr(void *ra) {      /* "image@0xaddr" with the image's unslid vmaddr, so it matches otool/objdump */
    Dl_info i; if (!dladdr(ra, &i)) return [NSString stringWithFormat:@"%p", ra];
    const char *n = strrchr(i.dli_fname, '/'); intptr_t slide = 0;
    for (uint32_t k = 0; k < _dyld_image_count(); k++) if (_dyld_get_image_header(k) == i.dli_fbase) slide = _dyld_get_image_vmaddr_slide(k);
    return [NSString stringWithFormat:@"%s@%#lx", n ? n + 1 : i.dli_fname, (unsigned long)((uintptr_t)ra - slide)];
}
static NSDictionary *MSConfig(void);
static NSInteger MSPref(NSString *k, NSInteger def);
static double MSCfgD(NSString *k, double def) { id v = MSConfig()[k]; return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : def; }
/* clip [p, p+len) against top-placed regions; returns the length that is really mapped from p (0 = nothing real) */
static size_t MSClip(uintptr_t p, size_t len, BOOL *inRegion) {
    size_t out = len; *inRegion = NO;
    os_unfair_lock_lock(&g_reglock);
    for (int i = 0; i < g_nregions; i++) {
        MSRegion r = g_regions[i];
        if (p >= r.base && p < r.base + r.asked) { *inRegion = YES; uintptr_t end = r.base + r.real; out = p >= end ? 0 : (p + len > end ? end - p : len); break; }
    }
    os_unfair_lock_unlock(&g_reglock);
    return out;
}
/* largest free block [lo, hi) of address space, found by probing (1 GB precision) */
static BOOL MSLargestFree(uintptr_t *lo, size_t *size) {
    size_t a = (size_t)1 << 30, b = (size_t)1 << 40; void *best = NULL; size_t bestSz = 0;
    while (a <= b) {
        size_t m = ((a + b) / 2) & ~(((size_t)1 << 30) - 1); if (m < ((size_t)1 << 30)) break;
        void *p = kmmap(NULL, m, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p != MAP_FAILED) { kmunmap(p, m); best = p; bestSz = m; a = m + ((size_t)1 << 30); } else b = m - ((size_t)1 << 30);
    }
    if (!best) return NO; *lo = (uintptr_t)best; *size = bestSz; return YES;
}
static void *MSPlaceAtTop(size_t len, int prot, int flags) {
    uintptr_t lo; size_t free_; if (!MSLargestFree(&lo, &free_)) return MAP_FAILED;
    uintptr_t top = lo + free_;
    size_t real = (size_t)(MSCfgD(@"TopRealGB", 1) * 1073741824.0) & ~(size_t)0xfffffff;
    if (real > free_) real = free_;
    void *hint = (void *)(top - real), *p = kmmap(hint, real, prot, flags & ~MAP_FIXED, -1, 0);
    if (p != hint) { if (p != MAP_FAILED) kmunmap(p, real); MSLogf(@"top placement failed (wanted %p, got %p)", hint, p); return MAP_FAILED; }
    os_unfair_lock_lock(&g_reglock); g_regions[g_nregions++] = (MSRegion){ (uintptr_t)p, real, len }; os_unfair_lock_unlock(&g_reglock);
    MSLogf(@"reservation of %.2f GB does not fit (largest free %.2f GB): placed at top of address space %p, %.2f GB backed, rest above the VA limit",
           len / 1073741824.0, free_ / 1073741824.0, p, real / 1073741824.0);
    return p;
}
static NSString *MSBacktraceStr(int depth) {
    void *f[16]; int n = backtrace(f, 16); NSMutableArray *a = [NSMutableArray array];
    for (int k = 1; k < n && (int)a.count < depth; k++) [a addObject:MSCallerStr(f[k])];
    return [a componentsJoinedByString:@" < "];
}
/* Pool reservations, new layout (needs the pool-end patch from ios_retarget.py): the engine's two reserve functions
 * do  bl mmap ; cmn x0,#1 ; b.eq fail ; add x1,x0,x19  and keep [base, x1) as the pool. The patch NOPs the add, so the
 * pool end is the x1 this mmap returns: the shim maps a smaller pool (PoolCapGB, default 8) and tells the engine the
 * real end. No overlap, nothing above the VA limit, and ~20 GB of the 64 GB region stays free for the GPU driver
 * (IOGPU command-buffer storage) and malloc. Without that headroom the first render pass aborted in
 * IOGPUMetalCommandBufferStorageAllocResourceAtIndex. */
typedef struct { void *p; uintptr_t end; } MSMapRet;      /* returned in x0 / x1 */
typedef struct { uintptr_t base; size_t real, asked, guard; } MSPool;
static MSPool g_pools[16]; static int g_npools;
static BOOL MSIsPatchedPoolSite(void *ra) {
    const uint32_t *i = (const uint32_t *)ra;               /* ra = instruction after the bl */
    return MSCallerIsMainExe(ra) && i[0] == 0xb100041f && (i[1] & 0xff00001f) == 0x54000000 && i[2] == 0xd503201f;
}
/* Without the extended-virtual-addressing entitlement there is no 64 GB region at 0x70_0000_0000, only the normal
 * (much smaller) address space. Then the pools are sized to fit it ("compact" layout): about CompactShare (default
 * 0.45) of the address space that can be reserved goes to the pools, the rest stays free for the GPU driver and malloc.
 * Pools only touch what they hand out (the game used ~0.5-1.2 GB of each 8 GB pool), so smaller caps cost nothing
 * until a pool really fills. CompactPools = YES forces this layout, NO never uses it. */
static int g_vaCompact = -1; static double g_vaBudgetGB, g_vaTotalGB;
static void MSVAInit(void) {
    if (g_vaCompact >= 0) return;
    void *t = kmmap((void *)0x7000000000, (size_t)1 << 30, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    BOOL big = t == (void *)0x7000000000; if (t != MAP_FAILED) kmunmap(t, (size_t)1 << 30);
    id force = MSConfig()[@"CompactPools"]; if (force) big = ![force boolValue];
    void *maps[256]; size_t sizes[256]; int n = 0; size_t total = 0;      /* reservable address space, 256 MB precision */
    for (size_t sz = (size_t)512 << 30; sz >= ((size_t)256 << 20) && n < 256; ) {
        void *p = kmmap(NULL, sz, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) { sz >>= 1; continue; }
        maps[n] = p; sizes[n++] = sz; total += sz;
    }
    for (int i = 0; i < n; i++) kmunmap(maps[i], sizes[i]);
    g_vaTotalGB = total / 1073741824.0; g_vaCompact = !big;
    if (MSCfgD(@"CompactVAGB", 0) > 0) { g_vaTotalGB = MSCfgD(@"CompactVAGB", 0); MSLogf(@"(test) acting as if %.1f GB of address space were reservable", g_vaTotalGB); }  /* test a free account's small address space on a paid install */
    double share = MSCfgD(@"CompactShare", 0.45); if (share < 0.1) share = 0.1; if (share > 0.8) share = 0.8;
    g_vaBudgetGB = g_vaTotalGB * share;
    MSLogf(@"address space: %.1f GB reservable, %@", g_vaTotalGB, big ? @"extended (64 GB region): normal pool layout"
           : [NSString stringWithFormat:@"no extended-virtual-addressing: compact pools, %.1f GB for them", g_vaBudgetGB]);
}
/* compact cap for a pool the engine asked `asked` bytes for: the engine makes 3 big pools (16/32/64 GB), up to ~8 of
   4 GB and a few of <= 1 GB; the budget is split by weight 4 / 1 / 0.5 */
static double MSCompactCapGB(size_t asked) {
    double u = g_vaBudgetGB / (3 * 4 + 8 * 1 + 3 * 0.5), a = asked / 1073741824.0;
    if (a >= 8) return fmin(fmax(4 * u, 1), 8);
    if (a >= 2) return fmin(fmax(u, 0.5), a);
    return fmin(a, fmax(0.25, u / 2));
}
static void *MSMmapOld(void *addr, size_t len, int prot, int flags, int fd, off_t off);
/* The caller's address is read in this small wrapper: the body below has a big stack frame, so the compiler starts it
   with a ___chkstk_darwin call that overwrites the link register first - __builtin_return_address(0) there gave an
   address inside this shim, every pool reservation looked like "not game code" and the compact (free Apple ID) layout
   was never used (issue #11). */
static MSMapRet MSMmapBody(void *addr, size_t len, int prot, int flags, int fd, off_t off, void *ra) __attribute__((noinline));
MSMapRet ms_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) __asm("_mmap");
MSMapRet ms_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    return MSMmapBody(addr, len, prot, flags, fd, off, __builtin_return_address(0));
}
static MSMapRet MSMmapBody(void *addr, size_t len, int prot, int flags, int fd, off_t off, void *ra) {
    /* With extended virtual addressing (paid account) the pools keep the plain layout that is known to work (the
       kernel maps them at 0x70_0000_0000+). Without it (free Apple ID / SideStore) 8 GB reservations fail, and the old
       fallback gave the engine pools that overlap other memory: those go through the compact layout here.
       PatchedPools = YES uses this path with extended VA too. */
    BOOL poolSite = !addr && fd < 0 && (flags & MAP_ANON) && !(flags & MAP_FIXED) && len >= ((size_t)1 << 30) && MSIsPatchedPoolSite(ra);
    if (!addr && fd < 0 && len >= ((size_t)1 << 30)) {         /* first big reservations: say how they were recognised */
        static int said; if (said++ < 3) {
            const uint32_t *i = (const uint32_t *)ra; Dl_info di; BOOL dl = dladdr(ra, &di);
            MSLogf(@"pool check: %.2f GB from %@ - game code %d (image %p, game %p), patched site %d (%#x %#x %#x)", len / 1073741824.0, MSCallerStr(ra),
                   MSCallerIsMainExe(ra), dl ? di.dli_fbase : NULL, MSMainExeHeader(), poolSite, i[0], i[1], i[2]);
        }
    }
    if (poolSite) MSVAInit();
    if (poolSite && !g_vaCompact && ![MSConfig()[@"PatchedPools"] boolValue]) poolSite = NO;
    if (poolSite) {
        /* per-pool override: PoolCap16GB, PoolCap64GB, ... (by the size the engine asked for), else PoolCapGB */
        double capGB = MSCfgD([NSString stringWithFormat:@"PoolCap%zuGB", len >> 30], MSCfgD(@"PoolCapGB", g_vaCompact ? MSCompactCapGB(len) : 8));
        size_t cap = (size_t)(capGB * 1073741824.0) & ~(size_t)0x3fff, real = len < cap ? len : cap, min = (size_t)256 << 20;
        /* a shrunk pool gets a no-access guard behind it: an engine that writes past the end it was told then faults
           right there (and the crash log names the pool) instead of silently corrupting the next pool */
        size_t guard = real < len ? (size_t)(MSCfgD(@"PoolGuardMB", g_vaCompact ? 16 : 512) * 1048576.0) & ~(size_t)0x3fff : 0;
        void *p = MAP_FAILED;
        /* Keep pools below 64 GB like on macOS (where big mmaps land around 0x3_0000_0000): left to itself iOS puts
           them at 0x70_0000_0000+, and the engine's allocators corrupt their free lists with pointers that high
           (tagged/packed pointers that assume ~36-bit addresses). First fit from 8 GB up, 1 GB steps. */
        /* Each pool on a boundary of its own (power-of-two) size, like the engine's allocators may assume when they
           round an address down to find a block header. Placed upward from 0x70_0000_0000 by hint. */
        if (g_vaCompact && ![MSConfig()[@"PoolAlign"] isEqual:@NO]) {
            /* compact: anywhere the kernel has room, still on a boundary of the pool's own (power-of-two) size -
               over-reserve by the alignment, then give back the head and the tail */
            size_t al = (size_t)1 << 20; while (al < real && al < ((size_t)8 << 30)) al <<= 1;
            void *q = kmmap(NULL, real + guard + al, prot, flags, -1, 0);
            if (q != MAP_FAILED) {
                uintptr_t a = ((uintptr_t)q + al - 1) & ~(uintptr_t)(al - 1), head = a - (uintptr_t)q, tail = al - head;
                if (head) kmunmap(q, head);
                if (tail) kmunmap((void *)(a + real + guard), tail);
                p = (void *)a;
            } else MSLogf(@"pool of %.2f GB (+%zu MB alignment): no room - trying smaller", real / 1073741824.0, al >> 20);
        }
        if (!g_vaCompact && ![MSConfig()[@"PoolAlign"] isEqual:@NO]) {
            static uintptr_t next = (uintptr_t)0x7000000000;
            size_t al = (size_t)1 << 20; while (al < real && al < ((size_t)8 << 30)) al <<= 1;
            for (int tries = 0; tries < 64 && p == MAP_FAILED; tries++) {
                uintptr_t h = (next + al - 1) & ~(uintptr_t)(al - 1);
                void *q = kmmap((void *)h, real + guard, prot, flags, -1, 0);
                if (q == (void *)h) { p = q; next = h + real + guard; }
                else { if (q != MAP_FAILED) kmunmap(q, real + guard); next = h + al; }
            }
            if (p == MAP_FAILED) MSLogf(@"pool of %.2f GB: no %zu MB-aligned slot", real / 1073741824.0, al >> 20);
        }
        if (p == MAP_FAILED && [MSConfig()[@"PoolsLow"] boolValue]) {
            static uintptr_t cursor = (uintptr_t)8 << 30; const uintptr_t limit = (uintptr_t)64 << 30;
            static dispatch_once_t once; dispatch_once(&once, ^{        /* what occupies the low 64 GB? */
                vm_address_t a = 0; vm_size_t sz; vm_region_basic_info_data_64_t vi; mach_msg_type_number_t cnt; mach_port_t on; uintptr_t last = 0;
                NSMutableString *m = [NSMutableString string];
                for (int n = 0; n < 4000; n++) {
                    cnt = VM_REGION_BASIC_INFO_COUNT_64;
                    if (vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&vi, &cnt, &on) != KERN_SUCCESS) break;
                    if (a >= ((uintptr_t)1 << 40)) break;
                    if (a - last >= ((uintptr_t)256 << 20)) [m appendFormat:@" free %#lx-%#lx (%.1f GB);", (unsigned long)last, (unsigned long)a, (a - last) / 1073741824.0];
                    if (sz >= ((uintptr_t)512 << 20)) [m appendFormat:@" [used %#lx-%#lx %.1f GB prot %d/%d share %d]", (unsigned long)a, (unsigned long)(a + sz), sz / 1073741824.0, vi.protection, vi.max_protection, vi.shared];
                    last = a + sz; a += sz;
                }
                MSLogf(@"VA gaps >= 256 MB:%@ top of last region %#lx", m, (unsigned long)last);
                void *t = kmmap((void *)((uintptr_t)8 << 30), (size_t)1 << 30, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
                MSLogf(@"probe mmap(hint 8 GB, 1 GB) -> %p errno %d", t, errno); if (t != MAP_FAILED) kmunmap(t, (size_t)1 << 30);
                uintptr_t lo; size_t fr; if (MSLargestFree(&lo, &fr)) MSLogf(@"largest free VA block: %#lx, %.0f GB", (unsigned long)lo, fr / 1073741824.0);
                size_t tot = 0; void *blocks[64]; int nb = 0;              /* total mappable VA in 4 GB pieces */
                for (; nb < 64; nb++) { blocks[nb] = kmmap(NULL, (size_t)4 << 30, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0); if (blocks[nb] == MAP_FAILED) break; tot += (size_t)4 << 30; }
                for (int i = 0; i < nb; i++) kmunmap(blocks[i], (size_t)4 << 30);
                MSLogf(@"total free VA (4 GB pieces, max 256): %.0f GB", tot / 1073741824.0);
            });
            for (uintptr_t h = cursor; h + real + guard <= limit; h += (uintptr_t)1 << 30) {
                void *q = kmmap((void *)h, real + guard, prot, flags, -1, 0);
                if (q == (void *)h) { p = q; cursor = (h + real + guard + ((1u << 30) - 1)) & ~(uintptr_t)((1u << 30) - 1); break; }
                if (q != MAP_FAILED) kmunmap(q, real + guard);
            }
            if (p == MAP_FAILED) MSLogf(@"pool of %.2f GB does not fit below 64 GB - placing it high", real / 1073741824.0);
        }
        if (p == MAP_FAILED)
        for (; real >= min; real = (real / 2) & ~(size_t)0x3fff) if ((p = kmmap(NULL, real + guard, prot, flags, -1, 0)) != MAP_FAILED) break;
        if (p != MAP_FAILED) {
            if (guard) kmprotect((char *)p + real, guard, PROT_NONE);
            if (g_npools < 16) g_pools[g_npools++] = (MSPool){ (uintptr_t)p, real, len, guard };
            MSLogf(@"pool reservation %.2f GB -> %.2f GB at %p (engine told the real end)%@ from %@", len / 1073741824.0, real / 1073741824.0, p,
                   guard ? [NSString stringWithFormat:@", %zu MB guard behind it", guard >> 20] : @"", MSBacktraceStr(8));
            return (MSMapRet){ p, (uintptr_t)p + real };
        }
        MSLogf(@"pool reservation %.2f GB FAILED even at %.0f MB (errno %d)", len / 1073741824.0, min / 1048576.0, errno);
        errno = ENOMEM; return (MSMapRet){ MAP_FAILED, 0 };
    }
    static int warned; if (!warned && len >= ((size_t)8 << 30) && MSCallerIsMainExe(ra) && !MSIsPatchedPoolSite(ra)) { warned = 1; MSLogf(@"pool-end patch NOT found in the game binary: using the old top-of-address-space layout (rebuild with the current tools/ios_retarget.py)"); }
    void *p = MSMmapOld(addr, len, prot, flags, fd, off);
    return (MSMapRet){ p, p == MAP_FAILED ? 0 : (uintptr_t)p + len };
}
/* old layout, used when the binary is not patched: see the comment above MSRegion */
static void *MSMmapOld(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    void *r = kmmap(addr, len, prot, flags, fd, off);
    if (r == MAP_FAILED && errno == ENOMEM && !addr && (flags & MAP_ANON) && !(flags & MAP_FIXED) && g_nregions < 1) {
        void *t = MSPlaceAtTop(len, prot, flags);
        if (t != MAP_FAILED) return t;
        errno = ENOMEM;
    } else if (r == MAP_FAILED && errno == ENOMEM && !addr && (flags & MAP_ANON) && !(flags & MAP_FIXED) && g_nregions < 8
               && MSCfgD(@"FallbackRealGB", 0.5) > 0) {
        /* experimental: no top slot left. Back a smaller part and leave a PROT_NONE guard behind it. The pool's
           address range can now overlap later mappings, so this may misattribute frees. */
        size_t real = (size_t)(MSCfgD(@"FallbackRealGB", 0.5) * 1073741824.0) & ~(size_t)0xfffff, guard = (size_t)64 << 20;
        if (real < len) {
            void *p = kmmap(NULL, real + guard, PROT_NONE, flags, -1, 0);
            if (p != MAP_FAILED && (prot == PROT_NONE || kmprotect(p, real, prot) == 0)) {
                os_unfair_lock_lock(&g_reglock); g_regions[g_nregions++] = (MSRegion){ (uintptr_t)p, real, len }; os_unfair_lock_unlock(&g_reglock);
                MSLogf(@"FALLBACK: reservation of %.2f GB shrunk to %.2f GB + guard at %p (from %@)", len / 1073741824.0, real / 1073741824.0, p, MSBacktraceStr(4));
                return p;
            }
            if (p != MAP_FAILED) kmunmap(p, real + guard);
        }
        errno = ENOMEM;
    }
    if (fd >= 0) {          /* file mappings: external drives (userfsd/FSKit) may refuse mmap; log, and emulate read-only ones */
        static int nf; if (nf++ < 40 || r == MAP_FAILED) MSLogf(@"file mmap fd=%d len=%#zx off=%#llx prot=%d flags=%#x -> %p%s", fd, len, (long long)off, prot, flags, r, r == MAP_FAILED ? strerror(errno) : "");
        if (r == MAP_FAILED && !(prot & PROT_WRITE && flags & MAP_SHARED) && len <= ((size_t)256 << 20)) {
            void *a = kmmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (a != MAP_FAILED) {
                size_t got = 0; ssize_t k;
                while (got < len && (k = pread(fd, (char *)a + got, len - got, off + (off_t)got)) > 0) got += (size_t)k;
                kmprotect(a, len, prot); MSLogf(@"  emulated with pread (%zu bytes read)", got); return a;
            }
        }
        return r;
    }
    if (r == MAP_FAILED || len >= ((size_t)1 << 30))
        MSLogf(@"mmap %.2f GB prot=%d flags=%#x -> %p%@", len / 1073741824.0, prot, flags, r, r == MAP_FAILED ? [NSString stringWithFormat:@" FAILED errno=%d (from %@)", errno, MSBacktraceStr(5)] : @"");
    return r;
}
int ms_munmap(void *p, size_t len) __asm("_munmap");
int ms_munmap(void *p, size_t len) {
    os_unfair_lock_lock(&g_reglock);
    for (int i = 0; i < g_nregions; i++) if (g_regions[i].base == (uintptr_t)p && len >= g_regions[i].asked) {   /* whole reservation released */
        MSRegion r = g_regions[i]; g_regions[i] = g_regions[--g_nregions]; os_unfair_lock_unlock(&g_reglock);
        return kmunmap(p, r.real);
    }
    os_unfair_lock_unlock(&g_reglock);
    BOOL in; size_t n = MSClip((uintptr_t)p, len, &in); if (in && !n) return 0;
    return kmunmap(p, n);
}
int ms_madvise(void *p, size_t len, int adv) __asm("_madvise");
/* counts per advice value; KeepFreedPages = YES turns MADV_FREE / MADV_FREE_REUSABLE / MADV_DONTNEED into no-ops:
   iOS really reclaims such pages under memory pressure (macOS rarely does), and they come back zero-filled */
static _Atomic long long g_madv[16], g_madvBytes[16];
static NSString *MSMadviseStats(void) {
    NSMutableString *m = [NSMutableString string];
    for (int i = 0; i < 16; i++) if (g_madv[i]) [m appendFormat:@" adv%d: %lld calls %.0f MB;", i, g_madv[i], g_madvBytes[i] / 1048576.0];
    return m;
}
int ms_madvise(void *p, size_t len, int adv) {
    if (adv >= 0 && adv < 16) { g_madv[adv]++; g_madvBytes[adv] += (long long)len; }
    static int keep = -1; if (keep < 0) keep = [MSConfig()[@"KeepFreedPages"] boolValue];
    if (keep && (adv == MADV_FREE || adv == MADV_FREE_REUSABLE || adv == MADV_DONTNEED)) return 0;
    BOOL in; size_t n = MSClip((uintptr_t)p, len, &in); if (in && !n) return 0; return kmadvise(p, n, adv);
}
int ms_mprotect(void *p, size_t len, int prot) __asm("_mprotect");
int ms_mprotect(void *p, size_t len, int prot) {
    BOOL in; size_t n = MSClip((uintptr_t)p, len, &in);
    if (in && n < len) MSLogf(@"mprotect %p +%#zx past the real end of a shrunk reservation (clipped to %#zx)", p, len, n);
    if (in && !n) return 0; return kmprotect(p, n, prot);
}

/* Diagnostic: how much address space does this process get? (largest single anon mapping + total) */
static void MSProbeVA(void) {
    void *maps[256]; size_t sizes[256]; int n = 0; size_t total = 0, first = 0;
    for (size_t sz = (size_t)512 << 30; sz >= ((size_t)1 << 30) && n < 256; ) {
        void *p = kmmap(NULL, sz, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) { sz >>= 1; continue; }
        if (!first) first = sz; maps[n] = p; sizes[n++] = sz; total += sz;
    }
    MSLogf(@"VA probe: largest single mapping %.0f GB, total reservable %.0f GB in %d chunks", first / 1073741824.0, total / 1073741824.0, n);
    for (int i = 0; i < n; i++) kmunmap(maps[i], sizes[i]);
}


/* ---------------------------------------------------------------- case-insensitive game paths
 * The Mac build expects a case-insensitive file system (it opens archive/mac/content, GOG ships archive/Mac/content).
 * App containers on iOS are case-sensitive, so when a file call from the game fails with ENOENT the path is resolved
 * one component at a time ignoring case (results cached) and the call is retried. Only paths that resolve change. */
#include <dirent.h>
static DIR *(*k_opendir)(const char *); static char *(*k_realpath)(const char *, char *); static int (*k_stat)(const char *, struct stat *);
static int (*k_open)(const char *, int, ...); static FILE *(*k_fopen)(const char *, const char *); static int (*k_access)(const char *, int);
static struct dirent *(*k_readdir)(DIR *); static int (*k_closedir)(DIR *);
static int (*k_lstat)(const char *, struct stat *), (*k_fstat)(int, struct stat *);
static int (*k_mkdir)(const char *, mode_t), (*k_rmdir)(const char *), (*k_unlink)(const char *), (*k_rename)(const char *, const char *);
static ssize_t (*k_readlink)(const char *, char *, size_t);
static char *(*k_getenv)(const char *); static int (*k_getpwuid_r)(uid_t, struct passwd *, char *, size_t, struct passwd **);
__attribute__((constructor(102))) static void MSResolveFS(void);
#define MS_FS(k) do { if (!(k)) MSResolveFS(); } while (0)   /* a call before constructor 102 resolves here instead of jumping to NULL */
__attribute__((constructor(102))) static void MSResolveFS(void) {
    k_opendir = (DIR *(*)(const char *))dlsym(RTLD_NEXT, "opendir"); k_realpath = (char *(*)(const char *, char *))dlsym(RTLD_NEXT, "realpath$DARWIN_EXTSN");
    k_stat = (int (*)(const char *, struct stat *))dlsym(RTLD_NEXT, "stat"); k_open = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open");
    k_fopen = (FILE *(*)(const char *, const char *))dlsym(RTLD_NEXT, "fopen"); k_access = (int (*)(const char *, int))dlsym(RTLD_NEXT, "access");
    k_readdir = dlsym(RTLD_NEXT, "readdir"); k_closedir = dlsym(RTLD_NEXT, "closedir");
    k_lstat = dlsym(RTLD_NEXT, "lstat"); k_fstat = dlsym(RTLD_NEXT, "fstat");
    k_mkdir = dlsym(RTLD_NEXT, "mkdir"); k_rmdir = dlsym(RTLD_NEXT, "rmdir");
    k_unlink = dlsym(RTLD_NEXT, "unlink"); k_rename = dlsym(RTLD_NEXT, "rename");
    k_readlink = dlsym(RTLD_NEXT, "readlink");
    k_getenv = dlsym(RTLD_NEXT, "getenv"); k_getpwuid_r = dlsym(RTLD_NEXT, "getpwuid_r");
}
static NSMutableDictionary *g_caseCache; static os_unfair_lock g_caseLock = OS_UNFAIR_LOCK_INIT;
/* Save files can be created, replaced or removed while the engine is running. Never
   reuse a cached case-insensitive lookup (including a cached miss) inside saves. */
static const char *MSSavePathSuffix(const char *path) {
    if (!path) return NULL;
    const char *base = "/CD Projekt Red/Cyberpunk 2077/saves";
    const char *p = strcasestr(path, base);
    if (p) {
        const char *end = p + strlen(base);
        if (!*end || *end == '/') return end;
    }
    if (!strncasecmp(path, "saves", 5) && (!path[5] || path[5] == '/')) return path + 5;
    return NULL;
}
static _Atomic unsigned g_saveFSLogCount;
static _Atomic BOOL g_verboseSaveDiagnostics;
static void MSNoteSaveResult(const char *fn, const char *path, BOOL failed, int err) {
    BOOL verbose = atomic_load(&g_verboseSaveDiagnostics);
    if (!verbose && (!failed || err == ENOENT)) return;
    const char *suffix = MSSavePathSuffix(path);
    if (suffix && g_saveFSLogCount++ < (verbose ? 2000 : 40))
        MSLogf(@"save fs: %s saves%s [%zu chars] %s errno=%d", fn, suffix, strlen(path), failed ? "failed" : "ok", failed ? err : 0);
}
/* returns a malloc'd path that exists with different case, or NULL */
static char *MSCaseFix(const char *path) {
    if (!path || !*path) return NULL;
    @autoreleasepool {
        NSString *in = [NSString stringWithUTF8String:path]; if (!in) return NULL;
        if (![in isAbsolutePath]) in = [[NSFileManager.defaultManager currentDirectoryPath] stringByAppendingPathComponent:in];
        NSString *key = in.lowercaseString;
        BOOL cacheable = MSSavePathSuffix(in.fileSystemRepresentation) == NULL;
        if (cacheable) {
            os_unfair_lock_lock(&g_caseLock);
            if (!g_caseCache) g_caseCache = [NSMutableDictionary dictionary];
            id hit = g_caseCache[key];
            os_unfair_lock_unlock(&g_caseLock);
            if (hit) return hit == NSNull.null ? NULL : strdup([hit fileSystemRepresentation]);
        }
        NSArray *parts = in.pathComponents; NSString *cur = @"/"; BOOL changed = NO;
        for (NSUInteger i = 1; i < parts.count; i++) {
            NSString *want = parts[i], *next = [cur stringByAppendingPathComponent:want]; struct stat st;
            if (k_stat(next.fileSystemRepresentation, &st) != 0) {
                NSString *found = nil;
                for (NSString *e in [NSFileManager.defaultManager contentsOfDirectoryAtPath:cur error:nil])
                    if ([e caseInsensitiveCompare:want] == NSOrderedSame) { found = e; break; }
                if (!found) { cur = nil; break; }
                next = [cur stringByAppendingPathComponent:found]; changed = YES;
            }
            cur = next;
        }
        NSString *res = (cur && changed) ? cur : nil;
        if (cacheable) { os_unfair_lock_lock(&g_caseLock); g_caseCache[key] = res ?: (id)NSNull.null; os_unfair_lock_unlock(&g_caseLock); }
        if (res) { static int n; if (n++ < 20) MSLogf(@"case fix: %s -> %@", path, res); }
        return res ? strdup(res.fileSystemRepresentation) : NULL;
    }
}
/* For plugins (ArchiveXL): the engine builds paths like archive/mac/mod, the folder is archive/Mac/mod, and iOS
 * file names are case-sensitive. Writes the existing spelling of path to out (or path itself when nothing differs). */
__attribute__((visibility("default"))) int MSResolvePathCase(const char *path, char *out, size_t cap) {
    char *f = MSCaseFix(path); const char *r = f ? f : path;
    size_t n = strlen(r); int ok = n < cap; if (ok) memcpy(out, r, n + 1);
    free(f); return ok ? 0 : -1;
}
/* path-length audit: REDengine comes from Windows (260-char paths); iOS container paths are ~80 chars longer than
   macOS home paths. Logs every new longest path and anything over 200 chars (first 40). */
static _Atomic size_t g_maxPath;
static void MSNotePath(const char *fn, const char *path) {
    if (!path) return; size_t l = strlen(path);
    static _Atomic int n;
    if (l > g_maxPath) { g_maxPath = l; MSLogf(@"path: new longest %zu chars in %s: %s", l, fn, path); }
    else if (l >= 200 && n++ < 40) MSLogf(@"path: %zu chars in %s: %s", l, fn, path);
}
#define MS_CASE_RETRY(CALL_ORIG, FAILED, CALL_FIXED) \
    MSNotePath(__func__, path); \
    __typeof__(CALL_ORIG) r = CALL_ORIG; \
    int resultErrno = errno; \
    if ((FAILED) && resultErrno == ENOENT) { char *f = MSCaseFix(path); if (f) { r = CALL_FIXED; resultErrno = errno; free(f); } } \
    MSNoteSaveResult(__func__, path, (FAILED), resultErrno); \
    errno = resultErrno; \
    return r;
DIR *ms_opendir(const char *path) __asm("_opendir");
DIR *ms_opendir(const char *path) { MS_CASE_RETRY(k_opendir(path), !r, k_opendir(f)) }
char *ms_realpath(const char *path, char *out) __asm("_realpath$DARWIN_EXTSN");
static char *ms_realpath2(const char *path, char *out) { MS_CASE_RETRY(k_realpath(path, out), !r, k_realpath(f, out)) }
char *ms_realpath(const char *path, char *out) {
    char *r = ms_realpath2(path, out);
    if (r) { size_t l = strlen(r); static _Atomic int n; if (l >= 200 && n++ < 20) MSLogf(@"path: realpath result %zu chars into %s buffer: %s", l, out ? "caller's" : "new", r); }
    return r;
}
int ms_stat(const char *path, struct stat *st) __asm("_stat");
int ms_stat(const char *path, struct stat *st) { MS_CASE_RETRY(k_stat(path, st), r != 0, k_stat(f, st)) }
int ms_access(const char *path, int m) __asm("_access");
int ms_access(const char *path, int m) { MS_CASE_RETRY(k_access(path, m), r != 0, k_access(f, m)) }
FILE *ms_fopen(const char *path, const char *mode) __asm("_fopen");
FILE *ms_fopen(const char *path, const char *mode) { MS_CASE_RETRY(k_fopen(path, mode), !r, k_fopen(f, mode)) }

/* Save Test v2: trace the actual directory entries passed back to REDengine.
 * F_GETPATH also identifies directories opened by a non-shim call. No entries
 * are filtered, fabricated or renamed. Preserve errno across diagnostic work. */
static BOOL MSFDPath(int fd, char out[PATH_MAX]) {
    int saved = errno;
    BOOL ok = fd >= 0 && fcntl(fd, F_GETPATH, out) == 0;
    errno = saved; return ok;
}
static _Atomic unsigned g_saveDirLogCount;
static void MSLogDirEntry(DIR *dir, struct dirent *entry, int err) {
    char path[PATH_MAX];
    if (!atomic_load(&g_verboseSaveDiagnostics) || !dir || !MSFDPath(dirfd(dir), path)) return;
    const char *suffix = MSSavePathSuffix(path);
    if (!suffix || g_saveDirLogCount++ >= 2000) return;
    if (entry) MSLogf(@"save dir: saves%s -> %s type=%u namelen=%u inode=%llu", suffix, entry->d_name,
                     (unsigned)entry->d_type, (unsigned)entry->d_namlen, (unsigned long long)entry->d_ino);
    else MSLogf(@"save dir: saves%s -> %s errno=%d", suffix, err ? "error" : "EOF", err);
}
struct dirent *ms_readdir(DIR *dir) __asm("_readdir");
struct dirent *ms_readdir(DIR *dir) {
    MS_FS(k_readdir);
    int before = errno; errno = 0;
    struct dirent *entry = k_readdir(dir); int after = errno;
    MSLogDirEntry(dir, entry, after);
    errno = after ? after : before;
    return entry;
}
int ms_closedir(DIR *dir) __asm("_closedir");
int ms_closedir(DIR *dir) {
    MS_FS(k_closedir);
    char path[PATH_MAX]; BOOL known = atomic_load(&g_verboseSaveDiagnostics) && dir && MSFDPath(dirfd(dir), path);
    int r = k_closedir(dir), e = errno;
    if (known) MSNoteSaveResult("closedir", path, r != 0, e);
    errno = e; return r;
}
int ms_lstat(const char *path, struct stat *st) __asm("_lstat");
int ms_lstat(const char *path, struct stat *st) { MS_FS(k_lstat); MS_CASE_RETRY(k_lstat(path, st), r != 0, k_lstat(f, st)) }
int ms_fstat(int fd, struct stat *st) __asm("_fstat");
int ms_fstat(int fd, struct stat *st) {
    MS_FS(k_fstat);
    int r = k_fstat(fd, st), e = errno; char path[PATH_MAX];
    if ((atomic_load(&g_verboseSaveDiagnostics) || (r != 0 && e != ENOENT)) && MSFDPath(fd, path)) MSNoteSaveResult("fstat", path, r != 0, e);
    errno = e; return r;
}
int ms_mkdir(const char *path, mode_t mode) __asm("_mkdir");
int ms_mkdir(const char *path, mode_t mode) { MS_FS(k_mkdir); int r = k_mkdir(path, mode), e = errno; MSNoteSaveResult("mkdir", path, r != 0, e); errno = e; return r; }
int ms_rmdir(const char *path) __asm("_rmdir");
int ms_rmdir(const char *path) { MS_FS(k_rmdir); int r = k_rmdir(path), e = errno; MSNoteSaveResult("rmdir", path, r != 0, e); errno = e; return r; }
int ms_unlink(const char *path) __asm("_unlink");
int ms_unlink(const char *path) { MS_FS(k_unlink); int r = k_unlink(path), e = errno; MSNoteSaveResult("unlink", path, r != 0, e); errno = e; return r; }
int ms_rename(const char *from, const char *to) __asm("_rename");
int ms_rename(const char *from, const char *to) {
    MS_FS(k_rename);
    int r = k_rename(from, to), e = errno;
    MSNoteSaveResult("rename source", from, r != 0, e); MSNoteSaveResult("rename destination", to, r != 0, e);
    errno = e; return r;
}
ssize_t ms_readlink(const char *path, char *buf, size_t cap) __asm("_readlink");
ssize_t ms_readlink(const char *path, char *buf, size_t cap) {
    MS_FS(k_readlink);
    ssize_t r = k_readlink(path, buf, cap); int e = errno;
    MSNoteSaveResult("readlink", path, r < 0, e); errno = e; return r;
}

/* Device-verified V2 path workaround, automatic in recognised LiveContainer layouts in V3.
 * Use a unique symlink INSIDE LiveContainer's own
 * Documents/Data directory, targeting this guest's existing home. Never move,
 * copy or delete saves, overwrite an existing path, or modify global HOME.
 * Only the retargeted game gets a shorter home from getenv/getpwuid_r. */
static char *g_shortSaveHome, *g_normalSaveHome;
static BOOL MSHomeMatch(const char *a, const char *b) {
    if (!a || !b) return NO;
    if (!strncmp(a, "/private/var/", 13)) a += 8;
    if (!strncmp(b, "/private/var/", 13)) b += 8;
    return strcmp(a,b) == 0;
}
static MSSavePathState MSCheckShortSaveHome(BOOL enabled, NSString *__autoreleasing *home, NSString *__autoreleasing *alias) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return MSSavePathEvaluate(support, MSIsLiveContainer(), enabled, k_lstat, k_stat, symlink, home, alias);
}

/* SwiftUI preflight: verify or create the same harmless alias used at PLAY.
 * This does not set the game-visible home or change global HOME. */
__attribute__((visibility("default"))) int MSSavePathPreview(int enabled) {
    return (int)MSCheckShortSaveHome(enabled != 0, NULL, NULL);
}

static void MSPrepareShortSaveHome(void) {
    atomic_store(&g_verboseSaveDiagnostics, [MSConfig()[@"SaveDiagnostics"] boolValue]);
    BOOL enabled = MSSavePathEnabled(NSUserDefaults.standardUserDefaults);
    NSString *home = nil, *alias = nil;
    MSSavePathState state = MSCheckShortSaveHome(enabled, &home, &alias);
    switch (state) {
        case MSSavePathStandard: MSLogf(@"save compatibility: standard path (standalone)"); return;
        case MSSavePathDisabled: MSLogf(@"save compatibility: disabled by user"); return;
        case MSSavePathUnavailable: MSLogf(@"save compatibility: unavailable - unsupported layout or alias verification failed; standard path retained"); return;
        case MSSavePathReady: break;
    }
    // Prepare on the launcher thread before the game starts, and keep the strings
    // alive for the entire process. Preserve the exact V2 getenv/getpwuid_r rules.
    char *normal = strdup(home.fileSystemRepresentation), *shorter = strdup(alias.fileSystemRepresentation);
    if (!normal || !shorter) {
        free(normal); free(shorter);
        MSLogf(@"save compatibility: unable to allocate home strings; standard path retained"); return;
    }
    g_normalSaveHome = normal; g_shortSaveHome = shorter;
    MSLogf(@"save compatibility: ACTIVE (LiveContainer), verified home alias %zu -> %zu chars; saves stay in place",
           strlen(normal), strlen(shorter));
}
char *ms_getenv(const char *name) __asm("_getenv");
char *ms_getenv(const char *name) {
    if (!k_getenv) k_getenv = dlsym(RTLD_NEXT, "getenv");
    char *r = k_getenv ? k_getenv(name) : NULL; int e = errno;
    if (name && !strcmp(name, "HOME")) {
        BOOL use = g_shortSaveHome && MSHomeMatch(r, g_normalSaveHome);
        static _Atomic unsigned n; if ((use || atomic_load(&g_verboseSaveDiagnostics)) && n++ < (atomic_load(&g_verboseSaveDiagnostics) ? 16 : 1)) MSLogf(@"save home: getenv HOME len=%zu alias=%s", r ? strlen(r) : 0, use ? "yes" : "no");
        if (use) r = g_shortSaveHome;
    }
    errno = e; return r;
}
int ms_getpwuid_r(uid_t uid, struct passwd *pw, char *buf, size_t cap, struct passwd **out) __asm("_getpwuid_r");
int ms_getpwuid_r(uid_t uid, struct passwd *pw, char *buf, size_t cap, struct passwd **out) {
    if (!k_getpwuid_r) k_getpwuid_r = dlsym(RTLD_NEXT, "getpwuid_r");
    if (!k_getpwuid_r) return ENOSYS;
    int r = k_getpwuid_r(uid, pw, buf, cap, out), e = errno;
    if (r == 0 && out && *out && (*out)->pw_dir) {
        char *dir = (*out)->pw_dir;
        BOOL use = g_shortSaveHome && MSHomeMatch(dir, g_normalSaveHome) && strlen(g_shortSaveHome) <= strlen(dir);
        static _Atomic unsigned n; if ((use || atomic_load(&g_verboseSaveDiagnostics)) && n++ < (atomic_load(&g_verboseSaveDiagnostics) ? 16 : 1)) MSLogf(@"save home: getpwuid_r len=%zu alias=%s", strlen(dir), use ? "yes" : "no");
        if (use) memcpy(dir, g_shortSaveHome, strlen(g_shortSaveHome) + 1);
    }
    errno = e; return r;
}

/* ---------------------------------------------------------------- external SSD: survive it dropping off the bus
 * Under load an SSD on the phone's USB-C port can disconnect for a moment (seen: every read on every open file fails
 * with EIO, F_GETPATH fails, and on the next launch the bookmark doesn't resolve until it remounts). The engine treats
 * a failed read as fatal, so instead: remember the path and offset of every game file the engine opens, and when a read
 * fails block the IO thread, wait for the volume to come back, open the file again and send that fd's reads and seeks
 * to the new file from then on (the engine keeps its own fd number; dup2 onto it left it EBADF on device). Game-file
 * reads are also throttled to keep the drive's power draw down (macshim.plist: MaxParallelReads, default 1;
 * ReadChunkKB, default 1024; MaxReadMBps, default 120, 0 = no cap). Every drop seen so far came during the fastest
 * reading (60-75 MB/s while loading), so after a drop the cap goes down for the rest of the session: DropReadMBps
 * (default 40, 0 = leave it), then a quarter lower on every further drop, never under 20 MB/s. */
#define MS_MAXFD 4096
static char *g_fdPath[MS_MAXFD];                 /* absolute path of game files opened with open(), by fd */
static off_t g_fdPos[MS_MAXFD];                  /* their file offset, kept by read()/lseek() so it survives a dead fd */
static int g_fdAlt[MS_MAXFD];                    /* replacement fd + 1 after a reopen, 0 = none */
static os_unfair_lock g_fdLock = OS_UNFAIR_LOCK_INIT;
static pthread_mutex_t g_driveLock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_semaphore_t g_readSlots;
static _Atomic double g_readRate;                /* game-file read cap in bytes per second, 0 = none (set in ms_read) */
static UILabel *g_driveBanner;
static BOOL MSBannerIs(NSString *text) { return [g_driveBanner.text isEqualToString:text]; }
static int (*k_close)(int);
static off_t (*k_lseek)(int, off_t, int);
static ssize_t (*k_read)(int, void *, size_t);
static void MSIOSyms(void) {
    if (!k_close) k_close = (int (*)(int))dlsym(RTLD_NEXT, "close");
    if (!k_lseek) k_lseek = (off_t (*)(int, off_t, int))dlsym(RTLD_NEXT, "lseek");
    if (!k_read) k_read = (ssize_t (*)(int, void *, size_t))dlsym(RTLD_NEXT, "read");
}

static int MSOpenCase(const char *path, int flags, int mode) { MS_CASE_RETRY(k_open(path, flags, mode), r < 0, k_open(f, flags, mode)) }
static BOOL MSDriveErr(int e) { return e == EIO || e == ENXIO || e == ENODEV || e == ETIMEDOUT || e == ESTALE || e == ENOENT || e == EPERM || e == EACCES; }
static BOOL MSDriveUp(void) {
    NSString *root = g_root; if (!root) return NO;
    struct stat st; return k_stat([root stringByAppendingPathComponent:@"archive"].fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}
static char *MSAbsPath(const char *path) {
    if (path[0] == '/') return strdup(path);
    char cwd[MAXPATHLEN]; if (!getcwd(cwd, sizeof cwd)) return NULL;
    char *r = NULL; asprintf(&r, "%s/%s", cwd, path); return r;
}
static BOOL MSTracked(int fd) { return fd >= 0 && fd < MS_MAXFD && g_fdPath[fd]; }
static int MSRealFd(int fd) {                    /* the fd that really serves a tracked game fd */
    if (fd < 0 || fd >= MS_MAXFD) return fd;
    int a = g_fdAlt[fd]; return a ? a - 1 : fd;
}
static void MSUntrackFd(int fd) {
    if (fd < 0 || fd >= MS_MAXFD) return;
    os_unfair_lock_lock(&g_fdLock); char *p = g_fdPath[fd]; int a = g_fdAlt[fd]; g_fdPath[fd] = NULL; g_fdAlt[fd] = 0; os_unfair_lock_unlock(&g_fdLock);
    free(p); if (a) k_close(a - 1);
}
static void MSTrackFd(int fd, const char *path) {
    if (!g_external || fd < 0 || fd >= MS_MAXFD) return;
    MSUntrackFd(fd);                                    /* the engine may have closed this number some other way */
    char *abs = MSAbsPath(path); if (!abs) return;
    NSString *root = g_root;
    if (!root || strncmp(abs, root.fileSystemRepresentation, strlen(root.fileSystemRepresentation)) != 0) { free(abs); return; }
    os_unfair_lock_lock(&g_fdLock); g_fdPath[fd] = abs; g_fdPos[fd] = 0; os_unfair_lock_unlock(&g_fdLock);
}
static char *MSFdPath(int fd) {                  /* malloc'd copy or NULL */
    if (fd < 0 || fd >= MS_MAXFD) return NULL;
    os_unfair_lock_lock(&g_fdLock); char *p = g_fdPath[fd] ? strdup(g_fdPath[fd]) : NULL; os_unfair_lock_unlock(&g_fdLock); return p;
}
/* small pill at the top of the screen while the SSD is away: never takes touches, never covers the game */
static void MSBanner(NSString *text) {
    MSMainAsync(^{
        static UIWindow *w;
        if (!text) { [g_driveBanner removeFromSuperview]; g_driveBanner = nil; w.hidden = YES; return; }
        if (!w) {
            UIWindowScene *sc = MSAppScene();
            if (!sc) return;
            w = [[UIWindow alloc] initWithWindowScene:sc]; w.windowLevel = UIWindowLevelAlert + 10; w.userInteractionEnabled = NO;
            w.backgroundColor = UIColor.clearColor; w.rootViewController = [UIViewController new];
            w.rootViewController.view.userInteractionEnabled = NO; w.rootViewController.view.backgroundColor = UIColor.clearColor;
        }
        w.hidden = NO;
        if (!g_driveBanner) {
            g_driveBanner = [UILabel new]; g_driveBanner.numberOfLines = 2; g_driveBanner.textAlignment = NSTextAlignmentCenter;
            g_driveBanner.textColor = UIColor.whiteColor; g_driveBanner.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
            g_driveBanner.font = [UIFont boldSystemFontOfSize:13]; g_driveBanner.layer.cornerRadius = 12; g_driveBanner.clipsToBounds = YES;
            g_driveBanner.userInteractionEnabled = NO;
        }
        g_driveBanner.text = text;
        CGSize sz = [g_driveBanner sizeThatFits:CGSizeMake(w.bounds.size.width * 0.6, 60)];
        CGFloat bw = MIN(sz.width + 28, w.bounds.size.width - 32), bh = sz.height + 12;
        g_driveBanner.frame = CGRectMake((w.bounds.size.width - bw) / 2, 8, bw, bh);
        g_driveBanner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        [w addSubview:g_driveBanner];
    });
}
/* Is the game folder reachable? Asked on a helper thread with a time limit: while a half-mounted SSD hangs, stat and
 * bookmark calls can block in userfsd for good, which used to freeze the waiter (and keep the banner up forever).
 * `resolve` also re-resolves the bookmark, since a replugged SSD can mount under a new path and needs fresh access.
 * Only one check runs at a time; a stuck one counts as "not back". */
static _Atomic int g_driveCheckBusy;
static __thread int t_driveCheck;                                /* set on the check helper: its own IO must never wait */
static BOOL MSDriveUpTimed(BOOL resolve, double timeout) {
    if (g_driveCheckBusy) return NO;
    g_driveCheckBusy = 1;
    __block _Atomic int up = 0; __block NSURL *found = nil; dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        t_driveCheck = 1;
        @autoreleasepool {
            NSURL *u = resolve ? MSResolveBookmark() : nil;
            if (u) found = u;
            up = MSDriveUp() || (u && MSLooksLikeGameFolder(u.path));
        }
        t_driveCheck = 0; g_driveCheckBusy = 0; dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) return NO;
    NSURL *u = found;
    if (u && ![u.path isEqualToString:g_root]) {                /* remounted under a new path: move every tracked fd over */
        MSLogf(@"game folder moved: %@ -> %@", g_root, u.path);
        NSString *old = g_root; g_scopedURL = u; g_root = u.path; chdir(u.path.fileSystemRepresentation);
        os_unfair_lock_lock(&g_fdLock);
        size_t ol = strlen(old.fileSystemRepresentation);
        for (int fd = 0; fd < MS_MAXFD; fd++) if (g_fdPath[fd] && !strncmp(g_fdPath[fd], old.fileSystemRepresentation, ol)) {
            char *np = NULL; asprintf(&np, "%s%s", u.path.fileSystemRepresentation, g_fdPath[fd] + ol); free(g_fdPath[fd]); g_fdPath[fd] = np;
        }
        os_unfair_lock_unlock(&g_fdLock);
        up = MSDriveUp();
    } else if (u) g_scopedURL = u;                               /* same path, fresh sandbox access after a replug */
    return up;
}
/* Blocks until the game folder is reachable again. The polling runs on its own user-initiated thread: the engine's
 * streaming IO threads ask for background QoS, which a hot phone throttles so hard that a wait loop on them once went
 * 95 s without a single check (no "still away", no "back", banner stuck). Game threads that hit the drop just sleep on
 * g_driveCond until the watcher says the drive is back. No time limit: the engine treats a failed read as fatal, and the
 * game keeps running on what it already loaded meanwhile, so waiting is always better than giving up. */
static pthread_cond_t g_driveCond = PTHREAD_COND_INITIALIZER;
static int g_driveAway; static unsigned g_driveBackGen;          /* both under g_driveLock */
static void *MSDriveWatcher(void *arg) {
    pthread_setname_np("CyPort SSD watcher");
    double t0 = CACurrentMediaTime(), lastLog = t0; BOOL up = NO;
    for (int i = 0; !up; i++) {
        usleep(500000);
        up = MSDriveUpTimed(i % 4 == 3, 3);                      /* every 2 s also re-resolve the bookmark */
        if (!up && CACurrentMediaTime() - lastLog >= 15) {
            lastLog = CACurrentMediaTime();
            MSLogf(@"SSD still away after %.0f s%s", lastLog - t0, g_driveCheckBusy ? " (the drive isn't answering at all)" : "");
        }
    }
    MSLogf(@"SSD back after %.1f s", CACurrentMediaTime() - t0);
    MSBanner(@"SSD reconnected");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if ([g_driveBanner.text isEqualToString:@"SSD reconnected"]) MSBanner(nil);
    });
    pthread_mutex_lock(&g_driveLock); g_driveAway = 0; g_driveBackGen++; pthread_cond_broadcast(&g_driveCond); pthread_mutex_unlock(&g_driveLock);
    return NULL;
}
static BOOL MSWaitForDrive(const char *why) {
    if (!g_external || t_driveCheck) return NO;
    pthread_mutex_lock(&g_driveLock);
    if (!g_driveAway) {
        if (MSDriveUpTimed(NO, 3)) { pthread_mutex_unlock(&g_driveLock); return YES; }
        static int drops; MSLogf(@"SSD unreachable (%s) - drop #%d, waiting for it to come back", why, ++drops);
        { double d = MSCfgD(@"DropReadMBps", 40) * 1048576.0, cur = g_readRate, nr = cur;
          if (d > 0) nr = drops == 1 ? (cur > 0 ? MIN(cur, d) : d) : MAX(20 * 1048576.0, (cur > 0 ? cur : d) * 0.75);
          if (d > 0 && nr != cur) { g_readRate = nr; MSLogf(@"SSD reads slowed to %.0f MB/s for this session (was %@)", nr / 1048576.0,
                                                    cur > 0 ? [NSString stringWithFormat:@"%.0f MB/s", cur / 1048576.0] : @"no cap"); } }
        MSBanner(@"SSD disconnected - reconnecting…\nIf it stays, unplug it and plug it back in.");
        g_driveAway = 1;
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
        pthread_t t; int e = pthread_create(&t, &a, MSDriveWatcher, NULL); pthread_attr_destroy(&a);
        if (e) {                                                 /* no thread: watch from here (it takes the lock itself) */
            MSLogf(@"SSD watcher thread failed (%s) - waiting on this thread", strerror(e));
            pthread_mutex_unlock(&g_driveLock); MSDriveWatcher(NULL); return YES;
        }
    }
    unsigned gen = g_driveBackGen;
    while (g_driveBackGen == gen) pthread_cond_wait(&g_driveCond, &g_driveLock);
    pthread_mutex_unlock(&g_driveLock);
    return YES;
}
/* open a tracked game file again at `off` and route the fd's IO to it */
static BOOL MSReopenFd(int fd, off_t off) {
    for (int attempt = 0; attempt < 20; attempt++) {
        if (!MSWaitForDrive("read")) return NO;
        char *p = MSFdPath(fd); if (!p) return NO;
        int nfd = MSOpenCase(p, O_RDONLY, 0);
        if (nfd >= 0 && k_lseek(nfd, off, SEEK_SET) == off) {
            os_unfair_lock_lock(&g_fdLock); int old = g_fdAlt[fd]; g_fdAlt[fd] = nfd + 1; g_fdPos[fd] = off; os_unfair_lock_unlock(&g_fdLock);
            if (old) k_close(old - 1);
            MSLogf(@"reopened fd %d as %d (%s) at %lld", fd, nfd, p, (long long)off);
            free(p); return YES;
        }
        MSLogf(@"reopen %s failed: %s", p, strerror(errno)); free(p);
        if (nfd >= 0) k_close(nfd);
        usleep(500000);
    }
    return NO;
}

int ms_open(const char *path, int flags, ...) __asm("_open");
int ms_open(const char *path, int flags, ...) {
    MSIOSyms();
    { size_t l = path ? strlen(path) : 0;                 /* test aid: NoVideo = YES hides Bink videos (.bk2) */
      if (l > 4 && !strcasecmp(path + l - 4, ".bk2")) {
          static int nv = -1; if (nv < 0) nv = [MSConfig()[@"NoVideo"] boolValue];
          static _Atomic int n; if (n++ < 6) MSLogf(@"video open: %s%s", strrchr(path, '/') ? strrchr(path, '/') + 1 : path, nv ? " (hidden: NoVideo)" : "");
          if (nv) { errno = ENOENT; return -1; }
      } }
    int mode = 0; if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    int fd = MSOpenCase(path, flags, mode);
    if (fd < 0 && g_external && MSDriveErr(errno) && !MSDriveUp()) {       /* opened while the SSD is away */
        int e = errno; if (MSWaitForDrive("open")) fd = MSOpenCase(path, flags, mode); else errno = e;
    }
    if (fd >= 0) MSTrackFd(fd, path);
    return fd;
}
int ms_close(int fd) __asm("_close");
int ms_close(int fd) {
    MSIOSyms();
    if (fd >= 0 && fd < MS_MAXFD && (g_fdPath[fd] || g_fdAlt[fd])) {
        BOOL alt = g_fdAlt[fd] != 0; MSUntrackFd(fd);
        int r = k_close(fd); return alt ? 0 : r;          /* the original may already be dead; the engine needn't know */
    }
    return k_close(fd);
}
off_t ms_lseek(int fd, off_t off, int whence) __asm("_lseek");
off_t ms_lseek(int fd, off_t off, int whence) {
    MSIOSyms();
    if (!MSTracked(fd)) return k_lseek(fd, off, whence);
    off_t r = k_lseek(MSRealFd(fd), off, whence);
    if (r < 0 && whence != SEEK_END) {                    /* dead fd: answer from our own offset, the next read reopens */
        r = whence == SEEK_SET ? off : g_fdPos[fd] + off;
        if (r < 0) { errno = EINVAL; return -1; }
    }
    if (r >= 0) g_fdPos[fd] = r;
    return r;
}

/* ---------------------------------------------------------------- read(): the engine's IO workers treat any failed or short read
 * as fatal ("RedIO: Failed to read %u bytes", brk in redIOWorkerGeneric.cpp). Game data on an external SSD goes through
 * userfsd, which can fail a read transiently (EIO/EINTR/EAGAIN/ETIMEDOUT) or return it short. The fast path is one plain
 * read; otherwise the rest is read with retries, then through a bounce buffer (covers EFAULT on engine pool memory),
 * then - for game files - after reopening the file (once the drive is back if it went away). Every failure is logged. */
static void MSLogReadFail(int fd, const void *buf, size_t n, size_t got, int first, int err, int tries, BOOL recovered) {
    static int logged; if (logged++ >= 60) return;
    char p[MAXPATHLEN] = "?"; char *t = MSFdPath(fd); if (t) { strlcpy(p, t, sizeof p); free(t); } else fcntl(fd, F_GETPATH, p);
    MSLogf(@"read %s: fd %d (%s) off %lld want %zu got %zu buf %p first errno %d (%s), last errno %d (%s) after %d retries",
           recovered ? "recovered" : "FAILED", fd, p, MSTracked(fd) ? (long long)g_fdPos[fd] : (long long)k_lseek(fd, 0, SEEK_CUR),
           n, got, buf, first, strerror(first), err, strerror(err), tries);
}
static ssize_t MSReadRobust(int fd, void *buf, size_t n) {
    BOOL game = MSTracked(fd);
    off_t start = game ? g_fdPos[fd] : -1;
    ssize_t r = k_read(MSRealFd(fd), buf, n);
    if (r == (ssize_t)n || r == 0 || n == 0) { if (game && r > 0) g_fdPos[fd] = start + r; return r; }
    if (!game) {                       /* pipes, sockets, ttys: a short read or EAGAIN is normal, never wait to fill the buffer */
        int e = errno; struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { errno = e; return r; }
        errno = e;
    }
    if (!game && r < 0) start = k_lseek(fd, 0, SEEK_CUR);
    size_t got = r > 0 ? (size_t)r : 0; int err = r < 0 ? errno : 0, first = err, tries = 0, reopens = 0; char *bounce = NULL;
    while (got < n) {
        size_t want = n - got; if (bounce && want > (8u << 20)) want = 8u << 20;
        r = k_read(MSRealFd(fd), bounce ? bounce : (char *)buf + got, want);
        if (r > 0) { if (bounce) memcpy((char *)buf + got, bounce, (size_t)r); got += (size_t)r; continue; }
        if (r == 0) break;                                           /* end of file */
        err = errno; if (!first) first = err;
        if (err == EFAULT && !bounce) { bounce = malloc(8u << 20); if (bounce) continue; }
        if ((err == EINTR || err == EAGAIN) && ++tries <= 50) { usleep(1000); continue; }
        if ((err == EIO || err == ETIMEDOUT || err == EFAULT) && ++tries <= 5) { usleep(2000 * tries); continue; }
        if (err == EINVAL && game && ++tries <= 3) {                 /* userfsd answers EINVAL as the SSD drops: try a positioned read */
            r = pread(MSRealFd(fd), bounce ? bounce : (char *)buf + got, want, start + (off_t)got);
            if (r > 0) { if (bounce) memcpy((char *)buf + got, bounce, (size_t)r); got += (size_t)r; k_lseek(MSRealFd(fd), start + (off_t)got, SEEK_SET); continue; }
            if (r == 0) break;
            err = errno; usleep(5000 * tries); if (err == EINVAL) continue;
        }
        /* game file: reopen it (waiting for the SSD if it's gone) and continue where this read left off */
        if (game && (MSDriveErr(err) || err == EBADF || err == EINVAL || err == EFAULT || err == EINTR || err == EAGAIN) && reopens++ < 8) {
            if (MSReopenFd(fd, start + (off_t)got)) { tries = 0; continue; }
        }
        break;
    }
    free(bounce);
    if (game) g_fdPos[fd] = start + (off_t)got;
    MSLogReadFail(fd, buf, n, got, first, err, tries, got == n);
    if (got == 0 && r < 0) { errno = err; return -1; }
    return (ssize_t)got;
}
/* status panel: while the game loads (a black screen otherwise), show elapsed time, data read, CPU, memory and the
 * last log lines at the bottom of the screen; the same numbers go to the log every 5 s. Off with ShowStatus = NO. */
static _Atomic long long g_readBytes, g_readCalls;
static _Atomic double g_lastReadAt;
#define MS_TAIL 30
static NSString *g_logTail[MS_TAIL]; static int g_logTailN; static os_unfair_lock g_tailLock = OS_UNFAIR_LOCK_INIT;
static void MSTailAdd(NSString *m) {
    NSString *root = g_root;
    if (root.length) m = [m stringByReplacingOccurrencesOfString:root withString:@"…"];
    if (m.length > 160) m = [[m substringToIndex:160] stringByAppendingString:@"…"];
    os_unfair_lock_lock(&g_tailLock); g_logTail[g_logTailN++ % MS_TAIL] = m; os_unfair_lock_unlock(&g_tailLock);
}
static double MSCPUSeconds(void) {
    struct rusage u; getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_stime.tv_sec + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6;
}
/* per-thread CPU over the last interval: where the engine's CPU time goes (spinning workers vs the game thread) */
static NSString *MSThreadCPUReport(void) {
    static NSMutableDictionary *last; if (!last) last = [NSMutableDictionary dictionary];
    thread_act_array_t th; mach_msg_type_number_t n = 0; if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) return @"";
    NSMutableArray *rows = [NSMutableArray array]; NSMutableDictionary *now = [NSMutableDictionary dictionary]; double t = CACurrentMediaTime();
    static double lastT; double dt = lastT ? t - lastT : 0; lastT = t;
    for (mach_msg_type_number_t k = 0; k < n; k++) {
        thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
        thread_identifier_info_data_t ii; mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT;
        if (thread_info(th[k], THREAD_BASIC_INFO, (thread_info_t)&bi, &c) == KERN_SUCCESS && thread_info(th[k], THREAD_IDENTIFIER_INFO, (thread_info_t)&ii, &ci) == KERN_SUCCESS) {
            double cpu = bi.user_time.seconds + bi.user_time.microseconds / 1e6 + bi.system_time.seconds + bi.system_time.microseconds / 1e6;
            NSNumber *key = @(ii.thread_id); now[key] = @(cpu);
            if (dt > 0 && last[key]) {
                double pct = (cpu - [last[key] doubleValue]) / dt * 100;
                if (pct >= 8) { char nm[64] = ""; pthread_t pt = pthread_from_mach_thread_np(th[k]); if (pt) pthread_getname_np(pt, nm, sizeof nm);
                    [rows addObject:@[ @(pct), [NSString stringWithFormat:@"%s %.0f%%", nm[0] ? nm : "?", pct] ]]; }
            }
        }
        mach_port_deallocate(mach_task_self(), th[k]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
    last = now;
    [rows sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[0] compare:a[0]]; }];
    NSMutableArray *out = [NSMutableArray array]; for (NSArray *r in rows) { if (out.count >= 10) break; [out addObject:r[1]]; }
    return [out componentsJoinedByString:@", "];
}
/* where the engine's worker threads (redDispatcher*) spend their time: 2 s of PC samples (~250 Hz per thread), top
   code addresses as the exe's own addresses (0x1xxxxxxxx, as in a disassembler) or library+offset. WorkerSampler=YES on. */
static NSString *MSWhere(uint64_t pc, intptr_t exeSlide, uint64_t exeLo, uint64_t exeHi) {
    if (pc >= exeLo && pc < exeHi) return [NSString stringWithFormat:@"%#llx", pc - (uint64_t)exeSlide];
    Dl_info di; if (dladdr((void *)pc, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/'); b = b ? b + 1 : di.dli_fname;
        if (di.dli_sname) return [NSString stringWithFormat:@"%s:%s+%#lx", b, di.dli_sname, (unsigned long)(pc - (uint64_t)di.dli_saddr)];
        return [NSString stringWithFormat:@"%s+%#lx", b, (unsigned long)(pc - (uint64_t)di.dli_fbase)];
    }
    return [NSString stringWithFormat:@"%#llx", pc];
}
static NSString *MSSampleWorkers(void) {
    if (![MSConfig()[@"WorkerSampler"] boolValue]) return nil;        /* opt-in: suspending the workers stalls the job system */
    intptr_t slide = 0; uint64_t lo = 0, hi = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i); if (!n || !strstr(n, "/Cyberpunk2077.app/Cyberpunk2077")) continue;
        slide = _dyld_get_image_vmaddr_slide(i); unsigned long sz = 0;
        uint8_t *t = getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__text", &sz);
        lo = (uint64_t)t; hi = lo + sz; break;
    }
    thread_act_array_t th; mach_msg_type_number_t n = 0; if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) return nil;
    thread_act_t w[16]; int nw = 0;
    for (mach_msg_type_number_t k = 0; k < n; k++) {
        char nm[64] = ""; pthread_t pt = pthread_from_mach_thread_np(th[k]); if (pt) pthread_getname_np(pt, nm, sizeof nm);
        if (nw < 16 && strncmp(nm, "redDispatcher", 13) == 0) w[nw++] = th[k]; else mach_port_deallocate(mach_task_self(), th[k]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
    if (!nw) return nil;
    NSCountedSet *pcs = [NSCountedSet set], *lrs = [NSCountedSet set]; int total = 0, running = 0;
    for (int round = 0; round < 500; round++) {
        for (int k = 0; k < nw; k++) {
            if (thread_suspend(w[k]) != KERN_SUCCESS) continue;
            arm_thread_state64_t st; mach_msg_type_number_t c = ARM_THREAD_STATE64_COUNT;
            thread_basic_info_data_t bi; mach_msg_type_number_t cb = THREAD_BASIC_INFO_COUNT;
            kern_return_t kr = thread_get_state(w[k], ARM_THREAD_STATE64, (thread_state_t)&st, &c);
            BOOL run = thread_info(w[k], THREAD_BASIC_INFO, (thread_info_t)&bi, &cb) == KERN_SUCCESS && bi.run_state == TH_STATE_RUNNING;
            thread_resume(w[k]);
            if (kr != KERN_SUCCESS) continue;
            total++; if (!run) continue;                       /* only time actually spent on a CPU */
            running++;
            [pcs addObject:@((uint64_t)arm_thread_state64_get_pc(st))];
            [lrs addObject:@((uint64_t)arm_thread_state64_get_lr(st))];
        }
        usleep(4000);
    }
    for (int k = 0; k < nw; k++) mach_port_deallocate(mach_task_self(), w[k]);
    NSString *(^top)(NSCountedSet *) = ^NSString *(NSCountedSet *set) {
        NSArray *all = [set.allObjects sortedArrayUsingComparator:^NSComparisonResult(id a, id b) { return [@([set countForObject:b]) compare:@([set countForObject:a])]; }];
        NSMutableArray *o = [NSMutableArray array];
        for (NSNumber *v in all) { if (o.count >= 12) break; [o addObject:[NSString stringWithFormat:@"%@ %.0f%%", MSWhere(v.unsignedLongLongValue, slide, lo, hi), 100.0 * [set countForObject:v] / MAX(1, running)]]; }
        return [o componentsJoinedByString:@", "];
    };
    return [NSString stringWithFormat:@"%d workers, %d samples, %.0f%% on CPU | top code: %@ | called from: %@", nw, total, 100.0 * running / MAX(1, total), top(pcs), top(lrs)];
}
static const char *MSThermal(void); extern _Atomic long long g_frames;
/* ---------------------------------------------------------------- slow-frame profiler + hot-phone worker test
 * When the open world runs under 24 FPS, the busy threads are sampled for 1.5 s: share of time on a CPU, where they
 * run (first exe frames of the stack) and, when not running, what they wait in (system call + exe caller). That shows
 * which thread a slow frame waits for. FrameProfiler = NO turns it off.
 * Hot-phone test: cool mode keeps 3 job workers on the efficiency cores (utility QoS). When the phone is hot iOS slows
 * utility work hardest, and the game thread waits for those workers' jobs every frame. So while hot and slow, the
 * shim times 15 s blocks with those workers raised to user-initiated and back (off/on/off/on); if raising them gives
 * 2+ FPS more it stays raised while the phone is hot. Tested 2026-10-16: no gain (19.5 vs 18.5 FPS) -> off by default;
 * HotBoost = test runs the test, YES always raises them. */
static NSString *MSSite(uint64_t pc, intptr_t slide, uint64_t lo, uint64_t hi) {
    if (pc >= lo && pc < hi) return [NSString stringWithFormat:@"%#llx", pc - (uint64_t)slide];
    Dl_info di; if (dladdr((void *)pc, &di) && di.dli_sname) return @(di.dli_sname);
    return [NSString stringWithFormat:@"%#llx", pc];
}
static void MSExeRange(intptr_t *slide, uint64_t *lo, uint64_t *hi) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i); if (!n || !strstr(n, "/Cyberpunk2077.app/Cyberpunk2077")) continue;
        *slide = _dyld_get_image_vmaddr_slide(i); unsigned long sz = 0;
        uint8_t *t = getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(i), "__TEXT", "__text", &sz);
        *lo = (uint64_t)t; *hi = *lo + sz; return;
    }
}
/* Raw stack capture: runs while the target thread is SUSPENDED, so it must not take any lock (no malloc, no ObjC, no
   dladdr - the suspended thread may hold them, and the sampler would then hang with a game thread stopped).
   f[0] = pc, f[1] = lr, then the frame-pointer chain's return addresses; *run = thread was on a CPU. */
static int MSRawStack(thread_act_t t, uint64_t stLo, uint64_t stHi, uint64_t *f, int max, BOOL *run) {
    thread_basic_info_data_t bi; mach_msg_type_number_t cb = THREAD_BASIC_INFO_COUNT;
    *run = thread_info(t, THREAD_BASIC_INFO, (thread_info_t)&bi, &cb) == KERN_SUCCESS && bi.run_state == TH_STATE_RUNNING;
    arm_thread_state64_t st; mach_msg_type_number_t c = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &c) != KERN_SUCCESS) return 0;
    uint64_t fp = (uint64_t)arm_thread_state64_get_fp(st); int nf = 0;
    f[nf++] = (uint64_t)arm_thread_state64_get_pc(st); f[nf++] = (uint64_t)arm_thread_state64_get_lr(st) & 0xFFFFFFFFFull;
    (void)stLo; (void)stHi;                                   /* the game's main thread runs on CyPort's own stack */
    for (int d = 0; nf < max && fp && !(fp & 7); d++) {
        uint64_t pair[2]; vm_size_t got = 0;              /* a syscall: fails cleanly on a bad pointer, takes no lock */
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, 16, (vm_address_t)pair, &got) != KERN_SUCCESS || got != 16) break;
        uint64_t nfp = pair[0], ret = pair[1] & 0xFFFFFFFFFull;
        if (ret) f[nf++] = ret;
        if (nfp <= fp) break; fp = nfp;
    }
    return nf;
}
/* after resuming: "inner<outer" for the first 2 exe frames; *wait = the system function it sits in when not in the exe */
static NSString *MSStackKey(const uint64_t *f, int nf, intptr_t slide, uint64_t lo, uint64_t hi, NSString **wait) {
    *wait = (f[0] >= lo && f[0] < hi) ? nil : MSSite(f[0], slide, lo, hi);
    NSMutableArray *ex = [NSMutableArray array];
    for (int i = 0; i < nf && ex.count < 2; i++) if (f[i] >= lo && f[i] < hi && !(i == 1 && f[1] == f[0])) [ex addObject:MSSite(f[i], slide, lo, hi)];
    return ex.count ? [ex componentsJoinedByString:@"<"] : @"(no exe frame)";
}
static thread_act_t g_mainMach;
__attribute__((constructor)) static void MSNoteMainThread(void) { g_mainMach = pthread_mach_thread_np(pthread_self()); }
static double MSThreadCPU(thread_act_t t) {
    thread_basic_info_data_t bi; mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
    if (thread_info(t, THREAD_BASIC_INFO, (thread_info_t)&bi, &c) != KERN_SUCCESS) return -1;
    return bi.user_time.seconds + bi.user_time.microseconds / 1e6 + bi.system_time.seconds + bi.system_time.microseconds / 1e6;
}
static void MSProfileFrame(double fps) {
    intptr_t slide = 0; uint64_t lo = 0, hi = 0; MSExeRange(&slide, &lo, &hi); if (!lo) return;
    thread_act_array_t th; mach_msg_type_number_t n = 0; if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) return;
    thread_act_t self = mach_thread_self(), mainT = g_mainMach;
    double *c0 = calloc(n, sizeof(double)); for (mach_msg_type_number_t k = 0; k < n; k++) c0[k] = MSThreadCPU(th[k]);
    double t0 = CACurrentMediaTime(); usleep(500000); double dt = CACurrentMediaTime() - t0;
    enum { MAXT = 20 }; thread_act_t sel[MAXT]; double pct[MAXT]; int ns = 0;
    for (mach_msg_type_number_t k = 0; k < n; k++) {
        double p = (MSThreadCPU(th[k]) - c0[k]) / dt * 100;
        BOOL keep = th[k] != self && (p >= 4 || th[k] == mainT) && ns < MAXT;
        if (keep) { sel[ns] = th[k]; pct[ns++] = p; } else mach_port_deallocate(mach_task_self(), th[k]);
    }
    free(c0); vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th); mach_port_deallocate(mach_task_self(), self);
    NSCountedSet *run[MAXT], *wait[MAXT]; int tot[MAXT] = {0}, onCPU[MAXT] = {0};
    pthread_t pts[MAXT]; uint64_t sLo[MAXT], sHi[MAXT];
    for (int i = 0; i < ns; i++) {
        run[i] = [NSCountedSet set]; wait[i] = [NSCountedSet set]; pts[i] = pthread_from_mach_thread_np(sel[i]);
        sHi[i] = pts[i] ? (uint64_t)pthread_get_stackaddr_np(pts[i]) : 0; sLo[i] = pts[i] ? sHi[i] - pthread_get_stacksize_np(pts[i]) : 0;
    }
    for (int round = 0; round < 250; round++) {
        for (int i = 0; i < ns; i++) {
            uint64_t f[24]; BOOL r = NO; int nf;
            if (thread_suspend(sel[i]) != KERN_SUCCESS) continue;
            nf = MSRawStack(sel[i], sLo[i], sHi[i], f, 24, &r);          /* nothing that can lock in between */
            thread_resume(sel[i]);
            if (!nf) continue;
            @autoreleasepool {
                NSString *w = nil, *key = MSStackKey(f, nf, slide, lo, hi, &w);
                tot[i]++; if (r) { onCPU[i]++; [run[i] addObject:key]; } else [wait[i] addObject:w ? [NSString stringWithFormat:@"%@ from %@", w, key] : key];
            }
        }
        usleep(5000);
    }
    NSString *(^top)(NSCountedSet *, int) = ^NSString *(NSCountedSet *s, int total) {
        NSArray *a = [s.allObjects sortedArrayUsingComparator:^NSComparisonResult(id x, id y) { return [@([s countForObject:y]) compare:@([s countForObject:x])]; }];
        NSMutableArray *o = [NSMutableArray array];
        for (NSString *k in a) { if (o.count >= 5) break; [o addObject:[NSString stringWithFormat:@"%@ %.0f%%", k, 100.0 * [s countForObject:k] / MAX(1, total)]]; }
        return o.count ? [o componentsJoinedByString:@", "] : @"-";
    };
    MSLogf(@"profile: %.0f FPS, thermal %s, %d busy threads (~1.5 s, %% of each thread's samples)", fps, MSThermal(), ns);
    for (int i = 0; i < ns; i++) {
        char nm[64] = ""; if (pts[i]) pthread_getname_np(pts[i], nm, sizeof nm);
        qos_class_t q = QOS_CLASS_UNSPECIFIED; int rel = 0; if (pts[i]) pthread_get_qos_class_np(pts[i], &q, &rel);
        MSLogf(@"profile: %s%s qos %#x cpu %.0f%%, running %.0f%% | runs: %@ | waits: %@", sel[i] == mainT ? "MAIN " : "", nm[0] ? nm : "?", q, pct[i],
               100.0 * onCPU[i] / MAX(1, tot[i]), top(run[i], tot[i]), top(wait[i], tot[i]));
        mach_port_deallocate(mach_task_self(), sel[i]);
    }
}
static pthread_override_t g_boostOv[8]; static BOOL g_boosted;
static void MSBoostSlowWorkers(BOOL on) {
    if (on == g_boosted) return;
    for (int i = 0, n = MIN(8, (int)g_slowWorkerN); i < n; i++) {
        if (on) g_boostOv[i] = pthread_override_qos_class_start_np(g_slowWorker[i], QOS_CLASS_USER_INITIATED, 0);
        else if (g_boostOv[i]) { pthread_override_qos_class_end_np(g_boostOv[i]); g_boostOv[i] = NULL; }
    }
    g_boosted = on;
}
static double MSFPSFor(double secs, double *cpu) {
    long long f0 = g_frames; double t0 = CACurrentMediaTime(), c0 = MSCPUSeconds(); usleep((useconds_t)(secs * 1e6));
    double dt = CACurrentMediaTime() - t0; if (cpu) *cpu = (MSCPUSeconds() - c0) / dt * 100; return (g_frames - f0) / dt;
}
static BOOL MSIsHot(void) { return NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious; }
static void MSStartPerfLab(void) {
    static dispatch_once_t once; dispatch_once(&once, ^{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{     /* at utility it starved behind the game for minutes */
        id hb = MSConfig()[@"HotBoost"]; int mode = [hb isEqual:@"test"] ? 1 : [hb boolValue] ? 2 : 0;   /* 0 off (default: tested, no gain), 1 test, 2 always */
        BOOL prof = [MSConfig()[@"FrameProfiler"] boolValue];          /* opt-in: its sampling causes short hitches */
        double lastProf = 0, lastTest = 0, verdictAt = 0; int profiles = 0, verdict = 0;     /* verdict: 1 boost helps, -1 doesn't */
        for (;;) @autoreleasepool {
            BOOL bg0 = g_inBackground; double cpu = 0, fps = MSFPSFor(10, &cpu), now = CACurrentMediaTime();
            if (g_frames < 1500 || bg0 || g_inBackground) continue;
            BOOL hot = MSIsHot(), slow = fps > 3 && fps < 24 && cpu > 150;             /* open world, not menus or loading */
            if (prof && (slow || (hot && cpu > 250)) && profiles < 3 && now - lastProf > 120) { MSProfileFrame(fps); lastProf = now; profiles++; continue; }
            if (!mode || !g_slowWorkerN) continue;
            if (mode == 2 || verdict == 1) {
                if (hot != g_boosted) { MSBoostSlowWorkers(hot); MSLogf(@"hot boost: %d efficiency-core workers %@ (thermal %s, %.0f FPS)", (int)g_slowWorkerN, hot ? @"raised to user-initiated" : @"back on utility", MSThermal(), fps); }
                if (verdict == 1 && now - verdictAt > 600) verdict = 0;                     /* re-test every 10 min */
                if (mode == 2 || verdict) continue;
            }
            if (verdict == -1 && now - verdictAt < 600) continue;
            if (!hot || !slow || now - lastTest < 120) continue;
            double f[4], c[4];
            for (int i = 0; i < 4; i++) { MSBoostSlowWorkers(i & 1); MSFPSFor(1, NULL); f[i] = MSFPSFor(14, &c[i]); }
            MSBoostSlowWorkers(NO); lastTest = verdictAt = CACurrentMediaTime();
            double off = (f[0] + f[2]) / 2, on = (f[1] + f[3]) / 2; verdict = on >= off + 2 ? 1 : -1;
            MSLogf(@"hot boost test: workers on utility %.1f / %.1f FPS (CPU %.0f / %.0f%%), raised %.1f / %.1f FPS (CPU %.0f / %.0f%%) -> %@",
                   f[0], f[2], c[0], c[2], f[1], f[3], c[1], c[3], verdict == 1 ? @"raising them while the phone is hot" : @"keeping them on utility");
        }
    }); });
}

/* MetalFX: the game asks MTLFXTemporalScalerDescriptor whether this GPU can do MetalFX and falls back to FSR when it
   says no (seen: the game saved "ResolutionScaling MetalFX -> FSR2" ~60 s after starting). Every answer is logged; the
   support check is answered YES on an Apple GPU (A14 and later all do MetalFX). MetalFXForce = NO keeps the real answer. */
static IMP g_fxSupports, g_fxMin, g_fxMax, g_fxNew;
static BOOL ms_fxSupports(id self, SEL c, id dev) {
    BOOL real = ((BOOL (*)(id, SEL, id))g_fxSupports)(self, c, dev);
    BOOL force = ![MSConfig()[@"MetalFXForce"] isEqual:@NO] && [dev respondsToSelector:@selector(supportsFamily:)] && [dev supportsFamily:MTLGPUFamilyApple7];
    static int n; if (n++ < 6) MSLogf(@"MetalFX: %@ supportsDevice:%@ -> %@%@", self, [dev name], real ? @"YES" : @"NO", !real && force ? @" (answered YES)" : @"");
    return real || force;
}
static float ms_fxMin(id self, SEL c, id dev) { float v = ((float (*)(id, SEL, id))g_fxMin)(self, c, dev); static int n; if (n++ < 3) MSLogf(@"MetalFX: min input scale %.2f", v); return v; }
static float ms_fxMax(id self, SEL c, id dev) { float v = ((float (*)(id, SEL, id))g_fxMax)(self, c, dev); static int n; if (n++ < 3) MSLogf(@"MetalFX: max input scale %.2f", v); return v; }
/* per-frame render width the game hands MetalFX (dynamic resolution changes it every frame): min/avg/max per 30 s */
static IMP g_fxSetW; static _Atomic long g_fxWN, g_fxWSum, g_fxWMin = 1 << 30, g_fxWMax, g_fxOutW;
static void ms_fxSetW(id self, SEL c, NSUInteger w) {
    g_fxWN++; g_fxWSum += (long)w; if ((long)w < g_fxWMin) g_fxWMin = (long)w; if ((long)w > g_fxWMax) g_fxWMax = (long)w;
    ((void (*)(id, SEL, NSUInteger))g_fxSetW)(self, c, w);
}
static NSString *MSRenderWidthReport(void) {
    long n = g_fxWN, sum = g_fxWSum, lo = g_fxWMin, hi = g_fxWMax, out = g_fxOutW; g_fxWN = 0; g_fxWSum = 0; g_fxWMin = 1 << 30; g_fxWMax = 0;
    if (!n || !out) return nil;
    return [NSString stringWithFormat:@"render size: %ld-%ld px wide, avg %ld (%.0f-%.0f %%, avg %.0f %% of %ld)", lo, hi, sum / n, 100.0 * lo / out, 100.0 * hi / out, 100.0 * sum / n / out, out];
}
static IMP g_fxEnc;
static void ms_fxEncode(id self, SEL c, id cb) { MSPassMergeFlush(cb); ((void (*)(id, SEL, id))g_fxEnc)(self, c, cb); }
static id ms_fxNew(id self, SEL c, id dev) {
    id r = ((id (*)(id, SEL, id))g_fxNew)(self, c, dev);
    if (r) {
        g_fxOutW = (long)[[self valueForKey:@"outputWidth"] unsignedLongValue];
        Method m = class_getInstanceMethod(object_getClass(r), @selector(setInputContentWidth:));
        if (m && method_getImplementation(m) != (IMP)ms_fxSetW) { IMP o = method_setImplementation(m, (IMP)ms_fxSetW); if (!g_fxSetW) g_fxSetW = o; }
        Method en = class_getInstanceMethod(object_getClass(r), @selector(encodeToCommandBuffer:));   /* pass merge: no held pass under MetalFX's own encoders */
        if (en && method_getImplementation(en) != (IMP)ms_fxEncode) { IMP o = method_setImplementation(en, (IMP)ms_fxEncode); if (!g_fxEnc) g_fxEnc = o; }
    }
    static int n; if (n++ < 6) MSLogf(@"MetalFX: temporal scaler %@ (input %lux%lu -> output %lux%lu)", r ? @"created" : @"FAILED",
        [[self valueForKey:@"inputWidth"] unsignedLongValue], [[self valueForKey:@"inputHeight"] unsignedLongValue],
        [[self valueForKey:@"outputWidth"] unsignedLongValue], [[self valueForKey:@"outputHeight"] unsignedLongValue]);
    return r;
}
static void MSHookMetalFX(const struct mach_header *mh, intptr_t slide) {
    static BOOL done; if (done) return;
    Class d = NSClassFromString(@"MTLFXTemporalScalerDescriptor"); if (!d) return;
    done = YES;
    Method m;
    if ((m = class_getClassMethod(d, @selector(supportsDevice:)))) g_fxSupports = method_setImplementation(m, (IMP)ms_fxSupports);
    if ((m = class_getClassMethod(d, NSSelectorFromString(@"supportedInputContentMinScaleForDevice:")))) g_fxMin = method_setImplementation(m, (IMP)ms_fxMin);
    if ((m = class_getClassMethod(d, NSSelectorFromString(@"supportedInputContentMaxScaleForDevice:")))) g_fxMax = method_setImplementation(m, (IMP)ms_fxMax);
    if ((m = class_getInstanceMethod(d, NSSelectorFromString(@"newTemporalScalerWithDevice:")))) g_fxNew = method_setImplementation(m, (IMP)ms_fxNew);
    MSLogf(@"MetalFX: hooks in (supports %d, scaler %d)", g_fxSupports != NULL, g_fxNew != NULL);
}
__attribute__((constructor)) static void MSInstallMetalFXHooks(void) { _dyld_register_func_for_add_image(MSHookMetalFX); }

static long long MSYieldRate(int slept) {             /* per second since the last call (each kind) */
    extern _Atomic long long g_yields, g_yieldSleeps;
    static long long lastY, lastS; static double lastT[2]; double t = CACurrentMediaTime(), dt = lastT[slept] ? t - lastT[slept] : 0; lastT[slept] = t;
    long long v = slept ? g_yieldSleeps : g_yields, d = v - (slept ? lastS : lastY); if (slept) lastS = v; else lastY = v;
    return dt > 0 ? (long long)(d / dt) : 0;
}
static const char *MSThermal(void) {
    switch (NSProcessInfo.processInfo.thermalState) { case NSProcessInfoThermalStateNominal: return "cool"; case NSProcessInfoThermalStateFair: return "warm";
        case NSProcessInfoThermalStateSerious: return "HOT (throttling)"; case NSProcessInfoThermalStateCritical: return "CRITICAL (heavy throttling)"; }
    return "?";
}
static double MSFootprintMB(void) {
    task_vm_info_data_t v; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n) == KERN_SUCCESS ? v.phys_footprint / 1048576.0 : 0;
}
/* The game loads everything on the main thread, so UIKit can't draw while it does. The panel is plain CALayers in a
 * window made before the game starts, updated from a background thread with explicit CATransactions, which the render
 * server shows without the main thread. The bar is an estimate: the size of the last load that reached the first frames
 * (4 GB until one has). Once the game draws frames itself the panel shrinks to a strip and then goes away. */
_Atomic long long g_frames;
static IMP g_origNextDrawable;
static _Atomic long long g_drawDone;                 /* drawables the game's render thread got (frames it started presenting) */
static _Atomic double g_drawAt, g_drawIv = 1 / 30.0;  /* when the last one came, average time between them */
/* Low latency, part 1: with 3 drawables the render thread could queue up to 2 finished frames in front of the display
   when the GPU is the limit - every queued frame is one more frame of input lag. 2 keeps one on screen + one being
   drawn. Costs frame rate though: with 2 drawables a frame that misses a refresh waits for the next one, so the game
   snaps to 30 (or 20) FPS and can't reach 60 - tester: "FPS stays at 30, performance got worse". So it is OFF unless
   the start screen's "Low-latency input" switch (CyPortLowLatency) or LowLatency = YES turns it on; Drawables = 3
   only undoes this part. */
static BOOL MSLowLatencyOn(void) {
    id v = MSConfig()[@"LowLatency"];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortLowLatency", 0) != 0;
}
static void MSLowLatencyLayer(CAMetalLayer *l) {
    static __weak CAMetalLayer *done; if (l == done) return; done = l;
    /* v2: low latency keeps 3 drawables (2 halved the frame rate: 120 -> 60, 60 -> 30) and limits the frames queued for
       the GPU instead (MSLowLatencyWait). Drawables = 2 in macshim.plist still forces the old way. */
    int want = (int)MSCfgD(@"Drawables", 0); if (want != 2 && want != 3) return;
    NSUInteger was = l.maximumDrawableCount; if (was != (NSUInteger)want) l.maximumDrawableCount = want;
    MSLogf(@"low latency: game layer %.0fx%.0f, at most %d drawables (was %lu)", l.drawableSize.width, l.drawableSize.height, want, (unsigned long)was);
}
static _Atomic double g_gameMinDur = -1;             /* last cap the game presented with (0 = none), -1 = not drawing yet */
/* Smooth frame pacing. When the game can't keep up with its cap (VSync 120/Off at 60-85 FPS, 60 when hot) frames take
 * 2 refreshes, then 3, then 2: 17/25/17 ms - the FPS counter looks fine but it doesn't feel smooth. This holds the game
 * to the highest even step it really keeps up with (120, 60, 40, 30 - whole refreshes on a 120 Hz screen, never above
 * the game's own cap): down after 2 s with > 10% late frames, and now and then (20 s, doubling to 160 s after a failed
 * try) it tries the next step up for 3 s. Start screen switch "Smooth frame pacing" (CyPortSmoothPacing, default on);
 * SmoothPacing = YES/NO in macshim.plist overrides; FrameRate in macshim.plist (fixed pacing) turns it off. */
static BOOL MSSmoothOn(void) {
    id v = MSConfig()[@"SmoothPacing"];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortSmoothPacing", 1) != 0;
}
static void MSSmoothFrame(double tOut) {                 /* render thread, after every nextDrawable */
    static int on = -1; if (on < 0) on = MSSmoothOn();
    if (g_smoothStop && on) { on = 0; if (g_paceMode <= 0) MSPaceSet(0, @"smooth pacing off: frame generation is on"); }
    if (!on || g_paceMode > 0 || g_inBackground) return;
    static double last, winStart, probeAt, backoff = 20; static int n, late, step, top, probing, probeFrom, probeWins, badWins;
    if (MSPaceNow() != g_paceT) { last = 0; winStart = 0; n = late = 0; return; }   /* menu cap in charge: nothing to measure */
    int maxHz = (int)lround(g_fps); if (maxHz < 60) maxHz = 60;
    double gd = g_gameMinDur; int cap = gd > 0 ? (int)lround(1 / gd) : maxHz; if (cap > maxHz) cap = maxHz;
    static const int steps[] = { 120, 60, 40, 30 };
    int newTop = 0; for (int i = 0; i < 4; i++) if (steps[i] <= cap && maxHz % steps[i] == 0) { newTop = steps[i]; break; }
    if (newTop != top) {                                  /* game cap changed (or first frame) */
        top = newTop; probing = 0; badWins = 0;
        if (!step || step > top) step = top; else if (step < top) probeAt = tOut + 3;
        if (top) MSLogf(@"smooth pacing: game cap %d FPS, steps up to %d", cap, top);
    }
    if (top <= 30) { if (g_paceT > 0) MSPaceSet(0, @"smooth pacing: nothing to smooth"); last = 0; return; }
    if (last > 0) {
        double dt = tOut - last;
        if (dt > 0.25) { n = late = 0; winStart = tOut; }   /* loading / hitch: not a pacing question */
        else { n++; if (dt > 1.3 / step) late++; }
    }
    last = tOut; if (!winStart) winStart = tOut;
    int was = step; NSString *why = nil;
    /* the phone cooled down (hot -> not hot): try the next step up soon instead of after a long back-off */
    int th = MSThermalLevel(); static int lastTh;
    if (lastTh >= NSProcessInfoThermalStateSerious && th < NSProcessInfoThermalStateSerious && step < top) { backoff = 20; if (!probing && probeAt > tOut + 10) probeAt = tOut + 10; }
    lastTh = th;
    /* a try that is clearly failing ends after half a second (each failed try is visible judder) */
    BOOL failFast = probing && tOut - winStart >= 0.5 && n >= 10 && late > 0.4 * n;
    if ((tOut - winStart >= 1 && n >= 10) || failFast) {
        double frac = (double)late / n;
        if (probing) {
            if (frac > 0.08) { step = probeFrom; probing = 0; backoff = fmin(backoff * 2, 160); probeAt = tOut + backoff;
                               why = [NSString stringWithFormat:@"smooth: %d FPS not kept (%.0f%% late), next try in %.0f s", was, 100 * frac, backoff]; }
            else if (++probeWins >= 3) { probing = 0; backoff = 20; probeAt = tOut + 20;
                               MSLogf(@"smooth pacing: %d FPS holds", step); }
        } else if (frac > 0.10) {
            if (++badWins >= 2) {
                int lower = 0; for (int i = 0; i < 4; i++) if (steps[i] < step && maxHz % steps[i] == 0) { lower = steps[i]; break; }
                if (lower) { step = lower; probeAt = tOut + backoff; why = [NSString stringWithFormat:@"smooth: %.0f%% of frames late at %d FPS", 100 * frac, was]; }
                badWins = 0;
            }
        } else badWins = 0;
        if (!probing && step < top && probeAt > 0 && tOut >= probeAt) {
            int higher = top; for (int i = 3; i >= 0; i--) if (steps[i] > step && steps[i] <= top && maxHz % steps[i] == 0) { higher = steps[i]; break; }
            /* Hot phone: logs showed every try failing (57-82 % late), each one a second of judder. While thermal is
               serious, only try when the last GPU sample (at this step, under 45 s old) leaves room for the higher
               rate (GPU time <= 80 % of its frame time); critical: no tries. When not hot it tries as before (the GPU
               clocks down when it has room, so its busy time isn't a fair measure then). SmoothHotGate = NO: old way. */
            static int gate = -1; if (gate < 0) gate = MSCfgD(@"SmoothHotGate", 1) != 0;
            /* both of the last two samples (one could catch a quiet moment: a 17 ms sample let a hot try through that failed) */
            double nowT = CACurrentMediaTime(), gms = fmax(g_gpuFrameMs, g_gpuPrevMs);
            BOOL fresh = g_gpuFrameMs > 0 && nowT - g_gpuFrameAt < 45 && g_gpuFramePace == step && g_gpuPrevMs > 0 && nowT - g_gpuPrevAt < 80 && g_gpuPrevPace == step;
            /* any temperature: a fresh sample with the GPU busy 85%+ of the current step's frame time can't fit the
               higher rate (log 2026-12-14: warm city, GPU 91-95% at 30 FPS, every 40 FPS try 60-100% late, each one a
               stutter) - the GPU isn't clocked down for lack of work at that load, so the measure is fair */
            BOOL gpuBound = fresh && gms * step / 1000.0 > 0.85 && gms > 800.0 / higher;
            BOOL skip = gate && (th >= NSProcessInfoThermalStateCritical || (th >= NSProcessInfoThermalStateSerious && (!fresh || gms > 800.0 / higher)) || gpuBound);
            size_t memLeft = g_memAvail;
            if (!skip && memLeft && memLeft < ((size_t)512 << 20)) {
                probeAt = tOut + 30;
                static int sm; if (sm++ < 20) MSLogf(@"smooth pacing: not trying %d FPS - only %.0f MB left before iOS's limit", higher, memLeft / 1048576.0);
            } else if (skip) {
                probeAt = tOut + 30;
                static int ss; if (ss++ < 20) MSLogf(@"smooth pacing: not trying %d FPS - phone is %s, %@", higher, th >= NSProcessInfoThermalStateCritical ? "critical" : "hot",
                                                     fresh ? [NSString stringWithFormat:@"GPU needs %.1f ms per frame (%d FPS allows %.1f)", gms, higher, 800.0 / higher] : @"no two fresh GPU samples at this rate yet");
            } else { probing = 1; probeFrom = step; probeWins = 0; step = higher; why = [NSString stringWithFormat:@"smooth: trying %d FPS", higher]; }
        }
        n = late = 0; winStart = tOut;
    }
    if (step != was || (step >= cap) != (g_paceT <= 0)) MSPaceSet(step >= cap ? 0 : step, why ?: @"smooth pacing");
}
static id ms_nextDrawable(id self, SEL _cmd) {
    if (self == g_mirrorLayer || self == g_overlayLayer /* CET overlay */) return ((id (*)(id, SEL))g_origNextDrawable)(self, _cmd);
    MSPaceWait(); g_frames++;
    MSLowLatencyLayer(self);
    if (g_mirrorOn && [(CAMetalLayer *)self framebufferOnly]) [(CAMetalLayer *)self setFramebufferOnly:NO];  /* the mirror copies from it */
    id d = ((id (*)(id, SEL))g_origNextDrawable)(self, _cmd);
    double t = CACurrentMediaTime(), last = g_drawAt;
    if (last > 0 && t - last < 0.25) g_drawIv = g_drawIv * 0.9 + (t - last) * 0.1;
    g_drawAt = t; g_drawDone++;
    MSSmoothFrame(t);
    return d;
}
/* Low latency, part 2. The game reads input at the start of its frame (nextEventMatchingMask: and the GameController
 * callbacks that run inside it), simulates, and its render thread draws that frame afterwards. When the render thread
 * (or the GPU behind it) is the slower one, the game thread runs ahead and then waits for it - but it has already read
 * the sticks/buttons/touches, so they are a frame or more old by the time the frame is drawn: the "laggy, imprecise"
 * controls. Here the game thread does that waiting BEFORE it reads input: until the render thread has taken a drawable
 * since the last read (= it is ready for the next frame). The frame rate stays the same (the wait only moves), input is
 * a frame fresher. Only while the game reads input once per drawn frame (measured for 3 s at the start and every 60 s;
 * loading screens and menus that stop drawing are left alone). Bounded to ~one frame. Off by default (MSLowLatencyOn). */
static long long g_llFrames, g_llWaited, g_llTimeouts; static double g_llWaitSum, g_llWaitMax;
/* Low latency, part 3: frames the render thread handed to the GPU (presenting command buffers) and how many of those
   the GPU finished. With 3 drawables the GPU could have 2-3 frames queued, each one a frame of input lag; the game
   thread now starts a frame (= reads input) only when at most one is left in flight. No refresh is skipped, so the
   frame rate doesn't snap to half like with 2 drawables. */
static _Atomic long long g_llSubmitted, g_llGpuDone;
static void MSLowLatencyTrack(id<MTLCommandBuffer> cb) {   /* render thread, presenting command buffer, before commit */
    static int on = -1; if (on < 0) on = MSLowLatencyOn(); if (!on || !cb) return;
    g_llSubmitted++;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> b) { g_llGpuDone++; }];
}
static long long g_llGpuWaited; static double g_llGpuWaitSum;
static void MSLowLatencyGpuWait(void) {
    if (g_llSubmitted == 0 || CACurrentMediaTime() - g_drawAt > 0.25) return;
    if (g_llSubmitted - g_llGpuDone <= 1) return;
    double t0 = CACurrentMediaTime(), now = t0;
    while (g_llSubmitted - g_llGpuDone > 1 && (now = CACurrentMediaTime()) - t0 < 0.05) usleep(200);
    g_llGpuWaited++; g_llGpuWaitSum += now - t0;
}
static void MSLowLatencyWait(void) {                  /* main thread, start of every game frame */
    static int on = -1; if (on < 0) on = MSLowLatencyOn(); if (!on) return;
    MSLowLatencyGpuWait();
    /* part 2 (game thread in lockstep with the render thread) also costs frame rate when both threads are busy:
       only with LowLatencyLockstep = YES */
    static int ls = -1; if (ls < 0) ls = MSCfgD(@"LowLatencyLockstep", 0) != 0; if (!ls) return;
    static long long seen, calPolls, calDraws0; static double calEnd, nextCal; static int okState = -1;
    double now = CACurrentMediaTime(), at = g_drawAt; long long dd = g_drawDone;
    if (at <= 0 || now - at > 0.25) { seen = dd; calEnd = 0; return; }            /* not drawing right now */
    g_llFrames++;
    if (calEnd == 0 && now >= nextCal) { calEnd = now + 3; calPolls = 0; calDraws0 = dd; }
    if (calEnd > 0) {                                                             /* measuring: no waiting */
        calPolls++; seen = dd;
        if (now >= calEnd) {
            long long draws = dd - calDraws0; double r = draws > 0 ? (double)calPolls / draws : 0;
            int ok = draws >= 20 && r > 0.8 && r < 1.25; calEnd = 0; nextCal = now + 60;
            if (ok != okState) MSLogf(@"low latency: the game reads input %.2fx per drawn frame -> %@", r,
                                      ok ? @"input is read once the render thread is ready" : @"waiting off for now");
            okState = ok;
        }
        return;
    }
    if (okState == 1 && dd <= seen) {
        double lim = fmin(g_drawIv * 1.1, 0.045), t0 = now;
        while (g_drawDone <= seen && (now = CACurrentMediaTime()) - t0 < lim) usleep(150);
        double w = now - t0; g_llWaited++; g_llWaitSum += w; if (w > g_llWaitMax) g_llWaitMax = w;
        if (g_drawDone <= seen) g_llTimeouts++;
    }
    seen = g_drawDone;
}
static UIWindow *g_statusWin; static CGFloat g_stPad; static CALayer *g_stRoot, *g_stBg, *g_stTrack, *g_stFill; static CATextLayer *g_stTitle, *g_stHead, *g_stLog;
static CATextLayer *MSTextLayer(CGFloat size, BOOL mono, UIColor *color) {
    CATextLayer *t = [CATextLayer layer]; t.contentsScale = MSPhoneScreen().scale; t.foregroundColor = color.CGColor;
    UIFont *f = mono ? [UIFont monospacedSystemFontOfSize:size weight:UIFontWeightRegular] : [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    t.font = (__bridge CFTypeRef)f; t.fontSize = size; t.truncationMode = kCATruncationEnd; t.wrapped = NO; return t;
}
/* ---------------------------------------------------------------- on-screen controller
 * The game reads gamepads through GameController (GCController.controllers + GCControllerDidConnectNotification,
 * extendedGamepad). A writable "snapshot" controller (+controllerWithExtendedGamepad) is added to that list and driven
 * by touch controls, so the game sees an ordinary gamepad. Left side: floating stick; right side: drag = camera (right
 * stick); buttons A/B/X/Y, LB/LT/RB/RT, L3/R3, d-pad, View, Menu. In menus (pointer not locked) a tap on empty screen
 * passes through as a mouse click at that spot. The pad hides itself while a real controller is connected and can be
 * toggled with the 🎮 button. Off entirely with TouchControls = NO; LookSpeed (default 1) scales the camera. */
static GCController *g_vpad;
static IMP g_origControllers, g_origCurrent;
static BOOL g_realPad;               /* a real controller is connected: the virtual one is withdrawn from the game */
static NSArray *ms_controllers(id self, SEL _cmd) {
    NSArray *a = ((NSArray *(*)(id, SEL))g_origControllers)(self, _cmd);
    return g_vpad && !g_realPad ? [a ?: @[] arrayByAddingObject:g_vpad] : a;
}
static GCController *ms_current(id self, SEL _cmd) {
    GCController *c = ((GCController *(*)(id, SEL))g_origCurrent)(self, _cmd); return c ?: g_realPad ? nil : g_vpad;
}
static GCExtendedGamepad *g_pad;     /* our own handle, so the hooks below only see the game's calls */
static IMP g_origPhys;
static id ms_physicalInputProfile(GCController *self, SEL _cmd) {
    id r = ((id (*)(id, SEL))g_origPhys)(self, _cmd);
    static BOOL seen; if (self == g_vpad && !seen) { seen = YES; MSLogf(@"touch pad: the game is reading the virtual controller (physicalInputProfile, %@)", r == g_pad ? @"same object" : NSStringFromClass([r class])); }
    return r;
}
/* The game only knows Xbox / DualShock 4 / DualSense controllers (it picks button glyphs and layouts by
 * productCategory). The snapshot controller's own category is unknown to it and corrupted memory on the next screen,
 * so it reports itself as an Xbox controller. Real third-party pads (EasySMX, 8BitDo, MFi: "HID", "MFi", "Generic")
 * are just as unknown - tester's EasySMX M10 often did nothing in the start menu - so they are Xbox pads too.
 * RealPadCategory = NO leaves them alone. */
static IMP g_origCategory, g_origVendor;
static NSString *ms_productCategory(GCController *self, SEL _cmd) {
    if (self == g_vpad) return GCProductCategoryXboxOne;
    NSString *c = ((NSString *(*)(id, SEL))g_origCategory)(self, _cmd);
    static int spoof = -1; if (spoof < 0) spoof = MSCfgD(@"RealPadCategory", 1) != 0;
    if (!spoof || self.isSnapshot || !self.extendedGamepad || [c isEqualToString:GCProductCategoryXboxOne]) return c;
    if ([c isEqualToString:GCProductCategoryDualShock4] || [c isEqualToString:GCProductCategoryDualSense]) {
        /* Third-party pads that present themselves as a DualSense / DualShock 4 (GameSir X3 Pro: "GameSir-X3 Pro",
         * DualSense) make the game send DualSense haptics - a stream of fine updates their plain rumble motors turn
         * into constant erratic buzzing - and show PlayStation glyphs. Only a real Sony pad keeps its category.
         * FakeSonyAsXbox = NO leaves such pads as they report themselves. */
        static int fake = -1; if (fake < 0) fake = MSCfgD(@"FakeSonyAsXbox", 1) != 0;
        NSString *v = self.vendorName ?: @"";
        BOOL sony = !v.length || [v isEqualToString:@"Wireless Controller"];
        for (NSString *k in @[@"DualSense", @"DUALSHOCK", @"Sony"])
            if ([v rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) sony = YES;
        if (!fake || sony) return c;
    }
    static NSString *said; if (![said isEqualToString:c]) { said = c; MSLogf(@"controller: '%@' (%@) is shown to the game as an Xbox controller", self.vendorName, c); }
    return GCProductCategoryXboxOne;
}
static NSString *ms_vendorName(GCController *self, SEL _cmd) {
    if (self == g_vpad) return @"Xbox Wireless Controller";
    return ((NSString *(*)(id, SEL))g_origVendor)(self, _cmd);
}
static IMP g_origExtGamepad;
static id ms_extendedGamepad(GCController *self, SEL _cmd) {
    static BOOL seen; if (self == g_vpad && !seen) { seen = YES; MSLogf(@"touch pad: the game is reading the virtual controller (extendedGamepad)"); }
    return ((id (*)(id, SEL))g_origExtGamepad)(self, _cmd);
}
/* The game reads gamepads through callbacks (setValueChangedHandler: on the gamepad / its elements), not by polling.
 * Setting a value on a snapshot controller doesn't run those callbacks, so the on-screen controller was invisible to
 * the game. The handlers it installs on the virtual pad are kept here, and every change the touch controls make runs
 * them (unless GameController already did within 30 ms). */
static NSMapTable *g_padHandlers, *g_padFired;           /* element -> game's handler, element -> last time it ran */
static BOOL g_realHandlerSeen;                            /* the game has hooked up a real controller (set a handler on it) */
static _Atomic long long g_vbGameRan;                     /* the game's handlers on on-screen buttons ran (pressed) */
static BOOL MSIsPadObject(id o) {
    if (!g_pad || !o) return NO;
    if (o == g_pad) return YES;
    for (GCControllerElement *e in g_pad.allElements) {
        if (e == o) return YES;
        if ([e isKindOfClass:GCControllerDirectionPad.class]) {
            GCControllerDirectionPad *d = (GCControllerDirectionPad *)e;
            if (o == d.xAxis || o == d.yAxis || o == d.up || o == d.down || o == d.left || o == d.right) return YES;
        }
    }
    return NO;
}
/* how long a real controller's input took to reach the game: from GameController's timestamp of the event to the
   moment the game's callback runs (main thread, start of a frame). Logged every 30 s with the low-latency numbers. */
static __weak GCExtendedGamepad *g_realGP;
static long long g_ptN; static double g_ptSum, g_ptMax;
static void MSPadTiming(void) {
    GCExtendedGamepad *g = g_realGP; if (!g) return;
    double ts = g.lastEventTimestamp;                 /* seconds since 1970 on iOS 27, not CACurrentMediaTime's clock */
    double d = (ts > 1e8 ? NSDate.date.timeIntervalSince1970 : CACurrentMediaTime()) - ts;
    static int said; if (!said++) MSLogf(@"controller: first input reached the game %.1f ms after the controller sent it (%@ thread)", d * 1000, NSThread.isMainThread ? @"main" : @"other");
    if (d < 0 || d > 2) return;
    g_ptN++; g_ptSum += d; if (d > g_ptMax) g_ptMax = d;
}
/* Event polls (the game's nextEventMatchingMask on the main thread, once per game frame): touches and controller input
   are handed to the game at its polls. A press and its release inside one gap used to reach the game together and short taps were sometimes lost: the
   release now waits for the next poll (MSPadHoldRelease). */
static long long g_pollNo;
static NSMutableArray *g_heldReleases;                       /* main thread: blocks for the next poll */
static void MSPollBegin(void) {                              /* main thread, start of every event poll */
    g_pollNo++;
    if (g_heldReleases.count) { NSArray *a = [g_heldReleases copy]; [g_heldReleases removeAllObjects]; for (void (^b)(void) in a) b(); }
}
static void MSPadHoldRelease(void (^b)(void)) { if (!g_heldReleases) g_heldReleases = [NSMutableArray array]; [g_heldReleases addObject:[b copy]]; }
static void MSInputReport(void) {                     /* main thread */
    static double rep; double now = CACurrentMediaTime();
    if (now - rep < 30) return;
    if (rep > 0 && g_llFrames) MSLogf(@"low latency: %lld frames, waited before reading input in %.0f%% (avg %.1f ms, max %.1f ms, %lld hit the limit), frame %.1f ms",
                                      g_llFrames, 100.0 * g_llWaited / g_llFrames, g_llWaited ? 1000 * g_llWaitSum / g_llWaited : 0, 1000 * g_llWaitMax, g_llTimeouts, 1000 * g_drawIv);
    if (rep > 0 && g_llFrames) MSLogf(@"low latency: waited for the GPU in %lld frames (avg %.1f ms)", g_llGpuWaited, g_llGpuWaited ? 1000 * g_llGpuWaitSum / g_llGpuWaited : 0);
    g_llGpuWaited = 0; g_llGpuWaitSum = 0;
    if (rep > 0 && g_ptN) MSLogf(@"controller: %lld inputs, reached the game avg %.1f ms (max %.1f ms) after the controller sent them",
                                 g_ptN, 1000 * g_ptSum / g_ptN, 1000 * g_ptMax);
    if (rep > 0) { MSFxReport(); MSRumReport(); }
    rep = now; g_llFrames = g_llWaited = g_llTimeouts = 0; g_llWaitSum = g_llWaitMax = 0; g_ptN = 0; g_ptSum = g_ptMax = 0;
}
/* Sticks and analog triggers, coalesced per game frame (DK Bananza / Mario Kart World only ever hand the game a
 * controller's newest state). GameController calls a handler for every report a controller sends (125-1000 a second);
 * the game turns each one into buffered input events and works through them at the start of its frame. In a slow
 * frame dozens piled up per stick, so the controls fell behind - and stayed behind - whenever the game lagged. Now an
 * analog change only marks its element; at the end of the event poll (before the game reads its input) each marked
 * element's handler runs once, with the newest value. Presses and releases (buttons, d-pad, a trigger crossing its
 * press point) still go through at once, in order, right after the analog values pending before them.
 * PadCoalesce = NO turns it off. The on-screen controller's sticks go the same way (MSPadSetStick). */
/* el is strong: it used to be __weak and read back nil for real controllers' elements (tester log #15: "N stick/trigger
   reports, 0 handed to the game" - every coalesced stick/trigger value was dropped). element -> handler -> slot -> element
   is a cycle, but a controller's elements live as long as the controller anyway. */
@interface MSCoSlot : NSObject { @public id el; id handler; int kind; BOOL pressed, analog; long long pressPoll; float lx, ly; NSMutableOrderedSet *els; } @end
@implementation MSCoSlot @end
static NSMutableOrderedSet<MSCoSlot *> *g_coDirty;           /* game thread */
static long long g_coIn, g_coOut, g_coPolled;
static _Atomic long long g_gcSent[3], g_gcArrived;     /* g_gcArrived: any thread, before the hop to the game thread */                        /* reports GameController delivered: buttons, triggers, sticks */
static NSHashTable<MSCoSlot *> *g_coAll;                     /* every analog slot of a real controller (weak) */
static BOOL MSCoalesceOn(void) { static int on = -1; if (on < 0) on = MSCfgD(@"PadCoalesce", 1) != 0; return on; }
/* Pads in Switch mode (Switch Pro Controller / Joy-Con; GameSir X5 Lite "_S", tester #21) never delivered a stick report
   while coalescing was on - buttons fine, sticks dead - and work with PadCoalesce = NO. A connected Switch-category pad
   gets its handlers as they are (like PadCoalesce = NO); other pads keep coalescing. Setting PadCoalesce in the plist
   (YES or NO) decides for every pad. */
static BOOL MSCoalesceForRealPad(void) {
    if (!MSCoalesceOn()) return NO;
    if (MSConfig()[@"PadCoalesce"]) return YES;
    NSArray *all = g_origControllers ? ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers)) : GCController.controllers;
    for (GCController *c in all) {
        if (c == g_vpad || c.isSnapshot) continue;
        NSString *cat = g_origCategory ? ((NSString *(*)(id, SEL))g_origCategory)(c, @selector(productCategory)) : c.productCategory;
        if ([cat rangeOfString:@"Switch" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cat rangeOfString:@"Joy-Con" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            static int said; if (!said++) MSLogf(@"controller: '%@' (%@) is a Switch-mode pad - its sticks go to the game without coalescing", c.vendorName, cat);
            return NO;
        }
    }
    return YES;
}
static void MSCoRun(MSCoSlot *s) {
    id e = s->el; if (!e) return;
    g_coOut++;
    switch (s->kind) {
        case 0: { GCControllerButtonInput *b = e; float v = b.value; s->lx = v; ((void (^)(id, float, BOOL))s->handler)(b, v, b.isPressed); break; }
        case 1: { GCControllerDirectionPad *d = e; float x = d.xAxis.value, y = d.yAxis.value; s->lx = x; s->ly = y; ((void (^)(id, float, float))s->handler)(d, x, y); break; }
        case 2: { GCControllerAxisInput *a = e; float v = a.value; s->lx = v; ((void (^)(id, float))s->handler)(a, v); break; }
        default: { NSArray *els = s->els.array; [s->els removeAllObjects]; for (id x in els) ((void (^)(id, id))s->handler)(e, x); break; }
    }
}
/* Sticks and triggers are also read straight from the controller once per frame: tester reports + every log since
   coalescing went in showed no stick/trigger report ever reaching the game thread (sticks and triggers dead, buttons
   fine) - so the game no longer depends on GameController's per-report callbacks for them. A value that changed since
   the game last got it is handed over, whatever did or didn't arrive through the callbacks. */
static void MSPadPollReal(void) {
    NSArray *all; @synchronized (g_coAll) { all = g_coAll.allObjects; }
    for (MSCoSlot *s in all) {
        id e = s->el; if (!e) continue;
        switch (s->kind) {
            case 0: {
                GCControllerButtonInput *b = e; BOOL p = b.isPressed; float v = b.value;
                if (p != s->pressed) { s->pressed = p; if (p) s->pressPoll = g_pollNo; [g_coDirty removeObject:s]; g_coPolled++; MSCoRun(s); }
                else if (fabsf(v - s->lx) > 0.002f) { [g_coDirty removeObject:s]; g_coPolled++; MSCoRun(s); }
                break;
            }
            case 1: {
                GCControllerDirectionPad *d = e;
                if (fabsf(d.xAxis.value - s->lx) > 0.002f || fabsf(d.yAxis.value - s->ly) > 0.002f) { [g_coDirty removeObject:s]; g_coPolled++; MSCoRun(s); }
                break;
            }
            case 2: {
                GCControllerAxisInput *a = e;
                if (fabsf(a.value - s->lx) > 0.002f) { [g_coDirty removeObject:s]; g_coPolled++; MSCoRun(s); }
                break;
            }
        }
    }
}
static void MSPadFlushReal(void) {                           /* game thread, once per event poll */
    if (g_coDirty.count) {
        NSArray *d = g_coDirty.array; [g_coDirty removeAllObjects];
        for (MSCoSlot *s in d) MSCoRun(s);
    }
    if (g_coAll.count && MSCfgD(@"PadPoll", 1) != 0) MSPadPollReal();
}
static void MSCoMark(MSCoSlot *s) { if (!g_coDirty) g_coDirty = [NSMutableOrderedSet orderedSet]; g_coIn++; [g_coDirty addObject:s]; }
static BOOL MSCoAnalogEl(id el) {                            /* a value without a press: stick, axis */
    return [el isKindOfClass:GCControllerAxisInput.class] || ([el isKindOfClass:GCControllerDirectionPad.class] && [(GCControllerElement *)el isAnalog]);
}
/* a real controller's handler, wrapped for coalescing (and PadTiming) */
static id MSCoWrap(id self, id handler, BOOL timing) {
    id real = [handler copy];
    MSCoSlot *s = [MSCoSlot new]; s->el = self; s->handler = real;
    BOOL analogEl = [(GCControllerElement *)self isAnalog] || [self isKindOfClass:GCControllerAxisInput.class];
    if (analogEl && ![self isKindOfClass:GCExtendedGamepad.class]) {   /* sticks, triggers, axes: also polled per frame */
        if ([self isKindOfClass:GCControllerButtonInput.class]) { s->pressed = [(GCControllerButtonInput *)self isPressed]; s->lx = [(GCControllerButtonInput *)self value]; }
        else if ([self isKindOfClass:GCControllerDirectionPad.class]) { s->lx = [(GCControllerDirectionPad *)self xAxis].value; s->ly = [(GCControllerDirectionPad *)self yAxis].value; }
        else if ([self isKindOfClass:GCControllerAxisInput.class]) s->lx = [(GCControllerAxisInput *)self value];
        if (!g_coAll) g_coAll = [NSHashTable weakObjectsHashTable];
        @synchronized (g_coAll) { [g_coAll addObject:s]; }
        objc_setAssociatedObject(self, (void *)&g_coAll, s, OBJC_ASSOCIATION_RETAIN);   /* lives as long as the element */
    }
    if ([self isKindOfClass:GCControllerButtonInput.class]) {
        s->kind = 0; s->pressed = [(GCControllerButtonInput *)self isPressed];
        BOOL analog = [(GCControllerElement *)self isAnalog];            /* triggers */
        s->analog = analog;
        return ^(GCControllerButtonInput *b, float v, BOOL p) {
            g_gcSent[analog ? 1 : 0]++;
            if (timing) MSPadTiming();
            if (!MSOnGameThread()) { ((void (^)(id, float, BOOL))real)(b, v, p); return; }
            if (analog && p == s->pressed) { MSCoMark(s); return; }
            if (!p && s->pressPoll == g_pollNo && g_pollNo) {           /* released in the frame it was pressed: next frame */
                s->pressed = p;
                MSPadHoldRelease(^{ if (!s->pressed) ((void (^)(id, float, BOOL))real)(b, 0, NO); });
                return;
            }
            s->pressed = p; if (p) s->pressPoll = g_pollNo; [g_coDirty removeObject:s]; MSPadFlushReal();
            ((void (^)(id, float, BOOL))real)(b, v, p);
        };
    }
    if ([self isKindOfClass:GCControllerDirectionPad.class]) {
        s->kind = 1; BOOL analog = [(GCControllerElement *)self isAnalog];   /* thumbsticks; the d-pad isn't */
        return ^(GCControllerDirectionPad *d, float x, float y) {
            g_gcSent[analog ? 2 : 0]++;
            if (timing) MSPadTiming();
            if (!MSOnGameThread()) { ((void (^)(id, float, float))real)(d, x, y); return; }
            if (analog) { MSCoMark(s); return; }
            MSPadFlushReal(); ((void (^)(id, float, float))real)(d, x, y);
        };
    }
    if ([self isKindOfClass:GCControllerAxisInput.class]) {
        s->kind = 2;
        return ^(GCControllerAxisInput *a, float v) {
            g_gcSent[2]++;
            if (timing) MSPadTiming();
            if (!MSOnGameThread()) { ((void (^)(id, float))real)(a, v); return; }
            MSCoMark(s);
        };
    }
    s->kind = 3; s->els = [NSMutableOrderedSet orderedSet];                /* the whole gamepad: (gamepad, element) */
    return ^(id g, GCControllerElement *el) {
        if (!MSOnGameThread()) { ((void (^)(id, id))real)(g, el); return; }
        if (MSCoAnalogEl(el)) { [s->els addObject:el]; MSCoMark(s); return; }
        MSPadFlushReal(); ((void (^)(id, id))real)(g, el);
    };
}
/* Share / Create / Options / Menu: while iOS watches them for its own gestures (screenshot, recording) it holds the
   press back until it knows - the map / pause button felt slow. AlwaysReceive keeps the gesture and passes the press
   on at once. */
static void MSPadNoGestureDelay(GCController *c) {
    if (!c || c.isSnapshot) return;
    for (NSString *n in @[ GCInputButtonShare, GCInputButtonOptions, GCInputButtonMenu ]) {
        GCControllerButtonInput *b = c.physicalInputProfile.buttons[n];
        if (b && b.preferredSystemGestureState == GCSystemGestureStateEnabled) b.preferredSystemGestureState = GCSystemGestureStateAlwaysReceive;
    }
}
static IMP g_origSetVCH[4]; static Class g_vchClass[4], g_vchHooked[4];
static void ms_setValueChangedHandler(id self, SEL _cmd, id handler) {
    IMP orig = NULL;
    for (int i = 0; i < 4; i++) if (g_vchHooked[i] && [self isKindOfClass:g_vchHooked[i]]) { orig = g_origSetVCH[i]; break; }
    if (handler && !MSIsPadObject(self)) g_realHandlerSeen = YES;
    if (g_coAll) objc_setAssociatedObject(self, (void *)&g_coAll, nil, OBJC_ASSOCIATION_RETAIN);   /* old per-frame poll slot: the game's old handler is gone */
    static int n; if (n++ < 40) MSLogf(@"game set a gamepad handler on %@%@", NSStringFromClass([self class]), MSIsPadObject(self) ? @" (on-screen controller)" : @"");
    id h = handler;
    if (handler && MSIsPadObject(self)) {
        id real = [handler copy];
        @synchronized (g_padHandlers) { [g_padHandlers setObject:real forKey:self]; }
        __weak id weakSelf = self;
        if ([self isKindOfClass:GCControllerButtonInput.class])
            h = ^(GCControllerButtonInput *b, float v, BOOL p) { if (p) g_vbGameRan++; @synchronized (g_padHandlers) { [g_padFired setObject:@(CACurrentMediaTime()) forKey:weakSelf]; } ((void (^)(id, float, BOOL))real)(b, v, p); };
        else if ([self isKindOfClass:GCControllerDirectionPad.class])
            h = ^(GCControllerDirectionPad *d, float x, float y) { @synchronized (g_padHandlers) { [g_padFired setObject:@(CACurrentMediaTime()) forKey:weakSelf]; } ((void (^)(id, float, float))real)(d, x, y); };
        else if ([self isKindOfClass:GCControllerAxisInput.class])
            h = ^(GCControllerAxisInput *a, float v) { @synchronized (g_padHandlers) { [g_padFired setObject:@(CACurrentMediaTime()) forKey:weakSelf]; } ((void (^)(id, float))real)(a, v); };
        else
            h = ^(id g, GCControllerElement *el) { @synchronized (g_padHandlers) { [g_padFired setObject:@(CACurrentMediaTime()) forKey:weakSelf]; } ((void (^)(id, id))real)(g, el); };
    } else if (handler && MSCoalesceForRealPad()) {              /* a real controller: newest stick value once per frame */
        h = MSCoWrap(self, handler, MSCfgD(@"PadTiming", 0) != 0);
        NSArray *all = g_origControllers ? ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers)) : GCController.controllers;
        for (GCController *c in all) MSPadNoGestureDelay(c);       /* the game hooks up a controller: ~21 calls, cheap */
    } else if (handler && MSCfgD(@"PadTiming", 0) != 0) {        /* a real controller: measure, change nothing (PadTiming = YES) */
        id real = [handler copy];
        if ([self isKindOfClass:GCControllerButtonInput.class])
            h = ^(GCControllerButtonInput *b, float v, BOOL p) { MSPadTiming(); ((void (^)(id, float, BOOL))real)(b, v, p); };
        else if ([self isKindOfClass:GCControllerDirectionPad.class])
            h = ^(GCControllerDirectionPad *d, float x, float y) { MSPadTiming(); ((void (^)(id, float, float))real)(d, x, y); };
        else if ([self isKindOfClass:GCControllerAxisInput.class])
            h = ^(GCControllerAxisInput *a, float v) { MSPadTiming(); ((void (^)(id, float))real)(a, v); };
    }
    if (h && g_offMain) {                                        /* GameController calls on the main thread: hand over */
        id inner = [h copy];
        if ([self isKindOfClass:GCControllerButtonInput.class])
            h = ^(GCControllerButtonInput *b, float v, BOOL p) { g_gcArrived++; if (MSOnGameThread()) ((void (^)(id, float, BOOL))inner)(b, v, p); else MSGameAsync(^{ ((void (^)(id, float, BOOL))inner)(b, v, p); }); };
        else if ([self isKindOfClass:GCControllerDirectionPad.class])
            h = ^(GCControllerDirectionPad *d, float x, float y) { g_gcArrived++; if (MSOnGameThread()) ((void (^)(id, float, float))inner)(d, x, y); else MSGameAsync(^{ ((void (^)(id, float, float))inner)(d, x, y); }); };
        else if ([self isKindOfClass:GCControllerAxisInput.class])
            h = ^(GCControllerAxisInput *a, float v) { g_gcArrived++; if (MSOnGameThread()) ((void (^)(id, float))inner)(a, v); else MSGameAsync(^{ ((void (^)(id, float))inner)(a, v); }); };
        else
            h = ^(id g, GCControllerElement *el) { if (MSOnGameThread()) ((void (^)(id, id))inner)(g, el); else MSGameAsync(^{ ((void (^)(id, id))inner)(g, el); }); };
    }
    if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, h);
}
static void MSHookGamepadHandlers(void) {
    g_padHandlers = [NSMapTable weakToStrongObjectsMapTable]; g_padFired = [NSMapTable weakToStrongObjectsMapTable];
    /* the concrete classes the virtual pad uses (private subclasses may override the setter); real controllers' objects
       of the same classes just pass through */
    id objs[4] = { g_pad, g_pad.buttonA, g_pad.dpad, g_pad.dpad.xAxis };
    for (int i = 0; i < 4; i++) {
        if (!objs[i]) continue;
        Class c = object_getClass(objs[i]);
        Method m = class_getInstanceMethod(c, @selector(setValueChangedHandler:)); if (!m) continue;
        IMP old = method_getImplementation(m);
        if (old == (IMP)ms_setValueChangedHandler) continue;
        if (!class_addMethod(c, @selector(setValueChangedHandler:), (IMP)ms_setValueChangedHandler, method_getTypeEncoding(m))) method_setImplementation(m, (IMP)ms_setValueChangedHandler);
        g_origSetVCH[i] = old; g_vchHooked[i] = c;
        MSLogf(@"touch pad: watching gamepad handlers on %@", NSStringFromClass(c));
    }
}
/* run the game's handlers for one element of the virtual pad right away (touch handlers run on the main thread, where
   GameController would deliver them too). It used to wait 30 ms + a run-loop turn to avoid doubles: that was the stick lag.
   If GameController also calls them for the snapshot, the game just sees the same value twice. */
static void MSPadRun(GCControllerElement *x) {
    id h; @synchronized (g_padHandlers) { h = [g_padHandlers objectForKey:x]; } if (!h) return;
    if ([x isKindOfClass:GCControllerButtonInput.class]) { GCControllerButtonInput *b = (id)x; ((void (^)(id, float, BOOL))h)(b, b.value, b.isPressed); }
    else if ([x isKindOfClass:GCControllerDirectionPad.class]) { GCControllerDirectionPad *d = (id)x; ((void (^)(id, float, float))h)(d, d.xAxis.value, d.yAxis.value); }
    else if ([x isKindOfClass:GCControllerAxisInput.class]) { GCControllerAxisInput *a = (id)x; ((void (^)(id, float))h)(a, a.value); }
}
static void MSPadNotify(GCControllerElement *el) {
    if (!el || !g_padHandlers) return;
    if (!MSOnGameThread()) { MSGameAsync(^{ MSPadNotify(el); }); return; }
    MSPadRun(el);
    if ([el isKindOfClass:GCControllerDirectionPad.class]) { MSPadRun(((GCControllerDirectionPad *)el).xAxis); MSPadRun(((GCControllerDirectionPad *)el).yAxis); }
    for (GCControllerElement *c = el.collection; c; c = c.collection) MSPadRun(c);
    id gh; @synchronized (g_padHandlers) { gh = [g_padHandlers objectForKey:g_pad]; }
    if (gh) ((void (^)(id, id))gh)(g_pad, el);
}
static NSMutableOrderedSet *g_vpadDirty;                    /* on-screen sticks changed this frame (main thread) */
static void MSPadFlushVpad(void) {
    if (!g_vpadDirty.count) return;
    NSArray *d = g_vpadDirty.array; [g_vpadDirty removeAllObjects];
    for (GCControllerElement *el in d) MSPadNotify(el);
}
static void MSPadMirrorGeneric(void); static void MSFIReport(void);
static _Atomic long long g_vbNil, g_vbPress, g_vbNoHandler;
static void MSPadFlushCoalesced(void) {
    MSPadMirrorGeneric(); MSFIReport();
    MSPadFlushVpad(); MSPadFlushReal();
    static double rep; double now = CACurrentMediaTime();
    if (now - rep < 30) return;
    long long gb = g_gcSent[0], gt = g_gcSent[1], gs = g_gcSent[2], ga = g_gcArrived;
    if (rep > 0 && (g_coIn || g_coOut || gb || gt || gs || ga))
        MSLogf(@"controller: in 30 s %lld callbacks from GameController; on the game thread %lld button, %lld trigger, %lld stick reports; %lld stick/trigger reports reached the game thread, %lld values handed to the game (%lld found by the per-frame read), %lu analog inputs watched",
               ga, gb, gt, gs, g_coIn, g_coOut, g_coPolled, (unsigned long)g_coAll.count);
    if (rep > 0 && (g_vbPress || g_vbNil || g_vbGameRan))
        MSLogf(@"touch pad: in 30 s %lld on-screen button presses handed to the game (%lld with no game handler), %lld touches on a button with no element; GameController ran the game's button handlers %lld times (pressed)",
               (long long)g_vbPress, (long long)g_vbNoHandler, (long long)g_vbNil, (long long)g_vbGameRan);
    g_vbPress = g_vbNoHandler = g_vbNil = 0; g_vbGameRan = 0;
    rep = now; g_coIn = g_coOut = g_coPolled = 0; g_gcSent[0] = g_gcSent[1] = g_gcSent[2] = 0; g_gcArrived = 0;
}
static NSMapTable *g_vbPressPoll;                           /* on-screen button -> poll it was pressed in */
/* on-screen buttons, counted for the 30 s controller line (tester: sticks fine, buttons did nothing) */
static void MSPadButtonTrace(GCControllerButtonInput *b, float v) {          /* game thread */
    if (v > 0) g_vbPress++;
    if (v <= 0) return;
    id h, gh; @synchronized (g_padHandlers) { h = [g_padHandlers objectForKey:b]; gh = [g_padHandlers objectForKey:g_pad]; }
    if (!h && !gh) g_vbNoHandler++;
}
static void MSPadSetButton(GCControllerButtonInput *b, float v) {
    if (!b) { if (v > 0) g_vbNil++; return; }
    if (!MSOnGameThread()) { MSGameAsync(^{ MSPadSetButton(b, v); }); return; }    /* touches: main thread -> the game's */
    MSPadButtonTrace(b, v);
    if (!g_vbPressPoll) g_vbPressPoll = [NSMapTable weakToStrongObjectsMapTable];
    if (v == 0 && [[g_vbPressPoll objectForKey:b] longLongValue] == g_pollNo && g_pollNo) {   /* a tap within one frame */
        MSPadHoldRelease(^{ if (b.value != 0 && [[g_vbPressPoll objectForKey:b] longLongValue] < g_pollNo) { [b setValue:0]; MSPadFlushVpad(); MSPadNotify(b); } });
        return;
    }
    if (b.value == v) return;
    if (v > 0) [g_vbPressPoll setObject:@(g_pollNo) forKey:b];
    [b setValue:v]; MSPadFlushVpad(); MSPadNotify(b);
}
static void MSPadSetStick(GCControllerDirectionPad *d, float x, float y) {
    if (!d) return;
    if (!MSOnGameThread()) { MSGameAsync(^{ MSPadSetStick(d, x, y); }); return; }
    float ox = d.xAxis.value, oy = d.yAxis.value; [d setValueForXAxis:x yAxis:y];
    if (ox == x && oy == y) return;
    if (d != g_pad.dpad && MSCoalesceOn()) {   /* the newest position, once per frame */
        if (!g_vpadDirty) g_vpadDirty = [NSMutableOrderedSet orderedSet];
        [g_vpadDirty addObject:d]; return;
    }
    MSPadFlushVpad(); MSPadNotify(d);
}
/* once per game frame: finger speed over the last frame -> right stick. Smoothed (the touch samples and the game's frames
   don't line up), with a response curve so slow swipes still turn (the game squares small stick values), and it eases
   back to centre when the finger stops or lifts. LookSpeed scales it (default 1; full deflection at ~650 pt/s). */
/* the start screen's Look sensitivity slider (NSUserDefaults CyPortLookSensitivity, 0.25-4, default 1.5) */
static double MSLookSensitivity(void) {
    double v = [NSUserDefaults.standardUserDefaults doubleForKey:@"CyPortLookSensitivity"];
    return v >= 0.25 && v <= 4 ? v : 1.5;
}
static _Atomic BOOL g_rStickHeld;                     /* a thumb is on the fixed right stick: it owns the camera */
static void MSLookFlushStick(double dt) {
    static float vx, vy; static double full = 0, curve = 0;
    if (!g_pad) return;
    if (g_rStickHeld) { vx = vy = 0; os_unfair_lock_lock(&g_lookLock); g_lookPending = CGPointZero; os_unfair_lock_unlock(&g_lookLock); return; }
    if (!full) { id ls = MSConfig()[@"LookSpeed"]; double sp = ls ? [ls doubleValue] : 1; if (sp <= 0) sp = 1; full = 650 / (sp * MSLookSensitivity());
             MSLogf(@"look sensitivity %.2fx", MSLookSensitivity()); curve = MSCfgD(@"LookCurve", 0.6); }
    if (dt < 1 / 240.0) dt = 1 / 240.0; if (dt > 0.1) dt = 0.1;
    os_unfair_lock_lock(&g_lookLock); CGPoint d = g_lookPending; g_lookPending = CGPointZero; os_unfair_lock_unlock(&g_lookLock);
    BOOL fingerMoving = g_lookFingerAt && CACurrentMediaTime() - g_lookFingerAt < 0.06;
    float rx = d.x / dt / full, ry = -d.y / dt / full;
    /* smoothing in time, not in frames: per-frame factors held the camera back for several frames at 20-30 FPS
       (it kept turning after the finger stopped). Same feel as before at 60 FPS. */
    if (fingerMoving || d.x || d.y) { float keep = (float)exp(-dt / 0.010); vx = vx * keep + rx * (1 - keep); vy = vy * keep + ry * (1 - keep); }
    else { float keep = (float)exp(-dt / 0.016); vx *= keep; vy *= keep; if (fabsf(vx) < 0.03f && fabsf(vy) < 0.03f) vx = vy = 0; }
    float m = hypotf(vx, vy), outx = 0, outy = 0;
    if (m > 0.001f) { float c = powf(fminf(m, 1), curve); outx = vx / m * c; outy = vy / m * c; }
    MSPadSetStick(g_pad.rightThumbstick, outx, outy);
}
static BOOL MSRealControllerConnected(void) {
    NSArray *all = g_origControllers ? ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers)) : GCController.controllers;
    for (GCController *c in all) if (!c.isSnapshot && c.extendedGamepad) return YES;   /* others: bridged, see below */
    return NO;
}
/* Controllers iOS doesn't give a standard gamepad profile (some generic USB / Bluetooth HID pads: physicalInputProfile
   only, no extendedGamepad) - the game only reads extendedGamepads, so it never saw them, and they used to withdraw the
   on-screen pad too. Their buttons and sticks now drive the on-screen controller, once per frame. */
static GCController *MSGenericPad(void) {
    static __weak GCController *pad; static double checked;
    double now = CACurrentMediaTime();
    if (now - checked < 1) return pad;
    checked = now;
    NSArray *all = g_origControllers ? ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers)) : GCController.controllers;
    GCController *found = nil;
    for (GCController *c in all) if (!c.isSnapshot && !c.extendedGamepad && c.physicalInputProfile.buttons.count >= 4) { found = c; break; }
    if (found != pad) {
        if (found) MSLogf(@"controller: %@ (%@) has no standard gamepad profile - its %lu buttons / %lu sticks drive the on-screen controller",
                          found.vendorName, found.productCategory, (unsigned long)found.physicalInputProfile.buttons.count, (unsigned long)found.physicalInputProfile.dpads.count);
        else if (pad) MSLogf(@"controller: generic controller gone");
        pad = found;
    }
    return pad;
}
static void MSPadSetButton(GCControllerButtonInput *b, float v);
static void MSPadSetStick(GCControllerDirectionPad *d, float x, float y);
static void MSPadMirrorGeneric(void) {                       /* game thread, once per event poll */
    if (!g_pad || g_realPad) return;
    GCController *c = MSGenericPad(); if (!c) return;
    GCPhysicalInputProfile *p = c.physicalInputProfile;
    NSDictionary<NSString *, GCControllerButtonInput *> *bs = p.buttons;
    struct { __unsafe_unretained NSString *n; __unsafe_unretained GCControllerButtonInput *to; } map[] = {
        { GCInputButtonA, g_pad.buttonA }, { GCInputButtonB, g_pad.buttonB }, { GCInputButtonX, g_pad.buttonX }, { GCInputButtonY, g_pad.buttonY },
        { GCInputLeftShoulder, g_pad.leftShoulder }, { GCInputRightShoulder, g_pad.rightShoulder },
        { GCInputLeftTrigger, g_pad.leftTrigger }, { GCInputRightTrigger, g_pad.rightTrigger },
        { GCInputLeftThumbstickButton, g_pad.leftThumbstickButton }, { GCInputRightThumbstickButton, g_pad.rightThumbstickButton },
        { GCInputButtonMenu, g_pad.buttonMenu }, { GCInputButtonOptions, g_pad.buttonOptions },
    };
    for (size_t i = 0; i < sizeof map / sizeof *map; i++) {
        GCControllerButtonInput *from = bs[map[i].n]; if (!from || !map[i].to) continue;
        float v = from.value; if (map[i].to.value != v) MSPadSetButton(map[i].to, v);
    }
    NSDictionary<NSString *, GCControllerDirectionPad *> *ds = p.dpads;
    GCControllerDirectionPad *ls = ds[GCInputLeftThumbstick], *rs = ds[GCInputRightThumbstick], *dp = ds[GCInputDirectionPad];
    if (ls) MSPadSetStick(g_pad.leftThumbstick, ls.xAxis.value, ls.yAxis.value);
    if (rs) MSPadSetStick(g_pad.rightThumbstick, rs.xAxis.value, rs.yAxis.value);
    if (dp) MSPadSetStick(g_pad.dpad, dp.xAxis.value, dp.yAxis.value);
}
/* controller only (see MSDispatch): on while a real controller is connected, unless switched off */
static BOOL MSKBMWithController(void) {
    static int on = -1;
    if (on < 0) {
        id v = MSConfig()[@"KeyboardMouseWithController"] ?: MSConfig()[@"TouchWithController"];
        on = [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortKBMWithController", 0) != 0;
    }
    return on;
}
static _Atomic BOOL g_padOnly;                /* updated once per game frame by MSPadOnlyCheck */
static BOOL MSPadOnly(void) { return g_padOnly; }
/* The game keeps its own list of GameController mice (GameApplicationDelegate mouseDidConnect: / mouseDidDisconnect:,
   -> SetToggleMagicMouse). AssistiveTouch's virtual mouse connects and disconnects every few seconds, and each time
   the game re-thought which device was in use. While only the controller counts, mice are kept from the game: their
   connect is held back, and the ones it already knows are reported gone; they come back when the controller leaves. */
static IMP g_gameMouseConn, g_gameMouseDisc; static __weak id g_gameDelegate;
static NSHashTable<GCMouse *> *g_gameMice, *g_heldMice;     /* main thread */
static void ms_gameMouseConn(id self, SEL _cmd, NSNotification *n) {
    GCMouse *m = n.object; g_gameDelegate = self;
    if (![m isKindOfClass:GCMouse.class]) { ((void (*)(id, SEL, id))g_gameMouseConn)(self, _cmd, n); return; }
    if (MSPadOnly()) { [g_heldMice addObject:m]; MSLogf(@"controller only: mouse '%@' kept from the game", m.vendorName ?: @"mouse"); return; }
    [g_gameMice addObject:m]; ((void (*)(id, SEL, id))g_gameMouseConn)(self, _cmd, n);
}
static void ms_gameMouseDisc(id self, SEL _cmd, NSNotification *n) {
    GCMouse *m = n.object; g_gameDelegate = self;
    [g_heldMice removeObject:m];
    if ([m isKindOfClass:GCMouse.class] && ![g_gameMice containsObject:m]) return;     /* the game never got it */
    [g_gameMice removeObject:m]; ((void (*)(id, SEL, id))g_gameMouseDisc)(self, _cmd, n);
}
/* The game's controller connect / disconnect handlers (GameApplicationDelegate controllerDidConnect: 0x1000349b4 ->
   assignControllerToPlayers 0x1000347d0) write into the engine's per-player input table (4 pointers at 0x10853fac0,
   getter 0x102e2b67c) without checking it exists. The engine fills it in a while after applicationDidFinishLaunching,
   so a controller announced - or plugged in - before that crashed at once (store to NULL + 0x30). Such notifications are
   held here and handed over, in order, as soon as the table is there. */
#define MS_PLAYER_INPUTS (MSGame()->playerInputs)
static BOOL MSPlayerInputsReady(void) {
    if (!MS_PLAYER_INPUTS) {                                    /* unknown game program: wait 8 s after launch instead */
        static double t0; double now = CACurrentMediaTime(); if (!t0) t0 = now; return now - t0 > 8;
    }
    void *const *t = (void *const *)(MS_PLAYER_INPUTS + MSExeSlide());
    static double firstAt; static BOOL said;
    int n = 0; for (int i = 0; i < 4; i++) if (t[i]) n++;
    if (n == 4) return YES;
    if (!t[0]) return NO;
    double now = CACurrentMediaTime(); if (!firstAt) firstAt = now;
    if (now - firstAt < 10) return NO;                      /* player 1 there for 10 s, the rest never came: go with it */
    if (!said) { said = YES; MSLogf(@"controller: game has %d of 4 player input slots - handing controllers over anyway", n); }
    return YES;
}
static IMP g_gamePadConn, g_gamePadDisc; static NSMutableArray *g_heldPadNotes;     /* main thread: @[ @(connect), note ] */
static void MSReplayHeldPads(void) {                          /* main thread */
    if (!g_heldPadNotes.count || !MSPlayerInputsReady()) return;
    id d = g_gameDelegate; if (!d) return;
    NSArray *held = [g_heldPadNotes copy]; [g_heldPadNotes removeAllObjects];
    MSLogf(@"controller: game is ready for controllers - handing over %lu held notification(s)", (unsigned long)held.count);
    for (NSArray *h in held) {
        BOOL conn = [h[0] boolValue];
        ((void (*)(id, SEL, id))(conn ? g_gamePadConn : g_gamePadDisc))(d, conn ? @selector(controllerDidConnect:) : @selector(controllerDidDisconnect:), h[1]);
    }
}
static void MSGamePadNote(id self, SEL _cmd, NSNotification *n, BOOL conn) {
    g_gameDelegate = self;
    if (!MSOnGameThread()) {                                   /* the game's handlers expect its own thread */
        MSGameAsync(^{ MSGamePadNote(self, _cmd, n, conn); }); return;
    }
    if (!MSPlayerInputsReady() || g_heldPadNotes.count) {
        [g_heldPadNotes addObject:@[ @(conn), n ]];
        static int k; if (k++ < 6) MSLogf(@"controller: %@ held until the game is ready for controllers", conn ? @"connect" : @"disconnect");
        return;
    }
    ((void (*)(id, SEL, id))(conn ? g_gamePadConn : g_gamePadDisc))(self, _cmd, n);
}
static void ms_gamePadConn(id self, SEL _cmd, NSNotification *n) { MSGamePadNote(self, _cmd, n, YES); }
static void ms_gamePadDisc(id self, SEL _cmd, NSNotification *n) { MSGamePadNote(self, _cmd, n, NO); }
static void MSHookGameMice(id d) {
    Class c = [d class];
    Method pc = class_getInstanceMethod(c, @selector(controllerDidConnect:)), pd = class_getInstanceMethod(c, @selector(controllerDidDisconnect:));
    if (pc && pd && !g_gamePadConn) {
        g_heldPadNotes = [NSMutableArray array]; g_gameDelegate = d;
        g_gamePadConn = method_setImplementation(pc, (IMP)ms_gamePadConn);
        g_gamePadDisc = method_setImplementation(pd, (IMP)ms_gamePadDisc);
    }
    Method mc = class_getInstanceMethod(c, @selector(mouseDidConnect:)), md = class_getInstanceMethod(c, @selector(mouseDidDisconnect:));
    if (!mc || !md || g_gameMouseConn) return;
    g_gameMice = [NSHashTable weakObjectsHashTable]; g_heldMice = [NSHashTable weakObjectsHashTable]; g_gameDelegate = d;
    g_gameMouseConn = method_setImplementation(mc, (IMP)ms_gameMouseConn);
    g_gameMouseDisc = method_setImplementation(md, (IMP)ms_gameMouseDisc);
}
static void MSPadOnlyCheck(void) {                            /* main thread, once per game frame */
    MSReplayHeldPads();
    static double last; double now = CACurrentMediaTime();
    if (now - last < 0.1) return; last = now;
    BOOL on = !MSKBMWithController() && (g_vpad ? g_realPad : MSRealControllerConnected());
    if (on == g_padOnly) return;
    g_padOnly = on;
    id d = g_gameDelegate;
    if (on) {
        if (MS_MOUSE_GATE) *(volatile uint8_t *)(MS_MOUSE_GATE + MSExeSlide()) = 0;   /* the game's "a mouse is in use" gate shut */
        g_leftBy = 0; g_gcmLeft = g_gcmRight = NO; g_modFlags = 0;
        os_unfair_lock_lock(&g_gcmLock); g_gcmPending = CGPointZero; os_unfair_lock_unlock(&g_gcmLock);
        os_unfair_lock_lock(&g_lookLock); g_lookPending = CGPointZero; os_unfair_lock_unlock(&g_lookLock);
        for (GCMouse *m in g_gameMice.allObjects) {
            [g_gameMice removeObject:m]; [g_heldMice addObject:m];
            if (d) ((void (*)(id, SEL, id))g_gameMouseDisc)(d, @selector(mouseDidDisconnect:), [NSNotification notificationWithName:GCMouseDidDisconnectNotification object:m]);
        }
        MSLogf(@"controller only: a controller is connected - touch, mouse and keyboard are kept from the game");
    } else {
        NSArray *present = GCMouse.mice;
        for (GCMouse *m in g_heldMice.allObjects) {
            [g_heldMice removeObject:m];
            if (d && [present containsObject:m]) { [g_gameMice addObject:m]; ((void (*)(id, SEL, id))g_gameMouseConn)(d, @selector(mouseDidConnect:), [NSNotification notificationWithName:GCMouseDidConnectNotification object:m]); }
        }
        MSLogf(@"controller only: off (%@) - touch, mouse and keyboard reach the game again", MSKBMWithController() ? @"switched off" : @"no controller");
    }
}
/* A controller that was already connected when the game started is only picked up once the game is told about it
   (it hooks up controllers from connect notifications). That used to wait for 60 frames + 2 s (the tester's "START
   takes a long time"); now it happens right after the game registered for those notifications. The later check in
   MSTouchPadCreate stays as a fallback. */
static void MSAnnounceEarlyPads(void) {
    if (g_realHandlerSeen) return;
    NSArray *all = g_origControllers ? ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers)) : GCController.controllers;
    for (GCController *c in all) if (!c.isSnapshot && c.extendedGamepad) {
        g_realGP = c.extendedGamepad;
        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:c];
        MSLogf(@"controller: told the game about %@ at start (it was connected before the game started)", c.vendorName);
    }
}
typedef enum { MSCtlButton, MSCtlToggle, MSCtlEdit, MSCtlTool, MSCtlKeyboard, MSCtlOverlay /* "CET": opens CET's overlay */ } MSCtlKind;   /* Edit: ✎ opens the layout editor; Tool: − + ↺ ✓ in it */
typedef enum { MSPadModeFoot = 0, MSPadModeGun = 1, MSPadModeCar = 2, MSPadModeCarCombat = 3 /* driver combat: weapon out behind the wheel */ } MSPadMode;
static _Atomic int g_autoPadMode = MSPadModeFoot;
static _Atomic int g_statePollBusy = 0;

/* Read-only REDengine 4 player state query (runs on the game thread via MSGameAsync):
   detects whether V is currently driving a vehicle (vehicleBaseObject) or holding a weapon (AttachmentSlots.WeaponRight). */
typedef struct { void *instance; void *refCount; } MSRedHandle;
static inline BOOL MSValidPtr(void *p) { return (uintptr_t)p > 0x100000000ULL && ((uintptr_t)p & 3) == 0; }
static BOOL MSRedIsA(void *obj, void *wantClass) {
    if (!MSValidPtr(obj) || !MSValidPtr(wantClass)) return NO;
    void **vt = *(void ***)obj; if (!MSValidPtr(vt) || !MSValidPtr(vt[0])) return NO;
    void *cls = ((void *(*)(void *))vt[0])(obj); /* ISerializable::GetNativeType (vtable slot 0) */
    for (int depth = 0; MSValidPtr(cls) && depth < 20; depth++) {
        if (cls == wantClass) return YES;
        cls = *(void **)((uint8_t *)cls + 0x10); /* CClass::parent */
    }
    return NO;
}
static void MSPollPlayerState(void) {
    const MSGameAddrs *g = MSGame();
    if (!g || !g->gameEngine || g_frames < 120) { g_statePollBusy = 0; return; }
    intptr_t slide = MSExeSlide();
    void *engine = *(void *volatile *)(g->gameEngine + slide);
    if (!MSValidPtr(engine)) { g_statePollBusy = 0; return; }
    int32_t engineState = *(int32_t *)((uint8_t *)engine + 0x128); /* CBaseEngine::engineState (3 = Running) */
    if (engineState != 3) { g_statePollBusy = 0; return; }
    void *fw = *(void **)((uint8_t *)engine + g->frameworkOff);
    if (!MSValidPtr(fw)) { g_statePollBusy = 0; return; }
    void *gi = *(void **)((uint8_t *)fw + 0x10); /* CGameFramework::gameInstance */
    if (!MSValidPtr(gi)) { g_statePollBusy = 0; return; }
    void **giVt = *(void ***)gi;
    if (!MSValidPtr(giVt) || !MSValidPtr(giVt[2])) { g_statePollBusy = 0; return; }
    void *(*giGetSystem)(void *, void *) = (void *(*)(void *, void *))giVt[2]; /* GameInstance::GetSystem (+0x10) */

    void *ps = giGetSystem(gi, (void *)(g->playerSysCls + slide));
    if (!MSValidPtr(ps)) { g_statePollBusy = 0; return; }

    MSRedHandle mainH = *(MSRedHandle *)((uint8_t *)ps + g->psMainOff);
    void *mainPlayer = mainH.instance;

    int mode = MSPadModeFoot;
    if (MSValidPtr(mainPlayer)) {
        /* 1. MountingFacility: is V on a vehicle seat? Same call the game's GetMountingInfoSingleWithObjects native
           makes (wrapper read in all 3 versions): vtable +0x1c8 (this, &child, &parent, &slotName, &outInfos), out is a
           DynArray<MountingInfo> {entries, u32 capacity, u32 size}; empty, its entries word holds its allocator, a
           stateless object = a vtable pointer, also stored after the entries once grown; vtable +0x20 frees. */
        BOOL inCar = NO;
        void *mf = g->mountArrAlloc ? giGetSystem(gi, (void *)(g->mountFacCls + slide)) : NULL;
        void **mfVt = MSValidPtr(mf) ? *(void ***)mf : NULL;
        if (MSValidPtr(mfVt) && MSValidPtr(mfVt[0x1c8 / 8])) {
            struct { void *entries; uint32_t capacity, size; } infos = { (void *)(g->mountArrAlloc + slide), 0, 0 };
            MSRedHandle child = mainH, parent = { NULL, NULL }; uint64_t slotName = 0;   /* CName None: any slot */
            ((void (*)(void *, MSRedHandle *, MSRedHandle *, uint64_t *, void *))mfVt[0x1c8 / 8])(mf, &child, &parent, &slotName, &infos);
            if (infos.size && MSValidPtr(infos.entries)) {
                uint64_t *info = infos.entries;                              /* childId, parentId, slotId.id (CName) */
                static uint64_t passenger[3];
                if (!passenger[0]) {                                         /* CName = FNV-1a 64 of the name */
                    const char *names[3] = { "seat_front_right", "seat_back_left", "seat_back_right" };
                    for (int i = 0; i < 3; i++) { uint64_t h = 0xcbf29ce484222325ULL; for (const char *c = names[i]; *c; c++) h = (h ^ (uint8_t)*c) * 0x100000001b3ULL; passenger[i] = h; }
                }
                BOOL passengerSeat = info[2] == passenger[0] || info[2] == passenger[1] || info[2] == passenger[2];
                inCar = info[1] != 0 && !passengerSeat;                      /* a passenger can shoot: weapon check below */
                static uint64_t saidSlot; if (info[1] && info[2] != saidSlot) { saidSlot = info[2]; MSLogf(@"touch controls: mounted, slot 0x%llx%@", (unsigned long long)info[2], passengerSeat ? @" (passenger)" : @""); }
            }
            if (infos.capacity && MSValidPtr(infos.entries)) {
                void *alloc = *(void **)((uint8_t *)infos.entries + ((infos.capacity * 0x18 + 7) & ~7ULL));
                if (MSValidPtr(alloc)) {
                    struct { void *p; uint64_t n; } blk = { infos.entries, 0 };
                    ((void (*)(void **, void *))(*(void ***)&alloc)[0x20 / 8])(&alloc, &blk);
                }
            }
        }
        if (inCar) mode = MSPadModeCar;
        {   /* 2. Check TransactionSystem: does V have a weapon equipped in AttachmentSlots.WeaponRight? */
            void *ts = giGetSystem(gi, (void *)(g->transSysCls + slide));
            if (MSValidPtr(ts)) {
                void **tsVt = *(void ***)ts;
                if (MSValidPtr(tsVt)) {
                    void (*getItem)(void *, void *, uint64_t, MSRedHandle *) =
                        *(void (**)(void *, void *, uint64_t, MSRedHandle *))((uint8_t *)tsVt + g->getItemInSlotVOff);
                    if (MSValidPtr((void *)getItem)) {
                        MSRedHandle h = { NULL, NULL };
                        /* TweakDBID("AttachmentSlots.WeaponRight") = crc32 | (27 << 32) */
                        getItem(ts, mainPlayer, 0x0000001b7d8a3487ULL, &h);
                        /* a gun, not fists / a blade / cyberware arms (also weapon objects in WeaponRight): only a ranged
                           weapon has a current ranged attack (WeaponObject::GetCurrentRangedAttack = handle at +0x410 in
                           2.31a, 2.5 and 2.51); LT is block with the others, so no Auto-ADS there */
                        if (MSValidPtr(h.instance) && MSRedIsA(h.instance, (void *)(g->weaponCls + slide))) {
                            BOOL ranged = MSValidPtr(*(void **)((uint8_t *)h.instance + 0x410));
                            static int saidRanged = -1; if (saidRanged != ranged) { saidRanged = ranged; MSLogf(@"touch controls: weapon in hand, %@", ranged ? @"ranged" : @"melee / fists"); }
                            if (inCar) mode = MSPadModeCarCombat;            /* driver combat (gun or blade): RB attacks */
                            else if (ranged) mode = MSPadModeGun;
                        }
                        if (MSValidPtr(h.refCount)) __atomic_fetch_sub((uint32_t *)h.refCount, 1, __ATOMIC_ACQ_REL);
                    }
                }
            }
        }
    }
    int prev = atomic_exchange(&g_autoPadMode, mode);
    if (prev != mode) MSLogf(@"touch controls: auto mode -> %@", mode == MSPadModeCarCombat ? @"CAR COMBAT" : mode == MSPadModeCar ? @"CAR" : mode == MSPadModeGun ? @"WEAPON" : @"ON-FOOT");
    g_statePollBusy = 0;
}

@interface MSCtl : NSObject
@property MSCtlKind kind; @property CGPoint center; @property CGFloat r; @property(copy) NSString *label;
@property(weak) GCControllerButtonInput *button; @property int dpadX, dpadY; @property NSInteger key;
@property(strong) CAShapeLayer *shape; @property(strong) CAShapeLayer *accent; @property(strong) CALayer *icon;
@property CGFloat renderedR; @property int renderedState;
@property(weak) UITouch *touch;
@end
@implementation MSCtl @end

/* Cyberpunk 2077 HUD styling & bespoke vector icons for on-screen controls */
static UIColor *MSCyberAccent(NSString *l, MSCtlKind kind, int mode) {
    if (kind == MSCtlTool || kind == MSCtlToggle) return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1]; /* #FCEE0A */
    if (mode == MSPadModeCarCombat) {
        if ([l isEqual:@"RB"] || [l isEqual:@"LT"] || [l isEqual:@"A"] || [l isEqual:@"CET"]) return [UIColor colorWithRed:1.0 green:0.16 blue:0.29 alpha:1];
        if ([l isEqual:@"RT"] || [l isEqual:@"LB"] || [l isEqual:@"X"] || [l isEqual:@"⧉"] || [l isEqual:@"≡"]) return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1];
        return [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:1];
    }
    if (mode == MSPadModeCar) {
        if ([l isEqual:@"RT"] || [l isEqual:@"▲"] || [l isEqual:@"L3"] || [l isEqual:@"B"] || [l isEqual:@"Y"] || [l isEqual:@"⧉"] || [l isEqual:@"≡"])
            return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1];
        if ([l isEqual:@"LT"] || [l isEqual:@"A"] || [l isEqual:@"RB"] || [l isEqual:@"CET"])
            return [UIColor colorWithRed:1.0 green:0.16 blue:0.29 alpha:1];
        return [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:1];
    }
    if ([l isEqual:@"RT"] || [l isEqual:@"RB"] || [l isEqual:@"B"] || [l isEqual:@"R3"] || [l isEqual:@"CET"])
        return [UIColor colorWithRed:1.0 green:0.16 blue:0.29 alpha:1];                                            /* #FF2A4B */
    if ([l isEqual:@"A"] || [l isEqual:@"Y"] || [l isEqual:@"⧉"] || [l isEqual:@"≡"])
        return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1];                                          /* #FCEE0A */
    return [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:1];                                                /* #00F0FF */
}
static UIColor *MSCyberSlashColor(UIColor *accent) {
    CGFloat r = 0, g = 0, b = 0, a = 0; [accent getRed:&r green:&g blue:&b alpha:&a];
    if (r > 0.8 && g > 0.8) return [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:0.95]; /* yellow btn -> cyan slash */
    return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:0.95];                       /* cyan/red btn -> yellow slash */
}
/* Asymmetric chamfered Cyberpunk HUD frame inscribed inside radius r */
static UIBezierPath *MSCyberFramePath(CGPoint c, CGFloat r) {
    CGFloat s = r * 0.94, big = s * 0.44, sm = s * 0.22;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(c.x - s + sm,  c.y - s)];
    [p addLineToPoint:CGPointMake(c.x + s - big, c.y - s)];
    [p addLineToPoint:CGPointMake(c.x + s,       c.y - s + big)];
    [p addLineToPoint:CGPointMake(c.x + s,       c.y + s - sm)];
    [p addLineToPoint:CGPointMake(c.x + s - sm,  c.y + s)];
    [p addLineToPoint:CGPointMake(c.x - s + big, c.y + s)];
    [p addLineToPoint:CGPointMake(c.x - s,       c.y + s - big)];
    [p addLineToPoint:CGPointMake(c.x - s,       c.y - s + sm)];
    [p closePath];
    return p;
}
/* Inner neon corner ticks + chamfer highlight accent */
static UIBezierPath *MSCyberAccentPath(CGPoint c, CGFloat r) {
    CGFloat s = r * 0.78, tick = fmax(3.0, r * 0.22), big = s * 0.44;
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(c.x - s, c.y - s + tick)];
    [p addLineToPoint:CGPointMake(c.x - s, c.y - s)];
    [p addLineToPoint:CGPointMake(c.x - s + tick, c.y - s)];
    [p moveToPoint:CGPointMake(c.x + s - tick, c.y + s)];
    [p addLineToPoint:CGPointMake(c.x + s, c.y + s)];
    [p addLineToPoint:CGPointMake(c.x + s, c.y + s - tick)];
    [p moveToPoint:CGPointMake(c.x + s - big, c.y - s)];
    [p addLineToPoint:CGPointMake(c.x + s, c.y - s + big)];
    return p;
}
/* Custom vector game-HUD glyphs (drawn in normalized [-1, 1] box around center pt with half-size s) */
static BOOL MSCyberDrawCustomGlyph(CGContextRef cg, NSString *name, CGPoint pt, CGFloat s, UIColor *fg, UIColor *accent) {
    if (![name hasPrefix:@"@"]) return NO;
    CGFloat (^X)(CGFloat) = ^CGFloat(CGFloat v) { return pt.x + v * s; };
    CGFloat (^Y)(CGFloat) = ^CGFloat(CGFloat v) { return pt.y + v * s; };
    CGFloat lw = fmax(1.2, s * 0.16);
    CGContextSaveGState(cg);
    CGContextSetFillColorWithColor(cg, fg.CGColor);
    CGContextSetStrokeColorWithColor(cg, fg.CGColor);
    CGContextSetLineWidth(cg, lw);
    CGContextSetLineCap(cg, kCGLineCapRound);
    CGContextSetLineJoin(cg, kCGLineJoinRound);

    if ([name isEqual:@"@shoot"]) {
        /* Pistol silhouette + 3 muzzle flash rays */
        UIBezierPath *p = [UIBezierPath bezierPath];
        [p moveToPoint:CGPointMake(X(-0.90), Y(-0.34))];
        [p addLineToPoint:CGPointMake(X(0.42), Y(-0.34))];
        [p addLineToPoint:CGPointMake(X(0.42), Y(-0.02))];
        [p addLineToPoint:CGPointMake(X(-0.22), Y(-0.02))];
        [p addLineToPoint:CGPointMake(X(-0.36), Y(0.68))];
        [p addLineToPoint:CGPointMake(X(-0.76), Y(0.68))];
        [p addLineToPoint:CGPointMake(X(-0.62), Y(0.02))];
        [p addLineToPoint:CGPointMake(X(-0.90), Y(0.02))];
        [p closePath];
        [p fill];
        /* trigger guard */
        UIBezierPath *tg = [UIBezierPath bezierPath];
        [tg moveToPoint:CGPointMake(X(-0.28), Y(0.00))];
        [tg addLineToPoint:CGPointMake(X(-0.06), Y(0.00))];
        [tg addLineToPoint:CGPointMake(X(-0.10), Y(0.26))];
        [tg addLineToPoint:CGPointMake(X(-0.32), Y(0.26))];
        tg.lineWidth = fmax(1.0, s * 0.11); [tg stroke];
        /* bright muzzle flash rays */
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.2, s * 0.14));
        CGContextMoveToPoint(cg, X(0.56), Y(-0.18)); CGContextAddLineToPoint(cg, X(0.96), Y(-0.18));
        CGContextMoveToPoint(cg, X(0.54), Y(-0.36)); CGContextAddLineToPoint(cg, X(0.86), Y(-0.62));
        CGContextMoveToPoint(cg, X(0.54), Y(0.00));  CGContextAddLineToPoint(cg, X(0.86), Y(0.26));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@aim"]) {
        /* Sniper / optic scope reticle */
        CGFloat rr = s * 0.68;
        CGContextStrokeEllipseInRect(cg, CGRectMake(pt.x - rr, pt.y - rr, 2 * rr, 2 * rr));
        CGContextMoveToPoint(cg, X(0), Y(-0.96)); CGContextAddLineToPoint(cg, X(0), Y(-0.36));
        CGContextMoveToPoint(cg, X(0), Y(0.36));  CGContextAddLineToPoint(cg, X(0), Y(0.96));
        CGContextMoveToPoint(cg, X(-0.96), Y(0)); CGContextAddLineToPoint(cg, X(-0.36), Y(0));
        CGContextMoveToPoint(cg, X(0.36), Y(0));  CGContextAddLineToPoint(cg, X(0.96), Y(0));
        CGContextStrokePath(cg);
        CGContextSetFillColorWithColor(cg, accent.CGColor);
        CGFloat dr = fmax(1.6, s * 0.16);
        CGContextFillEllipseInRect(cg, CGRectMake(pt.x - dr, pt.y - dr, 2 * dr, 2 * dr));
    } else if ([name isEqual:@"@grenade"]) {
        /* Fragmentation grenade body + neck + lever + pull-ring */
        UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.46), Y(-0.32), s * 0.92, s * 1.18) cornerRadius:s * 0.38];
        [body fill];
        /* neck & fuse */
        CGContextFillRect(cg, CGRectMake(X(-0.20), Y(-0.66), s * 0.40, s * 0.36));
        CGContextFillRect(cg, CGRectMake(X(-0.30), Y(-0.78), s * 0.60, s * 0.16));
        /* lever on right */
        UIBezierPath *lev = [UIBezierPath bezierPath];
        [lev moveToPoint:CGPointMake(X(0.28), Y(-0.72))];
        [lev addLineToPoint:CGPointMake(X(0.62), Y(-0.56))];
        [lev addLineToPoint:CGPointMake(X(0.70), Y(0.26))];
        lev.lineWidth = fmax(1.2, s * 0.15); [lev stroke];
        /* pull-ring on left */
        CGFloat pr = s * 0.22;
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextStrokeEllipseInRect(cg, CGRectMake(X(-0.66) - pr, Y(-0.64) - pr, 2 * pr, 2 * pr));
        /* horizontal segment cuts */
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithWhite:0 alpha:0.65].CGColor);
        CGContextSetLineWidth(cg, fmax(0.9, s * 0.09));
        CGContextMoveToPoint(cg, X(-0.44), Y(0.08)); CGContextAddLineToPoint(cg, X(0.44), Y(0.08));
        CGContextMoveToPoint(cg, X(-0.42), Y(0.42)); CGContextAddLineToPoint(cg, X(0.42), Y(0.42));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@scan"]) {
        /* Kiroshi cybernetic eye inside corner brackets */
        CGFloat br = 0.88, tk = 0.42;
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.1, s * 0.13));
        CGContextMoveToPoint(cg, X(-br), Y(-br + tk)); CGContextAddLineToPoint(cg, X(-br), Y(-br)); CGContextAddLineToPoint(cg, X(-br + tk), Y(-br));
        CGContextMoveToPoint(cg, X(br - tk), Y(-br));  CGContextAddLineToPoint(cg, X(br), Y(-br));  CGContextAddLineToPoint(cg, X(br), Y(-br + tk));
        CGContextMoveToPoint(cg, X(-br), Y(br - tk));  CGContextAddLineToPoint(cg, X(-br), Y(br));  CGContextAddLineToPoint(cg, X(-br + tk), Y(br));
        CGContextMoveToPoint(cg, X(br - tk), Y(br));   CGContextAddLineToPoint(cg, X(br), Y(br));   CGContextAddLineToPoint(cg, X(br), Y(br - tk));
        CGContextStrokePath(cg);
        /* eye contour */
        CGContextSetStrokeColorWithColor(cg, fg.CGColor);
        CGContextSetLineWidth(cg, fmax(1.2, s * 0.14));
        UIBezierPath *eye = [UIBezierPath bezierPath];
        [eye moveToPoint:CGPointMake(X(-0.66), Y(0))];
        [eye addQuadCurveToPoint:CGPointMake(X(0.66), Y(0)) controlPoint:CGPointMake(X(0), Y(-0.62))];
        [eye addQuadCurveToPoint:CGPointMake(X(-0.66), Y(0)) controlPoint:CGPointMake(X(0), Y(0.62))];
        [eye stroke];
        CGFloat ir = s * 0.24;
        CGContextFillEllipseInRect(cg, CGRectMake(pt.x - ir, pt.y - ir, 2 * ir, 2 * ir));
    } else if ([name isEqual:@"@jump"]) {
        /* Dynamic jumping figure over ground line */
        CGFloat hr = s * 0.21;
        CGContextFillEllipseInRect(cg, CGRectMake(X(0.06) - hr, Y(-0.72) - hr, 2 * hr, 2 * hr));
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.20));
        /* torso + raised arms */
        CGContextMoveToPoint(cg, X(0.04), Y(-0.42)); CGContextAddLineToPoint(cg, X(-0.08), Y(0.12));
        CGContextMoveToPoint(cg, X(-0.46), Y(-0.52)); CGContextAddLineToPoint(cg, X(0.00), Y(-0.28)); CGContextAddLineToPoint(cg, X(0.50), Y(-0.66));
        /* bent leaping legs */
        CGContextMoveToPoint(cg, X(-0.08), Y(0.12)); CGContextAddLineToPoint(cg, X(-0.48), Y(0.30)); CGContextAddLineToPoint(cg, X(-0.26), Y(0.62));
        CGContextMoveToPoint(cg, X(-0.08), Y(0.12)); CGContextAddLineToPoint(cg, X(0.32), Y(0.24));  CGContextAddLineToPoint(cg, X(0.18), Y(0.56));
        CGContextStrokePath(cg);
        /* ground line */
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.1, s * 0.13));
        CGContextMoveToPoint(cg, X(-0.74), Y(0.84)); CGContextAddLineToPoint(cg, X(0.74), Y(0.84));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@crouch"]) {
        /* Low crouching / kneeling figure */
        CGFloat hr = s * 0.22;
        CGContextFillEllipseInRect(cg, CGRectMake(X(0.16) - hr, Y(-0.36) - hr, 2 * hr, 2 * hr));
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.20));
        /* hunched torso */
        CGContextMoveToPoint(cg, X(0.08), Y(-0.06)); CGContextAddLineToPoint(cg, X(-0.26), Y(0.28));
        /* forward arm */
        CGContextMoveToPoint(cg, X(0.04), Y(-0.02)); CGContextAddLineToPoint(cg, X(0.46), Y(0.16));
        /* crouched legs */
        CGContextMoveToPoint(cg, X(-0.26), Y(0.28)); CGContextAddLineToPoint(cg, X(0.22), Y(0.38)); CGContextAddLineToPoint(cg, X(0.18), Y(0.74));
        CGContextMoveToPoint(cg, X(-0.26), Y(0.28)); CGContextAddLineToPoint(cg, X(-0.48), Y(0.72));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.1, s * 0.13));
        CGContextMoveToPoint(cg, X(-0.74), Y(0.84)); CGContextAddLineToPoint(cg, X(0.74), Y(0.84));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@dash"]) {
        /* Double speed chevron >> with motion lines */
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.20));
        CGContextMoveToPoint(cg, X(-0.10), Y(-0.56)); CGContextAddLineToPoint(cg, X(0.38), Y(0)); CGContextAddLineToPoint(cg, X(-0.10), Y(0.56));
        CGContextMoveToPoint(cg, X(0.34), Y(-0.56));  CGContextAddLineToPoint(cg, X(0.82), Y(0)); CGContextAddLineToPoint(cg, X(0.34), Y(0.56));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.1, s * 0.14));
        CGContextMoveToPoint(cg, X(-0.84), Y(-0.34)); CGContextAddLineToPoint(cg, X(-0.28), Y(-0.34));
        CGContextMoveToPoint(cg, X(-0.92), Y(0.00));  CGContextAddLineToPoint(cg, X(-0.16), Y(0.00));
        CGContextMoveToPoint(cg, X(-0.84), Y(0.34));  CGContextAddLineToPoint(cg, X(-0.28), Y(0.34));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@reload"]) {
        /* Bullet inside circular reload arrow */
        CGFloat rr = s * 0.72;
        CGContextAddArc(cg, pt.x, pt.y, rr, -M_PI * 0.85, M_PI * 0.65, 0);
        CGContextStrokePath(cg);
        /* arrowhead at top-right */
        CGContextMoveToPoint(cg, X(0.28), Y(-0.84)); CGContextAddLineToPoint(cg, X(0.68), Y(-0.46)); CGContextAddLineToPoint(cg, X(0.20), Y(-0.44));
        CGContextStrokePath(cg);
        /* bullet in center */
        CGContextSetFillColorWithColor(cg, accent.CGColor);
        UIBezierPath *b = [UIBezierPath bezierPath];
        [b moveToPoint:CGPointMake(X(0), Y(-0.42))];
        [b addLineToPoint:CGPointMake(X(0.18), Y(-0.12))];
        [b addLineToPoint:CGPointMake(X(0.18), Y(0.38))];
        [b addLineToPoint:CGPointMake(X(-0.18), Y(0.38))];
        [b addLineToPoint:CGPointMake(X(-0.18), Y(-0.12))];
        [b closePath]; [b fill];
    } else if ([name isEqual:@"@interact"]) {
        /* Grabbing / interact hand + glowing target ring */
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGFloat tr = s * 0.30;
        CGContextStrokeEllipseInRect(cg, CGRectMake(X(-0.12) - tr, Y(-0.56) - tr, 2 * tr, 2 * tr));
        CGContextSetFillColorWithColor(cg, fg.CGColor);
        /* index finger pointing up + palm */
        UIBezierPath *h = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.24), Y(-0.56), s * 0.24, s * 0.72) cornerRadius:s * 0.12];
        [h fill];
        UIBezierPath *palm = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.42), Y(-0.02), s * 0.84, s * 0.76) cornerRadius:s * 0.24];
        [palm fill];
    } else if ([name isEqual:@"@swapgun"]) {
        /* Compact pistol + opposing swap arrows */
        UIBezierPath *p = [UIBezierPath bezierPath];
        [p moveToPoint:CGPointMake(X(-0.62), Y(-0.14))];
        [p addLineToPoint:CGPointMake(X(0.56), Y(-0.14))];
        [p addLineToPoint:CGPointMake(X(0.56), Y(0.12))];
        [p addLineToPoint:CGPointMake(X(-0.08), Y(0.12))];
        [p addLineToPoint:CGPointMake(X(-0.20), Y(0.56))];
        [p addLineToPoint:CGPointMake(X(-0.52), Y(0.56))];
        [p addLineToPoint:CGPointMake(X(-0.40), Y(0.12))];
        [p addLineToPoint:CGPointMake(X(-0.62), Y(0.12))];
        [p closePath]; [p fill];
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.2, s * 0.14));
        /* top arrow right */
        CGContextMoveToPoint(cg, X(-0.56), Y(-0.56)); CGContextAddLineToPoint(cg, X(0.56), Y(-0.56));
        CGContextMoveToPoint(cg, X(0.32), Y(-0.78));  CGContextAddLineToPoint(cg, X(0.58), Y(-0.56)); CGContextAddLineToPoint(cg, X(0.32), Y(-0.34));
        /* bottom arrow left */
        CGContextMoveToPoint(cg, X(0.56), Y(0.76));  CGContextAddLineToPoint(cg, X(-0.26), Y(0.76));
        CGContextMoveToPoint(cg, X(-0.04), Y(0.56)); CGContextAddLineToPoint(cg, X(-0.28), Y(0.76)); CGContextAddLineToPoint(cg, X(-0.04), Y(0.94));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@melee"]) {
        /* Diagonal cyber-katana / combat blade */
        UIBezierPath *blade = [UIBezierPath bezierPath];
        [blade moveToPoint:CGPointMake(X(0.84), Y(-0.84))];
        [blade addLineToPoint:CGPointMake(X(0.52), Y(-0.76))];
        [blade addLineToPoint:CGPointMake(X(-0.36), Y(0.12))];
        [blade addLineToPoint:CGPointMake(X(-0.12), Y(0.36))];
        [blade addLineToPoint:CGPointMake(X(0.76), Y(-0.52))];
        [blade closePath]; [blade fill];
        /* crossguard + hilt */
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.20));
        CGContextMoveToPoint(cg, X(-0.52), Y(-0.04)); CGContextAddLineToPoint(cg, X(0.04), Y(0.52));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, fg.CGColor);
        CGContextSetLineWidth(cg, fmax(1.8, s * 0.24));
        CGContextMoveToPoint(cg, X(-0.28), Y(0.28)); CGContextAddLineToPoint(cg, X(-0.76), Y(0.76));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@tag"]) {
        /* Cyberpunk enemy tag chevron V + center dot */
        UIBezierPath *tri = [UIBezierPath bezierPath];
        [tri moveToPoint:CGPointMake(X(-0.68), Y(-0.48))];
        [tri addLineToPoint:CGPointMake(X(0.68), Y(-0.48))];
        [tri addLineToPoint:CGPointMake(X(0), Y(0.74))];
        [tri closePath];
        tri.lineWidth = lw; [tri stroke];
        CGContextSetFillColorWithColor(cg, accent.CGColor);
        CGFloat dr = fmax(1.6, s * 0.20);
        CGContextFillEllipseInRect(cg, CGRectMake(X(0) - dr, Y(-0.08) - dr, 2 * dr, 2 * dr));
    } else if ([name isEqual:@"@heal"]) {
        /* Medical cross inside inhaler/capsule outline */
        UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.74), Y(-0.74), s * 1.48, s * 1.48) cornerRadius:s * 0.28];
        box.lineWidth = fmax(1.2, s * 0.14); [box stroke];
        CGContextSetFillColorWithColor(cg, accent.CGColor);
        CGContextFillRect(cg, CGRectMake(X(-0.18), Y(-0.50), s * 0.36, s * 1.00));
        CGContextFillRect(cg, CGRectMake(X(-0.50), Y(-0.18), s * 1.00, s * 0.36));
    } else if ([name isEqual:@"@gas"]) {
        /* Car accelerator pedal + upward arrow */
        UIBezierPath *ped = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.34), Y(-0.14), s * 0.68, s * 0.96) cornerRadius:s * 0.14];
        [ped fill];
        /* grip grooves */
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithWhite:0 alpha:0.65].CGColor);
        CGContextSetLineWidth(cg, fmax(1.0, s * 0.10));
        CGContextMoveToPoint(cg, X(-0.20), Y(0.14)); CGContextAddLineToPoint(cg, X(0.20), Y(0.14));
        CGContextMoveToPoint(cg, X(-0.20), Y(0.38)); CGContextAddLineToPoint(cg, X(0.20), Y(0.38));
        CGContextMoveToPoint(cg, X(-0.20), Y(0.62)); CGContextAddLineToPoint(cg, X(0.20), Y(0.62));
        CGContextStrokePath(cg);
        /* bold accelerate arrow above */
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.19));
        CGContextMoveToPoint(cg, X(-0.42), Y(-0.44)); CGContextAddLineToPoint(cg, X(0), Y(-0.86)); CGContextAddLineToPoint(cg, X(0.42), Y(-0.44));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@brake"]) {
        /* Wide car brake pedal + downward reverse chevron */
        UIBezierPath *ped = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.62), Y(-0.66), s * 1.24, s * 0.78) cornerRadius:s * 0.16];
        [ped fill];
        CGContextSetStrokeColorWithColor(cg, [UIColor colorWithWhite:0 alpha:0.65].CGColor);
        CGContextSetLineWidth(cg, fmax(1.0, s * 0.10));
        CGContextMoveToPoint(cg, X(-0.36), Y(-0.42)); CGContextAddLineToPoint(cg, X(0.36), Y(-0.42));
        CGContextMoveToPoint(cg, X(-0.36), Y(-0.14)); CGContextAddLineToPoint(cg, X(0.36), Y(-0.14));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.6, s * 0.19));
        CGContextMoveToPoint(cg, X(-0.42), Y(0.42)); CGContextAddLineToPoint(cg, X(0), Y(0.84)); CGContextAddLineToPoint(cg, X(0.42), Y(0.42));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@handbrake"]) {
        /* Classic automotive (P) handbrake icon */
        CGFloat r1 = s * 0.54, r2 = s * 0.84;
        CGContextStrokeEllipseInRect(cg, CGRectMake(pt.x - r1, pt.y - r1, 2 * r1, 2 * r1));
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextAddArc(cg, pt.x, pt.y, r2, -M_PI * 0.30, M_PI * 0.30, 0);
        CGContextStrokePath(cg);
        CGContextAddArc(cg, pt.x, pt.y, r2, M_PI * 0.70, M_PI * 1.30, 0);
        CGContextStrokePath(cg);
        UIFont *pf = [UIFont monospacedSystemFontOfSize:fmax(7.5, s * 0.92) weight:UIFontWeightHeavy];
        NSDictionary *at = @{ NSFontAttributeName: pf, NSForegroundColorAttributeName: fg };
        CGSize psz = [@"P" sizeWithAttributes:at];
        [@"P" drawAtPoint:CGPointMake(pt.x - psz.width * 0.5, pt.y - psz.height * 0.5) withAttributes:at];
    } else if ([name isEqual:@"@headlights"]) {
        /* Automotive headlight dome + 4 beam rays */
        UIBezierPath *lamp = [UIBezierPath bezierPath];
        [lamp moveToPoint:CGPointMake(X(-0.08), Y(-0.56))];
        [lamp addQuadCurveToPoint:CGPointMake(X(-0.08), Y(0.56)) controlPoint:CGPointMake(X(-0.92), Y(0))];
        [lamp closePath]; [lamp fill];
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.2, s * 0.15));
        for (int i = 0; i < 4; i++) {
            CGFloat yy = -0.45 + i * 0.30;
            CGContextMoveToPoint(cg, X(0.14), Y(yy));
            CGContextAddLineToPoint(cg, X(0.86), Y(yy + 0.16));
        }
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@horn"]) {
        /* Car horn trumpet + sound waves */
        UIBezierPath *h = [UIBezierPath bezierPath];
        [h moveToPoint:CGPointMake(X(-0.78), Y(-0.14))];
        [h addLineToPoint:CGPointMake(X(-0.22), Y(-0.14))];
        [h addLineToPoint:CGPointMake(X(0.32), Y(-0.58))];
        [h addLineToPoint:CGPointMake(X(0.32), Y(0.58))];
        [h addLineToPoint:CGPointMake(X(-0.22), Y(0.14))];
        [h addLineToPoint:CGPointMake(X(-0.78), Y(0.14))];
        [h closePath]; [h fill];
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextAddArc(cg, X(0.32), Y(0), s * 0.32, -M_PI * 0.32, M_PI * 0.32, 0);
        CGContextStrokePath(cg);
        CGContextAddArc(cg, X(0.32), Y(0), s * 0.56, -M_PI * 0.35, M_PI * 0.35, 0);
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@lookback"]) {
        /* Rearview U-turn arrow */
        CGContextSetLineWidth(cg, fmax(1.5, s * 0.18));
        CGContextMoveToPoint(cg, X(-0.46), Y(0.72));
        CGContextAddLineToPoint(cg, X(-0.46), Y(-0.22));
        CGContextAddArc(cg, X(0.02), Y(-0.22), s * 0.48, M_PI, 0, 0);
        CGContextAddLineToPoint(cg, X(0.50), Y(0.54));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextMoveToPoint(cg, X(0.16), Y(0.24)); CGContextAddLineToPoint(cg, X(0.50), Y(0.62)); CGContextAddLineToPoint(cg, X(0.84), Y(0.24));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@exitcar"]) {
        /* Open door frame + outward arrow */
        CGContextMoveToPoint(cg, X(0.08), Y(-0.72)); CGContextAddLineToPoint(cg, X(-0.68), Y(-0.72));
        CGContextAddLineToPoint(cg, X(-0.68), Y(0.72)); CGContextAddLineToPoint(cg, X(0.08), Y(0.72));
        CGContextStrokePath(cg);
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextSetLineWidth(cg, fmax(1.5, s * 0.18));
        CGContextMoveToPoint(cg, X(-0.22), Y(0)); CGContextAddLineToPoint(cg, X(0.78), Y(0));
        CGContextMoveToPoint(cg, X(0.44), Y(-0.36)); CGContextAddLineToPoint(cg, X(0.82), Y(0)); CGContextAddLineToPoint(cg, X(0.44), Y(0.36));
        CGContextStrokePath(cg);
    } else if ([name isEqual:@"@punch"]) {
        /* Impact burst / fist strike */
        UIBezierPath *f = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(X(-0.48), Y(-0.44), s * 0.96, s * 0.88) cornerRadius:s * 0.24];
        [f fill];
        CGContextSetStrokeColorWithColor(cg, accent.CGColor);
        CGContextMoveToPoint(cg, X(-0.84), Y(-0.64)); CGContextAddLineToPoint(cg, X(-0.56), Y(-0.40));
        CGContextMoveToPoint(cg, X(0.84), Y(-0.64));  CGContextAddLineToPoint(cg, X(0.56), Y(-0.40));
        CGContextMoveToPoint(cg, X(0), Y(-0.90));     CGContextAddLineToPoint(cg, X(0), Y(-0.56));
        CGContextStrokePath(cg);
    } else {
        CGContextRestoreGState(cg);
        return NO;
    }
    CGContextRestoreGState(cg);
    return YES;
}
/* Map each CyPort control to its icon(s) for the current mode, from the game's own gamepad bindings
   (r6/config/inputContexts.xml + inputUserMappings.xml: VehicleDriveBase, Locomotion, Combat, Items, Abilities ...) */
static void MSCyberIconsForLabel(NSString *l, int mode, NSString **sym1, NSString **sym2, NSString **badge) {
    *sym1 = nil; *sym2 = nil; *badge = nil;
    if (mode == MSPadModeCarCombat) {                                 /* BaseVehicleDriverCombat + VehicleDriverCombat */
        if ([l isEqual:@"RT"])          { *sym1 = @"@gas";          *badge = @"GAS"; }      /* Accelerate */
        else if ([l isEqual:@"LT"])     { *sym1 = @"@brake";        *badge = @"BRAKE"; }    /* Decelerate */
        else if ([l isEqual:@"RB"])     { *sym1 = @"@shoot";        *badge = @"FIRE"; }     /* RangedAttack / MeleeAttack */
        else if ([l isEqual:@"LB"])     { *sym1 = @"@aim";          *badge = @"AIM"; }      /* CameraAim / MeleeBlock */
        else if ([l isEqual:@"X"])      { *sym1 = @"@reload";       *badge = @"RELOAD"; }   /* Reload */
        else if ([l isEqual:@"A"])      { *sym1 = @"@handbrake";    *badge = @"HBRK"; }     /* Handbrake */
        else if ([l isEqual:@"B"])      { *sym1 = @"hand.raised.fill"; *badge = @"STOW"; }  /* ExitCombatMode (hold: exit car) */
        else if ([l isEqual:@"Y"])      { *sym1 = @"@swapgun";      *badge = @"SWAP"; }     /* SwitchItem */
        else if ([l isEqual:@"L3"])     { *sym1 = @"arrow.counterclockwise"; *badge = @"CAM"; }   /* VehicleCameraReset */
        else if ([l isEqual:@"R3"])     { *sym1 = @"@lookback";     *badge = @"BACK"; }     /* VehicleInverseCameraToggle */
        else if ([l isEqual:@"▲"])      { *sym1 = @"@heal";         *badge = @"HEAL"; }     /* UseConsumable */
        else if ([l isEqual:@"◀"])      { *sym1 = @"@headlights";   *badge = @"LIGHT"; }    /* CycleLights */
        else if ([l isEqual:@"▶"])      { *sym1 = @"camera.fill";   *badge = @"CAM"; }      /* ToggleVehCamera */
    } else if (mode == MSPadModeCar) {                                /* VehicleDriveBase + VehicleAuxillary + Items */
        if ([l isEqual:@"RT"])          { *sym1 = @"@gas";          *badge = @"GAS"; }      /* Accelerate */
        else if ([l isEqual:@"LT"])     { *sym1 = @"@brake";        *badge = @"BRAKE"; }    /* Decelerate / reverse */
        else if ([l isEqual:@"A"])      { *sym1 = @"@handbrake";    *badge = @"HBRK"; }     /* Handbrake */
        else if ([l isEqual:@"B"])      { *sym1 = @"@exitcar";      *badge = @"EXIT"; }     /* Exit */
        else if ([l isEqual:@"X"])      { *sym1 = @"@horn";         *badge = @"HORN"; }     /* VehicleHorn */
        else if ([l isEqual:@"Y"])      { *sym1 = @"@shoot";        *badge = @"COMBAT"; }   /* EnterCombatMode */
        else if ([l isEqual:@"LB"])     { *sym1 = @"@scan";         *badge = @"SCAN"; }     /* VisionHold */
        else if ([l isEqual:@"RB"])     { *sym1 = @"circle.grid.cross.fill"; *badge = @"WHEEL"; }   /* VehicleInsideWheel (hold) */
        else if ([l isEqual:@"L3"])     { *sym1 = @"steeringwheel"; *badge = @"AUTO"; }     /* camera reset / hold autodrive */
        else if ([l isEqual:@"R3"])     { *sym1 = @"@lookback";     *badge = @"BACK"; }     /* VehicleInverseCameraToggle */
        else if ([l isEqual:@"▲"])      { *sym1 = @"@heal";         *badge = @"HEAL"; }     /* UseConsumable */
        else if ([l isEqual:@"▼"])      { *sym1 = @"minus.magnifyingglass"; *badge = @"ZOOM"; }   /* ZoomOut */
        else if ([l isEqual:@"◀"])      { *sym1 = @"@headlights";   *badge = @"LIGHT"; }    /* CycleLights / siren */
        else if ([l isEqual:@"▶"])      { *sym1 = @"camera.fill";   *badge = @"CAM"; }      /* ToggleVehCamera */
    } else {                                                          /* Locomotion, Combat, Items, Abilities, VisionActions */
        BOOL gun = mode == MSPadModeGun;
        if ([l isEqual:@"RT"])          { *sym1 = gun ? @"@shoot" : @"@punch"; *badge = gun ? @"FIRE" : @"ATK"; }   /* RangedAttack / MeleeAttack */
        else if ([l isEqual:@"LT"])     { *sym1 = gun ? @"@aim" : @"shield.fill"; *badge = gun ? @"ADS" : @"BLOCK"; } /* RangedADS / MeleeBlock */
        else if ([l isEqual:@"RB"])     { *sym1 = @"@grenade";      *badge = @"GADGET"; }   /* UseCombatGadget */
        else if ([l isEqual:@"LB"])     { *sym1 = @"@scan";         *badge = @"SCAN"; }     /* VisionHold / Ping */
        else if ([l isEqual:@"A"])      { *sym1 = @"@jump";         *badge = @"JUMP"; }     /* Jump */
        else if ([l isEqual:@"B"])      { *sym1 = @"@crouch"; *sym2 = @"@dash"; *badge = @"B"; }   /* ToggleCrouch / Dodge */
        else if ([l isEqual:@"X"])      { if (gun) { *sym1 = @"@reload"; *sym2 = @"@interact"; *badge = @"X"; } else { *sym1 = @"@interact"; *badge = @"USE"; } }   /* Reload / interact */
        else if ([l isEqual:@"Y"])      { *sym1 = @"@swapgun";      *badge = @"SWAP"; }     /* SwitchItem / WeaponWheel (hold) */
        else if ([l isEqual:@"L3"])     { *sym1 = @"figure.run";    *badge = @"RUN"; }      /* ToggleSprint */
        else if ([l isEqual:@"R3"])     { *sym1 = @"@melee"; *sym2 = @"@tag"; *badge = @"R3"; }   /* QuickMelee / TagButton */
        else if ([l isEqual:@"▲"])      { *sym1 = @"@heal";         *badge = @"HEAL"; }     /* UseConsumable */
        else if ([l isEqual:@"▼"])      { *sym1 = @"list.bullet";   *badge = @"QUEST"; }    /* CycleTrackedQuestEntry / notifications */
        else if ([l isEqual:@"◀"])      { *sym1 = @"radio.fill";    *badge = @"RADIO"; }    /* PocketRadio */
        else if ([l isEqual:@"▶"])      { *sym1 = @"car.fill";      *badge = @"CAR"; }      /* CallVehicle */
    }
    if (*sym1) return;
    if ([l isEqual:@"⧉"])          { *sym1 = @"map.fill"; }
    else if ([l isEqual:@"≡"])     { *sym1 = @"line.3.horizontal"; }
    else if ([l isEqual:@"🎮"])    { *sym1 = @"gamecontroller.fill"; }
    else if ([l isEqual:@"✎"])     { *sym1 = @"slider.horizontal.3"; }
    else if ([l isEqual:@"⌨"])     { *sym1 = @"keyboard.fill"; }
    else if ([l isEqual:@"CET"])   { *sym1 = @"terminal.fill";                      *badge = @"CET"; }
    else if ([l isEqual:@"−"])     { *sym1 = @"minus"; }
    else if ([l isEqual:@"+"])     { *sym1 = @"plus"; }
    else if ([l isEqual:@"↺"])     { *sym1 = @"arrow.counterclockwise"; }
    else if ([l isEqual:@"✓"])     { *sym1 = @"checkmark"; }
    else if ([l isEqual:@"Esc"])   { *sym1 = @"escape";                             *badge = @"ESC"; }
    else if ([l isEqual:@"Space"]) { *sym1 = @"space";                              *badge = @"SPC"; }
    else if ([l isEqual:@"Enter"]) { *sym1 = @"return";                             *badge = @"ENT"; }
}
static UIImage *MSCyberRenderIconNow(MSCtl *c, BOOL on, BOOL sel, int mode);
/* Classic look: the button's label in white, as CyPort 1.7 drew it (cached like the icons) */
static UIImage *MSClassicLabel(MSCtl *c) {
    static NSCache *cache; if (!cache) cache = [NSCache new];
    CGFloat r = c.r; if (r < 4) return nil;
    NSString *key = [NSString stringWithFormat:@"%@|%.2f", c.label, r];
    UIImage *img = [cache objectForKey:key]; if (img) return img;
    CGFloat fs = c.label.length > 2 ? 9 : r < 20 ? 11 : 14;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat]; fmt.scale = MSPhoneScreen().scale; fmt.opaque = NO;
    img = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(2 * r, 2 * r) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new]; ps.alignment = NSTextAlignmentCenter;
        NSDictionary *a = @{ NSFontAttributeName: [UIFont systemFontOfSize:fs], NSForegroundColorAttributeName: UIColor.whiteColor, NSParagraphStyleAttributeName: ps };
        CGSize ts = [c.label sizeWithAttributes:a];
        [c.label drawInRect:CGRectMake(0, r - ts.height / 2, 2 * r, ts.height) withAttributes:a];
    }];
    [cache setObject:img forKey:key];
    return img;
}
/* a press only swaps a ready image: rendering one (text, glyphs, glow) on every press and release ran on the thread that
   also drives the game loop - a small hitch per tap */
static UIImage *MSCyberRenderIcon(MSCtl *c, BOOL on, BOOL sel, int mode) {
    static NSCache *cache; if (!cache) { cache = [NSCache new]; cache.countLimit = 400; }
    NSString *key = [NSString stringWithFormat:@"%@|%d|%.2f|%d%d|%d", c.label, (int)c.kind, c.r, on, sel, mode];
    UIImage *img = [cache objectForKey:key];
    if (!img) { img = MSCyberRenderIconNow(c, on, sel, mode); if (img) [cache setObject:img forKey:key]; }
    return img;
}
static UIImage *MSCyberRenderIconNow(MSCtl *c, BOOL on, BOOL sel, int mode) {
    CGFloat r = c.r; if (r < 4) return nil;
    NSString *s1 = nil, *s2 = nil, *badge = nil;
    MSCyberIconsForLabel(c.label, mode, &s1, &s2, &badge);
    UIColor *accent = sel ? [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1] : MSCyberAccent(c.label, c.kind, mode);
    UIColor *fg1 = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.96];
    UIColor *fg2 = on ? UIColor.whiteColor : [UIColor colorWithWhite:0.93 alpha:0.88];
    UIColor *slashCol = on ? UIColor.whiteColor : MSCyberSlashColor(accent);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = MSPhoneScreen().scale; fmt.opaque = NO;
    UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(2 * r, 2 * r) format:fmt];
    return [ren imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        void (^drawIcon)(NSString *, CGPoint, CGFloat, CGFloat, CGFloat, UIColor *) = ^(NSString *name, CGPoint pt, CGFloat maxW, CGFloat maxH, CGFloat symPt, UIColor *tint) {
            if (!name) return;
            if (MSCyberDrawCustomGlyph(cg, name, pt, fmin(maxW, maxH) * 0.5, tint, on ? UIColor.whiteColor : accent)) return;
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:symPt weight:UIImageSymbolWeightBold];
            UIImage *img = [[UIImage systemImageNamed:name withConfiguration:cfg] imageWithTintColor:tint renderingMode:UIImageRenderingModeAlwaysOriginal];
            if (!img) return;
            CGSize sz = img.size; if (sz.width <= 0 || sz.height <= 0) return;
            CGFloat k = fmin(1.0, fmin(maxW / sz.width, maxH / sz.height));
            CGFloat w = sz.width * k, h = sz.height * k;
            [img drawInRect:CGRectMake(pt.x - w * 0.5, pt.y - h * 0.5, w, h)];
        };
        CGFloat iconCY = badge ? r * 0.84 : r;
        if (s1 && s2) {
            CGFloat symPt = fmax(7.6, r * 0.39);
            CGFloat boxW = r * 0.62, boxH = r * 0.58;
            drawIcon(s1, CGPointMake(r - r * 0.31, iconCY - r * 0.16), boxW, boxH, symPt, fg1);
            drawIcon(s2, CGPointMake(r + r * 0.31, iconCY + r * 0.16), boxW, boxH, symPt, fg2);
            /* crisp Cyberpunk diagonal "/" separator */
            CGContextSaveGState(cg);
            CGContextSetStrokeColorWithColor(cg, slashCol.CGColor);
            CGContextSetLineWidth(cg, fmax(1.3, r * 0.065));
            CGContextSetLineCap(cg, kCGLineCapButt);
            CGContextMoveToPoint(cg, r + r * 0.13, iconCY - r * 0.30);
            CGContextAddLineToPoint(cg, r - r * 0.13, iconCY + r * 0.30);
            CGContextStrokePath(cg);
            CGContextRestoreGState(cg);
        } else if (s1) {
            CGFloat symPt = fmax(9.5, r * (badge ? 0.56 : 0.62));
            CGFloat box = r * (badge ? 0.90 : 1.00);
            drawIcon(s1, CGPointMake(r, iconCY), box, box * 0.92, symPt, fg1);
        } else if (c.label.length) {
            UIFont *f = [UIFont monospacedSystemFontOfSize:fmax(9.0, r * 0.48) weight:UIFontWeightHeavy];
            NSDictionary *at = @{ NSFontAttributeName: f, NSForegroundColorAttributeName: fg1 };
            CGSize sz = [c.label sizeWithAttributes:at];
            [c.label drawAtPoint:CGPointMake(r - sz.width * 0.5, r - sz.height * 0.5) withAttributes:at];
        }
        if (badge.length) {
            CGFloat bfs = fmax(6.0, fmin(8.6, r * 0.27));
            UIFont *bf = [UIFont monospacedSystemFontOfSize:bfs weight:UIFontWeightHeavy];
            UIColor *bcol = on ? UIColor.whiteColor : accent;
            NSDictionary *at = @{ NSFontAttributeName: bf, NSForegroundColorAttributeName: bcol };
            CGSize sz = [badge sizeWithAttributes:at];
            CGFloat by = r * 1.88 - sz.height;
            [badge drawAtPoint:CGPointMake(r - sz.width * 0.5, by) withAttributes:at];
        }
    }];
}

@interface MSPadView : UIView @end
@implementation MSPadView {
    NSMutableArray<MSCtl *> *_ctls; BOOL _hiddenByUser, _shown; CADisplayLink *_link; CGSize _laidOut; MSKeyInput *_keyInput;
    UITouch *_moveTouch, *_lookTouch; CGPoint _moveOrigin, _lookLast; CGVector _lookAccum; double _lookT, _lookMoved; float _lookX, _lookY;
    CAShapeLayer *_stickBase, *_stickKnob; float _lookSpeed;
    CGPoint _lHome, _rHome; UITouch *_rTouch; CAShapeLayer *_rBase, *_rKnob; int _wasd;
    double _stickT0; CGPoint _stickP0; CGFloat _stickMax; int _lookMouse;
    NSMapTable<UITouch *, MSCtl *> *_faceOf; CGPoint _faceC; CGFloat _faceGap, _faceR;   /* A/B/X/Y as one control */
    CGPoint _lookC; UIImpactFeedbackGenerator *_tap; BOOL _tapOn;
    BOOL _editing, _force, _selStick; MSCtl *_sel; UITouch *_dragT; CGPoint _dragOff;   /* touch layout editor */
    BOOL _ovOnly; int _ovState;      /* CET overlay: only "CET" (and the keyboard button while it is open) on screen */
    int _padMode; double _lastStatePoll;                               /* Auto-detected: On-Foot / Weapon / Car */
    BOOL _faceOff;                   /* car layout: A/B/X/Y are spread out, each its own button (no diamond) */
    UITouch *_shootTouch; CGPoint _shootLast, _shootStart; BOOL _shootAiming, _autoADS;   /* Auto-ADS + drag-to-aim on RT with weapon */
    BOOL _classic;                   /* start screen "Touch controls look": Classic = CyPort 1.7's round labelled buttons, one layout */
    BOOL _rStickOn, _selRStick;      /* start screen "Right stick for the camera": a fixed right thumbstick (and the editor picked it) */
    CAShapeLayer *_fBase, *_fKnob; CGFloat _rR;                    /* that stick's own layers (the floating camera stick has _rBase) */
    CGPoint _rOrigin; double _rT0; CGPoint _rP0; CGFloat _rMax;     /* where the thumb landed on it (tilt is measured from there) */
}
- (MSCtl *)msCtlLabeled:(NSString *)l { for (MSCtl *c in _ctls) if ([c.label isEqual:l]) return c; return nil; }
/* CET overlay: is this control off the screen? "CET" exists once CET asked for it (MSOverlaySetToggleHandler). While
   the overlay is open, or the pad is hidden for a controller or mouse, only "CET" is left - plus the keyboard button
   while the overlay is open. */
- (BOOL)msCtlHidden:(MSCtl *)c {
    if (c.kind == MSCtlOverlay && !g_ovToggle) return YES;
    if (_ovOnly) return !(c.kind == MSCtlOverlay || (c.kind == MSCtlKeyboard && g_ovCapture));
    return c.kind == MSCtlTool ? !_editing : (c.kind != MSCtlToggle && _hiddenByUser);
}
/* a short tap on each press, like DK Bananza's pad (start screen "Touch vibration", CyPortTouchHaptics) */
- (void)msFeel { if (!_tapOn) return; [_tap impactOccurredWithIntensity:0.6]; [_tap prepare]; }
/* the A/B/X/Y diamond takes a touch anywhere near it; the key is the nearest one, and sliding the finger switches keys */
- (BOOL)msInFace:(CGPoint)p { return !_hiddenByUser && g_pad && !_faceOff && hypot(p.x - _faceC.x, p.y - _faceC.y) <= _faceGap + _faceR * 1.6; }
- (BOOL)msIsFace:(MSCtl *)c { return c.button && (c.button == g_pad.buttonA || c.button == g_pad.buttonB || c.button == g_pad.buttonX || c.button == g_pad.buttonY); }
- (MSCtl *)msFaceAt:(CGPoint)p {
    MSCtl *best = nil; CGFloat bd = 1e9;
    for (MSCtl *c in _ctls) if ([self msIsFace:c]) {
        CGFloat d = hypot(p.x - c.center.x, p.y - c.center.y); if (d < bd) { bd = d; best = c; }
    }
    return best;
}
- (void)msFaceTouch:(UITouch *)t to:(MSCtl *)c {           /* nil: let go */
    MSCtl *old = [_faceOf objectForKey:t]; if (old == c) return;
    if (c) [_faceOf setObject:c forKey:t]; else [_faceOf removeObjectForKey:t];
    if (old) { UITouch *still = nil; for (UITouch *o in _faceOf) if ([_faceOf objectForKey:o] == old) still = o;
               if (still) old.touch = still;                     /* another finger still holds it */
               else { old.touch = nil; MSPadSetButton(old.button, 0); [self msPaint:old]; } }
    if (c && !c.touch) { c.touch = t; MSPadSetButton(c.button, 1); [self msPaint:c]; [self msFeel]; }
}
/* camera stick (MSLookMode 2): centred where the thumb landed; past the edge the centre comes along, so turning back
   answers at once. Small dead zone, full tilt at 80% of the radius; Look sensitivity shortens the throw. */
- (void)msLookStick:(CGPoint)p {
    CGFloat R = 60, dx = p.x - _lookC.x, dy = p.y - _lookC.y, d = hypot(dx, dy);
    if (d > R) { _lookC.x = p.x - dx * R / d; _lookC.y = p.y - dy * R / d; dx = p.x - _lookC.x; dy = p.y - _lookC.y; d = R; }
    double full = R * 0.8 * 1.5 / MSLookSensitivity(); if (full > R) full = R; if (full < 12) full = 12;
    /* The game squares small right-stick values, so a linear tilt left fine aiming dead and then turned fast all at once.
       A power curve (LookStickCurve, default 0.7; 1 = linear) evens it out: small tilts turn slowly but visibly, the
       speed grows steadily with the tilt. Small dead zone so a resting thumb doesn't drift. */
    static double curve = -1; if (curve < 0) { curve = MSCfgD(@"LookStickCurve", 0.7); if (curve < 0.3) curve = 0.3; if (curve > 1.5) curve = 1.5; }
    CGFloat dz = R * 0.06; float x = 0, y = 0;
    if (d > dz) { CGFloat t = fmin((d - dz) / (full - dz), 1), m = pow(t, curve) / d; x = dx * m; y = -dy * m; }
    MSPadSetStick(g_pad.rightThumbstick, x, y);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self msDrawStick:_rBase knob:_rKnob at:_lookC offset:CGPointMake(dx, dy) r:R];
    [CATransaction commit];
}
- (instancetype)initWithFrame:(CGRect)f {
    self = [super initWithFrame:f]; if (!self) return nil;
    self.multipleTouchEnabled = YES; self.backgroundColor = UIColor.clearColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    id ls = MSConfig()[@"LookSpeed"]; _lookSpeed = ls ? [ls floatValue] : 1; if (_lookSpeed <= 0) _lookSpeed = 1;
    _ctls = [NSMutableArray array];
    _faceOf = [NSMapTable strongToStrongObjectsMapTable];
    _tap = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    { id v = MSConfig()[@"TouchHaptics"]; _tapOn = [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortTouchHaptics", 1) != 0; }
    GCExtendedGamepad *g = g_pad;
    struct { __unsafe_unretained NSString *l; __unsafe_unretained GCControllerButtonInput *b; int dx, dy; NSInteger key; } d[] = {
        { @"A", g.buttonA }, { @"B", g.buttonB }, { @"X", g.buttonX }, { @"Y", g.buttonY },
        { @"LB", g.leftShoulder }, { @"LT", g.leftTrigger }, { @"RB", g.rightShoulder }, { @"RT", g.rightTrigger },
        { @"L3", g.leftThumbstickButton }, { @"R3", g.rightThumbstickButton },
        { @"▲", nil, 0, 1, g ? 0 : (NSInteger)GCKeyCodeUpArrow }, { @"▼", nil, 0, -1, g ? 0 : (NSInteger)GCKeyCodeDownArrow },
        { @"◀", nil, -1, 0, g ? 0 : (NSInteger)GCKeyCodeLeftArrow }, { @"▶", nil, 1, 0, g ? 0 : (NSInteger)GCKeyCodeRightArrow },
        { @"⧉", g.buttonOptions }, { @"≡", g.buttonMenu },
        { @"Esc", nil, 0, 0, (NSInteger)GCKeyCodeEscape }, { @"Space", nil, 0, 0, (NSInteger)GCKeyCodeSpacebar }, { @"Enter", nil, 0, 0, (NSInteger)GCKeyCodeReturnOrEnter },
    };
    for (size_t i = 0; i < sizeof d / sizeof *d; i++) {
        if (!d[i].b && !d[i].dx && !d[i].dy && !d[i].key) continue;      /* no virtual controller: keyboard keys only */
        MSCtl *c = [MSCtl new]; c.kind = MSCtlButton; c.label = d[i].l; c.button = d[i].b; c.dpadX = d[i].dx; c.dpadY = d[i].dy; c.key = d[i].key; [_ctls addObject:c];
    }
    MSCtl *t = [MSCtl new]; t.kind = MSCtlToggle; t.label = @"🎮"; [_ctls addObject:t];
    MSCtl *ed = [MSCtl new]; ed.kind = MSCtlEdit; ed.label = @"✎"; [_ctls addObject:ed];
    MSCtl *kb = [MSCtl new]; kb.kind = MSCtlKeyboard; kb.label = @"⌨"; [_ctls addObject:kb];
    _keyInput = [[MSKeyInput alloc] initWithFrame:CGRectMake(0, 0, 1, 1)]; [self addSubview:_keyInput];
    { MSCtl *ov = [MSCtl new]; ov.kind = MSCtlOverlay; ov.label = @"CET"; [_ctls addObject:ov]; g_ovKeyInput = _keyInput; }   /* CET overlay */
    for (NSString *l in @[ @"−", @"+", @"↺", @"✓" ]) { MSCtl *x = [MSCtl new]; x.kind = MSCtlTool; x.label = l; [_ctls addObject:x]; }
    for (MSCtl *c in _ctls) {
        c.shape = [CAShapeLayer layer]; c.shape.lineWidth = 1.6; c.shape.lineJoin = kCALineJoinMiter;
        c.shape.shadowOffset = CGSizeZero;
        [self.layer addSublayer:c.shape];
        c.accent = [CAShapeLayer layer]; c.accent.fillColor = UIColor.clearColor.CGColor; c.accent.lineWidth = 1.3; c.accent.lineCap = kCALineCapSquare;
        [self.layer addSublayer:c.accent];
        for (CALayer *l in @[ c.shape, c.accent ]) { l.shouldRasterize = YES; l.rasterizationScale = MSPhoneScreen().scale; }
        c.icon = [CALayer layer]; c.icon.contentsScale = MSPhoneScreen().scale; c.icon.contentsGravity = kCAGravityResizeAspect;
        [self.layer addSublayer:c.icon];
    }
    {   /* start screen choices (plist TouchStyle = classic / cyberpunk, RightStick = YES / NO win) */
        id st = MSConfig()[@"TouchStyle"], rs = MSConfig()[@"RightStick"];
        _classic = [st isKindOfClass:NSString.class] ? [st isEqual:@"classic"] : MSPref(@"CyPortTouchStyle", 0) == 1;
        _rStickOn = [rs respondsToSelector:@selector(boolValue)] ? [rs boolValue] : MSPref(@"CyPortRightStick", 0) != 0;
        _rR = 52;
        MSLogf(@"touch controls: %@ look, right stick %@", _classic ? @"classic" : @"Cyberpunk", _rStickOn ? @"on" : @"off");
    }
    _stickBase = [CAShapeLayer layer]; _stickKnob = [CAShapeLayer layer];
    _rBase = [CAShapeLayer layer]; _rKnob = [CAShapeLayer layer];
    _fBase = [CAShapeLayer layer]; _fKnob = [CAShapeLayer layer];
    for (CAShapeLayer *l in @[ _stickBase, _stickKnob, _rBase, _rKnob, _fBase, _fKnob ]) {
        [self.layer addSublayer:l]; l.shouldRasterize = YES; l.rasterizationScale = MSPhoneScreen().scale;   /* see msPlace */
    }
    _fBase.hidden = _fKnob.hidden = YES;
    for (CAShapeLayer *l in @[ _stickBase, _rBase, _fBase ]) {
        l.fillColor = [UIColor colorWithRed:0.03 green:0.06 blue:0.11 alpha:0.28].CGColor;
        l.strokeColor = [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:0.55].CGColor;
        l.lineWidth = 1.8; l.shadowColor = [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:1].CGColor;
        l.shadowOffset = CGSizeZero; l.shadowRadius = 4; l.shadowOpacity = 0.45;
    }
    for (CAShapeLayer *l in @[ _stickKnob, _rKnob, _fKnob ]) {
        l.fillColor = [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:0.22].CGColor;
        l.strokeColor = [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:0.90].CGColor;
        l.lineWidth = 1.8; l.shadowColor = [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1].CGColor;
        l.shadowOffset = CGSizeZero; l.shadowRadius = 4; l.shadowOpacity = 0.55;
    }
    if (_classic) {                  /* CyPort 1.7's sticks: plain white rings, no glow */
        for (CAShapeLayer *l in @[ _stickBase, _rBase, _fBase ]) { l.fillColor = [UIColor colorWithWhite:1 alpha:0.10].CGColor; l.strokeColor = [UIColor colorWithWhite:1 alpha:0.4].CGColor; l.lineWidth = 1.5; l.shadowOpacity = 0; }
        for (CAShapeLayer *l in @[ _stickKnob, _rKnob, _fKnob ]) { l.fillColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor; l.strokeColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor; l.lineWidth = 1.5; l.shadowOpacity = 0; }
    }
    if (!g_pad) { [_rBase removeFromSuperlayer]; [_rKnob removeFromSuperlayer]; [_fBase removeFromSuperlayer]; [_fKnob removeFromSuperlayer]; _rHome = CGPointMake(-1000, -1000); _rStickOn = NO; }
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(msTick:)];
    _link.preferredFrameRateRange = CAFrameRateRangeMake(15, 30, 30);   /* runs on the game's thread: 30 Hz is plenty for the pad */
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    self.hidden = YES;
    return self;
}
- (void)msLayout {
    /* iPhone Duo: shim/PadLayout.c (AltDoug, PR #12) places everything for its two screens, upright or sideways, around
       the status pill and the game's HUD. Other phones and iPads: the fixed DK-Bananza-style layout. */
    CGSize S = self.bounds.size; NSDictionary *pos; BOOL force = _force; _force = NO;
    if (MSIsDuo()) {
        /* shim/PadLayout.c places everything (screen shape, safe area, the game's picture and HUD, iPhone Duo status pill);
           laid out again whenever one of those changes */
        UIEdgeInsets in = self.safeAreaInsets; double gw, gh; MacShimScreenInfo(&gw, &gh, 0, 0);
        MSPadScreen sc = MSPadScreenFor(self, gw, gh);
        static MSPadScreen last;                     /* field by field: memcmp would also compare the struct's padding */
        if (sc.w == last.w && sc.h == last.h && sc.top == last.top && sc.left == last.left && sc.bottom == last.bottom && sc.right == last.right &&
            sc.gameW == last.gameW && sc.gameH == last.gameH && sc.duoInner == last.duoInner &&
            sc.cutX0 == last.cutX0 && sc.cutY0 == last.cutY0 && sc.cutX1 == last.cutX1 && sc.cutY1 == last.cutY1 && !force) return;
        last = sc;
        MSPadPos pp[MS_PAD_COUNT]; MSPadLayout(sc, pp);
        static NSDictionary *ids; static dispatch_once_t o; dispatch_once(&o, ^{ ids = @{
            @"A": @(MS_PAD_A), @"B": @(MS_PAD_B), @"X": @(MS_PAD_X), @"Y": @(MS_PAD_Y), @"LB": @(MS_PAD_LB), @"LT": @(MS_PAD_LT),
            @"RB": @(MS_PAD_RB), @"RT": @(MS_PAD_RT), @"L3": @(MS_PAD_L3), @"R3": @(MS_PAD_R3),
            @"▲": @(MS_PAD_UP), @"▼": @(MS_PAD_DOWN), @"◀": @(MS_PAD_LEFT), @"▶": @(MS_PAD_RIGHT),
            @"⧉": @(MS_PAD_VIEW), @"≡": @(MS_PAD_MENU), @"🎮": @(MS_PAD_TOGGLE), @"Esc": @(MS_PAD_ESC), @"Space": @(MS_PAD_SPACE), @"Enter": @(MS_PAD_ENTER) }; });
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (NSString *k in ids) { MSPadPos q = pp[[ids[k] intValue]]; m[k] = @[ @(q.x), @(q.y), @(q.r) ]; }
        pos = m;
        MSLogf(@"touch controls laid out for %.0fx%.0f pt (safe area T%.0f L%.0f B%.0f R%.0f%@)", S.width, S.height, in.top, in.left, in.bottom, in.right,
               sc.duoInner ? @", iPhone Duo inner screen" : @"");
        g_stickR = pp[MS_PAD_STICK].r > 0 ? pp[MS_PAD_STICK].r : 60;
        _lHome = CGPointMake(pp[MS_PAD_STICK].x, pp[MS_PAD_STICK].y); _rHome = CGPointMake(-1000, -1000);   /* no right stick on the Duo (its own layout): swipe on the right half to look */
        /* the A/B/X/Y diamond (msFaceAt) from where the layout put the four buttons */
        CGPoint a = CGPointMake(pp[MS_PAD_A].x, pp[MS_PAD_A].y), y = CGPointMake(pp[MS_PAD_Y].x, pp[MS_PAD_Y].y);
        _faceC = CGPointMake((pp[MS_PAD_A].x + pp[MS_PAD_B].x + pp[MS_PAD_X].x + pp[MS_PAD_Y].x) / 4, (pp[MS_PAD_A].y + pp[MS_PAD_B].y + pp[MS_PAD_X].y + pp[MS_PAD_Y].y) / 4);
        _faceGap = hypot(a.x - y.x, a.y - y.y) / 2; _faceR = pp[MS_PAD_A].r;
    } else {
        if (CGSizeEqualToSize(S, _laidOut) && !force) return; _laidOut = S;
        UIEdgeInsets in = self.safeAreaInsets; CGFloat L = MAX(in.left, 16), R = S.width - MAX(in.right, 16), H = S.height - MAX(in.bottom, 8), T = MAX(in.top, 8);
        NSDictionary *common = @{   /* menu row and keyboard keys: the same in every mode */
            @"⧉": @[ @(S.width / 2 - 55), @(T + 20), @17 ], @"≡": @[ @(S.width / 2 + 55), @(T + 20), @17 ], @"🎮": @[ @(S.width / 2), @(T + 20), @17 ],
            @"Esc": @[ @(S.width / 2 - 120), @(T + 20), @19 ], @"Space": @[ @(S.width / 2 + 120), @(T + 20), @21 ], @"Enter": @[ @(S.width / 2 + 175), @(T + 20), @21 ],
        };
        NSDictionary *mode;
        CGPoint off = CGPointMake(-1000, -1000);                          /* not in this mode */
        BOOL rs = _rStickOn && g_pad;
        if (_classic) {
            /* CyPort 1.7's layout; with the right stick the A/B/X/Y diamond moves up and the stick takes the corner */
            mode = rs ? @{
                @"A": @[ @(R - 70), @(H - 145), @25 ], @"B": @[ @(R - 25), @(H - 190), @25 ], @"X": @[ @(R - 115), @(H - 190), @25 ], @"Y": @[ @(R - 70), @(H - 235), @25 ],
                @"RT": @[ @(R - 40), @(T + 40), @30 ], @"RB": @[ @(R - 115), @(T + 34), @24 ],
                @"LT": @[ @(L + 40), @(T + 40), @30 ], @"LB": @[ @(L + 115), @(T + 34), @24 ],
                @"L3": @[ @(L + 24), @(H - 24), @20 ], @"R3": @[ @(R - 215), @(H - 30), @20 ],
                @"▲": @[ @(L + 190), @(T + 22), @16 ], @"▼": @[ @(L + 190), @(T + 86), @16 ], @"◀": @[ @(L + 158), @(T + 54), @16 ], @"▶": @[ @(L + 222), @(T + 54), @16 ],
            } : @{
                @"A": @[ @(R - 85), @(H - 40), @27 ],  @"B": @[ @(R - 35), @(H - 90), @27 ],  @"X": @[ @(R - 135), @(H - 90), @27 ], @"Y": @[ @(R - 85), @(H - 140), @27 ],
                @"RT": @[ @(R - 40), @(T + 40), @30 ], @"RB": @[ @(R - 115), @(T + 34), @24 ],
                @"LT": @[ @(L + 40), @(T + 40), @30 ], @"LB": @[ @(L + 115), @(T + 34), @24 ],
                @"L3": @[ @(L + 24), @(H - 24), @20 ], @"R3": @[ @(R - 170), @(H - 22), @20 ],
                @"▲": @[ @(L + 190), @(T + 22), @16 ], @"▼": @[ @(L + 190), @(T + 86), @16 ], @"◀": @[ @(L + 158), @(T + 54), @16 ], @"▶": @[ @(L + 222), @(T + 54), @16 ],
            };
            _rHome = rs ? CGPointMake(R - 120, H - 75) : off;
        } else if (_padMode == MSPadModeCarCombat) {
            /* driver combat: still GAS / BRAKE in the corner; FIRE (RB) big above them for the right thumb, AIM (LB)
               and RELOAD (X) next to it, STOW (B) puts the weapon away */
            mode = @{
                @"RT": @[ @(R - 62), @(H - 70), @40 ], @"LT": @[ @(R - 165), @(H - 56), @32 ], @"RB": @[ @(R - 122), @(H - 170), @38 ],
                @"LB": @[ @(R - 40), @(H - 232), @26 ], @"X": @[ @(R - 240), @(H - 128), @23 ], @"A": @[ @(R - 262), @(H - 42), @23 ],
                @"R3": @[ @(R - 232), @(H - 212), @20 ], @"B": @[ @(R - 40), @(T + 112), @22 ], @"Y": @[ @(R - 108), @(T + 40), @22 ],
                @"L3": @[ @(L + 24), @(H - 24), @20 ],
                @"◀": @[ @(L + 112), @(T + 40), @19 ], @"▶": @[ @(R - 40), @(T + 40), @22 ], @"▲": @[ @(L + 40), @(T + 112), @19 ],
                @"▼": @[ @(off.x), @(off.y), @16 ],
            };
        } else if (_padMode == MSPadModeCar) {
            /* driving: right thumb rocks between GAS (biggest, bottom-right corner) and BRAKE, HANDBRAKE above them;
               HORN within reach, EXIT up and away so it is not hit while driving; A/B/X/Y are separate buttons */
            mode = @{
                @"RT": @[ @(R - 62), @(H - 70), @44 ], @"LT": @[ @(R - 170), @(H - 56), @36 ], @"A": @[ @(R - 128), @(H - 158), @29 ],
                @"X": @[ @(R - 262), @(H - 42), @23 ], @"R3": @[ @(R - 232), @(H - 128), @20 ],
                @"B": @[ @(R - 40), @(H - 196), @23 ], @"Y": @[ @(R - 40), @(T + 112), @22 ], @"RB": @[ @(R - 108), @(T + 40), @22 ],
                @"LB": @[ @(L + 40), @(T + 40), @24 ], @"L3": @[ @(L + 24), @(H - 24), @20 ],
                @"◀": @[ @(L + 112), @(T + 40), @19 ], @"▶": @[ @(R - 40), @(T + 40), @22 ], @"▲": @[ @(L + 40), @(T + 112), @19 ],
                @"▼": @[ @(off.x), @(off.y), @16 ],                            /* zoom out: no use while driving */
            };
        } else {
            /* on foot / gun: A/B/X/Y diamond under the right thumb, the attack button (RT: FIRE with a gun, big) next to it
               where the thumb rests, LT (ADS / block) and the gadget above; scan and the d-pad on the left */
            BOOL gun = _padMode == MSPadModeGun;
            /* with the right stick: the stick sits where the right thumb rests, the diamond above it, FIRE (RT) left of
               it within the thumb's reach (drag-to-aim from it still works), LT above FIRE */
            if (rs) mode = @{
                @"A": @[ @(R - 75), @(H - 165), @23 ], @"B": @[ @(R - 35), @(H - 205), @23 ], @"X": @[ @(R - 115), @(H - 205), @23 ], @"Y": @[ @(R - 75), @(H - 245), @23 ],
                @"RT": @[ @(R - 222), @(H - 150), gun ? @38 : @32 ], @"LT": @[ @(R - 178), @(H - 240), gun ? @28 : @25 ],
                @"RB": @[ @(R - 30), @(H - 288), @21 ], @"R3": @[ @(R - 235), @(H - 36), @20 ],
                @"LB": @[ @(L + 40), @(T + 40), @24 ], @"L3": @[ @(L + 24), @(H - 24), @20 ],
                @"▲": @[ @(L + 150), @(T + 22), @16 ], @"▼": @[ @(L + 150), @(T + 86), @16 ], @"◀": @[ @(L + 118), @(T + 54), @16 ], @"▶": @[ @(L + 182), @(T + 54), @16 ],
            };
            else mode = @{
                @"A": @[ @(R - 82), @(H - 40), @26 ], @"B": @[ @(R - 34), @(H - 86), @26 ], @"X": @[ @(R - 130), @(H - 86), @26 ], @"Y": @[ @(R - 82), @(H - 132), @26 ],
                @"RT": @[ @(R - 205), @(H - 118), gun ? @40 : @32 ], @"LT": @[ @(R - 150), @(H - 208), gun ? @30 : @26 ],
                @"RB": @[ @(R - 50), @(H - 196), @22 ], @"R3": @[ @(R - 262), @(H - 36), @20 ],
                @"LB": @[ @(L + 40), @(T + 40), @24 ], @"L3": @[ @(L + 24), @(H - 24), @20 ],
                @"▲": @[ @(L + 150), @(T + 22), @16 ], @"▼": @[ @(L + 150), @(T + 86), @16 ], @"◀": @[ @(L + 118), @(T + 54), @16 ], @"▶": @[ @(L + 182), @(T + 54), @16 ],
            };
        }
        NSMutableDictionary *pm = [common mutableCopy]; [pm addEntriesFromDictionary:mode]; pos = pm;
        _lHome = CGPointMake(L + 115, H - 105);
        /* the fixed right stick (start screen "Right stick for the camera"): on foot / with a gun; in a car the right side
           is GAS / BRAKE, so the camera is the swipe area there. Off: the right side is the camera. */
        if (!_classic) _rHome = rs && (_padMode == MSPadModeFoot || _padMode == MSPadModeGun) ? CGPointMake(R - 115, H - 80) : off;
        _rR = 52;
        _faceC = CGPointMake(R - 82, H - 86); _faceGap = 46; _faceR = 26;               /* the A/B/X/Y diamond's centre (see pos) */
        g_stickR = 60;
    }
    {   /* the layout editor's own buttons, then the player's saved layout for this screen size (✎ editor) */
        NSMutableDictionary *m = [pos mutableCopy]; CGFloat top = MAX(self.safeAreaInsets.top, 8);
        m[@"✎"] = @[ @(S.width / 2), @(top + 58), @15 ];
        m[@"⌨"] = @[ @(S.width / 2 + 45), @(top + 58), @15 ];
        m[@"CET"] = @[ @(S.width / 2 - 45), @(top + 58), @15 ];          /* CET overlay */
        NSArray *tools = @[ @"−", @"+", @"↺", @"✓" ];
        for (NSUInteger i = 0; i < tools.count; i++) m[tools[i]] = @[ @(S.width / 2 - 105 + 70 * (double)i), @(S.height / 2), @24 ];
        NSDictionary *saved = [NSUserDefaults.standardUserDefaults dictionaryForKey:[self msLayoutKey]];
        for (NSString *k in saved) {
            NSArray *v = saved[k]; if (![v isKindOfClass:NSArray.class] || v.count != 3) continue;
            CGPoint q = CGPointMake([v[0] doubleValue] * S.width, [v[1] doubleValue] * S.height); double r = [v[2] doubleValue];
            if ([k isEqual:@"stick"]) { _lHome = q; g_stickR = fmax(30, fmin(r, 110)); }
            else if ([k isEqual:@"rstick"]) { if (_rHome.x > -500) { _rHome = q; _rR = fmax(30, fmin(r, 110)); } }
            else if (m[k] && ![tools containsObject:k]) m[k] = @[ @(q.x), @(q.y), @(fmax(12, fmin(r, 60))) ];
        }
        pos = m;
        /* the A/B/X/Y diamond (msFaceAt) from where the four buttons are now */
        NSArray *fa = pos[@"A"], *fb = pos[@"B"], *fx = pos[@"X"], *fy = pos[@"Y"];
        _faceOff = (_padMode == MSPadModeCar || _padMode == MSPadModeCarCombat) && !MSIsDuo();
        if (fa && fb && fx && fy) {
            CGPoint c = CGPointMake(([fa[0] doubleValue] + [fb[0] doubleValue] + [fx[0] doubleValue] + [fy[0] doubleValue]) / 4,
                                    ([fa[1] doubleValue] + [fb[1] doubleValue] + [fx[1] doubleValue] + [fy[1] doubleValue]) / 4);
            CGFloat g = 0, r = 0; for (NSArray *v in @[ fa, fb, fx, fy ]) { g = fmax(g, hypot([v[0] doubleValue] - c.x, [v[1] doubleValue] - c.y)); r = fmax(r, [v[2] doubleValue]); }
            _faceC = c; _faceGap = g; _faceR = r;
        }
    }
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (MSCtl *c in _ctls) {
        NSArray *p = pos[c.label]; c.center = CGPointMake([p[0] doubleValue], [p[1] doubleValue]); c.r = [p[2] doubleValue];
        [self msPlace:c];
    }
    [self msDrawStick:_stickBase knob:_stickKnob at:_lHome offset:CGPointZero r:g_stickR];
    _rBase.hidden = _rKnob.hidden = YES;
    if (_rHome.x > -500) [self msDrawStick:_fBase knob:_fKnob at:_rHome offset:CGPointZero r:_rR];
    else { if (_rTouch) { _rTouch = nil; g_rStickHeld = NO; MSPadSetStick(g_pad.rightThumbstick, 0, 0); } _fBase.hidden = _fKnob.hidden = YES; }
    [CATransaction commit];
}
/* Each control's layers have their own small frame (path in local coordinates) and are rasterized: iOS composites the
   controls over the game every frame, and glows (layer shadows) were rendered off screen again each time - GPU time
   taken from the game. Rasterized, a control is drawn once per change (press / release / move in the editor) and
   then only pasted. */
- (void)msPlace:(MSCtl *)c {
    CGFloat m = c.r + 14; CGRect fr = CGRectMake(c.center.x - m, c.center.y - m, 2 * m, 2 * m); CGPoint lc = CGPointMake(m, m);
    c.shape.frame = fr; c.accent.frame = fr;
    if (_classic) {                  /* CyPort 1.7: a plain circle with its label */
        c.shape.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(m - c.r, m - c.r, 2 * c.r, 2 * c.r)].CGPath;
        c.shape.shadowPath = NULL; c.accent.path = NULL;
        c.icon.frame = CGRectMake(c.center.x - c.r, c.center.y - c.r, 2 * c.r, 2 * c.r);
        [self msPaint:c]; return;
    }
    CGPathRef frame = MSCyberFramePath(lc, c.r).CGPath;
    c.shape.path = frame; c.shape.shadowPath = frame;
    c.accent.path = MSCyberAccentPath(lc, c.r).CGPath;
    c.icon.frame = CGRectMake(c.center.x - c.r, c.center.y - c.r, 2 * c.r, 2 * c.r);
    [self msPaint:c];
}
/* ---- touch layout editor (✎): drag a button or the move stick, − / + resize the one picked, ↺ back to the default
   layout, ✓ saves. Saved per screen size (an iPhone Duo folded and unfolded keep their own), as fractions of it.
   Idea from aledemo82's touch control editor (PR #12). */
- (NSString *)msLayoutKey {                     /* one saved layout per mode (the old mode-less key is not read any more) */
    CGSize S = self.bounds.size;
    NSString *m = _classic ? @"classic-" : _padMode == MSPadModeCarCombat ? @"carcombat-" : _padMode == MSPadModeCar ? @"car-" : _padMode == MSPadModeGun ? @"gun-" : @"foot-";
    /* each look and right-stick choice keeps its own edited layouts (one made for the other places things differently) */
    return [NSString stringWithFormat:@"CyPortTouchLayout-%@%@%.0fx%.0f", _rStickOn && g_pad && !MSIsDuo() ? @"rs-" : @"", m, S.width, S.height];
}
- (UIColor *)msStickStroke:(BOOL)sel {       /* a stick ring's outline: picked in the editor, or as the look draws it */
    if (sel) return [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1];
    return _classic ? [UIColor colorWithWhite:1 alpha:0.4] : [UIColor colorWithRed:0.0 green:0.94 blue:1.0 alpha:0.55];
}
- (void)msSetEditing:(BOOL)on {
    if (on) [self msReleaseAll];
    _editing = on; _sel = nil; _selStick = _selRStick = NO; _dragT = nil;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (MSCtl *x in _ctls) [self msPaint:x];
    _stickBase.strokeColor = _fBase.strokeColor = [self msStickStroke:NO].CGColor;
    [CATransaction commit];
    MSLogf(@"touch controls: layout editor %@", on ? @"open" : @"closed");
}
- (void)msSaveLayout {
    CGSize S = self.bounds.size; if (S.width < 1 || S.height < 1) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (MSCtl *c in _ctls) if (c.kind != MSCtlTool) d[c.label] = @[ @(c.center.x / S.width), @(c.center.y / S.height), @(c.r) ];
    d[@"stick"] = @[ @(_lHome.x / S.width), @(_lHome.y / S.height), @(g_stickR) ];
    if (_rHome.x > -500) d[@"rstick"] = @[ @(_rHome.x / S.width), @(_rHome.y / S.height), @(_rR) ];
    [NSUserDefaults.standardUserDefaults setObject:d forKey:[self msLayoutKey]];
    MSLogf(@"touch controls: layout saved for %.0fx%.0f pt", S.width, S.height);
}
- (void)msEditTouches:(NSSet<UITouch *> *)ts phase:(int)ph {
    for (UITouch *t in ts) {
        CGPoint p = [t locationInView:self];
        if (ph == 0) {
            MSCtl *c = [self msCtlAt:p];
            if (c.kind == MSCtlTool) {
                [_tap impactOccurredWithIntensity:0.5];
                if ([c.label isEqual:@"✓"]) { [self msSaveLayout]; [self msSetEditing:NO]; _force = YES; [self msLayout]; return; }
                if ([c.label isEqual:@"↺"]) {
                    [NSUserDefaults.standardUserDefaults removeObjectForKey:[self msLayoutKey]];
                    _sel = nil; _selStick = _selRStick = NO; _force = YES; [self msLayout]; MSLogf(@"touch controls: default layout"); continue;
                }
                double k = [c.label isEqual:@"+"] ? 1.12 : 1 / 1.12;
                [CATransaction begin]; [CATransaction setDisableActions:YES];
                if (_selStick) { g_stickR = fmax(30, fmin(g_stickR * k, 110)); [self msDrawStick:_stickBase knob:_stickKnob at:_lHome offset:CGPointZero r:g_stickR]; }
                else if (_selRStick) { _rR = fmax(30, fmin(_rR * k, 110)); [self msDrawStick:_fBase knob:_fKnob at:_rHome offset:CGPointZero r:_rR]; }
                else if (_sel) { _sel.r = fmax(12, fmin(_sel.r * k, 60)); [self msPlace:_sel]; }
                [CATransaction commit];
                continue;
            }
            MSCtl *old = _sel; _sel = nil; _selStick = _selRStick = NO;
            if (c) { _sel = c; _dragOff = CGPointMake(c.center.x - p.x, c.center.y - p.y); }
            else if ([self msNear:p to:_lHome r:g_stickR + 10]) { _selStick = YES; _dragOff = CGPointMake(_lHome.x - p.x, _lHome.y - p.y); }
            else if (_rHome.x > -500 && [self msNear:p to:_rHome r:_rR + 10]) { _selRStick = YES; _dragOff = CGPointMake(_rHome.x - p.x, _rHome.y - p.y); }
            if (_sel || _selStick || _selRStick) _dragT = t;
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            if (old) [self msPaint:old]; if (_sel) [self msPaint:_sel];
            _stickBase.strokeColor = [self msStickStroke:_selStick].CGColor; _fBase.strokeColor = [self msStickStroke:_selRStick].CGColor;
            [CATransaction commit];
        } else if (t == _dragT) {
            CGSize S = self.bounds.size; CGPoint q = CGPointMake(fmax(0, fmin(p.x + _dragOff.x, S.width)), fmax(0, fmin(p.y + _dragOff.y, S.height)));
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            if (_selStick) { _lHome = q; [self msDrawStick:_stickBase knob:_stickKnob at:_lHome offset:CGPointZero r:g_stickR]; }
            else if (_selRStick) { _rHome = q; [self msDrawStick:_fBase knob:_fKnob at:_rHome offset:CGPointZero r:_rR]; }
            else if (_sel) { _sel.center = q; [self msPlace:_sel]; }
            [CATransaction commit];
            if (ph == 2) _dragT = nil;
        }
    }
}
- (void)msDrawStick:(CAShapeLayer *)b knob:(CAShapeLayer *)k at:(CGPoint)p offset:(CGPoint)o r:(CGFloat)r {
    /* The paths are built once per size around (0,0) and the layers only move (position): rebuilding both paths on every
       finger move, with glow shadows and no shadowPath, had iOS's render server work out the shadows again each frame -
       GPU time the game was short of, and the sticks trailed the thumb. Callers disable implicit animations. */
    double cacheKey = r + (_classic ? 10000 : 0);
    if ([[b valueForKey:@"msR"] doubleValue] != cacheKey && _classic) {     /* CyPort 1.7: plain circles */
        CGFloat bm = r + 12; b.bounds = CGRectMake(-bm, -bm, 2 * bm, 2 * bm); b.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-r, -r, 2 * r, 2 * r)].CGPath; b.shadowPath = NULL;
        CGFloat kr = r * 0.45, km = kr + 12; k.bounds = CGRectMake(-km, -km, 2 * km, 2 * km); k.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-kr, -kr, 2 * kr, 2 * kr)].CGPath; k.shadowPath = NULL;
        [b setValue:@(cacheKey) forKey:@"msR"];
    }
    if ([[b valueForKey:@"msR"] doubleValue] != cacheKey) {
        /* Cyberpunk tactical HUD reticle base: chamfered octagon + 4 cardinal ticks */
        UIBezierPath *bp = MSCyberFramePath(CGPointZero, r);
        CGFloat s = r * 0.94, tk = fmax(5.0, r * 0.16);
        [bp moveToPoint:CGPointMake(0, -s)]; [bp addLineToPoint:CGPointMake(0, -s + tk)];
        [bp moveToPoint:CGPointMake(0, s)]; [bp addLineToPoint:CGPointMake(0, s - tk)];
        [bp moveToPoint:CGPointMake(-s, 0)]; [bp addLineToPoint:CGPointMake(-s + tk, 0)];
        [bp moveToPoint:CGPointMake(s, 0)]; [bp addLineToPoint:CGPointMake(s - tk, 0)];
        CGFloat bm = r + 12; b.bounds = CGRectMake(-bm, -bm, 2 * bm, 2 * bm); b.path = bp.CGPath; b.shadowPath = MSCyberFramePath(CGPointZero, r).CGPath;
        /* Chamfered octagon knob with center crosshair */
        CGFloat kr = r * 0.42, ch = fmax(3.5, kr * 0.28);
        UIBezierPath *kpth = MSCyberFramePath(CGPointZero, kr);
        [kpth moveToPoint:CGPointMake(-ch, 0)]; [kpth addLineToPoint:CGPointMake(ch, 0)];
        [kpth moveToPoint:CGPointMake(0, -ch)]; [kpth addLineToPoint:CGPointMake(0, ch)];
        CGFloat km = kr + 12; k.bounds = CGRectMake(-km, -km, 2 * km, 2 * km); k.path = kpth.CGPath; k.shadowPath = MSCyberFramePath(CGPointZero, kr).CGPath;
        [b setValue:@(cacheKey) forKey:@"msR"];
    }
    if (!CGPointEqualToPoint(b.position, p)) b.position = p;
    k.position = CGPointMake(p.x + o.x, p.y + o.y);
    BOOL hide = _hiddenByUser || _ovOnly;
    if (b.hidden != hide) b.hidden = k.hidden = hide;
}
- (BOOL)msNear:(CGPoint)p to:(CGPoint)c r:(CGFloat)r { CGFloat dx = p.x - c.x, dy = p.y - c.y; return dx * dx + dy * dy <= r * r; }
- (void)msPaint:(MSCtl *)c {
    /* no implicit animations: a press lit up over Core Animation's default 0.25 s fade, so the button looked late */
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self msPaintNow:c];
    [CATransaction commit];
}
- (void)msPaintNow:(MSCtl *)c {
    if (_classic) {                  /* CyPort 1.7's look */
        BOOL on = c.touch != nil, hide = [self msCtlHidden:c];
        c.shape.hidden = c.icon.hidden = hide; c.accent.hidden = YES;
        c.shape.fillColor = [UIColor colorWithWhite:1 alpha:on ? 0.45 : c.kind == MSCtlTool ? 0.3 : 0.12].CGColor;
        c.shape.strokeColor = (c == _sel ? [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1] : [UIColor colorWithWhite:1 alpha:_editing ? 0.8 : 0.4]).CGColor;
        c.shape.lineWidth = c == _sel ? 3 : 1.5; c.shape.shadowOpacity = 0;
        if (c.renderedR != c.r || c.renderedState != 0x100) { c.icon.contents = (__bridge id)MSClassicLabel(c).CGImage; c.renderedR = c.r; c.renderedState = 0x100; }
        if (c.kind == MSCtlToggle) c.shape.opacity = c.icon.opacity = _hiddenByUser ? 0.4 : 1;
        return;
    }
    BOOL on = c.touch != nil || ([c.label isEqual:@"LT"] && _autoADS);
    BOOL sel = (c == _sel), hide = [self msCtlHidden:c];
    c.shape.hidden = c.accent.hidden = c.icon.hidden = hide;
    UIColor *accent = sel ? [UIColor colorWithRed:0.99 green:0.93 blue:0.04 alpha:1] : MSCyberAccent(c.label, c.kind, _padMode);
    if (on) {
        c.shape.fillColor = [accent colorWithAlphaComponent:0.38].CGColor;
        c.shape.strokeColor = accent.CGColor;
        c.shape.lineWidth = 2.2;
        c.shape.shadowColor = accent.CGColor; c.shape.shadowRadius = 8; c.shape.shadowOpacity = 0.95;
        c.accent.strokeColor = [UIColor colorWithWhite:1 alpha:0.9].CGColor;
    } else {
        c.shape.fillColor = [UIColor colorWithRed:0.03 green:0.05 blue:0.09 alpha:c.kind == MSCtlTool ? 0.68 : 0.48].CGColor;
        c.shape.strokeColor = [accent colorWithAlphaComponent:sel ? 1.0 : (_editing ? 0.92 : 0.72)].CGColor;
        c.shape.lineWidth = sel ? 2.8 : 1.6;
        c.shape.shadowColor = accent.CGColor; c.shape.shadowRadius = sel ? 7 : 3.5; c.shape.shadowOpacity = sel ? 0.9 : 0.42;
        c.accent.strokeColor = [accent colorWithAlphaComponent:0.42].CGColor;
    }
    int st = (on ? 2 : 0) | (sel ? 4 : 0) | ((_padMode & 3) << 3) | 1;
    if (c.renderedR != c.r || c.renderedState != st) {
        UIImage *img = MSCyberRenderIcon(c, on, sel, _padMode);
        c.icon.contents = (__bridge id)img.CGImage;
        c.renderedR = c.r; c.renderedState = st;
    }
    if (c.kind == MSCtlToggle) c.shape.opacity = c.accent.opacity = c.icon.opacity = _hiddenByUser ? 0.4 : 1;
}
- (MSCtl *)msCtlAt:(CGPoint)p {
    for (MSCtl *c in _ctls) {
        if ([self msCtlHidden:c]) continue;                         /* CET overlay */
        if (_hiddenByUser && c.kind != MSCtlToggle && !_ovOnly) continue;
        if (c.kind == MSCtlTool && !_editing) continue;
        if (_editing && c.kind == MSCtlToggle) continue;             /* no hiding the pad while editing it */
        CGFloat dx = p.x - c.center.x, dy = p.y - c.center.y, r = c.r + 8;
        if (dx * dx + dy * dy <= r * r) return c;
    }
    return nil;
}
/* empty screen: in gameplay it's ours (stick / camera); in menus it falls through to the game as a mouse click */
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    if (self.hidden) return nil;
    if (_ovOnly) return [self msCtlAt:p] ? self : nil;          /* CET overlay: everything else goes to the game view */
    if (_editing) return self;                                  /* the editor gets every touch; the game none */
    if ([self msCtlAt:p] || [self msInFace:p]) return self;
    if (_hiddenByUser) return nil;
    /* the drawn sticks always work (the game doesn't reliably lock the pointer or hide the cursor in gameplay); a quick
       tap on one in a menu is passed on to the game as a click, so menu items under them stay usable */
    if ([self msNear:p to:_lHome r:85] || [self msNear:p to:_rHome r:_rR + 25]) return self;
    /* gameplay: the whole screen is ours. The game doesn't always lock the pointer in gameplay, but it hides the cursor -
       before, the move stick then only started on its drawn ring, not on the rest of the left side */
    return g_pointerLocked || g_cursorHidden ? self : nil;
}
- (void)msSyncDpad {
    int x = 0, y = 0; for (MSCtl *c in _ctls) if (c.touch) { x += c.dpadX; y += c.dpadY; }
    MSPadSetStick(g_pad.dpad, x, y);
}
/* let go of everything: the pad was hidden (a controller or mouse took over) or a finger's end never arrived */
- (void)msReleaseAll {
    NSMutableSet *all = [NSMutableSet set];
    for (UITouch *t in @[ _moveTouch ?: NSNull.null, _rTouch ?: NSNull.null, _lookTouch ?: NSNull.null ]) if (t != (id)NSNull.null) [all addObject:t];
    for (MSCtl *c in _ctls) if (c.touch) [all addObject:c.touch];
    for (UITouch *t in _faceOf) [all addObject:t];
    if (all.count) [self touchesEnded:all withEvent:nil];
    for (MSCtl *c in _ctls) if (c.touch) [self msRelease:c];
    _moveTouch = _rTouch = _lookTouch = nil; g_rStickHeld = NO;
}
- (void)msDropGoneTouches {
    NSMutableSet *gone = [NSMutableSet set];
    for (UITouch *t in @[ _moveTouch ?: NSNull.null, _rTouch ?: NSNull.null, _lookTouch ?: NSNull.null ]) if (t != (id)NSNull.null && MSTouchGone(t)) [gone addObject:t];
    for (MSCtl *c in _ctls) if (c.touch && MSTouchGone(c.touch)) [gone addObject:c.touch];
    for (UITouch *t in _faceOf) if (MSTouchGone(t)) [gone addObject:t];
    if (!gone.count) return;
    static int n; if (n++ < 5) MSLogf(@"touch pad: %lu finger(s) whose lift never arrived let go", (unsigned long)gone.count);
    [self touchesEnded:gone withEvent:nil];
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (_editing) { [self msEditTouches:ts phase:0]; return; }
    [self msDropGoneTouches];
    dispatch_async(dispatch_get_main_queue(), ^{ [self msStickOpacity]; });
    for (UITouch *t in ts) {
        CGPoint p = [t locationInView:self]; MSCtl *c = [self msCtlAt:p];
        if (c.kind == MSCtlEdit) { [self msFeel]; [self msSetEditing:YES]; return; }
        if (c.kind == MSCtlOverlay) { [self msFeel]; void (*fn)(void) = g_ovToggle; if (fn) fn(); continue; }   /* CET overlay */
        if (c.kind == MSCtlKeyboard) {
            [self msFeel];
            if (_keyInput.isFirstResponder) [_keyInput resignFirstResponder]; else [_keyInput becomeFirstResponder];
            MSLogf(@"touch pad: iPhone keyboard %@", _keyInput.isFirstResponder ? @"shown" : @"hidden");
            continue;
        }
        if (c && c.kind == MSCtlToggle) {
            _hiddenByUser = !_hiddenByUser; [CATransaction begin]; [CATransaction setDisableActions:YES];
            for (MSCtl *x in _ctls) [self msPaint:x];
            _stickBase.hidden = _stickKnob.hidden = _rBase.hidden = _rKnob.hidden = _hiddenByUser;
            _fBase.hidden = _fKnob.hidden = _hiddenByUser || _rHome.x < -500;
            [CATransaction commit]; continue;
        }
        if ((!c || [self msIsFace:c]) && [self msInFace:p]) { [self msFaceTouch:t to:[self msFaceAt:p]]; continue; }
        if (c) {
            c.touch = t; MSPadSetButton(c.button, 1); if (c.dpadX || c.dpadY) [self msSyncDpad]; if (c.key) MSKey((GCKeyCode)c.key, YES);
            if (g_pad && (([c.label isEqual:@"RT"] && _padMode == MSPadModeGun) || ([c.label isEqual:@"RB"] && _padMode == MSPadModeCarCombat))) {
                /* Weapon in hand: drag-to-aim while holding Shoot (RT; RB in driver combat), on foot also Auto-ADS (LT) */
                _shootTouch = t; _shootLast = p; _shootStart = p; _shootAiming = NO; _autoADS = _padMode == MSPadModeGun;
                if (_autoADS) MSPadSetButton(g_pad.leftTrigger, 1);
                if (!_lookTouch && MSLookMode() == 2) _lookC = p;
                MSCtl *lt = [self msCtlLabeled:@"LT"]; if (lt) [self msPaint:lt];
            }
            [self msPaint:c]; [self msFeel]; continue;
        }
        if (!_rTouch && [self msNear:p to:_rHome r:_rR + 40]) {
            _rTouch = t; g_rStickHeld = YES; _rOrigin = p; _rT0 = t.timestamp; _rP0 = p; _rMax = 0;
            if (_lookTouch) { _lookTouch = nil; g_lookFingerAt = 0; _rBase.hidden = _rKnob.hidden = YES; }   /* the stick takes over the camera */
            [self msRightStick:p]; continue;
        }
        if (p.x < self.bounds.size.width * 0.45 || [self msNear:p to:_lHome r:85]) {    /* the editor may have put the stick further right */
            if (_moveTouch) continue;
            /* the stick stays where it is drawn (like the fixed right stick). On it: tilt from its centre. Anywhere else on
               the left side: tilt from where the thumb landed, shown on the drawn stick. */
            _moveTouch = t; _moveOrigin = [self msNear:p to:_lHome r:g_stickR + 25] ? _lHome : p;
            _stickT0 = t.timestamp; _stickP0 = p; _stickMax = 0;
            [self msLeftStick:p];
        } else if (!_lookTouch && !_rTouch && _rHome.x < -500) {     /* with the right stick on screen only the stick looks around */
            _lookTouch = t; _lookLast = p; _lookT = t.timestamp; _lookX = _lookY = 0;
            if (!g_lookStick) MSLookSampleAt(t.timestamp, CGPointZero);
            if (MSLookMode() == 2 && g_pad) { _lookC = p; _rBase.opacity = _rKnob.opacity = 1; [self msLookStick:p]; }
        }
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (_editing) { [self msEditTouches:ts phase:1]; return; }
    for (UITouch *t in ts) {
        CGPoint p = [t locationInView:self];
        if (t == _moveTouch) _stickMax = MAX(_stickMax, hypot(p.x - _stickP0.x, p.y - _stickP0.y));
        if (t == _rTouch) _rMax = MAX(_rMax, hypot(p.x - _rP0.x, p.y - _rP0.y));
        if (t == _shootTouch) {
            /* Dragging the shoot finger in Gun mode aims the camera without letting go of RT or Auto-ADS */
            if (!_lookTouch && !_rTouch && _rHome.x < -500) {         /* drag-to-aim on FIRE: not with the right stick on screen */
                if (!_shootAiming && hypot(p.x - _shootStart.x, p.y - _shootStart.y) > 4) {
                    _shootAiming = YES; if (!g_lookStick) MSLookSampleAt(t.timestamp, CGPointZero);
                    if (MSLookMode() == 2 && g_pad) { _lookC = p; _rBase.opacity = _rKnob.opacity = 1; }
                }
                if (_shootAiming) {
                    if (MSLookMode() == 2 && g_pad) {
                        [self msLookStick:p];
                    } else {
                        double k = g_lookStick ? 1 : MSDragScale() * _lookSpeed;
                        CGPoint q = p; NSArray *cs = [e coalescedTouchesForTouch:t]; if (cs.count) q = [cs.lastObject locationInView:self];
                        if (g_lookStick) MSLookAdd(CGPointMake((q.x - _shootLast.x) * k, (q.y - _shootLast.y) * k));
                        else { CGPoint last = _shootLast; for (UITouch *c in cs.count ? cs : @[ t ]) { CGPoint r = [c locationInView:self]; MSLookSampleAt(c.timestamp, CGPointMake((r.x - last.x) * k, (r.y - last.y) * k)); last = r; } q = last; }
                        _shootLast = q; _lookMoved = g_lookFingerAt = CACurrentMediaTime();
                    }
                }
            }
            continue;
        }
        if ([_faceOf objectForKey:t]) { [self msFaceTouch:t to:[self msInFace:p] || hypot(p.x - _faceC.x, p.y - _faceC.y) < _faceGap + _faceR * 2.2 ? [self msFaceAt:p] : nil]; continue; }
        if (t == _lookTouch && MSLookMode() == 2 && g_pad) { [self msLookStick:p]; continue; }
        if (t == _moveTouch) [self msLeftStick:p];
        else if (t == _rTouch) [self msRightStick:p];
        else if (t == _lookTouch) {
            /* camera: finger speed -> right stick, from the touch's own timestamps (touches arrive once per game
               frame; per-display-frame sampling gave a spike and then zeros = jerky camera); ~700 pt/s is full */
            {   /* camera swipe: finger movement is collected (coalesced touches, full touch rate) and handed to the game once
                   per game frame - as the right stick (default) or as mouse motion (LookMode = mouse) */
                double k = g_lookStick ? 1 : MSDragScale() * _lookSpeed;
                CGPoint q = p; NSArray *cs = [e coalescedTouchesForTouch:t]; if (cs.count) q = [cs.lastObject locationInView:self];
                if (g_lookStick) MSLookAdd(CGPointMake((q.x - _lookLast.x) * k, (q.y - _lookLast.y) * k));
                else { CGPoint last = _lookLast; for (UITouch *c in cs.count ? cs : @[ t ]) { CGPoint r = [c locationInView:self]; MSLookSampleAt(c.timestamp, CGPointMake((r.x - last.x) * k, (r.y - last.y) * k)); last = r; } q = last; }
                _lookLast = q; _lookT = t.timestamp; _lookMoved = g_lookFingerAt = CACurrentMediaTime();
                continue;
            }
        } else {                                              /* a finger that slid off its button lets go of it */
            for (MSCtl *c in [_ctls copy]) if (c.touch == t && c.kind == MSCtlButton) {
                CGFloat dx = p.x - c.center.x, dy = p.y - c.center.y, r = c.r + 24;
                if (dx * dx + dy * dy > r * r) [self msRelease:c];
            }
        }
    }
}
- (void)msWASD:(int)want {                       /* bit 0 W, 1 A, 2 S, 3 D */
    GCKeyCode keys[4] = { GCKeyCodeKeyW, GCKeyCodeKeyA, GCKeyCodeKeyS, GCKeyCodeKeyD };
    for (int i = 0; i < 4; i++) if (((want ^ _wasd) >> i) & 1) MSKey(keys[i], (want >> i) & 1);
    _wasd = want;
}
- (void)msLeftStick:(CGPoint)p {
    CGFloat R = g_stickR, dx = p.x - _moveOrigin.x, dy = p.y - _moveOrigin.y, len = hypot(dx, dy), k = len > R ? R / len : 1;
    /* like DK Bananza's stick: a small dead zone (a resting thumb doesn't creep), full tilt at 80% of the ring */
    float sx = 0, sy = 0; CGFloat d = len * k, dz = R * 0.1, full = R * 0.8;
    if (d > dz) { CGFloat m = fmin((d - dz) / (full - dz), 1) / len; sx = dx * m; sy = -dy * m; }
    MSPadSetStick(g_pad.leftThumbstick, sx, sy);
    if (!g_pad) { float x = dx * k / R, y = -dy * k / R; [self msWASD:(y > 0.4) | (x < -0.4) << 1 | (y < -0.4) << 2 | (x > 0.4) << 3]; }
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self msDrawStick:_stickBase knob:_stickKnob at:_lHome offset:CGPointMake(dx * k, dy * k) r:g_stickR];   /* the stick never moves */
    [CATransaction commit];
}
/* the fixed right stick (start screen "Right stick for the camera"): the same feel as the floating camera stick - small dead
   zone, response curve (LookStickCurve), Look sensitivity shortens the throw - but it stays where it is drawn */
- (void)msRightStick:(CGPoint)p {
    /* tilt from where the thumb landed (not from the drawn centre: a thumb that landed off centre turned the camera at once,
       which felt jumpy); past the ring that point comes along unseen, so turning back answers at once. The stick itself
       stays where it is drawn. */
    CGFloat R = _rR, dx = p.x - _rOrigin.x, dy = p.y - _rOrigin.y, len = hypot(dx, dy);
    if (len > R) { _rOrigin.x = p.x - dx * R / len; _rOrigin.y = p.y - dy * R / len; dx = p.x - _rOrigin.x; dy = p.y - _rOrigin.y; len = R; }
    CGFloat k = 1, d = len;
    static double curve = -1; if (curve < 0) { curve = MSCfgD(@"LookStickCurve", 0.7); if (curve < 0.3) curve = 0.3; if (curve > 1.5) curve = 1.5; }
    double full = R * 0.85 * 1.5 / MSLookSensitivity(); if (full > R) full = R; if (full < 12) full = 12;
    CGFloat dz = R * 0.07; float x = 0, y = 0;
    if (d > dz) { CGFloat t = fmin((d - dz) / (full - dz), 1), m = pow(t, curve) / len; x = dx * m; y = -dy * m; }
    MSPadSetStick(g_pad.rightThumbstick, x, y);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self msDrawStick:_fBase knob:_fKnob at:_rHome offset:CGPointMake(dx * k, dy * k) r:R];
    [CATransaction commit];
}
- (void)msRelease:(MSCtl *)c {
    BOOL wasShoot = _shootTouch && c.touch == _shootTouch;
    c.touch = nil;
    if (c.button == g_pad.leftTrigger && _autoADS && !wasShoot) {
        /* keep LT held while Auto-ADS on RT is still active */
    } else {
        MSPadSetButton(c.button, 0);
    }
    if (wasShoot) {
        _shootTouch = nil;
        if (_shootAiming && !_lookTouch) {
            _shootAiming = NO; g_lookFingerAt = 0;
            if (MSLookMode() == 2 && g_pad && !_rTouch) { MSPadSetStick(g_pad.rightThumbstick, 0, 0); _rBase.hidden = _rKnob.hidden = YES; }
        } else {
            _shootAiming = NO;
        }
        if (_autoADS) {
            _autoADS = NO;
            MSCtl *lt = [self msCtlLabeled:@"LT"];
            if (!lt.touch) MSPadSetButton(g_pad.leftTrigger, 0);
            if (lt) [self msPaint:lt];
        }
    }
    if (c.key) MSKey((GCKeyCode)c.key, NO);
    if (c.dpadX || c.dpadY) [self msSyncDpad];
    [self msPaint:c];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (_editing && e) { [self msEditTouches:ts phase:2]; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self msStickOpacity]; });
    for (UITouch *t in ts) {
        if (((t == _moveTouch && t.timestamp - _stickT0 < 0.25 && _stickMax < 12) || (t == _rTouch && t.timestamp - _rT0 < 0.25 && _rMax < 12)) && e && !g_pointerLocked) {
            MSHostView *h = g_hostView; CGPoint q = MSTouchIn(t, h);     /* quick tap on a stick in a menu: a click */
            if (h) [h msClick:q right:NO];
        }
        if (t == _moveTouch) {
            _moveTouch = nil; MSPadSetStick(g_pad.leftThumbstick, 0, 0); [self msWASD:0];
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            [self msDrawStick:_stickBase knob:_stickKnob at:_lHome offset:CGPointZero r:g_stickR];
            [CATransaction commit];
        } else if (t == _rTouch) {
            _rTouch = nil; g_rStickHeld = NO; MSPadSetStick(g_pad.rightThumbstick, 0, 0);
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            if (_rHome.x > -500) [self msDrawStick:_fBase knob:_fKnob at:_rHome offset:CGPointZero r:_rR];
            [CATransaction commit];
        } else if (t == _lookTouch) {
            _lookTouch = nil; _lookX = _lookY = 0; g_lookFingerAt = 0;   /* swipe: the stick eases back in MSLookFlushStick */
            if (MSLookMode() == 2 && g_pad && !_rTouch) { MSPadSetStick(g_pad.rightThumbstick, 0, 0); _rBase.hidden = _rKnob.hidden = YES; }
        }
        if ([_faceOf objectForKey:t]) { [self msFaceTouch:t to:nil]; continue; }
        for (MSCtl *c in _ctls) if (c.touch == t) [self msRelease:c];
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
/* sticks are dimmed in menus; each one lights up on its own while a thumb is on it (touching one used to light all) */
- (void)msStickOpacity {
    BOOL play = g_pointerLocked || g_cursorHidden;
    float l = play || _moveTouch ? 1 : 0.35, r = play || _rTouch ? 1 : 0.35, f = play || _lookTouch || _shootAiming ? 1 : 0.35;
    if (_stickBase.opacity == l && _fBase.opacity == r && _rBase.opacity == f) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _stickBase.opacity = _stickKnob.opacity = l; _fBase.opacity = _fKnob.opacity = r; _rBase.opacity = _rKnob.opacity = f;
    [CATransaction commit];
}
- (void)msTick:(CADisplayLink *)l {
    BOOL want = g_frames > 60 && !(g_vpad ? g_realPad : MSRealControllerConnected()) && !g_gcmCount;
    {   /* CET overlay: its button stays when the pad is hidden; the pad's controls go while the overlay is open */
        BOOL only = g_ovToggle && (g_ovCapture || !want); int st = (g_ovToggle ? 1 : 0) | (only ? 2 : 0) | (g_ovCapture ? 4 : 0);
        if (st != _ovState) {
            if (only != _ovOnly) { if (_editing) [self msSetEditing:NO]; [self msReleaseAll]; }
            _ovOnly = only; _ovState = st;
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            for (MSCtl *x in _ctls) [self msPaint:x];
            _stickBase.hidden = _stickKnob.hidden = _hiddenByUser || _ovOnly; if (_ovOnly) _rBase.hidden = _rKnob.hidden = YES;
            _fBase.hidden = _fKnob.hidden = _hiddenByUser || _ovOnly || _rHome.x < -500;
            [CATransaction commit];
        }
        want = want || only;
    }
    if (want != _shown) { _shown = want; self.hidden = !want; if (want) MSLogf(@"touch controls shown"); else { if (_editing) [self msSetEditing:NO]; [self msReleaseAll]; } }
    if (!want) return;
    [self msLayout];
    [self msStickOpacity];
    /* camera look is driven from touchesMoved; here it only stops when the finger rests */
    double now = CACurrentMediaTime();
    /* Poll REDengine player state on the game thread (~6.5 Hz) to auto-switch Car / Weapon / On-Foot controls */
    if (!_classic && now - _lastStatePoll > 0.15 && !atomic_exchange(&g_statePollBusy, 1)) {
        _lastStatePoll = now;
        MSGameAsync(^{ MSPollPlayerState(); });
    }
    int am = _classic ? MSPadModeFoot : atomic_load(&g_autoPadMode);     /* Classic: one layout, no Auto-ADS (as in 1.7) */
    if (am != _padMode) {
        _padMode = am;
        if (am != MSPadModeGun && _autoADS) {
            _autoADS = NO; _shootTouch = nil; _shootAiming = NO;
            MSCtl *lt = [self msCtlLabeled:@"LT"]; if (!lt.touch) MSPadSetButton(g_pad.leftTrigger, 0);
            if (MSLookMode() == 2 && g_pad && !_lookTouch && !_rTouch) { MSPadSetStick(g_pad.rightThumbstick, 0, 0); _rBase.hidden = _rKnob.hidden = YES; }
        }
        /* buttons move with the mode: let go of the ones held (the move stick and camera finger stay), then the
           mode's layout (not while the layout editor is open: it edits the layout it opened with) */
        if (!_editing) {
            NSMutableSet *held = [NSMutableSet set];
            for (MSCtl *c in _ctls) if (c.touch && c.kind == MSCtlButton) [held addObject:c.touch];
            for (UITouch *t in _faceOf) [held addObject:t];
            if (held.count) [self touchesEnded:held withEvent:nil];
            for (MSCtl *c in _ctls) if (c.touch && c.kind == MSCtlButton) [self msRelease:c];
            _force = YES; [self msLayout];
            MSLogf(@"touch controls: %@ layout", am == MSPadModeCarCombat ? @"car combat" : am == MSPadModeCar ? @"driving" : am == MSPadModeGun ? @"gun" : @"on-foot");
        }
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        for (MSCtl *x in _ctls) [self msPaint:x];
        [CATransaction commit];
    }
}
@end

@interface MSPadWindow : UIWindow @end
@implementation MSPadWindow       /* only the pad's own touches stay here; everything else reaches the game below */
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e { UIView *v = [super hitTest:p withEvent:e]; return v == self || v == self.rootViewController.view ? nil : v; }
@end
@interface MSPadVC : UIViewController @end
@implementation MSPadVC
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return MSAllowedOrientations(); }
@end
static UIWindow *g_padWin;
/* test aid: AutoKeys = "20:a,40:down,60:tap@650/360,70:scroll@500/250/-400,80:rsdown" runs after the first frames
 * (seconds from then). Keys: space, enter, esc (anything else = esc). Gamepad (virtual controller): a b x y lb rb lt rt
 * menu view l3 r3, up down left right (d-pad), lsup/lsdown/lsleft/lsright and rsup/... (stick held 1.5 s).
 * Touch-as-mouse on the game view: tap@X/Y (points from the top left), scroll@X/Y/D (a finger drag of D points). */
static void MSAutoPadPress(GCControllerButtonInput *b) { MSMainAsync(^{ MSPadSetButton(b, 1); }); usleep(150000); MSMainAsync(^{ MSPadSetButton(b, 0); }); }
static void MSAutoKeys(void) {
    NSString *ak = MSConfig()[@"AutoKeys"];
    if (ak.length) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        while (g_frames < 60) usleep(200000);
        double t0 = CACurrentMediaTime();
        for (NSString *item in [ak componentsSeparatedByString:@","]) {
            NSRange c = [item rangeOfString:@":"]; if (c.location == NSNotFound) continue;
            double at = [[item substringToIndex:c.location] doubleValue]; NSString *k = [[item substringFromIndex:c.location + 1] lowercaseString];
            while (CACurrentMediaTime() - t0 < at) usleep(100000);
            MSLogf(@"AutoKeys: %@", k);
            GCExtendedGamepad *g = g_pad;
            NSDictionary *btn = g ? @{ @"a": g.buttonA, @"b": g.buttonB, @"x": g.buttonX, @"y": g.buttonY, @"lb": g.leftShoulder, @"rb": g.rightShoulder,
                                       @"lt": g.leftTrigger, @"rt": g.rightTrigger, @"menu": g.buttonMenu, @"view": g.buttonOptions ?: g.buttonMenu,
                                       @"l3": g.leftThumbstickButton ?: g.buttonA, @"r3": g.rightThumbstickButton ?: g.buttonA } : @{};
            if (btn[k]) { MSAutoPadPress(btn[k]); continue; }
            NSDictionary *dir = @{ @"up": @[ @0, @1 ], @"down": @[ @0, @-1 ], @"left": @[ @-1, @0 ], @"right": @[ @1, @0 ] };
            if (g && dir[k]) {
                float x = [dir[k][0] floatValue], y = [dir[k][1] floatValue];
                MSMainAsync(^{ MSPadSetStick(g.dpad, x, y); }); usleep(150000); MSMainAsync(^{ MSPadSetStick(g.dpad, 0, 0); }); continue;
            }
            if (g && k.length > 2 && ([k hasPrefix:@"ls"] || [k hasPrefix:@"rs"]) && dir[[k substringFromIndex:2]]) {
                NSArray *v = dir[[k substringFromIndex:2]]; GCControllerDirectionPad *st = [k hasPrefix:@"ls"] ? g.leftThumbstick : g.rightThumbstick;
                float x = [v[0] floatValue], y = [v[1] floatValue];
                MSMainAsync(^{ MSPadSetStick(st, x, y); }); usleep(1500000); MSMainAsync(^{ MSPadSetStick(st, 0, 0); }); continue;
            }
            if ([k hasPrefix:@"tap@"] || [k hasPrefix:@"scroll@"]) {
                NSArray *n = [[k substringFromIndex:[k rangeOfString:@"@"].location + 1] componentsSeparatedByString:@"/"]; if (n.count < 2) continue;
                CGPoint p = CGPointMake([n[0] doubleValue], [n[1] doubleValue]); double dist = n.count > 2 ? [n[2] doubleValue] : -300;
                BOOL tap = [k hasPrefix:@"tap@"];
                MSMainAsync(^{
                    NSApplication *app = (NSApplication *)NSApp; NSWindow *w = app.keyWindow ?: app.windows.firstObject;
                    MSHostView *h = [w.contentView host] ?: g_hostView; if (!h) { MSLogf(@"AutoKeys: no game view"); return; }
                    MSOpenMouseGate();
                    if (tap) [h msClick:p right:NO];
                    else for (int i = 0; i < 20; i++) [h msScrollBy:CGPointMake(0, dist / 20) at:p];
                });
                continue;
            }
            GCKeyCode code = [k isEqual:@"space"] ? GCKeyCodeSpacebar : [k isEqual:@"enter"] ? GCKeyCodeReturnOrEnter : GCKeyCodeEscape;
            MSMainAsync(^{ MSKey(code, YES); }); usleep(120000); MSMainAsync(^{ MSKey(code, NO); });
        }
    });
}
/* ---------------------------------------------------------------- controller effects: DualSense adaptive triggers + rumble
 * The game drives a DualSense's triggers (GCDualSenseAdaptiveTrigger setMode...) and both rumble motors (CoreHaptics
 * players per controller, ControllerObserver -triggerHapticsForHapticEngine:intensity:player:) with no limit of its own.
 * On the phone every one of those calls is a Bluetooth report to the controller, and the same channel carries the
 * controller's own input back: tester report "the controls get lost, especially the PS5 controller; the adaptive
 * triggers malfunction". So here:
 *  - trigger modes: an unchanged mode is not sent again; changes go out at most every 50 ms (the newest wins) and
 *    always from the main thread (GameController is not made for other threads);
 *  - rumble: a new level goes out when it starts/stops or changes noticeably, otherwise at most ~15 times a second;
 *  - triggers are reset to off when a DualSense connects (it keeps the last effect, e.g. after a crash) and when the
 *    game goes to the background;
 *  - start screen switches "Vibration" (CyPortVibration) and "Adaptive triggers" (CyPortAdaptiveTriggers), or plist
 *    Vibration / AdaptiveTriggers = NO, turn them off.
 * Logged every 30 s with the input report: "controller effects: ...". */
static BOOL MSTriggersOn(void) { id v = MSConfig()[@"AdaptiveTriggers"]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortAdaptiveTriggers", 1) != 0; }
static BOOL MSRumbleOn(void)   { id v = MSConfig()[@"Vibration"];        return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortVibration", 1) != 0; }
typedef struct { int mode; float a, b, c; } MSTrigFx;           /* mode 0 off, 1 feedback, 2 weapon, 3 vibration */
@interface MSTrigState : NSObject { @public MSTrigFx last, want; BOOL hasLast, hasWant, queued; double at; } @end
@implementation MSTrigState @end
static char g_trigKey;
static NSHashTable *g_trigSeen;                                  /* main thread */
static _Atomic long long g_trigAsked, g_trigSent, g_rumAsked, g_rumSent, g_fxOffMain;
#define MS_TRIG_CLASSES 4
static Class g_trigCls[MS_TRIG_CLASSES]; static IMP g_trigImp[MS_TRIG_CLASSES][4];
static const char *const g_trigSel[4] = { "setModeOff", "setModeFeedbackWithStartPosition:resistiveStrength:",
                                          "setModeWeaponWithStartPosition:endPosition:resistiveStrength:", "setModeVibrationWithStartPosition:amplitude:frequency:" };
static IMP MSTrigOrig(id t, int mode) {
    for (Class c = object_getClass(t); c; c = class_getSuperclass(c))
        for (int i = 0; i < MS_TRIG_CLASSES; i++) if (g_trigCls[i] == c && g_trigImp[i][mode]) return g_trigImp[i][mode];
    return NULL;
}
static void MSTrigApply(id t, MSTrigFx f) {                      /* main thread */
    IMP o = MSTrigOrig(t, f.mode); if (!o) return;
    SEL s = sel_registerName(g_trigSel[f.mode]);
    switch (f.mode) {
        case 0: ((void (*)(id, SEL))o)(t, s); break;
        case 1: ((void (*)(id, SEL, float, float))o)(t, s, f.a, f.b); break;
        case 2: ((void (*)(id, SEL, float, float, float))o)(t, s, f.a, f.b, f.c); break;
        case 3: ((void (*)(id, SEL, float, float, float))o)(t, s, f.a, f.b, f.c); break;
    }
    g_trigSent++;
}
static BOOL MSTrigSame(MSTrigFx x, MSTrigFx y) {
    return x.mode == y.mode && (x.mode == 0 || (fabsf(x.a - y.a) < 0.01f && fabsf(x.b - y.b) < 0.01f && fabsf(x.c - y.c) < 0.01f));
}
static void MSTrigPump(id t) {                                   /* main thread */
    MSTrigState *st = objc_getAssociatedObject(t, &g_trigKey); if (!st || !st->hasWant || st->queued) return;
    if (st->hasLast && MSTrigSame(st->want, st->last)) { st->hasWant = NO; return; }
    double wait = 0.05 - (CACurrentMediaTime() - st->at);
    if (wait > 0) { st->queued = YES; MSAfter(wait, ^{ st->queued = NO; MSTrigPump(t); }); return; }
    MSTrigFx f = st->want; st->hasWant = NO; st->last = f; st->hasLast = YES; st->at = CACurrentMediaTime();
    MSTrigApply(t, f);
}
static void MSTrigWant(id t, MSTrigFx f) {                       /* any thread: the game's call, or ours */
    void (^b)(void) = ^{
        if (!g_trigSeen) g_trigSeen = [NSHashTable weakObjectsHashTable];
        [g_trigSeen addObject:t];
        MSTrigState *st = objc_getAssociatedObject(t, &g_trigKey);
        if (!st) { st = [MSTrigState new]; objc_setAssociatedObject(t, &g_trigKey, st, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        st->want = f; st->hasWant = YES; MSTrigPump(t);
    };
    if (NSThread.isMainThread) b(); else MSMainAsync(b);
}
static void MSTrigFromGame(id t, MSTrigFx f) {
    g_trigAsked++; if (!NSThread.isMainThread) g_fxOffMain++;
    static int n; if (n++ < 3) MSLogf(@"controller effects: the game set an adaptive trigger (mode %d, %@ thread)%@", f.mode, NSThread.isMainThread ? @"main" : @"other", MSTriggersOn() ? @"" : @" - switched off, sent as off");
    if (!MSTriggersOn()) f = (MSTrigFx){ 0 };
    MSTrigWant(t, f);
}
static void ms_trigOff(id t, SEL c) { MSTrigFromGame(t, (MSTrigFx){ 0 }); }
static void ms_trigFeedback(id t, SEL c, float s, float r) { MSTrigFromGame(t, (MSTrigFx){ 1, s, r, 0 }); }
static void ms_trigWeapon(id t, SEL c, float s, float e, float r) { MSTrigFromGame(t, (MSTrigFx){ 2, s, e, r }); }
static void ms_trigVibration(id t, SEL c, float s, float a, float f) { MSTrigFromGame(t, (MSTrigFx){ 3, s, a, f }); }
static void MSHookTriggerClass(Class c) {                        /* main thread */
    if (!c) return;
    int slot = -1;
    for (int i = 0; i < MS_TRIG_CLASSES; i++) { if (g_trigCls[i] == c) return; if (!g_trigCls[i] && slot < 0) slot = i; }
    if (slot < 0) return;
    IMP mine[4] = { (IMP)ms_trigOff, (IMP)ms_trigFeedback, (IMP)ms_trigWeapon, (IMP)ms_trigVibration };
    int hooked = 0;
    for (int k = 0; k < 4; k++) {
        SEL s = sel_registerName(g_trigSel[k]);
        Method m = class_getInstanceMethod(c, s); if (!m) continue;
        IMP old = method_getImplementation(m); if (old == mine[k]) continue;
        /* only methods the class itself has: an inherited one stays with the superclass's hook */
        unsigned n = 0; Method *own = class_copyMethodList(c, &n); BOOL isOwn = NO;
        for (unsigned i = 0; i < n; i++) if (own[i] == m) isOwn = YES;
        free(own);
        if (!isOwn) continue;
        g_trigImp[slot][k] = old; method_setImplementation(m, mine[k]); hooked++;
    }
    if (hooked) { g_trigCls[slot] = c; MSLogf(@"controller effects: watching adaptive triggers on %@", NSStringFromClass(c)); }
}
static void MSTrigResetPad(GCController *c) {                    /* main thread: both triggers back to off */
    if (![c.physicalInputProfile isKindOfClass:GCDualSenseGamepad.class]) return;
    GCDualSenseGamepad *g = (GCDualSenseGamepad *)c.physicalInputProfile;
    for (GCDualSenseAdaptiveTrigger *t in @[ g.leftTrigger, g.rightTrigger ]) {
        MSHookTriggerClass(object_getClass(t));
        MSTrigState *st = objc_getAssociatedObject(t, &g_trigKey); if (st) st->hasLast = NO;   /* send even if we think it's off */
        MSTrigWant(t, (MSTrigFx){ 0 });
    }
}
static void MSTrigAllOff(void) {                                 /* main thread */
    for (id t in g_trigSeen.allObjects) MSTrigWant(t, (MSTrigFx){ 0 });
}
static NSHashTable *g_phoneEngines; static BOOL MSPhoneRumbleOn(void);
static id MSPhoneLock(void) { static id l; static dispatch_once_t o; dispatch_once(&o, ^{ l = [NSObject new]; }); return l; }
typedef struct { const void *player; float last; double at; } MSRumState;
static MSRumState g_rum[4]; static os_unfair_lock g_rumLock = OS_UNFAIR_LOCK_INIT;
static IMP g_origRumble;
static void ms_rumble(id self, SEL _cmd, id engine, float level, __strong id *player) {
    g_rumAsked++; if (!NSThread.isMainThread) g_fxOffMain++;
    BOOL phone = NO; @synchronized (MSPhoneLock()) { phone = engine && [g_phoneEngines containsObject:engine]; }
    if (phone ? !MSPhoneRumbleOn() : !MSRumbleOn()) {                /* the phone's engine follows "Phone vibration" */                                         /* switched off: just stop what may still be running */
        if (player && *player) { ((void (*)(id, SEL, id, float, __strong id *))g_origRumble)(self, _cmd, engine, 0, player); g_rumSent++; }
        return;
    }
    BOOL send = !player || !*player;                             /* no player yet: the game makes one now */
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&g_rumLock);
    MSRumState *st = NULL;
    for (int i = 0; i < 4 && !st; i++) if (g_rum[i].player == player) st = &g_rum[i];
    for (int i = 0; i < 4 && !st; i++) if (!g_rum[i].player) { st = &g_rum[i]; st->player = player; st->last = -1; }
    if (!st) st = &g_rum[0];
    float d = fabsf(level - st->last);
    if (st->last < 0 || (level <= 0.001f) != (st->last <= 0.001f) || d >= 0.1f || (d > 0.01f && now - st->at >= 1 / 15.0)) send = YES;
    if (send) { st->last = level; st->at = now; }
    os_unfair_lock_unlock(&g_rumLock);
    if (!send) return;
    g_rumSent++;
    ((void (*)(id, SEL, id, float, __strong id *))g_origRumble)(self, _cmd, engine, level, player);
}
static void MSFxReport(void) {
    static long long ta, ts, ra, rs, om;
    if (g_trigAsked == ta && g_rumAsked == ra) return;
    MSLogf(@"controller effects: adaptive triggers %lld asked, %lld sent; rumble %lld asked, %lld sent%@%@",
           g_trigAsked - ta, g_trigSent - ts, g_rumAsked - ra, g_rumSent - rs,
           g_fxOffMain - om ? [NSString stringWithFormat:@" (%lld calls off the main thread)", g_fxOffMain - om] : @"",
           MSTriggersOn() && MSRumbleOn() ? @"" : [NSString stringWithFormat:@" [%@%@]", MSTriggersOn() ? @"" : @"triggers off ", MSRumbleOn() ? @"" : @"vibration off"]);
    ta = g_trigAsked; ts = g_trigSent; ra = g_rumAsked; rs = g_rumSent; om = g_fxOffMain;
}
static void MSHookControllerEffects(void) {                      /* main thread, once */
    if (MSCfgD(@"EffectsGuard", 1) == 0) { MSLogf(@"controller effects: guard off (EffectsGuard = NO)"); return; }
    MSHookTriggerClass(NSClassFromString(@"GCDualSenseAdaptiveTrigger"));
    Class co = NSClassFromString(@"ControllerObserver");
    Method m = co ? class_getInstanceMethod(co, NSSelectorFromString(@"triggerHapticsForHapticEngine:intensity:player:")) : NULL;
    if (m) { g_origRumble = method_setImplementation(m, (IMP)ms_rumble); MSLogf(@"controller effects: rumble limited"); }
    else MSLogf(@"controller effects: game's rumble method not found - left alone");
    for (GCController *c in GCController.controllers) if (!c.isSnapshot) MSTrigResetPad(c);
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        GCController *c = n.object; if (c.isSnapshot) return;
        MSMainAsync(^{ MSTrigResetPad(c); });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        MSMainAsync(^{ MSTrigAllOff(); });
    }];
    MSLogf(@"controller effects: vibration %@, adaptive triggers %@", MSRumbleOn() ? @"on" : @"off", MSTriggersOn() ? @"on" : @"off");
}

/* ---------------------------------------------------------------- phone rumble (touch controls)
 * The game rumbles a controller through GameController + CoreHaptics: controller.haptics -> createEngineWithLocality:
 * -> a CHHapticEngine it plays its own patterns on (2.5: Haptics_internal m_hapticsEngine / m_hapticsPlayer; 2.3.1:
 * ControllerObserver). The on-screen controller is a snapshot with no haptics, so with touch controls nothing rumbled.
 * Now the on-screen controller's haptics hand out engines on the PHONE's Taptic Engine: the game's own rumble
 * (explosions, gunfire, crashes) plays on the phone, as on a controller. A real controller takes over from the
 * on-screen one (the game then rumbles that controller) and the phone engines are stopped. Start screen "Phone
 * vibration" (CyPortPhoneRumble, default on) / plist PhoneRumble = NO: off. */
static BOOL MSPhoneRumbleOn(void) { id v = MSConfig()[@"PhoneRumble"]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : MSPref(@"CyPortPhoneRumble", 1) != 0; }
/* g_phoneEngines (declared above): engines handed to the game (weak) */
@interface MSPhoneHaptics : NSObject @end
@implementation MSPhoneHaptics
- (NSSet *)supportedLocalities { return [NSSet setWithObjects:GCHapticsLocalityDefault, GCHapticsLocalityAll, GCHapticsLocalityHandles, GCHapticsLocalityLeftHandle, GCHapticsLocalityRightHandle, nil]; }
- (id)createEngineWithLocality:(NSString *)locality {
    static void *ch; if (!ch) ch = dlopen("/System/Library/Frameworks/CoreHaptics.framework/CoreHaptics", RTLD_LAZY);
    Class E = NSClassFromString(@"CHHapticEngine"); if (!E) return nil;
    id caps = [E respondsToSelector:@selector(capabilitiesForHardware)] ? ((id (*)(id, SEL))objc_msgSend)(E, @selector(capabilitiesForHardware)) : nil;
    if (caps && ![[caps valueForKey:@"supportsHaptics"] boolValue]) { MSLogf(@"phone rumble: this phone has no Taptic Engine"); return nil; }
    NSError *e = nil;
    id eng = ((id (*)(id, SEL, NSError **))objc_msgSend)([E alloc], NSSelectorFromString(@"initAndReturnError:"), &e);
    if (!eng) { MSLogf(@"phone rumble: no haptic engine (%@)", e.localizedDescription); return nil; }
    [eng setValue:@YES forKey:@"autoShutdownEnabled"];          /* idles down between effects: saves battery */
    [eng setValue:@YES forKey:@"playsHapticsOnly"];
    __weak id weng = eng;
    [eng setValue:^{ id x = weng; if (x) ((void (*)(id, SEL, id))objc_msgSend)(x, NSSelectorFromString(@"startWithCompletionHandler:"), nil); } forKey:@"resetHandler"];
    @synchronized (MSPhoneLock()) { if (!g_phoneEngines) g_phoneEngines = [NSHashTable weakObjectsHashTable]; [g_phoneEngines addObject:eng]; }
    static int n; if (n++ < 4) MSLogf(@"phone rumble: the game's rumble (%@) plays on the phone", locality);
    return eng;
}
@end
static void MSPhoneRumbleStopAll(void) {
    NSArray *es; @synchronized (MSPhoneLock()) { es = g_phoneEngines.allObjects; }
    for (id e in es) ((void (*)(id, SEL, id))objc_msgSend)(e, NSSelectorFromString(@"stopWithCompletionHandler:"), nil);
    if (es.count) MSLogf(@"phone rumble: stopped (a controller took over)");
}
static IMP g_origHaptics;
/* ---------------------------------------------------------------- controller rumble, 2.5 (CoreHaptics level)
 * 2.5 has no ControllerObserver (the 2.3.1 limiter above never ran): it makes a CHHapticEngine per controller
 * (controller.haptics -> createEngineWithLocality:) and drives pattern players with sendParameters:atTime:error: from
 * its game thread, every frame. Each call is a Bluetooth report to the controller: they queued up behind each other,
 * so rumble came late, and a stop waited behind old intensity updates - rumble ran on too long (tester + user report).
 * Now, for players on a controller's engine only:
 *  - all calls go to one serial queue per player, off the game thread (a slow Bluetooth send no longer stalls a frame);
 *  - intensity / sharpness updates are coalesced: only the newest one goes out, at most ~30 a second, a change to or
 *    from zero at once;
 *  - start / stop are sent at once, in order, and a stop drops any update still waiting;
 *  - times are "now" (CHHapticTimeImmediate): a time in the engine's future made effects start late.
 * "Controller vibration" off: nothing is sent (starts and updates). PadRumbleLimit = NO: the game's calls pass unchanged. */
@interface MSRumPlayer : NSObject { @public id params; BOOL want, queued; double lastAt; float lastI; dispatch_queue_t q; } @end
@implementation MSRumPlayer @end
static char g_padEngineKey, g_padPlayerKey;
static IMP g_oCreateEngine, g_oCreatePlayer, g_oCreateAdvPlayer;
typedef struct { Class c; IMP send, start, stop; } MSRumCls;           /* each player class keeps its own originals */
static MSRumCls g_rumCls[8]; static int g_rumClsN;
static MSRumCls *MSRumOrig(id o) {                                    /* per object: the first original of each method up the chain */
    static _Thread_local MSRumCls r; r = (MSRumCls){ 0 }; BOOL any = NO;
    for (Class c = object_getClass(o); c; c = class_getSuperclass(c))
        for (int i = 0; i < g_rumClsN; i++) if (g_rumCls[i].c == c) {
            if (!r.send) r.send = g_rumCls[i].send; if (!r.start) r.start = g_rumCls[i].start; if (!r.stop) r.stop = g_rumCls[i].stop; any = YES; }
    return any ? &r : NULL;
}
static _Atomic long long g_prAsked, g_prSent;
static BOOL MSPadRumbleLimitOn(void) { static int on = -1; if (on < 0) on = MSCfgD(@"PadRumbleLimit", 1) != 0; return on; }
static float MSRumIntensity(NSArray *params, BOOL *has) {
    static NSString *ik; if (!ik) { NSString *__strong *k = (NSString *__strong *)dlsym(RTLD_DEFAULT, "CHHapticDynamicParameterIDHapticIntensityControl"); ik = k ? *k : @"HapticIntensityControl"; }
    float v = 0; *has = NO;
    if ([params isKindOfClass:NSArray.class]) for (id p in params) if ([[p valueForKey:@"parameterID"] isEqual:ik]) { v = [[p valueForKey:@"value"] floatValue]; *has = YES; }
    return v;
}
static void MSRumSendNow(id player, MSRumPlayer *st) {          /* on st->q */
    id ps = st->params; st->want = NO; if (!ps) return;
    if (!MSRumbleOn()) return;                                   /* "Controller vibration" off: nothing goes out */
    BOOL has; st->lastI = MSRumIntensity(ps, &has); st->lastAt = CACurrentMediaTime(); g_prSent++;
    NSError *e = nil; ((BOOL (*)(id, SEL, id, double, NSError **))MSRumOrig(player)->send)(player, NSSelectorFromString(@"sendParameters:atTime:error:"), ps, 0, &e);
}
static void MSRumPump(id player, MSRumPlayer *st) {             /* on st->q */
    if (!st->want) { st->queued = NO; return; }
    BOOL has; float i = MSRumIntensity(st->params, &has);
    double wait = 1 / 30.0 - (CACurrentMediaTime() - st->lastAt);
    BOOL edge = has && ((i <= 0.001f) != (st->lastI <= 0.001f));  /* starts or stops: no waiting */
    if (wait > 0 && !edge) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), st->q, ^{ MSRumPump(player, st); });
        return;
    }
    st->queued = NO; MSRumSendNow(player, st);
}
static BOOL ms_rumSendParams(id self, SEL _cmd, id params, double t, NSError **err) {
    MSRumPlayer *st = objc_getAssociatedObject(self, &g_padPlayerKey);
    MSRumCls *oc = MSRumOrig(self); if (!oc || !oc->send) return NO;
    if (!st) return ((BOOL (*)(id, SEL, id, double, NSError **))oc->send)(self, _cmd, params, t, err);   /* phone / not ours */
    g_prAsked++;
    static int n; if (n++ < 6) { BOOL h; MSLogf(@"controller rumble: game update intensity %.2f at time %.3f (%@ thread)", MSRumIntensity(params, &h), t, NSThread.isMainThread ? @"main" : @"game"); }
    id wself = self;   /* strong: weak refs to some framework objects read back nil */
    dispatch_async(st->q, ^{
        id pl = wself; if (!pl) return;
        st->params = params; st->want = YES;
        if (!st->queued) { st->queued = YES; MSRumPump(pl, st); }
    });
    return YES;
}
static BOOL ms_rumStartAt(id self, SEL _cmd, double t, NSError **err) {
    MSRumPlayer *st = objc_getAssociatedObject(self, &g_padPlayerKey);
    MSRumCls *oc = MSRumOrig(self); if (!oc || !oc->start) return NO; IMP startImp = oc->start;
    if (!st) return ((BOOL (*)(id, SEL, double, NSError **))oc->start)(self, _cmd, t, err);
    static int n; if (n++ < 4) MSLogf(@"controller rumble: game starts an effect at time %.3f - sent now", t);
    id wself = self;   /* strong: weak refs to some framework objects read back nil */
    dispatch_async(st->q, ^{ id pl = wself; if (!pl) return; NSError *e = nil;
        if (MSRumbleOn()) ((BOOL (*)(id, SEL, double, NSError **))startImp)(pl, _cmd, 0, &e); });
    return YES;
}
static BOOL ms_rumStopAt(id self, SEL _cmd, double t, NSError **err) {
    MSRumPlayer *st = objc_getAssociatedObject(self, &g_padPlayerKey);
    MSRumCls *oc = MSRumOrig(self); if (!oc || !oc->stop) return NO; IMP stopImp = oc->stop;
    if (!st) return ((BOOL (*)(id, SEL, double, NSError **))oc->stop)(self, _cmd, t, err);
    id wself = self;   /* strong: weak refs to some framework objects read back nil */
    dispatch_async(st->q, ^{ id pl = wself; if (!pl) return; NSError *e = nil;
        st->want = NO; st->lastI = 0;                             /* updates still waiting are dropped */
        ((BOOL (*)(id, SEL, double, NSError **))stopImp)(pl, _cmd, 0, &e); });
    return YES;
}
static void MSRumHookPlayerClass(Class c) {
    static NSMutableSet *done; if (!done) done = [NSMutableSet set];
    @synchronized (done) {
        if (!c || [done containsObject:c] || g_rumClsN >= 8) return; [done addObject:c];
        /* only methods this class has itself; an inherited one is covered when its own class is hooked */
        MSRumCls rc = { c, NULL, NULL, NULL };
        unsigned n = 0; Method *own = class_copyMethodList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            SEL sl = method_getName(own[i]);
            if (sl == NSSelectorFromString(@"sendParameters:atTime:error:")) rc.send = method_setImplementation(own[i], (IMP)ms_rumSendParams);
            else if (sl == NSSelectorFromString(@"startAtTime:error:")) rc.start = method_setImplementation(own[i], (IMP)ms_rumStartAt);
            else if (sl == NSSelectorFromString(@"stopAtTime:error:")) rc.stop = method_setImplementation(own[i], (IMP)ms_rumStopAt);
        }
        free(own);
        if (!rc.send && !rc.start && !rc.stop) { Class sup = class_getSuperclass(c); [done removeObject:c]; MSRumHookPlayerClass(sup); return; }
        g_rumCls[g_rumClsN++] = rc;
        MSLogf(@"controller rumble: limiting %@", NSStringFromClass(c));
    }
}
static id MSRumMarkPlayer(id engine, id player) {
    if (!player || !objc_getAssociatedObject(engine, &g_padEngineKey)) return player;
    MSRumPlayer *st = [MSRumPlayer new]; st->q = dispatch_queue_create("controller-rumble", DISPATCH_QUEUE_SERIAL); st->lastI = 0;
    objc_setAssociatedObject(player, &g_padPlayerKey, st, OBJC_ASSOCIATION_RETAIN);
    MSRumHookPlayerClass(object_getClass(player));
    return player;
}
static id ms_createPlayer(id self, SEL _cmd, id pattern, NSError **err) {
    return MSRumMarkPlayer(self, ((id (*)(id, SEL, id, NSError **))g_oCreatePlayer)(self, _cmd, pattern, err));
}
static id ms_createAdvPlayer(id self, SEL _cmd, id pattern, NSError **err) {
    return MSRumMarkPlayer(self, ((id (*)(id, SEL, id, NSError **))g_oCreateAdvPlayer)(self, _cmd, pattern, err));
}
static id ms_createEngine(id self, SEL _cmd, NSString *loc) {
    id e = ((id (*)(id, SEL, id))g_oCreateEngine)(self, _cmd, loc);
    if (!e) return e;
    objc_setAssociatedObject(e, &g_padEngineKey, @YES, OBJC_ASSOCIATION_RETAIN);
    static NSMutableSet *done; if (!done) done = [NSMutableSet set];
    Class c = object_getClass(e);
    @synchronized (done) { if (![done containsObject:c]) { [done addObject:c]; Method m;
        if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"createPlayerWithPattern:error:")))) g_oCreatePlayer = method_setImplementation(m, (IMP)ms_createPlayer);
        if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"createAdvancedPlayerWithPattern:error:")))) g_oCreateAdvPlayer = method_setImplementation(m, (IMP)ms_createAdvPlayer); } }
    static int n; if (n++ < 4) MSLogf(@"controller rumble: the game made a rumble engine on the controller (%@)", loc);
    return e;
}
static void MSRumHookHapticsObject(id h) {                       /* a real controller's GCDeviceHaptics */
    if (!h || !MSPadRumbleLimitOn() || [h isKindOfClass:MSPhoneHaptics.class]) return;
    static Class done; Class c = object_getClass(h); if (c == done) return;
    Method m = class_getInstanceMethod(c, @selector(createEngineWithLocality:));
    if (m && method_getImplementation(m) != (IMP)ms_createEngine) { g_oCreateEngine = method_setImplementation(m, (IMP)ms_createEngine); done = c; }
}
static void MSRumReport(void) {
    static long long a, sn; if (g_prAsked == a) return;
    MSLogf(@"controller rumble: %lld updates from the game, %lld sent to the controller (newest only, <= 30/s)", g_prAsked - a, g_prSent - sn);
    a = g_prAsked; sn = g_prSent;
}
static id ms_haptics(GCController *self, SEL _cmd) {
    if (self == g_vpad) {
        if (g_realPad || !MSPhoneRumbleOn()) return nil;
        static MSPhoneHaptics *ph; if (!ph) ph = [MSPhoneHaptics new];
        return ph;
    }
    id h = g_origHaptics ? ((id (*)(id, SEL))g_origHaptics)(self, _cmd) : nil;
    MSRumHookHapticsObject(h);
    return h;
}

static void MSTouchPadCreate(UIWindowScene *sc) {                 /* main thread, before the game's main() */
    MSAutoKeys();
    if ([MSConfig()[@"TouchControls"] isEqual:@NO]) return;
    /* The virtual gamepad used to be off: the main-menu crash looked tied to it, but that was the libcurl stub
       (requests never completed). VirtualController = NO gives the keyboard-only pad. */
    if ([MSConfig()[@"VirtualController"] isEqual:@NO]) MSLogf(@"touch pad: keyboard/mouse mode (no virtual controller)");
    else {
        g_vpad = [GCController controllerWithExtendedGamepad];
        g_pad = g_vpad.extendedGamepad;
        if (g_pad) MSHookGamepadHandlers();
        if (!g_pad) { MSLogf(@"touch pad: no virtual controller"); g_vpad = nil; g_vpad = nil; }
        g_vpad.playerIndex = GCControllerPlayerIndex1;
        Method m = class_getClassMethod(GCController.class, @selector(controllers));
        g_origControllers = method_setImplementation(m, (IMP)ms_controllers);
        MSLogf(@"touch pad: snapshot controller category was %@ / vendor %@", g_vpad.productCategory, g_vpad.vendorName);
        Method pc = class_getInstanceMethod(GCController.class, @selector(productCategory));
        if (pc) g_origCategory = method_setImplementation(pc, (IMP)ms_productCategory);
        Method vn = class_getInstanceMethod(GCController.class, @selector(vendorName));
        if (vn) g_origVendor = method_setImplementation(vn, (IMP)ms_vendorName);
        Method eg = class_getInstanceMethod(GCController.class, @selector(extendedGamepad));
        g_origExtGamepad = method_setImplementation(eg, (IMP)ms_extendedGamepad);
        Method pp = class_getInstanceMethod(GCController.class, @selector(physicalInputProfile));
        if (pp) g_origPhys = method_setImplementation(pp, (IMP)ms_physicalInputProfile);
        Method hp = class_getInstanceMethod(GCController.class, @selector(haptics));
        if (hp) g_origHaptics = method_setImplementation(hp, (IMP)ms_haptics);
        MSLogf(@"phone rumble: %@", MSPhoneRumbleOn() ? @"on with touch controls" : @"off (Phone vibration switch)");
        Method cur = class_getClassMethod(GCController.class, @selector(current));
        if (cur) g_origCurrent = method_setImplementation(cur, (IMP)ms_current);
    }
    g_padWin = sc ? [[MSPadWindow alloc] initWithWindowScene:sc] : [[MSPadWindow alloc] initWithFrame:MSPhoneScreen().bounds];
    g_padWin.windowLevel = UIWindowLevelNormal + 1; g_padWin.backgroundColor = UIColor.clearColor;
    g_padWin.rootViewController = [MSPadVC new]; g_padWin.rootViewController.view.backgroundColor = UIColor.clearColor;
    MSPadView *pv = [[MSPadView alloc] initWithFrame:g_padWin.rootViewController.view.bounds];
    [g_padWin.rootViewController.view addSubview:pv]; g_padWin.hidden = NO;
    /* tell the game a controller arrived once it's running (it also finds it in +controllers); a real controller takes
       over from the virtual one: the game sees the virtual pad disconnect, and connect again when the real one leaves */
    if (g_vpad) {
        g_realPad = MSRealControllerConnected();
        static long long gen;                         /* bumps on every connect/disconnect: a pending "gone" check sees newer news */
        void (^update)(void) = ^{
            BOOL real = MSRealControllerConnected(); if (real == g_realPad) return;
            g_realPad = real;
            for (GCControllerElement *el in g_pad.allElements) if ([el isKindOfClass:GCControllerButtonInput.class]) [(GCControllerButtonInput *)el setValue:0];
            [g_pad.leftThumbstick setValueForXAxis:0 yAxis:0]; [g_pad.rightThumbstick setValueForXAxis:0 yAxis:0]; [g_pad.dpad setValueForXAxis:0 yAxis:0];
            [NSNotificationCenter.defaultCenter postNotificationName:(real ? GCControllerDidDisconnectNotification : GCControllerDidConnectNotification) object:g_vpad];
            MSLogf(real ? @"real controller connected: on-screen controller withdrawn" : @"real controller gone: on-screen controller back");
            if (real) MSPhoneRumbleStopAll();
        };
        for (NSString *n in @[ GCControllerDidConnectNotification, GCControllerDidDisconnectNotification ])
            [NSNotificationCenter.defaultCenter addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *x) {
                if (x.object == g_vpad) return;
                GCController *c = x.object; MSLogf(@"controller %@: %@ (%@)", [x.name containsString:@"Disconnect"] ? @"disconnected" : @"connected", c.vendorName, c.productCategory);
                BOOL gone = [x.name containsString:@"Disconnect"]; long long my = ++gen;
                if (!gone && c.extendedGamepad) g_realGP = c.extendedGamepad;
                /* connect: withdraw the on-screen pad right now, inside this notification - this observer was added before
                   the game's, so the game sees "virtual pad gone" before "real pad here" and makes the real one active
                   (before, the virtual pad's disconnect came a frame later and sometimes left the game with no pad).
                   disconnect: Bluetooth pads drop out for a second now and then (tester log: gone/back within 1-2 s), so
                   the on-screen pad only comes back if the real one stays away for 2.5 s. */
                if (!gone) { if (NSThread.isMainThread) update(); MSMainAsync(update); return; }   /* 2nd: in case the list didn't have it yet */
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    if (my == gen) MSMainAsync(update);
                });
            }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            while (g_frames < 60) usleep(200000);
            sleep(2);
            MSMainAsync(^{
                /* A pad that was already connected when the game started is never picked up: the game only hooks up
                   controllers it gets a connect notification for (tester: stuck at "press space to continue" until
                   the pad was unplugged and plugged in again). Same cure as for the virtual pad: tell it now. */
                if (g_realPad) {
                    MSLogf(@"touch pad: real controller present, virtual one stays out");
                    if (g_realHandlerSeen) return;
                    NSArray *all = ((NSArray *(*)(id, SEL))g_origControllers)(GCController.class, @selector(controllers));
                    for (GCController *c in all) if (!c.isSnapshot && c.extendedGamepad) {
                        g_realGP = c.extendedGamepad;
                        [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:c];
                        MSLogf(@"controller: told the game about %@, connected before it started", c.vendorName);
                    }
                    return;
                }
                [NSNotificationCenter.defaultCenter postNotificationName:GCControllerDidConnectNotification object:g_vpad];
                MSLogf(@"touch pad: virtual controller connected");
            });
        });
    }
    MSLogf(@"touch pad ready (L3=%d R3=%d View=%d)", g_pad.leftThumbstickButton != nil,
           g_pad.rightThumbstickButton != nil, g_pad.buttonOptions != nil);
}

static IMP g_oCBPresent, g_oDrPresent, g_oCBPresentMin, g_oDrPresentMin, g_oCBCommit;
/* GPU busy time: for 1 s every 30 s each committed command buffer reports its GPU start/end; the merged intervals
   say how much of that second the GPU was working (logged as "gpu: busy N%"). GPUSampler = NO turns it off. */
static _Atomic BOOL g_gpuSampling; static os_unfair_lock g_gpuLock = OS_UNFAIR_LOCK_INIT;
static double g_gpuIv[4096][2]; static int g_gpuN;
static char g_mirrorKey; static BOOL g_gpuSamplerOn;
static _Atomic int g_mirrorBusy;
/* render thread, right after the game committed a command buffer that presents: copy its picture to the phone's layer.
   A command buffer on the same queue runs after the game's, so the copy sees the finished frame. Skipped while two
   copies are still on the GPU (never holds the game up). */
static void MSMirrorFrame(id<MTLCommandBuffer> cb, id<CAMetalDrawable> d) {
    CAMetalLayer *ml = g_mirrorLayer; id<MTLTexture> src = d.texture;
    if (!ml || !src || src.framebufferOnly || src.sampleCount != 1 || g_mirrorBusy >= 2) return;
    @try {
        CGSize sz = CGSizeMake(src.width, src.height);
        if (!CGSizeEqualToSize(ml.drawableSize, sz) || ml.pixelFormat != src.pixelFormat) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            ml.pixelFormat = src.pixelFormat; ml.drawableSize = sz;
            [CATransaction commit];
            MSLogf(@"TV out: mirroring %lux%lu (pixel format %lu) to the phone", (unsigned long)src.width, (unsigned long)src.height, (unsigned long)src.pixelFormat);
        }
        id<CAMetalDrawable> md = ((id (*)(id, SEL))g_origNextDrawable)(ml, @selector(nextDrawable));
        if (!md || md.texture.width != src.width || md.texture.height != src.height) return;
        id<MTLCommandBuffer> c2 = [cb.commandQueue commandBuffer]; if (!c2) return;
        id<MTLBlitCommandEncoder> b = [c2 blitCommandEncoder]; [b copyFromTexture:src toTexture:md.texture]; [b endEncoding];
        ((void (*)(id, SEL, id))g_oCBPresent)(c2, @selector(presentDrawable:), md);
        g_mirrorBusy++; [c2 addCompletedHandler:^(id<MTLCommandBuffer> x) { g_mirrorBusy--; }];
        [c2 commit];
    } @catch (NSException *e) {
        static int n; if (n++ < 3) MSLogf(@"TV out: mirror failed: %@ - phone stays black", e.reason);
        g_mirrorOn = NO;
    }
}
/* GPU breakdown (read only, only during the GPU sampler's 1 s every 30 s): render passes per frame and how many
   attachments they load from / store to memory. On the phone's tile-based GPU every load/store of a whole image is
   memory traffic; a Mac build doesn't care. Command buffer labels (when the engine sets them) get their GPU time.
   Appended to the "gpu: busy" line. GPUBreakdown = NO turns it off. */
static IMP g_oCBRenderEnc; static _Atomic long long g_rpPasses, g_rpLoads, g_rpStores, g_rpAtt, g_rpBytes, g_rpMSAA;
static NSMutableDictionary<NSString *, NSNumber *> *g_rpSizes, *g_cbLabels;   /* under g_gpuLock */
static int MSBytesPerPixel(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatA8Unorm: case MTLPixelFormatStencil8: return 1;
        case MTLPixelFormatR16Float: case MTLPixelFormatR16Unorm: case MTLPixelFormatRG8Unorm: case MTLPixelFormatDepth16Unorm: return 2;
        case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRG32Float: return 8;
        case MTLPixelFormatRGBA32Float: return 16;
        case MTLPixelFormatDepth32Float_Stencil8: return 5;
        default: return 4;
    }
}
static void MSRPAtt(MTLRenderPassAttachmentDescriptor *a, NSMutableString *key) {
    id<MTLTexture> t = a.texture; if (!t) return;
    g_rpAtt++; if (t.sampleCount > 1) g_rpMSAA++;
    long long b = (long long)t.width * t.height * MSBytesPerPixel(t.pixelFormat) * MAX(1, (int)t.sampleCount);
    BOOL ld = a.loadAction == MTLLoadActionLoad, st = a.storeAction == MTLStoreActionStore || a.storeAction == MTLStoreActionStoreAndMultisampleResolve;
    if (ld) { g_rpLoads++; g_rpBytes += b; } if (st) { g_rpStores++; g_rpBytes += b; }
    if (ld || st) [key appendFormat:@"%s%lux%lu:%s%s ", key.length ? "" : "", (unsigned long)t.width, (unsigned long)t.height, ld ? "L" : "", st ? "S" : ""];
    /* small targets (the ~25 64x64 store-only passes a city frame, origin unknown): their pixel format, type, slices
       and the engine's label if it set one */
    if ((ld || st) && t.width <= 128 && t.height <= 128)
        [key appendFormat:@"[fmt %lu type %lu x%lu%@] ", (unsigned long)t.pixelFormat, (unsigned long)t.textureType, (unsigned long)MAX(t.arrayLength, t.depth),
                          t.label.length ? [@" " stringByAppendingString:[t.label substringToIndex:MIN(t.label.length, (NSUInteger)24)]] : @""];
}
static id ms_cbRenderEnc(id self, SEL c, MTLRenderPassDescriptor *d) {
    if (g_gpuSampling && d) {
        g_rpPasses++; NSMutableString *k = [NSMutableString string];
        for (int i = 0; i < 8; i++) MSRPAtt(d.colorAttachments[i], k);
        MSRPAtt(d.depthAttachment, k);
        if (d.stencilAttachment.texture != d.depthAttachment.texture) MSRPAtt(d.stencilAttachment, k);
        if (k.length) { os_unfair_lock_lock(&g_gpuLock); if (g_rpSizes.count < 400) g_rpSizes[k] = @(g_rpSizes[k].intValue + 1); os_unfair_lock_unlock(&g_gpuLock); }
    }
    return ((id (*)(id, SEL, id))g_oCBRenderEnc)(self, c, d);
}
static NSString *MSGPUBreakdown(long long frames) {
    if (!g_oCBRenderEnc || frames <= 0) return @"";
    os_unfair_lock_lock(&g_gpuLock); NSDictionary *sz = [g_rpSizes copy], *lb = [g_cbLabels copy]; os_unfair_lock_unlock(&g_gpuLock);
    NSArray *top = [sz keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
    NSMutableArray *ts = [NSMutableArray array]; for (NSString *k in top) { if (ts.count >= 6) break; [ts addObject:[NSString stringWithFormat:@"%.1fx %@", [sz[k] doubleValue] / frames, k]]; }
    NSArray *tl = [lb keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
    NSMutableArray *ls = [NSMutableArray array]; for (NSString *k in tl) { if (ls.count >= 6) break; [ls addObject:[NSString stringWithFormat:@"%@ %.1f ms", k, 1000 * [lb[k] doubleValue] / frames]]; }
    return [NSString stringWithFormat:@" | per frame: %.1f render passes, %.1f attachments (%.1f MSAA), %.1f loads + %.1f stores = %.0f MB memory traffic | busiest: %@%@",
            (double)g_rpPasses / frames, (double)g_rpAtt / frames, (double)g_rpMSAA / frames, (double)g_rpLoads / frames, (double)g_rpStores / frames,
            g_rpBytes / (double)frames / 1048576.0, [ts componentsJoinedByString:@", "], ls.count ? [@" | labels: " stringByAppendingString:[ls componentsJoinedByString:@", "]] : @""];
}
static void ms_cbCommit(id self, SEL c) {
    id md = nil;
    if (g_mirrorOn && g_oCBPresent && (md = objc_getAssociatedObject(self, &g_mirrorKey)))
        objc_setAssociatedObject(self, &g_mirrorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (g_gpuSampling) {
        [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> b) {
            CFTimeInterval a = b.GPUStartTime, e = b.GPUEndTime; if (e <= a || a <= 0) return;
            NSString *lab = g_oCBRenderEnc ? b.label : nil;
            os_unfair_lock_lock(&g_gpuLock); if (g_gpuN < 4096) { g_gpuIv[g_gpuN][0] = a; g_gpuIv[g_gpuN][1] = e; g_gpuN++; }
            if (lab.length && g_cbLabels.count < 200) g_cbLabels[lab] = @(g_cbLabels[lab].doubleValue + (e - a));
            os_unfair_lock_unlock(&g_gpuLock);
        }];
    }
    ((void (*)(id, SEL))g_oCBCommit)(self, c);
    if (md) MSMirrorFrame(self, md);
}
static int MSCmpIv(const void *x, const void *y) { double a = ((const double *)x)[0], b = ((const double *)y)[0]; return a < b ? -1 : a > b; }
static NSString *MSGPUSample(void) {                    /* progress thread: blocks ~1.2 s */
    if (!g_oCBCommit || !g_gpuSamplerOn) return nil;
    os_unfair_lock_lock(&g_gpuLock); g_gpuN = 0;
    if (!g_rpSizes) { g_rpSizes = [NSMutableDictionary dictionary]; g_cbLabels = [NSMutableDictionary dictionary]; }
    [g_rpSizes removeAllObjects]; [g_cbLabels removeAllObjects]; os_unfair_lock_unlock(&g_gpuLock);
    g_rpPasses = g_rpLoads = g_rpStores = g_rpAtt = g_rpBytes = g_rpMSAA = 0;
    long long f0 = g_frames; double t0 = CACurrentMediaTime(); g_gpuSampling = YES; usleep(1000000); g_gpuSampling = NO;
    double t1 = CACurrentMediaTime(); long long frames = g_frames - f0; usleep(200000);     /* late completions */
    os_unfair_lock_lock(&g_gpuLock); int n = g_gpuN; static double iv[4096][2]; memcpy(iv, g_gpuIv, sizeof(double) * 2 * n); os_unfair_lock_unlock(&g_gpuLock);
    if (!n || !frames) return nil;
    qsort(iv, n, sizeof iv[0], MSCmpIv);
    double busy = 0, cs = iv[0][0], ce = iv[0][1];
    for (int i = 1; i < n; i++) { if (iv[i][0] > ce) { busy += ce - cs; cs = iv[i][0]; ce = iv[i][1]; } else if (iv[i][1] > ce) ce = iv[i][1]; }
    busy += ce - cs;
    int pace = g_paceFPS;
    if (g_pointerLocked && pace > 0 && g_paceT > 0 && fabs(frames / (t1 - t0) - pace) < 0.15 * pace) {   /* gameplay, held to a step and keeping it */
        g_gpuPrevMs = g_gpuFrameMs; g_gpuPrevPace = g_gpuFramePace; g_gpuPrevAt = g_gpuFrameAt;
        g_gpuFrameMs = 1000 * busy / frames; g_gpuFramePace = pace; g_gpuFrameAt = CACurrentMediaTime();
    }
    return [NSString stringWithFormat:@"gpu: busy %.0f%% of the last second (%.1f ms per frame, %lld frames, %d command buffers)%@",
            100 * busy / (t1 - t0), 1000 * busy / frames, frames, n, MSGPUBreakdown(frames)];
}
/* 120 Hz. iOS runs the screen at 60 Hz for a Metal layer unless something in the app asks for more with a display
 * link's preferredFrameRateRange (the Info.plist key alone only allows it). The Mac game never asks, so menus stopped
 * at exactly 60 with VSync 120 / Off, and VSync 40 gave 30. The game's present calls say what it wants
 * (afterMinimumDuration = its VSync cap, plain present = uncapped); unless that fits 60 Hz a display link on its own
 * thread asks for 120 Hz, otherwise it is paused (no extra refreshes at 30/60). HighRefresh = NO turns it off. */
@interface MSRefreshTicker : NSObject @end
@implementation MSRefreshTicker
- (void)tick:(CADisplayLink *)l { }
- (void)check:(NSTimer *)t {
    CADisplayLink *l = t.userInfo; double pn = MSPaceNow(), d = pn > 0 ? pn : g_gameMinDur;
    /* 60 Hz only fits caps that divide 60 (60, 30, 20): VSync 40 (25 ms) fell back to 33 ms = 30 FPS. Anything else -
       40, 120, uncapped, a custom Max FPS - gets 120 Hz, where 25 ms is exactly 3 refreshes. */
    int fps = d > 0 ? (int)lround(1 / d) : 0;
    BOOL fits60 = fps > 0 && fps <= 60 && fabs(60.0 / fps - lround(60.0 / fps)) < 0.05;
    BOOL want = d >= 0 && !fits60 && !g_inBackground;
    if (l.paused == !want) return;
    l.paused = !want;
    MSLogf(@"screen: %@ (game cap %@)", want ? @"asking for 120 Hz" : @"back to the normal refresh rate", fps ? [NSString stringWithFormat:@"%d FPS", fps] : @"none");
}
@end
static void MSStartRefreshTicker(void) {
    double mxf; MacShimScreenInfo(0, 0, 0, &mxf);
    if ([MSConfig()[@"HighRefresh"] isEqual:@NO] || mxf <= 60) return;
    NSThread *th = [[NSThread alloc] initWithBlock:^{
        MSRefreshTicker *k = [MSRefreshTicker new];
        CADisplayLink *l = [CADisplayLink displayLinkWithTarget:k selector:@selector(tick:)];
        NSInteger mx = (NSInteger)mxf;
        l.preferredFrameRateRange = CAFrameRateRangeMake(80, mx, mx); l.paused = YES;
        [l addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
        [NSRunLoop.currentRunLoop addTimer:[NSTimer timerWithTimeInterval:0.5 target:k selector:@selector(check:) userInfo:l repeats:YES] forMode:NSRunLoopCommonModes];
        [NSRunLoop.currentRunLoop run];
    }];
    th.name = @"CyPort.refresh"; th.qualityOfService = NSQualityOfServiceUtility; [th start];
}
/* The game's cap is an exact multiple of the refresh (40 FPS = 25.0 ms = 3 refreshes at 120 Hz); with the usual
   timing jitter some frames just missed it and waited a 4th refresh: VSync 40 showed 37-39 FPS. 2 ms less still lands
   on the same refresh (one refresh is >= 8.3 ms) without missing it. */
static CFTimeInterval MSCapMargin(CFTimeInterval t) {
    static int on = -1; if (on < 0) on = MSCfgD(@"CapMargin", 1) != 0;
    return on && t > 0.004 ? t - 0.002 : t;
}
/* Metal's presentDrawable:afterMinimumDuration: calls the drawable's presentAfterMinimumDuration: itself, so both hooks
   ran for one frame (margin taken twice, log said "cap 43"). The command buffer path marks its drawables. */
static char g_capKey;
/* what the screen really did: for 2 s every 30 s each presented frame reports when it reached the screen; logged as
   "shown: N frames, every 8 ms x a, 17 ms x b, ..." (counts per number of 120 Hz refreshes between frames) */
static _Atomic BOOL g_shownSampling; static os_unfair_lock g_shownLock = OS_UNFAIR_LOCK_INIT;
static double g_shownLast; static int g_shownHist[7];
static void MSShownWatch(id<MTLDrawable> d) {
    static double next; double now = CACurrentMediaTime();
    if (!g_shownSampling) {
        if (now < next || MSCfgD(@"ShownSampler", 1) == 0) return;
        next = now + 30; g_shownSampling = YES; g_shownLast = 0; memset(g_shownHist, 0, sizeof g_shownHist);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                os_unfair_lock_lock(&g_shownLock); int h[7]; memcpy(h, g_shownHist, sizeof h); os_unfair_lock_unlock(&g_shownLock);
                int n = 0; for (int i = 0; i < 7; i++) n += h[i];
                if (n) MSLogf(@"shown: %d frames, every 8 ms x%d, 17 ms x%d, 25 ms x%d, 33 ms x%d, 42 ms x%d, longer x%d (game cap %.1f ms)",
                              n, h[1], h[2], h[3], h[4], h[5], h[6] + h[0], 1000 * (double)g_gameMinDur);
            });
            g_shownSampling = NO;
        });
    }
    if (![(id)d respondsToSelector:@selector(addPresentedHandler:)]) return;
    [d addPresentedHandler:^(id<MTLDrawable> dr) {
        double t = dr.presentedTime; if (t <= 0) return;
        os_unfair_lock_lock(&g_shownLock);
        if (g_shownLast > 0) { long k = lround((t - g_shownLast) * 120); if (k < 0) k = 0; if (k > 6) k = 6; g_shownHist[k]++; }
        g_shownLast = t;
        os_unfair_lock_unlock(&g_shownLock);
    }];
}
static void ms_cbPresentMin(id self, SEL c, id d, CFTimeInterval t) {   /* the game's VSync setting uses this one */
    if (MSIsOverlayDrawable(d)) { ((void (*)(id, SEL, id, CFTimeInterval))g_oCBPresentMin)(self, c, d, t); return; }   /* CET overlay */
    g_gameMinDur = t; t = MSCapMargin(t); MSLowLatencyTrack(self);
    if (d) objc_setAssociatedObject(d, &g_capKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MSShownWatch(d);
    if (g_mirrorOn) objc_setAssociatedObject(self, &g_mirrorKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    double T = MSPaceNow(); static int said; if (!said++) MSLogf(@"frame pacing: game presents with presentDrawable:afterMinimumDuration: %.4f", (double)g_gameMinDur);
    ((void (*)(id, SEL, id, CFTimeInterval))g_oCBPresentMin)(self, c, d, T > 0 ? MAX(t, T - 0.002) : t);
}
static void ms_drPresentMin(id self, SEL c, CFTimeInterval t) {
    if (MSIsOverlayDrawable(self)) { ((void (*)(id, SEL, CFTimeInterval))g_oDrPresentMin)(self, c, t); return; }   /* CET overlay */
    if (objc_getAssociatedObject(self, &g_capKey)) { ((void (*)(id, SEL, CFTimeInterval))g_oDrPresentMin)(self, c, t); return; }
    g_gameMinDur = t; t = MSCapMargin(t); MSShownWatch(self);
    double T = MSPaceNow(); ((void (*)(id, SEL, CFTimeInterval))g_oDrPresentMin)(self, c, T > 0 ? MAX(t, T - 0.002) : t);
}
/* Uncapped (VSync Off): a plain present is treated by iOS as ordinary 60 Hz content - menus sat at exactly 60 while
   VSync 120 (an 8.3 ms cap) ran at 120. So "no cap" is passed on as "every refresh of the fastest screen rate", which
   is all the screen can show anyway. Uncapped = NO keeps the plain present. */
static CFTimeInterval MSUncappedDur(void) {
    static double dur = -1;
    if (dur < 0) { double f; MacShimScreenInfo(0, 0, 0, &f); NSInteger mx = (NSInteger)f; dur = MSCfgD(@"Uncapped", 1) != 0 && mx > 60 && ![MSConfig()[@"HighRefresh"] isEqual:@NO] ? 1.0 / mx : 0; }
    return dur;
}
static void ms_cbPresent(id self, SEL c, id d) {                /* -[MTLCommandBuffer presentDrawable:] */
    if (MSIsOverlayDrawable(d)) { ((void (*)(id, SEL, id))g_oCBPresent)(self, c, d); return; }   /* CET overlay */
    g_gameMinDur = 0; MSLowLatencyTrack(self);
    if (d) objc_setAssociatedObject(d, &g_capKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    MSShownWatch(d);
    if (g_mirrorOn) objc_setAssociatedObject(self, &g_mirrorKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    double T = MSPaceNow(); static int said; if (!said++) MSLogf(@"frame pacing: game presents with presentDrawable:");
    double U = MSUncappedDur();
    if (T > 0 || U > 0) ((void (*)(id, SEL, id, CFTimeInterval))(g_oCBPresentMin ?: class_getMethodImplementation(object_getClass(self), @selector(presentDrawable:afterMinimumDuration:))))(self, @selector(presentDrawable:afterMinimumDuration:), d, T > 0 ? T - 0.002 : MSCapMargin(U));
    else ((void (*)(id, SEL, id))g_oCBPresent)(self, c, d);
}
static void ms_drPresent(id self, SEL c) {                      /* -[CAMetalDrawable present] */
    if (MSIsOverlayDrawable(self)) { ((void (*)(id, SEL))g_oDrPresent)(self, c); return; }   /* CET overlay */
    if (objc_getAssociatedObject(self, &g_capKey)) { ((void (*)(id, SEL))g_oDrPresent)(self, c); return; }
    g_gameMinDur = 0; MSShownWatch(self);
    double T = MSPaceNow(); static int said; if (!said++) MSLogf(@"frame pacing: game presents with [drawable present]");
    double U = MSUncappedDur();
    if (T > 0 || U > 0) ((void (*)(id, SEL, CFTimeInterval))(g_oDrPresentMin ?: class_getMethodImplementation(object_getClass(self), @selector(presentAfterMinimumDuration:))))(self, @selector(presentAfterMinimumDuration:), T > 0 ? T - 0.002 : MSCapMargin(U));
    else ((void (*)(id, SEL))g_oDrPresent)(self, c);
}
static void MSInstallPacing(void) {
    if ([MSConfig()[@"FramePacing"] isEqual:@NO]) { MSLogf(@"frame pacing: off (FramePacing = NO)"); return; }
    Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    if (m && !g_origNextDrawable) g_origNextDrawable = method_setImplementation(m, (IMP)ms_nextDrawable);
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    Method p = cb ? class_getInstanceMethod(object_getClass(cb), @selector(presentDrawable:)) : NULL;
    Method cm = cb ? class_getInstanceMethod(object_getClass(cb), @selector(commit)) : NULL;
    g_gpuSamplerOn = ![MSConfig()[@"GPUSampler"] isEqual:@NO];
    if (cm && !g_oCBCommit && (g_gpuSamplerOn || MSCfgD(@"TVMirror", 1) != 0)) g_oCBCommit = method_setImplementation(cm, (IMP)ms_cbCommit);
    Method re = cb ? class_getInstanceMethod(object_getClass(cb), @selector(renderCommandEncoderWithDescriptor:)) : NULL;
    if (re && g_gpuSamplerOn && !g_oCBRenderEnc && MSCfgD(@"GPUBreakdown", 1) != 0) g_oCBRenderEnc = method_setImplementation(re, (IMP)ms_cbRenderEnc);
    /* opt-in (PassMerge = YES): on Cyberpunk's frames it never applies - passes are split by compute work and
       ping-pong between images (measured: 0 of ~130k passes per 30 s joinable); it stays for other games */
    MSPassMergeInstall(dev, MSCfgD(@"PassMerge", 0) != 0);
    Method pm = cb ? class_getInstanceMethod(object_getClass(cb), @selector(presentDrawable:afterMinimumDuration:)) : NULL;
    if (p && pm && !g_oCBPresent) { g_oCBPresent = method_setImplementation(p, (IMP)ms_cbPresent); g_oCBPresentMin = method_setImplementation(pm, (IMP)ms_cbPresentMin); }
    Class D = NSClassFromString(@"CAMetalDrawable"); Method dp = D ? class_getInstanceMethod(D, @selector(present)) : NULL;
    Method dpm = D ? class_getInstanceMethod(D, @selector(presentAfterMinimumDuration:)) : NULL;
    if (dp && dpm && !g_oDrPresent) { g_oDrPresent = method_setImplementation(dp, (IMP)ms_drPresent); g_oDrPresentMin = method_setImplementation(dpm, (IMP)ms_drPresentMin); }
    MSStartRefreshTicker();
    MSLogf(@"frame pacing hooks: nextDrawable %d, command buffer %@ %d, drawable %d", g_origNextDrawable != NULL, NSStringFromClass(object_getClass(cb)), g_oCBPresent != NULL, g_oDrPresent != NULL);
}
static void MSStatusCreate(void) {                    /* main thread, before the game's main() */
    MSInstallPacing();
    if ([MSConfig()[@"ShowStatus"] isEqual:@NO]) return;
    UIWindowScene *sc = MSAppScene();
    if (!sc) for (UIWindow *w in UIApplication.sharedApplication.windows) if (w.windowScene) { sc = w.windowScene; break; }
    g_statusWin = sc ? [[UIWindow alloc] initWithWindowScene:sc] : [[UIWindow alloc] initWithFrame:MSPhoneScreen().bounds];
    g_statusWin.windowLevel = UIWindowLevelAlert + 5; g_statusWin.userInteractionEnabled = NO;
    g_statusWin.backgroundColor = UIColor.clearColor; g_statusWin.rootViewController = [UIViewController new];
    g_statusWin.rootViewController.view.backgroundColor = UIColor.clearColor;
    CALayer *root = g_statusWin.rootViewController.view.layer; g_stRoot = root;
    UIEdgeInsets si = (sc.windows.firstObject ?: UIApplication.sharedApplication.windows.firstObject).safeAreaInsets;
    g_stPad = MAX(24, MAX(MAX(si.left, si.right), MAX(si.top, si.bottom)) + 12);
    g_stBg = [CALayer layer]; g_stBg.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1].CGColor; [root addSublayer:g_stBg];
    g_stTitle = MSTextLayer(20, NO, UIColor.whiteColor); g_stTitle.string = @"Loading Cyberpunk 2077…"; [g_stBg addSublayer:g_stTitle];
    g_stTrack = [CALayer layer]; g_stTrack.backgroundColor = [UIColor colorWithWhite:1 alpha:0.15].CGColor; g_stTrack.cornerRadius = 4; [g_stBg addSublayer:g_stTrack];
    g_stFill = [CALayer layer]; g_stFill.backgroundColor = [UIColor colorWithRed:0.98 green:0.93 blue:0.0 alpha:1].CGColor; g_stFill.cornerRadius = 4; g_stFill.anchorPoint = CGPointZero; [g_stTrack addSublayer:g_stFill];
    g_stHead = MSTextLayer(13, YES, [UIColor colorWithWhite:1 alpha:0.9]); [g_stBg addSublayer:g_stHead];
    g_stLog = MSTextLayer(10, YES, [UIColor colorWithWhite:1 alpha:0.6]); g_stLog.wrapped = YES; g_stLog.truncationMode = kCATruncationNone; [g_stBg addSublayer:g_stLog];
    g_statusWin.hidden = NO;
    MSTouchPadCreate(sc);
    MSStartReadProgress();
}
/* Engine allocators keep a 64-slot table at the start of each pool object: slot i = 32-bit hash of pthread_self() of
 * the thread that owns per-thread cache i (0x300 bytes each, at +0x100). Lookups compare only that hash. Two live
 * threads with one hash would share an unlocked cache. This watches all pool objects (StaticPoolStorage<...>::storage
 * -> object pointer & ~7) for duplicate hashes and slot use. */
static const uint64_t g_poolStorages[] = {
#include "poolstorages.inc"
};
/* the engine's hash of pthread_self() (CityHash-style; note the low word is shifted in 32 bits) */
static uint32_t MSEngineThreadHash(uint64_t x) {
    const uint64_t K = 0x9ddfea08eb382d69ULL;
    uint64_t hi = x >> 32, v = (uint64_t)(uint32_t)((uint32_t)x << 3) + 8;
    uint64_t a = (v ^ hi) * K;
    uint64_t b = (hi ^ (a >> 47) ^ a) * K;
    return (uint32_t)((b >> 47) ^ b) * 0xeb382d69u;
}
/* which slot of a pool's thread table each live thread maps to; flags two live threads on one slot */
static NSString *MSThreadSlots(uintptr_t storage, const char *name) {
    static intptr_t slide = -1;
    if (slide == -1) slide = MSGameSlide();
    uintptr_t obj = *(volatile uintptr_t *)(storage + slide) & ~(uintptr_t)7; if (!obj) return @"";
    volatile uint32_t *t = (volatile uint32_t *)obj; int used = 0; for (int i = 0; i < 64; i++) if (t[i]) used++;
    thread_act_array_t th; mach_msg_type_number_t n = 0; if (task_threads(mach_task_self(), &th, &n) != KERN_SUCCESS) return @"";
    int owner[64]; for (int i = 0; i < 64; i++) owner[i] = -1;
    NSMutableString *m = [NSMutableString stringWithFormat:@"%s: %d slots used;", name, used]; int clash = 0, mapped = 0;
    for (mach_msg_type_number_t k = 0; k < n; k++) {
        pthread_t pt = pthread_from_mach_thread_np(th[k]); if (!pt) continue;
        uint32_t h = MSEngineThreadHash((uint64_t)pt); int slot = -1;
        for (int i = 0; i < 64; i++) if (t[i] == h) { slot = i; break; }
        if (slot < 0) continue; mapped++;
        char nm[64] = ""; pthread_getname_np(pt, nm, sizeof nm);
        if (owner[slot] >= 0) { clash++; [m appendFormat:@" CLASH slot %d: threads %d and %u (%s, pthread %p)", slot, owner[slot], k, nm, pt]; }
        else owner[slot] = (int)k;
    }
    for (mach_msg_type_number_t k = 0; k < n; k++) mach_port_deallocate(mach_task_self(), th[k]);
    vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
    [m appendFormat:@" %d live threads mapped, %d clashes", mapped, clash];
    return m;
}
static NSString *MSThreadTables(BOOL *dup) {
    static intptr_t slide = -1;
    if (slide == -1) slide = MSGameSlide();
    uintptr_t seen[1024]; int ns = 0, maxUsed = 0, tables = 0; *dup = NO; NSMutableString *d = [NSMutableString string];
    for (size_t i = 0; i < sizeof g_poolStorages / sizeof *g_poolStorages; i++) {
        uintptr_t obj = *(volatile uintptr_t *)(g_poolStorages[i] + slide) & ~(uintptr_t)7;
        static int shown; if (shown < 12 && obj) { shown++; MSLogf(@"pool storage %#llx -> %#lx (raw %#lx)", g_poolStorages[i], (unsigned long)obj, (unsigned long)*(volatile uintptr_t *)(g_poolStorages[i] + slide)); }
        if (obj < ((uintptr_t)0x100000000)) continue;
        { vm_address_t ra = obj; vm_size_t rs; vm_region_basic_info_data_64_t vi; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on;
          if (vm_region_64(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&vi, &cnt, &on) != KERN_SUCCESS || ra > obj || !(vi.protection & VM_PROT_READ)) continue; }
        BOOL dupObj = NO; for (int k = 0; k < ns; k++) if (seen[k] == obj) { dupObj = YES; break; }
        if (dupObj || ns >= 1024) continue; seen[ns++] = obj; tables++;
        volatile uint32_t *t = (volatile uint32_t *)obj; int used = 0;
        for (int a = 0; a < 64; a++) {
            uint32_t h = t[a]; if (!h) continue; used++;
            for (int b = a + 1; b < 64; b++) if (t[b] == h) { *dup = YES; if (d.length < 600) [d appendFormat:@" DUP pool %#lx slots %d,%d hash %#x;", (unsigned long)obj, a, b, h]; }
        }
        if (used > maxUsed) maxUsed = used;
    }
    thread_act_array_t th; mach_msg_type_number_t nth = 0;
    if (task_threads(mach_task_self(), &th, &nth) == KERN_SUCCESS) { for (mach_msg_type_number_t k = 0; k < nth; k++) mach_port_deallocate(mach_task_self(), th[k]); vm_deallocate(mach_task_self(), (vm_address_t)th, nth * sizeof *th); }
    return [NSString stringWithFormat:@"%d pool tables, most slots used %d/64, %u threads%@", tables, maxUsed, nth, d];
}
/* where the footprint is: engine pools (resident), Metal (device allocated size), the rest; and the headroom left
   before iOS's per-app limit (os_proc_available_memory) */
static NSString *MSMemoryBreakdown(void) {
    static unsigned char *vec; static size_t vecLen; size_t poolRes = 0;
    for (int i = 0; i < g_npools; i++) {
        MSPool q = g_pools[i]; size_t pages = q.real >> 14;
        if (vecLen < pages) { free(vec); vec = malloc(pages); vecLen = pages; }
        if (mincore((void *)q.base, q.real, (char *)vec) != 0) continue;
        for (size_t k = 0; k < pages; k++) if (vec[k] & 1) poolRes++;
    }
    task_vm_info_data_t v; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n);
    static id<MTLDevice> dev; if (!dev) dev = MTLCreateSystemDefaultDevice();
    extern size_t os_proc_available_memory(void);
    vm_address_t *zones = NULL; unsigned nz = 0; size_t mallocUsed = 0;              /* every malloc zone, in use */
    if (malloc_get_all_zones(mach_task_self(), NULL, &zones, &nz) == KERN_SUCCESS)
        for (unsigned i = 0; i < nz; i++) { malloc_statistics_t st = { 0 }; malloc_zone_statistics((malloc_zone_t *)zones[i], &st); mallocUsed += st.size_in_use; }
    return [NSString stringWithFormat:@"memory: footprint %.0f MB (internal %.0f, compressed %.0f), malloc %.0f MB, %d pools resident %.0f MB, Metal %.0f MB, headroom %.0f MB, limit ~%.0f MB",
            v.phys_footprint / 1048576.0, v.internal / 1048576.0, v.compressed / 1048576.0, mallocUsed / 1048576.0, g_npools, (poolRes << 14) / 1048576.0,
            dev.currentAllocatedSize / 1048576.0, os_proc_available_memory() / 1048576.0, (v.phys_footprint + os_proc_available_memory()) / 1048576.0];
}
/* per pool: resident MB and the highest resident offset, to see whether a shrunk pool fills up */
static NSString *MSPoolUsage(void) {
    NSMutableString *m = [NSMutableString string]; static unsigned char *vec; static size_t vecLen;
    for (int i = 0; i < g_npools; i++) {
        MSPool q = g_pools[i]; size_t pages = q.real >> 14;
        if (vecLen < pages) { free(vec); vec = malloc(pages); vecLen = pages; }
        if (mincore((void *)q.base, q.real, (char *)vec) != 0) continue;
        size_t res = 0, hi = 0; for (size_t k = 0; k < pages; k++) if (vec[k] & 1) { res++; hi = k + 1; }
        [m appendFormat:@" [%zuG@%#lx: %zu MB, top %.2f/%.2f GB]", q.asked >> 30, (unsigned long)q.base, res >> 6, (hi << 14) / 1073741824.0, q.real / 1073741824.0];
    }
    return m;
}
/* charging or not, in the progress line: a phone on the charger is warm before the game does anything, so a HOT
   reading on the charger says little about the game. UIDevice is read on the main thread, every 5 s. */
static _Atomic int g_battState = -1; static _Atomic float g_battLevel = -1;
static NSString *MSPowerText(void) {
    static BOOL on; if (!on) { on = YES; MSMainAsync(^{ UIDevice.currentDevice.batteryMonitoringEnabled = YES; }); }
    MSMainAsync(^{ g_battState = (int)UIDevice.currentDevice.batteryState; g_battLevel = UIDevice.currentDevice.batteryLevel; });
    int st = g_battState; float lv = g_battLevel; static int lastSt = -2;
    if (st != lastSt && st >= 0) { if (lastSt != -2 || st != UIDeviceBatteryStateUnplugged) MSLogf(@"power: %s", st == UIDeviceBatteryStateCharging ? "charging" : st == UIDeviceBatteryStateFull ? "on the charger (full)" : st == UIDeviceBatteryStateUnplugged ? "on battery" : "unknown"); lastSt = st; }
    NSString *lvl = lv >= 0 ? [NSString stringWithFormat:@" %.0f%%", lv * 100] : @"";
    return st == UIDeviceBatteryStateCharging ? [@", CHARGING" stringByAppendingString:lvl] : st == UIDeviceBatteryStateFull ? @", ON CHARGER (full)" : st == UIDeviceBatteryStateUnplugged ? [@", battery" stringByAppendingString:lvl] : @"";
}
static void MSStartReadProgress(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
    MSStartPerfLab();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        double t0 = CACurrentMediaTime(), lastCPU = MSCPUSeconds(), lastT = t0, mbps = 0, cpuPct = 0;
        long long b5 = 0, frLast = 0; int quiet = 0; BOOL saved = NO, done = NO; double framesSince = 0, frT = t0, fps = 0;
        double expect = [NSUserDefaults.standardUserDefaults doubleForKey:@"MacShimLoadBytes"]; if (expect < 0.2e9) expect = 4e9;
        /* a pool per tick: this block never returns, so what it autoreleased (log strings, the overlay's text and
           colours) was never released */
        for (int tick = 0;; tick++) @autoreleasepool {
            usleep(500000);
            long long b = g_readBytes, c = g_readCalls, fr = g_frames; double now = CACurrentMediaTime(), idle = g_lastReadAt ? now - g_lastReadAt : now - t0;
            if (tick % 2 == 1) { double cpu = MSCPUSeconds(); cpuPct = (cpu - lastCPU) / (now - lastT) * 100; lastCPU = cpu; lastT = now; }
            double mem = MSFootprintMB();
            /* close to iOS's per-app limit: hand malloc's cached free pages back before iOS ends the game */
            size_t avail = os_proc_available_memory();
            /* malloc_zone_pressure_relief locks malloc's zones while it walks them (the game allocates from many
               threads); in long sessions it ran every 3 s for minutes and freed 0 MB every time. Wait longer after
               each try that gets (almost) nothing: 3 s, 6, 12 ... up to 60 s; a try that frees 16 MB+ resets it. */
            static double lastRelief, reliefGap = 3; static int reliefN;
            g_memAvail = avail;
            BOOL warned = atomic_exchange(&g_memWarnPending, NO);
            if ((warned || (avail && avail < ((size_t)640 << 20))) && now - lastRelief > reliefGap) {
                lastRelief = now; double r0 = CACurrentMediaTime(); size_t got = malloc_zone_pressure_relief(NULL, 0); double took = CACurrentMediaTime() - r0;
                reliefGap = got >= ((size_t)16 << 20) ? 3 : fmin(reliefGap * 2, 60);
                if (reliefN++ < 20) MSLogf(@"memory: %@%.0f MB left before iOS's limit (footprint %.0f MB) - released %.0f MB of free malloc pages in %.1f ms, next try in %.0f s",
                                           warned ? @"iOS warning, " : @"only ", avail / 1048576.0, mem, got / 1048576.0, took * 1000, reliefGap);
            }
            /* near the limit: where the memory is, without Diagnostics = YES (issue #38: killed at 8 GB with mods, the log
               couldn't say what grew) - at most 3 times a run, a minute apart */
            static double lastBreakdown; static int breakdowns;
            if (avail && avail < ((size_t)400 << 20) && breakdowns < 3 && now - lastBreakdown > 60 && fr > 300) {
                lastBreakdown = now; breakdowns++;
                MSLogf(@"memory: close to iOS's limit - %@ | pools:%@", MSMemoryBreakdown(), MSPoolUsage());
            }
            if (tick % 2 == 1) { fps = (fr - frLast) / (now - frT); frLast = fr; frT = now; }
            if (tick % 10 == 9) {
                mbps = (b - b5) / 5.0 / 1048576.0;
                if (b != b5 || quiet++ % 6 == 0)
                    MSLogf(@"progress: %.0f s, %.2f GB read in %lld reads, %.1f MB/s, last read %.0f s ago, CPU %.0f%%, memory %.0f MB (%.0f MB left), %lld frames, %.0f FPS, mouse gate %d, main queue lag %.1f s, thermal %s, yields %lld/s (%lld slept)%@%@",
                           now - t0, b / 1073741824.0, c, mbps, idle, cpuPct, mem, avail / 1048576.0, fr, fps, MSMouseGate(), g_mqAsked > g_mqBeat ? now - g_mqAsked : 0.0, MSThermal(), MSYieldRate(0), MSYieldRate(1),
                           NSProcessInfo.processInfo.lowPowerModeEnabled ? @", LOW POWER MODE" : @"", MSPowerText());
                static int diag = -1; if (diag < 0) diag = [MSConfig()[@"Diagnostics"] boolValue];
                if (tick % 60 == 29 && fr > 300) { NSString *g = MSGPUSample(); if (g) MSLogf(@"%@", g); NSString *pm = MSPassMergeStats(); if (pm) MSLogf(@"%@", pm); }
                if (tick % 60 == 59 && fr > 60) MSLogf(@"threads (CPU over the last 30 s): %@", MSThreadCPUReport());
                if (tick % 60 == 59 && fr > 60) { NSString *rs = MSRenderWidthReport(); if (rs) MSLogf(@"%@", rs); }
                if (tick % 60 == 59 && fr > 60) { NSString *sp = MSSpinReport(30); if (sp) MSLogf(@"%@", sp); }
                if (tick % 60 == 59 && fr > 60) { NSString *ps = MSPSOReport(); if (ps) MSLogf(@"%@", ps); NSString *sc = MSShaderCacheReport(); if (sc) MSLogf(@"%@", sc); }
                if (g_gcmCount) { static long long lm, lh; static long long lc; MSLogf(@"mouse: %lld motion events, %lld clicks, %lld pointer positions in the last 5 s (%s), reports every %.1f ms", g_gcmMoves - lm, g_gcmClicks - lc, g_gcmHovers - lh, g_pointerLocked ? "gameplay" : "menu", g_gcmGap * 1000); lm = g_gcmMoves; lh = g_gcmHovers; lc = g_gcmClicks; }
                if (tick % 120 == 99 && fr > 1500) { NSString *ws = MSSampleWorkers(); if (ws) MSLogf(@"worker samples: %@", ws); }
                if (diag && tick % 20 == 19) MSLogf(@"pools:%@", MSPoolUsage());
                if (diag && tick % 20 == 19) MSLogf(@"%@", MSMemoryBreakdown());
                if (diag && tick % 20 == 19) MSLogf(@"%@", MSQuarantineStats());
                if (diag && tick % 20 == 19) MSLogf(@"gpu: %lld noCopy buffers %.0f MB, %lld textures over buffers (%lld bad)", g_noCopyN, g_noCopyBytes / 1048576.0, g_bufTexN, g_bufTexBad);
                if (b != b5) quiet = 0;
                b5 = b;
            }
            if (fr > 60 && !framesSince) framesSince = now;
            if (framesSince && !saved && now - framesSince > 5) {      /* the game is drawing: remember how much this load read */
                saved = YES; [NSUserDefaults.standardUserDefaults setDouble:(double)b forKey:@"MacShimLoadBytes"];
                MSLogf(@"game is drawing frames after %.0f s, %.2f GB read", now - t0, b / 1073741824.0);
            }
            static BOOL audioChecked; if (framesSince && !audioChecked && now - framesSince > 20) { audioChecked = YES; MSAudioBufferRecheck(); }
            if (!g_stBg) continue;
            BOOL compact = framesSince && now - framesSince > 3;
            /* the game draws its own picture: switch to the overlay picked on the start screen right away (it used to wait
               for 20 s without reads, which never happens while the game streams the city - the strip never went away) */
            if (compact) done = YES;
            if (done) {                                                 /* from now on: the overlay picked on the start screen */
                static NSInteger ov = -1; if (ov < 0) ov = MSPref(@"MacShimOverlay", 1);
                if (ov == 0) {                                          /* Off */
                    if (!g_stBg.hidden) { [CATransaction begin]; [CATransaction setDisableActions:YES]; g_stBg.hidden = YES; [CATransaction commit]; [CATransaction flush];
                        MSMainAsync(^{ g_statusWin.hidden = YES; }); }            /* no window left over the game: nothing to composite */
                    continue;
                }
                int pf = g_paceFPS; NSString *fs = pf > 0 && g_paceT > 0 ? [NSString stringWithFormat:@"%.0f/%d FPS", fps, pf] : [NSString stringWithFormat:@"%.0f FPS", fps];
                NSString *f = ov == 2 ? [NSString stringWithFormat:@"%@   %.1f ms   CPU %.0f%%   RAM %.2f GB   %s", fs, fps > 0.5 ? 1000 / fps : 0, cpuPct, mem / 1024, MSThermal()]
                                      : [NSString stringWithFormat:@"%@  %.1f ms   RAM %.1f GB%@", fs, fps > 0.5 ? 1000 / fps : 0, mem / 1024,
                                         NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious ? @"   HOT" : @""];
                CGFloat pw = ov == 2 ? 400 : 210;
                [CATransaction begin]; [CATransaction setDisableActions:YES];
                CGRect R = g_stRoot.bounds;
                g_stBg.frame = CGRectMake(R.size.width / 2 - pw / 2, R.size.height - 20 - g_stBottomGap, pw, 20); g_stBg.cornerRadius = 10;
                g_stBg.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45].CGColor;
                g_stTitle.hidden = g_stLog.hidden = g_stTrack.hidden = YES;
                g_stHead.frame = CGRectMake(10, 2, pw - 20, 16); g_stHead.alignmentMode = kCAAlignmentCenter; g_stHead.fontSize = 11; g_stHead.string = f;
                [CATransaction commit]; [CATransaction flush];
                continue;
            }
            int el = (int)(now - t0); double frac = MIN(b / expect, 0.97); if (saved) frac = 1;
            NSString *head = [NSString stringWithFormat:@"%d:%02d   %.2f GB read   %.0f MB/s   CPU %.0f%%   RAM %.1f GB   %@",
                              el / 60, el % 60, b / 1073741824.0, mbps, cpuPct, mem / 1024,
                              fr ? [NSString stringWithFormat:@"%.0f FPS", fps] : idle > 30 ? [NSString stringWithFormat:@"no reads for %.0f s", idle] : @""];
            NSMutableArray *lines = [NSMutableArray array];
            os_unfair_lock_lock(&g_tailLock);
            for (int i = MAX(0, g_logTailN - MS_TAIL); i < g_logTailN; i++) [lines addObject:g_logTail[i % MS_TAIL]];
            os_unfair_lock_unlock(&g_tailLock);
            const char *spin[] = { "◐", "◓", "◑", "◒" };
            BOOL busy = cpuPct > 15 || idle < 3;
            NSString *title = [NSString stringWithFormat:@"%s  Loading Cyberpunk 2077…  %.0f%%%@", busy ? spin[tick % 4] : "•", frac * 100,
                               [NSUserDefaults.standardUserDefaults objectForKey:@"MacShimLoadBytes"] ? @"" : @" (estimate)"];
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            CGRect R = g_stRoot.bounds; CGFloat pad = g_stPad;           /* no UIKit off the main thread: insets were read at start */
            CGFloat x = pad, w = R.size.width - 2 * pad; UIEdgeInsets in = UIEdgeInsetsMake(pad - 12, pad, pad - 12, pad);
            if (compact) {                                              /* the game shows its own screen: a thin strip at the bottom */
                g_stBg.frame = CGRectMake(0, R.size.height - 30, R.size.width, 30); g_stBg.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5].CGColor;
                g_stTitle.hidden = g_stLog.hidden = YES;
                g_stHead.frame = CGRectMake(x, 2, w, 16); g_stTrack.frame = CGRectMake(x, 21, w, 4);
            } else {
                g_stBg.frame = R;
                CGFloat y = MAX(28, in.top + 12);
                g_stTitle.frame = CGRectMake(x, y, w, 26); g_stTrack.frame = CGRectMake(x, y + 36, w, 8);
                g_stHead.frame = CGRectMake(x, y + 54, w, 18);
                g_stLog.frame = CGRectMake(x, y + 84, w, R.size.height - y - 84 - MAX(16, in.bottom));
                g_stTitle.string = title; g_stLog.string = [lines componentsJoinedByString:@"\n"];
            }
            g_stFill.frame = CGRectMake(0, 0, g_stTrack.bounds.size.width * frac, g_stTrack.bounds.size.height);
            g_stHead.string = head;
            [CATransaction commit]; [CATransaction flush];
        }
    });
    });
}
ssize_t ms_read(int fd, void *buf, size_t n) __asm("_read");
ssize_t ms_read(int fd, void *buf, size_t n) {
    MSIOSyms();
    if (!MSTracked(fd)) {
        ssize_t r = MSReadRobust(fd, buf, n);
        if (r > 0 && fd > 2) { g_readBytes += r; g_readCalls++; g_lastReadAt = CACurrentMediaTime(); }
        return r;
    }
    static size_t chunk;                                  /* bytes per piece; the speed cap is g_readRate */
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        NSDictionary *c = MSConfig();
        long k = [c[@"MaxParallelReads"] longValue]; if (k <= 0) k = 1;
        long kb = [c[@"ReadChunkKB"] longValue]; if (kb <= 0) kb = 1024;
        id mb = c[@"MaxReadMBps"]; double m = mb ? [mb doubleValue] : 120;
        chunk = (size_t)kb << 10; g_readRate = m > 0 ? m * 1048576.0 : 0;
        g_readSlots = dispatch_semaphore_create(k);
        MSStartReadProgress();
        MSLogf(@"game file reads: at most %ld in flight, %ld KB pieces, %@", k, kb, m > 0 ? [NSString stringWithFormat:@"max %.0f MB/s", m] : @"no speed cap");
    });
    size_t done = 0; ssize_t r = 0;
    while (done < n) {
        size_t want = n - done; if (want > chunk) want = chunk;
        dispatch_semaphore_wait(g_readSlots, DISPATCH_TIME_FOREVER);
        double t0 = CACurrentMediaTime();
        r = MSReadRobust(fd, (char *)buf + done, want);
        double rate = g_readRate;
        if (rate > 0 && r > 0) { double wait = (double)r / rate - (CACurrentMediaTime() - t0); if (wait > 0) usleep((useconds_t)(wait * 1e6)); }
        dispatch_semaphore_signal(g_readSlots);
        if (r <= 0) break;
        done += (size_t)r;
        if ((size_t)r < want) break;                       /* end of file */
    }
    if (done) { g_readBytes += (long long)done; g_readCalls++; g_lastReadAt = CACurrentMediaTime(); return (ssize_t)done; }
    return r;
}

/* ---------------------------------------------------------------- log file + crash reports: Files > On My iPhone/iPad > Cyberpunk 2077 > macshim.log */
static int g_logfd = -1;
static void MSLogf(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void MSLogf(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt); NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    /* no fsync per line (it blocks the calling thread, often a game thread): write() survives an app crash, and the
       crash handler syncs itself. ConsoleLog = YES also sends every line to the system log. */
    static int console = -1; if (console < 0) console = [MSConfig()[@"ConsoleLog"] boolValue];
    if (console) NSLog(@"[MacShim] %@", m);
    if (![m hasPrefix:@"progress:"]) MSTailAdd(m);
    if (g_logfd >= 0) { NSString *l = [NSString stringWithFormat:@"%.3f %@\n", CACurrentMediaTime(), m]; const char *c = l.UTF8String; write(g_logfd, c, strlen(c)); }
}
static void MSSignal(int sig);
static void MSWriteHex(const char *label, uintptr_t v) {
    char b[64]; int n = 0; for (const char *c = label; *c; c++) b[n++] = *c;
    b[n++] = '0'; b[n++] = 'x'; char t[17]; int k = 0; do { int d = v & 15; t[k++] = d < 10 ? '0' + d : 'a' + d - 10; v >>= 4; } while (v);
    while (k) b[n++] = t[--k]; b[n++] = ' '; write(g_logfd, b, n);
}
static void MSSigInfo(int sig, siginfo_t *si, void *uc) {
    static _Atomic int once; if (once++) { sleep(2); }            /* first thread writes the details; others wait for it */
    if (g_logfd >= 0 && once == 1) {
        static const char h[] = "\n*** FAULT "; write(g_logfd, h, sizeof h - 1);
        MSWriteHex("sig=", (uintptr_t)sig); MSWriteHex("code=", (uintptr_t)si->si_code); MSWriteHex("addr=", (uintptr_t)si->si_addr);
        ucontext_t *u = uc; if (u && u->uc_mcontext) { MSWriteHex("pc=", (uintptr_t)u->uc_mcontext->__ss.__pc); MSWriteHex("lr=", (uintptr_t)u->uc_mcontext->__ss.__lr); MSWriteHex("sp=", (uintptr_t)u->uc_mcontext->__ss.__sp); }
        vm_address_t a = (vm_address_t)si->si_addr; vm_size_t sz = 0; vm_region_basic_info_data_64_t vi; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t on;
        if (vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&vi, &cnt, &on) == KERN_SUCCESS) {
            MSWriteHex("region=", (uintptr_t)a); MSWriteHex("size=", (uintptr_t)sz); MSWriteHex("prot=", (uintptr_t)vi.protection);
        } else write(g_logfd, "region=none ", 12);
        Dl_info di; if (u && u->uc_mcontext && dladdr((void *)u->uc_mcontext->__ss.__pc, &di)) { MSWriteHex("image_base=", (uintptr_t)di.dli_fbase); }
        uintptr_t fa = (uintptr_t)si->si_addr;
        for (int i = 0; i < g_npools; i++) {
            MSPool q = g_pools[i];
            if (fa >= q.base && fa < q.base + q.real + q.guard) {
                write(g_logfd, fa >= q.base + q.real ? "IN-GUARD-OF-POOL " : "in-pool ", fa >= q.base + q.real ? 17 : 8);
                MSWriteHex("base=", q.base); MSWriteHex("real=", q.real); MSWriteHex("asked=", q.asked);
            }
        }
        if (u && u->uc_mcontext) for (int r = 0; r < 29; r++) { char l[8] = { 'x', '0' + r / 10, '0' + r % 10, '=', 0 }; MSWriteHex(l, u->uc_mcontext->__ss.__x[r]); }
        write(g_logfd, "\n", 1); fsync(g_logfd);
    }
    MSSignal(sig);
}
static void MSSignal(int sig) {
    static const char hdr[] = "\n*** CRASH signal ";
    if (g_logfd >= 0) {
        char num[16]; int n = 0, v = sig; char t[8]; do { t[n++] = '0' + v % 10; v /= 10; } while (v); for (int i = 0; i < n; i++) num[i] = t[n - 1 - i]; num[n] = '\n';
        write(g_logfd, hdr, sizeof hdr - 1); write(g_logfd, num, n + 1);
        void *frames[64]; int c = backtrace(frames, 64); backtrace_symbols_fd(frames, c, g_logfd); fsync(g_logfd);
    }
    signal(sig, SIG_DFL); raise(sig);
}
static void MSException(NSException *e) { MSLogf(@"*** UNCAUGHT EXCEPTION %@: %@\n%@", e.name, e.reason, e.callStackSymbols); }
static void MSOpenLog(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject, *p = [docs stringByAppendingPathComponent:@"macshim.log"];
    NSDictionary *at = [NSFileManager.defaultManager attributesOfItemAtPath:p error:nil];
    int flags = O_WRONLY | O_CREAT | O_APPEND;
    if ([at fileSize] > 512 * 1024) {           /* too big: keep it as macshim-previous.log (the run that crashed), start a new one */
        NSString *prev = [docs stringByAppendingPathComponent:@"macshim-previous.log"];
        [NSFileManager.defaultManager removeItemAtPath:prev error:nil];
        if (![NSFileManager.defaultManager moveItemAtPath:p toPath:prev error:nil]) flags |= O_TRUNC;
    }
    g_logfd = open(p.fileSystemRepresentation, flags, 0644);
    {   /* the game's own stdout/stderr (engine log lines, asserts) -> Documents/game_output.log */
        NSString *gp = [docs stringByAppendingPathComponent:@"game_output.log"];
        int gfd = open(gp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644), pp[2];
        if (gfd >= 0 && pipe(pp) == 0) {
            /* through a pipe, so the shim can react to engine messages (GOG Galaxy sign-in failures) */
            setvbuf(stdout, NULL, _IOLBF, 0); dup2(pp[1], 1); dup2(pp[1], 2); close(pp[1]);
            int rfd = pp[0];
            [NSThread detachNewThreadWithBlock:^{
                char buf[4096]; ssize_t n; char line[1024]; size_t ll = 0;
                while ((n = read(rfd, buf, sizeof buf)) > 0) {
                    write(gfd, buf, (size_t)n);
                    for (ssize_t i = 0; i < n; i++) {
                        if (buf[i] == '\n' || ll == sizeof line - 1) { line[ll] = 0; ll = 0; if (strstr(line, "Galaxy authentication failed")) g_galaxyFailures++; }
                        else line[ll++] = buf[i];
                    }
                }
            }];
        } else if (gfd >= 0) { setvbuf(stdout, NULL, _IOLBF, 0); dup2(gfd, 1); dup2(gfd, 2); close(gfd); }
    }
    NSSetUncaughtExceptionHandler(&MSException);
    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP };
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) {
        struct sigaction sa = { 0 }; sa.sa_sigaction = MSSigInfo; sa.sa_flags = SA_SIGINFO | SA_ONSTACK; sigemptyset(&sa.sa_mask); sigaction(sigs[i], &sa, NULL);
    }
    MSLogf(@"---- launch: %@ iOS %@ (%@), %.0f MB RAM", UIDevice.currentDevice.model, UIDevice.currentDevice.systemVersion, @"MacShim", (g_realMemBytes ?: NSProcessInfo.processInfo.physicalMemory) / 1048576.0);
    MSLogInstallInfo();
}


/* ---------------------------------------------------------------- macOS-only Metal / QuartzCore / Foundation selectors
 * The renderer uses metal-cpp, so it calls selectors that only exist on macOS directly. They are added at runtime to
 * the real iOS classes, and only when missing. Found by intersecting the game's strings with the declarations marked
 * API_UNAVAILABLE(ios) in the iPhoneOS SDK headers. */
static void MSAdd(Class c, SEL s, IMP imp, const char *types) {
    if (!c || class_respondsToSelector(c, s)) return;
    class_addMethod(c, s, imp, types); MSLogf(@"added macOS-only %s -[%@ %@]", types, NSStringFromClass(c), NSStringFromSelector(s));
}
static BOOL ms_no(id self, SEL _cmd) { return NO; }
static void ms_nop(id self, SEL _cmd) {}
static void ms_nop1(id self, SEL _cmd, id a) {}
static void ms_nopB(id self, SEL _cmd, BOOL a) {}
static void ms_nopRange(id self, SEL _cmd, NSRange r) {}
static void ms_nopU(id self, SEL _cmd, NSUInteger u) {}
static void ms_nopSync3(id self, SEL _cmd, id t, NSUInteger slice, NSUInteger level) {}
static id ms_nil(id self, SEL _cmd) { return nil; }
static id ms_userName(id self, SEL _cmd) { return @"mobile"; }
static void ms_textureBarrier(id self, SEL _cmd) {     /* macOS textureBarrier -> iOS memory barrier between fragment passes */
    ((void (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger))objc_msgSend)(self, @selector(memoryBarrierWithScope:afterStages:beforeStages:),
        MTLBarrierScopeTextures, MTLRenderStageFragment, MTLRenderStageFragment);
}
/* macOS-only MTLStorageModeManaged (resource option 1<<4) does not exist on iOS: rewrite it to Shared and count it */
static IMP g_oBufLen, g_oBufBytes, g_oTex, g_oHeapTex, g_oHeapBuf;
static _Atomic int g_managedSeen;
static NSUInteger MSFixOpts(NSUInteger o, const char *what) {
    if ((o & MTLResourceStorageModeMask) == (1u << MTLResourceStorageModeShift)) {
        if (g_managedSeen++ < 5) MSLogf(@"Metal: %s asked for Managed storage -> Shared", what);
        o = (o & ~MTLResourceStorageModeMask) | MTLResourceStorageModeShared;
    }
    return o;
}
static void MSFixDesc(id d, const char *what) {
    if ([d respondsToSelector:@selector(storageMode)] && [(MTLTextureDescriptor *)d storageMode] == 1) {
        if (g_managedSeen++ < 5) MSLogf(@"Metal: %s asked for Managed storage -> Shared", what);
        [(MTLTextureDescriptor *)d setStorageMode:MTLStorageModeShared];
    }
}
/* The seven Metal "new..." hooks below hand the game a +1 object, exactly like the methods they wrap. Without
   NS_RETURNS_RETAINED, ARC retains the result and autoreleases it on the way out: on an engine thread that never drains
   an autorelease pool that extra reference is never dropped and every buffer/texture made there leaks (GPU memory
   creeping up until iOS kills the game). */
typedef id (*MSNewBufLenFn)(id, SEL, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*MSNewBufBytesFn)(id, SEL, const void *, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
typedef id (*MSNewTexFn)(id, SEL, id) NS_RETURNS_RETAINED;
typedef id (*MSNewNoCopyFn)(id, SEL, void *, NSUInteger, NSUInteger, id) NS_RETURNS_RETAINED;
typedef id (*MSNewBufTexFn)(id, SEL, id, NSUInteger, NSUInteger) NS_RETURNS_RETAINED;
static id ms_bufLen(id self, SEL c, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id ms_bufBytes(id self, SEL c, const void *p, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id ms_tex(id self, SEL c, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id ms_heapBuf(id self, SEL c, NSUInteger len, NSUInteger o) NS_RETURNS_RETAINED;
static id ms_heapTex(id self, SEL c, MTLTextureDescriptor *d) NS_RETURNS_RETAINED;
static id ms_noCopy(id self, SEL c, void *p, NSUInteger len, NSUInteger o, id dealloc) NS_RETURNS_RETAINED;
static id ms_bufTex(id self, SEL c, MTLTextureDescriptor *d, NSUInteger off, NSUInteger bpr) NS_RETURNS_RETAINED;
static id ms_bufLen(id self, SEL c, NSUInteger len, NSUInteger o) { return ((MSNewBufLenFn)g_oBufLen)(self, c, len, MSFixOpts(o, "buffer")); }
static id ms_bufBytes(id self, SEL c, const void *p, NSUInteger len, NSUInteger o) { return ((MSNewBufBytesFn)g_oBufBytes)(self, c, p, len, MSFixOpts(o, "buffer(bytes)")); }
static id ms_tex(id self, SEL c, MTLTextureDescriptor *d) { MSFixDesc(d, "texture"); return ((MSNewTexFn)g_oTex)(self, c, d); }
static id ms_heapBuf(id self, SEL c, NSUInteger len, NSUInteger o) { return ((MSNewBufLenFn)g_oHeapBuf)(self, c, len, MSFixOpts(o, "heap buffer")); }
static id ms_heapTex(id self, SEL c, MTLTextureDescriptor *d) { MSFixDesc(d, "heap texture"); return ((MSNewTexFn)g_oHeapTex)(self, c, d); }
/* GPU memory audit: buffers wrapped around the game's own memory, and textures laid over buffers (a size mistake there
 * lets the GPU write past the buffer into neighbouring engine memory) */
static IMP g_oNoCopy, g_oBufTex;
static id ms_noCopy(id self, SEL c, void *p, NSUInteger len, NSUInteger o, id dealloc) {
    long long n = g_noCopyN++; g_noCopyBytes += (long long)len;
    if (n < 12 || (len & 0x3fff) || ((uintptr_t)p & 0x3fff)) MSLogf(@"Metal: noCopy buffer #%lld %p +%#lx opts %#lx%s", n, p, (unsigned long)len, (unsigned long)o,
        ((len & 0x3fff) || ((uintptr_t)p & 0x3fff)) ? " NOT PAGE ALIGNED" : "");
    return ((MSNewNoCopyFn)g_oNoCopy)(self, c, p, len, o, dealloc);
}
static id ms_bufTex(id self, SEL c, MTLTextureDescriptor *d, NSUInteger off, NSUInteger bpr) {
    long long n = g_bufTexN++;
    id<MTLBuffer> b = self; NSUInteger need = off + bpr * MAX(d.height, 1) * MAX(d.depth, 1) * MAX(d.arrayLength, 1);
    id<MTLDevice> dev = b.device; NSUInteger align = [dev minimumLinearTextureAlignmentForPixelFormat:d.pixelFormat];
    BOOL bad = need > b.length || (align && (off % align)) ;
    if (bad) g_bufTexBad++;
    if (n < 8 || (bad && g_bufTexBad < 20)) MSLogf(@"Metal: texture over buffer #%lld %lux%lux%lu fmt %lu off %lu bpr %lu need %lu buf %lu align %lu%s", n,
        (unsigned long)d.width, (unsigned long)d.height, (unsigned long)d.depth, (unsigned long)d.pixelFormat, (unsigned long)off, (unsigned long)bpr,
        (unsigned long)need, (unsigned long)b.length, (unsigned long)align, bad ? " <-- OVERFLOWS / MISALIGNED" : "");
    return ((MSNewBufTexFn)g_oBufTex)(self, c, d, off, bpr);
}
/* GPU memory budget: the game sizes its Metal heaps from -[MTLDevice recommendedMaxWorkingSetSize] (~5.7 GB of fixed
   heaps seen by a tester, PR #16) - on a 6 GB per-app limit (16 Pro Max, iPhone Air in LiveContainer, issue #19) that
   left ~60 MB at the main menu and character creation got the game killed. The real value is logged; plist GPUBudgetGB
   reports a smaller one (try 3.5-4 on 6 GB limits; lower textures / more streaming, less memory). */
/* 2.5 (fn at 0x1047e77c0): working set > 0x2800fffff (~10 GB) and a GPU name without "M1"/"M2" sets a high-end flag
   (0x1096662b2). An 8 GB iPhone never reports that much; 12 GB iPhones (17 Pro Max, Air) can - the only phones that
   got killed by iOS. Metal's own value goes to the game (no cap: a cap can make the game crash itself when its
   GPU heaps fill, instead of iOS ending it); logged. Opt-in: GPUBudgetFit = YES (per-app limit), GPUBudgetGB. */
/* did the game really get Apple's frame interpolator? (supportsDevice: says NO on A18 Pro) - logged, plus how many
   frames it makes (encodeToCommandBuffer: calls, in the 30 s progress line's "gpu" report via MSFIReport) */
static IMP g_oFINew, g_oFINew4, g_oFIEnc; static _Atomic long long g_fiEncodes;
static void ms_fiEncode(id self, SEL c, id cb) { g_fiEncodes++; MSPassMergeFlush(cb); ((void (*)(id, SEL, id))g_oFIEnc)(self, c, cb); }
static void MSFIReport(void) {
    static double rep; double now = CACurrentMediaTime(); if (now - rep < 30) return;
    long long n = g_fiEncodes; g_fiEncodes = 0;
    if (rep > 0 && g_oFIEnc) MSLogf(@"MetalFX frame generation (Apple): %lld made-up frames in 30 s (%.0f per second)", n, n / (now - rep));
    rep = now;
}
static void MSFILogMade(id fi, id desc, const char *kind) {
    MSLogf(@"MetalFX frame generation (Apple): the game asked for a %s frame interpolator (%lux%lu -> %lux%lu) - %@", kind,
           (unsigned long)[[desc valueForKey:@"inputWidth"] unsignedLongValue], (unsigned long)[[desc valueForKey:@"inputHeight"] unsignedLongValue],
           (unsigned long)[[desc valueForKey:@"outputWidth"] unsignedLongValue], (unsigned long)[[desc valueForKey:@"outputHeight"] unsignedLongValue],
           fi ? [NSString stringWithFormat:@"got one (%@)", NSStringFromClass([fi class])] : @"iOS refused (nil): Apple frame generation can't run on this phone");
    if (fi && !g_oFIEnc) { Method m = class_getInstanceMethod([fi class], NSSelectorFromString(@"encodeToCommandBuffer:"));
                           if (m) g_oFIEnc = method_setImplementation(m, (IMP)ms_fiEncode); }
}
typedef id (*MSFINewFn)(id, SEL, id) NS_RETURNS_RETAINED;
typedef id (*MSFINew4Fn)(id, SEL, id, id) NS_RETURNS_RETAINED;
static id ms_fiNew(id self, SEL c, id dev) NS_RETURNS_RETAINED;
static id ms_fiNew(id self, SEL c, id dev) { id r = ((MSFINewFn)g_oFINew)(self, c, dev); MSFILogMade(r, self, "Metal 3"); return r; }
static id ms_fiNew4(id self, SEL c, id dev, id comp) NS_RETURNS_RETAINED;
static id ms_fiNew4(id self, SEL c, id dev, id comp) { id r = ((MSFINew4Fn)g_oFINew4)(self, c, dev, comp); MSFILogMade(r, self, "Metal 4"); return r; }
static void MSHookFrameInterpolator(Class fi) {
    if (!fi) return; Method m;
    if ((m = class_getInstanceMethod(fi, NSSelectorFromString(@"newFrameInterpolatorWithDevice:")))) g_oFINew = method_setImplementation(m, (IMP)ms_fiNew);
    if ((m = class_getInstanceMethod(fi, NSSelectorFromString(@"newFrameInterpolatorWithDevice:compiler:")))) g_oFINew4 = method_setImplementation(m, (IMP)ms_fiNew4);
}
static IMP g_oWorkingSet;
static uint64_t ms_workingSet(id self, SEL c) {
    uint64_t real = ((uint64_t (*)(id, SEL))g_oWorkingSet)(self, c);
    double gb = MSCfgD(@"GPUBudgetGB", 0); NSString *why = @"Metal's value";
    uint64_t r = real;
    if (gb > 0.5) { r = (uint64_t)fmin(real, gb * 1073741824.0); why = @"GPUBudgetGB"; }
    else if (MSHeadroomOn()) { r = (uint64_t)fmin(real, 5.0 * 1073741824.0); why = @"Memory headroom"; }
    else if ([MSConfig()[@"GPUBudgetFit"] boolValue]) {            /* opt-in only: a smaller budget can make the game's
                                                                    own GPU heaps run full and crash it before iOS would */
        if (!g_memLimitGB) MSFitMemSizeGB();
        double lim = g_memLimitGB;
        if (lim > 0 && real > lim * 1073741824.0) { r = (uint64_t)(lim * 1073741824.0); why = @"capped at iOS's per-app limit (GPUBudgetFit)"; }
    }
    static int said; if (!said++) MSLogf(@"gpu budget: Metal recommends %.2f GB for the GPU, the game is told %.2f GB (%@)", real / 1073741824.0, r / 1073741824.0, why);
    return r;
}
/* Shader hitches: the game keeps compiled pipelines in Metal binary archives (load + serializeToURL). Only logged, to
   learn whether its archives load and save on iOS - nothing is changed. ArchiveLog = NO leaves both methods alone. */
static IMP g_oNewArchive, g_oSerialize;
static int g_archiveSaid;
static BOOL ms_archiveSerialize(id self, SEL c, NSURL *url, NSError **err) {
    NSError *e = nil; BOOL ok = ((BOOL (*)(id, SEL, NSURL *, NSError **))g_oSerialize)(self, c, url, &e);
    if (err) *err = e;
    if (g_archiveSaid++ < 40) MSLogf(@"shader archive: game saved %@ -> %@", url.path.lastPathComponent ?: @"(no url)", ok ? @"ok" : (e.localizedDescription ?: @"failed"));
    return ok;
}
typedef id (*MSNewArchiveFn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
static id ms_newArchive(id self, SEL c, MTLBinaryArchiveDescriptor *d, NSError **err) NS_RETURNS_RETAINED;
static id ms_newArchive(id self, SEL c, MTLBinaryArchiveDescriptor *d, NSError **err) {
    NSError *e = nil; id r = ((MSNewArchiveFn)g_oNewArchive)(self, c, d, &e);
    if (err) *err = e;
    static dispatch_once_t once;
    if (r) dispatch_once(&once, ^{ Method m = class_getInstanceMethod(object_getClass(r), @selector(serializeToURL:error:));
                                   IMP old = m ? method_getImplementation(m) : NULL;
                                   if (old && old != (IMP)ms_archiveSerialize) { g_oSerialize = old; method_setImplementation(m, (IMP)ms_archiveSerialize); } });
    if (g_archiveSaid++ < 40) MSLogf(@"shader archive: game opened %@ -> %@", d.url ? d.url.path.lastPathComponent : @"(new, empty)",
                                     r ? @"ok" : (e.localizedDescription ?: @"failed"));
    return r;
}
/* Shader compiles: the game never opens a binary archive on iOS (no "shader archive" line in any log), so its pipelines
   come from Metal's own cache or are compiled when first used. Read only: each synchronous pipeline creation is timed
   and every 30 s logged as "shaders: N pipelines made, M took over 4 ms (max X ms), slow ones on: <threads>" - to learn
   whether hitches in the city are shader compiles. PipelineLog = NO leaves the methods alone. */
static _Atomic long long g_psoN, g_psoSlow; static _Atomic double g_psoMs, g_psoMax;
static os_unfair_lock g_psoLock = OS_UNFAIR_LOCK_INIT; static NSCountedSet *g_psoThreads;   /* names of threads with slow ones */
static void MSPSONote(double t0) {
    double ms = (CACurrentMediaTime() - t0) * 1000; g_psoN++; g_psoMs += ms;
    if (ms <= 4) return;
    g_psoSlow++; if (ms > g_psoMax) g_psoMax = ms;
    char nm[64] = ""; pthread_getname_np(pthread_self(), nm, sizeof nm);
    NSString *n = nm[0] ? @(nm) : (pthread_main_np() ? @"main" : @"unnamed");
    os_unfair_lock_lock(&g_psoLock); if (!g_psoThreads) g_psoThreads = [NSCountedSet set]; if (g_psoThreads.count < 32) [g_psoThreads addObject:n]; else if ([g_psoThreads containsObject:n]) [g_psoThreads addObject:n]; os_unfair_lock_unlock(&g_psoLock);
}
static NSString *MSPSOReport(void) {
    long long n = g_psoN; if (!n) return nil;
    long long slow = g_psoSlow; double ms = g_psoMs, mx = g_psoMax; g_psoN = 0; g_psoSlow = 0; g_psoMs = 0; g_psoMax = 0;
    os_unfair_lock_lock(&g_psoLock); NSCountedSet *ts = g_psoThreads; g_psoThreads = nil; os_unfair_lock_unlock(&g_psoLock);
    NSArray *names = [ts.allObjects sortedArrayUsingComparator:^NSComparisonResult(id a, id b) { return [@([ts countForObject:b]) compare:@([ts countForObject:a])]; }];
    NSMutableArray *parts = [NSMutableArray array]; for (NSString *s in names) { if (parts.count >= 4) break; [parts addObject:[NSString stringWithFormat:@"%@ x%lu", s, (unsigned long)[ts countForObject:s]]]; }
    return [NSString stringWithFormat:@"shaders: in the last 30 s %lld pipelines made (%.0f ms in all), %lld took over 4 ms (max %.0f ms)%@", n, ms, slow, mx,
            parts.count ? [@", slow ones on: " stringByAppendingString:[parts componentsJoinedByString:@", "]] : @""];
}
typedef id (*MSPSO2Fn)(id, SEL, id, NSError **) NS_RETURNS_RETAINED;
typedef id (*MSPSO4Fn)(id, SEL, id, NSUInteger, void *, NSError **) NS_RETURNS_RETAINED;
static IMP g_oPSO[5]; static __thread int t_psoDepth;   /* one variant may call another: time the outer call only */
/* ---------------------------------------------------------------- CyPort's shader cache (ShaderCache = NO: off)
 * Shader hitches in the city are pipelines compiled when first used: most requests are Metal cache hits (<1 ms), but
 * a real compile took up to 590 ms on the engine's worker threads (logs 1120-1126). Metal's own cache starts empty
 * after an app reinstall, so every new build brought them all back. CyPort keeps its own binary archive per game
 * program and iOS version (Library/Caches/CyPortShaders): every render / compute pipeline the game asks for gets the
 * archive in its descriptor (a hit there skips the compile), and one that needed a real compile (>4 ms) is added to
 * the archive afterwards, on a background queue - capped (ShaderCacheMax, default 4000 per run), never while the phone
 * is hot or under 900 MB from iOS's memory limit. Saved every 30 s while it grows and when the app leaves. */
static id g_scArchive; static dispatch_queue_t g_scQ; static NSURL *g_scURL;
static _Atomic int g_scAdded, g_scPending, g_scFailed, g_scSkipped; static _Atomic BOOL g_scDirty, g_scFull; static int g_scStart;
static void MSShaderSave(const char *why);
static id MSShaderArchive(id dev) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (MSCfgD(@"ShaderCache", 1) == 0) { MSLogf(@"shader cache: off (ShaderCache = NO)"); return; }
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *dir = [[fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"CyPortShaders" isDirectory:YES];
        [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *md5 = g_gameDir ? [NSDictionary dictionaryWithContentsOfFile:[g_gameDir stringByAppendingPathComponent:@"game.plist"]][@"CyPortGameExe"] : nil;
        if (!md5) md5 = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CyPortGameExe"] ?: @"game";
        NSString *gpu = [[[dev name] componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet] componentsJoinedByString:@""];
        NSString *name = [NSString stringWithFormat:@"%@-ios%@-%@.metalarchive", md5, UIDevice.currentDevice.systemVersion, gpu];
        g_scURL = [dir URLByAppendingPathComponent:name];
        for (NSURL *u in [fm contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:0 error:nil])   /* other game program / iOS: stale */
            if ([u.pathExtension isEqualToString:@"metalarchive"] && [u.lastPathComponent hasPrefix:md5] && ![u.lastPathComponent isEqualToString:name]) [fm removeItemAtURL:u error:nil];
        BOOL have = [fm fileExistsAtPath:g_scURL.path];
        unsigned long long bytes = have ? [[fm attributesOfItemAtPath:g_scURL.path error:nil] fileSize] : 0;
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new]; if (have) ad.url = g_scURL;
        SEL sel = @selector(newBinaryArchiveWithDescriptor:error:); NSError *e = nil;
        id a = g_oNewArchive ? ((id (*)(id, SEL, id, NSError **))g_oNewArchive)(dev, sel, ad, &e) : ((id (*)(id, SEL, id, NSError **))objc_msgSend)(dev, sel, ad, &e);
        if (!a && have) {                                                   /* unreadable (iOS update, cut-off save): start over */
            MSLogf(@"shader cache: %@ could not be opened (%@) - starting a new one", name, e.localizedDescription ?: @"?");
            [fm removeItemAtURL:g_scURL error:nil]; ad.url = nil; e = nil; have = NO; bytes = 0;
            a = g_oNewArchive ? ((id (*)(id, SEL, id, NSError **))g_oNewArchive)(dev, sel, ad, &e) : ((id (*)(id, SEL, id, NSError **))objc_msgSend)(dev, sel, ad, &e);
        }
        if (!a) { MSLogf(@"shader cache: Metal refused a binary archive (%@) - off", e.localizedDescription ?: @"?"); return; }
        g_scArchive = a;
        g_scQ = dispatch_queue_create("cyport.shadercache", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_BACKGROUND, 0));
        MSLogf(@"shader cache: %@ (%.1f MB)", have ? @"loaded from the last runs" : @"new, fills while you play", bytes / 1048576.0);
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *n) { MSShaderSave("app left"); }];
    });
    return g_scArchive;
}
static void MSShaderSave(const char *why) {
    if (!g_scArchive || !g_scDirty) return;
    dispatch_async(g_scQ, ^{ @autoreleasepool {
        if (!atomic_exchange(&g_scDirty, NO)) return;
        NSURL *tmp = [g_scURL URLByAppendingPathExtension:@"part"]; NSError *e = nil; double t0 = CACurrentMediaTime();
        [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
        SEL sel = @selector(serializeToURL:error:);
        BOOL ok = g_oSerialize ? ((BOOL (*)(id, SEL, NSURL *, NSError **))g_oSerialize)(g_scArchive, sel, tmp, &e) : ((BOOL (*)(id, SEL, NSURL *, NSError **))objc_msgSend)(g_scArchive, sel, tmp, &e);
        if (ok) ok = [NSFileManager.defaultManager replaceItemAtURL:g_scURL withItemAtURL:tmp backupItemName:nil options:0 resultingItemURL:nil error:&e]
                     || [NSFileManager.defaultManager moveItemAtURL:tmp toURL:g_scURL error:&e];
        unsigned long long sz = [[NSFileManager.defaultManager attributesOfItemAtPath:g_scURL.path error:nil] fileSize];
        static int said; if (said++ < 40 || !ok) MSLogf(@"shader cache: saved (%s) %@ - %.1f MB, %d pipelines added this run, %.0f ms", why,
                                                       ok ? @"ok" : (e.localizedDescription ?: @"failed"), sz / 1048576.0, (int)g_scAdded, (CACurrentMediaTime() - t0) * 1000);
        /* a failed pack stays failed (log 1209: Metal's packer, then the next serialize never returned and the queue stood
           still): keep the last good file, stop adding for this run */
        if (!ok) { g_scFull = YES; MSLogf(@"shader cache: not saving again this run - the file from the last good save stays"); }
    }});
}
static void MSShaderRecord(id d, BOOL compute) {
    if (g_scFull) return;
    /* no fragment stage (depth-only / shadow passes): such a pipeline packs into the archive but makes every later
       serialize fail ("expecting 'fragment' stage in pipeline no. N", log 1209) - Metal's own cache still has them */
    if (!compute && (![d fragmentFunction] || ![d isRasterizationEnabled])) return;
    static int cap = -1; if (cap < 0) cap = (int)MSCfgD(@"ShaderCacheMax", 4000);
    size_t left = g_memAvail;
    if (g_scPending > 48 || MSIsHot() || (left && left < ((size_t)900 << 20))) { g_scSkipped++; return; }
    if (g_scAdded + g_scPending >= cap) { g_scFull = YES; MSLogf(@"shader cache: %d pipelines added this run - full for now (ShaderCacheMax)", cap); return; }
    id copy = [d copy]; g_scPending++;
    dispatch_async(g_scQ, ^{ @autoreleasepool {
        NSError *e = nil;
        BOOL ok = compute ? [g_scArchive addComputePipelineFunctionsWithDescriptor:copy error:&e] : [g_scArchive addRenderPipelineFunctionsWithDescriptor:copy error:&e];
        g_scPending--;
        if (ok) { g_scAdded++; g_scDirty = YES; }
        else { static int k; if (g_scFailed++, k++ < 10) MSLogf(@"shader cache: could not add a %s pipeline: %@", compute ? "compute" : "render", e.localizedDescription ?: @"?"); }
    }});
}
static NSString *MSShaderCacheReport(void) {
    if (!g_scArchive) return nil;
    int added = g_scAdded, d = added - g_scStart; g_scStart = added;
    MSShaderSave("30 s");
    return [NSString stringWithFormat:@"shader cache: +%d compiled pipelines stored in the last 30 s (%d this run, %d skipped while hot / low on memory, %d failed)", d, added, (int)g_scSkipped, (int)g_scFailed];
}
/* the descriptor with CyPort's archive in it (a copy: the game may reuse its own); nil = use the game's as is */
static id MSPSOWithArchive(id self, id d) {
    id a = MSShaderArchive(self);
    if (!a || !d || [[d binaryArchives] count]) return nil;
    id c = [d copy]; [c setBinaryArchives:@[a]]; return c;
}
#define MS_PSO_DESC(i, COMPUTE, CALL) \
    double t0 = CACurrentMediaTime(); BOOL outer = !t_psoDepth++; id dd = outer ? MSPSOWithArchive(self, d) : nil; id use = dd ?: d; \
    id r = CALL; \
    if (!--t_psoDepth) { double ms = (CACurrentMediaTime() - t0) * 1000; MSPSONote(t0); if (r && dd && ms > 4) MSShaderRecord(dd, COMPUTE); } \
    return r;
static id ms_pso0(id self, SEL c, id d, NSError **e) NS_RETURNS_RETAINED;
static id ms_pso0(id self, SEL c, id d, NSError **e) { MS_PSO_DESC(0, NO, ((MSPSO2Fn)g_oPSO[0])(self, c, use, e)) }
static id ms_pso1(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) NS_RETURNS_RETAINED;
static id ms_pso1(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) { MS_PSO_DESC(1, NO, ((MSPSO4Fn)g_oPSO[1])(self, c, use, o, rf, e)) }
static id ms_pso4(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) NS_RETURNS_RETAINED;
static id ms_pso4(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) { MS_PSO_DESC(4, YES, ((MSPSO4Fn)g_oPSO[4])(self, c, use, o, rf, e)) }
#define MS_PSO2(i) static id ms_pso##i(id self, SEL c, id d, NSError **e) NS_RETURNS_RETAINED; \
    static id ms_pso##i(id self, SEL c, id d, NSError **e) { double t0 = CACurrentMediaTime(); t_psoDepth++; id r = ((MSPSO2Fn)g_oPSO[i])(self, c, d, e); if (!--t_psoDepth) MSPSONote(t0); return r; }
#define MS_PSO4(i) static id ms_pso##i(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) NS_RETURNS_RETAINED; \
    static id ms_pso##i(id self, SEL c, id d, NSUInteger o, void *rf, NSError **e) { double t0 = CACurrentMediaTime(); t_psoDepth++; id r = ((MSPSO4Fn)g_oPSO[i])(self, c, d, o, rf, e); if (!--t_psoDepth) MSPSONote(t0); return r; }
MS_PSO2(2) MS_PSO4(3)
static void MSHookPipelineTiming(Class D) {
    if (MSCfgD(@"PipelineLog", 1) == 0 && MSCfgD(@"ShaderCache", 1) == 0) return;      /* the shader cache lives in these hooks too */
    const char *sels[5] = { "newRenderPipelineStateWithDescriptor:error:", "newRenderPipelineStateWithDescriptor:options:reflection:error:",
                            "newComputePipelineStateWithFunction:error:", "newComputePipelineStateWithFunction:options:reflection:error:",
                            "newComputePipelineStateWithDescriptor:options:reflection:error:" };
    IMP imps[5] = { (IMP)ms_pso0, (IMP)ms_pso1, (IMP)ms_pso2, (IMP)ms_pso3, (IMP)ms_pso4 };
    int n = 0;
    for (int i = 0; i < 5; i++) {
        Method m = class_getInstanceMethod(D, sel_registerName(sels[i])); if (!m || g_oPSO[i]) continue;
        unsigned want = i == 0 || i == 2 ? 4 : 6; if (method_getNumberOfArguments(m) != want) continue;
        g_oPSO[i] = method_setImplementation(m, imps[i]); n++;
    }
    MSLogf(@"shaders: timing %d of 5 pipeline calls", n);
}
static void MSAddMacAPIs(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); if (!dev) { MSLogf(@"no Metal device!"); return; }
    MSHookPipelineTiming(object_getClass(dev));
    Class D = object_getClass(dev);
    { Method m = class_getInstanceMethod(D, @selector(recommendedMaxWorkingSetSize));
      if (m) g_oWorkingSet = method_setImplementation(m, (IMP)ms_workingSet); }
    if (MSCfgD(@"ArchiveLog", 1) != 0) { Method m = class_getInstanceMethod(D, @selector(newBinaryArchiveWithDescriptor:error:));
      if (m) g_oNewArchive = method_setImplementation(m, (IMP)ms_newArchive); }
    { Class fi = NSClassFromString(@"MTLFXFrameInterpolatorDescriptor"); SEL sd = NSSelectorFromString(@"supportsDevice:"), s4 = NSSelectorFromString(@"supportsMetal4FX:");
      BOOL ok = fi && [fi respondsToSelector:sd] && ((BOOL (*)(id, SEL, id))objc_msgSend)(fi, sd, dev);
      BOOL ok4 = fi && [fi respondsToSelector:s4] && ((BOOL (*)(id, SEL, id))objc_msgSend)(fi, s4, dev);
      MSLogf(@"MetalFX frame generation (Apple): %@ (Metal 4 version %@)%@", ok ? @"supported on this GPU" : @"NOT supported on this GPU", ok4 ? @"supported" : @"not supported",
             MSMacOS26On() ? @", unlocked for the game (macOS 26 answer)" : @", hidden from the game (Apple frame generation switch off)");
      MSHookFrameInterpolator(fi); }
    { Method m;
      if ((m = class_getInstanceMethod(D, @selector(newBufferWithBytesNoCopy:length:options:deallocator:)))) g_oNoCopy = method_setImplementation(m, (IMP)ms_noCopy);
      id<MTLBuffer> tb = [dev newBufferWithLength:16384 options:MTLResourceStorageModeShared];
      if (tb && (m = class_getInstanceMethod(object_getClass(tb), @selector(newTextureWithDescriptor:offset:bytesPerRow:)))) g_oBufTex = method_setImplementation(m, (IMP)ms_bufTex);
    }
    { Method m;
      if ((m = class_getInstanceMethod(D, @selector(newBufferWithLength:options:)))) g_oBufLen = method_setImplementation(m, (IMP)ms_bufLen);
      if ((m = class_getInstanceMethod(D, @selector(newBufferWithBytes:length:options:)))) g_oBufBytes = method_setImplementation(m, (IMP)ms_bufBytes);
      if ((m = class_getInstanceMethod(D, @selector(newTextureWithDescriptor:)))) g_oTex = method_setImplementation(m, (IMP)ms_tex);
      MTLHeapDescriptor *hd = [MTLHeapDescriptor new]; hd.size = 1 << 16; hd.storageMode = MTLStorageModePrivate;
      id<MTLHeap> h = [dev newHeapWithDescriptor:hd];
      if (h) { Class H = object_getClass(h);
        if ((m = class_getInstanceMethod(H, @selector(newBufferWithLength:options:)))) g_oHeapBuf = method_setImplementation(m, (IMP)ms_heapBuf);
        if ((m = class_getInstanceMethod(H, @selector(newTextureWithDescriptor:)))) g_oHeapTex = method_setImplementation(m, (IMP)ms_heapTex); }
    }
    MSAdd(D, @selector(isDepth24Stencil8PixelFormatSupported), (IMP)ms_no, "B@:");
    MSAdd(D, NSSelectorFromString(@"depth24Stencil8PixelFormatSupported"), (IMP)ms_no, "B@:");
    MSAdd(D, NSSelectorFromString(@"isHeadless"), (IMP)ms_no, "B@:");  MSAdd(D, NSSelectorFromString(@"headless"), (IMP)ms_no, "B@:");
    MSAdd(D, NSSelectorFromString(@"isLowPower"), (IMP)ms_no, "B@:");  MSAdd(D, NSSelectorFromString(@"isRemovable"), (IMP)ms_no, "B@:");
    id<MTLBuffer> buf = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    MSAdd(object_getClass(buf), NSSelectorFromString(@"didModifyRange:"), (IMP)ms_nopRange, "v@:{_NSRange=QQ}");
    id<MTLCommandQueue> q = [dev newCommandQueue]; id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    MSAdd(object_getClass(bl), NSSelectorFromString(@"synchronizeResource:"), (IMP)ms_nop1, "v@:@");
    MSAdd(object_getClass(bl), NSSelectorFromString(@"synchronizeTexture:slice:level:"), (IMP)ms_nopSync3, "v@:@QQ");
    [bl endEncoding];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:4 height:4 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor]; rp.colorAttachments[0].texture = [dev newTextureWithDescriptor:td];
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    if (re) { MSAdd(object_getClass(re), NSSelectorFromString(@"textureBarrier"), (IMP)ms_textureBarrier, "v@:"); [re endEncoding]; }
    /* parallel render encoders hand out sub-encoders of another class */
    id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
    if (pe) { id<MTLRenderCommandEncoder> se = [pe renderCommandEncoder]; if (se) { MSAdd(object_getClass(se), NSSelectorFromString(@"textureBarrier"), (IMP)ms_textureBarrier, "v@:"); [se endEncoding]; } [pe endEncoding]; }
    [cb commit];
    Class L = CAMetalLayer.class, CL = CALayer.class;
    MSAdd(L, NSSelectorFromString(@"setDisplaySyncEnabled:"), (IMP)ms_nopB, "v@:B"); MSAdd(L, NSSelectorFromString(@"displaySyncEnabled"), (IMP)ms_no, "B@:");
    MSAdd(L, NSSelectorFromString(@"setWantsExtendedDynamicRangeContent:"), (IMP)ms_nopB, "v@:B"); MSAdd(L, NSSelectorFromString(@"wantsExtendedDynamicRangeContent"), (IMP)ms_no, "B@:");
    MSAdd(CL, NSSelectorFromString(@"setAutoresizingMask:"), (IMP)ms_nopU, "v@:I"); MSAdd(CL, NSSelectorFromString(@"filter"), (IMP)ms_nil, "@@:");
    Class P = NSProcessInfo.class;
    for (NSString *s in @[ @"disableSuddenTermination", @"enableSuddenTermination" ]) MSAdd(P, NSSelectorFromString(s), (IMP)ms_nop, "v@:");
    for (NSString *s in @[ @"disableAutomaticTermination:", @"enableAutomaticTermination:" ]) MSAdd(P, NSSelectorFromString(s), (IMP)ms_nop1, "v@:@");
    MSAdd(P, NSSelectorFromString(@"setAutomaticTerminationSupportEnabled:"), (IMP)ms_nopB, "v@:B"); MSAdd(P, NSSelectorFromString(@"automaticTerminationSupportEnabled"), (IMP)ms_no, "B@:");
    MSAdd(P, NSSelectorFromString(@"userName"), (IMP)ms_userName, "@@:"); MSAdd(P, NSSelectorFromString(@"fullUserName"), (IMP)ms_userName, "@@:");
}

/* ---------------------------------------------------------------- engine free quarantine
 * Some engine code writes into blocks after freeing them (seen as an empty DynArray header {allocator vtable, 0} in a
 * UI worklist buffer, float records in a freed 24-byte free list, allocations returned inside __DATA_CONST). On the
 * phone the freed block is reused quickly, so the late write corrupts its new owner a few seconds after the main menu
 * loads. tools/ios_retarget.py (patch_free_hook) routes the core Free(allocator, Block&) through a pointer at the end
 * of __DATA; small and medium blocks wait here (FIFO, QuarantineMB, default 256) before the real free runs, so a late
 * write lands in memory nobody owns yet. Off unless Quarantine = YES; QuarantineCheck = YES fills each held block
 * with a pattern and logs any write into it (block size, value, and who freed it) when it is released. */
#define MS_FREE_ENTRY (MSGame()->freeEntry)
typedef struct { void *alloc; uintptr_t ptr; uint32_t size, filled; uint64_t t; uintptr_t ra[3]; } MSQEntry;
static MSQEntry *g_q; static size_t g_qCap, g_qHead, g_qCount, g_qBytes, g_qMaxBytes, g_qMaxBlock;
static os_unfair_lock g_qLock = OS_UNFAIR_LOCK_INIT;
static int g_qMode;                                   /* 0 pass-through, 1 quarantine, 2 quarantine + pattern check */
static int (*g_medOwns)(void *medium, uintptr_t p);
static _Atomic long long g_qDeferred, g_qDirty, g_qPassed;
static uint64_t g_qOldestAge;                         /* mach ticks the last released block waited */
__attribute__((used, visibility("hidden"))) uintptr_t g_freeCont;   /* engine Free + 12 */
void ms_free_orig(void *alloc, uint64_t *blk);        /* the replaced prologue, then back into the engine */
__asm__(".text\n.p2align 2\n.private_extern _ms_free_orig\n.globl _ms_free_orig\n_ms_free_orig:\n"
        "  stp x22, x21, [sp, #-0x30]!\n  stp x20, x19, [sp, #0x10]\n  stp x29, x30, [sp, #0x20]\n"
        "  adrp x16, _g_freeCont@PAGE\n  ldr x16, [x16, _g_freeCont@PAGEOFF]\n  br x16\n");
#define MS_QPATTERN 0xF1EEDBADF1EEDBADULL
static double MSTicksToSec(uint64_t t) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)t * tb.numer / tb.denom / 1e9; }
static void MSQRelease(MSQEntry *e) {
    if (e->filled) {
        const uint64_t *w = (const uint64_t *)e->ptr; uint32_t n = e->filled / 8, bad = 0, first = 0; uint64_t val = 0;
        for (uint32_t i = 0; i < n; i++) if (w[i] != MS_QPATTERN) { if (!bad++) { first = i * 8; val = w[i]; } }
        if (bad) {
            long long k = ++g_qDirty;
            if (k <= 300) {
                Dl_info di; NSString *sym = @"";
                if (dladdr((void *)val, &di) && di.dli_fbase) sym = [NSString stringWithFormat:@" (%@)", MSCallerStr((void *)val)];
                MSLogf(@"UAF write into freed block %#lx size %u: %u words changed, first at +%#x = %#llx%@, %.2f s after free; freed from %@ < %@ < %@",
                       (unsigned long)e->ptr, e->size, bad, first, val, sym, MSTicksToSec(mach_absolute_time() - e->t),
                       MSCallerStr((void *)e->ra[0]), MSCallerStr((void *)e->ra[1]), MSCallerStr((void *)e->ra[2]));
            }
        }
    }
    uint64_t blk[2] = { e->ptr, 0 }; ms_free_orig(e->alloc, blk);
}
static void ms_engineFree(void *alloc, uint64_t *blk) {
    uintptr_t p = blk[0];
    if (!p || !g_qMode) { ms_free_orig(alloc, blk); return; }
    const uintptr_t *sr = (const uintptr_t *)((char *)alloc + 0xc900); uint32_t size;
    if (p - sr[0] < sr[1] - sr[0]) size = *(const uint32_t *)((p & ~(uintptr_t)0xffff) + 0x20);          /* small: span header */
    else if (g_medOwns((char *)alloc + 0xcd80, p)) size = (*(const uint32_t *)(p - 8) - 0x10) & ~3u;   /* medium: block header */
    else { g_qPassed++; ms_free_orig(alloc, blk); return; }                                            /* large: free now */
    if (size > g_qMaxBlock) { g_qPassed++; ms_free_orig(alloc, blk); return; }
    blk[1] = size;                                     /* what the real free reports back (allocation stats) */
    MSQEntry e = { alloc, p, size, 0, mach_absolute_time(), { (uintptr_t)__builtin_return_address(0), 0, 0 } };
    if (g_qMode == 2) {
        uintptr_t *fp = __builtin_frame_address(0);
        for (int i = 1; i < 3; i++) {                  /* frame pointers: our caller's caller, ... */
            uintptr_t *nx = (uintptr_t *)fp[0]; if (nx <= fp || (uintptr_t)nx - (uintptr_t)fp > ((uintptr_t)64 << 20) || ((uintptr_t)nx & 7)) break;
            fp = nx; e.ra[i] = fp[1];
        }
        uint32_t fill = size < 65536 ? size & ~7u : 65536; uint64_t *w = (uint64_t *)p;
        for (uint32_t i = 0; i < fill / 8; i++) w[i] = MS_QPATTERN;
        e.filled = fill;
    }
    MSQEntry out[8]; int nout = 0; BOOL queued = NO;
    os_unfair_lock_lock(&g_qLock);
    while (g_qCount && (g_qCount == g_qCap || g_qBytes + size > g_qMaxBytes) && nout < 8) {
        MSQEntry *h = &g_q[g_qHead]; out[nout++] = *h; g_qBytes -= h->size; g_qHead = (g_qHead + 1) % g_qCap; g_qCount--;
        g_qOldestAge = e.t - h->t;
    }
    if (g_qCount < g_qCap) { g_q[(g_qHead + g_qCount) % g_qCap] = e; g_qCount++; g_qBytes += size; queued = YES; }
    os_unfair_lock_unlock(&g_qLock);
    if (queued) g_qDeferred++;
    for (int i = 0; i < nout; i++) MSQRelease(&out[i]);
    if (!queued) MSQRelease(&e);
}
static NSString *MSQuarantineStats(void) {
    if (!g_qMode) return @"quarantine off";
    return [NSString stringWithFormat:@"quarantine: %.0f MB in %zu blocks, oldest held %.1f s, %lld deferred, %lld large passed, %lld UAF writes seen",
            g_qBytes / 1048576.0, g_qCount, MSTicksToSec(g_qOldestAge), (long long)g_qDeferred, (long long)g_qPassed, (long long)g_qDirty];
}
static void MSInstallFreeHook(void) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)MSGameHeader(); intptr_t slide = MSGameSlide();
    if (!mh) return;
    uintptr_t slot = 0; const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize))
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, "__DATA"))
            slot = ((const struct segment_command_64 *)lc)->vmaddr + ((const struct segment_command_64 *)lc)->vmsize - 0x100 + slide;
    if (!MS_FREE_ENTRY) return;
    const uint32_t *entry = (const uint32_t *)(MS_FREE_ENTRY + slide);
    if (!slot || (entry[0] & 0x9f00001f) != 0x90000010 || entry[2] != 0xd61f0200) { MSLogf(@"free hook: not in the game binary (rebuild with the current tools/ios_retarget.py)"); return; }
    g_freeCont = MS_FREE_ENTRY + 12 + slide;
    g_medOwns = (int (*)(void *, uintptr_t))(MSGame()->medOwns + slide);
    g_qMode = [MSConfig()[@"QuarantineCheck"] boolValue] ? 2 : [MSConfig()[@"Quarantine"] boolValue] ? 1 : 0;   /* opt-in: it didn't explain the menu crash */
    if (g_qMode) {
        g_qMaxBytes = (size_t)(MSCfgD(@"QuarantineMB", 256) * 1048576.0);
        g_qMaxBlock = (size_t)(MSCfgD(@"QuarantineMaxBlockKB", 1024) * 1024.0);
        g_qCap = (size_t)MSCfgD(@"QuarantineEntries", 2000000);
        g_q = kmmap(NULL, g_qCap * sizeof *g_q, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (g_q == MAP_FAILED) { g_q = NULL; g_qMode = 0; }
    }
    *(volatile uintptr_t *)slot = (uintptr_t)ms_engineFree;
    MSLogf(@"free hook installed (slot %#lx): %@", (unsigned long)(slot - slide),
           g_qMode ? [NSString stringWithFormat:@"quarantine %.0f MB / %zu blocks, blocks up to %zu KB%@", g_qMaxBytes / 1048576.0, g_qCap, g_qMaxBlock >> 10, g_qMode == 2 ? @", pattern check ON" : @""] : @"pass-through");
}

/* ---------------------------------------------------------------- baked hooks (RED4ext groundwork)
 * tools/ios_retarget.py (patch_baked_hooks) turns the first three instructions of each kMSBakedHooks entry into
 * adrp/ldr/br through slot i at __DATA end - MS_BH_SLOTS_FROM_END + 8*i (sites: tools/baked_sites.py). Every patched slot MUST be filled before the game runs (an
 * empty one jumps to 0): with the hook, or with ms_bh_orig_i, which replays the three original instructions and
 * continues at entry+12. BakedHooks = NO in macshim.plist keeps them all pass-through. Same order as BAKED_HOOKS. */
#include "BakedSites.inc"
static _Atomic int g_bhCalls[MS_BH_COUNT];

static BOOL MSInGameText(const void *p) { Dl_info di; return p && dladdr(p, &di) && di.dli_fbase == (void *)MSGameHeader(); }

/* On the Mac build this entry is not RED4ext's LoadScripts(engine, CString path, ...): it takes (x0, kind) and picks
 * the blob name itself (kind 0 master; else by ror(kind,1): 1 profiling, 8 final_noopts, otherwise final). Logged as seen, all argument
 * registers passed through untouched (x8 is scratch at its entry, so there is no struct return to keep). */
static uint64_t ms_bh_LoadScripts(uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7) {
    int n = ++g_bhCalls[MS_BH_LOADSCRIPTS]; uint32_t k = (uint32_t)a1, r1 = (k >> 1) | (k << 31);
    const char *blob = !k ? "master" : r1 == 8 ? "final_noopts" : r1 == 1 ? "profiling" : "final";
    MSLogf(@"baked hook scripts #%d: kind %#x -> %s.redscripts", n, k, blob);
    uint64_t r = ((uint64_t (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t))ms_bh_orig_0)(a0, a1, a2, a3, a4, a5, a6, a7);
    MSLogf(@"baked hook scripts #%d -> %#llx", n, (unsigned long long)r);
    return r;
}
static bool ms_bh_AddState(void *app, void *state) {
    int n = ++g_bhCalls[MS_BH_ADDSTATE];
    const char *name = NULL; const void *const *vt = state ? *(const void *const *const *)state : NULL;
    /* IGameState: virtual ~IGameState (two Itanium slots), GetName, GetType, ... -> GetName is vtable[2] */
    if (vt && MSInGameText(vt[2])) name = ((const char *(*)(void *))vt[2])(state);
    MSLogf(@"baked hook AddState #%d: state %s (vtable %#lx)", n, name ? name : "?", vt ? (unsigned long)((uintptr_t)vt - MSGameSlide()) : 0UL);
    return ((bool (*)(void *, void *))ms_bh_orig_1)(app, state);
}
static const void *const kMSBakedHook[MS_BH_COUNT] = { [MS_BH_LOADSCRIPTS] = (const void *)ms_bh_LoadScripts, [MS_BH_ADDSTATE] = (const void *)ms_bh_AddState };
static uintptr_t g_bhSlot[MS_BH_COUNT];                        /* slot address, 0 when the site is not baked */
static void *g_bhPrev[MS_BH_COUNT][8], *g_bhDet[MS_BH_COUNT][8]; static int g_bhDepth[MS_BH_COUNT];
static os_unfair_lock g_bhLock = OS_UNFAIR_LOCK_INIT;

/* C API for RED4ext's iOS hook backend (Platform/BakedHook.cpp): hooking a baked site is a pointer write. The new
 * detour goes in front; *original gets what was there (an earlier detour, or the pass-through trampoline). */
__attribute__((visibility("default"))) int MSBakedHookAttach(void *target, void *detour, void **original) {
    for (int i = 0; i < MS_BH_COUNT; i++) {
        if (!g_bhSlot[i] || kMSBakedHooks[i].entry + MSGameSlide() != (uintptr_t)target) continue;
        os_unfair_lock_lock(&g_bhLock);
        int d = g_bhDepth[i]; void *prev = *(void *volatile *)g_bhSlot[i];
        if (d < 8) { g_bhPrev[i][d] = prev; g_bhDet[i][d] = detour; g_bhDepth[i] = d + 1; *original = prev; *(void *volatile *)g_bhSlot[i] = detour; }
        os_unfair_lock_unlock(&g_bhLock);
        MSLogf(@"baked hook %s: detour %@ attached%@", kMSBakedHooks[i].name, MSCallerStr(detour), d < 8 ? @"" : @" FAILED (8 already)");
        return d < 8 ? 0 : -1;
    }
    MSLogf(@"baked hook: %#lx is not a baked site (asked from %@)", (unsigned long)((uintptr_t)target - MSGameSlide()), MSCallerStr(__builtin_return_address(0)));
    return -1;
}
__attribute__((visibility("default"))) int MSBakedHookDetach(void *target, void *detour) {
    for (int i = 0; i < MS_BH_COUNT; i++) {
        if (!g_bhSlot[i] || kMSBakedHooks[i].entry + MSGameSlide() != (uintptr_t)target) continue;
        int rc = -1; os_unfair_lock_lock(&g_bhLock);
        int d = g_bhDepth[i];
        if (d && g_bhDet[i][d - 1] == detour) { *(void *volatile *)g_bhSlot[i] = g_bhPrev[i][d - 1]; g_bhDepth[i] = d - 1; rc = 0; }
        os_unfair_lock_unlock(&g_bhLock);
        if (rc) MSLogf(@"baked hook %s: detach of %@ refused (depth %d, newest %@)", kMSBakedHooks[i].name, MSCallerStr(detour), d,
                       d ? MSCallerStr(g_bhDet[i][d - 1]) : @"none");
        return rc;                                               /* only the newest detour can come off */
    }
    MSLogf(@"baked hook: detach at %#lx, not a baked site (asked from %@)", (unsigned long)((uintptr_t)target - MSGameSlide()), MSCallerStr(__builtin_return_address(0)));
    return -1;
}
/* RED4ext asks where the game is (its root = 4 folders up from this). */
__attribute__((visibility("default"))) int MSGameExecutablePath(char *buf, uint32_t *size) { return ms_NSGetExecutablePath(buf, size); }

static void MSInstallBakedHooks(void) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)MSGameHeader(); intptr_t slide = MSGameSlide();
    if (!mh) return;
    uintptr_t base = 0; const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize))
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, "__DATA"))
            base = ((const struct segment_command_64 *)lc)->vmaddr + ((const struct segment_command_64 *)lc)->vmsize - MS_BH_SLOTS_FROM_END + slide;
    if (!base) return;
    for (int k = 0; k < MS_BH_AUX_COUNT; k++) g_bhAux[k] = kMSBakedAuxUnslid[k] + slide;
    BOOL on = MSConfig()[@"BakedHooks"] ? [MSConfig()[@"BakedHooks"] boolValue] : YES;
    NSMutableArray *st = [NSMutableArray array];
    for (int i = 0; i < MS_BH_COUNT; i++) {
        uintptr_t entry = kMSBakedHooks[i].entry + slide; const uint32_t *w = (const uint32_t *)entry;
        if (!MSInGameText(w) || (w[0] & 0x9f00001f) != 0x90000010 || w[2] != 0xd61f0200) { [st addObject:[NSString stringWithFormat:@"%s not baked", kMSBakedHooks[i].name]]; continue; }
        g_bhCont[i] = entry + 12; g_bhSlot[i] = base + 8 * i;
        *(volatile uintptr_t *)(base + 8 * i) = (uintptr_t)(on && kMSBakedHook[i] ? kMSBakedHook[i] : kMSBakedOrig[i]);
        [st addObject:[NSString stringWithFormat:@"%s %@", kMSBakedHooks[i].name, on && kMSBakedHook[i] ? @"hooked" : @"pass-through"]]; }
    MSLogf(@"baked hooks: %@", [st componentsJoinedByString:@", "]);
}

/* ---------------------------------------------------------------- output (drawable) resolution
 * GameWindowDelegate setLayerResolution:heigh:hdrMode: is how the engine sizes the CAMetalLayer it presents to; the
 * Resolution option only sets what it renders before upscaling. Logged with the caller to see where the engine's
 * output size comes from. */
static IMP g_origSetLayerRes, g_origCreateLayer;
static void ms_setLayerResolution(id self, SEL _cmd, unsigned w, unsigned h, unsigned char hdr) {
    static int n; if (n++ < 10) MSLogf(@"game sets output (drawable) resolution %ux%u (hdr %d) from %@; screen scale %.2f", w, h, hdr, MSBacktraceStr(4),
                                       [NSScreen.mainScreen backingScaleFactor]);
    ((void (*)(id, SEL, unsigned, unsigned, unsigned char))g_origSetLayerRes)(self, _cmd, w, h, hdr);
    if (g_settingsPoke) g_settingsPoke();                          /* graphics settings applied in the game's menu */
}
static void ms_createMetalLayer(id self, SEL _cmd, unsigned w, unsigned h) {
    MSLogf(@"game creates its Metal layer %ux%u from %@", w, h, MSBacktraceStr(4));
    ((void (*)(id, SEL, unsigned, unsigned))g_origCreateLayer)(self, _cmd, w, h);
}
static void MSHookGameWindow(void) {
    Class c = objc_getClass("GameWindowDelegate"); if (!c) return;
    Method m = class_getInstanceMethod(c, sel_registerName("setLayerResolution:heigh:hdrMode:"));
    if (m) g_origSetLayerRes = method_setImplementation(m, (IMP)ms_setLayerResolution);
    Method k = class_getInstanceMethod(c, sel_registerName("createMetalLayerWithWidth:height:"));
    if (k) g_origCreateLayer = method_setImplementation(k, (IMP)ms_createMetalLayer);
    MSLogf(@"output resolution hooks: %d %d (method types %s / %s)", m != NULL, k != NULL, m ? method_getTypeEncoding(m) : "-", k ? method_getTypeEncoding(k) : "-");
}

static IMP g_origEngineStart;
/* what the game's audio output looks like (once, 10 s after its engine starts): channel counts and the 3D rendering
   settings of its nodes - to learn where the audio threads' CPU time goes. Read only. */
static void MSAudioGraphLog(id eng) {
    @try {
        NSMutableString *m = [NSMutableString string];
        id out = [eng valueForKey:@"outputNode"], mix = [eng valueForKey:@"mainMixerNode"];
        id fo = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(out, NSSelectorFromString(@"outputFormatForBus:"), 0);
        id fm = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(mix, NSSelectorFromString(@"outputFormatForBus:"), 0);
        [m appendFormat:@"output %u ch %.0f Hz, main mixer %u ch", [[fo valueForKey:@"channelCount"] unsignedIntValue], [[fo valueForKey:@"sampleRate"] doubleValue], [[fm valueForKey:@"channelCount"] unsignedIntValue]];
        NSCountedSet *kinds = [NSCountedSet set]; NSMutableSet *algos = [NSMutableSet set];
        for (id nd in [eng valueForKey:@"attachedNodes"]) {
            [kinds addObject:NSStringFromClass([nd class])];
            id f = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(nd, NSSelectorFromString(@"outputFormatForBus:"), 0);
            NSString *a = [nd respondsToSelector:NSSelectorFromString(@"renderingAlgorithm")] ? [NSString stringWithFormat:@"%@ algo %@ src %@ %u ch", NSStringFromClass([nd class]),
                [nd valueForKey:@"renderingAlgorithm"], [nd respondsToSelector:NSSelectorFromString(@"sourceMode")] ? [nd valueForKey:@"sourceMode"] : @"-", [[f valueForKey:@"channelCount"] unsignedIntValue]] : nil;
            if (a) [algos addObject:a];
            if ([NSStringFromClass([nd class]) containsString:@"Environment"] && [nd respondsToSelector:NSSelectorFromString(@"outputType")])
                [algos addObject:[NSString stringWithFormat:@"environment outputType %@ in %u ch", [nd valueForKey:@"outputType"], [[f valueForKey:@"channelCount"] unsignedIntValue]]];
        }
        for (NSString *k in kinds) [m appendFormat:@", %lu x %@", (unsigned long)[kinds countForObject:k], k];
        MSLogf(@"audio graph: %@ | %@", m, [algos.allObjects componentsJoinedByString:@"; "]);
    } @catch (NSException *e) { MSLogf(@"audio graph: not readable (%@)", e.reason); }
}
static BOOL ms_engineStart(id self, SEL _cmd, NSError **err) {
    @synchronized (g_audioEngines) { [g_audioEngines addObject:self]; }
    BOOL ok = ((BOOL (*)(id, SEL, NSError **))g_origEngineStart)(self, _cmd, err);
    static int said; if (ok && said++ < 2) { __weak id w = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ id e = w; if (e) MSAudioGraphLog(e); }); }
    return ok;
}
/* ---------------------------------------------------------------- audio: autorelease pools for per-tick AVAudio setters
 * Wwise's audio thread (AK::AudioMgr) updates every 3D voice each tick - -[AVAudioPlayerNode setPosition:] and friends.
 * AVFAudio autoreleases inside those calls and that thread never drains a pool, so its pool pages piled up for the
 * whole session (malloc sampler: 4 KB pool pages from libobjc <- AudioToolboxCore <- AVFAudio <- Cyberpunk2077). Each
 * call now runs in its own @autoreleasepool. Only methods whose type encoding matches exactly are wrapped;
 * AudioPools = NO turns it off. */
typedef struct { float a, b, c; } MSF3;
typedef struct { Class cls; SEL sel; IMP orig; } MSAudioOrig;
static MSAudioOrig g_audioOrig[64]; static int g_audioOrigN;
static IMP MSAudioOrigFor(id self, SEL sel) {
    for (Class c = object_getClass(self); c; c = class_getSuperclass(c))
        for (int i = 0; i < g_audioOrigN; i++) if (g_audioOrig[i].cls == c && g_audioOrig[i].sel == sel) return g_audioOrig[i].orig;
    return NULL;
}
static void ms_audioSetF3(id self, SEL sel, MSF3 v) { IMP o = MSAudioOrigFor(self, sel); if (o) @autoreleasepool { ((void (*)(id, SEL, MSF3))o)(self, sel, v); } }
static void ms_audioSetF(id self, SEL sel, float v) { IMP o = MSAudioOrigFor(self, sel); if (o) @autoreleasepool { ((void (*)(id, SEL, float))o)(self, sel, v); } }
static void MSInstallAudioPools(void) {
    if ([MSConfig()[@"AudioPools"] isEqual:@NO]) return;
    NSArray *classes = @[ @"AVAudioPlayerNode", @"AVAudioMixerNode", @"AVAudioEnvironmentNode", @"AVAudioUnitSampler",
                          @"AVAudioSourceNode", @"AVAudioMixingDestination", @"AVAudioInputNode" ];
    NSArray *f3 = @[ @"setPosition:", @"setListenerPosition:", @"setListenerAngularOrientation:" ];
    NSArray *f1 = @[ @"setObstruction:", @"setOcclusion:", @"setReverbBlend:", @"setVolume:", @"setPan:", @"setRate:" ];
    int n = 0;
    for (NSString *cn in classes) {
        Class c = NSClassFromString(cn); if (!c) continue;
        for (NSString *sn in [f3 arrayByAddingObjectsFromArray:f1]) {
            SEL sel = NSSelectorFromString(sn); Method m = class_getInstanceMethod(c, sel); if (!m) continue;
            Class def = c; while (class_getSuperclass(def) && class_getInstanceMethod(class_getSuperclass(def), sel) == m) def = class_getSuperclass(def);
            BOOL done = NO; for (int i = 0; i < g_audioOrigN; i++) if (g_audioOrig[i].cls == def && g_audioOrig[i].sel == sel) done = YES;
            if (done || g_audioOrigN >= 64) continue;
            BOOL isF3 = [f3 containsObject:sn];
            char *rt = method_copyReturnType(m), *at = method_copyArgumentType(m, 2);
            BOOL ok = rt && at && !strcmp(rt, "v") && method_getNumberOfArguments(m) == 3 &&
                      (isF3 ? (strncmp(at, "{", 1) == 0 && strstr(at, "=fff}") != NULL) : !strcmp(at, "f"));
            free(rt); free(at);
            if (!ok) { MSLogf(@"audio pools: %@ %@ has an unexpected type - left alone", NSStringFromClass(def), sn); continue; }
            g_audioOrig[g_audioOrigN].cls = def; g_audioOrig[g_audioOrigN].sel = sel;
            g_audioOrig[g_audioOrigN].orig = method_getImplementation(m); g_audioOrigN++;
            method_setImplementation(m, isF3 ? (IMP)ms_audioSetF3 : (IMP)ms_audioSetF); n++;
        }
    }
    MSLogf(@"audio pools: %d AVAudio setters run in their own autorelease pool", n);
}
/* Audio session: nothing set one up, so iOS used its default (SoloAmbient) and the ring/silent switch muted the game.
 * Playback plays through silent mode. Start screen "Sound in silent mode" (CyPortSilentModeSound) / plist
 * SilentModeSound = NO goes back to Ambient (follows the switch); "Mix with other audio" (CyPortMixAudio) / plist
 * MixAudio keeps other apps' music playing. Set at launch and again at PLAY (the switches may have changed), and
 * re-activated after a call or Siri interrupted it. AVFAudio through the runtime: the shim doesn't link it. */
static void MSAudioSessionSetup(const char *why) {
    static void *av; if (!av) av = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
    Class c = NSClassFromString(@"AVAudioSession"); if (!c) { MSLogf(@"audio: no AVAudioSession"); return; }
    id s = ((id (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"sharedInstance"));
    id sv = MSConfig()[@"SilentModeSound"], mv = MSConfig()[@"MixAudio"];
    BOOL silentOK = [sv respondsToSelector:@selector(boolValue)] ? [sv boolValue] : MSPref(@"CyPortSilentModeSound", 1) != 0;
    BOOL mix = [mv respondsToSelector:@selector(boolValue)] ? [mv boolValue] : MSPref(@"CyPortMixAudio", 0) != 0;
    NSString *cat = silentOK ? @"AVAudioSessionCategoryPlayback" : (mix ? @"AVAudioSessionCategoryAmbient" : @"AVAudioSessionCategorySoloAmbient");
    NSUInteger opts = silentOK && mix ? 1 /* MixWithOthers */ : 0;
    NSError *e = nil;
    BOOL ok = ((BOOL (*)(id, SEL, id, id, NSUInteger, NSError **))objc_msgSend)(s, NSSelectorFromString(@"setCategory:mode:options:error:"), cat, @"AVAudioSessionModeDefault", opts, &e);
    /* Bigger audio hardware buffer: iOS's default (~5 ms, 256 frames at 48 kHz) wakes the audio IO thread ~190 times a
       second while the game's Wwise mixer makes 1024-frame (21 ms) blocks anyway; the IO thread used 10-13 % of a core
       in gameplay. 20 ms means a quarter of the wake-ups, a little more audio latency, fewer dropouts when the phone is
       busy. AudioBufferMs (macshim.plist, default 20, 0 = iOS's default). */
    double bufMs = MSCfgD(@"AudioBufferMs", 20);
    if (bufMs > 0) { NSError *eb = nil;
        ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(s, NSSelectorFromString(@"setPreferredIOBufferDuration:error:"), bufMs / 1000.0, &eb); }
    NSError *e2 = nil;
    BOOL act = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(s, NSSelectorFromString(@"setActive:error:"), YES, &e2);
    static int bsaid; if (bsaid++ < 3) MSLogf(@"audio: hardware buffer %.1f ms at %.0f Hz (asked %.0f ms)",
        ((double (*)(id, SEL))objc_msgSend)(s, NSSelectorFromString(@"IOBufferDuration")) * 1000,
        ((double (*)(id, SEL))objc_msgSend)(s, NSSelectorFromString(@"sampleRate")), bufMs);
    MSLogf(@"audio (%s): %@%@ - %@%@%@", why, [cat substringFromIndex:22], opts ? @" + mix" : @"", silentOK ? @"plays in silent mode" : @"silent switch mutes the game",
           ok ? @"" : [NSString stringWithFormat:@", category failed: %@", e.localizedDescription], act ? @"" : [NSString stringWithFormat:@", activate failed: %@", e2.localizedDescription]);
}
/* The 1.6.1 log said "hardware buffer 10.0 ms (asked 20 ms)" - read right after setActive, before the game's audio
   started. 20 s into the game: what iOS really uses now; if it is still under what was asked, ask once more (the
   game's audio is running by then) and log what that gave. */
static void MSAudioBufferRecheck(void) {
    double bufMs = MSCfgD(@"AudioBufferMs", 20); if (bufMs <= 0) return;
    Class c = NSClassFromString(@"AVAudioSession"); if (!c) return;
    id s = ((id (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"sharedInstance"));
    double (*getD)(id, SEL) = (double (*)(id, SEL))objc_msgSend;
    double cur = getD(s, NSSelectorFromString(@"IOBufferDuration")) * 1000;
    if (cur >= bufMs * 0.75) { MSLogf(@"audio: in game the hardware buffer is %.1f ms (asked %.0f ms)", cur, bufMs); return; }
    NSError *e = nil;
    BOOL ok = ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(s, NSSelectorFromString(@"setPreferredIOBufferDuration:error:"), bufMs / 1000.0, &e);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        MSLogf(@"audio: in game the hardware buffer was %.1f ms, asked %.0f ms again%@ -> now %.1f ms (preferred %.1f ms)", cur, bufMs,
               ok ? @"" : [NSString stringWithFormat:@" (failed: %@)", e.localizedDescription],
               getD(s, NSSelectorFromString(@"IOBufferDuration")) * 1000, getD(s, NSSelectorFromString(@"preferredIOBufferDuration")) * 1000);
    });
}
static void MSInstallBackgroundFreeze(void) {
    MSInstallAudioPools();
    dispatch_async(dispatch_get_main_queue(), ^{ MSAudioSessionSetup("launch"); });   /* once UIKit runs, not inside dyld */
    [NSNotificationCenter.defaultCenter addObserverForName:@"AVAudioSessionInterruptionNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
        if ([n.userInfo[@"AVAudioSessionInterruptionTypeKey"] unsignedIntegerValue] != 0 /* Ended */) return;
        MSAudioSessionSetup("after interruption");
        NSArray *es; @synchronized (g_audioEngines) { es = g_audioEngines.allObjects; }
        for (id e in es) if (!((BOOL (*)(id, SEL))objc_msgSend)(e, NSSelectorFromString(@"isRunning"))) { NSError *er = nil;
            ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(e, NSSelectorFromString(@"startAndReturnError:"), &er); }
    }];
    g_audioEngines = [NSHashTable weakObjectsHashTable];
    Class c = NSClassFromString(@"AVAudioEngine");
    Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(@"startAndReturnError:")) : NULL;
    if (m) g_origEngineStart = method_setImplementation(m, (IMP)ms_engineStart);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if ([MSConfig()[@"BackgroundFreeze"] isEqual:@NO]) return;
        g_inBackground = YES;
        NSArray *es; @synchronized (g_audioEngines) { es = g_audioEngines.allObjects; }
        for (id e in es) ((void (*)(id, SEL))objc_msgSend)(e, NSSelectorFromString(@"pause"));
        MSLogf(@"background: %lu audio engine(s) paused", (unsigned long)es.count);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        if (!g_inBackground) return;
        NSArray *es; @synchronized (g_audioEngines) { es = g_audioEngines.allObjects; }
        for (id e in es) { NSError *er = nil;
            if (!((BOOL (*)(id, SEL, NSError **))objc_msgSend)(e, NSSelectorFromString(@"startAndReturnError:"), &er)) MSLogf(@"foreground: audio engine restart failed: %@", er); }
        g_inBackground = NO;
    }];
}

/* ---------------------------------------------------------------- bundled plugins (ModSupport/)
 * The plugin dylibs ship in Frameworks/ (signed with the app by Xcode, build.sh or any sideloader); their data ships in
 * ModSupport/game/, a mirror of the game folder. At start: the data is copied into the game folder when the pack is new
 * (a plugin seen for the first time goes to CyPort/disabled-plugins: off until the Mods screen turns it on), and every
 * plugin folder gets a link <Name>/<dylib> -> the bundle's copy, so RED4ext's loader and the Mods screen work as with a
 * plugin in Documents. The plugins find their data next to their own dylib (dladdr / _dyld_get_image_name): for the
 * bundled images both answer with the link's path. */
static NSDictionary<NSString *, NSString *> *g_plBundleToLink;            /* realpath of Frameworks/<dylib> -> link path */
static os_unfair_lock g_plLock = OS_UNFAIR_LOCK_INIT;
static int (*g_realDladdr)(const void *, Dl_info *);
static const char *(*g_realImageName)(uint32_t);
static const char *MSPluginLinkFor(const char *path) {
    if (!path) return NULL;
    os_unfair_lock_lock(&g_plLock); NSString *l = g_plBundleToLink[@(path)]; os_unfair_lock_unlock(&g_plLock);
    return l.fileSystemRepresentation;                     /* the string lives as long as the dictionary (never replaced) */
}
static int ms_pl_dladdr(const void *a, Dl_info *i) {
    int r = g_realDladdr(a, i); const char *l; if (r && (l = MSPluginLinkFor(i->dli_fname))) i->dli_fname = l; return r;
}
static const char *ms_pl_imageName(uint32_t k) { const char *n = g_realImageName(k), *l = MSPluginLinkFor(n); return l ?: n; }
static void MSPluginPatchImports(const struct mach_header_64 *mh, const char *name) {
    const struct load_command *lc = (const void *)(mh + 1); intptr_t slide = 0; int n = 0;
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd != LC_SEGMENT_64) continue; const struct segment_command_64 *sg = (const void *)lc;
        if (!strcmp(sg->segname, "__TEXT")) slide = (intptr_t)mh - (intptr_t)sg->vmaddr;
        const struct section_64 *s = (const void *)(sg + 1);
        for (uint32_t j = 0; j < sg->nsects; j++, s++) {
            uint32_t t = s->flags & SECTION_TYPE; if (t != S_NON_LAZY_SYMBOL_POINTERS && t != S_LAZY_SYMBOL_POINTERS) continue;
            void **p = (void **)(s->addr + slide);
            for (size_t k = 0; k < s->size / sizeof(void *); k++) {
                void *v = p[k], *w = v == (void *)g_realDladdr ? (void *)ms_pl_dladdr : v == (void *)g_realImageName ? (void *)ms_pl_imageName : NULL;
                if (!w) continue;
                vm_protect(mach_task_self(), (vm_address_t)&p[k], sizeof(void *), 0, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                p[k] = w; n++;
            }
        }
    }
    MSLogf(@"mod support: %s finds its folder through the link (%d imports)", strrchr(name, '/') ? strrchr(name, '/') + 1 : name, n);
}
static void MSPluginImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info i; if (!g_realDladdr(mh, &i) || !MSPluginLinkFor(i.dli_fname)) return;
    MSPluginPatchImports((const struct mach_header_64 *)mh, i.dli_fname);
}
/* the Mods screen's folder (shim/ModManager.swift ModStore.init): next to the game folder, else Documents/CyPort */
static NSString *MSModFolder(NSString *root) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *c = [root.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"CyPort"], *probe = [c stringByAppendingPathComponent:@".probe"];
    if ([fm createDirectoryAtPath:c withIntermediateDirectories:YES attributes:nil error:nil] && [fm createFileAtPath:probe contents:[NSData data] attributes:nil]) {
        [fm removeItemAtPath:probe error:nil]; return c;
    }
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"CyPort"];
}
static BOOL MSHookSitesBaked(void) { return g_bhSlot[MS_BH_WINMAIN] && g_bhSlot[MS_BH_ADDSTATE]; }
/* YES when RED4ext may load (the bundled plugins are set up, or the app has no plugin pack) */
static BOOL MSModSupportPrepare(NSString *root) {
    NSString *ms = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"ModSupport"], *fw = NSBundle.mainBundle.privateFrameworksPath;
    NSData *md = [NSData dataWithContentsOfFile:[ms stringByAppendingPathComponent:@"manifest.json"]];
    NSDictionary *man = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (![man isKindOfClass:NSDictionary.class]) { [ud removeObjectForKey:@"CyPortModPlugins"]; return YES; }   /* no pack: Documents plugins as before */
    if (MSIsMultiGame() || !MSHookSitesBaked()) {
        [ud setObject:@"nohooks" forKey:@"CyPortModPlugins"];
        MSLogf(@"mod support: the plugins are in the app, but this game program has no hook sites (they need Cyberpunk 2.5.0 from Steam, in an app built for that one version) - plugins stay off");
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *cy = MSModFolder(root), *off = [cy stringByAppendingPathComponent:@"disabled-plugins"], *live = [root stringByAppendingPathComponent:@"red4ext/plugins"];
    [fm createDirectoryAtPath:off withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:live withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary<NSString *, NSString *> *dylibOf = [NSMutableDictionary dictionary];
    for (NSDictionary *p in man[@"plugins"]) if ([p isKindOfClass:NSDictionary.class] && [p[@"name"] length] && [p[@"dylib"] length]) dylibOf[p[@"name"]] = p[@"dylib"];
    /* a plugin's folder: where it is now (on or off); one seen for the first time starts off */
    NSString *(^home)(NSString *) = ^NSString *(NSString *name) {
        NSString *l = [live stringByAppendingPathComponent:name];
        return [fm fileExistsAtPath:l] ? l : [off stringByAppendingPathComponent:name];
    };
    /* 1. data, when the pack changed (user files such as CET's config, mods and logs are not in the mirror) */
    NSString *stampPath = [cy stringByAppendingPathComponent:@"modsupport.json"];
    NSData *sd = [NSData dataWithContentsOfFile:stampPath];
    NSDictionary *stamp = sd ? [NSJSONSerialization JSONObjectWithData:sd options:0 error:nil] : nil;
    NSString *pack = [man[@"pack"] description] ?: @"?";
    if (![stamp isKindOfClass:NSDictionary.class] || ![[stamp[@"pack"] description] isEqual:pack]) {
        NSString *src = [ms stringByAppendingPathComponent:@"game"]; int files = 0, fails = 0;
        NSDirectoryEnumerator *en = [fm enumeratorAtPath:src];
        for (NSString *rel in en) {
            if (![en.fileAttributes[NSFileType] isEqual:NSFileTypeRegular]) continue;
            NSArray *c = rel.pathComponents; NSString *dst;
            if (c.count > 3 && [c[0] isEqual:@"red4ext"] && [c[1] isEqual:@"plugins"])
                dst = [home(c[2]) stringByAppendingPathComponent:[NSString pathWithComponents:[c subarrayWithRange:NSMakeRange(3, c.count - 3)]]];
            else dst = [root stringByAppendingPathComponent:rel];
            [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            [fm removeItemAtPath:dst error:nil];
            if ([fm copyItemAtPath:[src stringByAppendingPathComponent:rel] toPath:dst error:nil]) files++; else fails++;
        }
        [[NSJSONSerialization dataWithJSONObject:@{ @"pack": pack } options:0 error:nil] writeToFile:stampPath atomically:YES];
        MSLogf(@"mod support: plugin pack %@ unpacked (%d files%@)", pack, files, fails ? [NSString stringWithFormat:@", %d FAILED", fails] : @"");
    }
    /* 2. links to the bundle's dylibs (the bundle path changes with every app update) */
    NSMutableDictionary *map = [NSMutableDictionary dictionary]; NSMutableArray *on = [NSMutableArray array];
    for (NSString *name in dylibOf) {
        NSString *dir = home(name), *link = [dir stringByAppendingPathComponent:dylibOf[name]], *target = [fw stringByAppendingPathComponent:dylibOf[name]];
        if (![fm fileExistsAtPath:target]) { MSLogf(@"mod support: %@ missing from the app", dylibOf[name]); continue; }
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:link error:nil];
        if (![fm createSymbolicLinkAtPath:link withDestinationPath:target error:nil]) { MSLogf(@"mod support: link for %@ FAILED", name); continue; }
        char rp[PATH_MAX]; if (realpath(target.fileSystemRepresentation, rp))
            map[@(rp)] = [[live stringByAppendingPathComponent:name] stringByAppendingPathComponent:dylibOf[name]];
        if ([dir hasPrefix:live]) [on addObject:name];
    }
    os_unfair_lock_lock(&g_plLock); g_plBundleToLink = [map copy]; os_unfair_lock_unlock(&g_plLock);
    g_realDladdr = dlsym(RTLD_DEFAULT, "dladdr"); g_realImageName = dlsym(RTLD_DEFAULT, "_dyld_get_image_name");
    if (g_realDladdr && g_realImageName) _dyld_register_func_for_add_image(MSPluginImageAdded);
    [ud setObject:@"ok" forKey:@"CyPortModPlugins"];
    MSLogf(@"mod support: %lu bundled plugins, on: %@", (unsigned long)dylibOf.count, on.count ? [on componentsJoinedByString:@", "] : @"none");
    return YES;
}

/* RED4ext (iOS build, Frameworks/RED4ext.dylib): loaded once the game folder is known and before the game's main(),
 * like DYLD_INSERT_LIBRARIES on macOS. Its hooks go through the baked slots (MSBakedHookAttach). RED4ext = NO skips it. */
static void MSLoadRED4ext(void) {
    if (MSIsMultiGame()) { MSModSupportPrepare(nil); return; }      /* only tells the Mods screen why the plugins are off */
    if (MSConfig()[@"RED4ext"] && ![MSConfig()[@"RED4ext"] boolValue]) return;
    NSString *p = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"RED4ext.dylib"];
    if (![NSFileManager.defaultManager fileExistsAtPath:p]) return;
    if (!MSHookSitesBaked()) { MSLogf(@"RED4ext: not loaded, this game program has no hook sites (Steam Mac 2.5.0 only)"); MSModSupportPrepare(nil); return; }
    NSString *root = MSDataRoot();
    if (root && !MSModSupportPrepare(root)) return;
    void *h = dlopen(p.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    MSLogf(@"RED4ext: %s", h ? "loaded" : dlerror());
}

__attribute__((constructor)) static void MSInit(void) {
    @autoreleasepool {
        MSOpenLog();
        if (!MSIsMultiGame()) { MSInstallFreeHook(); MSInstallBakedHooks(); }   /* several versions: after MacShimMain loaded the game */
        MSInstallBackgroundFreeze();
        if (getenv("MACSHIM_PROBE_VA")) MSProbeVA();
        NSFileManager *fm = NSFileManager.defaultManager; NSString *internal = MSInternalRoot();
        [fm createDirectoryAtPath:internal withIntermediateDirectories:YES attributes:nil error:nil];     /* shows up in Files > On My iPad/iPhone */
        NSString *root = MSDataRoot();
        if (root) {
            NSString *exe = [root stringByAppendingPathComponent:@"Cyberpunk2077.app/Contents/MacOS"], *ph = [exe stringByAppendingPathComponent:@"Cyberpunk2077"];
            if (![fm fileExistsAtPath:ph]) {            /* realpath() on the pretend executable must succeed */
                [fm createDirectoryAtPath:exe withIntermediateDirectories:YES attributes:nil error:nil];
                [@"" writeToFile:ph atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
            if (!g_external) for (NSString *d in @[ @"r6/cache", @"r6/config" ]) [fm createDirectoryAtPath:[root stringByAppendingPathComponent:d] withIntermediateDirectories:YES attributes:nil error:nil];
            chdir(root.fileSystemRepresentation);
            MSLogf(@"game folder (%@): %@", g_external ? @"external" : @"internal", root);
            MSLoadRED4ext();
        } else MSLogf(@"no game folder yet - setup screen will appear when the game starts");
        MSAddMacAPIs();
        MSHookGameWindow();
        [NSApplication sharedApplication];
        MSMainAsync(^{
            MSHookControllerEffects();
            [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
                /* the relief itself runs on the progress worker (MSStartReadProgress): malloc_zone_pressure_relief locks
                   malloc's zones while it walks them, and on the main thread that stalled UIKit and the frame (idea from
                   flyingsquirrel0419's fork); warnings come in bursts, the worker relieves once */
                g_memWarnPending = YES;
                static int k; if (k++ < 20) MSLogf(@"memory warning from iOS (footprint %.0f MB, %.0f MB left) - relief on the worker",
                                                   MSFootprintMB(), os_proc_available_memory() / 1048576.0);
            }];
            if (GCKeyboard.coalescedKeyboard) MSAttachKeyboard(GCKeyboard.coalescedKeyboard);
            [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { MSAttachKeyboard(n.object); }];
            [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
                MSMainAsync(^{ MSReleaseHeldInput("keyboard disconnected"); });
            }];
            for (GCMouse *m in GCMouse.mice) MSAttachMouse(m);
            [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { GCMouse *gm = n.object; MSMainAsync(^{ MSAttachMouse(gm); }); }];
            [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
                GCMouse *gm = n.object;
                MSMainAsync(^{                               /* never leave a button held */
                    [g_gcmMice removeObject:gm]; [g_gcmUsed removeObject:gm]; MSGCMouseRecount();
                    MSLogf(@"mouse disconnected (%d still in use)", (int)g_gcmCount);
                    MSHostView *h = g_hostView; if (!h) return;
                    if (g_gcmRight) { g_gcmRight = NO; [h msButton:NO right:YES at:MSGCMouseAt(h)]; }
                    if (g_gcmMiddle) MSGCMouseMiddle(NO);
                    if (g_leftBy == 2) MSLeftPress(2, NO);
                });
            }];
        });
    }
}

/* ---------------------------------------------------------------- test aid: BlockNetwork = YES makes internet
 * connections and DNS lookups fail (local/unix sockets untouched), to see whether the online menu code is involved. */
#include <netdb.h>
#include <sys/socket.h>
static BOOL MSBlockNet(void) { static int v = -1; if (v < 0) v = [MSConfig()[@"BlockNetwork"] boolValue]; return v; }
static int ms_connect(int s, const struct sockaddr *a, socklen_t l) {
    if (MSBlockNet() && a && (a->sa_family == AF_INET || a->sa_family == AF_INET6)) {
        static _Atomic int n; if (n++ < 3) MSLogf(@"BlockNetwork: refused a connection");
        errno = ENETUNREACH; return -1;
    }
    return connect(s, a, l);
}
static int ms_getaddrinfo(const char *h, const char *sv, const struct addrinfo *hi, struct addrinfo **res) {
    if (MSBlockNet()) { static _Atomic int n; if (n++ < 5) MSLogf(@"BlockNetwork: refused lookup of %s", h ?: "?"); return EAI_FAIL; }
    return getaddrinfo(h, sv, hi, res);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *replacement, *original; } g_interpose[] = {
    { (const void *)ms_connect, (const void *)connect }, { (const void *)ms_getaddrinfo, (const void *)getaddrinfo },
};

/* ---------------------------------------------------------------- audio graph (rerouted from AudioToolbox)
 * Logs what iOS asks of the game's render callback (frames per call, buffer layout) - iOS IO buffers differ from
 * macOS - and NoAudio = YES keeps the graph stopped. */
#include <AudioToolbox/AudioToolbox.h>
static AURenderCallbackStruct g_gameRender;
static _Atomic uint32_t g_maxFrames; static _Atomic int g_renderCalls;
static OSStatus ms_render(void *ref, AudioUnitRenderActionFlags *fl, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    if (frames > g_maxFrames) {
        g_maxFrames = frames;
        MSLogf(@"audio render: %u frames, %u buffers, buffer0 %u bytes x %u ch (call %d)", frames, io ? io->mNumberBuffers : 0,
               io && io->mNumberBuffers ? io->mBuffers[0].mDataByteSize : 0, io && io->mNumberBuffers ? io->mBuffers[0].mNumberChannels : 0, g_renderCalls);
    }
    g_renderCalls++;
    return g_gameRender.inputProc(g_gameRender.inputProcRefCon, fl, ts, bus, frames, io);
}
static void *MSAudioToolbox(const char *sym) {
    static void *h; if (!h) h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
    return h ? dlsym(h, sym) : NULL;
}
OSStatus ms_AUGraphSetNodeInputCallback(AUGraph g, AUNode n, UInt32 in, const AURenderCallbackStruct *cb) __asm("_AUGraphSetNodeInputCallback");
OSStatus ms_AUGraphSetNodeInputCallback(AUGraph g, AUNode n, UInt32 in, const AURenderCallbackStruct *cb) {
    static OSStatus (*real)(AUGraph, AUNode, UInt32, const AURenderCallbackStruct *); if (!real) real = MSAudioToolbox("AUGraphSetNodeInputCallback");
    MSLogf(@"audio: game render callback on node %d input %u", (int)n, in);
    if (!cb || !cb->inputProc) return real(g, n, in, cb);
    g_gameRender = *cb; AURenderCallbackStruct w = { ms_render, NULL };
    return real(g, n, in, &w);
}
OSStatus ms_AUGraphStart(AUGraph g) __asm("_AUGraphStart");
OSStatus ms_AUGraphStart(AUGraph g) {
    static OSStatus (*real)(AUGraph); if (!real) real = MSAudioToolbox("AUGraphStart");
    if ([MSConfig()[@"NoAudio"] boolValue]) { MSLogf(@"audio: AUGraphStart skipped (NoAudio)"); return noErr; }
    OSStatus r = real(g); MSLogf(@"audio: AUGraphStart -> %d", (int)r); return r;
}

/* ---------------------------------------------------------------- CPU count (CPUCount setting) for sysconf / sysctl /
 * NSProcessInfo, matching sysctlbyname above */
#include <sys/sysctl.h>
static int MSCPUCount(void) { static int v = -1; if (v < 0) v = [MSConfig()[@"CPUCount"] intValue]; return v; }
long ms_sysconf(int name) __asm("_sysconf");
long ms_sysconf(int name) {
    static long (*real)(int); if (!real) real = (long (*)(int))dlsym(RTLD_NEXT, "sysconf");
    if (MSCPUCount() > 0 && (name == _SC_NPROCESSORS_ONLN || name == _SC_NPROCESSORS_CONF)) return MSCPUCount();
    return real(name);
}
int ms_sysctl(int *mib, u_int n, void *oldp, size_t *oldlenp, void *newp, size_t newlen) __asm("_sysctl");
int ms_sysctl(int *mib, u_int n, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    static int (*real)(int *, u_int, void *, size_t *, void *, size_t); if (!real) real = dlsym(RTLD_NEXT, "sysctl");
    if (MSCPUCount() > 0 && n == 2 && mib[0] == CTL_HW && (mib[1] == HW_NCPU || mib[1] == HW_AVAILCPU) && !newp && oldp && oldlenp && *oldlenp >= sizeof(int)) {
        int v = MSCPUCount(); memcpy(oldp, &v, sizeof v); *oldlenp = sizeof v; return 0;
    }
    return real(mib, n, oldp, oldlenp, newp, newlen);
}
static NSUInteger ms_procCount(id self, SEL _cmd) { return (NSUInteger)MSCPUCount(); }
__attribute__((constructor)) static void MSInstallCPUCount(void) {
    if (MSCPUCount() <= 0) return;
    Class P = NSProcessInfo.class;
    method_setImplementation(class_getInstanceMethod(P, @selector(processorCount)), (IMP)ms_procCount);
    method_setImplementation(class_getInstanceMethod(P, @selector(activeProcessorCount)), (IMP)ms_procCount);
}

/* ---------------------------------------------------------------- online services (GOG Galaxy)
 * When the main menu opens, libGameServicesGOG signs in to GOG Galaxy. There is no Galaxy client on iOS, so ~15 s later
 * Galaxy reports "authentication failed", and the game's handling of that corrupts memory and crashes (traced
 * 2026-10-12: every crash came right after that message; the engine then asserted on a trashed queue in its
 * allocator). Galaxy only delivers results inside galaxy::api::ProcessData(), so the shim makes that a no-op: the
 * sign-in just stays pending and the game plays offline. GalaxyProcessData = YES restores it. GameServices = NO
 * refuses the services library entirely (the game then crashes on a null service - kept only as a test switch). */
void *ms_dlopen(const char *path, int mode) __asm("_dlopen");
void *ms_dlopen(const char *path, int mode) {
    static void *(*real)(const char *, int); if (!real) real = (void *(*)(const char *, int))dlsym(RTLD_NEXT, "dlopen");
    if (path && strstr(path, "libGameServices") && [MSConfig()[@"GameServices"] isEqual:@NO]) {
        MSLogf(@"dlopen %s -> refused (GameServices = NO)", path); return NULL;
    }
    /* several game versions: a library by name (@rpath/..., bare name) is the loaded version's own copy */
    if (path && g_gameDir && path[0] != '/' && (!strchr(path, '/') || !strncmp(path, "@rpath/", 7) || !strncmp(path, "@executable_path/", 17))) {
        NSString *mine = [[g_gameDir stringByAppendingPathComponent:@"Frameworks"] stringByAppendingPathComponent:@(path).lastPathComponent];
        if ([NSFileManager.defaultManager fileExistsAtPath:mine]) return real(mine.fileSystemRepresentation, mode);
    }
    return real(path, mode);
}
/* Phantom Liberty (issue #33): the game asks GOG Galaxy whether the DLC is owned (Apps()->IsDlcOwned, answered through
   a listener in ProcessData) and installed (Apps()->IsDlcInstalled: a goggame-1256837418.info next to the game). Not
   signed in to Galaxy, the ownership check always fails, and a Steam / App Store copy has no goggame file - so with
   every ep1 archive on the phone the game started as if Phantom Liberty weren't there. libGalaxy's AppsFacade vtable
   (same offsets in the 2.31a, 2.5 and 2.51 copies, code checked before patching) gets two answers: installed and
   owned = the ep1 data is in archive/Mac/ep1; the owned answer reaches the listener at the next ProcessData (the
   thread Galaxy would answer on). Other products still go to Galaxy. GalaxyDLC = NO turns it off. */
#include <mach-o/getsect.h>
static const unsigned long long kMSGogPhantomLiberty = 1256837418ULL;
static BOOL (*g_galaxyIsDlcInstalled)(void *, unsigned long long);
static void (*g_galaxyIsDlcOwned)(void *, unsigned long long, void *);
static BOOL MSPhantomLibertyOnDisk(void) {
    NSString *root = g_root; if (!root) return NO;
    for (NSString *mac in @[ @"archive/Mac/ep1", @"archive/mac/ep1" ]) {
        NSString *d = [root stringByAppendingPathComponent:mac];
        if (!access([d stringByAppendingPathComponent:@"ep1_2_gamedata.archive"].fileSystemRepresentation, R_OK) &&
            !access([d stringByAppendingPathComponent:@"ep1_1_nightcity.archive"].fileSystemRepresentation, R_OK)) return YES;
    }
    return NO;
}
static BOOL ms_galaxyIsDlcInstalled(void *self, unsigned long long product) {
    if (product == kMSGogPhantomLiberty && MSPhantomLibertyOnDisk()) {
        static int said; if (!said++) MSLogf(@"GOG Galaxy: Phantom Liberty installed - yes (archive/Mac/ep1 is on the phone)");
        return YES;
    }
    return g_galaxyIsDlcInstalled ? g_galaxyIsDlcInstalled(self, product) : NO;
}
static os_unfair_lock g_dlcLock = OS_UNFAIR_LOCK_INIT;
static struct { void *listener; unsigned long long product; } g_dlcAnswers[8]; static _Atomic int g_dlcAnswerN;
static void ms_galaxyIsDlcOwned(void *self, unsigned long long product, void *listener) {
    BOOL ours = product == kMSGogPhantomLiberty && MSPhantomLibertyOnDisk();
    MSLogf(@"GOG Galaxy: game asks whether DLC %llu is owned%@", product, ours ? @" - yes (Phantom Liberty data on the phone)" : @" - asked GOG Galaxy");
    if (ours && listener) {
        os_unfair_lock_lock(&g_dlcLock);
        int n = g_dlcAnswerN; if (n < 8) { g_dlcAnswers[n].listener = listener; g_dlcAnswers[n].product = product; g_dlcAnswerN = n + 1; }
        os_unfair_lock_unlock(&g_dlcLock);
        return;
    }
    if (g_galaxyIsDlcOwned) g_galaxyIsDlcOwned(self, product, listener);
}
static void MSDeliverDlcAnswers(void) {
    if (!g_dlcAnswerN) return;
    __typeof__(g_dlcAnswers[0]) a[8];
    os_unfair_lock_lock(&g_dlcLock);
    int n = g_dlcAnswerN; memcpy(a, g_dlcAnswers, sizeof a); g_dlcAnswerN = 0;
    os_unfair_lock_unlock(&g_dlcLock);
    for (int i = 0; i < n; i++) {         /* IIsDlcOwnedListener: vtable +0x10 = OnDlcCheckSuccess(productID, owned) */
        void (*success)(void *, unsigned long long, bool) = (*(void (***)(void *, unsigned long long, bool))a[i].listener)[2];
        success(a[i].listener, a[i].product, true);
        MSLogf(@"GOG Galaxy: DLC %llu -> owned", a[i].product);
    }
}
static void MSPatchGalaxyDLC(const struct mach_header *mh) {
    if ([MSConfig()[@"GalaxyDLC"] isEqual:@NO]) { MSLogf(@"GOG Galaxy: DLC answers left to Galaxy (GalaxyDLC = NO)"); return; }
    uintptr_t base = (uintptr_t)mh, inst = base + 0x193ad4, own = base + 0x19439c;   /* AppsFacade::IsDlcInstalled / IsDlcOwned */
    const uint32_t *ci = (const uint32_t *)inst, *co = (const uint32_t *)own;
    if (ci[0] != 0xa9ba6ffc || ci[1] != 0xa90167fa || co[0] != 0xa9ba6ffc || co[1] != 0xa90167fa) {
        MSLogf(@"GOG Galaxy: unexpected libGalaxy code - DLC answers not patched"); return;
    }
    unsigned long sz = 0; int n = 0;
    uint8_t *sec = getsectiondata((const struct mach_header_64 *)mh, "__DATA_CONST", "__const", &sz);
    for (unsigned long o = 0; sec && o + 16 <= sz; o += 8) {
        uintptr_t *slot = (uintptr_t *)(sec + o);
        if (slot[0] != inst || slot[1] != own) continue;
        vm_address_t pg = (vm_address_t)slot & ~(vm_address_t)0x3fff, end = ((vm_address_t)(slot + 2) + 0x3fff) & ~(vm_address_t)0x3fff;
        if (vm_protect(mach_task_self(), pg, end - pg, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) continue;
        g_galaxyIsDlcInstalled = (BOOL (*)(void *, unsigned long long))inst; g_galaxyIsDlcOwned = (void (*)(void *, unsigned long long, void *))own;
        slot[0] = (uintptr_t)ms_galaxyIsDlcInstalled; slot[1] = (uintptr_t)ms_galaxyIsDlcOwned; n++;
        vm_protect(mach_task_self(), pg, end - pg, FALSE, VM_PROT_READ);
    }
    MSLogf(@"GOG Galaxy: DLC ownership answered by CyPort (%d vtable(s) patched, Phantom Liberty data %@)", n, MSPhantomLibertyOnDisk() ? @"found" : @"not found");
}
static void ms_galaxyProcessData(void) {
    MSDeliverDlcAnswers();
    static void (*real)(void); static int allow = -1;
    if (allow < 0) {
        allow = [MSConfig()[@"GalaxyProcessData"] boolValue];
        void *h = dlopen("@rpath/libGalaxy.dylib", RTLD_LAZY | RTLD_NOLOAD); if (!h) h = dlopen("@rpath/libGalaxy.dylib", RTLD_LAZY);
        real = h ? (void (*)(void))dlsym(h, "_ZN6galaxy3api11ProcessDataEv") : NULL;
        MSLogf(@"GOG Galaxy: ProcessData wrapper active (real %p)", real);
    }
    /* the first sign-in (startup screen) may fail normally - the "press space" screen waits for it; after that
       nothing more is delivered, so the main menu's sign-in never reports the failure that crashes the game */
    static BOOL said;
    BOOL hold = [MSConfig()[@"GalaxyHoldResults"] boolValue];        /* old approach, kept as a test switch */
    if (real && (allow || !hold || g_galaxyFailures == 0)) real();
    else if (!said) { said = YES; MSLogf(@"GOG Galaxy: holding back further results"); }
}

/* libGameServicesGOG doesn't link the shim, so its import of galaxy::api::ProcessData is redirected at load time:
   its GOT slot holding libGalaxy's ProcessData is pointed at ms_galaxyProcessData. */
#include <mach-o/getsect.h>
static void MSPatchGalaxy(const struct mach_header *mh, intptr_t slide) {
    Dl_info di; if (!dladdr(mh, &di) || !di.dli_fname) return;
    if (strstr(di.dli_fname, "/libGalaxy.dylib")) { MSPatchGalaxyDLC(mh); return; }
    if (!strstr(di.dli_fname, "libGameServicesGOG")) return;
    void *h = dlopen("@rpath/libGalaxy.dylib", RTLD_LAZY | RTLD_NOLOAD);
    void *real = h ? dlsym(h, "_ZN6galaxy3api11ProcessDataEv") : NULL;
    if (!real) { MSLogf(@"GOG Galaxy: ProcessData not found - not patched"); return; }
    int patched = 0;
    const char *segs[][2] = { { "__DATA_CONST", "__got" }, { "__DATA", "__got" }, { "__DATA", "__la_symbol_ptr" }, { "__AUTH_CONST", "__auth_got" } };
    for (size_t k = 0; k < sizeof segs / sizeof *segs; k++) {
        unsigned long sz = 0; uint8_t *sec = getsectiondata((const struct mach_header_64 *)mh, segs[k][0], segs[k][1], &sz);
        if (!sec) continue;
        for (unsigned long o = 0; o + 8 <= sz; o += 8) {
            void **slot = (void **)(sec + o);
            if (*slot != real) continue;
            vm_address_t pg = (vm_address_t)slot & ~(vm_address_t)0x3fff;
            vm_protect(mach_task_self(), pg, 0x4000, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            *slot = (void *)ms_galaxyProcessData; patched++;
            vm_protect(mach_task_self(), pg, 0x4000, FALSE, VM_PROT_READ);
        }
    }
    MSLogf(@"GOG Galaxy: patched %d ProcessData import(s) in %s", patched, strrchr(di.dli_fname, '/') ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname);
    /* GameServicesGOG::AuthListener: OnAuthFailure tells the game "sign-in failed", and the game's handling of that on
       the main menu corrupts memory and crashes (no Galaxy client on iOS, so it always fails). Its vtable slot is
       pointed at OnAuthSuccess, so the game hears "signed in" and goes on to the menu. Offsets are for this exact
       libGameServicesGOG.dylib and are checked against the code before patching. GalaxyFakeSignIn = NO turns it off. */
    if (![MSConfig()[@"GalaxyFakeSignIn"] isEqual:@NO]) {
        uintptr_t base = (uintptr_t)mh, ok = 0, fail = 0;
        /* 2.5 and later export the listener's methods: found by name. 2.31a doesn't: its offsets, checked against the code. */
        void *me = dlopen(di.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
        if (me) {
            ok = (uintptr_t)dlsym(me, "_ZN2gs15GameServicesGOG12AuthListener13OnAuthSuccessEv");
            fail = (uintptr_t)dlsym(me, "_ZN2gs15GameServicesGOG12AuthListener13OnAuthFailureEN6galaxy3api13IAuthListener13FailureReasonE");
        }
        if (!ok || !fail) {
            ok = base + 0x1f58; fail = base + 0x1fdc;
            const uint32_t *ci = (const uint32_t *)ok, *cf = (const uint32_t *)fail;
            if (ci[0] != 0xd100c3ff || cf[0] != 0xd100c3ff || cf[4] != 0xf9400408) { MSLogf(@"GOG Galaxy: unexpected auth listener code - fake sign-in not applied"); return; }
        } else MSLogf(@"GOG Galaxy: auth listener found by name");
        int n = 0; unsigned long sz = 0;
        uint8_t *sec = getsectiondata((const struct mach_header_64 *)mh, "__DATA_CONST", "__const", &sz);
        for (unsigned long o = 0; sec && o + 8 <= sz; o += 8) {
            uintptr_t *slot = (uintptr_t *)(sec + o);
            if (*slot != fail) continue;
            vm_address_t pg = (vm_address_t)slot & ~(vm_address_t)0x3fff;
            vm_protect(mach_task_self(), pg, 0x4000, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
            *slot = ok; n++;
            vm_protect(mach_task_self(), pg, 0x4000, FALSE, VM_PROT_READ);
        }
        MSLogf(@"GOG Galaxy: sign-in failure -> success (%d vtable slot(s) patched)", n);
    }
}
__attribute__((constructor)) static void MSInstallGalaxyPatch(void) { _dyld_register_func_for_add_image(MSPatchGalaxy); }

/* ---------------------------------------------------------------- Bink video (rerouted from libBink2MacArm64) */
static void *MSBink(const char *sym) {
    static void *h; if (!h) h = dlopen("@rpath/libBink2MacArm64.dylib", RTLD_LAZY | RTLD_NOLOAD); if (!h) h = dlopen("@rpath/libBink2MacArm64.dylib", RTLD_LAZY);
    return h ? dlsym(h, sym) : NULL;
}
void *ms_BinkOpenWithOptions(const char *name, const void *opts, unsigned flags) __asm("_BinkOpenWithOptions");
void *ms_BinkOpenWithOptions(const char *name, const void *opts, unsigned flags) {
    static void *(*real)(const char *, const void *, unsigned); if (!real) real = MSBink("BinkOpenWithOptions");
    BOOL nv = [MSConfig()[@"NoVideo"] boolValue];
    void *r = nv ? NULL : real(name, opts, flags);
    MSLogf(@"Bink open %s flags %#x -> %p%s", name ? name : "(null)", flags, r, nv ? " (NoVideo)" : "");
    return r;
}
int ms_BinkStartAsyncThread(int thread, const void *param) __asm("_BinkStartAsyncThread");
int ms_BinkStartAsyncThread(int thread, const void *param) {
    static int (*real)(int, const void *); if (!real) real = MSBink("BinkStartAsyncThread");
    int r = real(thread, param); MSLogf(@"Bink async thread %d -> %d", thread, r); return r;
}

/* NSProcessInfo.physicalMemory says the same as hw.memsize (both game versions ask both): MemSizeGB, else the size
   fitted to iOS's per-app limit (MSFitMemSizeGB). The real size stays in g_realMemBytes for the launch log. */
static double MSReportedMemGB(void) { double m = [MSConfig()[@"MemSizeGB"] doubleValue]; return m > 0 ? m : MSFitMemSizeGB(); }
static unsigned long long ms_physMem(id self, SEL _cmd) { return (unsigned long long)(MSReportedMemGB() * 1073741824.0); }
/* Memory headroom by default where it is needed: phones with 10 GB+ of RAM whose per-app limit is only ~6 GB (iPhone Air /
   17 Pro (Max) inside LiveContainer or without the full entitlement). Metal promises them more GPU memory than iOS lets
   the app use, and the game was killed at character creation with ~60 MB left (issue #19: told 7 GB, footprint 6.08 GB
   at a 6.0 GB limit). Decided once, only while the start screen switch was never touched (CyPortMemoryHeadroom unset);
   CyPortHeadroomAuto remembers it for the start screen's "Restore defaults". 8 GB phones (6 GB limit, Metal 5.3 GB)
   and 12 GB phones with the full 8 GB limit keep the old default. HeadroomAuto = NO in macshim.plist turns this off. */
static void MSHeadroomAutoDecide(void) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    size_t avail = os_proc_available_memory(); if (!avail || [MSConfig()[@"HeadroomAuto"] isEqual:@NO]) return;
    task_vm_info_data_t v; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n) != KERN_SUCCESS) return;
    double limGB = (avail + v.phys_footprint) / 1073741824.0, ramGB = g_realMemBytes / 1073741824.0;
    BOOL want = ramGB >= 10 && limGB <= 6.5;
    [u setBool:want forKey:@"CyPortHeadroomAuto"];
    if (want && ![u objectForKey:@"CyPortMemoryHeadroom"]) {
        [u setBool:YES forKey:@"CyPortMemoryHeadroom"];
        MSLogf(@"memory headroom: switched on for this phone (%.1f GB of RAM but iOS lets the app use only %.2f GB) - can be turned off on the start screen", ramGB, limGB);
    }
}
__attribute__((constructor)) static void MSInstallMemSize(void) {
    g_realMemBytes = NSProcessInfo.processInfo.physicalMemory;
    MSHeadroomAutoDecide();
    if (MSReportedMemGB() <= 0) return;
    method_setImplementation(class_getInstanceMethod(NSProcessInfo.class, @selector(physicalMemory)), (IMP)ms_physMem);
}
/* frame decoding: NoBinkDecode = YES skips it (frames stay as they are) - test for Bink writing past its buffers */
int ms_BinkDoFrameAsyncMulti(void *bink, unsigned *threads, int n) __asm("_BinkDoFrameAsyncMulti");
int ms_BinkDoFrameAsyncMulti(void *bink, unsigned *threads, int n) {
    static int (*real)(void *, unsigned *, int); if (!real) real = MSBink("BinkDoFrameAsyncMulti");
    static int skip = -1; if (skip < 0) skip = [MSConfig()[@"NoBinkDecode"] boolValue];
    static _Atomic int calls; if (calls++ < 3) MSLogf(@"Bink decode %p on %d thread(s)%s", bink, n, skip ? " - skipped (NoBinkDecode)" : "");
    return skip ? 1 : real(bink, threads, n);
}
int ms_BinkDoFrameAsyncWait(void *bink, int us) __asm("_BinkDoFrameAsyncWait");
int ms_BinkDoFrameAsyncWait(void *bink, int us) {
    static int (*real)(void *, int); if (!real) real = MSBink("BinkDoFrameAsyncWait");
    static int skip = -1; if (skip < 0) skip = [MSConfig()[@"NoBinkDecode"] boolValue];
    return skip ? 1 : real(bink, us);
}
/* BINKFRAMEBUFFERS: log what the game hands Bink to decode into */
void ms_BinkGetFrameBuffersInfo(void *bink, void *fb) __asm("_BinkGetFrameBuffersInfo");
void ms_BinkGetFrameBuffersInfo(void *bink, void *fb) {
    static void (*real)(void *, void *); if (!real) real = MSBink("BinkGetFrameBuffersInfo");
    real(bink, fb);
    const uint32_t *w = fb; MSLogf(@"Bink frame buffers info %p: %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x", bink,
        w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7], w[8], w[9], w[10], w[11]);
}
void ms_BinkRegisterFrameBuffers(void *bink, void *fb) __asm("_BinkRegisterFrameBuffers");
void ms_BinkRegisterFrameBuffers(void *bink, void *fb) {
    static void (*real)(void *, void *); if (!real) real = MSBink("BinkRegisterFrameBuffers");
    const uint64_t *q = fb; MSLogf(@"Bink register buffers %p: %016llx %016llx %016llx %016llx %016llx %016llx %016llx %016llx", bink, q[0], q[1], q[2], q[3], q[4], q[5], q[6], q[7]);
    real(bink, fb);
}

/* ---------------------------------------------------------------- engine HTTP (NSURLSession): every URL is logged;
 * BlockNetwork = YES sends requests to a closed local port so they fail at once, like a phone without internet */
static IMP g_oDataTask, g_oUploadTask;
static NSURLRequest *MSNetRequest(NSURLRequest *r, const char *kind) {
    BOOL block = [MSConfig()[@"BlockNetwork"] boolValue];
    MSLogf(@"http %s %@ %@%s", kind, r.HTTPMethod, r.URL.absoluteString, block ? " (blocked)" : "");
    if (!block) return r;
    NSMutableURLRequest *m = [r mutableCopy]; m.URL = [NSURL URLWithString:@"http://127.0.0.1:9/blocked"]; m.timeoutInterval = 5; return m;
}
static id ms_dataTask(id self, SEL c, NSURLRequest *r, id done) { return ((id (*)(id, SEL, id, id))g_oDataTask)(self, c, MSNetRequest(r, "data"), done); }
static id ms_uploadTask(id self, SEL c, NSURLRequest *r, NSURL *f, id done) { return ((id (*)(id, SEL, id, id, id))g_oUploadTask)(self, c, MSNetRequest(r, "upload"), f, done); }
__attribute__((constructor)) static void MSInstallURLSession(void) {
    Class C = object_getClass([NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration]);
    Method m;
    if ((m = class_getInstanceMethod(C, @selector(dataTaskWithRequest:completionHandler:)))) g_oDataTask = method_setImplementation(m, (IMP)ms_dataTask);
    if ((m = class_getInstanceMethod(C, @selector(uploadTaskWithRequest:fromFile:completionHandler:)))) g_oUploadTask = method_setImplementation(m, (IMP)ms_uploadTask);
}


/* ---------------------------------------------------------------- one app, several game versions
 * The bundle holds Games/<version>/ (CyberpunkGame.dylib = that version's game program made loadable by
 * tools/ios_retarget.py --game-folder, its Frameworks/, game.plist, CyPortData.json) and a small starter executable
 * (app/starter.c) that calls this. The version is picked by the game data: the one whose compiled scripts
 * (r6/cache/final.redscripts) have the data folder's size; without data (or data of no installed version) the
 * version the start screen's Update chose (CyPortGameVersion), else the newest. Then its game program is loaded and
 * its main() runs exactly as an executable's would. */
extern char **environ;
__attribute__((visibility("default"))) int MacShimMain(int argc, char **argv) {
    NSString *games = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Games"];
    NSMutableArray<NSDictionary *> *vers = [NSMutableArray array];
    for (NSString *v in [NSFileManager.defaultManager contentsOfDirectoryAtPath:games error:nil]) {
        NSString *dir = [games stringByAppendingPathComponent:v];
        NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"game.plist"]];
        if (pl && [NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:@"CyberpunkGame.dylib"]])
            [vers addObject:@{ @"dir": dir, @"plist": pl }];
    }
    if (!vers.count) { MSLogf(@"starter: no game versions in %@", games); abort(); }
    [vers sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {      /* newest first */
        return [b[@"plist"][@"number"] compare:a[@"plist"][@"number"] ?: @0];
    }];
    NSDictionary *pick = nil; NSString *why = nil;
    NSString *root = MSDataRoot();
    NSString *rsPath = root ? [root stringByAppendingPathComponent:@"r6/cache/final.redscripts"] : nil;
    if (root) {      /* script mods compiled by the mod manager: its copy of the game's own blob tells the version */
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        for (NSString *d in @[ [root.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"CyPort"], [docs stringByAppendingPathComponent:@"CyPort"] ]) {
            NSString *o = [d stringByAppendingPathComponent:@"final.redscripts.original"];
            if ([NSFileManager.defaultManager fileExistsAtPath:[d stringByAppendingPathComponent:@"compiled-here"]] && [NSFileManager.defaultManager fileExistsAtPath:o]) { rsPath = o; break; }
        }
    }
    NSNumber *rs = rsPath ? [NSFileManager.defaultManager attributesOfItemAtPath:rsPath error:nil][NSFileSize] : nil;
    if (rs) for (NSDictionary *v in vers) if ([v[@"plist"][@"redscriptsSize"] isEqual:rs]) { pick = v; why = @"matches the game data"; break; }
    if (!pick) {
        NSString *want = [NSUserDefaults.standardUserDefaults stringForKey:@"CyPortGameVersion"];
        for (NSDictionary *v in vers) if ([v[@"plist"][@"version"] isEqual:want]) { pick = v; why = @"chosen on the start screen"; }
    }
    if (!pick) { pick = vers.firstObject; why = rs ? @"newest (the game data matches no installed version)" : @"newest (no game data yet)"; }
    g_gameDir = pick[@"dir"];
    NSString *dylib = [g_gameDir stringByAppendingPathComponent:@"CyberpunkGame.dylib"];
    setenv("CYPORT_GAME_DIR", g_gameDir.fileSystemRepresentation, 1);       /* the start screen (Swift) reads it */
    NSMutableArray *names = [NSMutableArray array]; for (NSDictionary *v in vers) [names addObject:v[@"plist"][@"version"] ?: @"?"];
    MSLogf(@"starter: game versions in this app: %@ - starting %@ (%@)", [names componentsJoinedByString:@", "], pick[@"plist"][@"version"], why);
    void *h = dlopen(dylib.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) { MSLogf(@"starter: could not load %@: %s", dylib, dlerror()); abort(); }
    for (uint32_t k = 0; k < _dyld_image_count(); k++) {
        const char *n = _dyld_get_image_name(k);
        if (n && strstr(n, "/CyberpunkGame.dylib") && strstr(n, g_gameDir.lastPathComponent.UTF8String)) { g_gameHeader = _dyld_get_image_header(k); break; }
    }
    if (!g_gameHeader) { MSLogf(@"starter: game image not found after loading"); abort(); }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)g_gameHeader; const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize))
        if (lc->cmd == LC_MAIN) g_gameMain = (char *)mh + ((const struct entry_point_command *)lc)->entryoff;
    if (!g_gameMain) { MSLogf(@"starter: the game program has no entry point"); abort(); }
    MSLogf(@"starter: game program %s loaded at %p (slide %#lx)", MSGame()->name, g_gameHeader, (long)MSGameSlide());
    MSInstallFreeHook(); MSInstallBakedHooks();
    const char *apple[] = { NULL };
    return ((int (*)(int, char **, char **, const char **))g_gameMain)(argc, argv, environ, apple);
}
