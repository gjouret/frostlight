// SPDX-License-Identifier: MPL-2.0
#pragma once
#import "WindowMembership.h"
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <servers/bootstrap.h>
#include <stdio.h>
#include <stdint.h>

// Describe one window whether or not it is on screen. Focus can be reported
// on an off-screen surface, and kCGWindowListOptionIncludingWindow omits those.
static inline NSDictionary *anyWindowRow(CGWindowID wid) {
    if (!wid)
        return nil;
    const void *ids[1] = {(const void *)(uintptr_t)wid};
    CFArrayRef list = CFArrayCreate(NULL, ids, 1, NULL);
    if (!list)
        return nil;
    NSArray *rows = CFBridgingRelease(CGWindowListCreateDescriptionFromArray(list));
    CFRelease(list);
    NSDictionary *row = rows.firstObject;
    return [row[(__bridge id)kCGWindowNumber] unsignedIntValue] == wid ? row : nil;
}

// Private WindowServer and Accessibility lookups, resolved at run time. Any
// missing symbol leaves its lookup unavailable.
typedef struct {
    int (*connection)(void);
    CFTypeRef (*routing)(int, CGPoint);
    int (*connectionPID)(int, pid_t *);
    pid_t (*typingFocus)(void);
    AXError (*actualPID)(AXUIElementRef, pid_t *);
} RoutingAPI;

static inline const RoutingAPI *routingAPI(void) {
    static RoutingAPI api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        api.actualPID = dlsym(RTLD_DEFAULT, "_AXUIElementGetActualPid");
        void *lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                           RTLD_LAZY | RTLD_LOCAL);
        if (!lib)
            return;
        api.connection = dlsym(lib, "SLSMainConnectionID");
        api.routing = dlsym(lib, "SLSCopyWindowRoutingRecordsForScreenLocation");
        api.connectionPID = dlsym(lib, "SLSConnectionGetPID");
        api.typingFocus = dlsym(lib, "SLPSGetTypingFocusProcess");
    });
    return &api;
}

typedef pid_t (^ConnectionOwner)(int connection);

// Parse {WindowID, "Routing Records": [{"Connection ID"}, ...]}.
static inline bool parseRouteChain(id reply, ConnectionOwner ownerOf, RouteChain *out) {
    *out = (RouteChain){0};
    if (![reply isKindOfClass:NSDictionary.class])
        return false;
    id window = reply[@"WindowID"], records = reply[@"Routing Records"];
    if (![window isKindOfClass:NSNumber.class] || ![records isKindOfClass:NSArray.class] ||
        [records count] > MaxRouteHops)
        return false;
    RouteChain chain = {.window = [window unsignedIntValue]};
    for (id record in records) {
        id connection = [record isKindOfClass:NSDictionary.class] ? record[@"Connection ID"] : nil;
        if (![connection isKindOfClass:NSNumber.class])
            return false;
        chain.hops[chain.count++] = ownerOf([connection intValue]);
    }
    if (!chainValid(&chain))
        return false;
    *out = chain;
    return true;
}

static inline bool routingAvailable(void) {
    const RoutingAPI *api = routingAPI();
    return api->connection && api->routing && api->connectionPID;
}

// WindowServer's own hit test, including content hosted inside a window.
static inline bool routeChainAt(CGPoint point, RouteChain *out) {
    *out = (RouteChain){0};
    const RoutingAPI *api = routingAPI();
    if (!api->connection || !api->routing || !api->connectionPID)
        return false;
    id reply = CFBridgingRelease(api->routing(api->connection(), point));
    return parseRouteChain(
        reply,
        ^pid_t(int connection) {
            pid_t pid = 0;
            return api->connectionPID(connection, &pid) == 0 ? pid : 0;
        },
        out);
}

// Arbitration between host processes that mirror windows of one app. Each
// window has one launchd name, held until its holder exits. Nothing is
// written to disk.
static inline ClaimResult claimWindow(pid_t pid, CGWindowID wid, mach_port_t *port) {
    char name[96];
    snprintf(name, sizeof name, "com.bgub.beam.window.%d.%u", (int)pid, (unsigned)wid);
    *port = MACH_PORT_NULL;
    kern_return_t err = bootstrap_check_in(bootstrap_port, name, port);
    return claimResult(err == KERN_SUCCESS, err == BOOTSTRAP_SERVICE_ACTIVE);
}

static inline void releaseWindow(mach_port_t port) {
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}
