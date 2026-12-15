#!/usr/bin/env bash
# Local end-to-end test: role-rendered pgcat.toml + the pinned PgCat image +
# a throwaway PostgreSQL 15 (the staging upstream's major version).
# Needs docker (or podman as docker) and the repo's .venv.
#   roles/pgcat/tests/integration.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HCL="$ROOT/nomad/pgcat/deploy/staging.hcl"
IMAGE="$(sed -nE 's/^ *image *= *"(ghcr.io\/postgresml\/pgcat[^"]+)".*/\1/p' "$HCL")"
PG_IMAGE="docker.io/library/postgres:15"
NET="pgcat-it"
WORK="$(mktemp -d)"
PASS=0; FAIL=0

cleanup() {
  docker rm -f pgcat-it-pgcat pgcat-it-postgres >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

ok()   { echo "ok   - $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL - $1"; FAIL=$((FAIL+1)); }
# psql through PgCat, from a client container on the same network.
pq() { docker run --rm --network "$NET" -e PGPASSWORD="$1" -e PGCONNECT_TIMEOUT=5 "$PG_IMAGE" \
         psql "host=pgcat-it-pgcat port=6432 user=$2 dbname=$3 sslmode=prefer" -XAtq -v ON_ERROR_STOP=1 -c "$4"; }

echo "# image: $IMAGE"
cd "$ROOT"
ANSIBLE_ROLES_PATH="$ROOT/roles" "$ROOT/.venv/bin/ansible-playbook" -i localhost, \
  roles/pgcat/tests/render.yml -e "pgcat_render_dest=$WORK/pgcat.toml" >"$WORK/render.log" 2>&1 \
  && ok "role renders and checks pgcat.toml" || { cat "$WORK/render.log"; bad "role render"; exit 1; }

docker network create "$NET" >/dev/null
docker run -d --name pgcat-it-postgres --network "$NET" \
  -e POSTGRES_PASSWORD=pg-admin-password \
  -e POSTGRES_INITDB_ARGS="--auth-host=scram-sha-256" "$PG_IMAGE" >/dev/null
for _ in $(seq 60); do docker exec pgcat-it-postgres pg_isready -q -U postgres && break; sleep 1; done
sleep 2
docker exec pgcat-it-postgres psql -U postgres -XAtqc \
  "CREATE ROLE pgcat_smoke LOGIN PASSWORD 'smoke-password'" >/dev/null

# Same invocation as the Nomad task: non-root user, config in /secrets.
docker run -d --name pgcat-it-pgcat --network "$NET" --user 999:999 \
  -v "$WORK/pgcat.toml:/secrets/pgcat.toml:ro" "$IMAGE" pgcat /secrets/pgcat.toml >/dev/null
for _ in $(seq 30); do
  docker run --rm --network "$NET" "$PG_IMAGE" pg_isready -q -h pgcat-it-pgcat -p 6432 -U probe -d probe && break
  sleep 1
done
docker inspect -f '{{.State.Running}}' pgcat-it-pgcat | grep -q true \
  && ok "pgcat starts as uid 999 with the rendered config" \
  || { docker logs pgcat-it-pgcat; bad "pgcat start"; exit 1; }

[ "$(pq smoke-password pgcat_smoke pgcat_smoke 'SELECT 1')" = 1 ] \
  && ok "SELECT 1 through pgcat (SCRAM to server, md5 to client)" || bad "SELECT 1"

[ "$(pq smoke-password pgcat_smoke pgcat_smoke 'SELECT current_user, current_database()')" = "pgcat_smoke|postgres" ] \
  && ok "pool pgcat_smoke maps to upstream database postgres" || bad "pool mapping"

# Session mode: session state survives across statements, as on a direct connection.
out="$(docker run --rm --network "$NET" -e PGPASSWORD=smoke-password "$PG_IMAGE" \
  psql "host=pgcat-it-pgcat port=6432 user=pgcat_smoke dbname=pgcat_smoke" -XAtq \
  -c "SET application_name = 'pgcat-it'" -c "SHOW application_name" \
  -c "PREPARE p AS SELECT 41 + 1" -c "EXECUTE p")"
[ "$out" = "$(printf 'pgcat-it\n42')" ] && ok "session mode keeps SET and prepared statements" || bad "session semantics: $out"

pq wrong-password pgcat_smoke pgcat_smoke 'SELECT 1' >/dev/null 2>&1 \
  && bad "wrong password accepted" || ok "wrong password rejected"
pq smoke-password pgcat_smoke nosuchpool 'SELECT 1' >/dev/null 2>&1 \
  && bad "unknown pool accepted" || ok "unknown pool rejected"

pq integration-admin-password pgcat_admin pgcat 'SHOW POOLS' | grep -q '^pgcat_smoke|pgcat_smoke|session' \
  && ok "admin console SHOW POOLS lists pgcat_smoke in session mode" || bad "admin SHOW POOLS"

docker exec pgcat-it-pgcat pg_isready -q -h 127.0.0.1 -p 6432 -U probe -d probe \
  && ok "pg_isready inside the image reports pgcat up" || bad "pg_isready"

docker run --rm --network "$NET" curlimages/curl:8.11.1 -fsS http://pgcat-it-pgcat:9930/metrics 2>/dev/null | grep -q '^pgcat_' \
  && ok "prometheus /metrics answers (Nomad http check)" || bad "/metrics"

docker kill --signal SIGINT pgcat-it-pgcat >/dev/null
for _ in $(seq 30); do docker inspect -f '{{.State.Running}}' pgcat-it-pgcat | grep -q false && break; sleep 1; done
docker inspect -f '{{.State.Running}}' pgcat-it-pgcat | grep -q false \
  && ok "SIGINT (Nomad kill_signal) shuts down within kill_timeout" || bad "SIGINT shutdown"
docker logs pgcat-it-pgcat 2>&1 | grep -q 'smoke-password\|integration-admin-password' \
  && bad "passwords appear in pgcat logs" || ok "no passwords in pgcat logs"

echo "# $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
