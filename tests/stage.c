// SPDX-License-Identifier: MPL-2.0
#include "../crates/frostlight-mac/mac/WindowStage.h"
#include <assert.h>
#include <stdio.h>

typedef struct {
    WindowStage stage;
    uint32_t on;
    double width, height;
    int moves, resizes;
    bool blocked, moveDelayed;
} Window;

static uint32_t currentStage, nextDisplay = 80;
static int creates;

typedef struct {
    Window *w;
} Ctx;

static Window *win(void *c) { return (Window *)c; }

static bool alive(void *c, uint32_t d) {
    (void)c;
    return d && d == currentStage;
}

static Window windows[4];

static void loseStage(void) {
    currentStage = 0;
    for (int i = 0; i < 4; i++) {
        windows[i].on = 1;
        windows[i].width = 586;
        windows[i].height = 488;
    }
}

static uint32_t acquire(void *c) {
    (void)c;
    if (!currentStage) {
        loseStage();
        currentStage = ++nextDisplay;
        creates++;
    }
    return currentStage;
}

static bool ready(void *c, uint32_t d) {
    (void)c;
    return d == currentStage;
}

static bool blocked(void *c) { return win(c)->blocked; }

static bool contains(void *c, uint32_t d) { return win(c)->on == d; }

static void moveWindow(void *c, uint32_t d) {
    Window *w = win(c);
    w->moves++;
    if (!w->moveDelayed)
        w->on = d;
}

static bool resizeWindowMock(void *c, double width, double height) {
    Window *w = win(c);
    assert(w->on == currentStage);
    w->width = width;
    w->height = height;
    w->resizes++;
    return true;
}

static WindowStageOps ops(Window *w) {
    return (WindowStageOps){w, alive, acquire, ready, blocked, contains, moveWindow, resizeWindowMock, NULL, NULL};
}

static bool tick(int i) {
    WindowStageOps o = ops(&windows[i]);
    return reconcileWindowStage(&windows[i].stage, &o);
}

static void start(int i, double width, double height) {
    windows[i].stage.enabled = true;
    windows[i].stage.movePending = true;
    requestWindowStageSize(&windows[i].stage, width, height);
    assert(tick(i));
}

static void expectOriginalSizes(void) {
    for (int i = 0; i < 4; i++) {
        assert(windows[i].on == currentStage);
        assert(windows[i].width == 700 + i * 20);
        assert(windows[i].height == 1000 + i * 10);
    }
}

static uint32_t acquireNone(void *c) { (void)c; return 0; }
static bool resizeFail(void *c, double width, double height) {
    (void)c; (void)width; (void)height;
    return false;
}

typedef struct {
    WindowStage stage;
    StageRect frame;
    bool allowedResize;
} Oversized;

static bool overAlive(void *c, uint32_t d) { (void)c; return d == 90; }
static uint32_t overAcquire(void *c) { (void)c; return 90; }
static bool overReady(void *c, uint32_t d) { (void)c; return d == 90; }
static bool overBlocked(void *c) { (void)c; return false; }
static const StageRect overStage = {-1920, 0, 1920, 1280};
static bool overContains(void *c) {
    return windowAnchoredOnStage(((Oversized *)c)->frame, overStage);
}
static bool overContainsOp(void *c, uint32_t d) { return d == 90 && overContains(c); }
static void overMove(void *c, uint32_t d) {
    (void)d;
    Oversized *o = c;
    o->frame.x = overStage.x + 20;
    o->frame.y = overStage.y + 50;
}
static bool overResize(void *c, double width, double height) {
    Oversized *o = c;
    o->allowedResize = overContains(c);
    o->frame.x = overStage.x;
    o->frame.y = overStage.y + 30;
    o->frame.width = width < overStage.width ? width : overStage.width;
    o->frame.height = height < overStage.height - 30 ? height : overStage.height - 30;
    return true;
}

static bool fixedPositionMock(void *c) { (void)c; return true; }
static bool resizeCurrentMock(void *c, double width, double height) {
    Window *w = win(c);
    w->width = width;
    w->height = height;
    w->resizes++;
    return true;
}

int main(void) {
    assert(windowStageIdentity(0x6267, 1, 0x46577945));
    assert(!windowStageIdentity(0x6267, 1, 45)); // Frostlight Desktop
    assert(!windowStageIdentity(0x6267, 1, 43)); // benchmark
    assert(!windowStageIdentity(0x6161706c, 1, 0x46577945));

    currentStage = 0;
    for (int i = 0; i < 4; i++)
        start(i, 700 + i * 20, 1000 + i * 10);
    assert(creates == 1);
    expectOriginalSizes();

    // Steady state, including hiding and showing the viewer, changes nothing.
    int moves = windows[0].moves, resizes = windows[0].resizes;
    for (int n = 0; n < 10; n++)
        for (int i = 0; i < 4; i++)
            assert(tick(i));
    assert(windows[0].moves == moves && windows[0].resizes == resizes);

    // Another worker replaces the stage. Each stream restores its own size.
    loseStage();
    currentStage = ++nextDisplay;
    windows[1].blocked = true;
    windows[2].moveDelayed = true;
    assert(tick(0));
    assert(!tick(1));
    assert(!tick(2));
    assert(tick(3));
    windows[1].blocked = false;
    windows[2].moveDelayed = false;
    assert(tick(1));
    assert(tick(2));
    expectOriginalSizes();

    // The owner closes; the first remaining stream recreates the stage.
    loseStage();
    for (int i = 3; i >= 0; i--)
        assert(tick(i));
    assert(creates == 2);
    expectOriginalSizes();

    // A resize received while the display is missing is applied to the new stage.
    loseStage();
    requestWindowStageSize(&windows[0].stage, 700, 1000);
    assert(tick(0));
    requestWindowStageSize(&windows[1].stage, 900, 1100);
    windows[1].blocked = true;
    assert(!tick(1));
    windows[1].blocked = false;
    assert(tick(1));
    assert(windows[1].width == 900 && windows[1].height == 1100);

    // Streams that were never staged (view-only, floating, fullscreen) stay put.
    Window untouched = {0};
    WindowStageOps o = ops(&untouched);
    assert(reconcileWindowStage(&untouched.stage, &o));
    assert(untouched.moves == 0 && untouched.resizes == 0);
    // Acquisition can fail or be delayed by another worker. Retry later and
    // keep both the move and the requested size pending.
    loseStage();
    WindowStageOps failing = ops(&windows[3]);
    failing.acquire = acquireNone;
    assert(!reconcileWindowStage(&windows[3].stage, &failing));
    assert(windows[3].stage.movePending && windows[3].stage.resizePending);

    // A failed Accessibility resize remains pending until a later attempt.
    failing = ops(&windows[3]);
    failing.resize = resizeFail;
    assert(!reconcileWindowStage(&windows[3].stage, &failing));
    assert(windows[3].stage.movePending && windows[3].stage.resizePending);
    // The window is displaced before the next tick while the stage survives.
    windows[3].on = 1;
    assert(tick(3));
    assert(!windows[3].stage.resizePending);
    assert(windows[3].width == 760 && windows[3].height == 1030);

    StageRect stage = {1440, 0, 1920, 1280};
    assert(windowAnchoredOnStage((StageRect){1460, 50, 700, 1000}, stage));
    assert(windowAnchoredOnStage((StageRect){1460, 50, 3840, 2560}, stage));
    assert(!windowAnchoredOnStage((StageRect){136, 61, 586, 488}, stage));
    assert(!windowAnchoredOnStage((StageRect){100, 50, 3000, 1000}, stage));
    assert(!windowAnchoredOnStage((StageRect){1460, 50, 0, 0}, stage));

    // The stage is left of a large main display. An oversized window moved
    // there still reaches the resize step and ends up on the stage.
    Oversized over = {0};
    over.stage.enabled = true;
    over.frame = (StageRect){100, 50, 5000, 2000};
    requestWindowStageSize(&over.stage, 4000, 1200);
    WindowStageOps overOps = {&over, overAlive, overAcquire, overReady, overBlocked,
                              overContainsOp, overMove, overResize, NULL, NULL};
    assert(reconcileWindowStage(&over.stage, &overOps));
    assert(over.allowedResize && overContains(&over));
    assert(over.frame.x + over.frame.width <= 0);

    // A fixed-position window stays on its current display, but viewer size
    // changes still resize it there.
    Window fixed = {0};
    fixed.stage.enabled = true;
    fixed.on = 1;
    fixed.moveDelayed = true;
    WindowStageOps fixedOps = ops(&fixed);
    fixedOps.acquire = overAcquire;
    fixedOps.alive = overAlive;
    fixedOps.ready = overReady;
    fixedOps.fixedPosition = fixedPositionMock;
    fixedOps.resizeCurrent = resizeCurrentMock;
    requestWindowStageSize(&fixed.stage, 640, 480);
    assert(reconcileWindowStage(&fixed.stage, &fixedOps));
    assert(fixed.on == 1 && fixed.width == 640 && fixed.height == 480);
    assert(!fixed.stage.movePending && !fixed.stage.resizePending);

    puts("window stage tests passed");
    return 0;
}
