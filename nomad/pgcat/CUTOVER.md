# Runbook: promote lib-postgres-staging3 and swap DNS

Moves the staging PostgreSQL 15 primary off the VMware VM that is
lib-postgres-staging1 today. The standby lib-postgres-staging3 is promoted,
then DNS moves so the name **lib-postgres-staging1 points at the new
primary**. Everything that uses that name (PgCat, the apps' `postgres_host` /
`db_host`, abid, the inventory) follows without a config change. The old VM
gets a temporary name and is retired after the announcement.

| Label | Today | IP | After |
| --- | --- | --- | --- |
| old1 | lib-postgres-staging1 (VMware), primary | 172.20.80.197 | stopped, renamed `lib-postgres-staging-old1`, retired |
| new1 | lib-postgres-staging3, standby of old1 | 172.20.80.109 | **primary**, named `lib-postgres-staging1` |
| new2 | lib-postgres-staging2, standby of new1 (cascaded) | 172.20.80.162 | standby of new1, name unchanged |

Replication is physical streaming (WAL). When new1 is promoted it starts a new
timeline; new2 follows it without a rebuild because
`recovery_target_timeline` defaults to `latest`.

## Before the day

Shell snippets assume `ssh pulsys@lib-postgres*` and `sudo -u postgres psql -XAt`.

### 1. DNS preparation (request to OIT)

the form bizarrely changes it from 300s to 600 :shrug:

- **Lower the TTL** on `lib-postgres-staging1`, `lib-postgres-staging2` and
  `lib-postgres-staging3` from 300s to 60s at least a day ahead, so caches
  have already expired by the window. Check with
  `dig +noall +answer lib-postgres-staging1.princeton.edu`.
- **Create `lib-postgres-staging-old1.princeton.edu` → 172.20.80.197** now.
  After the swap it is the only way to reach old1 by name.
- Have the DNS change ready to apply: `lib-postgres-staging1` A record →
  172.20.80.109.

### 2. Replication is healthy

```bash
# old1: new1 is streaming from it.
sudo -u postgres psql -XAt -c "select client_addr, state, sync_state from pg_stat_replication"
# expect: 172.20.80.109|streaming|async
sudo -u postgres psql -XAt -c "select slot_name, active from pg_replication_slots"
# expect: lib_postgres_staging3|t

# new1: it is a standby, receiving from old1, and feeding new2.
sudo -u postgres psql -XAt -c "select pg_is_in_recovery()"                            # t
sudo -u postgres psql -XAt -c "select status, sender_host from pg_stat_wal_receiver"  # streaming|...197 (or its name)
sudo -u postgres psql -XAt -c "select client_addr, state from pg_stat_replication"    # 172.20.80.162|streaming
sudo -u postgres psql -XAt -c "select slot_name, active from pg_replication_slots"    # lib_postgres_staging2|t
```

Each standby streams through its own physical slot (`lib_postgres_staging3` on
old1, `lib_postgres_staging2` on new1), which the bootstrap playbook expects
(section 3a). Both were created by hand because the standbys had
been seeded without them. A slot keeps WAL for a standby that goes offline, so
if a standby is going to be down for long, drop its slot
(`select pg_drop_replication_slot('<name>')`) rather than let the primary's disk
fill. After the promotion in the cutover, new2's slot is on new1 and survives
the promotion; old1's slot goes away with old1.

### 3. How new2 finds its upstream

```bash
# new2
sudo -u postgres psql -XAt -c "show primary_conninfo"
sudo grep -n primary_conninfo /var/lib/postgresql/15/main/postgresql.auto.conf
```

- **It names `lib-postgres-staging3`:** new2 keeps working while that record
  exists. Before you delete the record, point new2 at the new name (step 8 of
  the cutover). Otherwise new2 can't reconnect after its next disconnect.
- **It uses `172.20.80.109`:** nothing breaks, but switching it to
  `lib-postgres-staging1` in step 8 keeps it correct if new1 is ever replaced.

### 3a. Building or checking a standby: the bootstrap playbook

`playbooks/utils/postgresql_staging_standby_bootstrap.yml` (on `i8171_pgcat`)
is the one way to create or verify a standby in this cluster. It was used on
to build the PostgreSQL 18 pair, and it worked. For this PG15 pair
you only run it with `--check`, because both standbys already exist: it then
reports "already a standby of this upstream" and verifies streaming.

**What you give it**

| Argument | Meaning |
|---|---|
| `--limit`, `standby_target`, `standby_confirm` | the standby host. All three must be the same name, and the host's real `hostname -s` must equal it. |
| `standby_target_ip` | the standby's IP (the playbook checks the guest really holds it) |
| `standby_upstream`, `standby_upstream_ip` | the server it copies from |
| `standby_upstream_role` | `primary`, or `standby` if the upstream is itself a standby (cascade) |
| `standby_application_name`, `standby_slot_name` | the label and the replication slot, e.g. `lib_postgres_staging2` |
| `standby_data_mount` | the mount holding the data directory (`/` here) |
| `standby_hba_source` | a host whose `pg_hba.conf` is copied (must be running) |
| `standby_group_vars` | only for another major version, e.g. `postgresql18` (default `postgresql`) |

**Before you run it:** the `postgresql` role has run on the target with
`-e '{"postgresql_cluster": false}'` (packages, `python3-psycopg2`, `acl`,
`postgresql.conf`), and the `replication` role exists on the upstream.

**What it does:** copies `pg_hba.conf` from `standby_hba_source` (Debian keeps
it outside the data directory, so `pg_basebackup` never carries it), adds the
replication lines, adds one line on the upstream and reloads it, then runs
`pg_basebackup -R`. It never restarts the upstream and never promotes. With
`--check` every assertion and read-only probe still runs and it stops before
changing the target.

**The three rules that decide whether it runs**

1. **Slot.** A fresh copy needs NO existing slot (the playbook creates it; a
   stale one stops the play, drop it with `pg_drop_replication_slot`). An
   already-built standby needs its slot to exist. This pair is already built,
   so its slots must exist.
2. **Data directory.** Empty or package-created is a fresh copy. A running
   standby is verified and left alone. A real cluster (for example a
   promoted one) stops the play: move the directory aside first.
3. **Names.** The machine's `hostname -s` must equal `standby_target`.
   Rename the host (and the Proxmox VM) before the run, not after.

**Dry run for this pair.** Both runs must report an existing standby, confirm
it is streaming, and change nothing. new2 is seeded from new1, so its upstream
is new1 with role `standby`:

```bash
# new1 (lib-postgres-staging3) from old1
ansible-playbook playbooks/utils/postgresql_staging_standby_bootstrap.yml \
  --limit lib-postgres-staging3.princeton.edu \
  -e standby_target=lib-postgres-staging3.princeton.edu \
  -e standby_confirm=lib-postgres-staging3.princeton.edu \
  -e standby_target_ip=172.20.80.109 \
  -e standby_upstream=lib-postgres-staging1.princeton.edu \
  -e standby_upstream_ip=172.20.80.197 \
  -e standby_upstream_role=primary \
  -e standby_application_name=lib_postgres_staging3 \
  -e standby_slot_name=lib_postgres_staging3 \
  -e standby_data_mount=/ \
  -e standby_hba_source=lib-postgres-staging1.princeton.edu \
  --check

# new2 (lib-postgres-staging2) from new1
ansible-playbook playbooks/utils/postgresql_staging_standby_bootstrap.yml \
  --limit lib-postgres-staging2.princeton.edu \
  -e standby_target=lib-postgres-staging2.princeton.edu \
  -e standby_confirm=lib-postgres-staging2.princeton.edu \
  -e standby_target_ip=172.20.80.162 \
  -e standby_upstream=lib-postgres-staging3.princeton.edu \
  -e standby_upstream_ip=172.20.80.109 \
  -e standby_upstream_role=standby \
  -e standby_application_name=lib_postgres_staging2 \
  -e standby_slot_name=lib_postgres_staging2 \
  -e standby_data_mount=/ \
  -e standby_hba_source=lib-postgres-staging1.princeton.edu \
  -e standby_max_rate=50M \
  --check
```

### 4. new1 can serve the apps

Physical replication copies the data directory (databases, roles, passwords,
extensions). It does **not** copy `/etc/postgresql/15/main/`, so the server
config and `pg_hba.conf` on new1 must be checked by hand.

```bash
# On each of old1 and new1, then diff the outputs.
sudo cat /etc/postgresql/15/main/pg_hba.conf | grep -v '^\s*#' | sed '/^\s*$/d' | sort
sudo -u postgres psql -XAt -c "select name, setting from pg_settings
  where name in ('max_connections','shared_buffers','work_mem','listen_addresses',
                 'password_encryption','wal_keep_size','max_wal_senders',
                 'max_replication_slots','synchronous_standby_names',
                 'shared_preload_libraries') order by 1"
dpkg -l | awk '/postgresql-15|postgis/ {print $2, $3}'
```

- **`pg_hba.conf` on new1** must allow every client old1 allows: the Nomad
  staging clients (PgCat), the hosts that still connect directly (abid,
  catalog_cluster), and replication from new2. Entries are by client IP, so
  the DNS swap doesn't change them.
- **`max_connections`** must be at least 400. PgCat caps itself at 360 (`max_server_connections` in
  `group_vars/nomad_pgcat/staging.yml`), plus the direct connections. Both old1
  and new1 are at 400.
- **`listen_addresses`** must include the server's address, not just
  `localhost`.
- **Extension packages** (for example PostGIS) must be installed on new1.
  Replay doesn't need them, but queries do.
- **`synchronous_standby_names`** must be empty on new1. Also check
  `/var/lib/postgresql/15/main/postgresql.auto.conf`, which *is* replicated.
  A leftover value makes every commit on the new primary hang.

### 4a. Collation and index check (glibc and PostgreSQL build differ)

old1 is Ubuntu 22.04 (glibc 2.35, PostgreSQL 15.14). new1 and new2 are
Ubuntu 24.04 (glibc 2.39, PostgreSQL 15.20). Replication copies the data
files byte for byte, so every database still records collation version 2.35
and new1 will use those indexes under glibc 2.39. PostgreSQL warns about this
(`database ... has a collation version mismatch`) on every connection to
new1 and new2.

Check on new1 (a standby, so this is read-only) that the text indexes are
still in sort order under glibc 2.39. `amcheck` is already installed in the
big databases; for any other, run `create extension if not exists amcheck` on
old1 and let it replicate. The check reads every btree index with a
collatable column, so it is slow on cold storage (about 45 minutes for the
ten largest databases on 2026-12-09). Run it well before the day.

```bash
# on new1: save as /tmp/amcheck_text_idx.sh, then
#   bash /tmp/amcheck_text_idx.sh <db> [<db> ...]
for db in "$@"; do
  echo "== $db"
  (cd /tmp && sudo -u postgres psql -XAt -d "$db" <<'SQL' 2>&1 | grep -v -e 'collation version' -e '^DETAIL' -e '^HINT')
DO $$
DECLARE r record; n int := 0; bad int := 0;
BEGIN
  FOR r IN SELECT c.oid, c.oid::regclass AS idx
           FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
           WHERE a.amname = 'btree' AND i.indisvalid AND c.relpersistence = 'p'
             AND EXISTS (SELECT 1 FROM unnest(string_to_array(i.indcollation::text,' ')::oid[]) o WHERE o NOT IN (0,950,951))
  LOOP
    n := n + 1;
    BEGIN
      PERFORM bt_index_check(r.oid);
    EXCEPTION WHEN OTHERS THEN
      bad := bad + 1;
      RAISE NOTICE 'BAD INDEX %: %', r.idx, SQLERRM;
    END;
  END LOOP;
  RAISE NOTICE 'checked %, bad %', n, bad;
END $$;
SQL
done
```

How to read it:

- **`bad 0`:** the sort order is unchanged for that database. Nothing to
- **Any other `BAD INDEX`:** a real ordering fault. Rebuild that index in
  step 5a.
- amcheck only covers btree. List the other indexes on collatable columns
  (gin and gist, for example trigram) and rebuild those in step 5a:

```bash
for db in $(sudo -u postgres psql -XAt -c "select datname from pg_database where datallowconn and datname <> 'template0'" 2>/dev/null); do
  sudo -u postgres psql -XAt -d "$db" 2>/dev/null -c "select current_database(), c.oid::regclass, a.amname, pg_size_pretty(pg_relation_size(c.oid))
    from pg_index i join pg_class c on c.oid=i.indexrelid join pg_am a on a.oid=c.relam
    where a.amname <> 'btree' and exists (select 1 from unnest(string_to_array(i.indcollation::text,' ')::oid[]) o where o not in (0,950,951))"
done
```

### 5. Direct connections

abid and catalog_cluster still connect to `lib-postgres-staging1` directly.
With the DNS swap they follow the name: catalog_cluster opens no connections
yet, and abid needs a restart after the swap (step 7) so it reconnects.

### 6. Ansible safety

`roles/postgresql/tasks/warm_standby_follower.yml` **deletes the data
directory and re-runs `pg_basebackup`** on any host in
`postgresql_cluster.followers` that has no `standby.signal`. After the swap
the inventory (`group_vars/postgres_staging_cluster.yml`: leader
`lib-postgres-staging1`, followers `[lib-postgres-staging2]`) describes the
new layout correctly, and new1 is the leader, so it is safe. Until the swap
is done, though, the inventory name `lib-postgres-staging1` still reaches
old1. Nobody runs `playbooks/postgresql.yml` against these hosts during the
window. Never add old1 under its new name to `postgres_staging_cluster`.

`postgresql.yml` on a branch without commit 5f0fc0896 does not have the safety
settings from `group_vars/postgres_staging_cluster.yml` on
`i7136_staging_pg_proxmox` (`postgresql_hba_reload_only: true`,
`postgresql_standby_auto_bootstrap: false`). Without them a `pg_hba.conf` change
restarts the leader, and a follower with no `standby.signal` is wiped. Do not
run it from `i8171_pgcat` against any of these hosts.

### 7. Announce

Post the window in #infrastructure and tell the owners of the staging apps.
Writes fail for the whole window and reads fail for most of it.

## Cutover

### 1. Confirm new1 has caught up (old1 still running)

```bash
# old1
sudo -u postgres psql -XAt -c "select pg_current_wal_lsn()"
# new1: both values should match old1's, or be within a few kB
sudo -u postgres psql -XAt -c "select pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()"
```

### 2. Stop old1 (this stops all writes)

A clean shutdown streams the final WAL, including the shutdown checkpoint,
to connected standbys before exiting. Don't use `immediate` mode.

```bash
# old1
sudo systemctl stop postgresql@15-main
sudo systemctl disable postgresql@15-main     # a reboot must not bring it back as a second primary
sudo -u postgres /usr/lib/postgresql/15/bin/pg_controldata /var/lib/postgresql/15/main \
  | grep -E "Database cluster state|Latest checkpoint location"
# expect: "shut down" and an LSN, call it L
```

### 3. Confirm new1 received everything

```bash
# new1
sudo -u postgres psql -XAt -c "select pg_last_wal_replay_lsn()"
# must be >= L from step 2. If it is behind, wait and re-check. Do NOT
# promote until it is caught up, or the last transactions are lost.
```

### 4. Promote new1

```bash
# new1
sudo -u postgres psql -XAt -c "select pg_promote(wait => true, wait_seconds => 60)"   # t
sudo -u postgres psql -XAt -c "select pg_is_in_recovery(), timeline_id from pg_control_checkpoint()"
# expect: f and a timeline one higher than before
sudo -u postgres psql -XAt -c "show synchronous_standby_names"   # empty
```

### 5. Check new2 followed

```bash
# new1
sudo -u postgres psql -XAt -c "select client_addr, state from pg_stat_replication"
# expect 172.20.80.162|streaming (can take about a minute to reconnect)
# new2
sudo -u postgres psql -XAt -c "select pg_is_in_recovery(), status from pg_stat_wal_receiver"   # t|streaming
```

### 5a. Rebuild what the new glibc and PostgreSQL build need

Do this on new1 after it is promoted and new2 has followed, and before the DNS
swap. No client can write yet (old1 is stopped and DNS still points there), so
the rebuild does not compete with traffic. Skip nothing here without reading
"4a" under "Before the day".

```bash
# new1: must be the primary (expect f)
sudo -u postgres psql -XAt -c "select pg_is_in_recovery()"

# 1. indexes flagged by the amcheck runs in 4a (BAD INDEX = a PG 15.20 deduplication
#    metapage rejection, not a collation fault). Plain REINDEX is fine here:
#    nothing is writing. Run from /tmp to avoid the "could not change directory" noise.
cd /tmp
sudo -u postgres psql -X -d analytics_staging -c "REINDEX INDEX session_website_id_created_at_country_idx"
sudo -u postgres psql -X -d grafana-staging   -c "REINDEX INDEX session_pkey"   # found 2026-12-13
# 2. add REINDEX INDEX lines here for any other BAD INDEX or any gin/gist/hash/brin
#    index that 4a listed (dpulc_staging non-btree listing: still to be run)

# 3. record the new collation version, in every database (seconds)
for db in $(sudo -u postgres psql -XAt -c "select datname from pg_database where datallowconn" 2>/dev/null); do
  sudo -u postgres psql -XAt -d "$db" -c "ALTER DATABASE \"$db\" REFRESH COLLATION VERSION" 2>/dev/null
done

# 4. verify: datcollversion is 2.39 everywhere, and new2 is still streaming
sudo -u postgres psql -XAt -c "select datname, datcollversion from pg_database order by 1" 2>/dev/null
sudo -u postgres psql -XAt -c "select client_addr, state, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) from pg_stat_replication" 2>/dev/null
```

Do not run `ALTER DATABASE ... REFRESH COLLATION VERSION` before 4a shows the
indexes are fine, and not on a standby (it writes). `REINDEX` also fails on a
standby ("cannot execute REINDEX during recovery"), so none of 5a can be tried
beforehand on new1 or new2. The amcheck pass over all 40 small databases
(2026-12-13) found only `grafana-staging` `session_pkey` as bad; the zero-index
databases were `catalog_cluster_staging`, `cdh_baserow_rails_sandbox`,
`pul_migration_canary`, `reservoir_nomad_sandbox`, `reservoir_staging`,
`tigerdata_ci`, `tigerdata_prod`, `whichiso_staging`. Do not use
`reindexdb --all`: it rebuilds every index, including those on the 238 GB
`dpulc_staging`, which adds time to the write outage for nothing.

### 6. Swap DNS

Only now, with old1 stopped and new1 promoted:

- `lib-postgres-staging1` A → **172.20.80.109**
- `lib-postgres-staging-old1` A → 172.20.80.197 (created in preparation)
- `lib-postgres-staging3`: keep it as a second name for 172.20.80.109 until
  step 8 is done, then delete it.

```bash
dig +short lib-postgres-staging1.princeton.edu     # 172.20.80.109
```

Until caches expire (one TTL), some clients still try 172.20.80.197. Those
connections are refused at once because old1 is stopped. Nothing can write
to the old server.

### 7. Make clients look the name up again

```bash
nomad job restart -yes pgcat-staging      # both PgCat allocations, one at a time
```

PgCat resolves the upstream name when it opens a server connection. A
restart makes it drop every connection still aimed at old1 instead of
waiting for `server_lifetime` (1h). Then restart abid's Nomad job, and any
app that still shows connection errors.

### 8. Point new2 at the new name

If step 3 of "Before the day" showed `lib-postgres-staging3` or an IP:

```bash
# new2: keep every other key in primary_conninfo as it is, change only host=
sudo -u postgres psql -XAt -c "ALTER SYSTEM SET primary_conninfo = '<same string with host=lib-postgres-staging1.princeton.edu>'"
sudo -u postgres psql -XAt -c "select pg_reload_conf()"
sudo -u postgres psql -XAt -c "select status, sender_host from pg_stat_wal_receiver"   # streaming|lib-postgres-staging1...
```

On PostgreSQL 15 a reload is enough; the WAL receiver restarts on its own.

### 9. Give new1 its new identity

```bash
# new1
sudo hostnamectl set-hostname lib-postgres-staging1
# everyone who ssh'd to the old staging1, and the Ansible controller:
ssh-keygen -R lib-postgres-staging1.princeton.edu
ssh-keygen -R lib-postgres-staging3.princeton.edu
```

Without the `known_hosts` cleanup, ssh and Ansible refuse to connect
because the host key for `lib-postgres-staging1` changed.

### 10. Verify

Run the README smoke test (it goes over ssh to `lib-postgres-staging1`, which
is now new1). Expect:

```text
pgcat_smoke|postgres|172.20.80.109|f
```

From an app host, for example bibdata-staging1:

```bash
sudo -u deploy bash -c 'source /home/deploy/app_configs/bibdata && PGPASSWORD="$BIBDATA_DB_PASSWORD" psql "host=$BIBDATA_DB_HOST port=5432 user=$BIBDATA_DB_USERNAME dbname=$BIBDATA_DB" -XAt -c "select inet_server_addr(), pg_is_in_recovery()"'
# expect: 172.20.80.109|f
```

Then run `SHOW POOLS` (README, "Admin console") and check that `cl_waiting`
is 0.

### 11. Announce

Post in #infrastructure that `lib-postgres-staging1` is now the new server
and old1 is stopped, pending retirement.

## If DNS can't be swapped on the spot

Make PgCat the switch instead, and let DNS catch up later:

1. Before the day, prepare a branch that changes `lib-postgres-staging1` to
   `lib-postgres-staging3` in `group_vars/nomad_pgcat/staging.yml`
   (lines 17, 175 and 181, all three together), and test it with
   `ansible-playbook playbooks/nomad_pgcat.yml --check --diff`.
2. At cutover step 6, deploy that branch instead of swapping DNS. Nomad rolls
   the two allocations; logins on the one not yet rolled fail until it does.
3. abid and catalog_cluster still point at old1 by name. Repoint them by hand
   during the window, or accept that abid is down until DNS moves.
4. When DNS has been swapped, revert the PgCat branch (back to
   `lib-postgres-staging1`) and redeploy, then do cutover steps 8–10.

## Rollback

- **Before step 4 (promotion):** nothing has changed. Start old1 again
  (`systemctl enable --now postgresql@15-main`) and you're back where you
  started. new1 is still a standby.
- **After step 4, before apps write to new1 (this includes step 5a):** you can still go back. Stop
  new1, start old1, and put DNS back (`lib-postgres-staging1` →
  172.20.80.197), then restart PgCat again. The DNS change takes a TTL to
  reach everyone. new1 is now on a different timeline and must be rebuilt as
  a standby (`pg_basebackup` from old1).
- **After apps have written to new1:** roll forward only. Going back to old1
  would throw away those writes. If old1 is needed again, rebuild it as a
  standby of new1.

## Afterwards

Repo changes:

1. `playbooks/postgresql.yml`: drop `../host_vars/lib-postgres-staging3.princeton.edu.yml`
   from vars_files. That file doesn't exist and the name is going away.
2. `playbooks/postgresql_db_migration.yml` and `playbooks/figgy_db_migration.yml`:
   update the staging3 mentions in their usage comments.
3. `nomad/pgcat/README.md`: expected smoke-test output becomes `172.20.80.109`.
4. Inventory: add `lib-postgres-staging-old1` only while old1 is being
   retired, then remove it. `postgres_staging_cluster`, `postgresql_staging`,
   `cdh_shared_staging` and every app's `postgres_host` already say
   `lib-postgres-staging1`, which is now correct.
5. Put the TTLs back to 300s.

Retire old1 after the announcement, using the decommission issue template:

- Remove its checkmk, otel and Fleet registrations. Anything keyed on the
  old hostname may now show up twice or attach to new1.
- Delete the `lib-postgres-staging-old1` record and the VMware VM.

Staging is then down to one standby (new2). Plan a replacement so it keeps
two copies of the data.
