//
//  OLAudioUnitHook.m
//  xixi
//
//  dayu 式底层数字注入：用 dyld 的 __interpose 机制 hook 系统导出的 C 函数
//  AudioUnitRender。直播 App 的麦克风若是走裸 AudioUnit（RemoteIO /
//  VoiceProcessingIO），既不经过 AVCaptureAudioDataOutput，也不经过
//  AVAudioEngine 的 input tap —— 上面两条 OC 层 hook 都拦不到，这正是
//  “不勾外放就没素材声”的根因。
//
//  本 hook 在 App 每次调用 AudioUnitRender 拉取麦克风数据后，若处于纯数字
//  注入模式（勾了声音替换、没勾允许外放、正在直播、素材音轨就绪），就把
//  素材 PCM 就地写进回调给的 AudioBufferList，覆盖麦克风声音。扬声器全程
//  无声，音频直接以数字形式进入直播编码链路。
//
//  与外放路径互斥：allowSpeaker=YES 时 OLMaterialProcessor 会把
//  audioPassthrough 置 YES，本 hook 立即让路，避免“外放被麦克风收回”和
//  “数字替换”叠成双份声音。
//

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <string.h>

#import "OLSettings.h"
#import "OLMaterialProcessor.h"
#import "OLMaterialAudioSource.h"
#import "OLCaptureBridge.h"
#import "OLCommon.h"

#pragma mark - 原始函数（用 dlsym 取真实地址，绕过 interpose 自身的重定位）

typedef OSStatus (*OLAudioUnitRenderFn)(AudioUnit,
                                        AudioUnitRenderActionFlags *,
                                        const AudioTimeStamp *,
                                        UInt32,
                                        UInt32,
                                        AudioBufferList *);

static OLAudioUnitRenderFn gOrigAudioUnitRender = NULL;

// 前向声明，用于防止把 interpose 后的自身地址误当成原实现
static OSStatus OLAudioUnitRenderHook(AudioUnit, AudioUnitRenderActionFlags *,
                                      const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);

static void OLResolveAudioUnitRender(void) {
    if (gOrigAudioUnitRender) return;
    void *p = dlsym(RTLD_DEFAULT, "AudioUnitRender");
    if (!p || p == (void *)&OLAudioUnitRenderHook) {
        // RTLD_DEFAULT 在某些注入环境会拿到 interpose 后的地址，退回 RTLD_NEXT
        p = dlsym(RTLD_NEXT, "AudioUnitRender");
    }
    if (!p || p == (void *)&OLAudioUnitRenderHook) {
        gOrigAudioUnitRender = NULL;
        return;
    }
    gOrigAudioUnitRender = (OLAudioUnitRenderFn)p;
}

#pragma mark - ASBD 查询（输入总线的实时格式）

static BOOL OLFetchASBD(AudioUnit unit, UInt32 bus, AudioStreamBasicDescription *asbd) {
    if (!asbd) return NO;
    memset(asbd, 0, sizeof(*asbd));

    // RemoteIO/VoiceProcessingIO 的输入总线，App 读到的格式挂在 Output scope
    UInt32 size = sizeof(*asbd);
    OSStatus st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, bus, asbd, &size);
    if (st != noErr || asbd->mSampleRate <= 0 || asbd->mChannelsPerFrame == 0) {
        // 少数配置把格式挂在 Input scope，再试一次
        memset(asbd, 0, sizeof(*asbd));
        size = sizeof(*asbd);
        st = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat,
                                  kAudioUnitScope_Input, bus, asbd, &size);
    }
    return (st == noErr && asbd->mSampleRate > 0 && asbd->mChannelsPerFrame > 0);
}

#pragma mark - 注入条件

// 只做纯数字注入：勾了声音替换、没勾允许外放、音频总开关开、正在直播、
// 没进外放直通、素材音轨已就绪。外放模式下这里必须让路。
static BOOL OLShouldInjectDigitally(void) {
    OLSettings *st = [OLSettings shared];
    if (!st.audioEnabled || !st.replaceAudio || st.allowSpeaker) return NO;
    if ([[OLCaptureBridge shared] audioPassthrough]) return NO;
    if (![[OLMaterialProcessor shared] isLive]) return NO;
    if (![[OLMaterialAudioSource shared] isReady]) return NO;
    return YES;
}

#pragma mark - Hook 实现

static OSStatus OLAudioUnitRenderHook(AudioUnit inUnit,
                                      AudioUnitRenderActionFlags *ioActionFlags,
                                      const AudioTimeStamp *inTimeStamp,
                                      UInt32 inBusNumber,
                                      UInt32 inNumberFrames,
                                      AudioBufferList *ioData) {
    OLResolveAudioUnitRender();

    // 先让系统拉取真实麦克风数据（保持时序与返回值语义）
    OSStatus status = noErr;
    if (gOrigAudioUnitRender) {
        status = gOrigAudioUnitRender(inUnit, ioActionFlags, inTimeStamp,
                                      inBusNumber, inNumberFrames, ioData);
    }

    if (status != noErr || !ioData || inNumberFrames == 0) return status;
    if (!OLShouldInjectDigitally()) return status;

    AudioStreamBasicDescription asbd;
    if (!OLFetchASBD(inUnit, inBusNumber, &asbd)) return status;

    CMTime mt = [[OLMaterialProcessor shared] currentTime];
    if (!CMTIME_IS_VALID(mt) || ![[OLMaterialProcessor shared] isLive]) {
        mt = kCMTimeZero;
    }

    OLSettings *st = [OLSettings shared];
    float noise = st.audioNoise ? MAX(0.15f, st.disturbanceStrength) : 0.0f;
    BOOL ok = [[OLMaterialAudioSource shared] fillAudioBufferList:ioData
                                                             asbd:&asbd
                                                     materialTime:mt
                                                          delayMs:st.audioDelayMs
                                                      noiseAmount:noise];
    [[OLCaptureBridge shared] noteAudioFrame:ok];
    return status;
}

#pragma mark - dyld interpose 安装

// 解析原函数必须在 dyld 应用 interpose 之前完成；constructor 在镜像加载早期运行。
__attribute__((constructor)) static void OLInstallAudioUnitHook(void) {
    OLResolveAudioUnitRender();
    if (!gOrigAudioUnitRender) {
        OLLog(@"AudioUnitRender interpose: original not resolved, hook inert");
    } else {
        OLLog(@"AudioUnitRender interpose installed (orig=%p)", (void *)gOrigAudioUnitRender);
    }
}

// __DATA,__interpose 由 dyld 在加载时把全进程对 AudioUnitRender 的调用重定向到
// 我们的实现；替换函数内部调用 gOrigAudioUnitRender（dlsym 取的真实地址），
// 不经由被 interpose 的符号指针，因此不会递归。
__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} ol_audiounit_interposers[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)&OLAudioUnitRenderHook, (const void *)&AudioUnitRender },
};
