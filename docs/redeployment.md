# Redeploying and upgrading an existing stack

`scripts/deploy.sh` and `scripts/upgrade-pds.sh` read `infra/parameters/<resource group>.parameters.json`. Git ignores
these files. Parameters you leave out use the template defaults.

## Set up

```bash
cp infra/parameters/example.parameters.json infra/parameters/<RESOURCE_GROUP>.parameters.json
export RESOURCE_GROUP=<RESOURCE_GROUP>
```

Keep a copy of your file somewhere safe, such as a private repository. The scripts follow symbolic links, so the file in
`infra/parameters` can be a link to it. For a new stack, follow the [quickstart](quickstart.md) first.

## Deploy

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

Save the changed parameter file afterwards. Use `--no-deploy` to change only the pin. Downgrades are refused unless you pass
`--allow-downgrade`, because a newer version may already have migrated the databases.

## Before deploying

- **Every deployment replaces the container.** `/pds` is an `EmptyDir` volume, so the new revision restores
  the latest blob snapshot. Writes since that snapshot (taken about every 5 minutes) can be lost.
- **Set `seedSmtpPlaceholder` to `false` once email is set up.** Otherwise every deployment replaces the
  credentials that `scripts/acs-smtp-setup.sh` stored in `PDS-SMTP-URL` with a placeholder.
- The JWT secret, admin password and PLC rotation key are only referenced by name. The template never
  writes them.

## Snapshot pruning

After each successful upload, the backup loop keeps the newest `backupRetentionCount` snapshots (200 by default, about
17 hours at 5-minute intervals) and the last snapshot of each UTC day for the newest `backupDailyRetentionCount` days (0 by default).
It deletes the rest, at most 500 per iteration. A failed snapshot, upload or listing never
deletes anything.

Deletion is permanent because blob soft delete is off. To preview different retention settings, deploy them with
`enableSnapshotPruning` set to `false`; the loop then only logs `Pruning disabled: would delete ...`.

New snapshots are uploaded to the Hot tier because Cold bills every archive for at least 90 days. Changing
`storageAccessTier` on an existing account re-tiers, and bills for, every snapshot without a tier of its own.

## Not managed by the template

- The managed certificate, `<PREFIX>-cae/<PREFIX>-managed-cert`, which `infra/create-managed-certificate.sh` creates.
- Any other DNS records in the zone, such as an `_atproto` TXT record for a handle.
