#!/bin/sh
# bdus-uptime.sh — is the site reachable? Run it on ANOTHER machine than the app VM
# (for instance the proxy VM). Needs only sh and curl.
#
#   bdus-uptime.sh            check every address once (run by cron)
#   bdus-uptime.sh test       send a test message
#
# Configuration, in ~/bdus-uptime.conf (or the file named by BDUS_UPTIME_CONF):
#   URLS="https://<public-host>/api/new-app/status https://<other-host>/api/new-app/status"
#   NOTIFY_URL="https://ntfy.sh/<your-topic>"
#   CURL_OPTS=""              # optional, e.g. "--resolve <host>:443:127.0.0.1"
#
# One message when an address fails twice in a row, one when it answers again.
# A message that cannot be sent is tried again at the next run.
set -u

CONF="${BDUS_UPTIME_CONF:-$HOME/bdus-uptime.conf}"
[ -r "$CONF" ] || { echo "bdus-uptime: no configuration at $CONF" >&2; exit 2; }
URLS=""; NOTIFY_URL=""; CURL_OPTS=""
# shellcheck disable=SC1090
. "$CONF"
[ -n "$URLS" ] && [ -n "$NOTIFY_URL" ] || { echo "bdus-uptime: set URLS and NOTIFY_URL in $CONF" >&2; exit 2; }
STATE="${BDUS_UPTIME_STATE:-$HOME/.bdus-uptime}"
mkdir -p "$STATE"

notify() { printf '%s\n' "$1" | curl -fsS --max-time 20 -o /dev/null --data-binary @- "$NOTIFY_URL"; }

if [ "${1:-}" = test ]; then
  notify "bdus — test from $(hostname)" || exit 1
  echo "test message sent — check that it arrived"
  exit 0
fi

for url in $URLS; do
  f="$STATE/$(printf '%s' "$url" | cksum | tr -d ' ')"
  fails=0; told=0
  [ -f "$f" ] && read -r fails told < "$f"
  # shellcheck disable=SC2086
  if curl -fsS --max-time 20 -o /dev/null $CURL_OPTS "$url" 2>/dev/null; then
    if [ "$told" = 1 ]; then
      notify "bdus — back: $url answers again" || { echo "0 1" > "$f"; continue; }
    fi
    echo "0 0" > "$f"
  else
    fails=$((fails + 1))
    # two in a row: a restart during an update is not an outage
    if [ "$fails" -ge 2 ] && [ "$told" = 0 ]; then
      if notify "bdus — DOWN: $url does not answer (seen from $(hostname))"; then told=1; fi
    fi
    echo "$fails $told" > "$f"
  fi
done
