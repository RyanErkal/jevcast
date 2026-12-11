#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Reads the format, installs the tap and prepares the engine on the caller's capture queue.
AVAudioFormat * _Nullable JevPrepareInput(AVAudioEngine *engine, AVAudioFrameCount frames, AVAudioNodeTapBlock tap);
BOOL JevStartInput(AVAudioEngine *engine);
void JevStopInput(AVAudioEngine *engine);
NS_ASSUME_NONNULL_END
