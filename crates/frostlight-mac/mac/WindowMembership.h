// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Pure policy for which windows belong to a mirrored app window.

typedef uint32_t (*ParentLookup)(void *, uint32_t);

// Only same-owner links are indexed. Reject cycles and incomplete ancestry.
static inline bool attachedTo(uint32_t window, uint32_t root, ParentLookup parent, void *index) {
    for (unsigned depth = 0; window && depth < 32; ++depth) {
        window = parent(index, window);
        if (window && window == root)
            return true;
    }
    return false;
}

// Separate viewers for detached windows the app opens during a session.
typedef enum { SpawnNone, SpawnTile, SpawnFloat } SpawnKind;
typedef enum { LayerNormal, LayerFloating, LayerOther } LayerClass;

typedef struct {
    bool mirrorNormal; // this mirror shows a normal window
    bool preexisting;  // on screen when the session started
    bool handled;      // already decided in this session
    bool attached;     // belongs to another window's group
    bool exposed;      // Accessibility lists it as a top-level window
    LayerClass layer;
} SpawnCandidate;

// Whether a window may still be spawned, before asking Accessibility.
static inline bool spawnPending(SpawnCandidate c) {
    return c.mirrorNormal && !c.preexisting && !c.handled && !c.attached && c.layer != LayerOther;
}

// Neither position, stacking, focus nor the input that opened it matters.
static inline SpawnKind spawnKind(SpawnCandidate c) {
    if (!spawnPending(c) || !c.exposed)
        return SpawnNone;
    return c.layer == LayerFloating ? SpawnFloat : SpawnTile;
}

typedef enum { ClaimRetry, ClaimLost, ClaimWon } ClaimResult;

// One name per window, held by whichever host spawned or mirrors it.
static inline ClaimResult claimResult(bool acquired, bool taken) {
    return acquired ? ClaimWon : taken ? ClaimLost : ClaimRetry;
}

// Where WindowServer delivers a pointer event at one screen point. 'hops' are
// process ids from the receiver (innermost) out to the window's owner.
enum { MaxRouteHops = 8 };

typedef struct {
    uint32_t window;
    int hops[MaxRouteHops];
    size_t count;
} RouteChain;

static inline bool chainValid(const RouteChain *chain) {
    if (!chain || !chain->window || !chain->count || chain->count > MaxRouteHops)
        return false;
    for (size_t i = 0; i < chain->count; ++i)
        if (chain->hops[i] <= 0)
            return false;
    return true;
}

// Whether the chain ends in a window of this owner.
static inline bool chainOwnedBy(const RouteChain *chain, int owner) {
    return owner > 0 && chainValid(chain) && chain->hops[chain->count - 1] == owner;
}

// The other process that receives events inside an owner's window, or 0.
// Only the receiver counts: a process that merely sits between two hops of
// the owner does not take the input.
static inline int hostedReceiver(const RouteChain *chain, int owner) {
    if (!chainOwnedBy(chain, owner) || chain->count < 2 || chain->hops[0] == owner)
        return 0;
    return chain->hops[0];
}

// The other process behind an element that Accessibility presents as the
// owner's, or 0.
static inline int presentedReceiver(int owner, int presenter, int actual) {
    return owner > 0 && presenter == owner && actual > 0 && actual != owner ? actual : 0;
}

// AppKit draws every window's close, minimize and zoom buttons in this
// service. It is chrome, not content that takes typing.
static inline bool chromeService(const char *bundle) {
    return bundle && !strcmp(bundle, "com.apple.appkit.xpc.ThemeWidgetControlViewService");
}

// Whether hosted content in 'host' can receive keys sent to the focused
// window. A popover forwards keys from the window it is attached to.
static inline bool forwardsKeys(int receiver, bool chrome, bool focusedHost, bool attachedChild) {
    return receiver > 0 && !chrome && (focusedHost || attachedChild);
}

// Whether an admitted window is shown and raised as this mirror's dialog.
// Hosting alone proves nothing: window controls are hosted too.
static inline bool shownDialog(bool admitted, bool focusedDialog, bool wasShown) {
    return admitted && (focusedDialog || wasShown);
}

// Evidence that this particular window is a dialog to show. 'windowFocus' and
// 'elementFocus' say that the focused window or the focused element lies in
// it. 'ownDialog' is its own Accessibility role, which counts without focus
// only for an attached window, because a popover can take keys through its
// parent.
static inline bool dialogEvidence(bool attached, bool windowFocus, bool elementFocus, bool hosts,
                                  bool ownDialog) {
    if (windowFocus || elementFocus)
        return hosts || ownDialog;
    return attached && hosts && ownDialog;
}

// System prompts: an Apple-signed background agent showing a dialog-shaped
// window above normal windows, which appeared while this mirror was in use.
static inline bool promptShaped(int layer, double width, double height, double displayW,
                                double displayH) {
    return layer > 0 && layer <= 2000 && width >= 160 && height >= 80 &&
           !(width >= displayW * 0.9 && height >= displayH * 0.8);
}

static inline bool systemPrompt(bool shaped, bool apple, bool agent, bool dialog, bool appearedInUse) {
    return shaped && apple && agent && dialog && appearedInUse;
}

// A click lands where WindowServer routes it. Inside the group that includes
// content the owner hosts. Outside it only an owner window that Accessibility
// places in the group, or an owner menu, is accepted.
static inline bool routedHit(const RouteChain *chain, int owner, bool inGroup, bool known, bool menu) {
    if (!chainOwnedBy(chain, owner))
        return false;
    return inGroup || known || menu;
}

// Without the lookup, Accessibility decides. A failed lookup rejects.
static inline bool clickAllowed(bool available, const RouteChain *chain, int owner, bool inGroup,
                                bool known, bool menu) {
    return available ? routedHit(chain, owner, inGroup, known, menu) : known || menu;
}

// Outside the group, Accessibility vouches only for the window that was hit.
static inline bool vouchesFor(uint32_t routed, uint32_t element, uint32_t window, uint32_t top) {
    return routed && (routed == element || routed == window || routed == top);
}

// A menu vouches only for a window on the menu level.
static inline bool menuVouches(bool menu, int layer, int menuLevel) {
    return menu && layer == menuLevel;
}

typedef enum { KeyBlocked, KeyOwner, KeyHID } KeyRoute;

// Where a reported focus window lies relative to this mirror's group.
typedef enum { FocusUnknown, FocusGroup, FocusOutside } FocusPlace;

// An id that is neither in the group nor on screen proves nothing either way.
static inline FocusPlace focusPlace(uint32_t wid, bool group, bool onScreen) {
    if (!wid)
        return FocusUnknown;
    if (group)
        return FocusGroup;
    return onScreen ? FocusOutside : FocusUnknown;
}

// Any visible window outside the group counts, at every window level.
static inline bool focusVisible(bool onScreen, double alpha, bool hasArea) {
    return onScreen && alpha > 0 && hasArea;
}

// Either focus source outside the group vetoes.
static inline bool groupFocused(FocusPlace window, FocusPlace element) {
    return window != FocusOutside && element != FocusOutside &&
           (window == FocusGroup || element == FocusGroup);
}

typedef struct {
    int owner;
    bool focused;           // groupFocused()
    bool available;         // the typing focus lookup exists
    int typing;             // process at the root of WindowServer's key chain
    int app, focus;         // system-wide focused app and element, 0 if unknown
    bool forwarded;         // evidence that keys may be forwarded to hosted content
    FocusPlace systemPlace; // window of the system-wide focused element
} KeyState;

static inline bool focusAgrees(KeyState s, int pid) {
    return !pid || pid == s.owner;
}

static inline bool systemFocusAgrees(KeyState s) {
    return s.available && s.owner > 0 && s.typing == s.owner && s.systemPlace != FocusOutside &&
           s.app == s.owner && focusAgrees(s, s.focus);
}

// Events posted to one process skip WindowServer's forwarding into hosted
// content. When keys may be forwarded they take the system path, provided it
// starts at the owner. All other keys go straight to the owner, so they never
// trigger system-wide shortcuts.
static inline KeyRoute keyRoute(KeyState s) {
    if (!s.focused || s.owner <= 0)
        return KeyBlocked;
    if (!s.available || !s.forwarded)
        return KeyOwner;
    return systemFocusAgrees(s) ? KeyHID : KeyBlocked;
}

static inline KeyRoute routePress(KeyRoute *held, KeyRoute current, bool down) {
    if (!down) {
        KeyRoute prior = *held;
        *held = KeyBlocked;
        return prior;
    }
    if (*held && *held != current)
        return KeyBlocked;
    return *held = current;
}

// Linear map from normalized Screen Sharing coordinates to screen points.
typedef struct {
    double origin, scale;
} AxisMap;

static inline AxisMap nominalAxis(double origin, double length) {
    return (AxisMap){origin, (length - 1) / 65535.};
}

// Derive the map from two observed moves. Reject implausible scales.
static inline bool calibrateAxis(double n1, double s1, double n2, double s2, double nominal,
                                 AxisMap *out) {
    if (n1 == n2 || fabs(s2 - s1) < 4)
        return false;
    double scale = (s2 - s1) / (n2 - n1);
    if (scale < nominal / 8 || scale > nominal * 8)
        return false;
    *out = (AxisMap){s1 - scale * n1, scale};
    return true;
}

static inline bool axisCommand(AxisMap map, double target, int32_t *out) {
    double n = round((target - map.origin) / map.scale);
    if (!(n >= 0 && n <= 65535))
        return false;
    *out = (int32_t)n;
    return true;
}
