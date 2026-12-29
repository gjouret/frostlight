// SPDX-License-Identifier: MPL-2.0
#include "../crates/frostlight-mac/mac/WindowMembership.h"
#include <assert.h>
#include <stdlib.h>

static uint32_t lookup(void *p, uint32_t w) { return ((uint32_t *)p)[w]; }

typedef struct {
    uint32_t wid;
    int pid;
    SurfaceBounds bounds;
} Helper;

static uint32_t selectHelper(SurfaceBounds host, const Helper rows[], size_t count) {
    double best = -1;
    uint32_t winner = 0;
    for (size_t i = 0; i < count; ++i) {
        double score = surfaceMatchScore(host, rows[i].bounds);
        if (betterSurfaceMatch(score, rows[i].wid, best, winner)) {
            best = score;
            winner = rows[i].wid;
        }
    }
    return winner;
}

static void testCompetingHosts(void) {
    SurfaceBounds insetHost = {121, 85, 346, 150}, remote = {134, 98, 320, 124};
    SurfaceBounds unrelated = {0, 0, 800, 450};
    double inset = surfaceMatchScore(insetHost, remote);
    double exact = surfaceMatchScore(remote, remote);
    double other = surfaceMatchScore(unrelated, remote);
    assert(inset > 0 && exact == 0 && other < 0);

    // The first host allowed to bind wins, just like nextLinks.
    for (int first = 0; first < 2; ++first) {
        double scores[] = {inset, exact};
        int winner = -1;
        for (int i = first; winner < 0 && i < first + 2; ++i) {
            int host = i % 2;
            if (!reservedSurface(scores[host], scores[1 - host] == 0, other, false))
                winner = host;
        }
        assert(winner == 1);
    }

    // The root is processed last and must have proof of hosting.
    assert(reservedSurface(inset, false, exact, true));
    assert(!reservedSurface(exact, false, exact, true));
    assert(!reservedSurface(inset, false, exact, false));
    assert(!reservedSurface(inset, false, other, true));
}

static void testSurfaces(void) {
    SurfaceBounds popover = {121, 85, 346, 150}, document = {132, 61, 586, 488};
    SurfaceBounds widget = {138, 67, 66, 20}, panel = {0, 0, 800, 450};
    Helper service = {13275, 24331, {134, 98, 320, 124}};
    Helper stale = {12119, 24331, {-1900, 327, 320, 124}};
    Helper cached = {13272, 24331, {0, 400, 500, 500}};
    struct {
        SurfaceBounds host, remote;
        double score;
    } cases[] = {
        {popover, service.bounds, 676},
        {panel, panel, 0},
        {document, widget, -1},
        {popover, stale.bounds, -1},
        {popover, cached.bounds, -1},
        {document, service.bounds, -1},
        {widget, widget, 0},
        {widget, {139, 68, 64, 18}, -1},
        {popover, {146, 98, 308, 124}, 1132},
        {panel, {36, 20, 744, 410}, 2496},
        {panel, {37, 0, 763, 450}, -1},
        {panel, {21, 21, 779, 429}, -1},
        {popover, {134, 104, 320, 112}, -1},
        {panel, {-1, 0, 800, 450}, -1},
        {panel, {0, 0, 801, 450}, -1},
        {panel, {0, 0, 0, 450}, -1},
        {{0, 0, -1, 450}, panel, -1},
        {panel, {0, 0, 800, NAN}, -1},
        {{0, 0, INFINITY, 450}, {0, 0, INFINITY, 450}, -1},
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i)
        assert(surfaceMatchScore(cases[i].host, cases[i].remote) == cases[i].score);
    assert(!dialogSized(widget.width, widget.height));

    // First pass for host 13276 with all three service windows already present.
    Helper rows[] = {stale, service, cached}, reordered[] = {cached, stale, service};
    uint32_t remote = selectHelper(popover, rows, 3);
    assert(remote == 13275 && selectHelper(popover, reordered, 3) == remote);
    bool bound = serviceAlias(1, service.pid, 1, true, remote == service.wid);
    bool admitted = dialogMember(true, bound, false, false);
    bool shown = shownDialog(admitted, bound, false, false, dialogSized(popover.width, popover.height));
    bool hosted = staysHosted(false, shown && bound, true);
    assert(hosted);
    HostedPick pick = pickHosted(FocusHosted, FocusGroup, false);
    assert(hostedRoute(pick, bound, true, true, true, true, true) == KeyHID);
    assert(hostedRoute(pick, bound, true, true, true, true, false) == KeyBlocked);

    Helper exact = {14000, 24331, popover}, tied = {13000, 24331, service.bounds};
    assert(selectHelper(popover, (Helper[]){service, exact}, 2) == exact.wid);
    assert(selectHelper(popover, (Helper[]){exact, service}, 2) == exact.wid);
    assert(selectHelper(popover, (Helper[]){service, tied}, 2) == tied.wid);
    assert(selectHelper(popover, (Helper[]){tied, service}, 2) == tied.wid);
}

int main(void) {
    testSurfaces();
    testCompetingHosts();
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
