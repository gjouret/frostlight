// SPDX-License-Identifier: MPL-2.0
#include "../crates/frostlight-mac/mac/WindowMembership.h"
#include <assert.h>
#include <stdlib.h>

static uint32_t lookup(void *p, uint32_t w) { return ((uint32_t *)p)[w]; }

int main(void) {
    uint32_t parents[] = {0, 0, 1, 2, 5, 4};
    assert(attachedTo(3, 1, lookup, parents));
    assert(!attachedTo(4, 1, lookup, parents));
    assert(!attachedTo(2, 3, lookup, parents));
    assert(dialogMember(true, false, false, false));
    assert(dialogMember(false, true, true, true));
    assert(!dialogMember(false, false, true, true));
    assert(!dialogMember(false, true, true, false));
    assert(serviceAlias(51072, 51245, 51072, true, true));
    assert(!serviceAlias(51072, 51245, 123, true, true));
    assert(!serviceAlias(51072, 51245, 51072, false, true));
    assert(!serviceAlias(51072, 51245, 51072, true, false));
    assert(!shownDialog(true, true, false, false, dialogSized(66, 20)));
    assert(shownDialog(true, true, false, false, dialogSized(800, 450)));
    assert(shownDialog(true, false, false, true, true));
    assert(!shownDialog(false, true, true, true, true));
    assert(memberHit(HitOwner, false, true, false, false));
    assert(memberHit(HitOwner, true, false, false, false));
    assert(memberHit(HitMissing, false, false, true, false));
    assert(!memberHit(HitMissing, false, false, false, false));
    assert(!memberHit(HitForeign, true, true, true, true));
    assert(!memberHit(HitService, false, false, true, false));
    assert(memberHit(HitService, false, false, true, true));
    assert(promptShaped(8, 260, 300, 1440, 900));
    assert(!promptShaped(0, 260, 300, 1440, 900));
    assert(!promptShaped(23, 1440, 900, 1440, 900));
    assert(!promptShaped(25, 30, 24, 1440, 900));
    assert(systemPrompt(true, true, true, true, true));
    assert(!systemPrompt(true, true, true, true, false));
    assert(!systemPrompt(true, true, true, false, true));
    assert(!systemPrompt(true, false, true, true, true));
    assert(knownHit(false, false) && knownHit(true, true) && !knownHit(true, false));
    assert(keyRoute(true, 1, 0, 0, 0, 0) == KeyOwner);
    assert(keyRoute(false, 1, 2, 1, 2, 1) == KeyBlocked);
    assert(keyRoute(true, 1, 2, 1, 2, 1) == KeyHID);
    assert(keyRoute(true, 1, 2, 1, 0, 1) == KeyHID);
    assert(keyRoute(true, 1, 2, 0, 2, 1) == KeyBlocked);
    assert(keyRoute(true, 1, 2, 1, 3, 1) == KeyBlocked);
    assert(keyRoute(true, 1, 2, 1, 2, 3) == KeyBlocked);
    KeyRoute held = KeyBlocked;
    assert(routePress(&held, KeyHID, true) == KeyHID);
    assert(routePress(&held, KeyOwner, true) == KeyBlocked);
    assert(routePress(&held, KeyBlocked, false) == KeyHID);
    assert(routePress(&held, KeyOwner, false) == KeyBlocked);
    assert(focusPlace(0, false, false, false) == FocusUnknown);
    assert(focusPlace(7, true, true, true) == FocusHosted);
    assert(focusPlace(7, false, true, true) == FocusGroup);
    assert(focusPlace(7, false, false, true) == FocusOutside);
    assert(focusPlace(7, false, false, false) == FocusUnknown);
    // The focused window wins; then the focused element; then the front dialog.
    assert(pickHosted(FocusHosted, FocusGroup, true) == PickWindow);
    assert(pickHosted(FocusGroup, FocusHosted, true) == PickElement);
    assert(pickHosted(FocusUnknown, FocusHosted, true) == PickElement);
    assert(pickHosted(FocusGroup, FocusUnknown, true) == PickFront);
    assert(pickHosted(FocusUnknown, FocusGroup, true) == PickFront);
    // Another window of the same app vetoes.
    assert(pickHosted(FocusOutside, FocusHosted, false) == PickNone);
    assert(pickHosted(FocusGroup, FocusOutside, false) == PickNone);
    // No focus evidence: an outside panel or helper window blocks.
    assert(pickHosted(FocusUnknown, FocusUnknown, false) == PickFront);
    assert(pickHosted(FocusUnknown, FocusUnknown, true) == PickNone);
    assert(!outsidePossible(true, false) && outsidePossible(true, true));
    assert(pickHosted(FocusUnknown, FocusUnknown, outsidePossible(false, false)) == PickNone);
    assert(holdHosted(true, false) && !holdHosted(true, true) && !holdHosted(false, false));
    assert(!keysReady(holdHosted(true, false),
                      hostedRoute(PickFront, false, true, true, true, true, true), true));
    assert(hostedRoute(PickFront, true, true, true, true, true, true) == KeyHID);
    assert(hostedRoute(PickFront, true, true, false, false, false, false) == KeyHID);
    assert(hostedRoute(PickNone, true, true, true, true, true, true) == KeyBlocked);
    assert(hostedRoute(PickWindow, true, false, true, true, true, true) == KeyBlocked);
    assert(hostedRoute(PickWindow, true, true, true, false, true, true) == KeyBlocked);
    assert(hostedRoute(PickWindow, true, true, true, true, true, false) == KeyBlocked);
    // A stale or vanished alias keeps the window hosted and blocked.
    assert(staysHosted(false, true, true) && staysHosted(true, false, true));
    assert(!staysHosted(true, false, false) && !staysHosted(false, false, true));
    assert(hostedRoute(PickWindow, false, true, true, true, true, true) == KeyBlocked);
    assert(rootHosted(true, true, false) && rootHosted(true, false, true));
    assert(!rootHosted(true, false, false) && !rootHosted(false, true, true));
    assert(!keysReady(true, KeyBlocked, true) && keysReady(true, KeyHID, false));
    assert(keysReady(false, KeyOwner, true) && !keysReady(false, KeyOwner, false));
    assert(pointerReady(false, true, true, true, true));
    assert(!pointerReady(false, true, true, true, false)); // occluded
    assert(!pointerReady(false, true, true, false, true));
    assert(!pointerReady(false, true, false, true, true));
    assert(!pointerReady(false, false, true, true, true));
    assert(!mayClearBlocked(true, KeyBlocked) && mayClearBlocked(true, KeyHID));
    assert(mayClearBlocked(false, KeyBlocked));
    AxisMap map = nominalAxis(0, 1440);
    int32_t n;
    assert(axisCommand(map, 1439, &n) && n == 65535);
    // A combined framebuffer twice as wide as the main display.
    assert(calibrateAxis(10000, 439, 14000, 615, map.scale, &map));
    assert(axisCommand(map, 879, &n) && abs(n - 20000) < 50);
    assert(!axisCommand(map, 4000, &n));
    assert(!calibrateAxis(10000, 439, 14000, 439, map.scale, &map));
}
