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
    }
}
