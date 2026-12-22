#!/usr/bin/env bash
# Deploys infra/main.bicep with infra/parameters/<resource group>.parameters.json, then waits for the
# new revision to take over. Never reads secret values.
#
# Usage: RESOURCE_GROUP=<name> scripts/deploy.sh [--force] [extra az parameters, e.g. enableSnapshotPruning=false]
#   --force           deploy even if there is no recent snapshot
#   RESOURCE_GROUP    resource group and parameter file name (required)
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RG=${RESOURCE_GROUP:-}
PARAMS="$ROOT/infra/parameters/$RG.parameters.json"
MAX_SNAPSHOT_AGE_MINUTES=15

die() { echo "ERROR: $*" >&2; exit 1; }
param() { sed -n "/\"$1\": {/,/}/s/.*\"value\": \"\(.*\)\".*/\1/p" "$PARAMS"; }

FORCE=false
if [ "${1:-}" = "--force" ]; then FORCE=true; shift; fi
[ -n "$RG" ] || die "set RESOURCE_GROUP, e.g. RESOURCE_GROUP=my-pds $0"
[ -f "$PARAMS" ] || die "no parameter file at $PARAMS (copy example.parameters.json to create it)"
# Follow links, so settings can live in another repository.
PARAMS=$(readlink -f "$PARAMS")

PREFIX=$(param namePrefix)
HOST=$(param pdsHostname)
TAG=$(param pdsImageTag)
APP="$PREFIX-pds-app"
[ -n "$PREFIX" ] && [ -n "$HOST" ] && [ -n "$TAG" ] || die "namePrefix, pdsHostname and pdsImageTag must be set in $PARAMS"

# /pds is an EmptyDir volume: the new revision starts from the latest snapshot.
STORAGE_ID=$(az storage account list -g "$RG" --query "[?starts_with(name, '$PREFIX')].id | [0]" -o tsv)
UPLOADS=$(az monitor metrics list --resource "$STORAGE_ID/blobServices/default" --metric Transactions \
  --aggregation Total --interval PT5M --start-time "$(date -u -d "$MAX_SNAPSHOT_AGE_MINUTES minutes ago" +%FT%TZ)" \
  --filter "ApiName eq 'PutBlob' and ResponseType eq 'Success'" \
  --query 'sum(value[].timeseries[].data[].total)' -o tsv || true)
UPLOADS=${UPLOADS%%.*}
echo "Snapshots uploaded in the last $MAX_SNAPSHOT_AGE_MINUTES minutes: ${UPLOADS:-unknown}"
if ! [ "${UPLOADS:-0}" -gt 0 ] 2>/dev/null; then
  $FORCE || die "no recent snapshot found; newer data could be lost. Use --force to deploy anyway."
fi

ADMIN_ID=$(az ad signed-in-user show --query id -o tsv)
CERT_ID=$(az containerapp env certificate list -g "$RG" -n "$PREFIX-cae" \
  --query "[?name=='$PREFIX-managed-cert'].id | [0]" -o tsv)
[ -n "$ADMIN_ID" ] || die "could not look up the signed-in user"
# The template replaces the vault's admin access policy with ADMIN_ID.
ADMINS=""
VAULT=$(az keyvault list -g "$RG" --query "[?starts_with(name, '$PREFIX-')].name | [0]" -o tsv)
if [ -n "$VAULT" ]; then
  ADMINS=$(az keyvault show -g "$RG" -n "$VAULT" --query 'properties.accessPolicies[].objectId' -o tsv)
fi
[ -z "$ADMINS" ] || grep -qxF "$ADMIN_ID" <<< "$ADMINS" ||
  die "the signed-in user is not the Key Vault administrator; deploying would replace the current one"
[ -n "$CERT_ID" ] || die "certificate $PREFIX-managed-cert not found; deploying would drop the custom domain"

echo "Deploying PDS $TAG to $RG..."
az deployment group create -g "$RG" -n main \
  --template-file "$ROOT/infra/main.bicep" \
  --parameters "@$PARAMS" adminObjectId="$ADMIN_ID" certificateResourceId="$CERT_ID" "$@" \
  --query properties.provisioningState -o tsv

REVISION=$(az containerapp show -g "$RG" -n "$APP" --query properties.latestRevisionName -o tsv)
echo "Waiting for $REVISION to take over (the old revision serves until then)..."
for _ in $(seq 60); do
  ACTIVE=$(az containerapp revision list -g "$RG" -n "$APP" --query '[].[name,properties.healthState]' -o tsv)
  if [ "$ACTIVE" = "$REVISION"$'\t'"Healthy" ]; then
    VERSION=$(curl -fsS -m 10 "https://$HOST/xrpc/_health" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p' || true)
    if [ -n "$VERSION" ] && { [ "$VERSION" = "$TAG" ] || [[ ! "$TAG" =~ ^[0-9]+(\.[0-9]+){2}$ ]]; }; then
      echo "Done: https://$HOST is running PDS $VERSION"
      exit 0
    fi
  fi
  sleep 5
done
die "$REVISION did not take over within the time limit. Check: az containerapp logs show -g $RG -n $APP --revision $REVISION"
