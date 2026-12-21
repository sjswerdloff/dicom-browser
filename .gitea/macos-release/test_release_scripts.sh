#!/usr/bin/env bash
# Tests the release scripts against a stand-in Gitea (test_support/gitea_standin.py on 127.0.0.1).
# Nothing reaches our Gitea, no key is used and no keychain is touched.
#
#   .gitea/macos-release/test_release_scripts.sh
#
# Covers:
#   gitea_tag_commit.sh       only Gitea's exact missing-tag answer reads as "no tag"; a non-missing
#                             404, a 401, a 500, a 200 without a commit and no answer all fail
#   gitea_publish_release.sh  fresh publish; rerun replaces same-named files; a tag at another
#                             commit, a tag that appears at another commit mid-run (race), a failed
#                             tag lookup, and (--prerelease) an already-published release all
#                             upload, delete and create nothing
#   sign_release_on_studio.sh argument and refusal handling, and the full --ad-hoc path (download,
#                             checks, ad-hoc signing, unsigned package, nothing uploaded); every
#                             refusal writes nothing to the server
#
# Exit 0: every test passed. 1: at least one failed. macOS only (codesign, pkgbuild, ditto).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
clone="$(cd "$here/../.." && pwd)"
[ "$(uname -s)" = "Darwin" ] || { echo "test_release_scripts: macOS only" >&2; exit 2; }
for tool in /usr/bin/python3 /usr/bin/jq /usr/bin/curl /usr/bin/codesign /usr/bin/cc /usr/bin/ditto; do
  [ -x "$tool" ] || { echo "test_release_scripts: $tool not found" >&2; exit 2; }
done

work=$(mktemp -d "${TMPDIR:-/tmp}/test_release_scripts.XXXXXX")
work=$(cd "$work" && pwd -P)
server_pid=""
cleanup() {
  local out
  if [ -n "$server_pid" ] && ! out=$(kill "$server_pid" 2>&1); then echo "note: the stand-in server had already stopped: $out" >&2; fi
  rm -rf "$work"
  if [ -n "${stray:-}" ]; then rm -f "$stray"; fi
}
trap cleanup EXIT

passed=0
failed=0
pass() {
  passed=$((passed + 1))
  echo "ok   $*"
}
failure() {
  failed=$((failed + 1))
  echo "FAIL $*"
}

repo=The_Kindled/dicom-browser
token=test-token-$RANDOM$RANDOM
sha_a=$(git -C "$clone" rev-parse HEAD)
sha_b=$(printf 'other commit %s' "$RANDOM" | shasum -a 1 | cut -d' ' -f1)
state="$work/state.json"
log="$work/requests.log"
mkdir "$work/store" "$work/files" "$work/tmp"

# The server reads $state on every request.
set_state() { # <tags json> <releases json> [faults json]
  jq -n --arg r "$repo" --arg t "$token" --arg s "$work/store" --argjson tags "$1" --argjson rels "$2" \
    --argjson f "${3:-{\}}" '{owner_repo: $r, token: $t, tags: $tags, releases: $rels, next_id: 100, store: $s, faults: $f}' > "$state"
  : > "$log"
}
set_state '{}' '[]'
/usr/bin/python3 -I "$here/test_support/gitea_standin.py" "$state" "$log" "$work/port" &
server_pid=$!
for _ in $(seq 1 50); do
  [ -s "$work/port" ] && break
  sleep 0.1
done
[ -s "$work/port" ] || { echo "test_release_scripts: the stand-in server did not start" >&2; exit 1; }
api="http://127.0.0.1:$(cat "$work/port")/api/v1"
# A port nothing listens on: bind, read the number, close.
dead_port=$(/usr/bin/python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
dead_api="http://127.0.0.1:$dead_port/api/v1"

writes() { grep -cE '^(POST|PATCH|DELETE) ' "$log" || [ $? -eq 1 ]; } # grep -c prints 0 and exits 1 on no match
release_field() { jq -r --arg t "$1" ".releases[] | select(.tag_name == \$t) | $2" "$state"; }

# ---------------------------------------------------------------- gitea_tag_commit.sh
tc="$here/gitea_tag_commit.sh"
rc=0 # set by run()
run() { # <name of rc var> <stdout file> <cmd...>: run, capturing rc, stdout and stderr
  local __rcvar="$1" outf="$2"
  shift 2
  local __rc=0
  "$@" > "$outf" 2> "$outf.err" || __rc=$?
  printf -v "$__rcvar" '%s' "$__rc"
}

set_state '{"macos-v1.2.3": "'"$sha_a"'"}' '[]'
run rc "$work/o" "$tc" "$api" "$repo" macos-v1.2.3
if [ "$rc" = 0 ] && [ "$(cat "$work/o")" = "$sha_a" ]; then pass "tag_commit: existing tag prints its commit"; else failure "tag_commit: existing tag (rc $rc, out $(cat "$work/o"))"; fi

run rc "$work/o" "$tc" "$api" "$repo" macos-v9.9.9
if [ "$rc" = 0 ] && [ ! -s "$work/o" ]; then pass "tag_commit: missing tag prints nothing, exit 0"; else failure "tag_commit: missing tag (rc $rc)"; fi

run rc "$work/o" "$tc" "$api" The_Kindled/no-such-repo macos-v1.2.3
if [ "$rc" = 1 ] && [ ! -s "$work/o" ] && grep -q 'not the missing-tag answer' "$work/o.err"; then pass "tag_commit: 404 \"not found\" (no repo) fails"; else failure "tag_commit: non-missing 404 (rc $rc)"; fi

for fault in '{"status": 401, "body": {"message": "token is required"}}' '{"status": 500, "body": {"message": "boom"}}' \
  '{"status": 200, "body": {"name": "macos-v1.2.3"}}' '{"status": 200, "body": {"commit": {"sha": "abc"}}}'; do
  set_state '{"macos-v1.2.3": "'"$sha_a"'"}' '[]' "{\"tag_get\": $fault}"
  run rc "$work/o" "$tc" "$api" "$repo" macos-v1.2.3
  if [ "$rc" = 1 ] && [ ! -s "$work/o" ]; then pass "tag_commit: fails on $(jq -c . <<< "$fault")"; else failure "tag_commit: $fault (rc $rc)"; fi
done

run rc "$work/o" "$tc" "$dead_api" "$repo" macos-v1.2.3
if [ "$rc" = 1 ] && [ ! -s "$work/o" ] && grep -q 'no answer' "$work/o.err"; then pass "tag_commit: no answer fails"; else failure "tag_commit: no answer (rc $rc)"; fi

run rc "$work/o" "$tc" "$api" "$repo" 'macos-v1.2.3/../x'
if [ "$rc" = 64 ]; then pass "tag_commit: refuses a tag needing URL-encoding"; else failure "tag_commit: odd tag (rc $rc)"; fi

# ---------------------------------------------------------------- gitea_publish_release.sh
pr="$here/gitea_publish_release.sh"
printf 'notes\n' > "$work/files/notes.md"
printf 'zip bytes %s\n' "$RANDOM" > "$work/files/a-unsigned.zip"
head -c 70000 /dev/urandom > "$work/files/a-unsigned.pkg"
printf 'sums\n' > "$work/files/a-unsigned.sha256"
files=("$work/files/a-unsigned.zip" "$work/files/a-unsigned.pkg" "$work/files/a-unsigned.sha256")
publish() { GITEA_TOKEN="$token" "$pr" "$@"; }

set_state '{}' '[]'
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 0 ] && [ "$(jq -r '.tags["macos-v1.2.3"]' "$state")" = "$sha_a" ] \
  && [ "$(release_field macos-v1.2.3 .prerelease)" = true ] \
  && [ "$(release_field macos-v1.2.3 '.assets | map(.name) | sort | join(",")')" = "a-unsigned.pkg,a-unsigned.sha256,a-unsigned.zip" ] \
  && [ "$(release_field macos-v1.2.3 '.assets[] | select(.name == "a-unsigned.pkg") | .size')" = 70000 ]; then
  pass "publish: fresh run tags, creates a pre-release and uploads three files"
else
  failure "publish: fresh run (rc $rc): $(cat "$work/o.err")"
fi

: > "$log"
printf 'zip bytes, rebuilt\n' > "$work/files/a-unsigned.zip"
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 0 ] && [ "$(release_field macos-v1.2.3 '.assets | length')" = 3 ] && [ "$(grep -c '^DELETE ' "$log")" = 3 ] \
  && ! grep -q '^POST .*/releases$' "$log" \
  && [ "$(release_field macos-v1.2.3 '.assets[] | select(.name == "a-unsigned.zip") | .size')" = "$(stat -f %z "$work/files/a-unsigned.zip")" ]; then
  pass "publish: rerun reuses the release and replaces same-named files"
else
  failure "publish: rerun (rc $rc): $(cat "$work/o.err")"
fi

set_state '{"macos-v1.2.3": "'"$sha_b"'"}' '[]'
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q "names $sha_b, not $sha_a" "$work/o.err"; then pass "publish: tag at another commit writes nothing"; else failure "publish: tag at another commit (rc $rc, writes $(writes))"; fi

set_state '{}' '[]' '{"tag_post_race": "'"$sha_b"'"}'
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 1 ] && [ "$(writes)" = 1 ] && grep -q '^POST .*/tags ' "$log" && [ "$(jq '.releases | length' "$state")" = 0 ]; then
  pass "publish: tag created at another commit mid-run: no release, no upload"
else
  failure "publish: race (rc $rc, writes $(writes))"
fi

set_state '{}' '[]' '{"tag_get": {"status": 401, "body": {"message": "token is required"}}}'
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ]; then pass "publish: failed tag lookup (401) writes nothing"; else failure "publish: 401 lookup (rc $rc, writes $(writes))"; fi

run rc "$work/o" publish --prerelease "$dead_api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 1 ]; then pass "publish: no answer fails"; else failure "publish: no answer (rc $rc)"; fi

final_release='[{"id": 7, "tag_name": "macos-v1.2.3", "name": "DICOM Browser 1.2.3 (macOS)", "body": "", "draft": false, "prerelease": false, "assets": []}]'
set_state '{"macos-v1.2.3": "'"$sha_a"'"}' "$final_release"
run rc "$work/o" publish --prerelease "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[@]}"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q 'not a pre-release' "$work/o.err"; then pass "publish --prerelease: refuses a published release, writes nothing"; else failure "publish: published release (rc $rc, writes $(writes))"; fi

set_state '{}' '[]'
run rc "$work/o" publish "$api" "$repo" macos-v1.2.3 "$sha_a" "T" "$work/files/notes.md" "${files[0]}"
if [ "$rc" = 0 ] && [ "$(release_field macos-v1.2.3 .prerelease)" = false ]; then pass "publish: without --prerelease the release is not one"; else failure "publish: no --prerelease (rc $rc)"; fi

# ---------------------------------------------------------------- sign_release_on_studio.sh
st="$here/sign_release_on_studio.sh"
version=4.5.6
tag="macos-v$version"
base="DICOM-Browser-$version-macos-arm64"

# A stand-in unsigned build: a minimal arm64 app with the real identifier, sealed ad hoc as bundle.sh does.
make_app() { # <dir> <version>
  local app="$1/DICOM Browser.app"
  mkdir -p "$app/Contents/MacOS"
  cat > "$app/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>dicom_browser</string>
  <key>CFBundleIdentifier</key><string>nz.co.sjstargetedsolutions.dicom-browser</string>
  <key>CFBundleName</key><string>DICOM Browser</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$2</string>
  <key>CFBundleVersion</key><string>$2</string>
</dict></plist>
PLIST
  printf 'int main(void) { return 0; }\n' | /usr/bin/cc -x c -arch arm64 -o "$app/Contents/MacOS/dicom_browser" -
  /usr/bin/codesign --force --sign - "$app" 2> "$1/codesign.err" || { cat "$1/codesign.err" >&2; return 1; }
}

# Builds a zip (+ .sha256) from a variant and writes a release holding them.
# <variant: good|wrong-version|extra-entry|broken-seal|bad-sum> <prerelease true|false> [faults json]
stage_release() {
  local variant="$1" pre="$2" faults="${3:-{\}}" d="$work/build-$1"
  rm -rf "$d"
  mkdir -p "$d/app"
  if [ "$variant" = wrong-version ]; then make_app "$d/app" 4.5.7; else make_app "$d/app" "$version"; fi
  if [ "$variant" = extra-entry ]; then printf 'x\n' > "$d/app/README.txt"; fi
  if [ "$variant" = broken-seal ]; then printf 'x' >> "$d/app/DICOM Browser.app/Contents/MacOS/dicom_browser"; fi
  rm -f "$d/app/codesign.err"
  (cd "$d/app" && /usr/bin/ditto -c -k . "../$base-unsigned.zip")
  (cd "$d" && shasum -a 256 "$base-unsigned.zip") > "$d/$base-unsigned.sha256"
  if [ "$variant" = bad-sum ]; then printf '%064d  %s\n' 0 "$base-unsigned.zip" > "$d/$base-unsigned.sha256"; fi
  # What the workflow run's log would print for this zip (#19).
  EXPECT=$(cd "$d" && shasum -a 256 "$base-unsigned.zip" | cut -d' ' -f1)
  local rels
  rels=$(jq -n --arg t "$tag" --argjson p "$pre" --arg z "$d/$base-unsigned.zip" --arg s "$d/$base-unsigned.sha256" \
    --arg zn "$base-unsigned.zip" --arg sn "$base-unsigned.sha256" \
    --argjson zs "$(stat -f %z "$d/$base-unsigned.zip")" --argjson ss "$(stat -f %z "$d/$base-unsigned.sha256")" \
    '[{id: 9, tag_name: $t, name: "unsigned", body: "", draft: false, prerelease: $p,
       assets: [{id: 10, name: $zn, size: $zs, file: $z}, {id: 11, name: $sn, size: $ss, file: $s}]}]')
  set_state "{\"$tag\": \"$sha_a\"}" "$rels" "$faults"
}

# Stand-in signing material and token: files that exist, hold nothing real, and are never signed with.
keys="$work/fake-signing"
mkdir -m 700 "$keys"
for f in developer_id_application.key developer_id_application.pem developer_id_installer.key developer_id_installer.pem \
  AuthKey_ABC123.p8 issuer_id.txt; do printf 'not a key\n' > "$keys/$f"; done
(umask 077 && printf '%s\n' "$token" > "$work/token")
studio() { # runs the tool with a private TMPDIR, so a kept work directory lands inside $work
  TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" --expect-sha256 "$EXPECT" "$@"
}

stage_release good true
for args in "--help" "-h"; do
  run rc "$work/o" studio "$args"
  if [ "$rc" = 0 ] && grep -q '^usage:' "$work/o" && [ ! -s "$log" ]; then pass "studio: $args prints usage, exit 0, no request"; else failure "studio: $args (rc $rc)"; fi
done
for args in "--token abc $tag" "" "macos-1.2.3" "v4.5.6" "$tag $tag" "--publish --ad-hoc $tag" "--api" "--api http://evil.example/x $tag"; do
  # shellcheck disable=SC2086 # the argument lists are split on purpose
  run rc "$work/o" studio $args
  if [ "$rc" = 64 ] && [ ! -s "$log" ]; then pass "studio: refuses \"$args\" with 64, no request"; else failure "studio: \"$args\" (rc $rc, $(cat "$work/o.err"))"; fi
done

run rc "$work/o" env -u GITEA_TOKEN_FILE TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" "$tag"
if [ "$rc" = 64 ] && [ ! -s "$log" ] && grep -q 'expect-sha256' "$work/o.err"; then pass "studio: no --expect-sha256 refused with 64, no request"; else failure "studio: no --expect-sha256 (rc $rc)"; fi
run rc "$work/o" env -u GITEA_TOKEN_FILE TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" --expect-sha256 ABC "$tag"
if [ "$rc" = 64 ] && [ ! -s "$log" ]; then pass "studio: malformed --expect-sha256 refused with 64, no request"; else failure "studio: malformed --expect-sha256 (rc $rc)"; fi

run rc "$work/o" env -u GITEA_TOKEN_FILE TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" --expect-sha256 "$EXPECT" "$tag"
if [ "$rc" = 1 ] && [ ! -s "$log" ] && grep -q 'GITEA_TOKEN_FILE' "$work/o.err"; then pass "studio: no GITEA_TOKEN_FILE refused before any request"; else failure "studio: no token file (rc $rc)"; fi

cp "$work/token" "$work/token-open"
chmod 644 "$work/token-open"
run rc "$work/o" env GITEA_TOKEN_FILE="$work/token-open" TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" --expect-sha256 "$EXPECT" "$tag"
if [ "$rc" = 1 ] && [ ! -s "$log" ] && grep -q 'readable by group or others' "$work/o.err"; then pass "studio: world-readable token file refused"; else failure "studio: open token file (rc $rc)"; fi

mkdir -m 700 "$work/empty-signing"
run rc "$work/o" env GITEA_TOKEN_FILE="$work/token" TMPDIR="$work/tmp" SIGNING_DIR="$work/empty-signing" "$st" --api "$api" --repo "$repo" --expect-sha256 "$EXPECT" "$tag"
if [ "$rc" = 1 ] && [ ! -s "$log" ] && grep -q 'AuthKey_' "$work/o.err"; then pass "studio: missing signing files refused before any request"; else failure "studio: no keys (rc $rc)"; fi

stage_release good false
run rc "$work/o" env GITEA_TOKEN_FILE="$work/token" TMPDIR="$work/tmp" SIGNING_DIR="$keys" "$st" --api "$api" --repo "$repo" --expect-sha256 "$EXPECT" "$tag"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q 'not a pre-release' "$work/o.err"; then pass "studio: published release refused (keys mode), writes nothing"; else failure "studio: published release (rc $rc, $(cat "$work/o.err"))"; fi

set_state '{}' '[]'
run rc "$work/o" studio --ad-hoc "$tag"
if [ "$rc" = 1 ] && grep -q 'does not exist' "$work/o.err"; then pass "studio: missing tag refused"; else failure "studio: missing tag (rc $rc)"; fi

set_state "{\"$tag\": \"$sha_a\"}" '[]'
run rc "$work/o" studio --ad-hoc "$tag"
if [ "$rc" = 1 ] && grep -q 'has no release' "$work/o.err"; then pass "studio: tag without a release refused"; else failure "studio: no release (rc $rc)"; fi

stage_release good true
jq --arg t "$tag" --arg s "$sha_b" '.tags[$t] = $s' "$state" > "$state.new" && mv "$state.new" "$state"
run rc "$work/o" studio --ad-hoc "$tag"
if [ "$rc" = 1 ] && grep -q 'does not have' "$work/o.err"; then pass "studio: commit absent from this clone refused"; else failure "studio: unknown commit (rc $rc, $(cat "$work/o.err"))"; fi

for case in "bad-sum|sha256" "wrong-version|says version 4.5.7" "extra-entry|exactly" "broken-seal|seal is broken"; do
  stage_release "${case%%|*}" true
  run rc "$work/o" studio --ad-hoc "$tag"
  if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q "${case#*|}" "$work/o.err"; then pass "studio: ${case%%|*} refused"; else failure "studio: ${case%%|*} (rc $rc, $(cat "$work/o.err"))"; fi
done

stage_release good true '{"download_flip": true}'
run rc "$work/o" studio --ad-hoc "$tag"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q 'sha256' "$work/o.err"; then pass "studio: download corrupted in transit refused"; else failure "studio: corrupted download (rc $rc)"; fi

# #19: a zip that matches the release's own checksum but not the workflow log's is refused.
stage_release good true
good_expect=$EXPECT
EXPECT=$(printf '%064d' 7)
run rc "$work/o" studio --ad-hoc "$tag"
EXPECT=$good_expect
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q "workflow run's log" "$work/o.err"; then pass "studio: zip not matching --expect-sha256 refused, writes nothing"; else failure "studio: --expect-sha256 mismatch (rc $rc, $(cat "$work/o.err"))"; fi

# #20: an untracked file under installer/ would ship in the pkg, so it is refused.
stray="$clone/tools/macos/installer/remove-previous/zz-stray-test-$$"
printf 'stray\n' > "$stray"
run rc "$work/o" studio --ad-hoc "$tag"
rm -f "$stray"
if [ "$rc" = 1 ] && [ "$(writes)" = 0 ] && grep -q 'untracked or ignored' "$work/o.err"; then pass "studio: untracked file under installer/ refused"; else failure "studio: untracked file (rc $rc, $(cat "$work/o.err"))"; fi

# Positive control: the same pipeline with a good build gets all the way through.
stage_release good true
run rc "$work/o" studio --ad-hoc --keep-work "$tag"
kept=$(sed -n 's/^work directory kept: //p' "$work/o.err")
app_kept="$kept/pkgroot/target/macos/DICOM Browser.app"
why=""
[ "$rc" = 0 ] || why="$why rc=$rc;"
[ "$(writes)" = 0 ] || why="$why writes=$(writes);"
grep -q 'NOT uploaded' "$work/o" || why="$why no 'NOT uploaded' line;"
[ -n "$kept" ] || why="$why no kept work directory;"
[ -f "$kept/out/$base.zip" ] || why="$why no out zip;"
[ -f "$kept/out/$base.pkg" ] || why="$why no out pkg;"
(cd "$kept/out" && shasum -a 256 -c "$base.sha256" > /dev/null) || why="$why out sha256 mismatch;"
/usr/bin/codesign --verify --strict "$app_kept" || why="$why codesign --verify failed;"
# Captured, not piped into grep -q: under pipefail an early grep exit can fail the pipeline.
display=$(/usr/bin/codesign --display --verbose=2 "$app_kept" 2>&1) || why="$why codesign --display failed;"
[[ "$display" == *"flags="*"runtime"* ]] || why="$why no hardened runtime in: $(printf '%s' "$display" | grep 'flags=');"
! grep -q 'auth=yes' "$log" || why="$why an authenticated request was made;"
if [ -z "$why" ]; then
  pass "studio: --ad-hoc downloads anonymously, checks, signs (hardened runtime), builds the package, uploads nothing"
else
  failure "studio: --ad-hoc positive control:$why stderr tail: $(tail -5 "$work/o.err")"
fi

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
