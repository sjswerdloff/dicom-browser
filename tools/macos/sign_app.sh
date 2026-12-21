#!/usr/bin/env bash
# Sign "DICOM Browser.app" with a Developer ID Application identity (hardened runtime), notarise it,
# staple it, assess it, and zip it.
#
#   tools/macos/sign_app.sh <identity dir> <notary dir> <app> <out zip>
#   tools/macos/sign_app.sh --no-notarize - - <app> <out zip>     # local test: ad-hoc signature
#   tools/macos/sign_app.sh --no-notarize <identity dir> - <app> <out zip>   # local test: keychain path
#
#   <identity dir>  key.pem and cert.pem (Developer ID Application); the throwaway keychain is made
#                   here and deleted on exit
#   <notary dir>    AuthKey_<id>.p8, key_id, issuer_id (App Store Connect API key)
#
# The release workflow runs this from a copy of tools/macos taken from the commit before the build,
# under `env -i` with PATH=/usr/bin:/bin:/usr/sbin:/sbin. --no-notarize is for testing on a Mac
# without the secrets: it skips notarisation, stapling and spctl, so its output is not a release.
set -euo pipefail

usage() { echo "usage: $0 [--no-notarize] <identity dir|-> <notary dir|-> <app> <out zip>" >&2; }
notarize=1
if [ "${1:-}" = --no-notarize ]; then notarize=0; shift; fi
[ $# -eq 4 ] || { usage; exit 64; }
identity_dir="$1"
notary_dir="$2"
app="$3"
out_zip="$4"

# shellcheck source=tools/macos/lib_signing.sh
. "$(dirname "$0")/lib_signing.sh"

[ "$(/usr/bin/uname -s)" = Darwin ] || signing_fail "macOS only"
[ -d "$app" ] || signing_fail "no app at $app"
[ ! -e "$out_zip" ] || signing_fail "$out_zip already exists"
if [ "$notarize" = 1 ] && { [ "$identity_dir" = - ] || [ "$notary_dir" = - ]; }; then
  signing_fail "a release needs both an identity and a notary key; '-' is only for --no-notarize tests"
fi

if [ "$identity_dir" = - ]; then
  /usr/bin/codesign --force --options runtime --timestamp=none --sign - "$app"
else
  signing_keychain_setup "$identity_dir" app "apple-tool:,apple:,codesign:" /usr/bin/codesign
  signing_find_identity "Developer ID Application:" -p codesigning
  /usr/bin/codesign --force --options runtime --timestamp --keychain "$SIGNING_KC" --sign "$SIGNING_HASH" "$app"
fi
/usr/bin/codesign --verify --strict --verbose=2 "$app"
# Hardened runtime is what notarisation demands; read it back from the signature.
flags=$(/usr/bin/codesign --display --verbose=2 "$app" 2>&1 | /usr/bin/sed -n 's/^CodeDirectory.*flags=\(0x[0-9a-f]*\)(\([^)]*\)).*/\2/p')
[[ ",$flags," == *",runtime,"* ]] || signing_fail "the signature lacks the hardened runtime (flags: ${flags:-none read})"

if [ "$notarize" = 1 ]; then
  submit_dir=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/sign_app.XXXXXX")
  /usr/bin/ditto -c -k --keepParent "$app" "$submit_dir/notarize.zip"
  signing_notarise "$submit_dir/notarize.zip" "$notary_dir"
  /bin/rm -rf "$submit_dir"
  /usr/bin/xcrun stapler staple "$app"
  /usr/bin/xcrun stapler validate "$app"
  /usr/sbin/spctl --assess --type execute --verbose=2 "$app"
else
  echo "--no-notarize: not notarised, stapled or assessed; this is NOT a release build"
fi

/usr/bin/ditto -c -k --keepParent "$app" "$out_zip"
/usr/bin/shasum -a 256 "$out_zip"
