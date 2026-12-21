# PgCat (staging PostgreSQL pooler)

`lib-postgres-staging.princeton.edu:5432` is a service endpoint, not a VM.
It is a PgCat connection pooler running on the production Nomad cluster's
`staging` node pool, in front of the staging PostgreSQL 15 and 18 primaries.

```
client ──TCP 5432──▶ lib-postgres-staging.princeton.edu
                      CNAME adc-dev.lib.princeton.edu (172.20.80.19, keepalived VIP)
                      NGINX Plus stream, allow-listed
                        └─ Consul SRV _pgcat-staging._tcp.service.consul (resolver valid=5s)
                            └─ Nomad job pgcat-staging, 2 allocs on distinct hosts, static ports 6432/9930
                                ├─ lib-postgres-staging1.princeton.edu:5432 (PostgreSQL 15 primary, SCRAM)
                                ├─ postgres18-staging1.lib.princeton.edu:5432 (PostgreSQL 18 primary, SCRAM)
                                └─ pgcat_figgy_staging_primary:5432 (figgy staging PostgreSQL 15 primary;
                                   see FIGGY_STAGING_PROXMOX.md)
```

The database name a client connects with picks the pool, and each pool
points at one upstream, so one PgCat serves every server above.

| Piece | Where |
| --- | --- |
| Nomad job | `nomad/pgcat/deploy/staging.hcl` |
| Role (config, checks, deploy) | `roles/pgcat` (uses `roles/nomad_app`) |
| Playbook | `playbooks/nomad_pgcat.yml` |
| Staging values | `group_vars/nomad_pgcat/staging.yml` |
| Secrets | `group_vars/nomad_pgcat/vault.yml` |
| Load balancer | `roles/nginxplus/files/conf/stream/dev/nomad-proxy.conf` (`pgcat-staging`) |

## Design notes

- **Why the load balancer.** Allocations move between clients. The staging
  NGINX Plus pair already proxies TCP to Nomad services by resolving Consul
  SRV records (RabbitMQ, memcached); PgCat uses the same pattern, so the
  hostname stays stable across reschedules. Port 5432 was free on both adc-dev
  hosts (checked 2026-12-05).
- **Static ports.** PgCat listens on 6432 and serves metrics on 9930, on the
  host as well as in the container. Neither port was in use on the staging
  clients (checked 2026-12-05), and Nomad only places an allocation on a node
  where both are free.
  NGINX does plain TCP passthrough; HTTP routing (Traefik) cannot carry the
  PostgreSQL protocol.
- **Network access.** ufw on the LBs allows everything inbound, so the
  `server` block restricts 5432 to libnet (128.112.200.0/21), library servers
  (172.20.80.0/22) and the administrative networks used for ssh on the LBs
  (10.249.0.0/18, 10.249.64.0/18). PgCat reaches PostgreSQL from the Nomad
  staging clients, which are already in `pg_hba.conf` on
  lib-postgres-staging1.
- **TLS.** None between clients and PgCat for now: PgCat replies `N` to
  `SSLRequest`, so `sslmode=prefer` (the libpq default) connects in
  plaintext, `sslmode=require` fails. PostgreSQL negotiates TLS inside the
  protocol, so the LB cannot terminate it. Enabling it means a certificate for
  lib-postgres-staging.princeton.edu (issue it with
  `playbooks/utils/certinext_incommon_certbot.yml`), cert/key in the Nomad
  Variable, two more
  `template` blocks rendering them into `secrets/`, and
  `tls_certificate`/`tls_private_key` in the role template.
- **Secrets.** The rendered `pgcat.toml` (passwords included) is stored as
  `PGCAT_TOML` in the Nomad Variable `nomad/jobs/pgcat-staging` and rendered
  to `secrets/pgcat.toml` (mode 0400, uid 999). Only the job's workload
  identity can read that path. The job spec carries a keyed checksum, never
  the config.
- **Config changes roll.** The checksum changes the job spec, so Nomad rolls
  allocations one at a time behind health checks (`auto_revert`). The template
  is `change_mode = "noop"` so a Variable update alone does not restart every
  allocation at once.
- **Shutdown.** `kill_signal = SIGINT` makes PgCat stop accepting and drain
  for `shutdown_timeout` (25s) inside the 30s `kill_timeout`. SIGTERM would
  exit at once. `shutdown_delay = 10s` lets the LB drop the allocation from
  Consul first.
- **Health checks** are TCP on the pooler port and HTTP `/metrics`. The
  upstream is not part of the check: restarting PgCat does not fix PostgreSQL.
- **Metrics in SigNoz.** PgCat only serves Prometheus `/metrics` and cannot
  push OTLP. An `alloy` sidecar task (poststart, `grafana/alloy` pinned by
  digest) scrapes this allocation's port 9930 every 60s and pushes OTLP/HTTP
  to the node's log-shipping Alloy on port 4318, the same path traefik-wall
  uses; log-shipping exports to SigNoz. In SigNoz, filter on
  `service.name = pgcat-staging`; `host.name` tells the two allocations apart.
  Metric names are PgCat's own (`pgcat_pools_cl_waiting`,
  `pgcat_pools_sv_active`, ...).
- **Several PostgreSQL versions.** Each entry in `pgcat_upstreams` is a
  server with its own `max_server_connections` budget; each pool names one
  upstream. PgCat speaks wire protocol 3.0 to every server, which
  PostgreSQL 15 and 18 both accept. Tested locally (2026-12-13) with the
  pinned image and role-rendered config: one PgCat serving 15 and 18 pools
  at once, the same username in both, and each pool reaching its own server.
  A broken 18 upstream (host missing, `pg_hba` reject, or role missing) does
  not stop PgCat from starting or affect the 15 pools; only that pool's
  clients get `Pool down`, and it recovers once the server is back. Moving an
  app from 15 to 18 changes only its pool's `upstream`; the pool name, and so
  the app's database name, stays the same.
- **Image** `ghcr.io/postgresml/pgcat:v1.2.0`, pinned by digest. v1.2.0
  (2024-08-30) is the latest tagged release; config keys were checked against
  that tag's `CONFIG.md`, `pgcat.toml` and `src/config.rs`. Where they
  disagree the source wins (e.g. `validate_config`, not `verify_config`;
  `query_parser_enabled` defaults to false).
- **Sizing.** 2 allocations × `pool_size` per user. The staging primary has
  `max_connections = 400` with ~210 in use before the apps moved; the role
  refuses configs that would let PgCat open more than
  `max_server_connections` (360).

## Prerequisites

1. `group_vars/nomad_pgcat/vault.yml` exists with
   `vault_pgcat_staging_admin_password` and
   `vault_pgcat_staging_smoke_password`.
2. VPN, Nomad login (`./bin/login`), ssh to lib-postgres-staging1 and the
   adc-dev hosts, and the devbox shell for vault.
3. For the PostgreSQL 18 upstream (postgres18-staging1): `pg_hba.conf` there
   allows the Nomad staging clients (nomad-client-staging1..4, where the
   allocations run), and the login-only role `pgcat_smoke` exists with the
   same password as on lib-postgres-staging1. Until then PgCat still starts,
   but the `pgcat_smoke_pg18` pool answers `Pool down`.

## Deploy

```bash
# 1. Dry run: input checks, config check, `nomad job plan`. Nothing is written
#    (variable put and job run are skipped in check mode).
ansible-playbook playbooks/nomad_pgcat.yml --check --diff

# 2. Deploy: creates the login-only role pgcat_smoke on lib-postgres-staging1,
#    writes nomad/jobs/pgcat-staging, runs the job and waits for it.
ansible-playbook playbooks/nomad_pgcat.yml

# 3. Confirm allocations and the Consul record the LB will use.
nomad job status pgcat-staging
dig +short @nomad-host-prod1.lib.princeton.edu -p 8600 _pgcat-staging._tcp.service.consul SRV

# 4. Load balancer, standby first (adc-dev1 held the VIP on 2026-12-05;
#    check with: ssh pulsys@adc-dev1.lib.princeton.edu "ip -br a | grep 172.20.80.19").
ansible-playbook playbooks/nginxplus.yml --limit adc-dev2.lib.princeton.edu -t update_conf --check --diff
ansible-playbook playbooks/nginxplus.yml --limit adc-dev2.lib.princeton.edu -t update_conf
ssh pulsys@adc-dev2.lib.princeton.edu "sudo nginx -t && sudo ss -ltn '( sport = :5432 )'"
ansible-playbook playbooks/nginxplus.yml --limit adc-dev1.lib.princeton.edu -t update_conf
ssh pulsys@adc-dev1.lib.princeton.edu "sudo nginx -t && sudo ss -ltn '( sport = :5432 )'"
```

`-t update_conf` uploads and reloads but skips the role's `nginx -t`
validation task, hence the explicit check.

## Smoke test

VPN addresses (172.20.192.0/19) are not in the LB allow-list, so a
workstation gets `server closed the connection unexpectedly` and the LB logs
`access forbidden by rule`. Run psql from a host on the library server
network instead; lib-postgres-staging1 has psql. The password goes over ssh
on stdin, not on a command line.

```bash
v="$(devbox run -- ansible-vault view group_vars/nomad_pgcat/vault.yml 2>/dev/null \
  | sed -n 's/^vault_pgcat_staging_smoke_password: "\(.*\)"$/\1/p')"
printf '%s\n' "$v" | ssh pulsys@lib-postgres-staging1.princeton.edu '
  read -r PGPASSWORD; export PGPASSWORD
  psql "host=lib-postgres-staging.princeton.edu port=5432 dbname=pgcat_smoke user=pgcat_smoke sslmode=prefer connect_timeout=5" \
    -XAt -c "select current_user, current_database(), inet_server_addr(), pg_is_in_recovery()" </dev/null'
unset v
```

Expected: `pgcat_smoke|postgres|172.20.80.197|f`: the role, the upstream
database behind the `pgcat_smoke` pool, lib-postgres-staging1, and the
primary.

For the PostgreSQL 18 upstream, use `dbname=pgcat_smoke_pg18` and add
`current_setting('server_version_num')` to the select. Expect the role,
`postgres`, postgres18-staging1's address, `f`, and a version starting
with `18`.

### Admin console

The virtual database `pgcat` on the same endpoint, user `pgcat_admin`,
password `vault_pgcat_staging_admin_password`. Same pattern as the smoke test:

```bash
v="$(devbox run -- ansible-vault view group_vars/nomad_pgcat/vault.yml 2>/dev/null \
  | sed -n 's/^vault_pgcat_staging_admin_password: "\(.*\)"$/\1/p')"
printf '%s\n' "$v" | ssh pulsys@lib-postgres-staging1.princeton.edu '
  read -r PGPASSWORD; export PGPASSWORD
  psql "host=lib-postgres-staging.princeton.edu port=5432 dbname=pgcat user=pgcat_admin connect_timeout=5" \
    -X -c "SHOW POOLS" </dev/null'
unset v
```

| Column | Meaning | Healthy |
|---|---|---|
| `cl_active` / `cl_idle` | app connections into PgCat | > 0 once the app has moved |
| `cl_waiting` | clients queued because the pool is full | 0; otherwise the pool is too small and clients error after `connect_timeout` (3s) |
| `sv_active` / `sv_idle` | connections to lib-postgres-staging1 | about equal to the client count (session mode is 1:1) |
| `maxwait` | longest current wait, seconds | 0 |

The load balancer picks one allocation per login, and each allocation keeps
its own counters, so `SHOW POOLS` shows half the picture; run it a few times
to see both. For both at once, read each allocation's metrics on port 9930
(reachable from lib-postgres-staging1; no password needed):

```bash
ssh pulsys@lib-postgres-staging1.princeton.edu '
  for h in nomad-client-staging1 nomad-client-staging3; do
    echo "== $h"; curl -s http://$h.lib.princeton.edu:9930/metrics | grep -E "pgcat_pools_(cl_waiting|cl_active|sv_active)"
  done'
```

The hosts are where the allocations ran in December 2026. If one stops
answering, Nomad has moved it: find the current nodes with
`nomad job status pgcat-staging`.

## Rollback

No application uses this endpoint until its owners switch, so every step
below is safe to run on its own.

```bash
# Bad config change: revert the vars commit and redeploy. The variable and
# checksum go back, and Nomad rolls the allocations.
git revert <commit> && ansible-playbook playbooks/nomad_pgcat.yml

# Note: `nomad job revert` alone is not enough after a config change, because
# the reverted allocations still render the current Nomad Variable.

# Remove the service completely.
nomad job stop -purge pgcat-staging
nomad var purge nomad/jobs/pgcat-staging

# Remove the LB entry: delete the pgcat-staging upstream/server blocks from
# nomad-proxy.conf and rerun the nginxplus commands above.

# Remove the smoke-test role (only if no pool uses it).
ssh pulsys@lib-postgres-staging1.princeton.edu "sudo -u postgres psql -c 'DROP ROLE pgcat_smoke'"
```
