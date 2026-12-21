# shellcheck shell=bash
# Sourced by gitea_tag_commit.sh and gitea_publish_release.sh. Not run on its own.
#
# gitea_api METHOD URL [curl args...]
#   Sets GITEA_HTTP (the status code) and GITEA_BODY (a file holding the response body).
#   Fails (returns 1, with curl's error) only when no HTTP answer came back at all; the caller
#   decides what each status means. The token, from GITEA_TOKEN if set, goes to curl in a
#   header file, never on the command line (argv is visible to every user on the host).

gitea_api_tmp=""

gitea_api_init() {
  [ -n "$gitea_api_tmp" ] && return 0
  gitea_api_tmp=$(umask 077 && /usr/bin/mktemp -d "${TMPDIR:-/tmp}/gitea_api.XXXXXX")
  # Every caller sources this, sets -e, and exits through here.
  trap 'rm -rf "$gitea_api_tmp"' EXIT
  : > "$gitea_api_tmp/headers"
  if [ -n "${GITEA_TOKEN:-}" ]; then
    printf 'Authorization: token %s\n' "$GITEA_TOKEN" > "$gitea_api_tmp/headers"
  fi
}

gitea_api() {
  local method="$1" url="$2"
  shift 2
  gitea_api_init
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
