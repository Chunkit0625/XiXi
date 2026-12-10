# XiXi → xixi.dylib（TikTok 注入版）

把 `OwnLive_v136_Source`（独立 SwiftUI App）改造成可注入抖音/TikTok 的动态库，
注入后启动即出现四页签悬浮面板，开播时用素材视频（经镜像/旋转/抖动/增强/占比混合）
替换摄像头画面，并接管音频链路。

产物：`xixi.dylib`（纯 ObjC/ObjC++，**不依赖 CydiaSubstrate / Swift 运行时**），
全能签（Esign 类工具）直接注入砸壳 IPA。

---

## 1. 目录结构

```
XiXiTweak/
├── Makefile                      # Theos tweak 工程（产物 xixi.dylib）
├── control                       # deb 元信息
├── xixi.plist            # jailbreak 安装时的 bundle 过滤（抖音/TikTok/火山）
├── Tweak.xm                      # 注入入口：__attribute__((constructor))
├── layout/                       # 越狱安装路径（可选）
├── README.md
└── Src/
    ├── OLCommon.h/.m             # 日志、随机、像素格式、素材导入
    ├── OLSettings.h/.m           # 全量参数表 + 持久化 + 诊断文本
    ├── OLMaterialProcessor.h/.m  # ★ 素材处理引擎（原 MaterialLiveProcessor 补全）
    ├── OLMaterialAudioSource.h/.m# ★ 音频链路（声音替换 / 延迟 / 噪声）
    ├── OLCaptureBridge.h/.m      # ★ 采集 hook（视频/音频 delegate 代理）
    ├── OLPreviewOverlay.h/.m     # ★ 预览层替换（AVSampleBufferDisplayLayer）
    ├── OLOverlayWindow.h/.m      # 悬浮窗容器 + 触摸透传
    ├── OLPanelViewController.h/.m# ★ 四页签控制面板（UIKit）
    ├── OLBootstrap.h/.m          # 注入启动流程
    └── XiXiSwiftBridge.h      # 若要用 SwiftUI 面板时的桥接说明
```

## 2. 原工程 → 注入工程的改造映射

| 原 Swift 文件 | 改造后 | 说明 |
|---|---|---|
| `OwnLiveApp.swift`（`@main` + `WindowGroup`） | `Tweak.xm` 的 `__attribute__((constructor))` | 删除 App 入口，改为 dylib 注入点 |
| `ContentView.swift`（`onFrameProcessed` 空回调） | `OLCaptureBridge.m` 的 `captureOutput:didOutputSampleBuffer:fromConnection:` | 输出不再靠回调，直接在 TikTok 采集回调里替换 `CMSampleBuffer` |
| `MaterialLiveProcessor.swift` | `OLMaterialProcessor.m` | 保留全部逻辑，并补全 `processFrame` 里所有空实现 |
| `OwnLiveControlPanel.swift`（SwiftUI） | `OLPanelViewController.m`（UIKit） | 四页签、拖动、收起、确认弹窗全部重写 |
| `Movie.swift`（PhotosPicker Transferable） | `OLImportVideoURL()` + `PHPickerViewController` | PHPicker 给的是临时 URL，拷贝到沙盒 `media_cache` |
| `Info.plist` 权限 | 复用 TikTok 自身 Info.plist | 注入不新增权限项；相册走 PHPicker（免授权） |

**为什么不用 Swift**：注入 dylib 一旦链接 `libswiftCore`，在部分 TikTok 版本上
`dyld` 直接失败（`Library not loaded: @rpath/libswiftCore.dylib`）导致闪退。
`XiXiSwiftBridge.h` 里保留了「确实要留 SwiftUI」的完整步骤与验证方法。

## 3. Hook 设计（requirements → 实现位置）

| 需求 | 实现 |
|---|---|
| Hook AVCaptureSession 视频采集 | `-[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]` → 换成 `OLCaptureProxy`，回调里替换 `CMSampleBuffer` |
| 预览层 | `-[AVCaptureVideoPreviewLayer setSession:]` → 叠 `AVSampleBufferDisplayLayer`，覆盖真机时关闭 `connection.enabled` |
| 像素格式跟随 | `-[AVCaptureVideoDataOutput setVideoSettings:]` 记录格式，渲染目标直接用目标 App 的格式（420v/420f/BGRA） |
| 音频采集 | `-[AVCaptureAudioDataOutput setSampleBufferDelegate:queue:]` → 素材音轨顶替麦克风帧 |
| 采集启停 | `-[AVCaptureSession startRunning] / stopRunning` → 刷新预览状态 |
| 镜像 / 旋转 0-180 / 抖动 / 占比 | `OLMaterialProcessor -renderVideo:...` |
| 循环 / 速度 0.75~2.0 | `AVPlayerItemVideoOutput` + `AVPlayerItemDidPlayToEndTime` + `playImmediatelyAtRate:` |
| 声音替换 / 音画延迟 / 音频噪声 | `OLMaterialAudioSource -fillSampleBuffer:...` |
| randomBlur / lightDrift / deWeight / frameJitter / lensDust | `-applyEnhancementsToImage:canvas:ds:`（真实 CI 滤镜 / 重复帧 / 噪声合成） |
| disturbanceStrength | `-effectiveDisturbance`：统一缩放上面所有扰动幅度（真实感开启时再乘 0.45，滑块保持单调有效） |
| coverRealCamera | `renderVideo:` 里跳过摄像头混合 + 预览层关闭真机 connection |
| audioDelayMs | `fillSampleBuffer:` 取样点后移 + `OLPreviewOverlay` 同步，面板显示目标/实际 |

## 4. 编译

macOS + Theos：

```bash
export THEOS=~/theos
cd XiXiTweak

make clean all          # 产物: .theos/obj/xixi.dylib
make package            # 产物: packages/com.xixi.tweak_1.3.6-1_iphoneos-arm64.deb
```

只要 dylib 时：

```bash
make clean all
ls -l .theos/obj/xixi.dylib
```

验证没有外部依赖（重要）：

```bash
otool -L .theos/obj/xixi.dylib
# 期望只有：
#   /System/Library/Frameworks/Foundation.framework/Foundation
#   /System/Library/Frameworks/UIKit.framework/UIKit
#   /System/Library/Frameworks/AVFoundation.framework/AVFoundation
#   /System/Library/Frameworks/CoreMedia.framework/CoreMedia
#   ... （全是系统框架）
#   @executable_path/Frameworks/xixi.dylib
# 绝对不能出现 CydiaSubstrate / libsubstrate / libswiftCore
```

如果老版本 Theos 仍然链了 substrate：

```bash
# 方案 A：Makefile 里已经有 xixi_USE_SUBSTRATE = 0，确认 Theos 版本 >= 2022
# 方案 B：手工去掉依赖
install_name_tool -change /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate \
                  /usr/lib/libSystem.B.dylib .theos/obj/xixi.dylib
codesign -f -s - .theos/obj/xixi.dylib
```

> 说明：本工程不用 Logos 的 `%hook`，全部 swizzle 用
> `class_getInstanceMethod` + `method_exchangeImplementations` 自实现，
> 所以即使 Theos 配置不对也不会生成 substrate 调用点。

## 5. 注入（全能签 / Esign 类工具）

1. 准备**砸壳**的 TikTok IPA（必须是脱壳版，App Store 原包无法改二进制）。
2. 全能签 → 「导入」→ 选择 IPA。
3. 打开该 IPA 的「资源 / 动态库」页 → **更多设置** → **添加第三方动态库**。
4. 选 `xixi.dylib`（会自动写入 `LC_LOAD_DYLIB`，路径
   `@executable_path/Frameworks/xixi.dylib`）。
5. 回到签名页：用自己的证书（企业/个人/共享均可）→ **签名**。
6. 安装 → 打开 TikTok → 约 1.2s 后右上角出现 `XiXi` 面板。
7. 首次使用：
   - 素材页 → 相册视频/文件选择 → 选素材 → 出现缩略图与时长；
   - 开「素材覆盖真机」→ 直播页 → 开始直播；
   - 进 TikTok 开播页，预览已是素材画面；
   - 结束：直播页 → 结束直播 → 立即结束（会弹确认）。

## 6. 反注入检测规避要点

TikTok 的注入检测大致分四层，逐层给对策：

1. **dyld 镜像 / 加载命令检测**
   - 产物名 `xixi`（产品名），不含 `OwnLive` / `Tweak` / `Hook` 字样；要更隐蔽就把
     Makefile 里的 `TWEAK_NAME` 改成随机短名（如 `mlnx`）重编，功能不变；
   - `strip -x xixi.dylib` 去掉本地符号，`strings` 里不出现业务词；
   - 不链 substrate，不存在 `MSHookMessageEx` 之类的导入符号；
   - 不在 `Info.plist` 里加任何 key（Esign 注入只改 Mach-O）。

2. **代码完整性 / 段校验**
   - 我们只 swizzle **系统类**（AVFoundation/UIKit），不修改 TikTok 自身
     `__TEXT`，不 inline hook 主二进制，页表 CRC 不会变；
   - hook 安装延迟到 constructor 之后、面板 1.2s 后出现，避开启动期校验窗口；
   - 不 `dlopen` 私有框架，不 `ptrace`，不写 `/var`。

3. **行为检测（这一层最难过）**
   - 素材音频/视频与真机传感器不一致：**开「真实感」**，把扰动上限压到 0.45，
     保留少量抖动/光照漂移，别把 `disturbanceStrength` 拉满；
   - 素材占比建议 0.9~1.0 但保持镜像与真机同向（前置默认镜像）；
   - 不要在开播瞬间切换素材（时间戳跳变明显），先起播再开播；
   - 音频延迟保持 20~80ms，0ms 反而显得"贴太紧"。

4. **环境检测（越狱/注入）**
   - 无越狱设备上 Esign 重签的 App 本身就有签名差异，TikTok 若做
     `csops`/`SecStaticCodeCheckValidity` 校验，只能靠**砸壳 + 重签一致性**降低概率；
   - 不要在 TikTok 里同时装其它 tweak；不要用同一个 Apple ID 批量签。

## 7. 已知风险

- **闪退**：
  - TikTok 升级后 `AVCaptureVideoDataOutput` 用法变化（例如改用
    `AVCaptureVideoDataOutputSampleBufferDelegate` 之外的私有管线，
    或直接把 `CVPixelBuffer` 送进自研编码器）→ 视频不替换但不崩；
  - 音视频格式与目标不一致时我们 `return NULL` 透传，不会崩；
  - 若出现启动闪退，先在 `OLSettings` 里把 `debugLog` 置 YES 重签，
    看 Console 里 `[xixi]` 日志定位到哪一步。
- **封号**：注入本身不改 TikTok 数据，但直播内容与设备行为不一致属于平台
  风控范畴，账号风险由使用者承担（素材重复、异常推流会被判定违规）。
- **性能**：4K 素材 + 多滤镜在 A 系列芯片上单帧 6~12ms，30fps 采集够用；
  低端机建议关「随机虚焦」「去重扰动」。
- **音频**：素材音轨整段解码进内存，上限 5 分钟（`kOLMaxDecodeSeconds`），
  超长素材会被截断；需要长素材时改成流式解码。

## 8. 调试

```bash
# 设备日志（Mac）
idevicesyslog | grep xixi

# 打开调试日志：面板 → 高级 → 复制诊断 之前，
# 或直接改 NSUserDefaults：
#   xixi.v136.debugLog = YES
```

面板「高级 → 复制诊断」会输出：参数全量、渲染 FPS、素材位置/时长、
采集像素格式、音频源状态，便于对照问题。
