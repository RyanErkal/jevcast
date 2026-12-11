#import "AudioInput.h"
#import <math.h>

// AVFAudio can raise an Objective-C exception if a route disappears between a
// format check and installing a tap. Swift's do/catch only handles NSError.
// Keep the boundary around these native calls, never around Swift callbacks.
AVAudioFormat *JevPrepareInput(AVAudioEngine *engine, AVAudioFrameCount frames, AVAudioNodeTapBlock tap) {
    BOOL installed = NO;
    @try {
        AVAudioInputNode *input = engine.inputNode;
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (!format.channelCount || !isfinite(format.sampleRate) || format.sampleRate <= 0) return nil;
        [input installTapOnBus:0 bufferSize:frames format:format block:tap];
        installed = YES;
        [engine prepare];
        return format;
    } @catch (NSException *exception) {
        if (installed) JevStopInput(engine);
        return nil;
    }
}

BOOL JevStartInput(AVAudioEngine *engine) {
    @try {
        return [engine startAndReturnError:nil];
    } @catch (NSException *exception) {
        return NO;
    }
}

void JevStopInput(AVAudioEngine *engine) {
    @try {
        [engine.inputNode removeTapOnBus:0];
    } @catch (NSException *exception) {
        // A device change can already have removed the input.
    }
    @try {
        if (engine.isRunning) [engine stop];
    } @catch (NSException *exception) {
        // The entire engine is discarded on this queue.
    }
}
