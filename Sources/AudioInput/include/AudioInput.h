#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Bind only this engine's input to the selected microphone before reading its format.
AVAudioFormat * _Nullable JevPrepareInput(AVAudioEngine *engine, AudioDeviceID device, AVAudioFrameCount frames, AVAudioNodeTapBlock tap);
BOOL JevStartInput(AVAudioEngine *engine, AudioDeviceID device);
BOOL JevStopInput(AVAudioEngine *engine);
NS_ASSUME_NONNULL_END
