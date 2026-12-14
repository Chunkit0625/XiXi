# ============================================================
#  XiXi v136 -> xixi.dylib  (Theos tweak 工程)
#  产物: .theos/obj/xixi.dylib  (纯 ObjC 运行时，不依赖 CydiaSubstrate)
#
#  构建:
#    THEOS=~/theos make clean all
#    THEOS=~/theos make package
#
#  说明:
#    - 全程 method_exchangeImplementations / class_replaceMethod 自实现 swizzle，
#      不使用 %hook / MSHookFunction，因此 dylib 没有 substrate 依赖，
#      全能签注入到无越狱设备也能直接加载。
#    - 安装名 = xixi（产品名）。想更隐蔽就把 TWEAK_NAME 改成随机短名（如 mlnx），
#      同时改掉下面 LDFLAGS 与文档里的 dylib 名即可，功能不受影响。
# ============================================================

export TARGET = iphone:clang:latest:15.0
export ARCHS = arm64 arm64e
export DEBUG = 0
export FINALPACKAGE = 1
export ADDITIONAL_OBJCFLAGS = -fobjc-arc

TWEAK_NAME = xixi

xixi_FILES = Tweak.xm \
	Src/OLCommon.m \
	Src/OLSettings.m \
	Src/OLMaterialProcessor.m \
	Src/OLMaterialAudioSource.m \
	Src/OLStreamLoader.m \
	Src/OLCaptureBridge.m \
	Src/OLAudioUnitHook.m \
	Src/OLPreviewOverlay.m \
	Src/OLOverlayWindow.m \
	Src/OLPanelViewController.m \
	Src/OLBootstrap.m

xixi_CFLAGS = -fobjc-arc -I$(THEOS_PROJECT_DIR)/Src -DOL_RELEASE=1 -Wno-unused-function -Wno-deprecated-declarations
xixi_FRAMEWORKS = Foundation UIKit AVFoundation CoreMedia CoreVideo CoreImage QuartzCore CoreGraphics \
	PhotosUI UniformTypeIdentifiers AudioToolbox
xixi_PRIVATE_FRAMEWORKS =

# 关键：不要链接 substrate。现代 Theos 用下面这行；老版本见 README 的手工 strip 说明。
xixi_USE_SUBSTRATE = 0

# 注入用的 install_name（Esign 会把 dylib 放进 .app/Frameworks/）
xixi_LDFLAGS = -Wl,-install_name,@executable_path/Frameworks/xixi.dylib

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
