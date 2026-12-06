#ifndef AVAudioTapInstaller_h
#define AVAudioTapInstaller_h

#import <AVFoundation/AVFoundation.h>

BOOL VJDeckInstallAudioTap(
    AVAudioNode *_Nonnull node,
    AVAudioNodeBus bus,
    AVAudioFrameCount bufferSize,
    AVAudioFormat *_Nullable format,
    AVAudioNodeTapBlock _Nonnull block,
    NSError *_Nullable *_Nullable error
);

/// Starts the engine. AVAudioEngine raises an exception instead of returning
/// an error when input or output is unavailable; that exception is returned
/// as an NSError carrying its name and reason.
BOOL VJDeckStartAudioEngine(
    AVAudioEngine *_Nonnull engine,
    NSError *_Nullable *_Nullable error
);

#endif
