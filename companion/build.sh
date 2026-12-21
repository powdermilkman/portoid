#!/bin/bash
# Builds companion.apk (no Gradle): javac → d8 → aapt2 link → zipalign → apksigner.
# The signing key lives outside the repo: ~/Library/Application Support/Portoid/companion.keystore
# (made on first build; updates must be signed with the same key), or COMPANION_KEYSTORE=<path>.
set -euo pipefail
cd "$(dirname "$0")"
SDK=${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}
BT=$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)
ANDROID_JAR=$(ls -d "$SDK"/platforms/android-*/android.jar | grep -vE "beta|ext" | sort -V | tail -1)
OUT=${1:-build/companion.apk}
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

# Resources (icons): compiled first, so R.java exists for javac.
"$BT/aapt2" compile --dir res -o "$W/res.zip"
"$BT/aapt2" link -o "$W/base.apk" --manifest AndroidManifest.xml -I "$ANDROID_JAR" \
  --min-sdk-version 29 --target-sdk-version 35 --java "$W/gen" "$W/res.zip"
javac -nowarn --release 17 -cp "$ANDROID_JAR" -d "$W/classes" $(find src "$W/gen" -name '*.java')
"$BT/d8" --release --min-api 29 --lib "$ANDROID_JAR" --output "$W" $(find "$W/classes" -name '*.class')
(cd "$W" && zip -q base.apk classes.dex)
"$BT/zipalign" -f 4 "$W/base.apk" "$W/aligned.apk"

KS="${COMPANION_KEYSTORE:-$HOME/Library/Application Support/Portoid/companion.keystore}"
if [[ ! -f "$KS" ]]; then
  mkdir -p "$(dirname "$KS")"
  keytool -genkeypair -keystore "$KS" -storepass portoid -keypass portoid -alias companion \
    -keyalg RSA -keysize 3072 -validity 36500 -dname "CN=Portoid companion" >/dev/null 2>&1
fi
mkdir -p "$(dirname "$OUT")"
"$BT/apksigner" sign --v4-signing-enabled false --ks "$KS" --ks-pass pass:portoid --key-pass pass:portoid --out "$OUT" "$W/aligned.apk"
echo "Built $OUT"
