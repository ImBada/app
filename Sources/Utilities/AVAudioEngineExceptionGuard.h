#pragma once

#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

// AVAudioEngine raises an Objective-C exception instead of returning an error
// when the output hardware reports no usable format, as a device can while it
// switches profile (a Bluetooth headset going to its call profile) or goes
// away. Swift cannot catch it, so the app would terminate. These calls return
// the exception as an NSError carrying its name and reason.

/// Connects `node` to the engine's main mixer in `format`, replacing the
/// node's existing output connection.
BOOL VJDeckConnectToMainMixer(
    AVAudioEngine *engine,
    AVAudioNode *node,
    AVAudioFormat *format,
    NSError *_Nullable *_Nullable error
);

/// Starts the engine.
BOOL VJDeckStartAudioEngine(
    AVAudioEngine *engine,
    NSError *_Nullable *_Nullable error
);

NS_ASSUME_NONNULL_END
