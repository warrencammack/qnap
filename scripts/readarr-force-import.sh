#!/bin/sh
# Clears Readarr downloads stuck in the queue so finished torrents get sorted.
# - importFailed only because "Book match is not close enough": force-imports
#   to the book Readarr grabbed the release for (rreading-glasses editions often
#   lack ISBN/ASIN/format, so correct files score under the 80% threshold).
# - importPending with "No files found are eligible" (zip/ad-only releases)
#   removed + blocklisted so Readarr re-searches.
# - importFailed with "Book already imported": removed from Transmission (no blocklist).
# DRY_RUN=1 logs actions without changing anything. Cron hourly.
set -eu

ARR_SECRET_FILE="${ARR_SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/arr-api-keys.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/readarr-force-import.log}"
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

if [ -z "${READARR_KEY:-}" ]; then
  log "missing READARR_KEY"
  exit 1
fi

# Runs in the transmission container: it has python3 and reaches readarr over app_network.
"$DOCKER" exec -i \
  -e READARR_KEY="$READARR_KEY" \
  -e DRY_RUN="$DRY_RUN" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import json
import os
import urllib.parse
import urllib.request

BASE = "http://readarr:8787/api/v1"
KEY = os.environ["READARR_KEY"]
DRY_RUN = os.environ.get("DRY_RUN", "0") == "1"
THRESHOLD_MSG = "Book match is not close enough"
SIMILAR_MSG = "Couldn't find similar book"
NO_FILES_MSG = "No files found are eligible"
ALREADY_MSG = "Book already imported"


def norm(text):
    # Main title only, lowercase alphanumerics: "The DevOps Handbook: How..." -> "thedevopshandbook"
    return "".join(ch for ch in text.lower().split(":")[0].split("?")[0] if ch.isalnum())


def api(path, method="GET", body=None, params=None):
    url = BASE + path + ("?" + urllib.parse.urlencode(params) if params else "")
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method, headers={
        "X-Api-Key": KEY, "Content-Type": "application/json"})
    raw = urllib.request.urlopen(request, timeout=60).read()
    return json.loads(raw) if raw else None


def messages(item):
    return [m for s in item.get("statusMessages", []) for m in s.get("messages", [])]


queue = api("/queue", params={"pageSize": 1000, "includeUnknownAuthorItems": "true"})["records"]
imported = blocklisted = skipped = removed = 0
dropped = set()

for item in queue:
    state = item.get("trackedDownloadState")
    msgs = messages(item)
    title = item.get("title", "")

    if state == "importFailed" and msgs and all(THRESHOLD_MSG in m for m in msgs) and item.get("bookId"):
        candidates = api("/manualimport", params={
            "downloadId": item["downloadId"], "filterExistingFiles": "false",
            "replaceExistingFiles": "false"})
        files = []
        grabbed_edition = None
        for c in candidates:
            reasons = [r.get("reason", "") for r in c.get("rejections", [])]
            if not all(THRESHOLD_MSG in r for r in reasons):
                continue
            # Only override the match threshold, and only for the book that was grabbed.
            edition_id = c.get("foreignEditionId")
            if (c.get("book") or {}).get("id") != item["bookId"]:
                # Matched a different book by the author: use the grabbed book only when
                # the release name contains its title (same guard as the branch below).
                if grabbed_edition is None:
                    book = api(f"/book/{item['bookId']}")
                    editions = api("/edition", params={"bookId": item["bookId"]}) \
                        if norm(book["title"]) and norm(book["title"]) in norm(title) else []
                    grabbed_edition = next((e for e in editions if e.get("monitored")),
                                           editions[0] if editions else {})
                edition_id = grabbed_edition.get("foreignEditionId")
                if not edition_id:
                    continue
            files.append({
                "path": c["path"], "authorId": item["authorId"], "bookId": item["bookId"],
                "foreignEditionId": edition_id, "quality": c.get("quality"),
                "indexerFlags": c.get("indexerFlags", 0), "downloadId": item["downloadId"],
                "disableReleaseSwitching": False})
        if not files:
            skipped += 1
            print(f"skip_no_clean_candidate title={title}")
            continue
        if not DRY_RUN:
            api("/command", "POST", {"name": "ManualImport", "files": files,
                                     "importMode": "auto", "replaceExistingFiles": False})
        imported += 1
        print(f"force_import{' dry_run' if DRY_RUN else ''} files={len(files)} title={title}")

    elif state == "importFailed" and msgs and all(SIMILAR_MSG in m for m in msgs) and item.get("bookId"):
        # Readarr matched the author but no book. Import to the grabbed book only when the
        # release name contains that book's title (guards wrong grabs, e.g. a sequel).
        book = api(f"/book/{item['bookId']}")
        if not norm(book["title"]) or norm(book["title"]) not in norm(title):
            skipped += 1
            print(f"skip_title_mismatch book={book['title']} title={title}")
            continue
        editions = api("/edition", params={"bookId": item["bookId"]})
        edition = next((e for e in editions if e.get("monitored")), editions[0] if editions else None)
        candidates = api("/manualimport", params={
            "downloadId": item["downloadId"], "filterExistingFiles": "false",
            "replaceExistingFiles": "false"})
        files = [{
            "path": c["path"], "authorId": item["authorId"], "bookId": item["bookId"],
            "foreignEditionId": edition["foreignEditionId"], "quality": c.get("quality"),
            "indexerFlags": c.get("indexerFlags", 0), "downloadId": item["downloadId"],
            "disableReleaseSwitching": False}
            for c in candidates
            if edition and (c.get("author") or {}).get("id") == item["authorId"]
            and all(SIMILAR_MSG in r.get("reason", "") for r in c.get("rejections", []))]
        if not files:
            skipped += 1
            print(f"skip_no_clean_candidate title={title}")
            continue
        if not DRY_RUN:
            api("/command", "POST", {"name": "ManualImport", "files": files,
                                     "importMode": "auto", "replaceExistingFiles": False})
        imported += 1
        print(f"force_import_unmatched{' dry_run' if DRY_RUN else ''} files={len(files)} title={title}")

    elif state == "importFailed" and any(ALREADY_MSG in m for m in msgs) \
            and item["downloadId"] not in dropped:
        dropped.add(item["downloadId"])  # multi-book releases share one download
        # This download is in Readarr's import history, but Readarr flags the re-check as
        # failed and never runs "remove completed". Library copy is separate, so drop it.
        if not DRY_RUN:
            api(f"/queue/{item['id']}", "DELETE", params={"removeFromClient": "true", "blocklist": "false"})
        removed += 1
        print(f"remove_already_imported{' dry_run' if DRY_RUN else ''} title={title}")

    elif state == "importPending" and msgs and any(NO_FILES_MSG in m for m in msgs):
        if not DRY_RUN:
            api(f"/queue/{item['id']}", "DELETE", params={"removeFromClient": "true", "blocklist": "true"})
        blocklisted += 1
        print(f"blocklist_no_book_files{' dry_run' if DRY_RUN else ''} title={title}")

print(f"done queue={len(queue)} force_imported={imported} blocklisted={blocklisted} removed={removed} skipped={skipped}")
PY
