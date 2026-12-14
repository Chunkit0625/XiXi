//
//  OLSettings.m
//  xixi
//

#import "OLSettings.h"
#import "OLCommon.h"

#define OL_KEY(name) (@"xixi.v136." name)

@implementation OLSettings

+ (instancetype)shared {
    static OLSettings *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [OLSettings new];
        [instance load];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        // 默认值 = 复刻视频里的初始状态
        _videoEnabled = YES;
        _audioEnabled = YES;
        _realism = YES;
        _materialRatio = 1.0f;
        _mirrored = YES;
        _coverRealCamera = YES;
        _rotation = 0;
        _playbackRate = 1.0f;
        _looping = YES;
        _replaceAudio = NO;
        _allowSpeaker = NO;   // 默认不外放，音频纯数字注入
        _randomBlur = NO;
        _jitterStrength = 0.25f;
        _lightDrift = NO;
        _deWeight = NO;
        _frameJitter = NO;
        _lensDust = NO;
        _audioNoise = NO;
        _disturbanceStrength = 0.55f;
        _audioDelayMs = 40;
        _debugLog = NO;
    }
    return self;
}

- (NSUserDefaults *)defaults {
    return [NSUserDefaults standardUserDefaults];
}

- (void)load {
    NSUserDefaults *d = [self defaults];
    #define OL_LOAD_BOOL(key, fallback) \
        if ([d objectForKey:OL_KEY("key")] != nil) _##key = [d boolForKey:OL_KEY("key")];
    #define OL_LOAD_FLOAT(key, fallback) \
        if ([d objectForKey:OL_KEY("key")] != nil) _##key = [d floatForKey:OL_KEY("key")];
    #define OL_LOAD_INT(key, fallback) \
        if ([d objectForKey:OL_KEY("key")] != nil) _##key = [d integerForKey:OL_KEY("key")];

    OL_LOAD_BOOL(videoEnabled, YES);
    OL_LOAD_BOOL(audioEnabled, YES);
    OL_LOAD_BOOL(realism, YES);
    OL_LOAD_FLOAT(materialRatio, 1.0f);
    OL_LOAD_BOOL(mirrored, YES);
    OL_LOAD_BOOL(coverRealCamera, YES);
    OL_LOAD_INT(rotation, 0);
    OL_LOAD_FLOAT(playbackRate, 1.0f);
    OL_LOAD_BOOL(looping, YES);
    OL_LOAD_BOOL(replaceAudio, NO);
    OL_LOAD_BOOL(allowSpeaker, NO);
    OL_LOAD_BOOL(randomBlur, NO);
    OL_LOAD_FLOAT(jitterStrength, 0.25f);
    OL_LOAD_BOOL(lightDrift, NO);
    OL_LOAD_BOOL(deWeight, NO);
    OL_LOAD_BOOL(frameJitter, NO);
    OL_LOAD_BOOL(lensDust, NO);
    OL_LOAD_BOOL(audioNoise, NO);
    OL_LOAD_FLOAT(disturbanceStrength, 0.55f);
    OL_LOAD_INT(audioDelayMs, 40);
    OL_LOAD_BOOL(debugLog, NO);

    #undef OL_LOAD_BOOL
    #undef OL_LOAD_FLOAT
    #undef OL_LOAD_INT

    NSString *path = [d stringForKey:OL_KEY("videoPath")];
    if (path.length) _videoPath = [path copy];

    // 合法性收敛，防止外部 defaults 被写坏
    _materialRatio = (float)OLClamp(_materialRatio, 0.0, 1.0);
    _disturbanceStrength = (float)OLClamp(_disturbanceStrength, 0.0, 1.0);
    _jitterStrength = (float)OLClamp(_jitterStrength, 0.0, 1.0);
    _audioDelayMs = (NSInteger)OLClamp((CGFloat)_audioDelayMs, 0, 200);
    _playbackRate = (float)OLClamp(_playbackRate, 0.75, 2.0);
    if (_rotation != 180) _rotation = 0;

    OLSetLogEnabled(_debugLog);
}

- (void)persist {
    NSUserDefaults *d = [self defaults];
    #define OL_SAVE_BOOL(key) [d setBool:_##key forKey:OL_KEY("key")];
    #define OL_SAVE_FLOAT(key) [d setFloat:_##key forKey:OL_KEY("key")];
    #define OL_SAVE_INT(key) [d setInteger:_##key forKey:OL_KEY("key")];

    OL_SAVE_BOOL(videoEnabled);
    OL_SAVE_BOOL(audioEnabled);
    OL_SAVE_BOOL(realism);
    OL_SAVE_FLOAT(materialRatio);
    OL_SAVE_BOOL(mirrored);
    OL_SAVE_BOOL(coverRealCamera);
    OL_SAVE_INT(rotation);
    OL_SAVE_FLOAT(playbackRate);
    OL_SAVE_BOOL(looping);
    OL_SAVE_BOOL(replaceAudio);
    OL_SAVE_BOOL(allowSpeaker);
    OL_SAVE_BOOL(randomBlur);
    OL_SAVE_FLOAT(jitterStrength);
    OL_SAVE_BOOL(lightDrift);
    OL_SAVE_BOOL(deWeight);
    OL_SAVE_BOOL(frameJitter);
    OL_SAVE_BOOL(lensDust);
    OL_SAVE_BOOL(audioNoise);
    OL_SAVE_FLOAT(disturbanceStrength);
    OL_SAVE_INT(audioDelayMs);
    OL_SAVE_BOOL(debugLog);

    #undef OL_SAVE_BOOL
    #undef OL_SAVE_FLOAT
    #undef OL_SAVE_INT

    if (_videoPath.length) [d setObject:_videoPath forKey:OL_KEY("videoPath")];
    [d synchronize];
    OLSetLogEnabled(_debugLog);
}

- (NSString *)diagnostics {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"XiXi v136 / xixi\n"];
    [s appendFormat:@"bundle: %@\n", [NSBundle mainBundle].bundleIdentifier ?: @"?"];
    [s appendFormat:@"video: %@\n", self.videoPath.lastPathComponent ?: @"(none)"];
    [s appendFormat:@"materialRatio: %.2f\n", self.materialRatio];
    [s appendFormat:@"mirrored: %d  rotation: %ld  rate: %.2f  loop: %d\n",
     self.mirrored, (long)self.rotation, self.playbackRate, self.looping];
    [s appendFormat:@"coverRealCamera: %d  replaceAudio: %d  allowSpeaker: %d\n", self.coverRealCamera, self.replaceAudio, self.allowSpeaker];
    [s appendFormat:@"jitter: %.2f  disturbance: %.2f  realism: %d\n",
     self.jitterStrength, self.disturbanceStrength, self.realism];
    [s appendFormat:@"randomBlur: %d  lightDrift: %d  deWeight: %d  frameJitter: %d  lensDust: %d  audioNoise: %d\n",
     self.randomBlur, self.lightDrift, self.deWeight, self.frameJitter, self.lensDust, self.audioNoise];
    [s appendFormat:@"audioDelayMs: %ld\n", (long)self.audioDelayMs];
    [s appendFormat:@"videoEnabled: %d  audioEnabled: %d\n", self.videoEnabled, self.audioEnabled];
    return s;
}

@end
