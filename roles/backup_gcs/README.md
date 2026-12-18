# backup_gcs

Mounts a Google Cloud Storage bucket with gcsfuse and copies a local directory
into it every night. The mount follows `roles/postgresql/tasks/backup_gcs_mount.yml`
(service account key, systemd mount unit, stale-mount recovery); the copy is an
`rsync` run by a systemd timer.

Used by `playbooks/lib_backup.yml` to copy everything under `/backup` on
`lib-bkpsvr` (firewall and vCenter config backups, Redis snapshots) to
`gs://pul-lib-backup/<host>/backup/`.

## Before the first run

1. Create the bucket (`backup_gcs_bucket_name`) in **us-east4**, and a service account that can
   create and overwrite objects in it.
2. Put the service account's JSON key, vault-encrypted, at
   `roles/backup_gcs/files/<name>.json` and set `backup_gcs_key_src` to
   `files/<name>.json`.
3. Add lifecycle rules to the bucket for retention. The copy never deletes
   anything in the bucket: files removed locally stay there until the
   lifecycle rules expire them.

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `backup_gcs_bucket_name` | (required) | bucket to mount |
| `backup_gcs_key_src` | (required) | vault-encrypted service account key in `files/` |
| `backup_gcs_sync_source` | `/backup` | directory to copy |
| `backup_gcs_sync_prefix` | `inventory_hostname` | copies land in `gs://<bucket>/<prefix>/<basename of source>/` |
| `backup_gcs_sync_excludes` | `*.part`, `.*` | skipped (partial uploads, dotfiles) |
| `backup_gcs_sync_on_calendar` | `*-*-* 04:00:00` | when the copy runs |
| `backup_gcs_mountpoint` | `/mnt/gcs-backup` | where the bucket is mounted |

## Running it by hand

```sh
sudo systemctl start backup-gcs-sync.service
journalctl -u backup-gcs-sync.service -n 50
```

The copy refuses to run if the bucket isn't mounted, so it can't fill the
local disk by writing into an empty mountpoint.
