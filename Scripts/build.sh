#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUILD="$ROOT/.build"
DEST="${1:-$ROOT/dist}"
mkdir -p "$BUILD/dependencies" "$BUILD/cache" "$DEST"
DEST=$(cd "$DEST" && pwd)
export MACOSX_DEPLOYMENT_TARGET=14.0
export CLANG_MODULE_CACHE_PATH="$BUILD/cache"
fetch() {
  local name="$1" url="$2" hash="$3"
  if [ ! -f "$BUILD/dependencies/$name" ]; then curl --fail --location "$url" -o "$BUILD/dependencies/$name"; fi
  printf '%s  %s\n' "$hash" "$BUILD/dependencies/$name" | shasum -a 256 -c -
}
fetch smartmontools-7.5.tar.gz https://github.com/smartmontools/smartmontools/releases/download/RELEASE_7_5/smartmontools-7.5.tar.gz 690b83ca331378da9ea0d9d61008c4b22dde391387b9bbad7f29387f2595f76e
fetch libusb-1.0.30.tar.bz2 https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2 fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
if [ ! -f "$BUILD/dependencies/libusb-1.0.30/libusb/.libs/libusb-1.0.0.dylib" ]; then
  tar -xjf "$BUILD/dependencies/libusb-1.0.30.tar.bz2" -C "$BUILD/dependencies"
  (cd "$BUILD/dependencies/libusb-1.0.30"
   env lt_cv_sys_max_cmd_len=262144 ac_cv_func_pipe2=no ./configure --disable-static --enable-shared --disable-tests-build CC=clang CFLAGS='-O2 -arch arm64 -mmacosx-version-min=14.0'
   make -j6)
fi
LIBUSB="$BUILD/dependencies/libusb-1.0.30"
# Configure runs test executables before installation; give this build's dylib
# an existing install name, then replace it with @loader_path in the payload.
install_name_tool -id @rpath/libusb-1.0.0.dylib "$LIBUSB/libusb/.libs/libusb-1.0.0.dylib"
codesign --force --sign - --timestamp=none "$LIBUSB/libusb/.libs/libusb-1.0.0.dylib"
SMART="$BUILD/dependencies/smartmontools-7.5"
BACKEND_HASH=$(cat "$ROOT/Backend/siliconsmart_plextor.h" "$ROOT/Backend/siliconsmart_usb.h" "$ROOT/Backend/silicon_usb_capture.mm" "$ROOT/Scripts/patch-backend.py" "$ROOT/Scripts/build.sh" | shasum -a 256 | awk '{print $1}')
if [ ! -x "$SMART/smartctl" ] || [ "$(cat "$BUILD/backend-key" 2>/dev/null || true)" != "$BACKEND_HASH" ]; then
tar -xzf "$BUILD/dependencies/smartmontools-7.5.tar.gz" -C "$BUILD/dependencies"
python3 "$ROOT/Scripts/patch-backend.py" "$SMART"
(cd "$SMART"
 clang++ -O2 -arch arm64 -mmacosx-version-min=14.0 -fobjc-arc -fblocks -I"$LIBUSB/libusb" -c silicon_usb_capture.mm -o silicon_usb_capture.o
 ./configure CXX=clang++ CXXFLAGS="-O2 -arch arm64 -mmacosx-version-min=14.0 -I$LIBUSB/libusb" LDFLAGS="-arch arm64 -L$LIBUSB/libusb/.libs -Wl,-rpath,$LIBUSB/libusb/.libs -Wl,-headerpad_max_install_names" LIBS='-lusb-1.0 silicon_usb_capture.o -framework Foundation -framework IOUSBHost -framework IOKit'
 make -j6 smartctl)
printf '%s\n' "$BACKEND_HASH" > "$BUILD/backend-key"
fi
STAGE="$BUILD/payload"
if [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
APP="$STAGE/Applications/SiliconSMART.app"
SUPPORT="$STAGE/Library/Application Support/SiliconSMART"
HELPERS="$STAGE/Library/PrivilegedHelperTools"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Sources" "$SUPPORT" "$HELPERS"
clang -O2 -arch arm64 -mmacosx-version-min=14.0 -c "$ROOT/Sources/AuthorizationBridge.c" -o "$BUILD/AuthorizationBridge.o"
swiftc -module-cache-path "$BUILD/cache" -O -parse-as-library -target arm64-apple-macos14.0 -import-objc-header "$ROOT/Sources/AuthorizationBridge.h" "$ROOT/Sources/Core.swift" "$ROOT/Sources/App.swift" "$BUILD/AuthorizationBridge.o" -o "$APP/Contents/MacOS/SiliconSMART" -framework SwiftUI -framework AppKit -framework IOKit -framework CryptoKit -framework Security
swiftc -module-cache-path "$BUILD/cache" -O -parse-as-library -target arm64-apple-macos14.0 "$ROOT/Sources/Core.swift" "$ROOT/Sources/Helper.swift" -o "$HELPERS/io.github.delitants.SiliconSMART" -framework IOKit -framework CryptoKit
cp "$SMART/smartctl" "$SUPPORT/smartctl"
cp "$LIBUSB/libusb/.libs/libusb-1.0.0.dylib" "$SUPPORT/libusb-1.0.0.dylib"
install_name_tool -id @loader_path/libusb-1.0.0.dylib "$SUPPORT/libusb-1.0.0.dylib"
OLD_LIB=$(otool -L "$SUPPORT/smartctl" | awk '/libusb-1.0/{print $1}')
install_name_tool -change "$OLD_LIB" @loader_path/libusb-1.0.0.dylib "$SUPPORT/smartctl"
install_name_tool -delete_rpath "$LIBUSB/libusb/.libs" "$SUPPORT/smartctl"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
cp "$ROOT/NOTICE" "$APP/Contents/Resources/NOTICE"
cp "$BUILD/dependencies/smartmontools-7.5.tar.gz" "$BUILD/dependencies/libusb-1.0.30.tar.bz2" "$APP/Contents/Resources/Sources/"
cp "$ROOT/Backend/siliconsmart_plextor.h" "$ROOT/Backend/siliconsmart_usb.h" "$ROOT/Backend/silicon_usb_capture.mm" "$ROOT/Scripts/patch-backend.py" "$ROOT/Scripts/build.sh" "$APP/Contents/Resources/Sources/"
cp "$LIBUSB/COPYING" "$APP/Contents/Resources/LIBUSB-LICENSE"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
chmod -R go-w "$STAGE"
for executable in "$SUPPORT/libusb-1.0.0.dylib" "$SUPPORT/smartctl" "$HELPERS/io.github.delitants.SiliconSMART"; do
  codesign --force --sign - --timestamp=none "$executable"
  test "$(lipo -archs "$executable")" = arm64
done
codesign --force --sign - --timestamp=none "$APP"
test "$(lipo -archs "$APP/Contents/MacOS/SiliconSMART")" = arm64
pkgbuild --root "$STAGE" --ownership recommended --identifier io.github.delitants.SiliconSMART --version 0.1.10 --install-location / "$BUILD/SiliconSMART-component.pkg"
productbuild --distribution "$ROOT/Resources/Distribution.xml" --resources "$ROOT/Resources" --package-path "$BUILD" "$DEST/SiliconSMART-0.1.10-arm64-unsigned.pkg"
(cd "$DEST"; shasum -a 256 SiliconSMART-0.1.10-arm64-unsigned.pkg > SiliconSMART-0.1.10-SHA256SUMS.txt)
printf 'Created %s\n' "$DEST/SiliconSMART-0.1.10-arm64-unsigned.pkg"
