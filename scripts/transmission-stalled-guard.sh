#!/bin/sh
# Removes torrents stuck with zero seeders across all trackers, or with the
# "No data found" error, so they don't squat slots forever. Modeled on
# transmission-size-guard.sh. Cron every 30 min.
set -eu

SECRET_FILE="${SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/transmission-rpc.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/transmission-stalled-guard.log}"
DOCKER="${DOCKER:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
CONTAINER="${CONTAINER:-transmission}"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

if [ ! -r "$SECRET_FILE" ]; then
  log "missing secret file: $SECRET_FILE"
  exit 1
fi

# shellcheck disable=SC1090
. "$SECRET_FILE"

if [ -z "${TR_RPC_USER:-}" ] || [ -z "${TR_RPC_PASS:-}" ]; then
  log "missing TR_RPC_USER or TR_RPC_PASS"
  exit 1
fi

"$DOCKER" exec -i \
  -e TR_RPC_USER="$TR_RPC_USER" \
  -e TR_RPC_PASS="$TR_RPC_PASS" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import json
import os
import urllib.error
import urllib.request

USER = os.environ["TR_RPC_USER"]
RPC_PASS = os.environ["TR_RPC_PASS"]
URL = "http://127.0.0.1:9091/transmission/rpc"

manager = urllib.request.HTTPPasswordMgrWithDefaultRealm()
manager.add_password(None, URL, USER, RPC_PASS)
opener = urllib.request.build_opener(urllib.request.HTTPBasicAuthHandler(manager))
state = {"sid": None}


def rpc(method, args=None):
    headers = {"Content-Type": "application/json"}
    if state["sid"]:
        headers["X-Transmission-Session-Id"] = state["sid"]
    request = urllib.request.Request(
        URL, data=json.dumps({"method": method, "arguments": args or {}}).encode(),
        headers=headers)
    try:
        return json.loads(opener.open(request, timeout=15).read().decode())
    except urllib.error.HTTPError as exc:
        new_session = exc.headers.get("X-Transmission-Session-Id")
        if exc.code == 409 and new_session:
            state["sid"] = new_session
            return rpc(method, args)
        raise


fields = ["id", "name", "error", "percentDone", "trackerStats"]
torrents = rpc("torrent-get", {"fields": fields})["arguments"]["torrents"]
stale = []
for torrent in torrents:
    if torrent.get("error") == 3:  # TR_STAT local error ("No data found")
        stale.append((torrent["id"], "nodata", torrent))
        continue
    trackers = torrent.get("trackerStats") or []
    if not trackers:
        stale.append((torrent["id"], "notrackers", torrent))
        continue
    if any(t.get("seederCount", -1) == -1 for t in trackers):
        continue  # unknown seed count - still possible, keep it
    if sum(max(t.get("seederCount", -1), 0) for t in trackers) == 0:
        stale.append((torrent["id"], "noseed", torrent))

if not stale:
    print(f"ok checked={len(torrents)}")
    raise SystemExit(0)

ids = [entry[0] for entry in stale]
rpc("torrent-stop", {"ids": ids})
rpc("torrent-remove", {"ids": ids, "delete-local-data": True})

for tid, reason, torrent in stale:
    print(f"removed_stale id={tid} reason={reason} "
          f"percent={float(torrent.get('percentDone') or 0) * 100:.1f} "
          f"name={torrent['name']}")

print(f"removed_count={len(stale)} checked={len(torrents)}")
PY
