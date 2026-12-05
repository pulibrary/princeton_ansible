#!/usr/bin/env python3
"""Check a rendered pgcat.toml read from stdin.

Mirrors the checks PgCat v1.2.0 runs at startup (src/config.rs validate())
plus the conservative policy this repository applies: one primary per shard,
no replicas, no query parsing or read/write splitting.

Only structural problems are printed. Values are never echoed, because the
file holds passwords. Exit status 0 means the config passed.
"""

import sys
import tomllib

POOL_MODES = {"session", "transaction"}
ADMIN_DATABASES = {"pgcat", "pgbouncer"}


def check(config):
    errors = []
    general = config.get("general")
    if not isinstance(general, dict):
        return ["[general] section is missing"]

    for key in ("host", "port", "admin_username", "admin_password"):
        if key not in general:
            errors.append(f"general.{key} is missing")
    if general.get("admin_password") in ("", "admin", "admin_pass"):
        errors.append("general.admin_password is empty or a PgCat default")
    if "verify_config" in general:
        errors.append("general.verify_config is not read by PgCat v1.2.0; use validate_config")
    if general.get("tls_certificate") and not general.get("tls_private_key"):
        errors.append("general.tls_certificate is set without tls_private_key")
    shutdown = general.get("shutdown_timeout", 60000)
    if not isinstance(shutdown, int) or shutdown >= 30000:
        errors.append("general.shutdown_timeout must be below the 30s Nomad kill timeout")

    pools = config.get("pools")
    if not isinstance(pools, dict) or not pools:
        errors.append("no [pools] are defined")
        return errors

    for name, pool in pools.items():
        where = f"pools.{name}"
        if name in ADMIN_DATABASES:
            errors.append(f"{where}: name collides with PgCat's admin database")
        if pool.get("pool_mode") not in POOL_MODES:
            errors.append(f"{where}.pool_mode must be session or transaction")
        if pool.get("default_role") not in ("any", "primary", "replica"):
            errors.append(f"{where}.default_role must be any, primary or replica")
        if pool.get("query_parser_read_write_splitting") and not pool.get("query_parser_enabled"):
            errors.append(f"{where}: read/write splitting needs query_parser_enabled")
        if pool.get("plugins") and not pool.get("query_parser_enabled"):
            errors.append(f"{where}: plugins need query_parser_enabled")
        # Repository policy: no parsing/splitting until replicas are proven.
        if pool.get("query_parser_enabled") or pool.get("query_parser_read_write_splitting"):
            errors.append(f"{where}: query parsing/splitting is not enabled in this repository")
        if pool.get("default_role") != "primary":
            errors.append(f"{where}.default_role must be primary (no replicas configured)")

        users = pool.get("users")
        if not isinstance(users, dict) or not users:
            errors.append(f"{where}: no users")
            users = {}
        seen = set()
        for idx, user in users.items():
            uwhere = f"{where}.users.{idx}"
            if not idx.isdigit():
                errors.append(f"{uwhere}: user keys must be numbers")
            username = user.get("username")
            if not username:
                errors.append(f"{uwhere}.username is missing")
            elif username in seen:
                errors.append(f"{uwhere}: duplicate username in pool")
            seen.add(username)
            if not user.get("password"):
                errors.append(f"{uwhere}.password is missing")
            if ("server_username" in user) != ("server_password" in user):
                errors.append(f"{uwhere}: server_username and server_password go together")
            size = user.get("pool_size")
            if not isinstance(size, int) or size < 1:
                errors.append(f"{uwhere}.pool_size must be a positive integer")
            min_size = user.get("min_pool_size", 0)
            if isinstance(size, int) and isinstance(min_size, int) and min_size > size:
                errors.append(f"{uwhere}.min_pool_size is larger than pool_size")

        shards = pool.get("shards")
        if not isinstance(shards, dict) or list(shards) != ["0"]:
            errors.append(f"{where}: exactly one shard, numbered 0, is expected")
            shards = shards if isinstance(shards, dict) else {}
        for idx, shard in shards.items():
            swhere = f"{where}.shards.{idx}"
            if not shard.get("database"):
                errors.append(f"{swhere}.database is missing")
            servers = shard.get("servers") or []
            if not servers:
                errors.append(f"{swhere}: no servers")
            roles = []
            for server in servers:
                if (
                    not isinstance(server, list)
                    or len(server) != 3
                    or not isinstance(server[0], str)
                    or not isinstance(server[1], int)
                ):
                    errors.append(f"{swhere}: servers entries must be [host, port, role]")
                    continue
                roles.append(server[2])
            if len({tuple(s) for s in servers if isinstance(s, list)}) != len(servers):
                errors.append(f"{swhere}: duplicate servers")
            if roles.count("primary") != 1:
                errors.append(f"{swhere}: exactly one primary is expected")
            if "replica" in roles:
                errors.append(f"{swhere}: replicas are not configured in this repository")
    return errors


def main():
    try:
        config = tomllib.loads(sys.stdin.read())
    except tomllib.TOMLDecodeError as err:
        # The decoder message carries a line/column, not file content.
        print(f"pgcat.toml is not valid TOML: {err}", file=sys.stderr)
        return 1
    errors = check(config)
    for error in errors:
        print(error, file=sys.stderr)
    if not errors:
        print(f"pgcat.toml OK: {len(config['pools'])} pool(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
