TARGET := iphone:clang:latest:15.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = LocationKit
LocationKit_FILES := Service/LocationKit.m
LocationKit_FRAMEWORKS := Foundation CoreLocation
LocationKit_CFLAGS := -fobjc-arc -I Service -DLK_BOUND_BUNDLE_ID=\"$(BUNDLE_ID)\"
LocationKit_CFLAGS += -fvisibility=hidden -fmodules

include $(THEOS_MAKE_PATH)/library.mk

after-install::
	@mkdir -p dist
	@DYLIB_NAME="$(BUNDLE_ID).LocationKit.dylib"; \
	PLIST_NAME="$(BUNDLE_ID).LocationKit.plist"; \
	cat > dist/$$PLIST_NAME <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Executable</key>
<string>$$DYLIB_NAME</string>
	<key>Filter</key>
	<dict>
		<key>Bundles</key>
		<array>
			<string>com.apple.springboard</string>
		</array>
	</dict>
</dict>
</plist>
EOF
	@cp $(THEOS_OBJ_DIR)/libLocationKit.dylib dist/$$DYLIB_NAME
	@ldid -S dist/$$DYLIB_NAME
	@echo "完成：dist/$$DYLIB_NAME 与 dist/$$PLIST_NAME"
