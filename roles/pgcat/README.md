# pgcat

Configures and deploys [PgCat](https://github.com/postgresml/pgcat), a
PostgreSQL connection pooler, as a Nomad job. The role renders `pgcat.toml`,
checks it, stores it in the job's Nomad Variable, and hands off to
`roles/nomad_app` to create any upstream roles and to plan and run the job.

Staging serves `lib-postgres-staging.princeton.edu:5432`. The deployment
details (traffic path, DNS, smoke test, rollback) are in
[`nomad/pgcat/README.md`](../../nomad/pgcat/README.md).

## Flow

1. `tasks/validate.yml` checks the inputs: admin password present and not a
   PgCat default, pools reference defined upstreams, users have passwords,
   `min_pool_size <= pool_size`, and the **connection budget**:
   `sum(pool_size) * pgcat_instance_count <= max_server_connections` for
   every upstream.
2. `templates/pgcat.toml.j2` renders the config. Strings are emitted with
   `to_json`, which is valid TOML, so passwords cannot break the file.
3. `files/check_pgcat_config.py` parses the result on the controller
   (`tomllib`) and repeats PgCat v1.2.0's own startup checks plus this repo's
   policy (one primary, no replicas, no query parser). It prints only
   structural errors, never values.
4. `nomad_app` writes `PGCAT_TOML` to `nomad/jobs/<pgcat_nomad_var_name>`,
   runs `pgcat_database_connections`, then plans/runs the job with
   `-var config_checksum=… -var instance_count=…`.

Every task that touches the rendered file or passwords is `no_log`.

## Variables

See `defaults/main.yml` for all of them. The ones you set per environment:

| Variable | Purpose |
| --- | --- |
| `pgcat_admin_password` | Required, from vault. Admin console (`psql … dbname=pgcat`). |
| `pgcat_instance_count` | Allocations; each opens its own server connections. |
| `pgcat_upstreams` | `name: {host, port, max_server_connections}`. |
| `pgcat_pools` | List of `{name, database, upstream, pool_mode?, users: [{username, password, pool_size?, min_pool_size?, statement_timeout_ms?}]}`. |
| `pgcat_pool_defaults` | Defaults for pool mode, pool size, timeouts. |
| `pgcat_database_connections` | Passed to `nomad_app` `database_connections` to create roles. |

`name` is the database name clients connect to; `database` is the real
database on the upstream. They can differ.

## Pooling choices and compatibility

The defaults are deliberately conservative:

- **`session` mode.** A client keeps one server connection for its whole
  session, so everything that works on a direct connection works through
  PgCat: prepared statements, `SET`, advisory locks, `LISTEN/NOTIFY`, temp
  tables. The gain is a hard cap on server connections, not multiplexing.
  Client connections beyond `pool_size` wait (`connect_timeout`) for a free
  server connection.
- **`transaction` mode** is available per pool, but only for apps that
  tolerate it: no session-level `SET`, advisory locks or `LISTEN`, and
  server-side prepared statements off (Rails: `prepared_statements: false`).
  `prepared_statements_cache_size` stays 0.
- **Single primary, no splitting.** `default_role = "primary"`,
  `query_parser_enabled = false`. `lib-postgres-staging2` is a warm standby,
  not a readable replica, so nothing is routed to it. Add replicas only after
  confirming hot standby and replication lag requirements.
- **Client auth is MD5 challenge.** PgCat keeps each user's plaintext password
  in its config and answers clients with an MD5 challenge (PgCat v1.2.0 has
  no client-side SCRAM). PgCat → PostgreSQL uses SCRAM, which the staging
  server requires. Clients that set `require_auth=scram-sha-256` will fail.
- **No client TLS yet.** PgCat answers `SSLRequest` with `N`, so
  `sslmode=prefer`/`disable` work and `sslmode=require` fails. See
  `nomad/pgcat/README.md` for what enabling it involves.
- `statement_timeout` and `idle_client_in_transaction_timeout` are 0 (off).
  When PgCat's statement timeout fires it sends a terminal error, drops the
  client connection and discards the server connection (`client.rs`), unlike
  PostgreSQL's `statement_timeout`, which cancels only the query. Prefer the
  PostgreSQL setting (per role or per app) if a timeout is needed.

## Adding an application pool

```yaml
pgcat_pools:
  - name: "figgy_staging"
    database: "figgy_staging"
    upstream: "primary"
    users:
      - username: "{{ vault_figgy_staging_db_user }}"
        password: "{{ vault_figgy_staging_db_password }}"
        pool_size: 10
```

Raise the upstream's `max_server_connections` if the budget check fails,
after checking headroom on the server (`max_connections` minus current use).
Point the app at `lib-postgres-staging.princeton.edu` only when its owners
choose to; nothing in this role changes application settings.

## Testing

```bash
# Molecule: renders, checks, idempotence, and negative cases (bad budget,
# default admin password, unknown upstream). No Nomad needed.
cd roles/pgcat && devbox run mtest

# End to end against the pinned PgCat image and PostgreSQL 15 in containers:
# SCRAM upstream, session semantics, admin console, /metrics, SIGINT drain.
roles/pgcat/tests/integration.sh
```
