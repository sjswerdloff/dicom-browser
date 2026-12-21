# shellcheck shell=bash
# Sourced by gitea_tag_commit.sh, gitea_publish_release.sh and sign_release_on_studio.sh. Not run
# on its own.
#
# gitea_api METHOD URL [curl args...]
#   Sets GITEA_HTTP (the status code) and GITEA_BODY (a file holding the response body).
#   Fails (returns 1, with curl's error) only when no HTTP answer came back at all; the caller
#   decides what each status means. The token, from GITEA_TOKEN if set at the time of the call,
#   goes to curl in a header file, never on the command line (argv is visible to every user on the
#   host). Unset GITEA_TOKEN and the request is anonymous.

gitea_api_tmp=""

gitea_api_init() {
  [ -n "$gitea_api_tmp" ] && return 0
  gitea_api_tmp=$(umask 077 && /usr/bin/mktemp -d "${TMPDIR:-/tmp}/gitea_api.XXXXXX")
  # Every caller sources this, sets -e, and exits through here. A caller with its own EXIT trap
  # calls gitea_api_cleanup from it instead.
  trap gitea_api_cleanup EXIT
}

gitea_api_cleanup() {
  if [ -n "$gitea_api_tmp" ]; then
    /bin/rm -rf "$gitea_api_tmp"
  fi
}

gitea_api() {
  local method="$1" url="$2"
  shift 2
  gitea_api_init
  # printf is a builtin: the token reaches the file without appearing in any argv.
  if [ -n "${GITEA_TOKEN:-}" ]; then
    (umask 077 && printf 'Authorization: token %s\n' "$GITEA_TOKEN" > "$gitea_api_tmp/headers")
  else
    : > "$gitea_api_tmp/headers"
  fi
  GITEA_BODY="$gitea_api_tmp/body"
  : > "$GITEA_BODY"
  local err
  # shellcheck disable=SC2034 # GITEA_HTTP is read by the scripts that source this file
  if ! GITEA_HTTP=$(/usr/bin/curl -sS -X "$method" -H "@$gitea_api_tmp/headers" -H 'Accept: application/json' \
    -o "$GITEA_BODY" -w '%{http_code}' "$@" "$url" 2> "$gitea_api_tmp/curl.err"); then
    err=$(cat "$gitea_api_tmp/curl.err")
    echo "gitea_api: $method $url: no answer: $err" >&2
    return 1
  fi
}

# The "message" field of an error body, or the raw body if it is not JSON with one.
gitea_api_message() {
  local msg
  # jq's own error is dropped on purpose: when the body is not JSON, the raw body (printed below) says more.
  if msg=$(/usr/bin/jq -er '.message' "$GITEA_BODY" 2> /dev/null); then
    printf '%s' "$msg"
  else
    cat "$GITEA_BODY"
  fi
}

# Refuse anything that would need URL-encoding, so a name is always used exactly as given.
gitea_require_plain_name() {
  local what="$1" value="$2"
  [[ "$value" =~ ^[A-Za-z0-9._+-]+$ ]] || {
    echo "refusing $what \"$value\": only letters, digits and . _ + - are allowed" >&2
    return 1
  }
}

# gitea_release_by_tag <api> <repo> <tag>
#   Returns 0 with the release JSON in GITEA_BODY (and its id in GITEA_RELEASE_ID), 2 when Gitea
#   answers 404 (no release for this tag; call it only after a tag lookup has proved the repository
#   answers, since Gitea's body is a bare "not found" either way), 1 on anything else.
gitea_release_by_tag() {
  local api="$1" repo="$2" tag="$3"
  gitea_api GET "$api/repos/$repo/releases/tags/$tag" || return 1
  case "$GITEA_HTTP" in
    200) ;;
    404) return 2 ;;
    *)
      echo "looking up the release for $tag: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
      return 1
      ;;
  esac
  GITEA_RELEASE_ID=$(/usr/bin/jq -er '.id' "$GITEA_BODY") || {
    echo "release answer for $tag without .id: $(cat "$GITEA_BODY")" >&2
    return 1
  }
  [[ "$GITEA_RELEASE_ID" =~ ^[0-9]+$ ]] || {
    echo "release id \"$GITEA_RELEASE_ID\" is not a number" >&2
    return 1
  }
}

# gitea_upload_assets <api> <repo> <release id> <file>...
#   Uploads each file to the release, replacing any asset of the same name first, and checks the
#   size Gitea recorded. Needs GITEA_TOKEN. Returns 1 on the first failure, saying what failed.
gitea_upload_assets() {
  local api="$1" repo="$2" release_id="$3"
  shift 3
  local f name old old_ids size got
  for f in "$@"; do
    name=$(basename "$f")
    gitea_require_plain_name "file name" "$name" || return 1
    gitea_api GET "$api/repos/$repo/releases/$release_id/assets" || return 1
    [ "$GITEA_HTTP" = 200 ] || {
      echo "listing the release's files: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
      return 1
    }
    old_ids=$(/usr/bin/jq -r --arg n "$name" '.[] | select(.name == $n) | .id' "$GITEA_BODY")
    for old in $old_ids; do
      gitea_api DELETE "$api/repos/$repo/releases/$release_id/assets/$old" || return 1
      [ "$GITEA_HTTP" = 204 ] || {
        echo "removing the old $name (asset $old): HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
        return 1
      }
      echo "removed the old $name (asset $old)"
    done
    gitea_api POST "$api/repos/$repo/releases/$release_id/assets?name=$name" -F "attachment=@$f" || return 1
    [ "$GITEA_HTTP" = 201 ] || {
      echo "uploading $name: HTTP $GITEA_HTTP \"$(gitea_api_message)\"" >&2
      return 1
    }
    size=$(/usr/bin/stat -f %z "$f")
    got=$(/usr/bin/jq -r '.size' "$GITEA_BODY")
    [ "$got" = "$size" ] || {
      echo "$name: Gitea recorded $got bytes, the file has $size" >&2
      return 1
    }
    echo "uploaded $name ($size bytes)"
  done
}
