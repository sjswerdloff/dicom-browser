#!/usr/bin/env bash
# Sign, notarise and attach a DICOM Browser macOS release that the Gitea workflow built unsigned.
# Run by a person on the Studio, as the macOS user who owns ~/midst-signing, from a clone of
# dicom-browser that has the release's commit (git fetch first). Gitea never holds a signing key.
#
#   GITEA_TOKEN_FILE=<path to a file holding a Gitea token> \
#     .gitea/macos-release/sign_release_on_studio.sh [--publish] [--keep-work] [--api URL] [--repo owner/repo] <tag>
#   .gitea/macos-release/sign_release_on_studio.sh --ad-hoc [--api URL] [--repo owner/repo] <tag>   # test, no keys
#
#   <tag>        macos-v<version>, the tag the release workflow made
#   --publish    after the signed files are uploaded and checked, mark the release as no longer a
#                pre-release and retitle it. Without it the release stays a pre-release.
#   --ad-hoc     test without keys or token: ad-hoc signature, unsigned package, no notarisation,
#                and nothing is uploaded. Its output is NOT a release.
#   --keep-work  keep the work directory (it holds no key: the identities are symlinks)
#   --api        Gitea API base (default http://gitea-server:3000/api/v1)
#   --repo       owner/repo (default The_Kindled/dicom-browser)
#
# Environment:
#   GITEA_TOKEN_FILE   a file (not readable by group or others) holding a token that can write
#                      this repository's releases. Required unless --ad-hoc. The token is read by a
#                      shell builtin and given to curl in a header file: never on any argv.
#   SIGNING_DIR        default $HOME/midst-signing. The files below default to names in it:
#   SIGN_APP_KEY        developer_id_application.key   Developer ID Application key, PEM
#   SIGN_APP_CERT       developer_id_application.pem   its certificate, PEM
#   SIGN_INSTALLER_KEY  developer_id_installer.key     Developer ID Installer key, PEM
#   SIGN_INSTALLER_CERT developer_id_installer.pem     its certificate, PEM
#   SIGN_NOTARY_KEY     the one AuthKey_<id>.p8        App Store Connect API key (id from the name)
#   SIGN_NOTARY_ISSUER  issuer_id.txt                  the team's issuer id
#   This script never reads or copies the key files: sign_app.sh and sign_pkg.sh get symlinks to
#   them in a 0700 work directory, where their throwaway keychains are made and deleted.
#
# Steps: look up the tag's commit and the tag's release (anonymously; it must still be a
# pre-release), download DICOM-Browser-<v>-macos-arm64-unsigned.zip and its .sha256, check the size
# Gitea recorded, the checksum, that the zip holds exactly "DICOM Browser.app" with the version and
# identifier expected and an intact (ad-hoc) seal; sign it (sign_app.sh: Developer ID Application,
# hardened runtime, notarised, stapled, spctl-assessed); build the package from the signed app with
# build_pkg.sh and sign it (sign_pkg.sh: Developer ID Installer, notarised, stapled, assessed);
# upload DICOM-Browser-<v>-macos-arm64.zip, .pkg and .sha256 to the same release; then, with
# --publish, mark it published.
#
# Code it runs: only this clone's .gitea/macos-release (these scripts) and tools/macos (build_pkg.sh
# and installer/). It refuses unless this clone's build_pkg.sh and installer/ are identical to the release commit's, so the package is the one that commit defines.
#
# Exit: 0 done; 1 a step failed; 64 usage.
set -euo pipefail

usage() {
  cat << 'EOF'
usage: GITEA_TOKEN_FILE=<file> sign_release_on_studio.sh --expect-sha256 <hex> [--publish] [--keep-work] [--api URL] [--repo owner/repo] <tag>
       sign_release_on_studio.sh --ad-hoc --expect-sha256 <hex> [--keep-work] [--api URL] [--repo owner/repo] <tag>
--expect-sha256: the unsigned zip's sha256 as printed in the release workflow run's log (not from
the release itself, which anyone who can write releases can replace).
See the header of this script for the environment variables.
EOF
}

# 1. Parse. Nothing above this line has a side effect.
publish=0
adhoc=0
keep=0
expect=""
api="http://gitea-server:3000/api/v1"
repo="The_Kindled/dicom-browser"
tag=""
while [ $# -gt 0 ]; do
  case "$1" in
    --publish) publish=1; shift ;;
    --ad-hoc) adhoc=1; shift ;;
    --keep-work) keep=1; shift ;;
    --expect-sha256)
      [ $# -ge 2 ] || { echo "--expect-sha256 needs a value" >&2; usage >&2; exit 64; }
      expect=$2; shift 2 ;;
    --api)
      [ $# -ge 2 ] || { echo "--api needs a value" >&2; usage >&2; exit 64; }
      api="${2%/}"; shift 2 ;;
    --repo)
      [ $# -ge 2 ] || { echo "--repo needs a value" >&2; usage >&2; exit 64; }
      repo="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 64 ;;
    *)
      [ -z "$tag" ] || { echo "only one tag, please (got \"$tag\" and \"$1\")" >&2; usage >&2; exit 64; }
      tag="$1"; shift ;;
  esac
done
[ -n "$tag" ] || { echo "no tag given" >&2; usage >&2; exit 64; }
# #19: the release's own checksum file shows the download is intact, not who built the zip.
[[ "$expect" =~ ^[0-9a-f]{64}$ ]] || { echo "--expect-sha256 <64 lowercase hex> is required: copy it from the release workflow run's log" >&2; usage >&2; exit 64; }
[[ "$tag" =~ ^macos-v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || { echo "refusing tag \"$tag\": expected macos-v<major>.<minor>.<patch>" >&2; exit 64; }
version="${BASH_REMATCH[1]}"
[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "refusing repository \"$repo\"" >&2; exit 64; }
[[ "$api" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?/api/v1$ ]] || { echo "refusing API base \"$api\": expected http(s)://host[:port]/api/v1" >&2; exit 64; }
if [ "$adhoc" = 1 ] && [ "$publish" = 1 ]; then
  echo "--publish with --ad-hoc: an ad-hoc build is never a release" >&2
  exit 64
fi

fail() {
  echo "sign_release_on_studio: FAILED: $*" >&2
  exit 1
}

here="$(cd "$(dirname "$0")" && pwd)"
clone="$(cd "$here/../.." && pwd)"
origin="${api%/api/v1}"
bundle_id=nz.co.sjstargetedsolutions.dicom-browser
base="DICOM-Browser-$version-macos-arm64"

[ "$(/usr/bin/uname -s)" = Darwin ] || fail "macOS only"
[ "$(/usr/bin/id -u)" != 0 ] || fail "do not run this as root"

# 2. The signing material and the token: present and sane before anything is downloaded. The key
# files are only tested for existence; their contents are read by openssl inside sign_*.sh.
token=""
if [ "$adhoc" = 0 ]; then
  [ -n "${GITEA_TOKEN_FILE:-}" ] || fail "set GITEA_TOKEN_FILE to the path of a file holding a Gitea token (never pass a token as an argument)"
  [ -f "$GITEA_TOKEN_FILE" ] || fail "GITEA_TOKEN_FILE: no file at $GITEA_TOKEN_FILE"
  mode=$(/usr/bin/stat -f %Lp "$GITEA_TOKEN_FILE")
  [[ "$mode" =~ ^[0-7]?[0-7]00$ ]] || fail "$GITEA_TOKEN_FILE is readable by group or others (mode $mode); chmod 600 it"
  IFS= read -r token < "$GITEA_TOKEN_FILE" || [ -n "$token" ] || fail "$GITEA_TOKEN_FILE is empty"
  token="${token%$'\r'}"
  [[ "$token" =~ ^[A-Za-z0-9_.-]+$ ]] || fail "$GITEA_TOKEN_FILE does not hold a token on its first line"

  sdir="${SIGNING_DIR:-$HOME/midst-signing}"
  app_key="${SIGN_APP_KEY:-$sdir/developer_id_application.key}"
  app_cert="${SIGN_APP_CERT:-$sdir/developer_id_application.pem}"
  inst_key="${SIGN_INSTALLER_KEY:-$sdir/developer_id_installer.key}"
  inst_cert="${SIGN_INSTALLER_CERT:-$sdir/developer_id_installer.pem}"
  issuer_file="${SIGN_NOTARY_ISSUER:-$sdir/issuer_id.txt}"
  if [ -n "${SIGN_NOTARY_KEY:-}" ]; then
    notary_key="$SIGN_NOTARY_KEY"
  else
    shopt -s nullglob
    p8s=("$sdir"/AuthKey_*.p8)
    shopt -u nullglob
    [ "${#p8s[@]}" -eq 1 ] || fail "expected exactly one AuthKey_*.p8 in $sdir, found ${#p8s[@]}; set SIGN_NOTARY_KEY"
    notary_key="${p8s[0]}"
  fi
  for f in "$app_key" "$app_cert" "$inst_key" "$inst_cert" "$notary_key" "$issuer_file"; do
    [ -f "$f" ] && [ -r "$f" ] || fail "missing or unreadable: $f"
  done
  key_id=$(basename "$notary_key" .p8)
  key_id="${key_id#AuthKey_}"
  [[ "$key_id" =~ ^[A-Z0-9]+$ ]] || fail "$notary_key is not named AuthKey_<key id>.p8"
fi

# shellcheck source=.gitea/macos-release/lib_gitea.sh
. "$here/lib_gitea.sh"
unset GITEA_TOKEN # reads are anonymous; the token is set only for the uploads
gitea_api_init    # before our trap: it sets its own, which on_exit replaces and calls

work=""
on_exit() {
  local rc=$?
  gitea_api_cleanup
  if [ -n "$work" ] && [ -d "$work" ]; then
    if [ "$keep" = 1 ]; then
      echo "work directory kept: $work" >&2
    else
      /bin/rm -rf "$work"
    fi
  fi
  exit "$rc"
}
trap on_exit EXIT

# 3. The tag, the release, and the commit in this clone.
sha=$("$here/gitea_tag_commit.sh" "$api" "$repo" "$tag") || fail "could not look up $tag"
[ -n "$sha" ] || fail "$tag does not exist in $repo: run the release workflow first"
echo "$tag names $sha"

rc=0
gitea_release_by_tag "$api" "$repo" "$tag" || rc=$?
[ "$rc" != 2 ] || fail "$tag has no release in $repo"
[ "$rc" = 0 ] || fail "could not look up the release for $tag"
release_id="$GITEA_RELEASE_ID"
is_pre=$(/usr/bin/jq -r '.prerelease' "$GITEA_BODY")
[ "$is_pre" = true ] || fail "release $release_id for $tag is not a pre-release (prerelease: $is_pre): it has already been published"
assets_json=$(/usr/bin/jq -c '.assets // []' "$GITEA_BODY")

/usr/bin/git -C "$clone" cat-file -e "$sha^{commit}" \
  || fail "this clone ($clone) does not have $sha: git -C \"$clone\" fetch origin tag $tag"
if ! changed=$(/usr/bin/git -C "$clone" diff --name-only "$sha" -- tools/macos/build_pkg.sh tools/macos/installer); then
  fail "could not compare this clone's packaging scripts with $sha"
fi
[ -z "$changed" ] || fail "this clone's packaging scripts differ from $sha's: $changed"
# #20: git diff does not list untracked or ignored files, and pkgbuild takes installer/ dirs whole.
if ! stray=$(/usr/bin/git -C "$clone" status --porcelain --untracked-files=all --ignored -- tools/macos/build_pkg.sh tools/macos/installer); then
  fail "could not list untracked files under this clone's packaging scripts"
fi
[ -z "$stray" ] || fail "this clone has untracked or ignored files under its packaging scripts, which would ship in the pkg: $stray"

work=$(umask 077 && /usr/bin/mktemp -d "${TMPDIR:-/tmp}/sign_release.XXXXXX")
mkdir "$work/download" "$work/unpacked" "$work/out"

# 4. Download the unsigned build and check it.
download() {
  local name="$1" url size got
  url=$(printf '%s' "$assets_json" | /usr/bin/jq -r --arg n "$name" '[.[] | select(.name == $n)] | if length == 1 then .[0].browser_download_url else "" end')
  size=$(printf '%s' "$assets_json" | /usr/bin/jq -r --arg n "$name" '[.[] | select(.name == $n)] | if length == 1 then .[0].size else "" end')
  [ -n "$url" ] || fail "release $release_id has no single asset named $name"
  case "$url" in
    "$origin"/*) ;;
    *) fail "$name's download URL \"$url\" is not on $origin" ;;
  esac
  /usr/bin/curl --fail --show-error --silent --location -o "$work/download/$name" "$url" \
    || fail "downloading $name from $url"
  got=$(/usr/bin/stat -f %z "$work/download/$name")
  [ "$got" = "$size" ] || fail "$name: downloaded $got bytes, Gitea recorded $size"
  echo "downloaded $name ($got bytes)"
}
download "$base-unsigned.zip"
download "$base-unsigned.sha256"

want=$(/usr/bin/awk -v n="$base-unsigned.zip" '$2 == n || $2 == "*" n || $2 == "./" n { print $1 }' "$work/download/$base-unsigned.sha256")
[[ "$want" =~ ^[0-9a-f]{64}$ ]] || fail "$base-unsigned.sha256 has no single sha256 line for $base-unsigned.zip"
have=$(/usr/bin/shasum -a 256 "$work/download/$base-unsigned.zip" | /usr/bin/cut -d' ' -f1)
[ "$have" = "$want" ] || fail "$base-unsigned.zip: sha256 $have, the release's checksum file says $want"
[ "$have" = "$expect" ] || fail "$base-unsigned.zip: sha256 $have, but the workflow run's log (--expect-sha256) says $expect; refusing to sign a zip the workflow did not report building"
echo "sha256 $have  $base-unsigned.zip (matches the release's checksum file and --expect-sha256)"

/usr/bin/ditto -x -k "$work/download/$base-unsigned.zip" "$work/unpacked" || fail "could not unpack $base-unsigned.zip"
entries=$(cd "$work/unpacked" && /bin/ls -A)
[ "$entries" = "DICOM Browser.app" ] || fail "the zip should hold exactly \"DICOM Browser.app\"; it holds: $entries"
app_in="$work/unpacked/DICOM Browser.app"
got_version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$app_in/Contents/Info.plist") \
  || fail "the app has no readable CFBundleShortVersionString"
[ "$got_version" = "$version" ] || fail "the app says version $got_version; $tag says $version"
got_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app_in/Contents/Info.plist") \
  || fail "the app has no readable CFBundleIdentifier"
[ "$got_id" = "$bundle_id" ] || fail "the app's identifier is $got_id, not $bundle_id"
/usr/bin/codesign --verify --strict "$app_in" || fail "the unsigned app's seal is broken: it changed after the build signed it ad hoc"
echo "verified: DICOM Browser.app $got_version ($got_id), seal intact"

# 5. Sign the app, build and sign the package. The package root is a copy of this clone's
# tools/macos (packaging scripts identical to $sha's, checked above) beside the app; the signing
# scripts run from here (.gitea/macos-release) and are not copied into it.
root="$work/pkgroot"
mkdir -p "$root/tools" "$root/target/macos"
/usr/bin/ditto "$clone/tools/macos" "$root/tools/macos"
/usr/bin/ditto "$app_in" "$root/target/macos/DICOM Browser.app"
app="$root/target/macos/DICOM Browser.app"

clean_env=(/usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}")
if [ "$adhoc" = 1 ]; then
  "${clean_env[@]}" /bin/bash "$here/sign_app.sh" --no-notarize - - "$app" "$work/out/$base.zip"
  "${clean_env[@]}" /bin/bash "$here/sign_pkg.sh" --no-notarize - - "$root"
else
  ids="$work/identities"
  mkdir -m 700 "$ids" "$ids/app" "$ids/installer" "$ids/notary"
  /bin/ln -s "$app_key" "$ids/app/key.pem"
  /bin/ln -s "$app_cert" "$ids/app/cert.pem"
  /bin/ln -s "$inst_key" "$ids/installer/key.pem"
  /bin/ln -s "$inst_cert" "$ids/installer/cert.pem"
  /bin/ln -s "$notary_key" "$ids/notary/AuthKey_$key_id.p8"
  /bin/ln -s "$issuer_file" "$ids/notary/issuer_id"
  printf '%s' "$key_id" > "$ids/notary/key_id"
  "${clean_env[@]}" /bin/bash "$here/sign_app.sh" "$ids/app" "$ids/notary" "$app" "$work/out/$base.zip"
  "${clean_env[@]}" /bin/bash "$here/sign_pkg.sh" "$ids/installer" "$ids/notary" "$root"
fi
pkg_built="$root/target/macos/DICOM-Browser-$version.pkg"
[ -f "$pkg_built" ] || fail "sign_pkg.sh did not produce $pkg_built"
/usr/bin/ditto "$pkg_built" "$work/out/$base.pkg"
(cd "$work/out" && /usr/bin/shasum -a 256 "$base.zip" "$base.pkg") > "$work/out/$base.sha256"
cat "$work/out/$base.sha256"

if [ "$adhoc" = 1 ]; then
  echo "--ad-hoc: ad-hoc signed app and unsigned package in $work/out; NOT uploaded, NOT a release"
  if [ "$keep" = 0 ]; then echo "(pass --keep-work to keep them)"; fi
  exit 0
fi

# 6. Upload to the same release, and only then (with --publish) mark it published.
export GITEA_TOKEN="$token"
gitea_upload_assets "$api" "$repo" "$release_id" "$work/out/$base.zip" "$work/out/$base.pkg" "$work/out/$base.sha256" \
  || fail "uploading the signed files to release $release_id"

if [ "$publish" = 1 ]; then
  notes=$(printf '%s\n' "Apple Silicon (arm64). Signed with Developer ID, notarised and stapled, from the unsigned build of $sha." \
    "Install with $base.pkg, or unzip $base.zip. The -unsigned files are the build before signing. NOT for clinical use.")
  payload=$(/usr/bin/jq -nc --arg n "DICOM Browser $version (macOS)" --arg b "$notes" '{name: $n, body: $b, prerelease: false, draft: false}')
  gitea_api PATCH "$api/repos/$repo/releases/$release_id" -H 'Content-Type: application/json' --data "$payload"
  [ "$GITEA_HTTP" = 200 ] || fail "marking release $release_id published: HTTP $GITEA_HTTP \"$(gitea_api_message)\""
  [ "$(/usr/bin/jq -r '.prerelease' "$GITEA_BODY")" = false ] || fail "release $release_id is still a pre-release after the update"
  echo "published release $release_id: $(/usr/bin/jq -r '.html_url // ""' "$GITEA_BODY")"
else
  echo "signed files uploaded to release $release_id, which is still a pre-release (rerun with --publish, or edit it on Gitea)"
fi
