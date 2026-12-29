// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdint.h>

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

// Attached descendants always belong. A detached dialog belongs when it took
// focus from this mirror, or was already admitted by it.
static inline bool dialogMember(bool attached, bool dialog, bool focused, bool previouslyFocused) {
    return attached || (dialog && focused && previouslyFocused);
}

// A non-regular helper process acting for the owner, drawing the same surface.
static inline bool serviceAlias(int owner, int pid, int responsible, bool nonRegular, bool matches) {
    return owner > 0 && pid > 0 && pid != owner && nonRegular && responsible == owner && matches;
}

// Apps also host tiny decorations (window controls) in helper processes.
static inline bool dialogSized(double width, double height) {
    return width >= 160 && height >= 80;
}

typedef struct {
    double x, y, width, height;
} SurfaceBounds;

// Allow a shadow and one wider edge for a popover arrow.
static inline double surfaceMatchScore(SurfaceBounds host, SurfaceBounds remote) {
    if (!isfinite(host.x) || !isfinite(host.y) || !isfinite(host.width) ||
        !isfinite(host.height) || !isfinite(remote.x) || !isfinite(remote.y) ||
        !isfinite(remote.width) || !isfinite(remote.height) || host.width <= 0 ||
        host.height <= 0 || remote.width <= 0 || remote.height <= 0)
        return -1;
    if (host.x == remote.x && host.y == remote.y && host.width == remote.width &&
        host.height == remote.height)
        return 0;
    if (!dialogSized(host.width, host.height) || remote.width < host.width * .75 ||
        remote.height < host.height * .75)
        return -1;
    double left = remote.x - host.x, top = remote.y - host.y;
    double right = host.width - remote.width - left, bottom = host.height - remote.height - top;
    if (left < 0 || top < 0 || right < 0 || bottom < 0 || left > 36 || top > 36 ||
        right > 36 || bottom > 36 || (left > 20) + (top > 20) + (right > 20) + (bottom > 20) > 1)
        return -1;
    return left * left + top * top + right * right + bottom * bottom;
}

// An inset match must leave the surface available to its exact host.
static inline bool reservedSurface(double score, bool exactCompanion, double rootScore,
                                   bool eligibleRoot) {
    return score > 0 && (exactCompanion || (rootScore == 0 && eligibleRoot));
}

static inline bool betterSurfaceMatch(double score, uint32_t wid, double best, uint32_t bestID) {
    return score >= 0 && (best < 0 || score < best || (score == best && wid < bestID));
}

// Whether an admitted window is shown and raised as this mirror's dialog.
static inline bool shownDialog(bool admitted, bool hosted, bool focusedDialog, bool wasShown,
                               bool sized) {
    return admitted && (focusedDialog || wasShown || (hosted && sized));
}

// System prompts: an Apple-signed background agent showing a dialog-shaped
// window above normal windows, which appeared while this mirror was in use.
static inline bool promptShaped(int layer, double width, double height, double displayW,
                                double displayH) {
    return layer > 0 && layer <= 2000 && dialogSized(width, height) &&
           !(width >= displayW * 0.9 && height >= displayH * 0.8);
}

static inline bool systemPrompt(bool shaped, bool apple, bool agent, bool dialog,
                                bool appearedInUse) {
    return shaped && apple && agent && dialog && appearedInUse;
}

typedef enum { HitMissing, HitOwner, HitService, HitForeign } HitSource;

static inline bool memberHit(HitSource source, bool included, bool menu, bool topChild,
                             bool aliasMatchesTop) {
    switch (source) {
    case HitOwner:
        return included || menu || topChild;
    case HitService:
        return aliasMatchesTop;
    case HitMissing:
        return topChild;
    default:
        return false;
    }
}

// Over a hosted dialog an AX hit counts only if the group is on top there.
static inline bool knownHit(bool overHosted, bool topInGroup) { return !overHosted || topInGroup; }

typedef enum { KeyBlocked, KeyOwner, KeyHID } KeyRoute;

// Keys for a helper-hosted dialog use the HID path only while the owner or
// that helper holds focus. A missing focused element (0) is tolerated.
static inline KeyRoute keyRoute(bool member, int owner, int service, int app, int focus, int front) {
    if (!member)
        return KeyBlocked;
    if (!service)
        return KeyOwner;
    return (app == owner || app == service) && (!focus || focus == owner || focus == service) &&
                   (front == owner || front == service)
               ? KeyHID
               : KeyBlocked;
}

// Where a reported focus window lies relative to this mirror's group.
typedef enum { FocusUnknown, FocusHosted, FocusGroup, FocusOutside } FocusPlace;

// An id that is neither in the group nor on screen proves nothing either way.
static inline FocusPlace focusPlace(uint32_t wid, bool hosted, bool group, bool onScreen) {
    if (!wid)
        return FocusUnknown;
    if (hosted)
        return FocusHosted;
    if (group)
        return FocusGroup;
    return onScreen ? FocusOutside : FocusUnknown;
}

typedef enum { PickNone, PickWindow, PickElement, PickFront } HostedPick;

// Choose the helper-hosted dialog that receives keys. Focus outside the group
// vetoes. Without any usable focus, require that nothing else could take keys.
static inline HostedPick pickHosted(FocusPlace window, FocusPlace element, bool outsideWindows) {
    if (window == FocusOutside || element == FocusOutside)
        return PickNone;
    if (window == FocusHosted)
        return PickWindow;
    if (element == FocusHosted)
        return PickElement;
    if (window == FocusGroup || element == FocusGroup)
        return PickFront;
    return outsideWindows ? PickNone : PickFront;
}

// An unavailable window list cannot rule out other windows.
static inline bool outsidePossible(bool listed, bool found) { return !listed || found; }

// Without a usable window list, keep hosted markers and drop their bindings.
static inline bool holdHosted(bool hosting, bool listed) { return hosting && !listed; }

// Once a shown window was hosted by a helper it stays hosted until it closes.
static inline bool staysHosted(bool wasHosted, bool boundNow, bool onScreen) {
    return onScreen && (wasHosted || boundNow);
}

static inline bool rootHosted(bool matches, bool dialog, bool helperContent) {
    return matches && (dialog || helperContent);
}

// Keys for a hosted dialog never fall back to the owner's event queue: events
// injected there skip the routing to the helper. 'inside' flags say the pid is
// the owner or one of its verified helpers.
static inline KeyRoute hostedRoute(HostedPick pick, bool live, bool frontInside, bool appKnown,
                                   bool appInside, bool focusKnown, bool focusInside) {
    if (pick == PickNone || !live || !frontInside)
        return KeyBlocked;
    if ((appKnown && !appInside) || (focusKnown && !focusInside))
        return KeyBlocked;
    return KeyHID;
}

static inline bool keysReady(bool hosting, KeyRoute route, bool ownerFocused) {
    return hosting ? route == KeyHID : ownerFocused || route == KeyHID;
}

// A click may be what gives a hosted dialog focus. 'topHosted' means the
// topmost surface at the point is a verified hosted surface of this group.
static inline bool pointerReady(bool ready, bool hosting, bool press, bool frontInside,
                                bool topHosted) {
    return ready || (hosting && press && frontInside && topHosted);
}

static inline bool mayClearBlocked(bool hosting, KeyRoute route) {
    return !hosting || route == KeyHID;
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
