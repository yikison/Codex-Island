#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
// AVAudioEngine's invalid/changed format assertions are Objective-C exceptions.
BOOL IslandInstallDictationTap(AVAudioInputNode *node, AVAudioNodeTapBlock callback);
BOOL IslandStartDictationEngine(AVAudioEngine *engine);
NS_ASSUME_NONNULL_END
