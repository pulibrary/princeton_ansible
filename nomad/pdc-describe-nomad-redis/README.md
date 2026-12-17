# pdc-describe Nomad Redis

pdc-describe's own Redis: a single instance with no Sentinel and no replicas,
on the standard port **6379**. It is **not** the shared staging Redis
([../redis-standalone](../redis-standalone)), which bibdata, dpul, orangelight
and pulfalight use. It runs on its own VM, `describe-nomad-redis-staging1`,
which keeps its data in the `pdc-describe-nomad-redis-staging` Nomad host volume
(AOF + RDB under `/data`).

| | pdc-describe-nomad-redis | redis-standalone (shared) |
|---|---|---|
| Nomad job / Consul service | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| VM | `describe-nomad-redis-staging1` | `nomad-redis-client-staging1` |
| Port | 6379 | 6379 |
| Host volume | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| Memory (task / `maxmemory`) | 1024 MB / 768 MB | 2048 MB / 1536 MB |

Both use `maxmemory-policy noeviction` (Sidekiq can't tolerate evicted keys).

## Setting up the VM

`describe-nomad-redis-staging1.lib.princeton.edu` is in
`nomad_clients_production_staging`, so it joins the **production** Nomad
cluster in the `staging` node pool, like the other staging clients. Provision
it as a Nomad client on that host only, with a dry run first:

```sh
ansible-playbook playbooks/nomad.yml -e runtime_env=production \
  --limit describe-nomad-redis-staging1.lib.princeton.edu --check --diff
```

Then confirm it joined: `nomad node status | grep describe-nomad-redis` should
show it `ready` in pool `staging`. The job and volume pin to the node name
`describe-nomad-redis-staging1`.

## Deployment

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml`

The playbook runs `nomad` commands from `nomad_production[0]`; the job itself
runs only on `describe-nomad-redis-staging1`.

## Changing the Redis version

The image is pinned in `group_vars/pdc_describe_nomad_redis/staging.yml`
(`pdc_describe_nomad_redis_version`). Bump it there, or override it for one run:

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml -e pdc_describe_nomad_redis_version=8.12.1-alpine`

## Connecting

`describe-nomad-redis-staging1.lib.princeton.edu:6379`, no password.
pdc-describe reads `PDC_REDIS_URL` (host) and `PDC_REDIS_DB`, and its port
defaults to 6379, so moving it only changes the host.

The pdc-describe staging hosts (172.20.80.127 and .135) are on LibNetPvt,
which the Nomad clients' `DOCKER-USER` rules already allow, so no firewall
exception is needed as long as the new VM's clients stay on LibNetPvt.

## Moving pdc-describe here from pdc-describe-redis-staging1

Not done yet; pdc-describe still uses `pdc-describe-redis-staging1`. When you
move it, use the same script and runbook as the shared Redis, with this
instance as the target:

```sh
mig() { devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb \
  --log pdc-redis-migration.log \
  --source pdc-describe-redis-staging1.lib.princeton.edu:6379 \
  --target describe-nomad-redis-staging1.lib.princeton.edu:6379 "$@"; }
```

From a laptop, tunnel through a LibNetPvt host as in
`docs/runbook-redis-staging1-to-nomad.md`. After cutover, set
`app_pdc_redis_host` in `group_vars/pdc_describe/staging.yml` to
`describe-nomad-redis-staging1.lib.princeton.edu`.
