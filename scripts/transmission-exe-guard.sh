#!/bin/sh
set -eu

SECRET_FILE="${SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/transmission-rpc.env}"
LOG_FILE="${LOG_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/logs/transmission-exe-guard.log}"
DOCKER="${DOCKER:-/share/CACHEDEV1_DATA/.qpkg/container-station/bin/docker}"
CONTAINER="${CONTAINER:-transmission}"
BLOCKED_EXT="${BLOCKED_EXT:-.exe,.scr,.bat,.cmd,.msi,.vbs,.vbe,.jse,.js,.ps1,.jar,.com,.pif,.lnk,.wsf,.7z,.zipx}"
ARR_SECRET_FILE="${ARR_SECRET_FILE:-/share/CACHEDEV1_DATA/homes/admin/qnap/secrets/arr-api-keys.env}"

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

# Optional: lets the guard blocklist fakes in the Arr apps so they re-search
# instead of re-grabbing the same release.
if [ -r "$ARR_SECRET_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ARR_SECRET_FILE"
fi

"$DOCKER" exec -i \
  -e SONARR_KEY="${SONARR_KEY:-}" \
  -e RADARR_KEY="${RADARR_KEY:-}" \
  -e READARR_KEY="${READARR_KEY:-}" \
  -e BLOCKED_EXT="$BLOCKED_EXT" \
  -e TR_RPC_USER="$TR_RPC_USER" \
  -e TR_RPC_PASS="$TR_RPC_PASS" \
  "$CONTAINER" python3 - <<'PY' | while IFS= read -r line; do log "$line"; done
import json
import os
import urllib.error
import urllib.request

BLOCKED_EXT = tuple(e.strip().lower() for e in os.environ["BLOCKED_EXT"].split(",") if e.strip())
USER = os.environ["TR_RPC_USER"]
RPC_PASS = os.environ["TR_RPC_PASS"]
URL = "http://127.0.0.1:9091/transmission/rpc"

manager = urllib.request.HTTPPasswordMgrWithDefaultRealm()
manager.add_password(None, URL, USER, RPC_PASS)
opener = urllib.request.build_opener(urllib.request.HTTPBasicAuthHandler(manager))
session_id = None


def rpc(method, args=None):
    global session_id
    payload = json.dumps({"method": method, "arguments": args or {}}).encode()
    headers = {"Content-Type": "application/json"}
    if session_id:
        headers["X-Transmission-Session-Id"] = session_id
    request = urllib.request.Request(URL, data=payload, headers=headers)
    try:
        return json.loads(opener.open(request, timeout=15).read().decode())
    except urllib.error.HTTPError as exc:
        new_session = exc.headers.get("X-Transmission-Session-Id")
        if exc.code == 409 and new_session:
            session_id = new_session
            return rpc(method, args)
        raise


fields = ["id", "name", "files", "hashString"]
response = rpc("torrent-get", {"fields": fields})
torrents = response.get("arguments", {}).get("torrents", [])

offenders = []
for torrent in torrents:
    hits = [f["name"] for f in torrent.get("files", []) if f["name"].lower().endswith(BLOCKED_EXT)]
    if hits:
        offenders.append((torrent, hits))

if not offenders:
    print(f"ok blocked_ext={','.join(BLOCKED_EXT)} checked={len(torrents)}")
    raise SystemExit(0)

# Arr apps reachable over app_network from inside the transmission container.
ARRS = [
    ("sonarr", "http://sonarr:8989/api/v3", os.environ.get("SONARR_KEY", "")),
    ("radarr", "http://radarr:7878/api/v3", os.environ.get("RADARR_KEY", "")),
    ("readarr", "http://readarr:8787/api/v1", os.environ.get("READARR_KEY", "")),
]


def arr(base, key, path, method="GET"):
    request = urllib.request.Request(base + path, method=method, headers={"X-Api-Key": key})
    body = urllib.request.urlopen(request, timeout=30).read()
    return json.loads(body) if body else None


def blocklist_in_arr(info_hash):
    """Remove + blocklist via the Arr queue so it searches for another release."""
    for name, base, key in ARRS:
        if not key:
            continue
        try:
            queue = arr(base, key, "/queue?pageSize=1000")["records"]
            for item in queue:
                if (item.get("downloadId") or "").lower() == info_hash.lower():
                    arr(base, key, f"/queue/{item['id']}?removeFromClient=true&blocklist=true", "DELETE")
                    return name
        except Exception as exc:  # fall back to plain removal below
            print(f"warn arr={name} error={exc}")
    return None


unhandled = []
for torrent, hits in offenders:
    via = blocklist_in_arr(torrent.get("hashString", ""))
    if not via:
        unhandled.append(torrent["id"])
    print(
        "removed_exe_payload "
        f"id={torrent['id']} via={via or 'transmission'} name={torrent['name']} matched_files={';'.join(hits)}"
    )

if unhandled:
    rpc("torrent-stop", {"ids": unhandled})
    rpc("torrent-remove", {"ids": unhandled, "delete-local-data": True})

print(f"removed_count={len(offenders)} blocked_ext={','.join(BLOCKED_EXT)} checked={len(torrents)}")
PY
