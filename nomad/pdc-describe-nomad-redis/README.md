# pdc-describe Nomad Redis

pdc-describe's own Redis: a single instance with no Sentinel and no replicas.
It is **not** the shared staging Redis
([../redis-standalone](../redis-standalone)), which bibdata, dpul, orangelight
and pulfalight use. It runs on the same VM, `nomad-redis-client-staging1`, but
has its own job, Consul service, host volume, port and memory limit.

| | pdc-describe-nomad-redis | redis-standalone (shared) |
|---|---|---|
| Nomad job / Consul service | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| Host port | **6380** | 6379 |
| Host volume | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| Memory (task / `maxmemory`) | 1024 MB / 768 MB | 2048 MB / 1536 MB |

Both use `maxmemory-policy noeviction` (Sidekiq can't tolerate evicted keys)
and persist with AOF plus RDB under `/data`.

## Deployment

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml`

Staging Nomad jobs run on the production Nomad cluster, in the `staging` node
pool. The playbook only runs `nomad` commands from `nomad_production[0]`.

## Changing the Redis version

The image is pinned in `group_vars/pdc_describe_nomad_redis/staging.yml`
(`pdc_describe_nomad_redis_version`). Bump it there, or override it for one run:

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml -e pdc_describe_nomad_redis_version=8.12.1-alpine`

## Connecting

`nomad-redis-client-staging1.lib.princeton.edu:6380`, no password. pdc-describe
reads `PDC_REDIS_URL` (host), `PDC_REDIS_PORT` and `PDC_REDIS_DB`.

The pdc-describe staging hosts (172.20.80.127 and .135) are on LibNetPvt,
which the Nomad clients' `DOCKER-USER` rules already allow, so no firewall
exception is needed.

## Moving pdc-describe here from pdc-describe-redis-staging1

Not done yet; pdc-describe still uses `pdc-describe-redis-staging1`. When you
move it, use the same script and runbook as the shared Redis, with this
instance as the target:

```sh
mig() { devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb \
  --log pdc-redis-migration.log \
  --source pdc-describe-redis-staging1.lib.princeton.edu:6379 \
  --target nomad-redis-client-staging1.lib.princeton.edu:6380 "$@"; }
```

From a laptop, tunnel through a LibNetPvt host as in
`docs/runbook-redis-staging1-to-nomad.md`. Then set `app_pdc_redis_host` to
`nomad-redis-client-staging1.lib.princeton.edu` and add `PDC_REDIS_PORT=6380`
to pdc-describe's staging `rails_app_vars`.
