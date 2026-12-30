#import "DictationAudioTap.h"

BOOL IslandInstallDictationTap(AVAudioInputNode *node, AVAudioNodeTapBlock callback) {
    @try {
        // nil uses the current output format instead of renegotiating it.
        [node installTapOnBus:0 bufferSize:1024 format:nil block:callback];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

BOOL IslandStartDictationEngine(AVAudioEngine *engine) {
    @try {
        [engine prepare];
        return [engine startAndReturnError:NULL];
    } @catch (NSException *exception) {
        return NO;
    }
}
