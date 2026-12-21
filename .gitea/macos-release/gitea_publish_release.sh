#!/usr/bin/env bash
# Tag a commit on our Gitea (if the tag is absent), confirm the tag names that commit, create or
# reuse the tag's release, and upload files to it.
#
#   .gitea/macos-release/gitea_publish_release.sh [--prerelease] <api base> <owner/repo> <tag> <commit sha> <title> <notes file> <file>...
#
# Needs GITEA_TOKEN with write access to the repository's code (the tag) and releases.
#
# --prerelease  create the release marked as a pre-release, and refuse to reuse a release that is
#               not one. The release workflow uses it for the unsigned build: a release that is no
#               longer a pre-release has been signed and published by sign_release_on_studio.sh
#               --publish, and an unsigned rebuild must not be added to it.
#
# Refuses, before touching the release, when the tag names any other commit, including when it
# appeared between the workflow's first check and this one. A file whose name is already attached
# to the release is replaced: the tag names this commit, so it is a rebuild of the same code.
set -euo pipefail

usage() { echo "usage: $0 [--prerelease] <api base> <owner/repo> <tag> <commit sha> <title> <notes file> <file>..." >&2; }
prerelease=false
if [ "${1:-}" = --prerelease ]; then prerelease=true; shift; fi
[ $# -ge 7 ] || { usage; exit 64; }
api="${1%/}"
repo="$2"
tag="$3"
sha="$4"
title="$5"
notes_file="$6"
shift 6

here="$(dirname "$0")"
# shellcheck source=.gitea/macos-release/lib_gitea.sh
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
# "no release for this tag".
rc=0
gitea_release_by_tag "$api" "$repo" "$tag" || rc=$?
case "$rc" in
  0)
    is_pre=$(/usr/bin/jq -r '.prerelease' "$GITEA_BODY")
    if [ "$prerelease" = true ] && [ "$is_pre" != true ]; then
      fail "the release for $tag is not a pre-release (prerelease: $is_pre): it has been published. Not adding an unsigned build to it; bump the version."
    fi
    echo "reusing release $GITEA_RELEASE_ID for $tag"
    ;;
  2)
    payload=$(/usr/bin/jq -nc --arg t "$tag" --arg s "$sha" --arg n "$title" --rawfile b "$notes_file" \
      --argjson p "$prerelease" '{tag_name: $t, target_commitish: $s, name: $n, body: $b, draft: false, prerelease: $p}')
    gitea_api POST "$api/repos/$repo/releases" -H 'Content-Type: application/json' --data "$payload"
    [ "$GITEA_HTTP" = 201 ] || fail "creating the release for $tag: HTTP $GITEA_HTTP \"$(gitea_api_message)\""
    GITEA_RELEASE_ID=$(/usr/bin/jq -er '.id' "$GITEA_BODY") || fail "release answer without .id: $(cat "$GITEA_BODY")"
    [[ "$GITEA_RELEASE_ID" =~ ^[0-9]+$ ]] || fail "release id \"$GITEA_RELEASE_ID\" is not a number"
    echo "created release $GITEA_RELEASE_ID for $tag (prerelease: $prerelease)"
    ;;
  *) fail "could not look up the release for $tag" ;;
esac
release_url=$(/usr/bin/jq -r '.html_url // ""' "$GITEA_BODY")
release_id="$GITEA_RELEASE_ID"

# 3. The files: replace any of the same name, upload, and check the size Gitea recorded.
gitea_upload_assets "$api" "$repo" "$release_id" "$@" || fail "uploading to release $release_id"

echo "published: ${release_url:-release $release_id}"
