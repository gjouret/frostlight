// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <stdbool.h>
#include <stdint.h>

// WindowServer disconnects the previous Frostlight virtual display when a new
// one is created. All controllable window streams share the current stage,
// identified by the identity Frostlight gives its stage displays.
static inline bool windowStageIdentity(uint32_t vendor, uint32_t model, uint32_t serial) {
    return vendor == 0x6267u && model == 1u && (serial >> 16) == 0x4657u;
}

typedef struct {
    bool enabled;
    uint32_t display;
    bool movePending;
    bool resizePending;
    bool hasSize;
    double width, height;
} WindowStage;

typedef struct {
    void *context;
    bool (*alive)(void *context, uint32_t display);
    uint32_t (*acquire)(void *context);
    bool (*ready)(void *context, uint32_t display);
    bool (*blocked)(void *context);
    bool (*contains)(void *context, uint32_t display);
    void (*move)(void *context, uint32_t display);
    bool (*resize)(void *context, double width, double height);
    bool (*fixedPosition)(void *context);
    bool (*resizeCurrent)(void *context, double width, double height);
} WindowStageOps;

typedef struct {
    double x, y, width, height;
} StageRect;

// Staging places the window's top-left corner inside the stage. Use that
// corner so even a window initially larger than the stage can reach resizing.
static inline bool windowAnchoredOnStage(StageRect window, StageRect stage) {
    double x = window.x + 1., y = window.y + 1.;
    return window.width > 0 && window.height > 0 &&
           x >= stage.x && y >= stage.y &&
           x < stage.x + stage.width && y < stage.y + stage.height;
}

static inline void requestWindowStageSize(WindowStage *s, double width, double height) {
    s->hasSize = true;
    s->width = width;
    s->height = height;
    s->resizePending = true;
}

// Reconcile with the display state observed now. Pending moves and resizes
// remain pending until the window is actually on the stage and has been fitted.
static inline bool reconcileWindowStage(WindowStage *s, const WindowStageOps *o) {
    if (!s->enabled)
        return true;
    if (!s->display || !o->alive(o->context, s->display)) {
        s->movePending = true;
        if (s->hasSize)
            s->resizePending = true;
        s->display = o->acquire(o->context);
        if (!s->display)
            return false;
    }
    if (!s->movePending && !s->resizePending)
        return true;
    if (o->blocked(o->context) || !o->ready(o->context, s->display))
        return false;
    if (s->movePending) {
        if (!o->contains(o->context, s->display)) {
            o->move(o->context, s->display);
            if (!o->contains(o->context, s->display)) {
                if (!o->fixedPosition || !o->fixedPosition(o->context))
                    return false;
                // Accessibility reports a fixed-position window. Preserve
                // resizing on its current display, retaining failed resizes.
                if (s->resizePending) {
                    if (!o->resizeCurrent ||
                        !o->resizeCurrent(o->context, s->width, s->height))
                        return false;
                    s->resizePending = false;
                }
                s->movePending = false;
                return true;
            }
        }
    }
    if (s->resizePending) {
        if (!o->resize(o->context, s->width, s->height))
            return false;
        s->resizePending = false;
    }
    // Recovery is complete only after both placement and resizing succeeded.
    s->movePending = false;
    return true;
}
