# pdc-describe Nomad Redis

pdc-describe's own Redis: a single instance with no Sentinel and no replicas,
on the standard port **6379**. It is **not** the shared staging Redis
([../redis-standalone](../redis-standalone)), which bibdata, dpul, orangelight
and pulfalight use, and it doesn't run on that Redis's VM.

| | pdc-describe-nomad-redis | redis-standalone (shared) |
|---|---|---|
| Nomad job / Consul service | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| Node | a staging-pool client with 6379 free (not nomad-redis-client-staging1 or nomad-client-staging1/3/4) | nomad-redis-client-staging1 |
| Port | 6379 | 6379 |
| Host volume | `pdc-describe-nomad-redis-staging` | `redis-standalone-staging` |
| Memory (task / `maxmemory`) | 1024 MB / 768 MB | 2048 MB / 1536 MB |

Both use `maxmemory-policy noeviction` (Sidekiq can't tolerate evicted keys)
and persist with AOF plus RDB under `/data`.

## Where it runs

It isn't pinned to a named node. On the first deploy Nomad creates the host
volume on a staging-pool client where 6379 is free. Excluded because they
already publish 6379: `nomad-redis-client-staging1` (shared Redis) and
`nomad-client-staging1`/`3`/`4` (`redis-staging`, the Sentinel Redis used by
figgy-infrastructure). That leaves `nomad-client-staging2` and
`dpul-collections-staging1`/`2` today. If another job claims 6379 on one of
those, add it to the exclusions in both the job file and the group_vars. The
job then always runs on the node that holds the volume, because its data lives
there. To see which node that is:

```sh
nomad volume status -type host pdc-describe-nomad-redis-staging
nomad job status pdc-describe-nomad-redis-staging
```

That node's hostname is what pdc-describe connects to. It stays the same unless
the volume is deleted and recreated.

## Deployment

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml`

Staging Nomad jobs run on the production Nomad cluster, in the `staging` node
pool. The playbook only runs `nomad` commands from `nomad_production[0]`.

## Changing the Redis version

The image is pinned in `group_vars/pdc_describe_nomad_redis/staging.yml`
(`pdc_describe_nomad_redis_version`). Bump it there, or override it for one run:

`ansible-playbook playbooks/nomad_pdc_describe_redis.yml -e pdc_describe_nomad_redis_version=8.12.1-alpine`

## Connecting

`<node from "Where it runs">.lib.princeton.edu:6379`, no password.
pdc-describe reads `PDC_REDIS_URL` (host) and `PDC_REDIS_DB`, and its port
defaults to 6379, so only the host changes.

The pdc-describe staging hosts (172.20.80.127 and .135) are on LibNetPvt,
which the Nomad clients' `DOCKER-USER` rules already allow, so no firewall
exception is needed.

## Moving pdc-describe here from pdc-describe-redis-staging1

Not done yet; pdc-describe still uses `pdc-describe-redis-staging1`. When you
move it, use the same script and runbook as the shared Redis, with this
instance as the target (replace `<node>` with the node from "Where it runs"):

```sh
mig() { devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb \
  --log pdc-redis-migration.log \
  --source pdc-describe-redis-staging1.lib.princeton.edu:6379 \
  --target <node>.lib.princeton.edu:6379 "$@"; }
```

From a laptop, tunnel through a LibNetPvt host as in
`docs/runbook-redis-staging1-to-nomad.md`. After cutover, set
`app_pdc_redis_host` in `group_vars/pdc_describe/staging.yml` to that node's
hostname.
