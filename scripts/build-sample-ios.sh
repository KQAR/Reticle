#!/usr/bin/env bash
# Build an iOS sample app product into a runnable .app bundle and install it on a
# simulator. SwiftPM builds the Mach-O; this script wraps it with an Info.plist
# (SwiftPM does not emit .app bundles) and installs via simctl.
#
# Usage:
#   scripts/build-sample-ios.sh <SampleApp|SampleAppNoAgent> <bundle-id> [udid]
#
# Examples:
#   scripts/build-sample-ios.sh SampleApp        dev.reticle.sampleios
#   scripts/build-sample-ios.sh SampleAppNoAgent dev.reticle.sampleios.noagent
set -euo pipefail

PRODUCT="${1:?product name required (SampleApp or SampleAppNoAgent)}"
BUNDLE_ID="${2:?bundle id required}"
DEPLOY="18.0"
ARCH="$(uname -m)"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
TRIPLE="${ARCH}-apple-ios${DEPLOY}-simulator"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/sample-app-ios"

# The link records the SDK version (LC_BUILD_VERSION `sdk`) from clang's -isysroot or
# $SDKROOT, never from the --sysroot SwiftPM hands it — so without this the binary
# claims sdk == the deployment target (18.0). UIKit keys its design on that linked
# SDK: an 18.0 binary runs with the classic, pre-Liquid-Glass look on an iOS 26
# runtime, and the suite never sees the UI a current app ships. Only the link step:
# exporting SDKROOT instead points the host-side (macOS) manifest build at the iOS
# SDK and fails. Check with `vtool -show-build <binary>`.
echo "Building $PRODUCT for $TRIPLE"
swift build --product "$PRODUCT" \
  --triple "$TRIPLE" --sdk "$SDK" \
  -Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDK"

BIN_DIR="$(swift build --product "$PRODUCT" --triple "$TRIPLE" --sdk "$SDK" --show-bin-path)"
BIN="$BIN_DIR/$PRODUCT"
[ -f "$BIN" ] || { echo "built binary not found at $BIN"; exit 1; }

APP="$ROOT/sample-app-ios/.build/bundles/$PRODUCT.app"
rm -rf "$APP"; mkdir -p "$APP"
cp "$BIN" "$APP/$PRODUCT"

# SwiftPM emits target resources as a `<pkg>_<target>.bundle` next to the binary
# but does not assemble a .app. Copy any such bundle in alongside the executable
# so `Bundle.module` resolves at runtime (the native-lottie + web-lottie
# scenarios read lottie_anim.json / lottie_light.min.js from it).
for b in "$BIN_DIR"/*.bundle; do
  [ -e "$b" ] || continue
  cp -R "$b" "$APP/"
done

cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$PRODUCT</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>$PRODUCT</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>MinimumOSVersion</key><string>$DEPLOY</string>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>DTPlatformName</key><string>iphonesimulator</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
  <key>UILaunchScreen</key><dict/>
  <key>ReticleAgentEnabled</key><true/>
</dict>
</plist>
PLIST

UDID="${3:-}"
if [ -z "$UDID" ]; then
  UDID="$(xcrun simctl list devices booted -j | /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin)["devices"]; ids=[x["udid"] for r in d.values() for x in r if x.get("state")=="Booted"]; print(ids[0] if ids else "")')"
fi
if [ -z "$UDID" ]; then
  echo "no booted simulator; boot one and pass its udid, or:"
  echo "  xcrun simctl boot <udid> && open -a Simulator"
  echo "Built bundle: $APP"
  exit 0
fi

echo "Installing $APP on $UDID"
xcrun simctl install "$UDID" "$APP"
echo "Installed $BUNDLE_ID on $UDID"
echo "APP_BUNDLE=$APP"
