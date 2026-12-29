// SPDX-License-Identifier: MPL-2.0
#import "../crates/frostlight-mac/mac/WindowLookup.h"
#import <Cocoa/Cocoa.h>
#include <assert.h>
#include <unistd.h>

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        // Never ordered in, like the surface of a helper process.
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 390, 218)
                                                  styleMask:NSWindowStyleMaskBorderless
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
        w.releasedWhenClosed = NO;
        CGWindowID wid = (CGWindowID)w.windowNumber;
        assert(w.windowNumber > 0);
        NSDictionary *row = anyWindowRow(wid);
        assert(row);
        assert(![row[(__bridge id)kCGWindowIsOnscreen] boolValue]);
        assert([row[(__bridge id)kCGWindowOwnerPID] intValue] == getpid());
        CGRect r;
        assert(CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)row[(__bridge id)kCGWindowBounds], &r));
        assert(!anyWindowRow(0));
        [w close];

        const RoutingAPI *api = routingAPI();
        assert(api->connection && api->routing && api->connectionPID && api->typingFocus &&
               api->actualPID);
        pid_t self = 0, actual = 0;
        assert(api->connectionPID(api->connection(), &self) == 0 && self == getpid());
        AXUIElementRef app = AXUIElementCreateApplication(getpid());
        assert(api->actualPID(app, &actual) == kAXErrorSuccess && actual == getpid());
        CFRelease(app);

        ConnectionOwner ownerOf = ^pid_t(int c) {
            return c == 1 ? 100 : c == 2 ? 200 : 0;
        };
        NSDictionary *inner = @{@"Connection ID" : @2, @"Context ID" : @(-5)};
        NSDictionary *outer = @{@"Connection ID" : @1, @"Context ID" : @0};
        RouteChain chain;
        assert(parseRouteChain(
            @{@"WindowID" : @7,
              @"Routing Records" : @[ inner, outer ]},
            ownerOf, &chain));
        assert(chain.window == 7 && hostedReceiver(&chain, 100) == 200);
        NSArray *bad = @[
            @"x",
            @{@"WindowID" : @7},
            @{@"WindowID" : @7,
              @"Routing Records" : @[]},
            @{@"WindowID" : @"7",
              @"Routing Records" : @[ outer ]},
            @{@"WindowID" : @7,
              @"Routing Records" : @[ @"x" ]},
            @{@"WindowID" : @7,
              @"Routing Records" : @[ @{@"Connection ID" : @9}, outer ]}
        ];
        for (id reply in bad)
            assert(!parseRouteChain(reply, ownerOf, &chain) && !chainValid(&chain));
        assert(!parseRouteChain(nil, ownerOf, &chain));

        // Two hosts see one new window: only the first spawns it.
        mach_port_t a, b;
        assert(claimWindow(getpid(), wid, &a) == ClaimWon);
        assert(claimWindow(getpid(), wid, &b) == ClaimLost);
        releaseWindow(a);
        assert(claimWindow(getpid(), wid, &b) == ClaimWon);
        releaseWindow(b);
    }
}
