#!/usr/bin/env bash
# Print the commit a tag names on our Gitea, or nothing if the tag does not exist.
#
#   .gitea/macos-release/gitea_tag_commit.sh <api base, e.g. http://gitea-server:3000/api/v1> <owner/repo> <tag>
#
# GITEA_TOKEN, if set, authenticates the request (a private repository needs it).
#
# Empty output means exactly one answer: HTTP 404 with the message "tag doesn't exist: <tag>".
# Measured on Gitea 28.1.0 (21 Dec 2026), GET /repos/{owner}/{repo}/tags/{tag}:
#   missing tag   404 {"message":"tag doesn't exist: <tag>", ...}
#   missing repo  404 {"message":"not found", ...}
#   existing tag  200, .commit.sha = the commit (for an annotated tag, .id is the tag object and
#                 .commit.sha is still the commit)
# Anything else (a missing repository, auth, 5xx, no answer) exits 1 with the status and Gitea's
# message, so a caller never mistakes "couldn't ask" for "no such tag".
set -euo pipefail

[ $# -eq 3 ] || { echo "usage: $0 <api base> <owner/repo> <tag>" >&2; exit 64; }
api="${1%/}"
repo="$2"
tag="$3"

# shellcheck source=.gitea/macos-release/lib_gitea.sh
. "$(dirname "$0")/lib_gitea.sh"

[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "refusing repository \"$repo\"" >&2; exit 64; }
gitea_require_plain_name tag "$tag" || exit 64

gitea_api GET "$api/repos/$repo/tags/$tag"
case "$GITEA_HTTP" in
  200)
    sha=$(/usr/bin/jq -er '.commit.sha' "$GITEA_BODY") || {
      echo "gitea_tag_commit: $tag in $repo: HTTP 200 without .commit.sha: $(cat "$GITEA_BODY")" >&2
      exit 1
    }
    [[ "$sha" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || {
      echo "gitea_tag_commit: $tag in $repo: \"$sha\" is not a commit id" >&2
      exit 1
    }
    printf '%s\n' "$sha"
    ;;
  404)
    msg=$(gitea_api_message)
    if [ "$msg" = "tag doesn't exist: $tag" ]; then
      exit 0
    fi
    echo "gitea_tag_commit: looking up $tag in $repo: HTTP 404 \"$msg\" (not the missing-tag answer)" >&2
    exit 1
    ;;
  *)
    echo "gitea_tag_commit: looking up $tag in $repo: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
    exit 1
    ;;
esac
