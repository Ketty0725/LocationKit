#!/bin/sh
set -eu
: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}"

cd "$APELIN_PROJECT_ROOT"

stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
trap 'rm -rf -- "${stage:?}"' EXIT

dylib_dir="$stage$APELIN_PREFIX/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$dylib_dir"

build_id_def="-DAPELIN_BUILD_ID=\"$APELIN_BUILD_ID\""

if [ "$APELIN_BOOTSTRAP" = "rootless" ]; then
    clang -arch arm64  -fobjc-arc -fmodules -dynamiclib -fvisibility=hidden -I. -framework Foundation -framework CoreLocation "$build_id_def" -o "$stage/LocationKit.arm64.dylib"  Tweak.m
    clang -arch arm64e -fobjc-arc -fmodules -dynamiclib -fvisibility=hidden -I. -framework Foundation -framework CoreLocation "$build_id_def" -o "$stage/LocationKit.arm64e.dylib" Tweak.m
    lipo -create "$stage/LocationKit.arm64.dylib" "$stage/LocationKit.arm64e.dylib" -output "$dylib_dir/LocationKit.dylib"
    rm -f "$stage/LocationKit.arm64.dylib" "$stage/LocationKit.arm64e.dylib"
else
    clang -arch arm64e -fobjc-arc -fmodules -dynamiclib -fvisibility=hidden -I. -framework Foundation -framework CoreLocation "$build_id_def" -o "$dylib_dir/LocationKit.dylib" Tweak.m
fi

ldid -S "$dylib_dir/LocationKit.dylib"

cp LocationKit.plist "$dylib_dir/LocationKit.plist"

mkdir -p "$stage/DEBIAN"
cat > "$stage/DEBIAN/control" <<EOF
Package: com.ketty.locationkit
Name: LocationKit
Version: 1.0.0
Author: Ketty
Description: 系统定位服务一键开关 tweak
Section: Tweaks
Depends: mobilesubstrate
Architecture: $APELIN_ARCHITECTURE
EOF

dpkg-deb -b --root-owner-group "$stage" "$APELIN_PACKAGE_DIR/"
