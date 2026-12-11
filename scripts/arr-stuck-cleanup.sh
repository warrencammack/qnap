#!/bin/sh
# Removes finished Sonarr/Radarr downloads stuck in the queue after their content is
# already in the library. Typical case: a season pack where Sonarr imported (moved)
# the matched episodes, leaving the rest "No files found are eligible" forever, so
# remove-completed never fires and the torrent sits in Transmission.
# Only removes when EVERY episode/movie tied to the download already has a file, or
# (Sonarr) every video file actually in the download maps to episodes already in the
# library: covers mislabelled "season packs" holding one episode, and imports stuck in
# "importing" with "Destination already exists".
# Also imports orphan movies: finished torrents added straight to Transmission (top of
# /downloads/complete, in no Arr queue). One video file, Radarr-parsed title + year;
# the movie is added to Radarr if missing, copied in, then the torrent is removed.
# No blocklist. DRY_RUN=1 logs actions without changing anything. Cron hourly.
set -eu

ARR_SECRET_FILE="${ARR_SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/arr-api-keys.env}"
TR_SECRET_FILE="${TR_SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/transmission-rpc.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/arr-stuck-cleanup.log}"
DOCKER="${DOCKER:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
CONTAINER="${CONTAINER:-transmission}"
DRY_RUN="${DRY_RUN:-0}"

mkdir -p "$(dirname "$LOG_FILE")"

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

for f in "$ARR_SECRET_FILE" "$TR_SECRET_FILE"; do
  if [ ! -r "$f" ]; then
    log "missing secret file: $f"
    exit 1
  fi
  # shellcheck disable=SC1090
  . "$f"
done

if [ -z "${SONARR_KEY:-}" ] || [ -z "${RADARR_KEY:-}" ] || [ -z "${TR_RPC_USER:-}" ] || [ -z "${TR_RPC_PASS:-}" ]; then
  log "missing SONARR_KEY, RADARR_KEY, TR_RPC_USER or TR_RPC_PASS"
  exit 1
fi

# Runs in the transmission container: it has python3 and reaches the Arr apps over app_network.
"$DOCKER" exec -i \
  -e SONARR_KEY="$SONARR_KEY" \
  -e RADARR_KEY="$RADARR_KEY" \
  -e TR_RPC_USER="$TR_RPC_USER" \
  -e TR_RPC_PASS="$TR_RPC_PASS" \
  -e DRY_RUN="$DRY_RUN" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import base64
import collections
import json
import os
import re
import time
import urllib.error
import urllib.parse
import urllib.request

DRY_RUN = os.environ.get("DRY_RUN", "0") == "1"
STUCK = ("importPending", "importBlocked", "importFailed")


def api(base, key, path, method="GET", params=None, body=None):
    url = base + path + ("?" + urllib.parse.urlencode(params) if params else "")
    request = urllib.request.Request(
        url, method=method, data=json.dumps(body).encode() if body is not None else None,
        headers={"X-Api-Key": key, "Content-Type": "application/json"})
    raw = urllib.request.urlopen(request, timeout=60).read()
    return json.loads(raw) if raw else None


def files_in_library(name, base, key, download_id):
    if name != "sonarr":
        return False
    files = api(base, key, "/manualimport", params={"downloadId": download_id, "filterExistingFiles": "false"})
    # Any file Sonarr can't map (extras, bad names) blocks removal: a human should look.
    return bool(files) and all(f.get("episodes") and all(e.get("hasFile") for e in f["episodes"]) for f in files)


TR_URL = "http://127.0.0.1:9091/transmission/rpc"
tr_headers = {"Authorization": "Basic " + base64.b64encode(
    f"{os.environ['TR_RPC_USER']}:{os.environ['TR_RPC_PASS']}".encode()).decode()}


def rpc(method, args=None):
    body = json.dumps({"method": method, "arguments": args or {}}).encode()
    try:
        request = urllib.request.Request(TR_URL, data=body, headers=tr_headers)
        return json.loads(urllib.request.urlopen(request, timeout=30).read())
    except urllib.error.HTTPError as exc:
        if exc.code != 409:
            raise
        tr_headers["X-Transmission-Session-Id"] = exc.headers["X-Transmission-Session-Id"]
        return rpc(method, args)


def norm(text):
    return re.sub(r"[^a-z0-9]", "", text.lower().replace("&", "and"))


def resolve_movie(base, key, name):
    """Radarr movie for a release name: library match first, else an exact title+year
    lookup hit added to Radarr. None when unsure."""
    parsed = (api(base, key, "/parse", params={"title": name}) or {}).get("parsedMovieInfo") or {}
    title, year = parsed.get("movieTitle"), parsed.get("year")
    if not title or not year:
        return None
    for movie in api(base, key, "/movie"):
        if movie["year"] == year and norm(movie["title"]) == norm(title):
            return movie
    hits = [m for m in api(base, key, "/movie/lookup", params={"term": f"{title} {year}"})
            if m.get("year") == year and norm(m["title"]) == norm(title)]
    if len(hits) != 1:
        return None
    if DRY_RUN:
        return dict(hits[0], id=None, hasFile=False)
    # Same settings as the Plex/IMDb import lists.
    hits[0].update({"rootFolderPath": "/movies/General", "qualityProfileId": 1, "monitored": True,
                    "minimumAvailability": "released", "addOptions": {"searchForMovie": False}})
    return api(base, key, "/movie", "POST", body=hits[0])


def import_orphans(base, key, queued):
    torrents = rpc("torrent-get", {"fields": ["id", "hashString", "name", "percentDone", "downloadDir"]})
    for t in torrents["arguments"]["torrents"]:
        # Arr-managed downloads land in category subfolders; the top folder means "added by hand".
        if t["percentDone"] < 1 or t["downloadDir"].rstrip("/") != "/downloads/complete" \
                or t["hashString"].upper() in queued:
            continue
        folder = f"/downloads/complete/{t['name']}"
        movie = resolve_movie(base, key, t["name"])
        if not movie:
            print(f"orphan_unresolved name={t['name']}")
            continue
        if movie["hasFile"]:
            print(f"orphan_already_in_library name={t['name']} movie={movie['title']}")
            continue
        files = [f for f in api(base, key, "/manualimport", params={"folder": folder, "filterExistingFiles": "false"})
                 if f["relativePath"].lower().endswith((".mkv", ".mp4", ".avi", ".m4v"))
                 and "sample" not in f["relativePath"].lower()]
        if len(files) != 1:
            print(f"orphan_skip_files count={len(files)} name={t['name']}")
            continue
        if DRY_RUN:
            print(f"orphan_import dry_run name={t['name']} movie={movie['title']} ({movie['year']})")
            continue
        f = files[0]
        cmd = api(base, key, "/command", "POST", body={"name": "ManualImport", "importMode": "copy", "files": [{
            "path": f["path"], "movieId": movie["id"], "quality": f["quality"],
            "languages": f["languages"], "releaseGroup": f.get("releaseGroup")}]})
        for _ in range(120):  # copy across shares: allow 10 min
            if api(base, key, f"/command/{cmd['id']}")["status"] in ("completed", "failed"):
                break
            time.sleep(5)
        # Only delete the download once Radarr confirms the library copy.
        if not api(base, key, f"/movie/{movie['id']}")["hasFile"]:
            print(f"orphan_import_failed name={t['name']} movie={movie['title']}")
            continue
        rpc("torrent-remove", {"ids": [t["id"]], "delete-local-data": True})
        print(f"orphan_imported name={t['name']} movie={movie['title']} ({movie['year']})")


queued = set()
for name, base, key, unknown, has_file in (
    ("sonarr", "http://sonarr:8989/api/v3", os.environ["SONARR_KEY"], "includeUnknownSeriesItems",
     lambda base, key, item: api(base, key, f"/episode/{item['episodeId']}")["hasFile"]),
    ("radarr", "http://radarr:7878/api/v3", os.environ["RADARR_KEY"], "includeUnknownMovieItems",
     lambda base, key, item: api(base, key, f"/movie/{item['movieId']}")["hasFile"]),
):
    queue = api(base, key, "/queue", params={"pageSize": 10000, unknown: "true"})["records"]
    queued |= {i["downloadId"].upper() for i in queue if i.get("downloadId")}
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

# Readarr downloads also sit in subfolders, so the queues above cover every Arr download in the top folder.
import_orphans("http://radarr:7878/api/v3", os.environ["RADARR_KEY"], queued)
PY
