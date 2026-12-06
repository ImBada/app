#import "AVAudioEngineExceptionGuard.h"

static NSString *const VJDeckAudioEngineErrorDomain = @"com.bada.VJDeck.AVAudioEngineExceptionGuard";

static NSError *VJDeckAudioEngineError(NSException *exception, NSInteger code) {
    NSString *name = exception.name ?: @"NSException";
    NSString *reason = exception.reason ?: @"AVAudioEngine raised an exception";
    return [NSError errorWithDomain:VJDeckAudioEngineErrorDomain
                               code:code
                           userInfo:@{
                               NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", name, reason],
                               @"exceptionName": name,
                               @"exceptionReason": reason
                           }];
}

BOOL VJDeckConnectToMainMixer(
    AVAudioEngine *engine,
    AVAudioNode *node,
    AVAudioFormat *format,
    NSError *_Nullable *_Nullable error
) {
    @try {
        [engine disconnectNodeOutput:node];
        // The main mixer is created on first access and connects itself to
        // the output in the hardware format, which is where an unusable
        // format raises.
        [engine connect:node to:engine.mainMixerNode format:format];
        return YES;
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = VJDeckAudioEngineError(exception, 1);
        }
        return NO;
    }
}

BOOL VJDeckStartAudioEngine(
    AVAudioEngine *engine,
    NSError *_Nullable *_Nullable error
) {
    @try {
        NSError *startError = nil;
        if ([engine startAndReturnError:&startError]) {
            return YES;
        }
        if (error != NULL) {
            *error = startError ?: [NSError errorWithDomain:VJDeckAudioEngineErrorDomain
                                                       code:2
                                                   userInfo:@{NSLocalizedDescriptionKey: @"AVAudioEngine start failed"}];
        }
        return NO;
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = VJDeckAudioEngineError(exception, 2);
        }
        return NO;
    }
}
