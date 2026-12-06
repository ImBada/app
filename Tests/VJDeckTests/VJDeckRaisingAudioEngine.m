#import "VJDeckRaisingAudioEngine.h"

NSString *const VJDeckRaisingAudioEngineExceptionName = @"com.apple.coreaudio.avfaudio";
NSString *const VJDeckRaisingAudioEngineExceptionReason =
    @"required condition is false: IsFormatSampleRateAndChannelCountValid(hwFormat)";

@implementation VJDeckRaisingAudioEngine {
    AVAudioMixerNode *_detachedMixer;
}

- (AVAudioMixerNode *)mainMixerNode {
    // The real main mixer connects itself to the output, which reads the
    // hardware format.
    if (_detachedMixer == nil) {
        _detachedMixer = [[AVAudioMixerNode alloc] init];
    }
    return _detachedMixer;
}

- (BOOL)startAndReturnError:(NSError *_Nullable *_Nullable)outError {
    [self raiseUnusableFormat];
    return NO;
}

- (void)connect:(AVAudioNode *)node1 to:(AVAudioNode *)node2 format:(AVAudioFormat *_Nullable)format {
    if (self.raisesOnConnect) {
        [self raiseUnusableFormat];
    }
    [super connect:node1 to:node2 format:format];
}

- (void)raiseUnusableFormat {
    [NSException raise:VJDeckRaisingAudioEngineExceptionName
                format:@"%@", VJDeckRaisingAudioEngineExceptionReason];
}

@end
