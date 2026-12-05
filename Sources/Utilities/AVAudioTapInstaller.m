#import "AVAudioTapInstaller.h"

BOOL VJDeckInstallAudioTap(
    AVAudioNode *_Nonnull node,
    AVAudioNodeBus bus,
    AVAudioFrameCount bufferSize,
    AVAudioFormat *_Nullable format,
    AVAudioNodeTapBlock _Nonnull block,
    NSError *_Nullable *_Nullable error
) {
    @try {
        [node installTapOnBus:bus bufferSize:bufferSize format:format block:block];
        return YES;
    } @catch (NSException *exception) {
        if (error != NULL) {
            NSString *reason = exception.reason ?: @"AVAudioNode installTap failed";
            NSMutableDictionary *userInfo = [@{
                NSLocalizedDescriptionKey: reason,
                @"exceptionName": exception.name ?: @"NSException"
            } mutableCopy];
            if (exception.callStackSymbols != nil) {
                userInfo[@"callStackSymbols"] = exception.callStackSymbols;
            }
            *error = [NSError errorWithDomain:@"com.bada.VJDeck.AVAudioTapInstaller"
                                         code:1
                                     userInfo:userInfo];
        }
        return NO;
    }
}

BOOL VJDeckStartAudioEngine(
    AVAudioEngine *_Nonnull engine,
    NSError *_Nullable *_Nullable error
) {
    @try {
        NSError *startError = nil;
        if ([engine startAndReturnError:&startError]) {
            return YES;
        }
        if (error != NULL) {
            *error = startError ?: [NSError errorWithDomain:@"com.bada.VJDeck.AVAudioTapInstaller"
                                                       code:2
                                                   userInfo:@{NSLocalizedDescriptionKey: @"AVAudioEngine start failed"}];
        }
        return NO;
    } @catch (NSException *exception) {
        if (error != NULL) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: @"AVAudioEngine start raised an exception";
            *error = [NSError errorWithDomain:@"com.bada.VJDeck.AVAudioTapInstaller"
                                         code:2
                                     userInfo:@{
                                         NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", name, reason],
                                         @"exceptionName": name,
                                         @"exceptionReason": reason
                                     }];
        }
        return NO;
    }
}
