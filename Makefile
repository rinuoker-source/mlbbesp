TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = MobileLegends

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MLBBESP

# main.mm + Dear ImGui core + Metal backend (drop imgui sources into ./imgui, see README)
MLBBESP_FILES = main.xm \
	imgui/imgui.cpp \
	imgui/imgui_draw.cpp \
	imgui/imgui_tables.cpp \
	imgui/imgui_widgets.cpp \
	imgui/backends/imgui_impl_metal.mm

MLBBESP_CFLAGS  = -fobjc-arc -Iimgui -Iimgui/backends -Wno-deprecated-declarations -Wno-unused-function
MLBBESP_CCFLAGS = -std=c++17
MLBBESP_FRAMEWORKS = UIKit Foundation QuartzCore CoreGraphics Metal MetalKit AdSupport Security
MLBBESP_EXTRA_FRAMEWORKS = CydiaSubstrate

include $(THEOS)/makefiles/tweak.mk
