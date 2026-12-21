#!/usr/bin/env bash
# Build "DICOM Browser.app" for macOS from a release build.
#
#   tools/macos/bundle.sh                 # ad-hoc signed, for this Mac
#   SIGN_IDENTITY="Developer ID Application: …" tools/macos/bundle.sh
#
# Output: target/macos/DICOM Browser.app
# The version comes from Cargo.toml. Signing with a Developer ID and
# notarising are the release workflow's job; this script only signs.
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$repo"

[ "$(uname -s)" = "Darwin" ] || { echo "bundle.sh: macOS only" >&2; exit 2; }

bundle_id="${BUNDLE_ID:-nz.co.sjstargetedsolutions.dicom-browser}"
sign_identity="${SIGN_IDENTITY:--}" # "-" = ad hoc
version="$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -1)"
[ -n "$version" ] || { echo "bundle.sh: no version in Cargo.toml" >&2; exit 1; }

cargo build --release

app="target/macos/DICOM Browser.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp target/release/dicom_browser "$app/Contents/MacOS/dicom_browser"

# Icon: the 1024 px PNG scaled into an iconset, then packed with iconutil.
iconset="target/macos/AppIcon.iconset"
rm -rf "$iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" icon/dicom_browser_logo.png --out "$iconset/icon_${size}x${size}.png" > /dev/null
  double=$((size * 2))
  sips -z "$double" "$double" icon/dicom_browser_logo.png --out "$iconset/icon_${size}x${size}@2x.png" > /dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
rm -rf "$iconset"

sed -e "s/@VERSION@/$version/g" -e "s/@BUNDLE_ID@/$bundle_id/g" \
  tools/macos/Info.plist.in > "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist" > /dev/null

# Hardened runtime only for a real identity: notarisation requires it, and an
# ad-hoc build doesn't need it.
if [ "$sign_identity" = "-" ]; then
  codesign --force --sign - "$app"
else
  codesign --force --options runtime --timestamp --sign "$sign_identity" "$app"
fi
codesign --verify --strict --verbose=2 "$app"

echo "built: $repo/$app ($version, $bundle_id)"
