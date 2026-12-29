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
