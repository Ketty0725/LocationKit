#!/bin/sh
set -eu

# 用法: ./build.sh <白名单 bundle id> [架构]
# 示例: ./build.sh com.yourcompany.yourapp
BUNDLE_ID="${1:-}"
if [ -z "$BUNDLE_ID" ]; then
    echo "用法: $0 <白名单 bundle id> [架构]" >&2
    echo "示例: $0 com.yourcompany.yourapp" >&2
    exit 1
fi

ARCH="${2:-arm64e}"
IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"
OUT_DIR="dist"

mkdir -p "$OUT_DIR"

echo "编译 LocationKit.dylib（架构=$ARCH，白名单=$BUNDLE_ID）"

xcrun --sdk iphoneos clang \
    -arch "$ARCH" \
    -miphoneos-version-min="$IPHONEOS_DEPLOYMENT_TARGET" \
    -fobjc-arc \
    -fmodules \
    -dynamiclib \
    -fvisibility=hidden \
    -I Service \
    "-DLK_BOUND_BUNDLE_ID=\"$BUNDLE_ID\"" \
    -framework Foundation \
    -framework CoreLocation \
    -o "$OUT_DIR/LocationKit.dylib" \
    Service/LocationKit.m

echo "签名 LocationKit.dylib"
ldid -S "$OUT_DIR/LocationKit.dylib"

cat > "$OUT_DIR/LocationKit.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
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

echo "完成：$OUT_DIR/LocationKit.dylib 与 $OUT_DIR/LocationKit.plist"
