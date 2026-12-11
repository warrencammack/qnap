#!/bin/sh
# Removes finished Sonarr/Radarr downloads stuck in the queue after their content is
# already in the library. Typical case: a season pack where Sonarr imported (moved)
# the matched episodes, leaving the rest "No files found are eligible" forever, so
# remove-completed never fires and the torrent sits in Transmission.
# Only removes when EVERY episode/movie tied to the download already has a file, or
# (Sonarr) every video file actually in the download maps to episodes already in the
# library: covers mislabelled "season packs" holding one episode, and imports stuck in
# "importing" with "Destination already exists".
# No blocklist. DRY_RUN=1 logs actions without changing anything. Cron hourly.
set -eu

ARR_SECRET_FILE="${ARR_SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/arr-api-keys.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/arr-stuck-cleanup.log}"
DOCKER="${DOCKER:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
CONTAINER="${CONTAINER:-transmission}"
DRY_RUN="${DRY_RUN:-0}"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

if [ ! -r "$ARR_SECRET_FILE" ]; then
  log "missing secret file: $ARR_SECRET_FILE"
  exit 1
fi

# shellcheck disable=SC1090
. "$ARR_SECRET_FILE"

if [ -z "${SONARR_KEY:-}" ] || [ -z "${RADARR_KEY:-}" ]; then
  log "missing SONARR_KEY or RADARR_KEY"
  exit 1
fi

# Runs in the transmission container: it has python3 and reaches the Arr apps over app_network.
"$DOCKER" exec -i \
  -e SONARR_KEY="$SONARR_KEY" \
  -e RADARR_KEY="$RADARR_KEY" \
  -e DRY_RUN="$DRY_RUN" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import collections
import json
import os
import urllib.parse
import urllib.request

DRY_RUN = os.environ.get("DRY_RUN", "0") == "1"
STUCK = ("importPending", "importBlocked", "importFailed")


def api(base, key, path, method="GET", params=None):
    url = base + path + ("?" + urllib.parse.urlencode(params) if params else "")
    request = urllib.request.Request(url, method=method, headers={"X-Api-Key": key})
    raw = urllib.request.urlopen(request, timeout=60).read()
    return json.loads(raw) if raw else None


def files_in_library(name, base, key, download_id):
    if name != "sonarr":
        return False
    files = api(base, key, "/manualimport", params={"downloadId": download_id, "filterExistingFiles": "false"})
    # Any file Sonarr can't map (extras, bad names) blocks removal: a human should look.
    return bool(files) and all(f.get("episodes") and all(e.get("hasFile") for e in f["episodes"]) for f in files)


for name, base, key, unknown, has_file in (
    ("sonarr", "http://sonarr:8989/api/v3", os.environ["SONARR_KEY"], "includeUnknownSeriesItems",
     lambda base, key, item: api(base, key, f"/episode/{item['episodeId']}")["hasFile"]),
    ("radarr", "http://radarr:7878/api/v3", os.environ["RADARR_KEY"], "includeUnknownMovieItems",
     lambda base, key, item: api(base, key, f"/movie/{item['movieId']}")["hasFile"]),
):
    queue = api(base, key, "/queue", params={"pageSize": 10000, unknown: "true"})["records"]
    by_download = collections.defaultdict(list)
    for item in queue:
        if item.get("status") == "completed" and item.get("downloadId"):
            by_download[item["downloadId"]].append(item)

    removed = kept = 0
    for download_id, items in by_download.items():
        title = items[0].get("title", "")
        target = "episodeId" if name == "sonarr" else "movieId"
        # Unknown items (no episode/movie) or a healthy in-progress import are left alone.
        if not all((i.get("trackedDownloadState") in STUCK
                    or (i.get("trackedDownloadState") == "importing"
                        and i.get("trackedDownloadStatus") == "warning"))
                   and i.get(target) for i in items):
            continue
        if not (all(has_file(base, key, i) for i in items) or files_in_library(name, base, key, download_id)):
            kept += 1
            print(f"keep_missing_files app={name} title={title}")
            continue
        if not DRY_RUN:
            api(base, key, f"/queue/{items[0]['id']}", "DELETE",
                params={"removeFromClient": "true", "blocklist": "false"})
        removed += 1
        print(f"remove_in_library{' dry_run' if DRY_RUN else ''} app={name} items={len(items)} title={title}")

    print(f"done app={name} queue={len(queue)} removed={removed} kept={kept}")
PY
