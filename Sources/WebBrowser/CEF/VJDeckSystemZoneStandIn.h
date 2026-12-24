#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `load`, which loads the Chromium library, while other threads go on using memory.
///
/// As it loads, Chromium makes its own allocator the default of the process. For that it takes the
/// system's allocator out of the list of malloc zones and puts it back at the end. What another thread
/// frees or resizes in between is in no zone, and Chromium ends the app. While `load` runs, one more
/// zone answers for all that belongs to the system's allocator.
FOUNDATION_EXTERN void VJDeckWithSystemZoneStandIn(dispatch_block_t NS_NOESCAPE load);

NS_ASSUME_NONNULL_END
