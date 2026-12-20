# proxmox_config_backup

Nightly configuration backup of each Proxmox VE node, the same way as the Redis
backups (`roles/redis/tasks/backup.yml`). A systemd timer on each node runs
`pve-config-backup.sh`, which collects the node's configuration read-only,
encrypts it with age, and copies it over SSH to
`bkpproxmox@lib-bkpsvr:/backup/proxmox/<node>/`. lib-bkpsvr copies `/backup`
to `gs://pul-lib-backup/lib-bkpsvr.princeton.edu/backup/` on its own timer
(`roles/backup_gcs`) and prunes `/backup/proxmox` once a month.

Installed by `playbooks/proxmox_config_backup.yml` (`serial: 1`, no handlers).

## What it installs on a node, and nothing else

| Path | What |
|---|---|
| `/usr/local/lib/pve-config-backup/pve-config-backup.sh` | the backup script |
| `/usr/local/lib/pve-config-backup/bin/age`, `age-plugin-pq` | age v1.4.0 from the upstream release: downloaded and sha256-checked on the controller, unpacked on the node |
| `/usr/local/lib/pve-config-backup/recipients` | age public keys |
| `/usr/local/lib/pve-config-backup/config_db_snapshot.py` | config.db snapshot through Python's sqlite3 |
| `/root/.ssh/pve_config_backup_ed25519` | push key for `bkpproxmox@lib-bkpsvr` (separate file; `authorized_keys` and `config` untouched) |
| `/etc/systemd/system/pve-config-backup.{service,timer}` | the unit and its timer (01:30 + up to 30 min random delay) |

## What is collected

- `cluster/config.db`: snapshot of `/var/lib/pve-cluster/config.db` through
  `sqlite3.Connection.backup` (read-only source, `integrity_check` on the copy).
- `files/etc/pve/`: all of `/etc/pve` (`nodes/`, `priv/`, `ha/`, `firewall/`,
  `sdn/`, `mapping/`, ...). Symlinks are kept as symlinks.
- `files/...`: the per-node paths in `proxmox_config_backup_paths` (network,
  corosync, iSCSI, multipath, LVM, apt, sysctl, modprobe, kernel cmdline, grub,
  chrony, vzdump, `/etc/cron.d`, `/etc/crontab`, `/etc/systemd/system`, SSH
  host keys, `/root/.ssh`). Missing paths are skipped.
- `state/*.txt`: `pveversion -v`, `ip -d addr`, `ip -d link`, `pvs`, `vgs`,
  `lvs -a`, `multipath -ll`, `iscsiadm -m session -P 3`, `corosync-cfgtool -s`,
  `corosync-quorumtool -s`, `ha-manager status`, `qm list`, `pct list`,
  `systemctl list-timers --all`, `uptime -s`.

## Output on lib-bkpsvr

```
/backup/proxmox/<node>/<node>-<YYYYMMDDTHHMMSSZ>.tar.gz.age   encrypted
/backup/proxmox/<node>/<node>-<YYYYMMDDTHHMMSSZ>.MANIFEST.txt plaintext
```

A node's `config.db` is marked stale when the node is in
`proxmox_config_backup_stale_hosts` (the NS nodes), corosync is not active, or
corosync-quorumtool does not report `Quorate: Yes`.

## Settings

`group_vars/proxmox/config_backup.yml`: `proxmox_config_backup_age_recipients`
(required), `proxmox_config_backup_stale_hosts`, and the push key (from vault).
`group_vars/lib_backup/main.yml`: the `bkpproxmox` user and
`proxmox_backup_days_to_keep` (30). Role defaults: schedule, timeouts, paths,
commands, age version and checksum.

## Comparing snapshots (optional)

Nothing above needs an operator. To see what changed on a node, for example
before and after a change window, run on your workstation:

```sh
bin/pve-config-backup-diff -i ~/.config/age/pve-config-backup.key --host lib-pvehpdc-stg03.princeton.edu
```

It reads the node's two latest snapshots straight from lib-bkpsvr
(`ssh pulsys@lib-bkpsvr 'sudo -n ...'`), decrypts them in a private temporary
directory, removes secret files, prints the diff and deletes everything. It
runs on the workstation because only the age identity can decrypt the backups.
`--from`/`--to` pick other snapshots; leave out `--host` for every node.

key can be found on Lastpass with:

```bash
lpass show --notes 7539492605176355307 | pbcopy
```

To write it to a file for bin/pve-config-backup-diff -i and age -d -i, readable only by you:

```bash
(umask 077; mkdir -p ~/.config/age && lpass show --notes 7539492605176355307 > ~/.config/age/pve-config-backup.key)
```


## Manual restore

There is no restore automation. Restore by hand, one file at a time.

**Never restore `/etc/cron.d/` or anything under `/etc/pve/ha/`.** `/etc/cron.d`
is in the backup as evidence only. HA resources, groups and rules are
recreated by hand with `ha-manager` after the cluster is quorate and healthy.

1. Pick the snapshot and node; read its `MANIFEST.txt`. Prefer a snapshot
   with `quorate: yes`, `config.db stale: no` and no failures for the files
   you need. Do not use a stale `config.db` (NS nodes) as a source for
   cluster-wide config.
2. Copy it from lib-bkpsvr, then decrypt and unpack on your workstation, in a
   private directory:
   ```sh
   umask 077; d=$(mktemp -d)
   age -d -i KEY -o "$d/n.tar.gz" <node>-<stamp>.tar.gz.age
   tar -xzf "$d/n.tar.gz" -C "$d"
   ```
   Check `sha256sum` of what you'll restore against the manifest.
3. Per-node files (`files/etc/network/interfaces`, `files/etc/iscsi/...`,
   `files/etc/multipath.conf`, `files/etc/lvm/...`, etc.): diff against the
   live file first, then copy only the file you need with
   `scp` + `install -o root -g root -m <mode>` on the node. Apply the change
   the way that subsystem expects (`ifreload -a`, `multipath -r`, ...), one
   node at a time, during a change window.
4. Cluster config (`files/etc/pve/...`, except `ha/` and `priv/`): only write
   to `/etc/pve` on a quorate node, and only individual files (for example a
   VM's `qemu-server/<vmid>.conf`, `storage.cfg`, `datacenter.cfg`). pmxcfs
   replicates them to the other nodes.
5. `config.db`: last resort, only for rebuilding a node's pmxcfs from scratch
   under Proxmox's documented recovery procedure, with pve-cluster stopped on
   that node only. Get a second person to review first.
6. Secrets (`priv/`, corosync authkey, SSH host keys): restore only when
   rebuilding the same node, and only from a snapshot whose manifest shows the
   node was healthy.
7. Remove the decrypted copy: `rm -rf "$d"`.

## Removing it from a node

```sh
systemctl disable --now pve-config-backup.timer
rm /etc/systemd/system/pve-config-backup.{service,timer} /root/.ssh/pve_config_backup_ed25519
rm -r /usr/local/lib/pve-config-backup /var/lib/pve-config-backup
systemctl daemon-reload
```
