#!/usr/bin/env bash
# Shows or changes the pinned PDS version.
#
# Usage (set RESOURCE_GROUP to the resource group and parameter file name):
#   scripts/upgrade-pds.sh                      show the pinned, running and latest versions
#   scripts/upgrade-pds.sh latest               pin the latest release and deploy it
#   scripts/upgrade-pds.sh 0.4.7001             pin a specific version and deploy it
# Options:
#   --no-deploy         only change the parameter file
#   --yes               do not ask before deploying
#   --allow-downgrade   permit an older version (its database migrations may not be reversible)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RG=${RESOURCE_GROUP:-}
PARAMS="$ROOT/infra/parameters/$RG.parameters.json"
IMAGE=bluesky-social/pds
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+$'

die() { echo "ERROR: $*" >&2; exit 1; }
param() { sed -n "/\"$1\": {/,/}/s/.*\"value\": \"\(.*\)\".*/\1/p" "$PARAMS"; }

registry() { curl -fsS -m 20 -H "Authorization: Bearer $TOKEN" "$@"; }
digest() {
  registry -I -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://ghcr.io/v2/$IMAGE/manifests/$1" | tr -d '\r' | sed -n 's/^docker-content-digest: //Ip'
}
# The version number that upstream's "latest" tag points to.
latest_version() {
  local want tag
  want=$(digest latest)
  [ -n "$want" ] || return 1
  for tag in $(registry "https://ghcr.io/v2/$IMAGE/tags/list?n=1000" | grep -oE '"[0-9]+\.[0-9]+\.[0-9]+"' | tr -d '"' | sort -rV | head -n 20); do
    if [ "$(digest "$tag")" = "$want" ]; then echo "$tag"; return 0; fi
  done
  return 1
}

TARGET="" DEPLOY=true YES=false DOWNGRADE=false
for arg in "$@"; do
  case "$arg" in
    --no-deploy) DEPLOY=false ;;
    --yes) YES=true ;;
    --allow-downgrade) DOWNGRADE=true ;;
    -h|--help) sed -n '2,/^set /p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $arg" ;;
    *) [ -z "$TARGET" ] || die "give one version only"; TARGET=$arg ;;
  esac
done
[ -n "$RG" ] || die "set RESOURCE_GROUP, e.g. RESOURCE_GROUP=my-pds $0"
[ -f "$PARAMS" ] || die "no parameter file at $PARAMS (copy example.parameters.json to create it)"
# Follow links, so settings can live in another repository.
PARAMS=$(readlink -f "$PARAMS")

PINNED=$(param pdsImageTag)
RUNNING=$(curl -fsS -m 10 "https://$(param pdsHostname)/xrpc/_health" 2>/dev/null | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' || true)
TOKEN=$(curl -fsS -m 20 "https://ghcr.io/token?scope=repository:$IMAGE:pull" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
[ -n "$TOKEN" ] || die "could not reach the image registry"
LATEST=$(latest_version) || die "could not work out which version is the latest"

echo "Pinned:  $PINNED"
echo "Running: ${RUNNING:-unknown}"
echo "Latest:  $LATEST"
[ -n "$TARGET" ] || exit 0

[ "$TARGET" != latest ] || TARGET=$LATEST
[[ "$TARGET" =~ $VERSION_RE ]] || die "'$TARGET' is not a version like 0.4.7001"
[ -n "$(digest "$TARGET" 2>/dev/null || true)" ] || die "version $TARGET is not in the registry"
for current in "$PINNED" "$RUNNING"; do
  if [[ "$current" =~ $VERSION_RE ]] && [ "$current" != "$TARGET" ] &&
    [ "$(printf '%s\n' "$current" "$TARGET" | sort -V | tail -n 1)" = "$current" ] && ! $DOWNGRADE; then
    die "$TARGET is older than $current; use --allow-downgrade if you are sure"
  fi
done
if [ "$TARGET" = "$PINNED" ] && [ "$TARGET" = "$RUNNING" ]; then
  echo "Already pinned to and running $TARGET; nothing to do. (Use scripts/deploy.sh to redeploy.)"
  exit 0
fi

echo "Changes: https://github.com/$IMAGE/commits/main"
if $DEPLOY && ! $YES; then
  read -r -p "Pin $TARGET and deploy it to $RG? This restarts the PDS. [y/N] " answer || answer=""
  [[ "$answer" =~ ^[Yy]$ ]] || { echo "Nothing changed."; exit 1; }
fi

if [ "$TARGET" != "$PINNED" ]; then
  sed -i.bak "/\"pdsImageTag\": {/,/}/s/\"value\": \".*\"/\"value\": \"$TARGET\"/" "$PARAMS"
  rm -f "$PARAMS.bak"
  [ "$(param pdsImageTag)" = "$TARGET" ] || die "could not update $PARAMS"
  echo "Pinned $TARGET in $PARAMS"
fi
if $DEPLOY; then
  "$ROOT/scripts/deploy.sh"
fi
echo "Save the change to $PARAMS in version control so it matches what is deployed."
