# Proxmox HA affinity synchronization

Staging runs a root cron job every five minutes on
`lib-pvehpdc-stg03.princeton.edu`. It discovers all QEMU VMs across the cluster,
excluding templates, containers, and VM 1000, and registers missing VMs with HA.

Optionally, when `proxmox_ha_affinity_excluded_node` is set, it also
synchronizes the rule named by `proxmox_ha_affinity_rule` with
`nodes <excluded node>`, `affinity negative`, and `strict 1`, keeping every VM
off that node. Proxmox updates the shared `/etc/pve/ha/rules.cfg` through its
API; the script never overwrites the file. With no excluded node the job only
enrolls VMs and never reads or changes HA rules.

Staging runs enrollment only. Its rule used to keep VMs off `lib-pvefs-stgqw`,
the old quorum witness node; the witness is now `pve-qnetd-staging1`, a
corosync QDevice that is not a cluster node and runs no VMs (see
`playbooks/proxmox_qnetd.yml`). The old rule `ha-rule-3c06ac09-aef3` is no
longer managed and should be removed by hand:

```sh
sudo pvesh delete /cluster/ha/rules/ha-rule-3c06ac09-aef3
```

New HA registrations use `started` for running VMs and `stopped` for stopped
VMs. Existing HA resource settings are preserved. Registration enables HA
recovery for those VMs. Registration and rule updates are separate API calls,
so a newly registered VM has a brief interval before the rule covers it.
Unknown VM state or lack of quorum aborts the run. No VMs means the existing
rule is retained. Existing rule comments and its administrative disabled state
are preserved; other rules are untouched.

`proxmox_ha_affinity_excluded_vmids` controls VM exclusions (staging: `[1000]`).
Excluded VMs are omitted from enrollment and removed from this rule on the next
sync with eligible VMs when a rule is managed. Their existing HA registration is left intact.

Deploy only this job with an existing SSH certificate:

```sh
ansible-playbook playbooks/utils/proxmox_ha_affinity.yml -e proxmox_ssh_user=libdoas
```

The main `playbooks/proxmox.yml` also includes the role. The dedicated playbook
also accepts `proxmox_user` as an alias for
`proxmox_ssh_user`; if both are supplied, `proxmox_ssh_user` takes precedence.
Sandbox is disabled
by default. Configure the runner, rule, excluded node, and schedule through
`proxmox_ha_affinity_*` variables; staging values live in
`group_vars/proxmox/staging.yml`. Run against all cluster nodes when changing
the runner or disabling the job so old cron entries are removed.

The job first runs on the next five-minute boundary after deployment. It uses
a local `flock` to prevent overlap and API digest checks to reject concurrent
rule edits. There is no automatic scheduler failover: if the runner is down,
existing rules remain active but enrollment (and any managed rule's membership)
stops refreshing until it returns.
Failures and changes are logged under `proxmox-ha-affinity` in syslog/journal;
errors also go to cron's stderr.

On the runner, trigger and inspect a run with:

```sh
sudo flock -n /run/lock/proxmox-ha-affinity.lock /usr/local/sbin/sync-proxmox-ha-affinity --exclude-vmids 1000
sudo pvesh get /cluster/ha/resources --output-format json-pretty
sudo journalctl -t proxmox-ha-affinity
```

Run the local behavioral tests with:

```sh
python3 -m unittest discover -s roles/proxmox_ha_affinity/tests -v
```

Check all Proxmox playbooks and account selection offline with:

```sh
.venv/bin/python -m unittest discover -s playbooks/tests -v
```

These integration checks cover staging and sandbox, role lookup with the
repository configuration, tagged HA runs, and cron runner selection. Syntax
checks use temporary playbook copies with vault references omitted; they do
not validate secrets or connect to the cluster.
