#!/usr/bin/env bash
# Tag a commit on our Gitea (if the tag is absent), confirm the tag names that commit, create or
# reuse the tag's release, and upload files to it.
#
#   tools/macos/gitea_publish_release.sh <api base> <owner/repo> <tag> <commit sha> <title> <notes file> <file>...
#
# Needs GITEA_TOKEN with write access to the repository's code (the tag) and releases.
#
# Refuses, before touching the release, when the tag names any other commit, including when it
# appeared between the workflow's first check and this one. A file whose name is already attached
# to the release is replaced: the tag names this commit, so it is a rebuild of the same code.
set -euo pipefail

[ $# -ge 7 ] || { echo "usage: $0 <api base> <owner/repo> <tag> <commit sha> <title> <notes file> <file>..." >&2; exit 64; }
api="${1%/}"
repo="$2"
tag="$3"
sha="$4"
title="$5"
notes_file="$6"
shift 6

here="$(dirname "$0")"
# shellcheck source=tools/macos/lib_gitea.sh
. "$here/lib_gitea.sh"

fail() {
  echo "gitea_publish_release: FAILED: $*" >&2
  exit 1
}

[[ "$sha" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || fail "\"$sha\" is not a full commit id"
gitea_require_plain_name tag "$tag" || exit 64
[ -f "$notes_file" ] || fail "no notes file $notes_file"
for f in "$@"; do
  [ -f "$f" ] || fail "no such file: $f"
  gitea_require_plain_name "file name" "$(basename "$f")" || exit 64
done

# 1. The tag: create it if absent, then read it back whatever happened.
tagged=$("$here/gitea_tag_commit.sh" "$api" "$repo" "$tag")
if [ -z "$tagged" ]; then
  payload=$(/usr/bin/jq -nc --arg t "$tag" --arg s "$sha" '{tag_name: $t, target: $s}')
  gitea_api POST "$api/repos/$repo/tags" -H 'Content-Type: application/json' --data "$payload"
  if [ "$GITEA_HTTP" = 201 ]; then
    echo "created tag $tag at $sha"
  else
    # Someone may have created it meanwhile; the read-back below decides. Say what happened.
    echo "creating tag $tag: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
  fi
  tagged=$("$here/gitea_tag_commit.sh" "$api" "$repo" "$tag")
fi
[ "$tagged" = "$sha" ] || fail "$tag names ${tagged:-nothing}, not $sha. Not publishing."
echo "$tag names $sha"

# 2. The release. The tag lookup above has just proved the repository answers, so a 404 here is
# "no release for this tag" (Gitea's body is a bare "not found" either way).
gitea_api GET "$api/repos/$repo/releases/tags/$tag"
case "$GITEA_HTTP" in
  200) ;;
  404)
    payload=$(/usr/bin/jq -nc --arg t "$tag" --arg s "$sha" --arg n "$title" --rawfile b "$notes_file" \
      '{tag_name: $t, target_commitish: $s, name: $n, body: $b, draft: false, prerelease: false}')
    gitea_api POST "$api/repos/$repo/releases" -H 'Content-Type: application/json' --data "$payload"
    [ "$GITEA_HTTP" = 201 ] || fail "creating the release for $tag: HTTP $GITEA_HTTP \"$(gitea_api_message)\""
    echo "created release for $tag"
    ;;
  *) fail "looking up the release for $tag: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" ;;
esac
release_id=$(/usr/bin/jq -er '.id' "$GITEA_BODY") || fail "release answer without .id: $(cat "$GITEA_BODY")"
release_url=$(/usr/bin/jq -r '.html_url // ""' "$GITEA_BODY")
[[ "$release_id" =~ ^[0-9]+$ ]] || fail "release id \"$release_id\" is not a number"

# 3. The files: replace any of the same name, upload, and check the size Gitea recorded.
for f in "$@"; do
  name=$(basename "$f")
  gitea_api GET "$api/repos/$repo/releases/$release_id/assets"
  [ "$GITEA_HTTP" = 200 ] || fail "listing the release's files: HTTP $GITEA_HTTP \"$(gitea_api_message)\""
  old_ids=$(/usr/bin/jq -r --arg n "$name" '.[] | select(.name == $n) | .id' "$GITEA_BODY")
  for old in $old_ids; do
    gitea_api DELETE "$api/repos/$repo/releases/$release_id/assets/$old"
    [ "$GITEA_HTTP" = 204 ] || fail "removing the old $name (asset $old): HTTP $GITEA_HTTP \"$(gitea_api_message)\""
    echo "removed the old $name (asset $old)"
  done
  gitea_api POST "$api/repos/$repo/releases/$release_id/assets?name=$name" -F "attachment=@$f"
  [ "$GITEA_HTTP" = 201 ] || fail "uploading $name: HTTP $GITEA_HTTP \"$(gitea_api_message)\""
  size=$(/usr/bin/stat -f %z "$f")
  got=$(/usr/bin/jq -r '.size' "$GITEA_BODY")
  [ "$got" = "$size" ] || fail "$name: Gitea recorded $got bytes, the file has $size"
  echo "uploaded $name ($size bytes)"
done

echo "published: ${release_url:-release $release_id}"
