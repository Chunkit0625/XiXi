//
//  OLSettings.h
//  xixi
//
//  全量参数表。对应原 OwnLive 工程里 MaterialLiveProcessor 的 @Published 属性，
//  去掉 SwiftUI/Combine 依赖，改成可持久化的普通属性。
//  面板任何控件只改这里，处理引擎每帧读这里。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLSettings : NSObject

+ (instancetype)shared;

// ---- 直播页 ----
@property (nonatomic, assign) BOOL videoEnabled;       // 画面
@property (nonatomic, assign) BOOL audioEnabled;       // 音频
@property (nonatomic, assign) BOOL realism;            // 真实感（把扰动压在自然范围内）
@property (nonatomic, assign) float materialRatio;     // 素材占比 0~1（1 = 纯素材）

// ---- 素材页 ----
@property (nonatomic, assign) BOOL mirrored;           // 镜像
@property (nonatomic, assign) BOOL coverRealCamera;    // 素材覆盖真机（不混摄像头）
@property (nonatomic, assign) NSInteger rotation;      // 0 / 180
@property (nonatomic, assign) float playbackRate;      // 0.75 / 1.0 / 1.25 / 1.5 / 2.0
@property (nonatomic, assign) BOOL looping;            // 循环播放
@property (nonatomic, assign) BOOL replaceAudio;       // 声音替换（把素材音轨送进直播）
@property (nonatomic, assign) BOOL allowSpeaker;       // 允许外放：勾选后素材原声从扬声器播出、麦克风收回；默认关=纯数字注入不外放

// ---- 增强页（默认全关）----
@property (nonatomic, assign) BOOL randomBlur;         // 随机虚焦
@property (nonatomic, assign) float jitterStrength;    // 轻微抖动 0~1
@property (nonatomic, assign) BOOL lightDrift;         // 光线漂移
@property (nonatomic, assign) BOOL deWeight;           // 去重扰动
@property (nonatomic, assign) BOOL frameJitter;        // 帧抖动（重复帧）
@property (nonatomic, assign) BOOL lensDust;           // 镜头脏点
@property (nonatomic, assign) BOOL audioNoise;         // 音频噪声

// ---- 高级页 ----
@property (nonatomic, assign) float disturbanceStrength; // 扰动强度 0~1
@property (nonatomic, assign) NSInteger audioDelayMs;    // 音画延迟目标 0~200ms

// ---- 运行期 / 杂项 ----
@property (nonatomic, copy,   nullable) NSString *videoPath;  // 上次使用的素材
@property (nonatomic, assign) BOOL debugLog;                  // 打开后才 NSLog

- (void)load;
- (void)persist;

// 诊断文本（高级页「复制诊断」用）
- (NSString *)diagnostics;

@end

NS_ASSUME_NONNULL_END
