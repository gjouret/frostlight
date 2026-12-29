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
    AxisMap map = nominalAxis(0, 1440);
    int32_t n;
    assert(axisCommand(map, 1439, &n) && n == 65535);
    // A combined framebuffer twice as wide as the main display.
    assert(calibrateAxis(10000, 439, 14000, 615, map.scale, &map));
    assert(axisCommand(map, 879, &n) && abs(n - 20000) < 50);
    assert(!axisCommand(map, 4000, &n));
    assert(!calibrateAxis(10000, 439, 14000, 439, map.scale, &map));
}
