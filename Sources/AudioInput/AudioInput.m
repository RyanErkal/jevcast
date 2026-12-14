#import "AudioInput.h"
#import <math.h>

static BOOL matchesDevice(AudioUnit unit, AudioDeviceID device) {
    AudioDeviceID current = kAudioObjectUnknown;
    UInt32 size = sizeof(current);
    return unit && AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &current, &size) == noErr && current == device;
}

// AVFAudio can raise an Objective-C exception if a route disappears between a
// format check and installing a tap. Swift's do/catch only handles NSError.
AVAudioFormat *JevPrepareInput(AVAudioEngine *engine, AudioDeviceID device, AVAudioFrameCount frames, AVAudioNodeTapBlock tap) {
    BOOL installed = NO;
    @try {
        AVAudioInputNode *input = engine.inputNode;
        AudioUnit unit = input.audioUnit;
        if (!unit || (!matchesDevice(unit, device) &&
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                 0, &device, sizeof(device)) != noErr)) return nil;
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

BOOL JevStartInput(AVAudioEngine *engine, AudioDeviceID device) {
    @try {
        return matchesDevice(engine.inputNode.audioUnit, device) && [engine startAndReturnError:nil]
            && matchesDevice(engine.inputNode.audioUnit, device);
    } @catch (NSException *exception) {
        return NO;
    }
}

BOOL JevStopInput(AVAudioEngine *engine) {
    BOOL reusable = YES;
    @try {
        [engine.inputNode removeTapOnBus:0];
    } @catch (NSException *exception) {
        reusable = NO;
    }
    @try {
        [engine stop];
        return reusable && !engine.isRunning;
    } @catch (NSException *exception) {
        return NO;
    }
}
