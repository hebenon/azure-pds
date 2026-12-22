#!/usr/bin/env sh
set -euo pipefail

DATA_DIR=${DATA_DIR:-/data}
WORK_DIR=${WORK_DIR:-/work}
ACCOUNT_NAME=${AZURE_STORAGE_ACCOUNT_NAME:?AZURE_STORAGE_ACCOUNT_NAME is required}
ACCOUNT_KEY=${AZURE_STORAGE_ACCOUNT_KEY:?AZURE_STORAGE_ACCOUNT_KEY is required}
SNAPSHOT_CONTAINER=${SNAPSHOT_CONTAINER:-pds-sqlite}
SNAPSHOT_PREFIX=${SNAPSHOT_PREFIX:-snapshots}
PDS_ID=${PDS_ID:-default}
INTERVAL_SECONDS=${INTERVAL_SECONDS:-15}
RETAIN_COUNT=${RETAIN_COUNT:-200}
# Also keep the last snapshot of each UTC day, for this many of the most recent days. 0 disables.
DAILY_RETAIN_COUNT=${DAILY_RETAIN_COUNT:-0}
# Only "true" deletes old snapshots; anything else logs what would be deleted.
PRUNE_ENABLED=${PRUNE_ENABLED:-false}
# Upper bound on deletions per iteration, so a backlog cannot stall backups.
PRUNE_BATCH=${PRUNE_BATCH:-500}
# Set per blob. Cool and Cold bill a minimum of 30 and 90 days for each archive.
SNAPSHOT_BLOB_TIER=${SNAPSHOT_BLOB_TIER:-Hot}
BLOB_ENDPOINT=${BLOB_ENDPOINT:-"https://$ACCOUNT_NAME.blob.core.windows.net"}
SENTINEL_PATH=${SENTINEL_PATH:-"$DATA_DIR/.restore-complete"}

mkdir -p "$WORK_DIR"

cleanup() {
  rm -rf "$WORK_DIR"/snapshot-* "$WORK_DIR"/archive-*.tar.zst "$WORK_DIR"/response-* "$WORK_DIR"/prune-* 2>/dev/null || true
}
trap cleanup EXIT

shutdown_handler() {
  echo "[backup] Caught shutdown signal! Performing final snapshot..."
  snapshot_iteration || echo "[backup] ERROR: Final snapshot failed"
  cleanup
  exit 0
}

trap shutdown_handler INT TERM

wait_for_restore() {
  while [ ! -f "$SENTINEL_PATH" ]; do
    echo "[backup] Waiting for restore sentinel at $SENTINEL_PATH"
    sleep 2
  done
}

bin2hex() {
  od -A n -t x1 | tr -d ' \n'
}

# $1: method, $2: resource (e.g. /container/blob), $3: query params (sorted key:value joined by \n),
# $4: extra x-ms-* headers (sorted name:value joined by \n, all sorting before x-ms-date),
# $5: content-length, $6: content-type
sign_request() {
  local method=$1
  local resource=$2
  local query_params=$3
  local headers=$4
  local content_length=${5:-}
  local content_type=${6:-}
  
  local date=$(date -u +"%a, %d %b %Y %H:%M:%S GMT")
  local version="2021-06-08"
  
  local canon_headers="x-ms-date:$date\nx-ms-version:$version"
  if [ -n "$headers" ]; then
    canon_headers="$headers\n$canon_headers"
  fi
  
  local canon_res="/$ACCOUNT_NAME$resource"
  if [ -n "$query_params" ]; then
    canon_res="$canon_res\n$query_params"
  fi
  
  local string_to_sign="$method\n\n\n$content_length\n\n$content_type\n\n\n\n\n\n\n$canon_headers\n$canon_res"
  
  local hex_key=$(echo -n "$ACCOUNT_KEY" | base64 -d | bin2hex)
  local signature=$(echo -n -e "$string_to_sign" | openssl dgst -sha256 -mac HMAC -macopt hexkey:"$hex_key" -binary | base64 -w 0)
  
  AUTH_HEADER="Authorization: SharedKey $ACCOUNT_NAME:$signature"
  DATE_HEADER="x-ms-date: $date"
  VERSION_HEADER="x-ms-version: $version"
}

# This runs on the left of "||", where the shell ignores "set -e", so every step
# must check for failure itself. Otherwise a broken archive becomes the newest snapshot.
snapshot_iteration() {
  TS=$(date -u +"%Y%m%d-%H%M%S")
  STAGING="$WORK_DIR/snapshot-$TS"
  ARCHIVE="$WORK_DIR/archive-$TS.tar.zst"
  UPLOADED_BLOB=""

  rm -rf "$STAGING"
  mkdir -p "$STAGING" || return 1

  echo "[backup] Creating staging copy of $DATA_DIR"
  local tar_status=0
  tar -C "$DATA_DIR" --exclude='*.sqlite' --exclude='*.sqlite-wal' --exclude='*.sqlite-shm' \
    -cf "$STAGING.tar" . || tar_status=$?
  # GNU tar exits 1 when a file changed while being read, which is expected on a live system.
  if [ "$tar_status" -gt 1 ]; then
    echo "[backup] ERROR: staging copy failed (tar exit $tar_status)"
    return 1
  fi
  tar -C "$STAGING" -xf "$STAGING.tar" || return 1
  rm -f "$STAGING.tar"

  echo "[backup] Refreshing SQLite backups"
  find "$DATA_DIR" -type f -name "*.sqlite" > "$STAGING.dbs" || return 1
  while read -r DB; do
    # The account may have been deleted since the listing; sqlite3 would recreate the file.
    [ -f "$DB" ] || continue
    TARGET="$STAGING${DB#$DATA_DIR}"
    mkdir -p "$(dirname "$TARGET")" || return 1
    if ! sqlite3 -cmd ".timeout 10000" "$DB" ".backup '$TARGET'" < /dev/null; then
      echo "[backup] ERROR: SQLite backup failed for $DB"
      return 1
    fi
  done < "$STAGING.dbs"
  rm -f "$STAGING.dbs"

  echo "[backup] Packaging snapshot"
  tar -C "$STAGING" -I "zstd -3" -cf "$ARCHIVE" . || return 1
  
  local blob_name="$SNAPSHOT_PREFIX/$PDS_ID/snap-$TS.tar.zst"
  local file_size=$(stat -c%s "$ARCHIVE")
  
  echo "[backup] Uploading $blob_name ($file_size bytes)"
  
  sign_request "PUT" "/$SNAPSHOT_CONTAINER/$blob_name" "" \
    "x-ms-access-tier:$SNAPSHOT_BLOB_TIER\nx-ms-blob-type:BlockBlob" "$file_size" "application/x-tar"
  
  local http_code
  http_code=$(curl -s -o "$WORK_DIR/response-upload" -w "%{http_code}" -X PUT \
    -H "$AUTH_HEADER" \
    -H "$DATE_HEADER" \
    -H "$VERSION_HEADER" \
    -H "x-ms-access-tier: $SNAPSHOT_BLOB_TIER" \
    -H "x-ms-blob-type: BlockBlob" \
    -H "Content-Length: $file_size" \
    -H "Content-Type: application/x-tar" \
    --data-binary @"$ARCHIVE" \
    "$BLOB_ENDPOINT/$SNAPSHOT_CONTAINER/$blob_name") || {
    echo "[backup] ERROR: Upload failed (curl error, HTTP status: $http_code)"
    return 1
  }
  if [ "$http_code" != "201" ]; then
    echo "[backup] ERROR: Upload failed. HTTP Status: $http_code"
    head -c 500 "$WORK_DIR/response-upload"
    echo ""
    return 1
  fi

  UPLOADED_BLOB="$blob_name"
  echo "[backup] Upload complete"
}

# Writes every blob name under the snapshot prefix to $1. Fails unless the listing is complete.
list_snapshots() {
  local names_file=$1
  local prefix="$SNAPSHOT_PREFIX/$PDS_ID/"
  local body="$WORK_DIR/response-list"
  local marker=""
  local next_marker query_params url http_code
  : > "$names_file"

  while true; do
    query_params="comp:list\nprefix:$prefix\nrestype:container"
    url="$BLOB_ENDPOINT/$SNAPSHOT_CONTAINER?restype=container&comp=list&prefix=$prefix"
    if [ -n "$marker" ]; then
      query_params="comp:list\nmarker:$marker\nprefix:$prefix\nrestype:container"
      url="$url&marker=$(echo -n "$marker" | sed 's/%/%25/g; s/+/%2B/g; s/&/%26/g; s/=/%3D/g; s/ /%20/g')"
    fi

    sign_request "GET" "/$SNAPSHOT_CONTAINER" "$query_params" ""
    http_code=$(curl -s -o "$body" -w "%{http_code}" \
      -H "$AUTH_HEADER" -H "$DATE_HEADER" -H "$VERSION_HEADER" "$url") || return 1
    if [ "$http_code" != "200" ] || ! grep -q '</EnumerationResults>' "$body"; then
      echo "[backup] ERROR: Failed to list snapshots. HTTP Status: $http_code"
      return 1
    fi

    grep -o '<Name>[^<]*</Name>' "$body" | sed 's/<[^>]*>//g' >> "$names_file" || true
    next_marker=$(grep -o '<NextMarker>[^<]*</NextMarker>' "$body" | sed 's/<[^>]*>//g' || true)
    [ -n "$next_marker" ] || return 0
    if [ "$next_marker" = "$marker" ]; then
      echo "[backup] ERROR: Snapshot listing did not advance"
      return 1
    fi
    marker=$next_marker
  done
}

# Keeps the newest RETAIN_COUNT snapshots plus the daily ones. Only called after a successful upload.
prune_snapshots() {
  case "$RETAIN_COUNT$DAILY_RETAIN_COUNT$PRUNE_BATCH" in
    *[!0-9]*) echo "[backup] ERROR: RETAIN_COUNT, DAILY_RETAIN_COUNT and PRUNE_BATCH must be numbers"; return 1 ;;
  esac
  if [ "${RETAIN_COUNT:-0}" -lt 10 ]; then
    echo "[backup] ERROR: Refusing to prune with RETAIN_COUNT below 10"
    return 1
  fi

  local names="$WORK_DIR/prune-names"
  local doomed="$WORK_DIR/prune-doomed"
  list_snapshots "$names.all" || return 1
  # Timestamped names sort chronologically; anything else under the prefix is left alone.
  grep -E '/snap-[0-9]{8}-[0-9]{6}\.tar\.zst$' "$names.all" | sort -u > "$names" || true

  if ! grep -qxF "$UPLOADED_BLOB" "$names"; then
    echo "[backup] ERROR: New snapshot is missing from the listing; not pruning"
    return 1
  fi

  local total=$(wc -l < "$names")
  # Names end in YYYYmmdd-HHMMSS.tar.zst (23 characters). Retention counts snapshots and days
  # that exist, not their age, so old snapshots never expire while backups are failing.
  awk -v keep="$RETAIN_COUNT" -v days="$DAILY_RETAIN_COUNT" '
    {
      name[NR] = $0
      day = substr($0, length($0) - 22, 8)
      if (!(day in last)) order[++count] = day
      last[day] = NR
    }
    END {
      for (i = count; i > 0 && i > count - days; i--) daily[last[order[i]]] = 1
      for (i = 1; i <= NR - keep; i++) if (!(i in daily)) print name[i]
    }' "$names" > "$doomed.all" || return 1

  local excess=$(wc -l < "$doomed.all")
  [ "$excess" -gt 0 ] || return 0

  if [ "$PRUNE_ENABLED" != "true" ]; then
    echo "[backup] Pruning disabled: would delete $excess of $total snapshots, from $(head -n 1 "$doomed.all") to $(tail -n 1 "$doomed.all")"
    echo "[backup] Pruning disabled: would keep $((total - excess)), oldest $(comm -23 "$names" "$doomed.all" | head -n 1)"
    return 0
  fi

  if [ "$excess" -gt "$PRUNE_BATCH" ]; then
    excess=$PRUNE_BATCH
  fi
  head -n "$excess" "$doomed.all" > "$doomed"

  local deleted=0
  local blob http_code
  while read -r blob; do
    sign_request "DELETE" "/$SNAPSHOT_CONTAINER/$blob" "" ""
    http_code=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
      -H "$AUTH_HEADER" -H "$DATE_HEADER" -H "$VERSION_HEADER" \
      "$BLOB_ENDPOINT/$SNAPSHOT_CONTAINER/$blob" < /dev/null) || http_code=000
    # 404: already removed by an overlapping revision.
    if [ "$http_code" != "202" ] && [ "$http_code" != "404" ]; then
      echo "[backup] ERROR: Failed to delete $blob. HTTP Status: $http_code"
      return 1
    fi
    deleted=$((deleted + 1))
  done < "$doomed"
  echo "[backup] Pruned $deleted snapshots; $((total - deleted)) remain"
}

wait_for_restore

echo "[backup] Starting continuous snapshot loop (interval ${INTERVAL_SECONDS}s)"
while true; do
  if snapshot_iteration; then
    prune_snapshots || echo "[backup] Pruning failed; will retry next iteration"
  else
    echo "[backup] ERROR: Snapshot iteration failed; keeping all existing snapshots"
  fi
  cleanup
  sleep "$INTERVAL_SECONDS"
done
