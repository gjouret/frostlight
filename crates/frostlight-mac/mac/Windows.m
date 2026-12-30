#import "Host.h"
#import "WindowGeometry.h"
#import "WindowStage.h"
#import "WindowLookup.h"
#import "WindowMembership.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Security/Security.h>
#import <os/log.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

// Correlate Accessibility windows with ScreenCaptureKit IDs. If this private
// lookup is unavailable, keep capture read-only rather than guessing by title.
extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *) __attribute__((weak_import));

// Immutable after startWindow(), except main-queue tracking fields below.
typedef struct {
    CGWindowID selected;
    int layer;
    AXUIElementRef app, window;
    CGRect groupDisplay;
    bool resolving;
    CGWindowID modal;
} MirrorState;

// Accessed across the main queue and serial input thread under @synchronized(owner).
typedef struct {
    CGRect bounds;
    uint8_t blockedState;
    bool blockedByHitTest, prompt;
    double blockedUntil;
    CGWindowID blockedCandidate;
} SharedState;

static MirrorState mirror;
static SharedState shared;
static NSRunningApplication *owner;
static NSSet<NSNumber *> *secondary, *members;
static NSMutableSet<NSNumber *> *seenOnScreen;
// Main queue only, kept for the whole session.
static NSMutableSet<NSNumber *> *preexisting, *spawnedChildren;
static NSMutableSet<NSNumber *> *claims;
static NSArray<NSDictionary *> *ownerRows;
static NSMutableSet<NSNumber *> *unshareable;
static atomic_uint_least64_t lastPressNs, lastReleaseNs;

static uint64_t monotonicNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static double monotonicSeconds(void) { return (double)monotonicNs() * 1e-9; }

static bool rowBounds(NSDictionary *row, CGRect *rect) {
    return CGRectMakeWithDictionaryRepresentation(
               (__bridge CFDictionaryRef)row[(__bridge id)kCGWindowBounds], rect) &&
           !CGRectIsEmpty(*rect);
}

static bool windowInfo(CGWindowID wid, bool requireVisible, bool requireNonEmpty, CGRect *rect,
                       int *layerOut, NSString **titleOut) {
    if (!wid || !owner || owner.terminated)
        return false;
    NSArray *rows =
        CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid));
    NSDictionary *row = rows.firstObject;
    if (!row || [row[(__bridge id)kCGWindowOwnerPID] intValue] != owner.processIdentifier)
        return false;
    if (requireVisible) {
        NSNumber *onScreen = row[(__bridge id)kCGWindowIsOnscreen];
        if ((onScreen && !onScreen.boolValue) || [row[(__bridge id)kCGWindowAlpha] doubleValue] <= 0)
            return false;
    }
    if (!CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)row[(__bridge id)kCGWindowBounds], rect) ||
        (requireNonEmpty && CGRectIsEmpty(*rect)))
        return false;
    if (layerOut)
        *layerOut = [row[(__bridge id)kCGWindowLayer] intValue];
    if (titleOut)
        *titleOut = row[(__bridge id)kCGWindowName];
    return true;
}

static NSString *cleanField(NSString *value) {
    NSString *s = cleanTextField(value);
    return s.length > 160 ? [s substringToIndex:160] : s;
}

static void spawnChildWindow(CGWindowID wid, BOOL floating, NSString *title) {
    if (!wid || !owner || owner.terminated)
        return;
    NSString *appName = cleanField(owner.localizedName ?: @"");
    if (!appName.length)
        appName = @"Mac";
    NSString *cleanTitle = cleanField(title);
    if (!cleanTitle.length)
        cleanTitle = appName;
    NSString *payload = [NSString stringWithFormat:@"%u\t%d\t%@\t%@\t%@", wid, owner.processIdentifier,
                                                   floating ? @"float" : @"tile", appName, cleanTitle];
    NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > 0 && data.length <= 1024)
        frostlightRecord(RECORD_CHILD_WINDOW, data.bytes, data.length);
}

static ClaimResult claimChild(CGWindowID wid) {
    if ([claims containsObject:@(wid)])
        return ClaimLost;
    mach_port_t port;
    ClaimResult result = claimWindow(owner.processIdentifier, wid, &port);
    if (result == ClaimWon)
        [claims addObject:@(wid)];
    return result;
}

static void publishBlocked(uint8_t state, CGWindowID candidate, bool byHitTest) {
    if (!owner)
        return;
    bool changed = false;
    @synchronized(owner) {
        if (state == 0) {
            candidate = 0;
            byHitTest = false;
            shared.blockedUntil = 0;
        } else if (byHitTest) {
            shared.blockedUntil = monotonicSeconds() + 3.0;
        } else {
            shared.blockedUntil = 0;
        }
        shared.blockedCandidate = candidate;
        shared.blockedByHitTest = byHitTest;
        if (shared.blockedState != state) {
            shared.blockedState = state;
            changed = true;
        }
    }
    if (changed)
        frostlightRecord(RECORD_BLOCKED, &state, sizeof(state));
}

static id attribute(AXUIElementRef element, CFStringRef key) {
    CFTypeRef value = NULL;
    if (!element || AXUIElementCopyAttributeValue(element, key, &value) != kAXErrorSuccess)
        return nil;
    return CFBridgingRelease(value);
}

static CGWindowID identifier(AXUIElementRef element) {
    CGWindowID wid = 0;
    if (!element || !_AXUIElementGetWindow || _AXUIElementGetWindow(element, &wid) != kAXErrorSuccess)
        return 0;
    return wid;
}

static void attachInput(void) {
    mirror.app = AXUIElementCreateApplication(owner.processIdentifier);
    AXUIElementSetMessagingTimeout(mirror.app, 0.2);
    for (id candidate in attribute(mirror.app, kAXWindowsAttribute)) {
        AXUIElementRef element = (__bridge AXUIElementRef)candidate;
        if (identifier(element) == mirror.selected) {
            mirror.window = (AXUIElementRef)CFRetain(element);
            return;
        }
    }
    // Floating panels (e.g. QLPreviewPanel) can be omitted from AXWindows.
    for (id key in @[ (__bridge id)kAXFocusedWindowAttribute, (__bridge id)kAXMainWindowAttribute ]) {
        id candidate = attribute(mirror.app, (__bridge CFStringRef)key);
        AXUIElementRef element = (__bridge AXUIElementRef)candidate;
        if (identifier(element) == mirror.selected) {
            mirror.window = (AXUIElementRef)CFRetain(element);
            return;
        }
    }
}

static bool included(AXUIElementRef element) {
    CGWindowID wid = identifier(element);
    @synchronized(owner) {
        if (wid == mirror.selected || [secondary containsObject:@(wid)])
            return true;
    }
    // An attached sheet has its own AX window ID, even when it is drawn
    // inline by ScreenCaptureKit and has no separate shareable window.
    if ([attribute(element, kAXRoleAttribute) isEqual:@"AXSheet"])
        return identifier((__bridge AXUIElementRef)attribute(element, kAXParentAttribute)) ==
               mirror.selected;
    return false;
}

static KeyRoute routeKeys(bool *stranded);

static KeyRoute currentRoute(void) { return routeKeys(NULL); }

// Pointer input and clipboard sync need the owner in front.
static bool activeForInput(void) { return owner.active && currentRoute() != KeyBlocked; }

bool inputFocused(void) {
    if (!mirror.selected)
        return true;
    @synchronized(owner) {
        if (shared.prompt)
            return false;
    }
    return activeForInput();
}

static AXUIElementRef elementAtPoint(CGPoint point, float timeout) {
    AXUIElementRef system = AXUIElementCreateSystemWide();
    if (timeout > 0)
        AXUIElementSetMessagingTimeout(system, timeout);
    AXUIElementRef hit = NULL;
    AXError err = AXUIElementCopyElementAtPosition(system, point.x, point.y, &hit);
    CFRelease(system);
    return err == kAXErrorSuccess ? hit : NULL;
}

static bool candidateAdmittable(CGWindowID wid, int *layerOut, NSString **titleOut) {
    CGRect rect;
    int layer = 0;
    if (!wid || wid == mirror.selected || !windowInfo(wid, true, true, &rect, &layer, titleOut))
        return false;
    if (layer != 0 && !companionIsFloatingLayer(layer))
        return false;
    if (layerOut)
        *layerOut = layer;
    return true;
}

static void reportFocusBlocked(void) {
    if (!owner || owner.terminated)
        return;
    if (owner.active && mirror.app) {
        AXUIElementRef key = (__bridge AXUIElementRef)attribute(mirror.app, kAXFocusedWindowAttribute);
        CGWindowID wid = identifier(key);
        if (candidateAdmittable(wid, NULL, NULL)) {
            publishBlocked(1, wid, false);
            return;
        }
    }
    publishBlocked(2, 0, false);
}

static CGWindowID elementWindowID(AXUIElementRef element) {
    CGWindowID wid = identifier(element);
    if (!wid)
        wid = identifier((__bridge AXUIElementRef)attribute(element, kAXWindowAttribute));
    if (!wid)
        wid = identifier((__bridge AXUIElementRef)attribute(element, kAXTopLevelUIElementAttribute));
    return wid;
}

static void reportHitBlocked(AXUIElementRef element) {
    if (!owner || owner.terminated)
        return;
    pid_t pid = 0;
    if (element && AXUIElementGetPid(element, &pid) == kAXErrorSuccess &&
        pid == owner.processIdentifier && pid != getpid()) {
        CGWindowID wid = elementWindowID(element);
        if (candidateAdmittable(wid, NULL, NULL)) {
            publishBlocked(1, wid, true);
            return;
        }
    }
    publishBlocked(2, 0, true);
}

static pid_t elementPID(AXUIElementRef element) {
    pid_t pid = 0;
    return element && AXUIElementGetPid(element, &pid) == kAXErrorSuccess ? pid : 0;
}

static bool isDialog(AXUIElementRef window) {
    NSString *sub = attribute(window, kAXSubroleAttribute);
    return [sub isEqual:@"AXDialog"] || [sub isEqual:@"AXSystemDialog"] ||
           [attribute(window, kAXRoleAttribute) isEqual:@"AXSheet"] ||
           [attribute(window, kAXModalAttribute) boolValue];
}

// The other process behind an element presented as the owner's.
static pid_t remotePID(AXUIElementRef element) {
    const RoutingAPI *api = routingAPI();
    pid_t actual = 0;
    if (!element || !api->actualPID || api->actualPID(element, &actual) != kAXErrorSuccess)
        return 0;
    return presentedReceiver(owner.processIdentifier, elementPID(element), actual);
}

// Load as a unit. The iterator is a private ABI, never a build dependency.
static NSDictionary *windowParents(NSArray *ids) {
    static int (*connection)(void);
    static CFTypeRef (*query)(int, CFArrayRef, int), (*windows)(CFTypeRef);
    static bool (*advance)(CFTypeRef);
    static uint32_t (*wid)(CFTypeRef), (*parent)(CFTypeRef);
    static int (*pid)(CFTypeRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                           RTLD_LAZY | RTLD_LOCAL);
        if (!lib)
            return;
        connection = dlsym(lib, "SLSMainConnectionID");
        query = dlsym(lib, "SLSWindowQueryWindows");
        windows = dlsym(lib, "SLSWindowQueryResultCopyWindows");
        advance = dlsym(lib, "SLSWindowIteratorAdvance");
        wid = dlsym(lib, "SLSWindowIteratorGetWindowID");
        parent = dlsym(lib, "SLSWindowIteratorGetParentID");
        pid = dlsym(lib, "SLSWindowIteratorGetPID");
    });
    if (!ids.count || !connection || !query || !windows || !advance || !wid || !parent || !pid)
        return @{};
    CFTypeRef result = query(connection(), (__bridge CFArrayRef)ids, (int)ids.count);
    CFTypeRef it = result ? windows(result) : NULL;
    NSMutableDictionary *index = [NSMutableDictionary dictionary];
    if (it) {
        while (advance(it)) {
            if (pid(it) == owner.processIdentifier && parent(it))
                index[@(wid(it))] = @(parent(it));
        }
        CFRelease(it);
    }
    if (result)
        CFRelease(result);
    return index;
}

static uint32_t lookupParent(void *index, uint32_t wid) {
    return [((__bridge NSDictionary *)index)[@(wid)] unsignedIntValue];
}

static NSArray *onScreenRows(void) {
    return CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
}

static CGRect displayAt(CGRect rect) {
    CGDirectDisplayID display = 0;
    uint32_t count = 0;
    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    if (CGGetDisplaysWithPoint(center, 1, &display, &count) != kCGErrorSuccess || !count)
        return CGRectZero;
    return CGDisplayBounds(display);
}

// Frontmost interactive surface at a point.
static NSDictionary *topAt(CGPoint point) {
    for (NSDictionary *row in onScreenRows()) {
        int layer = [row[(__bridge id)kCGWindowLayer] intValue];
        CGRect r;
        if (layer < 0 || layer >= CGWindowLevelForKey(kCGCursorWindowLevelKey) ||
            [row[(__bridge id)kCGWindowAlpha] doubleValue] <= 0 || !rowBounds(row, &r) ||
            !CGRectContainsPoint(r, point))
            continue;
        return row;
    }
    return nil;
}

static bool inGroup(CGWindowID wid) {
    if (!wid)
        return false;
    @synchronized(owner) {
        return wid == mirror.selected || [members containsObject:@(wid)] ||
               [secondary containsObject:@(wid)];
    }
}

// Also accept an owner window attached to the root since the last pass.
static bool inFamily(CGWindowID wid) {
    if (inGroup(wid))
        return true;
    if (!wid)
        return false;
    NSMutableDictionary *parents = [NSMutableDictionary dictionary];
    CGWindowID at = wid;
    for (int depth = 0; at && depth < 8; ++depth) {
        NSNumber *up = windowParents(@[ @(at) ])[@(at)];
        if (!up)
            break;
        parents[@(at)] = up;
        at = up.unsignedIntValue;
    }
    return attachedTo(wid, mirror.selected, lookupParent, (__bridge void *)parents);
}

// The process receiving events inside this owner window. Points only choose
// where to ask WindowServer; the answer alone establishes the link.
static pid_t receiverIn(CGWindowID wid, CGRect rect) {
    static const double at[][2] = {{.5, .5}, {.25, .25}, {.75, .25}, {.25, .75}, {.75, .75}};
    for (size_t i = 0; i < sizeof at / sizeof *at; ++i) {
        RouteChain chain;
        CGPoint p = CGPointMake(rect.origin.x + rect.size.width * at[i][0],
                                rect.origin.y + rect.size.height * at[i][1]);
        if (routeChainAt(p, &chain) && chain.window == wid) {
            pid_t pid = hostedReceiver(&chain, owner.processIdentifier);
            if (pid)
                return pid;
        }
    }
    return 0;
}

static bool chromeHost(pid_t pid) {
    NSString *bundle =
        [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
    return chromeService(bundle.UTF8String);
}

// The hosted process that may take keys sent to this focused window, either
// inside it or inside a window attached to it.
static pid_t forwardingReceiver(CGWindowID focusedWid) {
    if (!focusedWid)
        return 0;
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *row in onScreenRows())
        if ([row[(__bridge id)kCGWindowOwnerPID] intValue] == owner.processIdentifier)
            [rows addObject:row];
    NSDictionary *parents = windowParents([rows valueForKey:(__bridge NSString *)kCGWindowNumber]);
    for (NSDictionary *row in rows) {
        CGWindowID wid = [row[(__bridge id)kCGWindowNumber] unsignedIntValue];
        bool self = wid == focusedWid;
        bool child = !self && attachedTo(wid, focusedWid, lookupParent, (__bridge void *)parents);
        CGRect rect;
        if ((!self && !child) || !rowBounds(row, &rect))
            continue;
        pid_t pid = receiverIn(wid, rect);
        if (pid && forwardsKeys(pid, chromeHost(pid), self, child))
            return pid;
    }
    return 0;
}

static bool resolvesHit(AXUIElementRef element, CGPoint point) {
    pid_t pid = owner.processIdentifier;
    RouteChain chain;
    bool routed = routingAvailable();
    if (routed && !routeChainAt(point, &chain))
        return false;
    if (routed && routedHit(&chain, pid, inFamily(chain.window), false, false))
        return true;
    if (!element || elementPID(element) != pid)
        return false;
    id holder = attribute(element, kAXWindowAttribute);
    id top = attribute(element, kAXTopLevelUIElementAttribute);
    AXUIElementRef window = (__bridge AXUIElementRef)holder, outer = (__bridge AXUIElementRef)top;
    bool known = included(element) || included(window) || included(outer);
    bool same = routed &&
                vouchesFor(chain.window, identifier(element), identifier(window), identifier(outer));
    if (routed)
        known = known && same;
    NSString *role = known ? nil : attribute(element, kAXRoleAttribute);
    bool menu = [role isEqual:@"AXMenuItem"] || [role isEqual:@"AXMenu"];
    if (menu && routed) {
        CGRect rect;
        int layer = 0;
        if (!windowInfo(chain.window, true, true, &rect, &layer, NULL))
            layer = 0;
        menu = menuVouches(menu, layer, kCGPopUpMenuWindowLevel);
    }
    return clickAllowed(routed, &chain, pid, false, known, menu);
}

static FocusPlace placeOf(CGWindowID wid, bool member) {
    if (!wid)
        return FocusUnknown;
    bool group = member || inFamily(wid);
    bool visible = false;
    if (!group) {
        NSDictionary *row = anyWindowRow(wid);
        CGRect r;
        visible =
            row && focusVisible([row[(__bridge id)kCGWindowIsOnscreen] boolValue],
                                [row[(__bridge id)kCGWindowAlpha] doubleValue], rowBounds(row, &r));
    }
    return focusPlace(wid, group, visible);
}

// Record routing decisions when they change. Never records which keys.
static KeyRoute noteRoute(KeyRoute route, const char *why, CGWindowID key, KeyState s) {
    static NSString *last;
    NSString *now = [NSString
        stringWithFormat:@"%s key=%u typing=%d app=%d focus=%d", why, key, s.typing, s.app, s.focus];
    @synchronized(owner) {
        if ([now isEqualToString:last])
            return route;
        last = now;
    }
    os_log(OS_LOG_DEFAULT, "frostlight input route=%d owner=%d %{public}@", (int)route,
           owner.processIdentifier, now);
    return route;
}

// 'stranded' reports forwarded focus that only needs the app in front.
static KeyRoute routeKeys(bool *stranded) {
    if (stranded)
        *stranded = false;
    if (!mirror.window || owner.terminated)
        return KeyBlocked;
    id key = attribute(mirror.app, kAXFocusedWindowAttribute);
    AXUIElementRef window = (__bridge AXUIElementRef)key;
    CGWindowID wid = identifier(window);
    FocusPlace at = placeOf(wid, included(window));
    KeyState s = {.owner = owner.processIdentifier};
    if (at == FocusOutside)
        return noteRoute(KeyBlocked, "not-member", wid, s);
    id inner = attribute(mirror.app, kAXFocusedUIElementAttribute);
    AXUIElementRef element = (__bridge AXUIElementRef)inner;
    id holder = element ? attribute(element, kAXWindowAttribute) : nil;
    CGWindowID innerWid = identifier((__bridge AXUIElementRef)holder);
    if (!innerWid)
        innerWid = elementWindowID(element);
    FocusPlace innerAt =
        innerWid && innerWid == wid ? at : placeOf(innerWid, included((__bridge AXUIElementRef)holder));
    s.focused = groupFocused(at, innerAt);
    if (!s.focused)
        return noteRoute(KeyBlocked, innerAt == FocusOutside ? "focus-outside" : "not-member", wid, s);
    const RoutingAPI *api = routingAPI();
    s.available = api->typingFocus != NULL;
    if (s.available) {
        pid_t receiver = 0, remote = remotePID(element) ?: remotePID(window);
        if (remote && forwardsKeys(remote, chromeHost(remote), true, false))
            receiver = remote;
        if (!receiver && at == FocusGroup)
            receiver = forwardingReceiver(wid);
        if (!receiver && innerAt == FocusGroup && innerWid != wid)
            receiver = forwardingReceiver(innerWid);
        s.forwarded = receiver != 0;
        s.typing = s.forwarded ? api->typingFocus() : 0;
        if (s.forwarded && s.typing == s.owner) {
            AXUIElementRef system = AXUIElementCreateSystemWide();
            AXUIElementSetMessagingTimeout(system, 0.2);
            s.app =
                elementPID((__bridge AXUIElementRef)attribute(system, kAXFocusedApplicationAttribute));
            id outer = attribute(system, kAXFocusedUIElementAttribute);
            CFRelease(system);
            AXUIElementRef target = (__bridge AXUIElementRef)outer;
            s.focus = elementPID(target);
            id outerHolder = target ? attribute(target, kAXWindowAttribute) : nil;
            CGWindowID outerWid = identifier((__bridge AXUIElementRef)outerHolder);
            if (!outerWid)
                outerWid = elementWindowID(target);
            s.systemPlace = outerWid && outerWid == wid
                                ? at
                                : placeOf(outerWid, included((__bridge AXUIElementRef)outerHolder));
        }
    }
    KeyRoute route = keyRoute(s);
    if (stranded)
        *stranded = route == KeyBlocked;
    return noteRoute(route,
                     route == KeyHID     ? "system"
                     : route == KeyOwner ? "owner"
                                         : "not-front",
                     wid, s);
}

static CGRect desiredBounds;
// Main queue only. Only a negotiated viewer can replace its capture.
static bool negotiated;
static NSMutableSet<NSNumber *> *visibleAgents, *shownDialogs;
static NSMutableDictionary<NSNumber *, NSNumber *> *eligibleAgents;
static CGWindowID promptID, isolated, wanted;
static pid_t promptPID;
static int32_t generation, mode;
static CGRect promptBounds, viewBounds, mainBounds;
static AxisMap mapX, mapY;
static bool calibrated;

enum { StepTarget, StepProbe, StepMeasure };
static struct {
    int32_t request, phase;
    int step, corrections;
    CGPoint target, before, first;
    int32_t nx, ny, fx, fy;
    bool checking;
    double expires;
} intent;

static bool appleAgent(pid_t pid) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app || pid == getpid() || app.activationPolicy == NSApplicationActivationPolicyRegular)
        return false;
    SecCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    NSDictionary *attrs = @{(__bridge id)kSecGuestAttributePid : @(pid)};
    bool ok = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attrs, kSecCSDefaultFlags,
                                             &code) == errSecSuccess &&
              SecRequirementCreateWithString(CFSTR("anchor apple"), kSecCSDefaultFlags, &requirement) ==
                  errSecSuccess &&
              SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (code)
        CFRelease(code);
    if (requirement)
        CFRelease(requirement);
    return ok;
}

static id agentWindow(pid_t pid, CGWindowID wid) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.2);
    id key = attribute(app, kAXFocusedWindowAttribute);
    if (identifier((__bridge AXUIElementRef)key) != wid) {
        key = nil;
        for (id item in attribute(app, kAXWindowsAttribute)) {
            if (identifier((__bridge AXUIElementRef)item) == wid) {
                key = item;
                break;
            }
        }
    }
    CFRelease(app);
    return key;
}

static void dialogRecord(uint32_t tag, int32_t op, int32_t request, int32_t x, int32_t y) {
    uint32_t fields[] = {htonl(op), htonl(generation), htonl(request), htonl(x), htonl(y)};
    frostlightRecord(tag, (const uint8_t *)fields, sizeof(fields));
}

static void showPrompt(int32_t state, CGRect frame, CGRect view) {
    CGRect main = CGDisplayBounds(CGMainDisplayID());
    if (mode == state && CGRectEqualToRect(frame, promptBounds) &&
        CGRectEqualToRect(view, viewBounds) && (!state || CGRectEqualToRect(main, mainBounds)))
        return;
    generation = generation == INT32_MAX ? 1 : generation + 1;
    mode = state;
    promptBounds = frame;
    viewBounds = view;
    mainBounds = main;
    calibrated = false;
    intent.request = 0;
    @synchronized(owner) {
        shared.prompt = state != 0;
    }
    publishBlocked(0, 0, false);
    dialogRecord(RECORD_DIALOG, state, 0, 0, 0);
}

static bool validPromptHit(CGPoint point) {
    if (mode != 1 || !promptID || isolated != promptID || sessionLocked() ||
        !CGRectEqualToRect(mainBounds, CGDisplayBounds(CGMainDisplayID())) ||
        !CGRectContainsPoint(mainBounds, point) || !CGRectContainsPoint(promptBounds, point))
        return false;
    NSDictionary *row = topAt(point);
    CGRect frame;
    if ([row[(__bridge id)kCGWindowNumber] unsignedIntValue] != promptID ||
        [row[(__bridge id)kCGWindowOwnerPID] intValue] != promptPID || !rowBounds(row, &frame) ||
        !CGRectEqualToRect(frame, promptBounds))
        return false;
    // Protected prompts may hide their elements; a foreign element still blocks.
    AXUIElementRef hit = elementAtPoint(point, 0.2);
    bool ok = !hit || elementPID(hit) == promptPID;
    if (hit)
        CFRelease(hit);
    return ok;
}

static bool cursorAt(CGPoint *p) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event)
        return false;
    *p = CGEventGetLocation(event);
    CFRelease(event);
    return true;
}

static bool near(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y) <= 3; }

static void endIntent(bool click) {
    dialogRecord(RECORD_POINTER, click ? 5 : 0, intent.request, click ? intent.nx : 0,
                 click ? intent.ny : 0);
    if (!click)
        calibrated = false;
    intent.request = 0;
    intent.checking = false;
}

static void moveIntent(int step, int32_t nx, int32_t ny) {
    if (!cursorAt(&intent.before)) {
        endIntent(false);
        return;
    }
    intent.step = step;
    intent.nx = nx;
    intent.ny = ny;
    intent.phase = step == StepTarget ? 4 : 3;
    intent.checking = false;
    dialogRecord(RECORD_POINTER, intent.phase, intent.request, nx, ny);
}

static void aimIntent(void) {
    int32_t nx, ny;
    if (axisCommand(mapX, intent.target.x, &nx) && axisCommand(mapY, intent.target.y, &ny))
        moveIntent(StepTarget, nx, ny);
    else
        endIntent(false);
}

static int32_t nudged(int32_t n, int32_t by) { return n < 32768 ? n + by : n - by; }

// Wait for the cursor on the existing tracking tick, up to the failure bound.
static void confirmMove(void) {
    if (!intent.request || !intent.checking)
        return;
    CGPoint actual;
    if (!cursorAt(&actual)) {
        endIntent(false);
        return;
    }
    bool arrived = intent.step == StepTarget ? near(actual, intent.target)
                                             : hypot(actual.x - intent.before.x,
                                                     actual.y - intent.before.y) > 1;
    if (!arrived && monotonicSeconds() < intent.expires)
        return;
    intent.checking = false;
    intent.expires = monotonicSeconds() + 0.6;
    if (intent.step == StepTarget) {
        if (arrived) {
            calibrated = true;
            endIntent(validPromptHit(intent.target) && validPromptHit(actual));
        } else if (calibrated && intent.corrections < 3) {
            // Refine a measured map from the observed error.
            intent.corrections++;
            mapX.origin += actual.x - intent.target.x;
            mapY.origin += actual.y - intent.target.y;
            aimIntent();
        } else if (!calibrated && !intent.corrections &&
                   hypot(actual.x - intent.before.x, actual.y - intent.before.y) > 1) {
            intent.corrections = 1;
            intent.first = actual;
            intent.fx = intent.nx;
            intent.fy = intent.ny;
            moveIntent(StepMeasure, nudged(intent.nx, 4000), nudged(intent.ny, 4000));
        } else
            endIntent(false);
    } else if (!arrived) {
        endIntent(false);
    } else if (intent.step == StepProbe) {
        aimIntent();
    } else if (calibrateAxis(intent.fx, intent.first.x, intent.nx, actual.x, mapX.scale, &mapX) &&
               calibrateAxis(intent.fy, intent.first.y, intent.ny, actual.y, mapY.scale, &mapY)) {
        calibrated = true;
        aimIntent();
    } else
        endIntent(false);
}

void dialogInput(int32_t op, int32_t g, int32_t request, int32_t x, int32_t y) {
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!op) {
            negotiated = true;
            return;
        }
        if (!negotiated || !mode || g != generation)
            return;
        if (op == 1) {
            [eligibleAgents removeObjectForKey:@(promptID)];
            promptID = 0;
            intent.request = 0;
            trackWindow();
            return;
        }
        if (!request || mode != 1)
            return;
        if (op != 2) {
            if (request == intent.request && intent.phase == op && !intent.checking) {
                intent.checking = true;
                confirmMove();
            }
            return;
        }
        intent.request = request;
        intent.corrections = 0;
        intent.expires = monotonicSeconds() + 0.6;
        intent.target =
            CGPointMake(viewBounds.origin.x + x * (viewBounds.size.width - 1) / 65535.,
                        viewBounds.origin.y + y * (viewBounds.size.height - 1) / 65535.);
        if (!calibrated) {
            mapX = nominalAxis(mainBounds.origin.x, mainBounds.size.width);
            mapY = nominalAxis(mainBounds.origin.y, mainBounds.size.height);
        }
        CGPoint now;
        int32_t nx, ny;
        if (!validPromptHit(intent.target) || !cursorAt(&now) ||
            !axisCommand(mapX, intent.target.x, &nx) || !axisCommand(mapY, intent.target.y, &ny)) {
            endIntent(false);
            return;
        }
        // Prove the channel moves the cursor when it already sits on the target.
        if (near(now, intent.target))
            moveIntent(StepProbe, nudged(nx, 1500), ny);
        else
            moveIntent(StepTarget, nx, ny);
    });
}

static void trackAgent(NSDictionary *row, NSNumber *number, CGRect frame, int layer, bool inUse,
                       double now) {
    pid_t pid = [row[(__bridge id)kCGWindowOwnerPID] intValue];
    CGWindowID wid = number.unsignedIntValue;
    if (![visibleAgents containsObject:number] && inUse && negotiated)
        eligibleAgents[number] = @(now);
    NSNumber *since = eligibleAgents[number];
    if (!negotiated || !since || (promptID && promptID != wid))
        return;
    if (promptID) {
        if (promptPID != pid) {
            [eligibleAgents removeObjectForKey:number];
            return;
        }
    } else {
        CGRect display = displayAt(frame);
        bool shaped = !CGRectIsEmpty(display) &&
                      promptShaped(layer, frame.size.width, frame.size.height, display.size.width,
                                   display.size.height);
        if (!appleAgent(pid)) {
            [eligibleAgents removeObjectForKey:number];
            return;
        }
        id value = shaped ? agentWindow(pid, wid) : nil;
        AXUIElementRef window = (__bridge AXUIElementRef)value;
        if (!systemPrompt(shaped, true, true, value && isDialog(window), true)) {
            // Accessibility can lag behind the surface while a prompt opens.
            if (now - since.doubleValue > 1.5)
                [eligibleAgents removeObjectForKey:number];
            return;
        }
        promptID = wid;
        promptPID = pid;
        CGRect main = CGDisplayBounds(CGMainDisplayID());
        if (!CGRectContainsRect(main, frame)) {
            CGPoint center = CGPointMake(CGRectGetMidX(main) - frame.size.width / 2,
                                         CGRectGetMidY(main) - frame.size.height / 2);
            AXValueRef position = AXValueCreate(kAXValueCGPointType, &center);
            if (position) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute, position);
                CFRelease(position);
            }
        }
    }
    desiredBounds = frame;
}

void focusWindow(void) {
    if (!mirror.window)
        return;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (owner.terminated || identifier(mirror.window) != mirror.selected)
            return;
        trackWindow();
        if (mode)
            return;
        // A popover can take keys through its parent. Leave that focus alone.
        if (currentRoute() == KeyHID &&
            remotePID((__bridge AXUIElementRef)attribute(mirror.app, kAXFocusedUIElementAttribute))) {
            AXUIElementPerformAction(mirror.window, kAXRaiseAction);
            return;
        }
        [owner activateWithOptions:0];
        if (mirror.modal) {
            // Raise the group without pulling focus away from its dialog.
            AXUIElementPerformAction(mirror.window, kAXRaiseAction);
            id dialog = agentWindow(owner.processIdentifier, mirror.modal);
            if (dialog)
                AXUIElementPerformAction((__bridge AXUIElementRef)dialog, kAXRaiseAction);
            return;
        }
        AXUIElementSetAttributeValue(mirror.window, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementSetAttributeValue(mirror.app, kAXFocusedWindowAttribute, mirror.window);
        AXUIElementSetAttributeValue(mirror.window, kAXFocusedAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(mirror.window, kAXRaiseAction);
    });
    // AppKit completes activation asynchronously. Wait on the input queue
    // so a drop followed immediately by paste reaches the intended window.
    for (int i = 0; i < 12 && !activeForInput(); i++)
        [NSThread sleepForTimeInterval:0.01];
    if (activeForInput())
        publishBlocked(0, 0, false);
    else
        reportFocusBlocked();
}

void admitBlockedWindow(void) {
    if (!mirror.window)
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (owner.terminated)
            return;
        CGWindowID wid = 0;
        @synchronized(owner) {
            wid = shared.blockedCandidate;
        }
        int layer = 0;
        NSString *title = nil;
        if (!candidateAdmittable(wid, &layer, &title)) {
            publishBlocked(2, 0, false);
            return;
        }
        // An explicit request always opens; the claim keeps others from following.
        claimChild(wid);
        [spawnedChildren addObject:@(wid)];
        publishBlocked(0, 0, false);
        spawnChildWindow(wid, companionIsFloatingLayer(layer), title);
    });
}

void closeWindow(void) {
    if (!mirror.window || mirror.layer <= 0)
        return;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (owner.terminated || identifier(mirror.window) != mirror.selected)
            return;
        id closeBtn = attribute(mirror.window, kAXCloseButtonAttribute);
        if (closeBtn)
            AXUIElementPerformAction((__bridge AXUIElementRef)closeBtn, kAXPressAction);
        else
            AXUIElementPerformAction(mirror.window, CFSTR("AXCancel"));
    });
}

static bool serverFrame(CGRect *rect) {
    return windowInfo(mirror.selected, mirror.layer > 0, false, rect, NULL, NULL);
}

static CGRect windowArea(CGRect current) {
    CGDirectDisplayID displays[32], chosen = 0;
    uint32_t count = 0;
    if (CGGetDisplaysWithRect(current, 32, displays, &count) != kCGErrorSuccess)
        return CGRectZero;
    CGRect area = CGRectZero;
    CGFloat best = 0;
    for (uint32_t i = 0; i < count; i++) {
        CGRect display = CGDisplayBounds(displays[i]);
        CGRect overlap = CGRectIntersection(current, display);
        if (CGRectIsEmpty(overlap))
            continue;
        CGFloat score = overlap.size.width * overlap.size.height;
        if (score > best) {
            best = score;
            chosen = displays[i];
            area = display;
        }
    }
    NSScreen *screen = screenForDisplay(chosen);
    return screen ? windowWorkArea(area, screen.frame, screen.visibleFrame) : area;
}

static bool elementFrame(AXUIElementRef element, CGRect *frame) {
    id pos = attribute(element, kAXPositionAttribute);
    id size = attribute(element, kAXSizeAttribute);
    return pos && size &&
           AXValueGetValue((__bridge AXValueRef)pos, kAXValueCGPointType, &frame->origin) &&
           AXValueGetValue((__bridge AXValueRef)size, kAXValueCGSizeType, &frame->size) &&
           !CGRectIsEmpty(*frame);
}

static bool windowFrame(CGRect *frame) { return elementFrame(mirror.window, frame); }

static CGRect popupRect(CGRect server) {
    if (!mirror.window)
        return server;
    AXUIElementRef hit =
        elementAtPoint(CGPointMake(CGRectGetMidX(server), CGRectGetMidY(server)), 0.05f);
    if (!hit)
        return server;
    CGRect best = CGRectZero;
    AXUIElementRef current = hit;
    for (int depth = 0; current && depth < 8; depth++) {
        pid_t pid = 0;
        if (AXUIElementGetPid(current, &pid) == kAXErrorSuccess && pid == owner.processIdentifier) {
            NSString *role = attribute(current, kAXRoleAttribute);
            CGRect frame;
            if (([role isEqual:@"AXMenu"] || [role isEqual:@"AXPopover"]) &&
                elementFrame(current, &frame) && CGRectContainsRect(CGRectInset(server, -1, -1), frame))
                best = frame;
        }
        id next = attribute(current, kAXParentAttribute);
        CFRelease(current);
        current = next ? (AXUIElementRef)CFRetain((__bridge CFTypeRef)next) : NULL;
    }
    if (current)
        CFRelease(current);
    return popupBounds(server, best);
}

static AXError setWindowValue(CFStringRef key, AXValueType type, const void *data) {
    AXValueRef value = AXValueCreate(type, data);
    if (!value)
        return kAXErrorCannotComplete;
    AXError result = AXUIElementSetAttributeValue(mirror.window, key, value);
    CFRelease(value);
    return result;
}

static bool transientAXError(AXError error) {
    return error == kAXErrorCannotComplete || error == kAXErrorFailure ||
           error == kAXErrorInvalidUIElement;
}

static bool fitMirrorOn(CGSize requested, CGDirectDisplayID target) {
    Boolean resizable = false;
    CGRect current;
    if (identifier(mirror.window) != mirror.selected)
        return false;
    if ([attribute(mirror.window, CFSTR("AXFullScreen")) boolValue])
        return true;
    if (AXUIElementIsAttributeSettable(mirror.window, kAXSizeAttribute, &resizable) != kAXErrorSuccess)
        return false;
    if (!resizable)
        return true;
    if (!windowFrame(&current))
        return false;
    CGRect server;
    if (!serverFrame(&server) || CGRectIsEmpty(server))
        return false;
    CGRect displayArea;
    if (target) {
        if (!windowStageAlive(target))
            return false;
        CGRect bounds = CGDisplayBounds(target);
        NSScreen *screen = screenForDisplay(target);
        displayArea = screen ? windowWorkArea(bounds, screen.frame, screen.visibleFrame)
                             : CGRectMake(bounds.origin.x, bounds.origin.y + 30., bounds.size.width,
                                          MAX(1., bounds.size.height - 30.));
    } else {
        displayArea = windowArea(server);
    }
    CGRect area = accessibilityArea(displayArea, server, current);
    if (CGRectIsEmpty(area))
        return false;
    CGSize wanted = fitWindow(requested, area);
    CGSize size = wanted;
    for (int pass = 0; pass < 2; pass++) {
        // macOS can limit growth to the space below and right of the origin.
        CGPoint origin = windowOrigin(current.origin, size, area);
        if (!CGPointEqualToPoint(origin, current.origin) &&
            transientAXError(setWindowValue(kAXPositionAttribute, kAXValueCGPointType, &origin)))
            return false;
        if (CGSizeEqualToSize(current.size, size))
            return true;
        if (transientAXError(setWindowValue(kAXSizeAttribute, kAXValueCGSizeType, &size)))
            return false;
        if (!windowFrame(&current))
            return false;
        size = constrainedWindow(wanted, current.size, area);
    }
    return true;
}

static bool fitMirror(CGSize requested) { return fitMirrorOn(requested, kCGNullDirectDisplay); }

static WindowStage windowStage;
static bool windowStageStarting;
static bool stageCaptureRefresh;
static unsigned stageCaptureGeneration;

static bool stageAliveOp(void *context __unused, uint32_t display) {
    return windowStageAlive(display);
}

static uint32_t stageAcquireOp(void *context __unused) { return acquireWindowStage(); }

static bool stageReadyOp(void *context __unused, uint32_t display) {
    return windowStageAlive(display) && CGDisplayIsActive(display) &&
           !CGRectIsEmpty(CGDisplayBounds(display));
}

static bool stageBlockedOp(void *context __unused) {
    if (identifier(mirror.window) != mirror.selected || isolated)
        return true;
    return [attribute(mirror.window, CFSTR("AXFullScreen")) boolValue] ||
           [attribute(mirror.window, kAXMinimizedAttribute) boolValue];
}

static StageRect stageRect(CGRect r) {
    return (StageRect){r.origin.x, r.origin.y, r.size.width, r.size.height};
}

static bool stageContainsOp(void *context __unused, uint32_t display) {
    CGRect server;
    if (!windowStageAlive(display) || !serverFrame(&server) || CGRectIsEmpty(server))
        return false;
    return windowAnchoredOnStage(stageRect(server), stageRect(CGDisplayBounds(display)));
}

static void stageMoveOp(void *context __unused, uint32_t display) {
    CGRect current, server;
    if (!windowFrame(&current) || !serverFrame(&server) || CGRectIsEmpty(server))
        return;
    CGRect bounds = CGDisplayBounds(display);
    NSScreen *stageScreen = screenForDisplay(display);
    CGRect area = stageScreen ? windowWorkArea(bounds, stageScreen.frame, stageScreen.visibleFrame)
                              : CGRectMake(bounds.origin.x, bounds.origin.y + 30., bounds.size.width,
                                           MAX(1., bounds.size.height - 30.));
    CGRect axArea = accessibilityArea(area, server, current);
    CGPoint origin = CGPointMake(axArea.origin.x + 20., axArea.origin.y + 20.);
    setWindowValue(kAXPositionAttribute, kAXValueCGPointType, &origin);
}

static bool stageResizeOp(void *context __unused, double width, double height) {
    CGSize requested = CGSizeMake(width, height);
    // Recovery and oversized windows must fit the stage itself, even when the
    // window currently extends farther onto a neighboring display.
    bool onStage = stageContainsOp(NULL, windowStage.display);
    if (!windowStage.movePending && !onStage)
        return fitMirror(requested); // The user moved the window after staging.
    if (!fitMirrorOn(requested, windowStage.display))
        return false;
    if (!stageContainsOp(NULL, windowStage.display)) {
        windowStage.movePending = true;
        return false;
    }
    return true;
}


static bool stageFixedPositionOp(void *context __unused) {
    Boolean movable = true;
    return AXUIElementIsAttributeSettable(mirror.window, kAXPositionAttribute, &movable) ==
               kAXErrorSuccess &&
           !movable;
}

static bool stageResizeCurrentOp(void *context __unused, double width, double height) {
    return fitMirror(CGSizeMake(width, height));
}

static bool syncWindowStage(void) {
    static const WindowStageOps ops = {NULL,          stageAliveOp,  stageAcquireOp, stageReadyOp,
                                       stageBlockedOp, stageContainsOp, stageMoveOp,  stageResizeOp,
                                       stageFixedPositionOp, stageResizeCurrentOp};
    uint32_t before = windowStage.display;
    bool recovering = windowStage.enabled &&
                      (windowStage.movePending || !windowStageAlive(windowStage.display));
    bool done = reconcileWindowStage(&windowStage, &ops);
    if (!windowStageStarting && windowStage.display != before) {
        stageCaptureRefresh = true;
        stageCaptureGeneration++;
    }
    if (recovering && done) {
        if (!windowStageStarting) {
            stageCaptureRefresh = true;
            stageCaptureGeneration++;
        }
        os_log(OS_LOG_DEFAULT, "frostlight window %{public}u staged on display %{public}u",
               mirror.selected, windowStage.display);
        CGRect moved;
        // Runtime capture geometry is updated by trackGroup through setGeometry.
        if (windowStageStarting && serverFrame(&moved)) {
            @synchronized(owner) {
                shared.bounds = moved;
            }
        }
    }
    return done;
}

bool resizeWindow(int w, int h) {
    if (!mirror.selected)
        return false;
    if (mirror.window)
        dispatch_async(dispatch_get_main_queue(), ^{
            CGSize requested = CGSizeMake(w / 2., h / 2.);
            if (!windowStage.enabled) {
                if (!isolated)
                    fitMirror(requested);
                return;
            }
            requestWindowStageSize(&windowStage, requested.width, requested.height);
            if (!syncWindowStage() && !windowStage.display && !isolated) {
                // No stage could be created. Fit the current display, keeping
                // the request pending so it is restored when a stage returns.
                fitMirror(requested);
            }
        });
    return true;
}

CGRect inputBounds(CGDirectDisplayID display) {
    if (!mirror.selected)
        return CGDisplayBounds(display);
    @synchronized(owner) {
        return shared.bounds;
    }
}

// Keys take WindowServer's path while it leads to this group. Pointer clicks
// are checked against WindowServer's hit test before posting a press.
bool deliverInput(CGEventRef event, uint8_t kind, bool down) {
    if (!mirror.selected) {
        CGEventPost(kCGHIDEventTap, event);
        return true;
    }
    if (!mirror.window || owner.terminated)
        return false;
    bool release = (kind == 'K' || kind == 'B') && !down;
    @synchronized(owner) {
        if (shared.prompt && !release)
            return false;
    }
    KeyRoute route = KeyHID;
    if (kind == 'K') {
        static KeyRoute held[128];
        int64_t key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (key < 0 || key >= 128)
            return false;
        KeyRoute current = down ? currentRoute() : KeyBlocked;
        if (down && !current) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                trackWindow();
            });
            bool stranded;
            current = routeKeys(&stranded);
            // Bring the app forward once, as a click would. Repeats never do.
            if (stranded && !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
                focusWindow();
                current = currentRoute();
            }
        }
        route = routePress(&held[key], current, down);
        if (!route) {
            if (down)
                reportFocusBlocked();
            return false;
        }
    } else if (!release && !activeForInput()) {
        // Only an intentional press may bring the Mac window forward.
        if (kind != 'B' || !down)
            return false;
        focusWindow();
        if (!activeForInput())
            return false;
    }
    if ((kind == 'B' && down) || kind == 'W') {
        CGPoint point = CGEventGetLocation(event);
        AXUIElementRef element = elementAtPoint(point, 0);
        bool hit = resolvesHit(element, point);
        if (!hit && kind == 'B') {
            dispatch_sync(dispatch_get_main_queue(), ^{
                trackWindow();
            });
            hit = resolvesHit(element, point);
        }
        if (!hit)
            reportHitBlocked(element);
        if (element)
            CFRelease(element);
        if (!hit)
            return false;
    }
    if (kind == 'K' || kind == 'B')
        atomic_store(down ? &lastPressNs : &lastReleaseNs, monotonicNs());
    if ((!release && (kind == 'K' || kind == 'B')) || kind == 'W')
        publishBlocked(0, 0, false);
    if (route == KeyOwner)
        CGEventPostToPid(owner.processIdentifier, event);
    else
        CGEventPost(kCGHIDEventTap, event);
    return true;
}

static CGSize pixels(CGSize points) {
    CGFloat scale = MIN(2., MAX_DIMENSION / MAX(points.width, points.height));
    return CGSizeMake(MAX(2, (int)round(points.width * scale) & ~1),
                      MAX(2, (int)round(points.height * scale) & ~1));
}

// Scan on-screen windows of the owning app in front-to-back order. Keeps all
// of them in ownerRows and returns those strictly above `mirror.selected`.

static NSArray<NSDictionary *> *scanOwnerWindowsAbove(BOOL recordAppeared, double now) {
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    NSArray *allRows = onScreenRows();
    NSMutableSet *agents = [NSMutableSet set];
    double last = MAX(atomic_load(&lastPressNs), atomic_load(&lastReleaseNs)) * 1e-9;
    bool inUse = visibleAgents && (recordAppeared || (last > 0 && now - last <= 5));
    desiredBounds = CGRectZero;
    NSMutableSet<NSNumber *> *current = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *above = [NSMutableArray array];
    bool seenSelected = false;
    for (NSDictionary *row in allRows) {
        NSNumber *number = row[(__bridge id)kCGWindowNumber];
        if (!number)
            continue;
        if (number.unsignedIntValue == mirror.selected) {
            seenSelected = true;
            continue;
        }
        CGRect rect;
        if (!rowBounds(row, &rect))
            continue;
        if ([row[(__bridge id)kCGWindowAlpha] doubleValue] <= 0)
            continue;
        if ([row[(__bridge id)kCGWindowOwnerPID] intValue] != owner.processIdentifier) {
            int layer = [row[(__bridge id)kCGWindowLayer] intValue];
            if (layer > 0 && layer <= 2000) {
                [agents addObject:number];
                trackAgent(row, number, rect, layer, inUse, now);
            }
            continue;
        }
        [current addObject:number];
        [seenOnScreen addObject:number];
        [all addObject:row];
        if (!seenSelected)
            [above addObject:row];
    }
    NSMutableSet<NSNumber *> *gone = [seenOnScreen mutableCopy];
    [gone minusSet:current];
    for (NSNumber *old in gone) {
        [seenOnScreen removeObject:old];
        [unshareable removeObject:old];
        [shownDialogs removeObject:old];
    }
    visibleAgents = agents;
    for (NSNumber *old in eligibleAgents.allKeys)
        if (![agents containsObject:old])
            [eligibleAgents removeObjectForKey:old];
    if (CGRectIsEmpty(desiredBounds))
        promptID = 0;
    ownerRows = all;
    return seenSelected ? above : @[];
}

static LayerClass layerClass(int layer) {
    return layer == 0 ? LayerNormal : companionIsFloatingLayer(layer) ? LayerFloating : LayerOther;
}

// Attachment as any host of this app would see it.
static bool axAttached(AXUIElementRef window) {
    if ([attribute(window, kAXRoleAttribute) isEqual:@"AXSheet"])
        return true;
    id up = attribute(window, kAXParentAttribute);
    return [attribute((__bridge AXUIElementRef)up, kAXRoleAttribute) isEqual:@"AXWindow"];
}

// Give every detached window the app opened during this session its own viewer.
static void spawnNewWindows(void) {
    if (mirror.layer != 0)
        return;
    NSMutableArray<NSDictionary *> *fresh = [NSMutableArray array];
    for (NSDictionary *row in ownerRows) {
        NSNumber *number = row[(__bridge id)kCGWindowNumber];
        SpawnCandidate c = {.mirrorNormal = true,
                            .preexisting = [preexisting containsObject:number],
                            .handled = [spawnedChildren containsObject:number] ||
                                       [shownDialogs containsObject:number],
                            .layer = layerClass([row[(__bridge id)kCGWindowLayer] intValue])};
        if (spawnPending(c))
            [fresh addObject:row];
    }
    if (!fresh.count)
        return;
    NSDictionary *parents = windowParents([fresh valueForKey:(__bridge NSString *)kCGWindowNumber]);
    NSMutableDictionary<NSNumber *, id> *listed = [NSMutableDictionary dictionary];
    NSMutableArray *exposed = [NSMutableArray arrayWithArray:attribute(mirror.app, kAXWindowsAttribute) ?: @[]];
    id focused = attribute(mirror.app, kAXFocusedWindowAttribute);
    if (focused)
        [exposed addObject:focused];
    for (id item in exposed) {
        CGWindowID wid = identifier((__bridge AXUIElementRef)item);
        if (wid)
            listed[@(wid)] = item;
    }
    for (NSDictionary *row in fresh) {
        NSNumber *number = row[(__bridge id)kCGWindowNumber];
        AXUIElementRef window = (__bridge AXUIElementRef)listed[number];
        if (parents[number] || !window)
            continue;
        SpawnCandidate c = {.mirrorNormal = true,
                            .attached = axAttached(window),
                            .exposed = true,
                            .layer = layerClass([row[(__bridge id)kCGWindowLayer] intValue])};
        SpawnKind kind = spawnKind(c);
        if (kind == SpawnNone)
            continue;
        ClaimResult claim = claimChild(number.unsignedIntValue);
        if (claim == ClaimRetry)
            continue;
        [spawnedChildren addObject:number];
        os_log(OS_LOG_DEFAULT, "frostlight companion window=%u kind=%d %{public}s",
               number.unsignedIntValue, (int)kind, claim == ClaimWon ? "spawn" : "taken");
        if (claim == ClaimWon)
            spawnChildWindow(number.unsignedIntValue, kind == SpawnFloat, row[(__bridge id)kCGWindowName]);
    }
}

// Resolve inline attached UI (sheets, dialogs, popups).
// Collected during one tracking pass on the main queue.
static NSMutableSet *nextMembers;

// Whether an attached child is itself exposed as a dialog, sheet or popover.
static bool childDialog(CGWindowID wid) {
    NSMutableArray *seen = [NSMutableArray array];
    [seen addObjectsFromArray:attribute(mirror.window, kAXChildrenAttribute) ?: @[]];
    [seen addObjectsFromArray:attribute(mirror.app, kAXWindowsAttribute) ?: @[]];
    for (id item in seen) {
        AXUIElementRef child = (__bridge AXUIElementRef)item;
        if (identifier(child) == wid)
            return isDialog(child) || [attribute(child, kAXRoleAttribute) isEqual:@"AXPopover"];
    }
    return false;
}

static NSDictionary<NSNumber *, NSValue *> *companionsAbove(CGRect parent) {
    if (!mirror.window || owner.terminated) {
        mirror.modal = 0;
        return @{};
    }
    bool active = owner.active;
    NSArray<NSDictionary *> *above = scanOwnerWindowsAbove(active, monotonicSeconds());
    spawnNewWindows();
    wanted = promptID;
    if (!above.count) {
        mirror.modal = 0;
        return @{};
    }
    id focusedValue = attribute(mirror.app, kAXFocusedWindowAttribute);
    AXUIElementRef key = (__bridge AXUIElementRef)focusedValue;
    CGWindowID focusedWid = identifier(key);
    bool dialog = focusedWid && focusedWid != mirror.selected && isDialog(key);
    id innerValue = active ? attribute(mirror.app, kAXFocusedUIElementAttribute) : nil;
    AXUIElementRef inner = (__bridge AXUIElementRef)innerValue;
    CGWindowID innerWid = elementWindowID(inner);
    if (inner && innerWid != focusedWid) {
        CGWindowID held = identifier((__bridge AXUIElementRef)attribute(inner, kAXWindowAttribute));
        if (held)
            innerWid = held;
    }
    NSDictionary *parents = windowParents([above valueForKey:(__bridge NSString *)kCGWindowNumber]);
    NSMutableSet *children = nextMembers;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    CGWindowID modal = 0;
    for (NSDictionary *row in above) {
        NSNumber *number = row[(__bridge id)kCGWindowNumber];
        CGWindowID wid = number.unsignedIntValue;
        CGRect rect;
        if (!rowBounds(row, &rect))
            continue;
        int layer = [row[(__bridge id)kCGWindowLayer] intValue];

        bool hasFocus = wid == focusedWid;
        bool innerFocus = wid == innerWid;
        bool wasShown = [shownDialogs containsObject:number];
        bool attached = attachedTo(wid, mirror.selected, lookupParent, (__bridge void *)parents);
        if (!attached && hasFocus && dialog)
            attached = identifier((__bridge AXUIElementRef)attribute(key, kAXParentAttribute)) ==
                       mirror.selected;
        bool panel = !companionIsPopupLayer(layer);
        bool hosts = false, ownDialog = hasFocus && dialog;
        if (panel && !wasShown && attached) {
            hosts = (hasFocus && remotePID(key) != 0) || (innerFocus && remotePID(inner) != 0) ||
                    receiverIn(wid, rect) != 0;
            if (!ownDialog && !hasFocus && (innerFocus || hosts))
                ownDialog = childDialog(wid);
        }
        bool admitted = wasShown || attached;
        bool showDialog =
            panel &&
            shownDialog(admitted, dialogEvidence(attached, hasFocus, innerFocus, hosts, ownDialog),
                        wasShown);
        if (admitted)
            [children addObject:number];
        if (showDialog) {
            [shownDialogs addObject:number];
            if (!modal)
                modal = wid;
            if (!wanted && ![unshareable containsObject:number] &&
                !CGRectIntersectsRect(displayAt(parent), rect)) {
                wanted = wid;
                desiredBounds = rect;
            }
        }
        if (!active && !showDialog)
            continue;
        CGRect chosen = companionIsPopupLayer(layer) ? popupRect(rect) : rect;
        CompanionCandidate candidate = {
            .wid = wid,
            .layer = layer,
            .rect = chosen,
            .unshareable = [unshareable containsObject:number],
        };
        CompanionAction decision = classifyCompanion(candidate, parent, mirror.selected, focusedWid,
                                                     modal ?: mirror.modal);
        if (showDialog && !candidate.unshareable)
            decision = CompanionComposite;
        if (decision == CompanionComposite)
            result[number] = [NSValue valueWithRect:chosen];
    }
    mirror.modal = modal;
    return result;
}

static NSDictionary<NSNumber *, NSValue *> *companions(CGRect parent) {
    nextMembers = [NSMutableSet set];
    NSDictionary *result = companionsAbove(parent);
    @synchronized(owner) {
        members = [nextMembers copy];
    }
    return result;
}

static void setGeometry(CGRect rect, SCContentFilter *filter) {
    if (filter || !CGRectEqualToRect(rect, shared.bounds))
        frostlightGeometryChanged();
    CGSize prior = shared.bounds.size;
    @synchronized(owner) {
        shared.bounds = rect;
    }
    CGRect crop = CGRectIsEmpty(mirror.groupDisplay)
                      ? CGRectZero
                      : CGRectOffset(rect, -mirror.groupDisplay.origin.x, -mirror.groupDisplay.origin.y);
    updateGroup(filter, crop);
    if (!CGSizeEqualToSize(prior, rect.size)) {
        CGSize size = pixels(rect.size);
        resizeCapture(size.width, size.height);
    }
}

// Show a lone dialog inside a region the size of the mirror, so the viewer
// keeps its size and its banner does not cover the dialog.
static CGRect isolatedView(CGRect frame, CGSize size, CGRect display) {
    CGFloat w = MIN(display.size.width, MAX(size.width, MAX(frame.size.width, 460)));
    CGFloat h = MIN(display.size.height, MAX(size.height, frame.size.height + 200));
    CGFloat x = MAX(CGRectGetMinX(display), MIN(CGRectGetMidX(frame) - w / 2, CGRectGetMaxX(display) - w));
    CGFloat y = MAX(CGRectGetMinY(display), MIN(CGRectGetMidY(frame) - h / 2, CGRectGetMaxY(display) - h));
    return CGRectIntegral(CGRectMake(x, y, w, h));
}

static void applyIsolated(CGRect frame, CGRect view, SCContentFilter *filter) {
    @synchronized(owner) {
        secondary = [NSSet set];
    }
    setGeometry(view, filter);
    if (promptID) {
        CGRect main = CGDisplayBounds(CGMainDisplayID());
        showPrompt(CGRectContainsRect(main, frame) && main.size.width > 24 && main.size.height > 1 ? 1
                                                                                                   : 2,
                   frame, view);
    } else if (mode)
        showPrompt(0, CGRectZero, CGRectZero);
}

static void trackGroup(CGRect parent) {
    static CGSize mirrorSize;
    NSDictionary *extras = companions(parent);
    NSSet *ids = [NSSet setWithArray:extras.allKeys];
    if (mirror.resolving)
        return;
    CGWindowID target = wanted;
    pid_t pid = promptID ? promptPID : owner.processIdentifier;
    if (!isolated && !mode)
        mirrorSize = shared.bounds.size;
    bool refreshDisplay = stageCaptureRefresh;
    unsigned displayGeneration = stageCaptureGeneration;
    if (!refreshDisplay && target && target == isolated) {
        CGRect display = mirror.groupDisplay;
        if (CGRectIsEmpty(display) || CGRectContainsRect(display, desiredBounds)) {
            applyIsolated(desiredBounds,
                          CGRectIsEmpty(display) ? desiredBounds
                                                 : isolatedView(desiredBounds, mirrorSize, display),
                          nil);
            return;
        }
    }
    if (!refreshDisplay && !target && !isolated && !mode && [ids isEqualToSet:secondary]) {
        CGRect rect = parent;
        for (NSValue *value in extras.allValues)
            rect = CGRectUnion(rect, value.rectValue);
        if (!CGRectIsEmpty(mirror.groupDisplay))
            rect = groupCaptureRect(rect, mirror.groupDisplay);
        setGeometry(rect, nil);
        return;
    }
    if (!refreshDisplay && target && !isolated && mode == 2)
        return;
    mirror.resolving = true;
    [SCShareableContent
        getShareableContentExcludingDesktopWindows:YES
                               onScreenWindowsOnly:YES
                                 completionHandler:^(SCShareableContent *content, NSError *error) {
                                     dispatch_async(dispatch_get_main_queue(), ^{
                                         mirror.resolving = false;
                                         if (owner.terminated || target != wanted ||
                                             displayGeneration != stageCaptureGeneration)
                                             return;
                                         if (target) {
                                             for (SCWindow *w in content.windows) {
                                                 if (w.windowID != target ||
                                                     w.owningApplication.processID != pid)
                                                     continue;
                                                 isolated = target;
                                                 for (SCDisplay *d in content.displays) {
                                                     if (!CGRectContainsRect(d.frame, w.frame))
                                                         continue;
                                                     SCContentFilter *only = [[SCContentFilter alloc]
                                                            initWithDisplay:d
                                                           includingWindows:@[ w ]];
                                                     only.includeMenuBar = NO;
                                                     mirror.groupDisplay = d.frame;
                                                     applyIsolated(w.frame,
                                                                   isolatedView(w.frame, mirrorSize,
                                                                                d.frame),
                                                                   only);
                                                     stageCaptureRefresh = false;
                                                     return;
                                                 }
                                                 mirror.groupDisplay = CGRectZero;
                                                 applyIsolated(w.frame, w.frame,
                                                               [[SCContentFilter alloc]
                                                                   initWithDesktopIndependentWindow:w]);
                                                 stageCaptureRefresh = false;
                                                 return;
                                             }
                                             if (promptID)
                                                 showPrompt(2, desiredBounds, desiredBounds);
                                             else
                                                 [unshareable addObject:@(target)];
                                             return;
                                         }
                                         if (error)
                                             return;
                                         SCWindow *base = nil;
                                         NSMutableArray *windows = [NSMutableArray array];
                                         NSMutableSet<NSNumber *> *foundIds = [NSMutableSet set];
                                         for (SCWindow *w in content.windows) {
                                             if (w.owningApplication.processID !=
                                                 owner.processIdentifier)
                                                 continue;
                                             if (w.windowID == mirror.selected)
                                                 base = w;
                                             else if ([ids containsObject:@(w.windowID)]) {
                                                 [windows addObject:w];
                                                 [foundIds addObject:@(w.windowID)];
                                             }
                                         }
                                         if (!base)
                                             return;
                                         if (foundIds.count != ids.count) {
                                             NSMutableSet *missing = [ids mutableCopy];
                                             [missing minusSet:foundIds];
                                             [unshareable unionSet:missing];
                                             if (!refreshDisplay && !isolated &&
                                                 [foundIds isEqualToSet:secondary])
                                                 return;
                                         }
                                         CGRect rect = base.frame;
                                         SCContentFilter *filter = nil;
                                         if (!foundIds.count) {
                                             mirror.groupDisplay = CGRectZero;
                                             filter = [[SCContentFilter alloc]
                                                 initWithDesktopIndependentWindow:base];
                                         } else {
                                             for (SCWindow *w in windows) {
                                                 NSValue *tight = extras[@(w.windowID)];
                                                 rect = CGRectUnion(rect,
                                                                    tight ? tight.rectValue : w.frame);
                                             }
                                             [windows addObject:base];
                                             SCDisplay *bestDisplay = nil;
                                             CGFloat bestOverlap = 0;
                                             for (SCDisplay *display in content.displays) {
                                                 if (CGRectContainsRect(display.frame, rect)) {
                                                     bestDisplay = display;
                                                     break;
                                                 }
                                                 CGRect overlap =
                                                     CGRectIntersection(display.frame, base.frame);
                                                 CGFloat area =
                                                     CGRectIsEmpty(overlap)
                                                         ? 0
                                                         : overlap.size.width * overlap.size.height;
                                                 if (area > bestOverlap) {
                                                     bestOverlap = area;
                                                     bestDisplay = display;
                                                 }
                                             }
                                             if (bestDisplay) {
                                                 mirror.groupDisplay = bestDisplay.frame;
                                                 rect = groupCaptureRect(rect, mirror.groupDisplay);
                                                 filter =
                                                     [[SCContentFilter alloc] initWithDisplay:bestDisplay
                                                                             includingWindows:windows];
                                                 filter.includeMenuBar = NO;
                                             }
                                         }
                                         if (!filter)
                                             return;
                                         @synchronized(owner) {
                                             secondary = [foundIds copy];
                                         }
                                         isolated = 0;
                                         setGeometry(rect, filter);
                                         stageCaptureRefresh = false;
                                         if (mode)
                                             showPrompt(0, CGRectZero, CGRectZero);
                                     });
                                 }];
}

void trackWindow(void) {
    CGRect rect;
    if (!serverFrame(&rect)) {
        frostlightRecord(RECORD_END, NULL, 0);
        frostlightExit(0);
    }
    if (CGRectIsEmpty(rect))
        return;
    if (windowStage.enabled) {
        syncWindowStage();
        if (!serverFrame(&rect)) {
            frostlightRecord(RECORD_END, NULL, 0);
            frostlightExit(0);
        }
        if (CGRectIsEmpty(rect))
            return;
    }
    trackGroup(rect);
    confirmMove();
    SharedState snap;
    bool candJoined = false;
    @synchronized(owner) {
        snap = shared;
        candJoined = snap.blockedState == 1 && snap.blockedCandidate != 0 &&
                     [secondary containsObject:@(snap.blockedCandidate)];
    }
    if (snap.blockedState != 0 && (candJoined || (!snap.blockedByHitTest && activeForInput()) ||
                                   (snap.blockedByHitTest && monotonicSeconds() >= snap.blockedUntil))) {
        publishBlocked(0, 0, false);
    }
}

// Stage every controllable layer-0 app window, whether the user opened its
// stream directly or it is a companion, onto the shared 3840x2560 (1920x1280 @2x)
// virtual display. The window can then resize freely at Retina scale without
// hitting the primary screen's Dock/visibleFrame ceiling.
static void stageWindowIfEligible(void) {
    if (!mirror.window || mirror.layer != 0 ||
        [attribute(mirror.window, CFSTR("AXFullScreen")) boolValue])
        return;
    if (!windowStageSupported())
        return;
    // Keep an eligible stream managed even if the first attempt cannot create
    // or join a stage; trackWindow retries from the current state.
    windowStage.enabled = true;
    windowStage.movePending = true;
    windowStageStarting = true;
    windowStage.display = acquireWindowStage();
    for (int i = 0; i < 20; i++) {
        if (!windowStage.display)
            windowStage.display = acquireWindowStage();
        if (stageReadyOp(NULL, windowStage.display))
            break;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.015]];
    }
    CGDirectDisplayID stageID = windowStage.display;
    if (stageReadyOp(NULL, stageID)) {
        // Start each stream at the same place on the stage display.
        stageMoveOp(NULL, stageID);
        for (int i = 0; i < 12; i++) {
            if (stageContainsOp(NULL, stageID)) {
                syncWindowStage();
                break;
            }
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.015]];
        }
    }
    windowStageStarting = false;
    // trackWindow keeps trying from the observed display and window state.
}

void startWindow(SCWindow *target, int rate, bool allowed) {
    mirror = (MirrorState){.selected = target.windowID, .layer = (int)target.windowLayer};
    shared = (SharedState){.bounds = target.frame};
    owner = [NSRunningApplication
        runningApplicationWithProcessIdentifier:target.owningApplication.processID];
    if (!owner)
        fail(@"Application closed");
    secondary = [NSSet set];
    seenOnScreen = [NSMutableSet set];
    claims = [NSMutableSet set];
    spawnedChildren = [NSMutableSet set];
    unshareable = [NSMutableSet set];
    eligibleAgents = [NSMutableDictionary dictionary];
    shownDialogs = [NSMutableSet set];
    scanOwnerWindowsAbove(NO, monotonicSeconds());
    preexisting = [seenOnScreen mutableCopy];
    if (allowed) {
        claimChild(mirror.selected);
        attachInput();
        stageWindowIfEligible();
    }
    CGSize size = pixels(shared.bounds.size);
    bool control = mirror.window != NULL;
    sendGreeting(size.width, size.height, control, shared.bounds.size);
    if (control)
        frostlightRecord(RECORD_CAPABILITY, (const uint8_t *)"dlg2", 4);
    startWindowVideo(target, size.width, size.height, rate, !control);
    if (control)
        watchCursor(NO, UINT32_MAX);
    [NSTimer scheduledTimerWithTimeInterval:0.1
                                    repeats:YES
                                      block:^(NSTimer *timer __unused) {
                                          // Pongs and audio can continue indefinitely after a lock
                                          // has stopped ScreenCaptureKit from delivering pictures.
                                          if (sessionLocked()) {
                                              [timer invalidate];
                                              frostlightReconnect();
                                              return;
                                          }
                                          trackWindow();
                                      }];
    startReader(0, control);
}
