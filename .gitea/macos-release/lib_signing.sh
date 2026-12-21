# shellcheck shell=bash
# Sourced by sign_app.sh and sign_pkg.sh. Not run on its own.
#
# A throwaway keychain holding one Developer ID identity, as the hand-run Studio scripts did
# (dicom_browser_sign_notarize_on_studio.sh, dicom_browser_sign_pkg_on_studio.sh):
#   - the key and certificate (PEM files) are packed into a temporary .p12 whose random password
#     reaches openssl through the environment, imported, and the .p12 deleted at once;
#   - Apple's Developer ID G2 intermediate (.gitea/macos-release/certs, public) is imported beside them;
#   - the keychain is put on the user's search list for the run (codesign needs it there to build
#     the chain), and the ORIGINAL list is put back and the keychain deleted on exit.
#
# Every Apple tool is called by absolute path. The caller runs under `env -i` with
# PATH=/usr/bin:/bin:/usr/sbin:/sbin.

signing_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGNING_CA="$signing_here/certs/DeveloperIDG2CA.cer"
# sha256 of Apple's https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer
# (CN=Developer ID Certification Authority, OU=G2; valid to 17 Sep 2031), checked 21 Dec 2026.
SIGNING_CA_SHA256=f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a

signing_kc=""
signing_list_file=""
signing_failed_cleanup=0

signing_fail() {
  echo "${0##*/}: FAILED: $*" >&2
  exit 1
}

# The user's keychain search list, one path per line (paths may contain spaces).
signing_read_list() {
  /usr/bin/security list-keychains -d user | /usr/bin/sed -n 's/^[[:space:]]*"\(.*\)"$/\1/p'
}

signing_cleanup() {
  local out
  if [ -n "$signing_list_file" ] && [ -f "$signing_list_file" ]; then
    local -a original=()
    while IFS= read -r line; do original+=("$line"); done < "$signing_list_file"
    if ! out=$(/usr/bin/security list-keychains -d user -s "${original[@]}" 2>&1); then
      echo "WARNING: could not restore the keychain search list (${original[*]}): $out" >&2
      signing_failed_cleanup=1
    else
      /bin/rm -f "$signing_list_file"
    fi
  fi
  if [ -n "$signing_kc" ] && [ -e "$signing_kc" ]; then
    if ! out=$(/usr/bin/security delete-keychain "$signing_kc" 2>&1); then
      echo "WARNING: could not delete $signing_kc: $out" >&2
      signing_failed_cleanup=1
    fi
  fi
  if [ -n "$signing_kc" ]; then
    /bin/rm -f "${signing_kc%.keychain-db}.p12"
  fi
}

signing_on_exit() {
  local rc=$?
  signing_cleanup
  if [ "$rc" -eq 0 ] && [ "$signing_failed_cleanup" -ne 0 ]; then rc=1; fi
  exit "$rc"
}

# signing_keychain_setup <dir holding key.pem and cert.pem> <name> <partition list> <-T app>...
# Sets SIGNING_KC, SIGNING_HASH (the identity's SHA-1) and SIGNING_NAME (its full name).
signing_keychain_setup() {
  local dir="$1" name="$2" partitions="$3"
  shift 3
  local -a trusted=()
  local app
  for app in "$@"; do trusted+=(-T "$app"); done

  [ -f "$dir/key.pem" ] && [ -f "$dir/cert.pem" ] || signing_fail "$dir must hold key.pem and cert.pem"
  [ "$(/usr/bin/shasum -a 256 "$SIGNING_CA" | /usr/bin/cut -d' ' -f1)" = "$SIGNING_CA_SHA256" ] \
    || signing_fail "$SIGNING_CA is not Apple's Developer ID G2 certificate"

  # The key and certificate must be a pair; say so plainly rather than let codesign find no identity.
  local key_pub cert_pub
  key_pub=$(/usr/bin/openssl pkey -in "$dir/key.pem" -pubout | /usr/bin/shasum -a 256)
  cert_pub=$(/usr/bin/openssl x509 -in "$dir/cert.pem" -pubkey -noout | /usr/bin/shasum -a 256)
  [ "$key_pub" = "$cert_pub" ] || signing_fail "$dir/key.pem does not belong to $dir/cert.pem"

  signing_kc="$dir/$name.keychain-db"
  signing_list_file="$dir/$name.search-list"
  signing_read_list > "$signing_list_file"
  [ -s "$signing_list_file" ] || signing_fail "the user's keychain search list is empty; refusing to replace it"
  trap signing_on_exit EXIT

  local kcpass p12="$dir/$name.p12"
  kcpass=$(/usr/bin/openssl rand -base64 24)
  /usr/bin/security create-keychain -p "$kcpass" "$signing_kc"
  /usr/bin/security set-keychain-settings -lut 3600 "$signing_kc"
  /usr/bin/security unlock-keychain -p "$kcpass" "$signing_kc"
  P12_PASS=$(/usr/bin/openssl rand -base64 24)
  export P12_PASS
  /usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -out "$p12" -passout env:P12_PASS
  /usr/bin/security import "$p12" -k "$signing_kc" -P "$P12_PASS" -f pkcs12 "${trusted[@]}" > /dev/null
  /bin/rm -f "$p12"
  unset P12_PASS
  /usr/bin/security import "$SIGNING_CA" -k "$signing_kc" > /dev/null
  /usr/bin/security set-key-partition-list -S "$partitions" -s -k "$kcpass" "$signing_kc" > /dev/null
  local -a original=()
  local line
  while IFS= read -r line; do original+=("$line"); done < "$signing_list_file"
  /usr/bin/security list-keychains -d user -s "$signing_kc" "${original[@]}"
  SIGNING_KC="$signing_kc"
}

# signing_find_identity <name prefix, e.g. "Developer ID Application:"> [find-identity policy args]
# Not -v: a throwaway keychain's identity does not count as "valid" to find-identity's trust check.
# codesign/pkgutil verification, notarytool and spctl are the gates that matter.
signing_find_identity() {
  local prefix="$1"
  shift
  local listing
  listing=$(/usr/bin/security find-identity "$@" "$SIGNING_KC")
  SIGNING_HASH=$(printf '%s\n' "$listing" | /usr/bin/sed -n "s/^ *[0-9]*) \([0-9A-F]\{40\}\) \"${prefix}[^\"]*\".*\$/\1/p" | /usr/bin/head -1)
  SIGNING_NAME=$(printf '%s\n' "$listing" | /usr/bin/sed -n "s/^ *[0-9]*) [0-9A-F]\{40\} \"\(${prefix}[^\"]*\)\".*\$/\1/p" | /usr/bin/head -1)
  if [ -z "$SIGNING_HASH" ] || [ -z "$SIGNING_NAME" ]; then
    echo "no \"$prefix\" identity in $SIGNING_KC; identities found:" >&2
    printf '%s\n' "$listing" | /usr/bin/sed 's/^ *[0-9]*) [0-9A-F]\{40\} //' >&2
    signing_fail "no $prefix identity"
  fi
  echo "identity: $SIGNING_NAME"
}

# signing_notarise <file to submit> <notary dir: AuthKey_<id>.p8, key_id, issuer_id>
# Submits, waits, and fails unless Apple answers Accepted (printing Apple's log when it doesn't).
signing_notarise() {
  local file="$1" dir="$2"
  local key_id issuer key out status sub_id
  key_id=$(/usr/bin/tr -d '[:space:]' < "$dir/key_id")
  issuer=$(/usr/bin/tr -d '[:space:]' < "$dir/issuer_id")
  [[ "$key_id" =~ ^[A-Z0-9]+$ ]] || signing_fail "$dir/key_id is not an App Store Connect key id"
  [[ "$issuer" =~ ^[0-9a-f-]+$ ]] || signing_fail "$dir/issuer_id is not an issuer id"
  key="$dir/AuthKey_$key_id.p8"
  [ -s "$key" ] || signing_fail "no $key"
  # A rejected submission may exit non-zero; either way the answer's status decides.
  local rc=0
  out=$(/usr/bin/xcrun notarytool submit "$file" --key "$key" --key-id "$key_id" --issuer "$issuer" \
    --wait --output-format json) || rc=$?
  echo "$out"
  [ "$rc" -eq 0 ] || echo "notarytool submit exited $rc" >&2
  status=$(printf '%s' "$out" | /usr/bin/jq -r '.status // ""')
  sub_id=$(printf '%s' "$out" | /usr/bin/jq -r '.id // ""')
  if [ "$status" != Accepted ]; then
    if [ -n "$sub_id" ]; then
      /usr/bin/xcrun notarytool log "$sub_id" --key "$key" --key-id "$key_id" --issuer "$issuer" >&2 \
        || echo "WARNING: could not fetch the notary log for $sub_id" >&2
    fi
    signing_fail "notarisation of ${file##*/} ended \"$status\", not Accepted"
  fi
}
