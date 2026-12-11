#!/usr/bin/env bash
# Offline drill for scripts/tap-token-expiry.sh (issue #90, ruling xg).
# Feeds response-header fixtures through --from-headers and checks the exit
# code, the "N days left" output, that the token is never printed and that gh
# is never called. Needs GNU date.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/tap-token-expiry.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export HOMEBREW_TAP_TOKEN="drill-sentinel-token"
mkdir -p "$WORK/bin"
printf '#!/bin/sh\ntouch "%s/gh-called"\nexit 0\n' "$WORK" >"$WORK/bin/gh"
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

DATE_HDR="Fri, 11 Dec 2026 12:00:00 GMT"
NOW="$(date -u -d "$DATE_HDR" +%s)"

# exp_header DAYS FORM -> expiration header value DAYS days after Date
exp_header() {
  local e=$((NOW + $1 * 86400))
  case "$2" in
    utc) date -u -d "@$e" '+%Y-%m-%d %H:%M:%S UTC' ;;
    p0000) date -u -d "@$e" '+%Y-%m-%d %H:%M:%S +0000' ;;
    p0100) TZ=Etc/GMT-1 date -d "@$e" '+%Y-%m-%d %H:%M:%S %z' ;;
  esac
}

# fixture NAME STATUS [EXPIRATION] -> path of a header file (CRLF, like curl)
fixture() {
  local f="$WORK/$1.headers"
  {
    printf 'HTTP/2 %s\r\n' "$2"
    printf 'date: %s\r\n' "$DATE_HDR"
    printf 'content-type: application/json; charset=utf-8\r\n'
    [ $# -ge 3 ] && printf 'github-authentication-token-expiration: %s\r\n' "$3"
    printf 'x-github-request-id: DRILL\r\n\r\n'
  } >"$f"
  echo "$f"
}

fails=0
# check NAME EXPECTED_EXIT EXPECTED_DAYS(or -) FIXTURE
check() {
  local name="$1" want="$2" days="$3" f="$4" out rc ok=1
  rm -f "$WORK/gh-called"
  out="$(bash "$SCRIPT" --from-headers "$f" 2>&1)"
  rc=$?
  [ "$rc" -eq "$want" ] || ok=0
  [[ "$out" == *"$HOMEBREW_TAP_TOKEN"* ]] && ok=0
  [ -e "$WORK/gh-called" ] && ok=0
  [ "$days" = "-" ] || [[ "$out" == *"$days days left"* ]] || ok=0
  if [ "$ok" -eq 1 ]; then
    echo "PASS $name (exit $rc)"
  else
    echo "FAIL $name: want exit $want, got $rc; output: $out"
    fails=$((fails + 1))
  fi
}

check "95 days left (UTC)"      0 95 "$(fixture d95 200 "$(exp_header 95 utc)")"
check "30 days left (+0000)"    0 30 "$(fixture d30 200 "$(exp_header 30 p0000)")"
check "11 days left (+0100)"    0 11 "$(fixture d11 200 "$(exp_header 11 p0100)")"
check "10 days left"            1 10 "$(fixture d10 200 "$(exp_header 10 utc)")"
check "3 days left"             1 3  "$(fixture d3 200 "$(exp_header 3 p0100)")"
check "expiration header missing" 2 - "$(fixture missing 200)"
check "expiration unparsable"   2 -  "$(fixture junk 200 "tomorrow")"
check "expiry equal to Date"    2 -  "$(fixture equal 200 "$(exp_header 0 utc)")"
check "HTTP 401"                2 -  "$(fixture h401 401 "$(exp_header 95 utc)")"

# stdin form of --from-headers
rm -f "$WORK/gh-called"
out="$(bash "$SCRIPT" --from-headers - <"$WORK/d95.headers" 2>&1)"
if [ $? -eq 0 ] && [[ "$out" == *"95 days left"* ]]; then
  echo "PASS stdin (-)"
else
  echo "FAIL stdin (-): $out"
  fails=$((fails + 1))
fi

if [ "$fails" -ne 0 ]; then
  echo "tap-token-expiry drill: $fails case(s) FAILED"
  exit 1
fi
echo "tap-token-expiry drill: all cases passed"
