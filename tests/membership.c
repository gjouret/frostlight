// SPDX-License-Identifier: MPL-2.0
#include "../crates/frostlight-mac/mac/WindowMembership.h"
#include <assert.h>
#include <stdlib.h>

static uint32_t lookup(void *p, uint32_t w) { return ((uint32_t *)p)[w]; }

// Bounds exist only in this fixture. The policy never receives them.
typedef struct {
    uint32_t wid;
    int pid;
    int x, y, w, h;
} Surface;

static RouteChain chain(uint32_t window, int a, int b, int c) {
    RouteChain r = {.window = window};
    int hops[] = {a, b, c};
    for (int i = 0; i < 3 && hops[i]; ++i)
        r.hops[r.count++] = hops[i];
    return r;
}

static void testLinks(void) {
    enum { App = 24131, Service = 24331, Other = 500, Nested = 600 };

    Surface host = {13276, App, 121, 85, 346, 150};
    Surface remote = {13275, Service, -4000, 900, 37, 911};
    Surface twin = {14000, Other, 121, 85, 346, 150};
    assert(remote.w != host.w && remote.x != host.x);
    assert(twin.x == host.x && twin.y == host.y && twin.w == host.w && twin.h == host.h);

    // Linked through WindowServer's chain despite unrelated bounds.
    RouteChain linked = chain(host.wid, remote.pid, host.pid, 0);
    assert(hostedReceiver(&linked, App) == Service);
    assert(routedHit(&linked, App, true, false, false));

    // An equal-size window of another process is not linked and stays blocked.
    RouteChain covering = chain(twin.wid, twin.pid, 0, 0);
    assert(hostedReceiver(&covering, App) == 0);
    assert(!routedHit(&covering, App, false, false, false));
    assert(!routedHit(&covering, App, true, true, true));
    // Nor is the same service when another app hosts it.
    RouteChain foreign = chain(twin.wid, Service, Other, 0);
    assert(hostedReceiver(&foreign, App) == 0);
    assert(!routedHit(&foreign, App, false, true, false));

    RouteChain plain = chain(host.wid, App, 0, 0);
    assert(hostedReceiver(&plain, App) == 0);
    assert(routedHit(&plain, App, true, false, false));
    assert(!routedHit(&plain, App, false, false, false)); // another window of the app
    assert(routedHit(&plain, App, false, true, false));
    assert(routedHit(&plain, App, false, false, true));

    RouteChain nested = chain(host.wid, Nested, Service, App);
    assert(hostedReceiver(&nested, App) == Nested);
    RouteChain through = chain(host.wid, App, Service, App);
    assert(hostedReceiver(&through, App) == 0);

    // Malformed chains fail closed.
    RouteChain empty = {.window = host.wid};
    RouteChain nowhere = chain(0, Service, App, 0);
    RouteChain broken = chain(host.wid, Service, App, 0);
    broken.hops[0] = -1;
    RouteChain huge = chain(host.wid, Service, App, 0);
    huge.count = MaxRouteHops + 1;
    const RouteChain *bad[] = {NULL, &empty, &nowhere, &broken, &huge};
    for (size_t i = 0; i < 5; ++i) {
        assert(hostedReceiver(bad[i], App) == 0);
        assert(!routedHit(bad[i], App, true, true, true));
    }
    assert(hostedReceiver(&linked, 0) == 0);
    assert(clickAllowed(false, &empty, App, false, true, false));
    assert(!clickAllowed(false, &empty, App, true, false, false));
    assert(!clickAllowed(true, &empty, App, true, true, true));
    assert(clickAllowed(true, &linked, App, true, false, false));
    assert(vouchesFor(5, 0, 5, 0) && vouchesFor(5, 5, 0, 0) && vouchesFor(5, 0, 0, 5));
    assert(menuVouches(true, 101, 101));
    assert(!menuVouches(true, 0, 101) && !menuVouches(true, 8, 101));
    assert(!menuVouches(true, 102, 101) && !menuVouches(false, 101, 101));
    assert(!vouchesFor(5, 6, 6, 6) && !vouchesFor(0, 0, 0, 0));
    assert(!clickAllowed(true, &plain, App, false, vouchesFor(plain.window, 1, 1, 1), false));

    assert(presentedReceiver(App, App, Service) == Service);
    assert(presentedReceiver(App, App, App) == 0);
    assert(presentedReceiver(App, Other, Service) == 0);
    assert(presentedReceiver(App, App, 0) == 0);
}

static void testKeys(void) {
    assert(focusPlace(0, true, true) == FocusUnknown);
    assert(focusPlace(7, true, true) == FocusGroup);
    assert(focusPlace(7, false, true) == FocusOutside);
    assert(focusPlace(7, false, false) == FocusUnknown);
    assert(groupFocused(FocusGroup, FocusUnknown));
    assert(groupFocused(FocusUnknown, FocusGroup));
    assert(!groupFocused(FocusUnknown, FocusUnknown));
    assert(!groupFocused(FocusGroup, FocusOutside));
    // Visibility ignores the window level, so a desktop-level window vetoes too.
    assert(focusVisible(true, 1, true) && !focusVisible(false, 1, true));
    assert(!focusVisible(true, 0, true) && !focusVisible(true, 1, false));
    assert(!groupFocused(FocusGroup, focusPlace(9, false, focusVisible(true, 1, true))));
    assert(!groupFocused(FocusOutside, FocusGroup));

    // Ordinary foreground window.
    KeyState s = {.owner = 10, .focused = true, .available = true, .typing = 10};
    assert(keyRoute(s) == KeyOwner);
    s.focused = false;
    assert(keyRoute(s) == KeyBlocked);
    s.focused = true;

    // Window controls alone are not evidence.
    bool chrome = chromeService("com.apple.appkit.xpc.ThemeWidgetControlViewService");
    assert(chrome && !chromeService("com.apple.appkit.xpc.documentPopoverViewService"));
    assert(!chromeService(NULL));
    s.forwarded = forwardsKeys(30, chrome, false, true);
    assert(keyRoute(s) == KeyOwner);

    // A popover attached to the focused root, and a focused hosted sheet.
    assert(forwardsKeys(30, false, false, true) && forwardsKeys(30, false, true, false));
    assert(!forwardsKeys(30, false, false, false) && !forwardsKeys(0, false, true, true));
    s.forwarded = forwardsKeys(30, false, false, true);
    assert(keyRoute(s) == KeyBlocked); // system focus unconfirmed
    s.app = 10;
    assert(keyRoute(s) == KeyHID); // a window may have no focused control
    s.focus = 10;
    assert(keyRoute(s) == KeyHID);
    s.app = 0;
    assert(keyRoute(s) == KeyBlocked);
    s.app = 10;

    s.systemPlace = focusPlace(99, false, true); // same pid, another window
    assert(keyRoute(s) == KeyBlocked);
    s.systemPlace = focusPlace(7, true, true);
    assert(keyRoute(s) == KeyHID);

    // A key thief or another frontmost app holds the system path.
    s.typing = 20;
    assert(keyRoute(s) == KeyBlocked);
    s.forwarded = false;
    assert(keyRoute(s) == KeyOwner);
    s.forwarded = true;
    s.typing = 0;
    assert(keyRoute(s) == KeyBlocked);
    s.typing = 10;
    s.app = 20;
    assert(keyRoute(s) == KeyBlocked);
    s.app = 10;
    s.focus = 20;
    assert(keyRoute(s) == KeyBlocked);

    KeyState missing = {.owner = 10, .focused = true, .typing = 10, .forwarded = true};
    assert(keyRoute(missing) == KeyOwner);

    KeyRoute held = KeyBlocked;
    assert(routePress(&held, KeyHID, true) == KeyHID);
    assert(routePress(&held, KeyOwner, true) == KeyBlocked);
    assert(routePress(&held, KeyBlocked, false) == KeyHID);
    assert(routePress(&held, KeyOwner, false) == KeyBlocked);
}

static void testSpawn(void) {
    // The streamed window sits on its own display and the new document opens
    // on another one. The policy has no input for either, nor for time.
    Surface root = {11995, 24131, 1460, 50, 1419, 851};
    Surface doc = {15220, 24131, 463, 73, 586, 488};
    assert(doc.x + doc.w < root.x && doc.pid == root.pid);

    SpawnCandidate c = {.mirrorNormal = true, .exposed = true, .layer = LayerNormal};
    assert(spawnPending(c) && spawnKind(c) == SpawnTile);
    SpawnCandidate f = c;
    f.layer = LayerFloating;
    assert(spawnKind(f) == SpawnFloat);

    SpawnCandidate n = c;
    n.exposed = false; // not yet listed: stays pending
    assert(spawnPending(n) && spawnKind(n) == SpawnNone);
    SpawnCandidate no[5] = {c, c, c, c, c};
    no[0].mirrorNormal = false;
    no[1].preexisting = true;
    no[2].handled = true;
    no[3].attached = true;
    no[4].layer = LayerOther;
    for (int i = 0; i < 5; ++i)
        assert(!spawnPending(no[i]) && spawnKind(no[i]) == SpawnNone);

    assert(claimResult(true, false) == ClaimWon);
    assert(claimResult(false, true) == ClaimLost);
    assert(claimResult(false, false) == ClaimRetry);
}

int main(void) {
    testSpawn();
    testLinks();
    testKeys();
    uint32_t parents[] = {0, 0, 1, 2, 5, 4};
    assert(attachedTo(3, 1, lookup, parents));
    assert(!attachedTo(4, 1, lookup, parents));
    assert(!attachedTo(2, 3, lookup, parents));
    // Two children may share one service; only the focused one is shown.
    assert(shownDialog(true, true, false));
    assert(!shownDialog(true, false, false));
    assert(shownDialog(true, false, true));
    assert(!shownDialog(false, true, true));
    assert(dialogEvidence(true, true, false, true, false));
    assert(dialogEvidence(true, false, true, true, false)); // element in child, root focused
    assert(dialogEvidence(true, false, false, true, true)); // popover forwarded from root
    assert(dialogEvidence(false, true, false, false, true));
    assert(!dialogEvidence(true, false, false, true, false)); // window controls
    assert(!dialogEvidence(true, false, true, false, false));
    assert(!dialogEvidence(false, false, false, true, true));
    assert(promptShaped(8, 260, 300, 1440, 900));
    assert(!promptShaped(0, 260, 300, 1440, 900));
    assert(!promptShaped(23, 1440, 900, 1440, 900));
    assert(!promptShaped(25, 30, 24, 1440, 900));
    assert(systemPrompt(true, true, true, true, true));
    assert(!systemPrompt(true, true, true, true, false));
    assert(!systemPrompt(true, true, true, false, true));
    assert(!systemPrompt(true, false, true, true, true));
    AxisMap map = nominalAxis(0, 1440);
    int32_t n;
    assert(axisCommand(map, 1439, &n) && n == 65535);
    // A combined framebuffer twice as wide as the main display.
    assert(calibrateAxis(10000, 439, 14000, 615, map.scale, &map));
    assert(axisCommand(map, 879, &n) && abs(n - 20000) < 50);
    assert(!axisCommand(map, 4000, &n));
    assert(!calibrateAxis(10000, 439, 14000, 439, map.scale, &map));
}
