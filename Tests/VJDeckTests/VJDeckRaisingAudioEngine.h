#pragma once

#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// What AVAudioEngine raises when the output hardware reports no usable format.
extern NSString *const VJDeckRaisingAudioEngineExceptionName;
extern NSString *const VJDeckRaisingAudioEngineExceptionReason;

/// An engine that raises the way AVAudioEngine does while the output device
/// switches profile or goes away. It raises from Objective-C, as the real
/// engine does; Swift frames cannot unwind an exception.
@interface VJDeckRaisingAudioEngine : AVAudioEngine

/// `startAndReturnError:` always raises; `connect:to:format:` raises while
/// this is set. The main mixer is a detached node, so nothing here reaches
/// the output hardware.
@property (nonatomic) BOOL raisesOnConnect;

@end

NS_ASSUME_NONNULL_END
