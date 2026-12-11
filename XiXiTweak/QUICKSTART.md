# QUICKSTART（Windows 用户版）

你现在在 Windows 上，没有 macOS，也没有 Theos —— 所以 **.dylib 不能在本机编出来**。
代码已经写完，剩下就是「拿到 dylib → 注入 → 用起来」三步。

---

## 第 0 步：你需要准备的三样东西

| 东西 | 说明 |
|---|---|
| 砸壳 TikTok IPA | App Store 原包改不了二进制，必须是脱壳包（用 `tools/check_decrypted.py` 一秒判定） |
| 签名工具 | 全能签（Esign）/ 轻松签 / Sideloadly 任一 |
| iPhone | 能装企业/个人签名的设备 |

`.dylib` 用下面的 A 方案（GitHub 云编译）最省事，全程不用 Mac。

### 怎么确认 IPA 已经砸壳

```bash
python tools/check_decrypted.py 抖音.ipa
# [OK] 已砸壳（cryptid=0）  → 可以注入
# [X]  仍是加密包（cryptid=1）→ 注入后必定闪退，先换包
```

原理：App Store 包的 `__TEXT` 段带 FairPlay 加密（`LC_ENCRYPTION_INFO_64` 里 `cryptid=1`），
注入 dylib 会改写 Mach-O 的加载命令，重签后系统无法解密这段，启动即崩。

---

## A 方案：GitHub Actions 云编译（推荐，零成本）

1. 打开 https://github.com/new 建一个**私有**仓库（名字随意，比如 `ownlive-tweak`）。
2. 在仓库页点 **uploading an existing file**，把本目录 `XiXiTweak/` 里的
   **所有内容**（含 `.github` 文件夹）拖进去，Commit。
3. 仓库顶部 **Actions** → 左边选 `build-xixi` → 右边 **Run workflow** → Run。
4. 约 6~10 分钟跑完，点进这次运行 → 页面底部 **Artifacts** → 下载 `xixi-dylib`。
5. 解压得到 **`xixi.dylib`**（这就是注入用的最终产物）。

> 编译日志里会打印 `otool -L`，确认只有系统框架、没有 `CydiaSubstrate` / `libswiftCore`。
> 这一步失败大概率是 Theos 拉 SDK 超时，重跑一次即可。

## B 方案：借一台 Mac（10 分钟）

```bash
# 1. 装 Theos
export THEOS=~/theos
git clone --recursive https://github.com/theos/theos.git $THEOS
git clone --depth 1 https://github.com/theos/sdks.git /tmp/sdks
mkdir -p $THEOS/sdks && cp -R /tmp/sdks/iPhoneOS*.sdk $THEOS/sdks/

# 2. 编译
export PATH=$THEOS/bin:$PATH
cd XiXiTweak
make clean all          # 产物 .theos/obj/xixi.dylib
otool -L .theos/obj/xixi.dylib
```

把 `xixi.dylib` 传到手机（AirDrop / 微信文件传输 / iCloud 都行）。

## C 方案：Xcode 动态库 target

新建 iOS 项目 → Target 类型选 **Framework**（Mach-O Type 改 `Dynamic Library`）→
把所有 `Src/*.m` 加进去 → Build Settings 里关掉 Bitcode、`Other Linker Flags`
加 `-Wl,-install_name,@executable_path/Frameworks/xixi.dylib` → Archive 取 `.dylib`。
（比 A/B 麻烦，容易漏 framework，不推荐。）

---

## 第 1 步：注入（全能签为例）

1. 全能签首页 → **导入**（右上角 +）→ 选你的**砸壳 TikTok IPA**。
2. 点开这个 App 的卡片 → **资源 / 动态库** 页面。
3. 右上 **更多设置** → **添加第三方动态库** → 选 `xixi.dylib`。
4. 返回 → **签名** → 选证书 → 等待签名完成。
5. **安装** → 打开 TikTok。

注入成功的标志：打开 TikTok 约 1~2 秒，右上角出现黑色圆角面板
「● XiXi」，可拖动、点 `—` 可收起成 `XiXi` 小球。

> 如果 1~2 秒内没出现：说明 dylib 没加载（签名没带上动态库），回第 3 步重加一次；
> 如果 TikTok 一开就闪退：dylib 被加载但崩了，见文末排查。

---

## 第 2 步：怎么用（照这个顺序操作）

### ① 先备素材（素材页）
- 点 **相册视频** 或 **文件选择** → 选一段本地视频。
- 选完会显示缩略图、文件名、`时长 · 体积`，下方进度条可以拖动预览、**播放/暂停**试听。
- 常用设置：**循环播放** 开、**镜像** 开（前置摄像头默认镜像，和真机同向更自然）、
  **素材覆盖真机** 开（= 完全用素材，不混摄像头）。

### ② 调画面（素材页 / 直播页）
- **素材占比** 滑块：100% = 纯素材；70% = 素材叠在真机画面上（需关掉"素材覆盖真机"）。
- **旋转** 0°/180°：素材是横屏还是倒着，一眼能看出来。
- **播放速度** 0.75 / 1.0 / 1.25 / 1.5 / 2.0。
- **声音替换**：开 = 用素材原声顶掉麦克风；关 = 保留麦克风。

### ③ 开直播（直播页）
- 点 **开始直播**（变红 = 已接管），再进 TikTok 的开播页。
- 此时 TikTok 预览里已经是素材画面（不是你的摄像头）。
- 结束：**结束直播** → 弹确认 → **立即结束**；立刻切回真机画面。

### ④ 想更像"真的"（增强页 / 高级页）
- 全部默认关。建议只开 2~3 项，别贪：
  - **轻微抖动** + **光线漂移**：最自然，优先开；
  - **随机虚焦**：偶尔轻微失焦，像手持自动对焦；
  - **去重扰动 / 帧抖动**：平台做重复内容比对时才需要，画质会略微变差；
  - **镜头脏点**：锦上添花；
  - **音频噪声**：让素材音轨带上设备底噪。
- **高级页 → 扰动强度**：0.55 是默认；开"真实感"时整体再乘 0.45，所以拉到 1.0 也不会崩画面。
- **音画延迟目标**：0~200ms，默认 40。口型对不上就 ±10ms 微调。
- **复制诊断**：一键把全部参数、FPS、素材位置、采集格式拷到剪贴板，排障时先发这个。

### ⑤ 推荐的一套"开播参数"
```
素材占比 100% · 素材覆盖真机 开 · 镜像 开 · 旋转 0° · 速度 1.0 · 循环 开
声音替换 开 · 音画延迟 40ms
真实感 开 · 轻微抖动 开 · 光线漂移 开
扰动强度 0.5 · 其余增强全关
```

---

## 第 3 步：验证是否真的替换了

1. 面板点 **开始直播** 后，用另一台手机看你的直播间 —— 画面应是素材，不是真人。
2. 面板「高级 → 复制诊断」里 `renderFPS` 应该在 25~31 之间、`frames` 持续增长。
3. `capturePixelFormat` 若是 `875704422`（=420v）或 `1111970369`（=BGRA）都正常。

---

## 排查

| 现象 | 处理 |
|---|---|
| TikTok 启动闪退 | 用 Console/`idevicesyslog` 看 `[xixi]`；先把 `xixi.v136.debugLog` 设 YES 重签；仍崩就换砸壳版本 |
| 面板出现但画面没换 | 没点"开始直播"，或没选素材；或该版本采集走自研管线（此时不崩，只是不替换） |
| 声音还是麦克风 | "声音替换"没开；或素材本身无音轨（诊断里 `audioSourceReady: 0`） |
| 画面上下颠倒/左右反 | 翻转"旋转 0/180"、"镜像"组合试一次 |
| 卡顿掉帧 | 关"随机虚焦""去重扰动"；素材降到 1080p |
| 口型不同步 | 高级页音画延迟 ±10ms 微调 |

> 风险提示：注入只改运行时的采集输出，不改 TikTok 数据；直播内容与设备行为不一致
> 属于平台风控范畴，素材重复/异常推流会被判定违规，账号后果自负。
