#!/usr/bin/env bash
# Build the installer package with build_pkg.sh, signed with a Developer ID Installer identity,
# then notarise, staple and assess it.
#
#   .gitea/macos-release/sign_pkg.sh <identity dir> <notary dir> <pkg root>
#   .gitea/macos-release/sign_pkg.sh --no-notarize - - <pkg root>              # local test: unsigned package
#   .gitea/macos-release/sign_pkg.sh --no-notarize <identity dir> - <pkg root> # local test: keychain path
#
#   <identity dir>  key.pem and cert.pem (Developer ID Installer); the throwaway keychain is made
#                   here and deleted on exit
#   <notary dir>    AuthKey_<id>.p8, key_id, issuer_id
#   <pkg root>      the copy of the repository build_pkg.sh runs in: <pkg root>/tools/macos (a copy of
#                   the clone's tools/macos, which holds build_pkg.sh and installer/) and <pkg root>/target/macos/DICOM Browser.app, already signed,
#                   notarised and stapled by sign_app.sh
#
# Output: <pkg root>/target/macos/DICOM-Browser-<version>.pkg (its path is the last line printed).
set -euo pipefail

usage() { echo "usage: $0 [--no-notarize] <identity dir|-> <notary dir|-> <pkg root>" >&2; }
notarize=1
if [ "${1:-}" = --no-notarize ]; then notarize=0; shift; fi
[ $# -eq 3 ] || { usage; exit 64; }
identity_dir="$1"
notary_dir="$2"
root="$3"

# shellcheck source=.gitea/macos-release/lib_signing.sh
. "$(dirname "$0")/lib_signing.sh"

app="$root/target/macos/DICOM Browser.app"
[ -d "$app" ] || signing_fail "no app at $app"
[ -f "$root/tools/macos/build_pkg.sh" ] || signing_fail "no $root/tools/macos/build_pkg.sh"
if [ "$notarize" = 1 ] && { [ "$identity_dir" = - ] || [ "$notary_dir" = - ]; }; then
  signing_fail "a release needs both an identity and a notary key; '-' is only for --no-notarize tests"
fi
if [ "$notarize" = 1 ]; then
  # The package carries the app as it is: it must already be notarised and stapled.
  /usr/bin/xcrun stapler validate "$app"
  /usr/sbin/spctl --assess --type execute "$app"
fi

version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
pkg="$root/target/macos/DICOM-Browser-$version.pkg"

if [ "$identity_dir" = - ]; then
  /bin/bash "$root/tools/macos/build_pkg.sh"
else
  signing_keychain_setup "$identity_dir" installer "apple-tool:,apple:" /usr/bin/productbuild /usr/bin/productsign
  signing_find_identity "Developer ID Installer:"
  PKG_SIGN_IDENTITY="$SIGNING_NAME" PKG_SIGN_KEYCHAIN="$SIGNING_KC" /bin/bash "$root/tools/macos/build_pkg.sh"
fi
[ -f "$pkg" ] || signing_fail "build_pkg.sh did not produce $pkg"

if [ "$identity_dir" != - ]; then
  sig=$(/usr/sbin/pkgutil --check-signature "$pkg")
  printf '%s\n' "$sig" | /usr/bin/head -8
  printf '%s\n' "$sig" | /usr/bin/grep -qF "Developer ID Installer:" || signing_fail "$pkg is not signed with a Developer ID Installer identity"
fi

if [ "$notarize" = 1 ]; then
  signing_notarise "$pkg" "$notary_dir"
  /usr/bin/xcrun stapler staple "$pkg"
  /usr/bin/xcrun stapler validate "$pkg"
  /usr/sbin/spctl --assess --type install --verbose=2 "$pkg"
else
  echo "--no-notarize: not notarised, stapled or assessed; this is NOT a release build"
fi

/usr/bin/shasum -a 256 "$pkg"
echo "$pkg"
