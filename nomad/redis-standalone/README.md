# Redis Standalone

A single Redis instance with no Sentinel and no replicas. It's pinned to
`nomad-redis-client-staging1`, which keeps its data in the
`redis-standalone-staging` Nomad host volume (AOF + RDB under `/data`).

For the highly available Sentinel cluster, see [../redis](../redis).

## Deployment

`ansible-playbook playbooks/nomad_redis_standalone.yml`

## Changing the Redis version

The image is pinned in `group_vars/nomad_redis_standalone/staging.yml`
(`redis_standalone_version`). Bump it there, or override it for one run:

`ansible-playbook playbooks/nomad_redis_standalone.yml -e redis_standalone_version=8.12.1-alpine`

## Connecting

Applications connect to `nomad-redis-client-staging1.lib.princeton.edu:6379`
(also registered in Consul as `redis-standalone-staging`). Each app uses its
own database number; see the table in `roles/redis/README.md`.

There is no password for now. The apps that use the central staging Redis
build `redis://host:port/db` URLs with no password, and
lib-redis-staging1 never had one. `vault_nomad_redis_standalone_staging_password`
and the `REDIS_PASSWORD` Nomad variable stay in place for when the apps support
a password; at that point switch the ACL back to `>{{ .REDIS_PASSWORD }}`.

## Memory

`maxmemory 1536mb` with `noeviction`, under the 2048 MB task limit. When Redis
is full it rejects writes (`OOM command not allowed`) instead of evicting keys,
because evicting Sidekiq keys would drop jobs. Raise both limits together.

## Migrating from lib-redis-staging1

See `docs/runbook-redis-staging1-to-nomad.md` and
`nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb`.
