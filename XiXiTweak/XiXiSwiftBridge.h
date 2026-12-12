//
//  XiXiSwiftBridge.h
//  xixi
//
//  Swift / ObjC 混编桥接头。
//
//  说明：注入到 TikTok 的 dylib 默认**不引入 Swift 运行时**——TikTok 主程序不一定
//  带 libswiftCore，硬链 Swift 的 dylib 在部分版本上会 dyld 失败直接闪退。
//  所以引擎与面板全部用 ObjC/ObjC++ 实现。
//
//  如果确实要保留原 SwiftUI 面板（例如做内部演示包），把本文件加进
//  XiXiTweak-Bridging-Header.h，然后：
//    1. Makefile 里加 `xixi_SWIFT_FILES = Src/XiXiPanel.swift`；
//    2. xixi_LDFLAGS += -L$(THEOS)/toolchain/... -lswiftCore（或让 Theos 自动带）；
//    3. 注入前用 `otool -L` 确认需要的是 /usr/lib/swift/libswiftCore.dylib，
//       且目标 TikTok 的 Info.plist 里没有禁用 Swift 库（一般都有，但版本差异大）；
//    4. 真机验证：dyld 报 "Library not loaded: @rpath/libswiftCore.dylib" 就放弃 Swift 方案。
//
//  下面是给 Swift 侧使用的接口声明（ObjC 类在 Swift 里可直接可见）。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

#import "OLSettings.h"
#import "OLMaterialProcessor.h"
#import "OLMaterialAudioSource.h"

// Swift 侧示例（伪代码，仅供对照，不参与编译）：
//
//   import SwiftUI
//   struct Panel: View {
//       @State private var ratio: Float = OLSettings.shared().materialRatio
//       var body: some View {
//           VStack {
//               Text("素材占比 \(Int(ratio * 100))%")
//               Slider(value: Binding(
//                   get: { Double(ratio) },
//                   set: { ratio = Float($0); OLSettings.shared().materialRatio = ratio
//                          OLMaterialProcessor.shared().applySettingsChange() }
//               ), in: 0...1)
//           }
//       }
//   }
