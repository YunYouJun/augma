#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-run}"
PACKAGE_ARCH="${2:-}"
case "$MODE" in
  run|--debug|--logs|--telemetry|--verify|--build|--package) ;;
  *) echo "usage: $0 [run|--debug|--logs|--telemetry|--verify|--build|--package [arm64|x86_64]]" >&2; exit 2 ;;
esac
if [[ $# -gt 2 || ( "$MODE" != "--package" && -n "$PACKAGE_ARCH" ) ]]; then
  echo "Only --package accepts an architecture argument" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE_DIR="$ROOT_DIR/apps/mac"
# A release contains two independent archives. Each child stages its app in a
# temporary directory, leaving the local app and its signing identity intact.
if [[ "$MODE" == "--package" && -z "$PACKAGE_ARCH" ]]; then
  for arch in arm64 x86_64; do
    bash "$ROOT_DIR/script/build_and_run.sh" --package "$arch"
  done
  rm -f "$PACKAGE_DIR/dist/Augma-macOS.zip" "$PACKAGE_DIR/dist/Augma-macOS.zip.sha256"
  exit 0
fi
BUILD_ARCH="${PACKAGE_ARCH:-${AUGMA_BUILD_ARCH:-arm64}}"
case "$BUILD_ARCH" in arm64|x86_64) ;; *) echo "Invalid build architecture: $BUILD_ARCH" >&2; exit 2 ;; esac

APP_NAME="AugmaDesktopDemo"
EXECUTABLE_NAME="${AUGMA_EXECUTABLE_NAME:-$APP_NAME}"
if [[ -z "$EXECUTABLE_NAME" || "$EXECUTABLE_NAME" == "." || "$EXECUTABLE_NAME" == ".." || "$EXECUTABLE_NAME" == *[!A-Za-z0-9._-]* ]]; then
  echo "Invalid executable name" >&2
  exit 2
fi
BUNDLE_ID="${AUGMA_BUNDLE_ID:-fun.yunle.augma}"
DISPLAY_NAME="${AUGMA_APP_DISPLAY_NAME:-Augma}"
BUILD_CONFIGURATION="${AUGMA_BUILD_CONFIGURATION:-debug}"
case "$BUILD_CONFIGURATION" in debug|release) ;; *) echo "Invalid build configuration" >&2; exit 2 ;; esac
MIN_SYSTEM_VERSION="26.0"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/augma-build.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
DEFAULT_APP_BUNDLE="$PACKAGE_DIR/dist/Augma.app"
if [[ "$MODE" == "--package" ]]; then DEFAULT_APP_BUNDLE="$WORK_DIR/Augma.app"; fi
APP_BUNDLE="${AUGMA_APP_BUNDLE:-$DEFAULT_APP_BUNDLE}"
ARCHIVE="$PACKAGE_DIR/dist/Augma-macOS-$BUILD_ARCH.zip"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_BINARY="$APP_CONTENTS/MacOS/$EXECUTABLE_NAME"
VERSION="$(node -p "require('$ROOT_DIR/package.json').version")"
# An installed Xcode can require license acceptance; Command Line Tools can
# build this SwiftPM demo without modifying the user's Xcode installation.
if [[ -z "${DEVELOPER_DIR:-}" ]] && ! /usr/bin/xcodebuild -version >/dev/null 2>&1; then
  export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
# SwiftPM hands the SDK to the clang linker as --sysroot, from which clang can't read
# the SDK version, so the binary records its deployment target as the SDK and macOS 26
# runs it with the pre-26 look instead of Liquid Glass. -isysroot records the real SDK.
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --sdk macosx --show-sdk-path)")

# Local builds default to arm64; distribution builds always use Release.
if [[ "$MODE" == "--package" ]]; then BUILD_CONFIGURATION=release; fi
BUILD_FLAGS=(--package-path "$PACKAGE_DIR" -c "$BUILD_CONFIGURATION" --arch "$BUILD_ARCH" "${SDK_FLAGS[@]}")
app_pids() {
  while read -r pid command; do
    if [[ "$command" == "$APP_BINARY" ]]; then printf '%s\n' "$pid"; fi
  done < <(ps -axo pid=,comm=)
}
if [[ "$MODE" != "--package" && "$MODE" != "--build" ]]; then
  while read -r pid; do
    if [[ -n "$pid" ]]; then kill -TERM "$pid"; fi
  done < <(app_pids)
  # Give the app time to flush native notes/drafts before replacing its bundle.
  for attempt in {1..50}; do
    [[ -n "$(app_pids)" ]] || break
    sleep 0.1
  done
  if [[ -n "$(app_pids)" ]]; then
    echo "Augma is still running. Resolve any unsaved-data prompt before rebuilding." >&2
    exit 1
  fi
fi
# Internal modules are native. Web browsing loads user-requested URLs at runtime.
swift build "${BUILD_FLAGS[@]}" --product "$APP_NAME"
BUILD_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_CONTENTS/MacOS" "$APP_CONTENTS/Resources"
cp "$BUILD_DIR/$APP_NAME" "$APP_BINARY"
# String tables live outside the SwiftPM target so SwiftUI finds them in the main bundle.
cp -R "$PACKAGE_DIR/Localization/." "$APP_CONTENTS/Resources/"
if [[ -f "$PACKAGE_DIR/docs/ax-contract.json" ]]; then
  cp "$PACKAGE_DIR/docs/ax-contract.json" "$APP_CONTENTS/Resources/ax-contract.json"
fi
mkdir -p "$APP_CONTENTS/Resources/LinkCatalog"
cp -R "$ROOT_DIR/plugins/breathing-orbit/BreathingOrbit.augmaplugin" "$APP_CONTENTS/Resources/LinkCatalog/"
chmod +x "$APP_BINARY"
# Compile the media-session bridge for the same architectures as the app.
NOW_PLAYING_DIR="$APP_CONTENTS/Resources/NowPlaying"
mkdir -p "$NOW_PLAYING_DIR"
NOW_PLAYING_ARCHS=(-arch "$BUILD_ARCH")
xcrun clang -dynamiclib -fobjc-arc -fblocks -framework Foundation \
  -mmacosx-version-min="$MIN_SYSTEM_VERSION" "${NOW_PLAYING_ARCHS[@]}" \
  "$PACKAGE_DIR/Support/NowPlaying/ReadNowPlaying.m" -o "$NOW_PLAYING_DIR/ReadNowPlaying.dylib"
cp "$PACKAGE_DIR/Support/NowPlaying/read-now-playing.pl" "$NOW_PLAYING_DIR/"
codesign --force --sign - "$NOW_PLAYING_DIR/ReadNowPlaying.dylib"
# Validate the pinned artwork before building either icon format.
node "$ROOT_DIR/scripts/sync-app-icon.mjs" --check
ICONSET="$WORK_DIR/AppIcon.iconset"
swift "$ROOT_DIR/script/create_app_icon.swift" "$ROOT_DIR/assets/brand/augma-app-icon.svg" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP_CONTENTS/Resources/AppIcon.icns"
# macOS 26 reads the layered Icon Composer icon (default, dark, clear, tinted)
# from Assets.car via CFBundleIconName; AppIcon.icns above stays the fallback.
# Compiling .icon files needs Xcode 26+, so older toolchains keep only the icns.
ACTOOL_MAJOR="$(xcrun actool --version 2>/dev/null | sed -n '/short-bundle-version/{n;s/.*<string>\([0-9]*\).*/\1/p;}')"
if [[ "${ACTOOL_MAJOR:-0}" -ge 26 ]]; then
  ICON_BUILD_DIR="$WORK_DIR/Augma.icon-build"
  mkdir -p "$ICON_BUILD_DIR"
  xcrun actool "$ROOT_DIR/assets/brand/Augma.icon" --compile "$ICON_BUILD_DIR" \
    --platform macosx --target-device mac --minimum-deployment-target "$MIN_SYSTEM_VERSION" \
    --app-icon Augma --output-partial-info-plist "$ICON_BUILD_DIR/partial.plist" \
    --errors --warnings --output-format human-readable-text >/dev/null
  cp "$ICON_BUILD_DIR/Assets.car" "$APP_CONTENTS/Resources/Assets.car"
  ICON_NAME_KEY='<key>CFBundleIconName</key><string>Augma</string>'
else
  echo "warning: actool ${ACTOOL_MAJOR:-unknown} cannot compile Augma.icon (needs Xcode 26+); using AppIcon.icns only" >&2
  ICON_NAME_KEY=''
fi
cat >"$APP_CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$EXECUTABLE_NAME</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string><string>ja</string></array>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  $ICON_NAME_KEY
  <key>LSMinimumSystemVersion</key><string>$MIN_SYSTEM_VERSION</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsArbitraryLoadsInWebContent</key><true/></dict>
  <key>NSCameraUsageDescription</key><string>用于在你主动开启摄像头时预览画面和拍照，照片仅在你选择保存后写入本机。</string>
  <key>NSCameraUseContinuityCameraDeviceType</key><true/>
  <key>NSLocationUsageDescription</key><string>在你点击“使用当前位置”时获取大致位置，以显示当地天气。</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>在你点击“使用当前位置”时获取大致位置，以显示当地天气。</string>
  <key>NSMicrophoneUsageDescription</key><string>用于识别你主动说出的 Augma 语音指令。</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>用于将你主动说出的指令转换为文字并操作演示界面。</string>
  <key>NSAppleEventsUsageDescription</key><string>用于将你主动发送的快速记录保存到 macOS 备忘录。</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>ITSAppUsesNonExemptEncryption</key><false/>
  <key>NSHumanReadableCopyright</key><string>Copyright © YunYouJun / YunLeFun. MIT License.</string>
</dict>
</plist>
PLIST

if [[ "$MODE" != "--package" ]]; then
  bash "$ROOT_DIR/script/sign_mac_dev.sh" "$APP_BUNDLE"
fi

open_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

case "$MODE" in
  --build) echo "Built $DISPLAY_NAME: $APP_BUNDLE" ;;
  run) open_app ;;
  --debug) lldb -- "$APP_BINARY" ;;
  --logs)
    open_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$EXECUTABLE_NAME\""
    ;;
  --telemetry)
    open_app
    /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
    ;;
  --verify)
    open_app
    pgrep -f "$APP_BINARY" >/dev/null
    swift "$ROOT_DIR/script/verify-mac-window.swift"
    echo "$APP_NAME launched: $APP_BUNDLE"
    ;;
  --package)
    RELEASE_SIGN_IDENTITY="${AUGMA_RELEASE_SIGN_IDENTITY:-}"
    REQUIRE_RELEASE_SIGNING="${AUGMA_REQUIRE_RELEASE_SIGNING:-0}"
    ENABLE_NOTARIZE="${AUGMA_NOTARIZE:-0}"
    ENTITLEMENTS_FILE="${AUGMA_RELEASE_ENTITLEMENTS:-$PACKAGE_DIR/Support/Augma.entitlements}"
    if [[ "$REQUIRE_RELEASE_SIGNING" == "1" && -z "$RELEASE_SIGN_IDENTITY" ]]; then
      echo "AUGMA_REQUIRE_RELEASE_SIGNING=1 requires AUGMA_RELEASE_SIGN_IDENTITY." >&2
      exit 1
    fi
    if [[ -n "$RELEASE_SIGN_IDENTITY" ]]; then
      if [[ ! -f "$ENTITLEMENTS_FILE" ]]; then
        echo "Missing entitlements file: $ENTITLEMENTS_FILE" >&2
        exit 1
      fi
      codesign --force --sign "$RELEASE_SIGN_IDENTITY" --timestamp "$NOW_PLAYING_DIR/ReadNowPlaying.dylib"
      codesign --force --sign "$RELEASE_SIGN_IDENTITY" --timestamp --options runtime \
        --entitlements "$ENTITLEMENTS_FILE" "$APP_BUNDLE"
      codesign --verify --deep --strict "$APP_BUNDLE"
      codesign -d --entitlements - --xml "$APP_BUNDLE" > "$WORK_DIR/entitlements.plist"
      plutil -lint "$WORK_DIR/entitlements.plist"
      python3 - "$WORK_DIR/entitlements.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    data = plistlib.load(f)
if data.get("com.apple.security.get-task-allow") is True:
    sys.exit("Refusing release artifact with com.apple.security.get-task-allow=true")
PY
      if [[ "$ENABLE_NOTARIZE" == "1" ]]; then
        NOTARY_AUTH_ARGS=()
        if [[ -n "${AUGMA_NOTARY_PROFILE:-}" ]]; then
          NOTARY_AUTH_ARGS=(--keychain-profile "$AUGMA_NOTARY_PROFILE")
        else
          for var in ASC_PRIVATE_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID; do
            if [[ -z "${!var:-}" ]]; then
              echo "Notarization requires AUGMA_NOTARY_PROFILE or ASC_PRIVATE_KEY_PATH, ASC_KEY_ID, and ASC_ISSUER_ID (missing $var)." >&2
              exit 1
            fi
          done
          if [[ ! -f "$ASC_PRIVATE_KEY_PATH" ]]; then
            echo "ASC private key not found: $ASC_PRIVATE_KEY_PATH" >&2
            exit 1
          fi
          NOTARY_AUTH_ARGS=(--key "$ASC_PRIVATE_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
        fi
        ditto -c -k --keepParent "$APP_BUNDLE" "$WORK_DIR/notary-submit.zip"
        xcrun notarytool submit "$WORK_DIR/notary-submit.zip" "${NOTARY_AUTH_ARGS[@]}" \
          --wait --timeout 30m --output-format json > "$WORK_DIR/notary.json"
        if ! python3 - "$WORK_DIR/notary.json" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    payload = json.load(f)
status = payload.get("status")
submission_id = payload.get("id", "")
if status != "Accepted":
    print(f"Notarization failed (status={status!r}, id={submission_id!r})", file=sys.stderr)
    sys.exit(1)
PY
        then
          SUBMISSION_ID="$(python3 - "$WORK_DIR/notary.json" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    print(json.load(f).get("id", ""))
PY
)"
          if [[ -n "$SUBMISSION_ID" ]]; then
            xcrun notarytool log "$SUBMISSION_ID" "${NOTARY_AUTH_ARGS[@]}" >&2 || true
          fi
          exit 1
        fi
        xcrun stapler staple "$APP_BUNDLE"
        xcrun stapler validate "$APP_BUNDLE"
        spctl --assess --type execute --verbose "$APP_BUNDLE"
      fi
    else
      if [[ "$ENABLE_NOTARIZE" == "1" ]]; then
        echo "Cannot notarize an ad-hoc signed bundle; set AUGMA_RELEASE_SIGN_IDENTITY." >&2
        exit 1
      fi
      # Ad-hoc signature only: macOS asks for confirmation on first open until the
      # app is signed with a Developer ID and notarized.
      codesign --force --sign - "$APP_BUNDLE"
      codesign --verify --deep --strict "$APP_BUNDLE"
    fi
    for binary in "$APP_BINARY" "$NOW_PLAYING_DIR/ReadNowPlaying.dylib"; do
      if [[ "$(lipo -archs "$binary")" != "$BUILD_ARCH" ]]; then
        echo "Unexpected architecture in $binary; expected only $BUILD_ARCH" >&2
        exit 1
      fi
    done
    mkdir -p "$(dirname "$ARCHIVE")"
    rm -f "$ARCHIVE" "$ARCHIVE.sha256"
    ditto -c -k --keepParent "$APP_BUNDLE" "$ARCHIVE"
    (cd "$(dirname "$ARCHIVE")" && shasum -a 256 "$(basename "$ARCHIVE")" >"$ARCHIVE.sha256")
    echo "Packaged Augma $VERSION ($BUILD_ARCH): $ARCHIVE"
    ;;
esac
