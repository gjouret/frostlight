// SPDX-License-Identifier: MPL-2.0
#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <stdint.h>

// Describe one window whether or not it is on screen. Helper processes keep
// their surfaces off screen, and kCGWindowListOptionIncludingWindow omits those.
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
