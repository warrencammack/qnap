#!/bin/sh
# Removes torrents stuck with zero seeders across all trackers, or with the
# "No data found" error, so they don't squat slots forever. Modeled on
# transmission-size-guard.sh. Cron every 30 min.
# Incomplete, idle torrents older than MIN_AGE_HOURS are also removed when they
# never got metadata or every reachable tracker reports 0 seeders.
# DRY_RUN=1 logs candidates without removing.
set -eu

SECRET_FILE="${SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/transmission-rpc.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/transmission-stalled-guard.log}"
DOCKER="${DOCKER:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
CONTAINER="${CONTAINER:-transmission}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-24}"
DRY_RUN="${DRY_RUN:-0}"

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
  -e MIN_AGE_HOURS="$MIN_AGE_HOURS" \
  -e DRY_RUN="$DRY_RUN" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import json
import os
import time
import urllib.error
import urllib.request

USER = os.environ["TR_RPC_USER"]
RPC_PASS = os.environ["TR_RPC_PASS"]
URL = "http://127.0.0.1:9091/transmission/rpc"
MIN_AGE = float(os.environ.get("MIN_AGE_HOURS", "24")) * 3600
DRY_RUN = os.environ.get("DRY_RUN", "0") == "1"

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


fields = ["id", "name", "error", "percentDone", "trackerStats", "addedDate",
          "rateDownload", "metadataPercentComplete"]
torrents = rpc("torrent-get", {"fields": fields})["arguments"]["torrents"]
stale = []
now = time.time()
for torrent in torrents:
    if torrent.get("error") == 3:  # TR_STAT local error ("No data found")
        stale.append((torrent["id"], "nodata", torrent))
        continue
    trackers = torrent.get("trackerStats") or []
    if not trackers:
        stale.append((torrent["id"], "notrackers", torrent))
        continue
    if (float(torrent.get("percentDone") or 0) >= 1
            or torrent.get("rateDownload")
            or now - (torrent.get("addedDate") or now) < MIN_AGE):
        continue  # complete, downloading, or too new - keep it
    if float(torrent.get("metadataPercentComplete") or 0) < 1:
        stale.append((torrent["id"], "nometa", torrent))
        continue
    # Failed trackers report -1; judge on trackers that actually answered.
    answered = [t for t in trackers
                if t.get("lastAnnounceSucceeded") or t.get("lastScrapeSucceeded")]
    if answered and max(t.get("seederCount", -1) for t in trackers) <= 0:
        stale.append((torrent["id"], "noseed", torrent))

if not stale:
    print(f"ok checked={len(torrents)}")
    raise SystemExit(0)

ids = [entry[0] for entry in stale]
if not DRY_RUN:
    rpc("torrent-stop", {"ids": ids})
    rpc("torrent-remove", {"ids": ids, "delete-local-data": True})

action = "would_remove" if DRY_RUN else "removed_stale"
for tid, reason, torrent in stale:
    print(f"{action} id={tid} reason={reason} "
          f"percent={float(torrent.get('percentDone') or 0) * 100:.1f} "
          f"name={torrent['name']}")

print(f"{'would_remove' if DRY_RUN else 'removed'}_count={len(stale)} "
      f"checked={len(torrents)}")
PY
