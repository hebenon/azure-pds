# Redeploying the live `mensmachina` stack

`infra/main.bicep` with `infra/parameters/mensmachina.parameters.json` describes the PDS running in the
`mensmachina` resource group. Parameters not listed in that file use the template defaults.

```bash
scripts/deploy.sh
```

The script looks up the Key Vault admin and certificate IDs, which are not committed. It refuses to deploy if there is no
recent snapshot, if the certificate is missing, or if you are not signed in as the Key Vault administrator. It then
waits until the new revision is serving the pinned version.

## Upgrading the PDS

The version is pinned by `pdsImageTag` in the parameter file.

```bash
scripts/upgrade-pds.sh            # show the pinned, running and latest versions
scripts/upgrade-pds.sh latest     # pin the latest release and deploy it
scripts/upgrade-pds.sh 0.4.7001   # pin a specific version and deploy it
```

Commit the parameter file afterwards. Use `--no-deploy` to change only the pin. Downgrades are refused unless you pass
`--allow-downgrade`, because a newer version may already have migrated the databases.

## Before deploying

- **Every deployment replaces the container.** `/pds` is an `EmptyDir` volume, so the new revision restores
  the latest blob snapshot. Writes since that snapshot (taken about every 5 minutes) can be lost.
- **`PDS-SMTP-URL` is reset to a placeholder** by every deployment. Rerun `scripts/acs-smtp-setup.sh`
  afterwards if email is in use.
- The JWT secret, admin password and PLC rotation key are only referenced by name. The template never
  writes them.

## Snapshot pruning

After each successful upload, the backup loop keeps the newest `backupRetentionCount` snapshots (576 for this stack, about
two days at 5-minute intervals) and the last snapshot of each UTC day for the newest `backupDailyRetentionCount` days
(90). It deletes the rest, at most 500 per iteration. A failed snapshot, upload or listing never
deletes anything.

Deletion is permanent because blob soft delete is off. To preview different retention settings, deploy them with
`enableSnapshotPruning` set to `false`; the loop then only logs `Pruning disabled: would delete ...`.

New snapshots are uploaded to the Hot tier because Cold bills every archive for at least 90 days. Leave
`storageAccessTier` as `Cold`: changing the account default re-tiers, and bills for, every existing snapshot.

## Not managed by the template

| Resource | Notes |
| --- | --- |
| `pds-cae/pds-managed-cert` | Created by `infra/create-managed-certificate.sh`. |
| DNS `@` A and `_atproto` TXT records in `mensmachina.com` | Created by hand. Recreate them if the zone is rebuilt. |
| `pds-auto`, its `BackupPdsFiles` runbook and role assignments | Left over from the Azure Files design. The schedule is not linked to the runbook. |
| `pds-data` file share; `pdsfiles` and `pds-data-share` environment storages | Not mounted by the current app. The share is empty. |
