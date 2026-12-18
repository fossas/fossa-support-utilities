#!/usr/bin/env bash
# Queue a FOSSA policy scan (same as "Run policy scan") for a specific list of projects,
# then wait until the scan finishes.
#
# Usage:
#   read -rs FOSSA_API_KEY && export FOSSA_API_KEY
#   ./fossa-rescan-projects.sh 'custom+1234/my-project' 'archive+1234/other-project'          # dry run
#   ./fossa-rescan-projects.sh --apply 'custom+1234/my-project' 'archive+1234/other-project'  # queue + wait
#   ./fossa-rescan-projects.sh --apply -f locators.txt   # one project locator per line
#
# Options:
#   -f FILE         read project locators from FILE (blank lines and # comments ignored)
#   --apply         actually queue the scans (without it, the script only prints the request)
#   --dry-run       print the request and exit (the default)
#   --no-wait       with --apply: queue the scans and exit without waiting for them to finish
#   FOSSA_ENDPOINT  env var, defaults to https://app.fossa.com
#   MAX_WAIT_MIN    env var, minutes to wait for scans to finish (default 60)
#
# Safety: GET /api/organization/scan with NO ids[] scans EVERY project the token can see.
# This script refuses to call it unless at least one project locator is given.

set -euo pipefail

: "${FOSSA_API_KEY:?set FOSSA_API_KEY to a full-access FOSSA API token}"
ENDPOINT="${FOSSA_ENDPOINT:-https://app.fossa.com}"
DRY_RUN=1
WAIT=1
LOCATORS=()

while [ $# -gt 0 ]; do
  case "$1" in
    -f)        shift; [ $# -gt 0 ] || { echo "-f needs a file" >&2; exit 2; }
               while IFS= read -r line || [ -n "$line" ]; do
                 line="${line%%#*}"; line="$(printf '%s' "$line" | tr -d '[:space:]')"
                 [ -n "$line" ] && LOCATORS+=("$line")
               done < "$1" ;;
    --dry-run) DRY_RUN=1 ;;
    --apply)   DRY_RUN=0 ;;
    --no-wait) WAIT=0 ;;
    -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
    *)         LOCATORS+=("$1") ;;
  esac
  shift
done

if [ "${#LOCATORS[@]}" -eq 0 ]; then
  echo "No project locators given. Refusing to run: without ids[] FOSSA scans every project in the org." >&2
  exit 2
fi

# Build the query string with each locator URL-encoded (+ -> %2B, / -> %2F, $ -> %24, ...).
urlencode() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
QUERY=""
for loc in "${LOCATORS[@]}"; do
  QUERY+="${QUERY:+&}ids%5B%5D=$(urlencode "$loc")"
done
URL="$ENDPOINT/api/organization/scan?$QUERY"

echo "Projects to scan (${#LOCATORS[@]}):"
printf '  %s\n' "${LOCATORS[@]}"
echo "Request: GET $URL"

# Final guard: the URL must carry exactly one ids[] per locator.
COUNT="$(printf '%s' "$URL" | grep -o 'ids%5B%5D=' | wc -l | tr -d ' ')"
if [ "$COUNT" -ne "${#LOCATORS[@]}" ]; then
  echo "Built $COUNT ids[] params for ${#LOCATORS[@]} locators; aborting." >&2
  exit 1
fi

[ "$DRY_RUN" -eq 1 ] && { echo "Dry run: nothing sent. Add --apply to queue the scans."; exit 0; }

# Each project's latest analyzed revision gets a new latestRevisionScanId when its policy scan
# finishes. Record the current ids, queue the scan, then wait until every id has changed.
STATE="$(mktemp)"; trap 'rm -f "$STATE"' EXIT
scan_ids() {
  FOSSA_ENDPOINT="$ENDPOINT" python3 - "$@" <<'PY'
import json, os, sys, urllib.parse, urllib.request
base, tok = os.environ["FOSSA_ENDPOINT"], os.environ["FOSSA_API_KEY"]
def get(path):
    req = urllib.request.Request(base + path, headers={"Authorization": "Bearer " + tok})
    return json.load(urllib.request.urlopen(req))
for loc in sys.argv[1:]:
    try:
        rev = get("/api/projects/" + urllib.parse.quote(loc, safe="")).get("last_analyzed_revision") or ""
        sid = get("/api/revisions/" + urllib.parse.quote(rev, safe="")).get("latestRevisionScanId") if rev else None
    except Exception as e:
        rev, sid = "", "error:" + type(e).__name__
    print(f"{loc}\t{rev}\t{sid}")
PY
}
scan_ids "${LOCATORS[@]}" > "$STATE"
if grep -q $'\t$\|\terror:\|\tNone$' "$STATE"; then
  echo "Warning: these projects have no analyzed revision or could not be read; they won't be tracked:" >&2
  grep $'\t$\|\terror:\|\tNone$' "$STATE" | cut -f1 | sed 's/^/  /' >&2
fi

RESP="$(curl -sS --fail-with-body -H "Authorization: Bearer $FOSSA_API_KEY" "$URL")"
echo "Queued: $RESP"

[ "$WAIT" -eq 1 ] || exit 0

echo "Waiting for each project's policy scan to finish (checking every 30s, up to ${MAX_WAIT_MIN:-60} min)..."
DEADLINE=$(( $(date +%s) + ${MAX_WAIT_MIN:-60} * 60 ))
while :; do
  sleep 30
  NOW="$(scan_ids "${LOCATORS[@]}")"
  PENDING=0
  while IFS=$'\t' read -r loc rev before; do
    case "$before" in ""|None|error:*) continue ;; esac
    after="$(printf '%s\n' "$NOW" | awk -F'\t' -v l="$loc" '$1==l{print $3}')"
    if [ "$after" = "$before" ]; then PENDING=$((PENDING+1)); fi
  done < "$STATE"
  echo "$(date +%H:%M:%S) $(( ${#LOCATORS[@]} - PENDING ))/${#LOCATORS[@]} scanned"
  if [ "$PENDING" -eq 0 ]; then
    echo "Done. Policy scans finished:"
    printf '%s\n' "$NOW" | awk -F'\t' '{printf "  %s  (revision %s, scan %s)\n", $1, $2, $3}'
    exit 0
  fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then
    echo "Timed out with $PENDING project(s) not rescanned yet; check them in the FOSSA UI." >&2
    exit 1
  fi
done
