NetBox
======

Installs [NetBox Community](https://github.com/netbox-community/netbox) on
Ubuntu 24.04 (noble) from a release archive. NetBox runs under gunicorn,
with an RQ worker for background jobs, behind a local nginx.

Each release unpacks to `/opt/netbox-<version>`, and `/opt/netbox` points at
the live one. To upgrade, change `netbox_version` and run the playbook. The
role installs the new release beside the old one, migrates the database,
then moves the symlink. To roll back, point the symlink at the old release.
This only works if the new release has not migrated the database in a way
the old one cannot read.

What it does
------------

1. Checks that the secrets are set, and the Entra values too when
   `netbox_entra_enabled` is true.
2. Installs the build packages, and uv from the `astral-uv` snap (the same
   way as cdh-ansible's `build_dependencies` [role](https://github.com/Princeton-CDH/cdh-ansible/tree/main/roles/build_dependencies)).
3. Creates the `netbox` system user and the data directories under
   `/var/lib/netbox`. Uploads, scripts and reports live there, outside the
   release, so an upgrade keeps them.
4. Downloads and unpacks the release, and writes `configuration.py` and
   `gunicorn.py`.
5. Builds `<release>/.venv` with `uv venv` and installs `requirements.txt`
   with `uv pip install`. NetBox ships no `uv.lock`, so `uv sync --locked`
   is not possible.
6. Checks that the database and Redis are reachable, then runs the steps
   upstream's `upgrade.sh` runs: `migrate`, the documentation build,
   `collectstatic`, and the post-upgrade maintenance commands. The
   maintenance commands run when migrations ran or dependencies changed,
   and on every run until they have succeeded once for the release.
7. Moves the `/opt/netbox` symlink, installs the `netbox` and `netbox-rq`
   systemd units, and starts them.
8. Creates the local superuser. Running it again is safe: an existing user
   counts as no change.
9. Writes and enables the nginx site, and disables the default site.

Requirements
------------

The role does not create the database. In `playbooks/netbox.yml`,
`psql_client` runs first and creates the database and its user on
`postgres_host`. NetBox then connects to `netbox_db_host`, which is PgCat,
not the database server. The PgCat pool must exist before the first run
(`playbooks/nomad_pgcat.yml`).

Redis must be reachable at `netbox_redis_host`. NetBox uses two databases
on it, `netbox_redis_tasks_db` and `netbox_redis_caching_db`.

TLS is handled by the load balancer. The local nginx listens on plain HTTP
port 80 and passes `X-Forwarded-Proto` through, so Django builds `https`
URLs.

Role variables
--------------

Every variable is in `defaults/main.yml`, with a comment. These are the
ones that need setting:

| Variable | Notes |
| --- | --- |
| `netbox_secret_key` | 50 characters or more. Generate it with `netbox/generate_secret_key.py`. |
| `netbox_api_token_peppers` | A map of `{id: pepper}`. When you add a pepper, keep the old ids, or existing API tokens stop working. |
| `netbox_db_host`, `netbox_db_name`, `netbox_db_user`, `netbox_db_password` | The PgCat address and the pool's credentials. |
| `netbox_redis_host` and the two Redis database numbers | Pick databases that no other app on that Redis uses. |
| `netbox_public_hostname` | The name the load balancer serves. It is added to `ALLOWED_HOSTS`, as is `inventory_hostname`. |
| `netbox_superuser_email`, `netbox_superuser_password` | The local break-glass account. |
| `netbox_entra_enabled`, `netbox_entra_client_id`, `netbox_entra_client_secret`, `netbox_entra_tenant_id` | Single-tenant Microsoft Entra ID sign-in. The app registration's redirect URI is `https://<netbox_public_hostname>/oauth/complete/azuread-tenant-oauth2/`. |

Some variables need care:

* `netbox_db_conn_max_age` defaults to `0`. PgCat runs in session mode, so
  a persistent Django connection would hold a server connection for as
  long as it lives.
* gunicorn workers × threads, plus one for the RQ worker, must stay within
  the PgCat `pool_size`. The sandbox uses 3 × 2 + 1 against a pool of 8.
* `netbox_local_requirements` lists extra Python packages (plugins,
  `django-storages`) to install into the virtualenv.
* `netbox_install_uv_snap: false` skips the snap. Then `netbox_uv` must
  point at a uv installed some other way. Molecule does this, because snapd
  does not run in a container.

Users signing in through Entra are created on their first login, with no
permissions. Promote them from the local superuser account.

Example
-------

The sandbox values are in `group_vars/netbox/sandbox.yml`, and the secrets
in `group_vars/netbox/vault.yml`.

```text
ansible-playbook playbooks/netbox.yml
```

Testing
-------

```text
cd roles/netbox
molecule test
```

The scenario runs in a single Ubuntu 24.04 container. `prepare.yml`
installs PostgreSQL and Redis in the container, creates the database, and
downloads uv, standing in for what production gets from psql_client, PgCat,
lib-redis and the snap. `verify.yml` checks that the services are running,
then loads the login page, the built documentation and the API status
endpoint through nginx.

The first converge downloads the release and every Python dependency, so
it takes several minutes.
