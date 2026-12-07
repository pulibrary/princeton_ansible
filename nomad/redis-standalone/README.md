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
(also registered in Consul as `redis-standalone-staging`) with the password
from `vault_nomad_redis_standalone_staging_password`.
