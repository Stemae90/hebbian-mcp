#!/usr/bin/env bash
# Warn before HOMEBREW_TAP_TOKEN (90-day fine-grained PAT, ruling xg) expires.
#
# Live mode (no argument): GET the homebrew-tap repo with HOMEBREW_TAP_TOKEN
# and read the github-authentication-token-expiration response header. With
# 10 days or fewer left it opens or updates ONE issue (gh, GH_TOKEN from env)
# and exits 1.
#
# Offline mode: --from-headers FILE (or - for stdin) parses saved response
# headers instead and never calls gh or the network (used by the drill).
#
# "Now" is the response Date header in both modes. Exit codes:
#   0  more than 10 days left
#   1  10 days or fewer left (issue opened/updated in live mode)
#   2  cannot tell: non-200, missing/unparsable header, expiry within 1 minute
#      of Date (fine-grained header bug, go-github#3708), curl or usage error
#
# Never prints the token. Needs GNU date (ubuntu runners), not BSD/macOS date.
set -euo pipefail

TAP_API_URL="https://api.github.com/repos/hebbianvault/homebrew-tap"
WARN_DAYS=10
ISSUE_PREFIX="HOMEBREW_TAP_TOKEN expires in"

die() {
  echo "tap-token-expiry: FAIL: $*" >&2
  exit 2
}

headers_file=""
live=1
case "${1:-}" in
  "") ;;
  --from-headers)
    [ $# -eq 2 ] || die "usage: $0 [--from-headers FILE|-]"
    headers_file="$2"
    live=0
    ;;
  *) die "usage: $0 [--from-headers FILE|-]" ;;
esac

if [ "$live" -eq 1 ]; then
  [ -n "${HOMEBREW_TAP_TOKEN:-}" ] || die "HOMEBREW_TAP_TOKEN is not set"
  # The Authorization header goes through a process substitution so the token
  # never appears in curl's argv.
  if ! headers="$(curl -sS --max-time 30 -D - -o /dev/null \
      -H 'Accept: application/vnd.github+json' \
      -H @<(printf 'Authorization: Bearer %s\n' "$HOMEBREW_TAP_TOKEN") \
      "$TAP_API_URL")"; then
    die "request to $TAP_API_URL failed (curl error above)"
  fi
elif [ "$headers_file" = "-" ]; then
  headers="$(cat)"
else
  [ -r "$headers_file" ] || die "cannot read $headers_file"
  headers="$(cat "$headers_file")"
fi
headers="${headers//$'\r'/}"

# awk reads all input (no early exit) so printf never hits SIGPIPE under pipefail.
status="$(printf '%s\n' "$headers" | awk '/^HTTP\// && !seen { print $2; seen = 1 }')"
[ -n "$status" ] || die "no HTTP status line in the response"
[ "$status" = "200" ] || die "HTTP $status from $TAP_API_URL (token revoked, expired or lacks access?)"

# Header names are case-insensitive (HTTP/2 sends them lowercase).
header_value() {
  printf '%s\n' "$headers" | awk -v name="$1" '
    { i = index($0, ":") }
    i > 0 && !seen && tolower(substr($0, 1, i - 1)) == name {
      v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); print v; seen = 1
    }'
}

exp_raw="$(header_value github-authentication-token-expiration)"
[ -n "$exp_raw" ] || die "github-authentication-token-expiration header missing (token without expiry or not a PAT?)"
# Validate the shape before date -d, which would also accept "tomorrow" etc.
exp_re='^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} (UTC|[+-][0-9]{4})$'
[[ "$exp_raw" =~ $exp_re ]] || die "unparsable github-authentication-token-expiration header: '$exp_raw'"
exp_epoch="$(date -u -d "$exp_raw" +%s 2>/dev/null)" \
  || die "unparsable github-authentication-token-expiration header: '$exp_raw'"

date_raw="$(header_value date)"
[ -n "$date_raw" ] || die "Date header missing"
now_epoch="$(date -u -d "$date_raw" +%s 2>/dev/null)" || die "unparsable Date header: '$date_raw'"

secs_left=$((exp_epoch - now_epoch))
[ "$secs_left" -gt 60 ] \
  || die "token expiry ($exp_raw) is within 1 minute of Date ($date_raw): expired, or the fine-grained header bug (go-github#3708)"

days_left=$((secs_left / 86400))
exp_date="$(date -u -d "@$exp_epoch" +%Y-%m-%d)"

if [ "$days_left" -gt "$WARN_DAYS" ]; then
  echo "HOMEBREW_TAP_TOKEN: $days_left days left, expires $exp_date"
  exit 0
fi

echo "tap-token-expiry: FAIL: HOMEBREW_TAP_TOKEN: $days_left days left, expires $exp_date (rotate at day 80, ruling xg)" >&2
[ "$live" -eq 1 ] || exit 1

repo="${GITHUB_REPOSITORY:-hebbianvault/hebbian-mcp}"
title="$ISSUE_PREFIX $days_left days"
body="The 90-day fine-grained \`HOMEBREW_TAP_TOKEN\` (homebrew-tap only, Contents read/write) has **$days_left days left** and expires on **$exp_date** (UTC).

Rotate it before then: create a new fine-grained PAT with the same scope, store it in Infisical and update the \`HOMEBREW_TAP_TOKEN\` secret. If it lapses, the release formula bump fails and Homebrew users stay on an old version (see #76).

Ruling: \`RULING-homebrew-a-90-day-tap-token-20261127.md\` (xg). Opened by \`scripts/tap-token-expiry.sh\`; it updates this issue daily until the token is rotated."

if ! existing="$(gh issue list --repo "$repo" --state open \
    --search "in:title \"$ISSUE_PREFIX\"" --json number,title \
    --jq "[.[] | select(.title | startswith(\"$ISSUE_PREFIX\"))][0].number // empty")"; then
  echo "tap-token-expiry: FAIL: could not list issues in $repo" >&2
  exit 1
fi

if [ -n "$existing" ]; then
  if gh issue edit "$existing" --repo "$repo" --title "$title" --body "$body" >/dev/null; then
    echo "Updated issue #$existing: $title"
  else
    echo "tap-token-expiry: FAIL: could not update issue #$existing in $repo" >&2
  fi
else
  gh issue create --repo "$repo" --title "$title" --body "$body" --label lane:product \
    || echo "tap-token-expiry: FAIL: could not create the issue in $repo" >&2
fi
exit 1
