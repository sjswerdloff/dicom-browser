#!/usr/bin/env bash
# Print the commit a tag names on GitHub, or nothing if the tag doesn't exist.
#
#   tools/macos/tag_commit.sh <owner/repo> <tag>
#
# Empty output means only GitHub's answer for a missing tag (HTTP 422 "No commit found"). Any other failure (auth, rate limit, 5xx,
# network) exits non-zero with gh's own error, so a caller never mistakes
# "couldn't ask" for "no such tag". Needs GH_TOKEN.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <owner/repo> <tag>" >&2; exit 2; }
repo="$1"
tag="$2"

if sha=$(gh api "repos/$repo/commits/refs/tags/$tag" --jq .sha 2> "${TMPDIR:-/tmp}/tag_commit.err.$$"); then
  rm -f "${TMPDIR:-/tmp}/tag_commit.err.$$"
  printf '%s\n' "$sha"
  exit 0
fi
err=$(cat "${TMPDIR:-/tmp}/tag_commit.err.$$")
rm -f "${TMPDIR:-/tmp}/tag_commit.err.$$"
case "$err" in
  *"No commit found"*"HTTP 422"*) exit 0 ;; # no such tag (measured: a missing repo is 404)
esac
echo "tag_commit.sh: looking up $tag in $repo failed: $err" >&2
exit 1
