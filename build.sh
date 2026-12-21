#!/bin/zsh
# Builds Portoid.app into ./build. Pass --install to copy it to /Applications.
set -euo pipefail
cd "$(dirname "$0")"

# The build system has been seen skipping the relink of a changed executable, leaving a stale
# binary: remove the products first so each one is linked fresh (cheap).
for product in Portoid PortoidViewer PhoneFiles PortoidPlace PhoneShare; do
  rm -f ".build/out/Products/Release/$product" ".build/release/$product"
done
TEST_FLAGS=()
[[ -n "${PORTOID_TESTS:-}" ]] && TEST_FLAGS=(-Xswiftc -DPORTOID_TESTS)
swift build -c release "${TEST_FLAGS[@]}"
APP=build/Portoid.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Phone-side icon helper: compiled to dex, pushed and run with app_process at runtime.
SDK=${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}
BT=$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)
ANDROID_JAR=$(ls -d "$SDK"/platforms/android-*/android.jar | grep -vE "beta|ext" | sort -V | tail -1)
HB=build/helper
rm -rf "$HB" && mkdir -p "$HB/classes" "$HB/dex"
javac -nowarn --release 17 -cp "$ANDROID_JAR" -d "$HB/classes" helper/src/me/tinius/portoid/*.java
"$BT/d8" --release --min-api 26 --lib "$ANDROID_JAR" --output "$HB/dex" $(find "$HB/classes" -name '*.class')
(cd "$HB/dex" && zip -q ../icon-helper.jar classes.dex)
cp "$HB/icon-helper.jar" "$APP/Contents/Resources/icon-helper.jar"
cp .build/release/Portoid "$APP/Contents/MacOS/Portoid"
cp .build/release/PortoidViewer "$APP/Contents/MacOS/PortoidViewer"

# App Intents metadata for Spotlight (PhoneAppIntents.swift). Xcode makes this during a build;
# SwiftPM doesn't, so: compile that one file for its constant values, then run the processor.
AI="$(mktemp -d)"
MACSDK="$(xcrun --sdk macosx --show-sdk-path)"
printf '%s' '["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider","_IntentValueRepresentable","_AssistantIntentsProvider","_GenerativeFunctionExtractable","IndexedEntity","OpenIntent","EntityStringQuery","EnumerableEntityQuery","EntityPropertyQuery"]' > "$AI/protocols.json"
xcrun swiftc -c -wmo -sdk "$MACSDK" -target arm64-apple-macos14.0 -module-name Portoid -o "$AI/intents.o" \
  -emit-const-values-path "$AI/intents.swiftconstvalues" \
  -Xfrontend -const-gather-protocols-file -Xfrontend "$AI/protocols.json" Sources/Portoid/PhoneAppIntents.swift
echo "$PWD/Sources/Portoid/PhoneAppIntents.swift" > "$AI/sources.txt"
echo "$AI/intents.swiftconstvalues" > "$AI/consts.txt"
xcrun appintentsmetadataprocessor --output "$AI/out" \
  --toolchain-dir "$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")" \
  --module-name Portoid --sdk-root "$MACSDK" \
  --xcode-version "$(xcodebuild -version | awk '/Build version/{print $3}')" \
  --platform-family macOS --deployment-target 14.0 --target-triple arm64-apple-macos14.0 \
  --source-file-list "$AI/sources.txt" --swift-const-vals-list "$AI/consts.txt" --binary-file "$AI/intents.o" >/dev/null 2>&1
rm -rf "$APP/Contents/Resources/Metadata.appintents"
cp -R "$AI/out/Metadata.appintents" "$APP/Contents/Resources/Metadata.appintents"
rm -rf "$AI"

# scrcpy's server (runs on the phone; the Swift viewer speaks its protocol). The client
# must announce the server's exact version, so record it beside the jar.
# Phone-side server: scrcpy 5.1's, from scrcpy-server/ (Apache 2.0) with Portoid'
# input pacing added (control/InputPacer.java). Built without Gradle.
SRV_BUILD=$(mktemp -d)
ANDROID_HOME="$SDK" ANDROID_PLATFORM=$(basename "$(dirname "$ANDROID_JAR")" | sed 's/android-//') \
  ANDROID_BUILD_TOOLS=$(basename "$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)") \
  BUILD_DIR="$SRV_BUILD" bash scrcpy-server/build_without_gradle.sh > "$SRV_BUILD.log" 2>&1 || { cat "$SRV_BUILD.log"; exit 1; }
cp "$SRV_BUILD/scrcpy-server" "$APP/Contents/Resources/scrcpy-server"
rm -rf "$SRV_BUILD"
echo "5.1" > "$APP/Contents/Resources/scrcpy-server.version"
# App icon from an Icon Composer file (Support/Portoid.icon): light and dark backgrounds, with the
# phone as a layer. actool also writes Portoid.icns for older macOS. Rebuild the art with
# Support/make-icon.swift (FULLBLEED=1 ... FG) if it changes.
xcrun actool Support/Portoid.icon --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 14.0 --app-icon Portoid --output-partial-info-plist "$(mktemp -d)/assets.plist" \
  >/dev/null
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>me.tinius.portoid</string>
  <key>PortoidAppGroup</key><string>TEAM_ID.me.tinius.portoid</string>
  <key>CFBundleName</key><string>Portoid</string>
  <key>CFBundleDisplayName</key><string>Portoid</string>
  <key>CFBundleIconFile</key><string>Portoid</string>
  <key>CFBundleIconName</key><string>Portoid</string>
  <key>CFBundleExecutable</key><string>Portoid</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>Phone call</string>
    <key>CFBundleURLSchemes</key><array><string>tel</string><string>callto</string></array>
  </dict><dict>
    <key>CFBundleURLName</key><string>Open phone app</string>
    <key>CFBundleURLSchemes</key><array><string>portoid</string></array>
  </dict></array>
  <key>NSUserActivityTypes</key>
  <array><string>com.apple.corespotlightitem</string></array>
  <key>CFBundleShortVersionString</key><string>APP_VERSION</string>
  <key>CFBundleVersion</key><string>BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Send to Phone</string></dict>
      <key>NSMessage</key><string>sendToPhone</string>
      <key>NSPortName</key><string>Portoid</string>
      <key>NSSendTypes</key><array><string>public.file-url</string><string>NSFilenamesPboardType</string><string>public.url</string><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
      <key>NSSendFileTypes</key><array><string>public.item</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
  </array>
  <key>NSLocalNetworkUsageDescription</key><string>Portoid connects to your phone over Wireless debugging on your local network.</string>
  <key>NSBonjourServices</key><array><string>_adb-tls-connect._tcp</string><string>_adb-tls-pairing._tcp</string><string>_adb._tcp</string></array>
  <key>NSLocationUsageDescription</key><string>macOS only tells apps the name of the Wi-Fi network you’re on if they have location access. Portoid uses it to share the network with your phone, and never uses your location.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>macOS only tells apps the name of the Wi-Fi network you’re on if they have location access. Portoid uses it to share the network with your phone, and never uses your location.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Portoid asks your phone to turn on its hotspot over Bluetooth when the Mac has no network.</string>
  <key>NSMicrophoneUsageDescription</key><string>Portoid sends your voice into phone calls you take on the Mac.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# A new build number each build, so macOS refreshes what it caches about the app (its icon too).
sed -i '' "s/BUILD_NUMBER/$(date +%Y%m%d%H%M)/; s/APP_VERSION/${PORTOID_VERSION:-0.1}/" "$APP/Contents/Info.plist"
# Sign with the developer certificate in the keychain: Developer ID Application if
# present, else Apple Development. Override with SIGN_IDENTITY=<name or hash>, or
# SIGN_IDENTITY=- for an unsigned (ad-hoc) build, as the GitHub releases are.
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDS=$(security find-identity -v -p codesigning)
  IDENTITY=$(echo "$IDS" | grep '"Developer ID Application' | head -1 | awk '{print $2}' || true)
  [[ -z "$IDENTITY" ]] && IDENTITY=$(echo "$IDS" | grep '"Apple Development' | head -1 | awk '{print $2}' || true)
fi
if [[ -z "$IDENTITY" ]]; then
  echo "No Apple signing identity found in the keychain" >&2; exit 1
fi
# The app group (Finder sidebar, Share menu) starts with the signing team's ID: the
# certificate's OU. Override with TEAM_ID=<id>.
# An ad-hoc build has no team: its app group uses a fixed stand-in.
[[ "$IDENTITY" == "-" && -z "${TEAM_ID:-}" ]] && TEAM_ID=UNSIGNED00
if [[ -z "${TEAM_ID:-}" ]]; then
  CERT_NAME=$(security find-identity -v -p codesigning | grep "$IDENTITY" | head -1 | sed 's/.*"\(.*\)".*/\1/')
  TEAM_ID=$(security find-certificate -c "$CERT_NAME" -p | openssl x509 -noout -subject -nameopt multiline \
    | sed -n 's/^ *organizationalUnitName *= *//p' | head -1)
fi
if [[ -z "$TEAM_ID" ]]; then
  echo "Couldn't read the Team ID from the signing certificate; set TEAM_ID=<id>" >&2; exit 1
fi
sed -i '' "s/TEAM_ID/$TEAM_ID/g" "$APP/Contents/Info.plist"
ENT=$(mktemp -d)
for e in Support/*.entitlements; do sed "s/TEAM_ID/$TEAM_ID/g" "$e" > "$ENT/$(basename "$e")"; done
# Companion app for the phone (notification replies and buttons).
companion/build.sh "$PWD/$APP/Contents/Resources/companion.apk" >/dev/null
# The bundled phone app's version, so the Mac knows when the phone's copy is older.
sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' companion/AndroidManifest.xml | head -1 \
    > "$APP/Contents/Resources/companion.version"

# Finder sidebar: the File Provider extension (sandboxed; shares an app group with the app) lives in
# a background helper app, because Finder names the sidebar entry after the containing app's file
# name. Portoid copies the helper out as "<phone name>.app" at run time (see FinderSidebar.swift).
PLACE="$APP/Contents/Library/Places/PortoidPlace.app"
APPEX="$PLACE/Contents/PlugIns/PhoneFiles.appex"
mkdir -p "$PLACE/Contents/MacOS" "$PLACE/Contents/Resources" "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp .build/release/PortoidPlace "$PLACE/Contents/MacOS/PortoidPlace"
sed "s/BUILD_NUMBER/$(date +%Y%m%d%H%M%S)/" Support/PortoidPlace-Info.plist > "$PLACE/Contents/Info.plist"
cp .build/release/PhoneFiles "$APPEX/Contents/MacOS/PhoneFiles"
sed "s/TEAM_ID/$TEAM_ID/g" Support/PhoneFiles-Info.plist > "$APPEX/Contents/Info.plist"
cp "$APP/Contents/Resources/icon-helper.jar" "$APPEX/Contents/Resources/icon-helper.jar"
cp "$APP/Contents/Resources/Portoid.icns" "$APP/Contents/Resources/Assets.car" "$APPEX/Contents/Resources/"
cp "$APP/Contents/Resources/Portoid.icns" "$APP/Contents/Resources/Assets.car" "$PLACE/Contents/Resources/"
codesign --force --options runtime --entitlements "$ENT/PhoneFiles.entitlements" --sign "$IDENTITY" "$APPEX"
codesign --force --options runtime --entitlements "$ENT/Portoid.entitlements" --sign "$IDENTITY" "$PLACE"

# Share menu: "Send to Phone". Sandboxed like every extension, so it can't run adb: it leaves
# what was shared in the app group's Outbox folder and opens portoid://send/<id> (see
# Sources/PhoneShare and SendToPhone.swift).
SHARE="$APP/Contents/PlugIns/PhoneShare.appex"
mkdir -p "$SHARE/Contents/MacOS" "$SHARE/Contents/Resources"
cp .build/release/PhoneShare "$SHARE/Contents/MacOS/PhoneShare"
sed "s/BUILD_NUMBER/$(date +%Y%m%d%H%M%S)/; s/TEAM_ID/$TEAM_ID/g" Support/PhoneShare-Info.plist > "$SHARE/Contents/Info.plist"
cp "$APP/Contents/Resources/Portoid.icns" "$APP/Contents/Resources/Assets.car" "$SHARE/Contents/Resources/"
codesign --force --options runtime --entitlements "$ENT/PhoneShare.entitlements" --sign "$IDENTITY" "$SHARE"

codesign --force --options runtime --entitlements "$ENT/Viewer.entitlements" --sign "$IDENTITY" "$APP/Contents/MacOS/PortoidViewer"
codesign --force --options runtime --entitlements "$ENT/Portoid.entitlements" --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
if [[ "$IDENTITY" == "-" ]]; then echo "Built $APP (unsigned)"
else echo "Built $APP, signed by: $(codesign -dvv "$APP" 2>&1 | grep -m1 '^Authority=' | cut -d= -f2)"; fi

if [[ "${1:-}" == "--install" ]]; then
  # /Applications, not ~/Applications: on macOS 27 the menu bar (with an organiser such as
  # Thaw running) doesn't place icons of apps that run from outside /Applications.
  # Older copies in ~/Applications are removed.
  rm -rf ~/Applications/Portoid.app
  rm -rf /Applications/Portoid.app
  cp -R "$APP" /Applications/
  echo "Installed /Applications/Portoid.app"
fi
