# 公开 IPA 源速查（砸壳包从哪来）

**先说结论**：没有一个"官方、稳定、公开"的脱壳 IPA 源。存在的只有四类：
第三方商店站、代码托管/索引仓、网盘与论坛、以及自己 dump。
所有站点的域名都在不停换，所以下面给的是**渠道类型 + 可复用的搜索式**，而不是保证长期有效的死链。

---

## A. 国际第三方商店（有直链 IPA 的才有用）

| 站点类型 | 名字（域名常换，搜名字比记域名可靠） | 说明 |
|---|---|---|
| 老牌第三方商店 | iPhoneCake、AppCake | 有大量已破解/脱壳 IPA，部分需装描述文件 |
| 助手类商店 | Panda Helper、TweakBox、iOSNinja、Ignition、iOSEmus | 多数给"直接安装"，只有提供 `.ipa` 下载的才适合我们注入 |
| 论坛/存档 | iOSGods 论坛、Reddit `r/sideloaded` | 帖子附件里常见脱壳包，需注册 |

判断标准：**能拿到 `.ipa` 文件本身**才算可用；只能"点一下直接装到手机"的，拿不到包，注入不了。

## B. GitHub / 代码托管索引

搜索式（直接点开就能用）：

- https://github.com/search?q=ipa+decrypted&type=repositories
- https://github.com/search?q=ipa+archive&type=repositories
- https://github.com/topics/ipa
- https://github.com/search?q=TikTok+ipa&type=repositories

常见仓库形态：`awesome-ipa`、`ipa-archive`、`decrypted-apps`、按 App 名分的 release 附件。
优点：可追溯、能看提交历史；缺点：热门 App 常因 DMCA 被删，需要换关键词再搜。

## C. Internet Archive（旧版本存档）

- https://archive.org/search?query=tiktok+ipa
- https://archive.org/search?query=ios+ipa+collection

注意：archive.org 上大多是 **App Store 原始加密包**（`cryptid=1`），只能当"旧版本样本"，
不能直接注入。下载后一定先跑验收脚本。

## D. 国内渠道（国内抖音的脱壳包主要在这里）

网盘搜索式：

```
抖音 脱壳 ipa 网盘
抖音 ipa 已解密 夸克
抖音 ipa 砸壳 百度网盘
抖音 越狱版 ipa
```

论坛/社群：
- 威锋论坛 iOS 区、爱思论坛、机锋；
- Telegram 频道搜 `IPA 资源`、`砸壳`、`iOS 越狱`；
- QQ 群搜 `IPA 资源共享`。

国内包的典型命名：`抖音_30.x.x_脱壳.ipa`、`Aweme_dump.ipa`、`抖音_越狱版.ipa`。

## E. TrollStore 生态（`.tipa`）

TrollStore 的 `.tipa` 本质是 `ipa + 权限描述`，解压后就是标准 `Payload/*.app`，
可以按普通 IPA 处理（解压 → 注入 dylib → 重新压回 `.ipa` → 用工具签名）。
TrollStore 相关 repo 常在 GitHub 上放出 `.tipa` 合集，搜索：

- https://github.com/search?q=tipa&type=repositories

## F. 自己 dump（唯一"干净"的路径）

| 设备条件 | 工具 | 一条命令 |
|---|---|---|
| 越狱（checkra1n / palera1n / unc0ver） | frida-ios-dump | `dump.py -o Aweme.ipa com.ss.iphone.ugc.Aweme` |
| 越狱 | bagbak | `bagbak com.ss.iphone.ugc.Aweme` |
| TrollStore | 各 dump 工具（TrollFools 等） | 图形界面导出 |

自己 dump 的包 `cryptid` 必为 0，且不会有任何人往里加料。

---

## 下载后验收（必跑）

```powershell
python tools/check_decrypted.py 抖音.ipa
```

| 输出 | 含义 | 处理 |
|---|---|---|
| `cryptid=1` | 还是 App Store 加密包 | 换包，签了也白签 |
| `cryptid=0` + 无 dylib | 干净脱壳包 | 可以注入 |
| `cryptid=0` + 多个 dylib | 被人加过补丁/后门 | 优先换包；必须用时先看 dylib 名字 |
| `BundleID` 不是 `com.ss.iphone.ugc.Aweme` / `com.zhiliaoapp.musically` | 被改包 | 换包 |

## 安全清单

1. 站点要求装"描述文件/证书"才能下载 → 只在一台备用机上做，下完立刻删描述文件。
2. 只下 `.ipa`，不下"已签名安装包"——那是绑别人证书的，7 天掉签还会被远程注销。
3. 包内 `Frameworks/` 里出现 `xxxHook.dylib`、`libInject.dylib`、`Substrate*.dylib` → 换包。
4. 首次安装先**不注入**跑一遍：能登录、能开播，再注入。
5. 包体大小横向对比两三个来源，明显偏小/偏大的直接丢。
6. 固定版本后立刻备份 IPA，别让它被新版本覆盖。
