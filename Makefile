TARGET := iphone:clang:latest:15.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

# 白名单 bundle id 必须显式传入（未定义时 LocationKit.h 也会 #error）。
ifneq ($(MAKECMDGOALS),clean)
ifeq ($(strip $(BUNDLE_ID)),)
$(error 请显式传入 BUNDLE_ID，例如：make BUNDLE_ID=com.yourcompany.yourapp FINALPACKAGE=1)
endif
endif

LIBRARY_NAME = LocationKit
LocationKit_FILES := Service/LocationKit.m
LocationKit_FRAMEWORKS := Foundation CoreLocation
LocationKit_CFLAGS := -fobjc-arc -I Service -DLK_BOUND_BUNDLE_ID=\"$(BUNDLE_ID)\"
LocationKit_CFLAGS += -fvisibility=hidden -fmodules

include $(THEOS_MAKE_PATH)/library.mk

# 构建完成后在 dist/ 生成 dylib 与注入 SpringBoard 用的 filter plist。
after-all::
	@mkdir -p dist
	@DYLIB_NAME="$(BUNDLE_ID).LocationKit.dylib"; \
	PLIST_NAME="$(BUNDLE_ID).LocationKit.plist"; \
	printf '%s\n' \
		'<?xml version="1.0" encoding="UTF-8"?>' \
		'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
		'<plist version="1.0">' \
		'<dict>' \
		'	<key>Executable</key>' \
		"	<string>$$DYLIB_NAME</string>" \
		'	<key>Filter</key>' \
		'	<dict>' \
		'		<key>Bundles</key>' \
		'		<array>' \
		'			<string>com.apple.springboard</string>' \
		'		</array>' \
		'	</dict>' \
		'</dict>' \
		'</plist>' > "dist/$$PLIST_NAME"; \
	cp $(THEOS_OBJ_DIR)/LocationKit.dylib "dist/$$DYLIB_NAME"; \
	ldid -S "dist/$$DYLIB_NAME"; \
	echo "完成：dist/$$DYLIB_NAME 与 dist/$$PLIST_NAME"
