#!/usr/bin/env bash
# Builds UFlow.app with only the Command Line Tools (no Xcode) and signs it
# ad hoc, for running on the Mac it was built on.
#
#   ./scripts/build-local.sh            -> build/local/UFlow.app
#   ./scripts/build-local.sh --install  -> also replaces /Applications/UFlow.app and opens it
#
# Needs: xcode-select --install (Swift 6 / macOS 26 SDK or later).
#
# An ad-hoc signature is tied to this exact build, so macOS asks again for
# Microphone, Accessibility and Input Monitoring after each install. Releases
# for other people still come from scripts/make-dmg.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="$ROOT/build/local"
APP="$OUT/UFlow.app"
VENDOR="YouFlow/Vendor"
WHISPER="$VENDOR/whisper.xcframework/macos-arm64_x86_64"
LLAMA="$VENDOR/llama.xcframework/macos-arm64_x86_64"

[ "$(uname -m)" = arm64 ] || { echo "UFlow needs Apple Silicon."; exit 1; }
command -v swiftc >/dev/null || { echo "Install the Command Line Tools first: xcode-select --install"; exit 1; }

rm -rf "$OUT" && mkdir -p "$OUT/obj"

echo "==> Compiling"
clang -c -O2 -arch arm64 -mmacosx-version-min=14.0 -F "$LLAMA" \
      YouFlow/Sources/LlamaBridge.c -o "$OUT/obj/LlamaBridge.o"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -module-name UFlow -parse-as-library \
       -import-objc-header YouFlow/Sources/LlamaBridge.h -F "$WHISPER" -F "$LLAMA" \
       YouFlow/Sources/*.swift "$OUT/obj/LlamaBridge.o" \
       -framework whisper -framework llama \
       -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
       -o "$OUT/UFlow" 2>&1 | grep -E "error:" || true
[ -x "$OUT/UFlow" ] || { echo "Build failed"; exit 1; }

echo "==> Assembling"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
mv "$OUT/UFlow" "$APP/Contents/MacOS/UFlow"
sed -e 's/$(EXECUTABLE_NAME)/UFlow/' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.youflow.dictation/' \
    -e 's/$(PRODUCT_NAME)/UFlow/' \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/14.0/' \
    YouFlow/Sources/Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp YouFlow/Resources/* "$APP/Contents/Resources/"
for fw in whisper llama; do
    src="$VENDOR/$fw.xcframework/macos-arm64_x86_64/$fw.framework"
    cp -R "$src" "$APP/Contents/Frameworks/"
    rm -rf "$APP/Contents/Frameworks/$fw.framework/"{Headers,Modules,Versions/A/Headers,Versions/A/Modules}
    codesign --force --sign - --timestamp=none "$APP/Contents/Frameworks/$fw.framework"
done

echo "==> Signing (ad hoc)"
codesign --force --sign - --options runtime --timestamp=none \
         --entitlements YouFlow/Sources/YouFlow.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "==> Built $APP ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"))"

[ "${1:-}" = "--install" ] || exit 0

echo "==> Installing to /Applications"
pkill -f /Applications/UFlow.app/Contents/MacOS/UFlow 2>/dev/null && sleep 1 || true
rm -rf /Applications/UFlow.app
cp -R "$APP" /Applications/UFlow.app
# The old grants belong to the previous signature and no longer apply; clear
# them so macOS asks again instead of showing a switch that does nothing.
for service in Microphone Accessibility ListenEvent PostEvent SpeechRecognition; do
    tccutil reset "$service" com.youflow.dictation >/dev/null 2>&1 || true
done
open /Applications/UFlow.app
echo "==> Opened. Allow Microphone, then turn UFlow on in Privacy & Security → Accessibility and Input Monitoring."
