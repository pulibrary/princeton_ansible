# Runbook: move lib-redis-staging1 to nomad-redis

Move every staging app that uses `lib-redis-staging1.princeton.edu` to the
Nomad-hosted Redis (`redis-standalone-staging` on
`nomad-redis-client-staging1.lib.princeton.edu:6379`).

- Script: `nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb` (Ruby, stdlib only; dry
  run unless `--execute`)
- Job: `nomad/redis-standalone/deploy/staging.hcl`
- The switch: `staging_central_redis_host` in `group_vars/all/vars.yml`

## What moves

| App | Inventory group(s) | Redis db | Env vars | Sidekiq service |
|---|---|---|---|---|
| bibdata | `bibdata_staging` | 6 | `BIBDATA_REDIS_URL`, `BIBDATA_REDIS_DB` | `bibdata-workers` (Sidekiq Pro, super_fetch, reliable_push) |
| dpul | `dpul_staging` | 5 | `POMEGRANATE_REDIS_URL`, `POMEGRANATE_REDIS_DB` | `sidekiq-workers` (Sidekiq Pro, super_fetch, reliable_push) |
| orangelight staging | `orangelight_staging` | 7 | `OL_REDIS_HOST`, `OL_REDIS_DB` | `sidekiq` |
| orangelight dedupe | `orangelight_dedupe` | 9 | `OL_REDIS_HOST`, `OL_REDIS_DB` | `sidekiq` |
| pulfalight | `pulfalight_staging` | 4 | `PULFALIGHT_REDIS_URL`, `PULFALIGHT_REDIS_DB` | `pulfalight-workers` |

None use streams. bibdata and dpul (Sidekiq Pro) also hold SUBSCRIBE connections;
they carry nothing durable and reconnect on restart. All use Sidekiq (blocking fetch), which
reads its Redis URL once at boot, so every app is restarted. Queued and retrying
jobs are ordinary keys and move with the data. Orangelight also stores
MiniProfiler results in the same db.

## How it works

1. A day ahead, nomad-redis becomes a replica of staging1 (`sync`). Apps keep
   using staging1.
2. At cutover, the script pauses writes on staging1 (`CLIENT PAUSE ... WRITE`;
   reads continue), waits for the replica's offset to match, checks DBSIZE,
   promotes nomad-redis (`REPLICAOF NO ONE`), and makes staging1 a replica of
   nomad-redis (reverse replication), then unpauses. In tests the pause was
   about 15 ms.
3. The apps are redeployed with `staging_central_redis_host` pointing at
   nomad-redis.

**Expected impact.** Writes pause for milliseconds at the switch. Between the
switch and each app's restart (one playbook run, a few minutes), that app still
talks to staging1. Reads work and stay current, because staging1 replicates
nomad-redis. Writes fail with `READONLY`. With workers quieted first, that only
affects web requests that enqueue jobs. bibdata and dpul use Sidekiq Pro
`reliable_push!`, which buffers those enqueues and retries them. Data written to
staging1 can't be lost, because staging1 refuses writes.

Seconds of downtime for *every* app is not realistic, because the apps only
reread Redis settings when they restart. The script's part of the cutover takes
milliseconds; the per-app window is however long its redeploy takes.

## Roles

- **Operator** runs the script from a laptop with the repo and devbox.
- **Deployer** runs the Ansible playbooks and the Sidekiq commands.
- **Watcher** watches app health, Sidekiq, and logs, and calls rollback.

One person can do all three on staging, but do the steps in order.

Every script command below runs from the repo root through this shell function
(works in zsh and bash; a plain `M="..."` variable does not split into words in
zsh):

```sh
mig() { devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb --log redis-migration.log "$@"; }
```

A laptop on VPN can't reach either Redis directly. Staging1 allows only Libnet
and LibNetPvt, and nomad-redis only LibNetPvt. Tunnel through an app host that
reaches both (bibdata-staging1 is on LibNetPvt), and give the real addresses for
replication, because the servers replicate directly, not through the tunnel:

```sh
ssh -N -L 16379:lib-redis-staging1.princeton.edu:6379 \
       -L 16380:nomad-redis-client-staging1.lib.princeton.edu:6379 \
       pulsys@bibdata-staging1.lib.princeton.edu &
mig() { devbox run -- ruby nomad/redis-standalone/scripts/migrate_redis_staging1_to_nomad.rb \
  --log redis-migration.log \
  --source 127.0.0.1:16379 --source-replica-addr lib-redis-staging1.princeton.edu:6379 \
  --target 127.0.0.1:16380 --target-replica-addr nomad-redis-client-staging1.lib.princeton.edu:6379 "$@"; }
```

Keep the tunnel open from `sync` through `verify`. The `redis-cli -h ...`
checks below have to run from an app host too, for example through
`ansible bibdata_staging[0] -m ansible.builtin.command -a 'redis-cli ...'`.

Neither server has a password today. If one gets one, export
`SOURCE_REDIS_PASSWORD` / `TARGET_REDIS_PASSWORD` (for example from
`ansible-vault view` or `lpass show`) and never pass it as a flag.

## T-1 day

1. **Open 6379 to pulfalight.** The Nomad clients' `DOCKER-USER` rules only
   let 172.20.80.0/22 (LibNetPvt) and the load balancers reach container
   ports. `pulfalight-staging1` (128.112.200.110) and `pulfalight-staging2`
   (128.112.200.242) are on public Libnet; every other app host and staging1
   (172.20.80.187) is on LibNetPvt.
   `host_vars/nomad-redis-client-staging1.lib.princeton.edu.yml` sets
   `nomad_docker_extra_allow` to allow 128.112.200.0/21 to port 6379 on that
   one client only. Apply it to that host alone. It is a member of the
   production Nomad cluster (staging pool), but `--limit` keeps the run on this
   VM:

   ```sh
   ansible-playbook playbooks/nomad.yml -e runtime_env=production \
     --limit nomad-redis-client-staging1.lib.princeton.edu --check --diff
   ```

   This runs the whole `firewall`, `bind9` and `pul_nomad` play, but only on
   that VM (no task is tagged for just the Docker rules). The `after.rules`
   change should be the two added lines; read anything else in the diff before
   you go on. Then run it again without `--check`.
2. Deploy the job with `nopass` and `maxmemory`:
   `ansible-playbook playbooks/nomad_redis_standalone.yml`. Check it:

   ```sh
   redis-cli -h nomad-redis-client-staging1.lib.princeton.edu ping
   redis-cli -h nomad-redis-client-staging1.lib.princeton.edu config get maxmemory*
   ```

3. Check every app host can reach it (redis-tools is installed on all of them):

   ```sh
   for g in bibdata_staging dpul_staging orangelight_staging orangelight_dedupe pulfalight_staging; do
     ansible "$g" -i inventory/all_projects -m ansible.builtin.command \
       -a 'redis-cli -h nomad-redis-client-staging1.lib.princeton.edu ping'
   done
   ```

   Every host must answer `PONG`.
4. Run `mig preflight`. It must end with `preflight passed`. Read the client list
   it prints for staging1: every IP should belong to one of the apps above.
   Anything else is an unknown client that this runbook doesn't cover. Find it
   before going further.
5. Start replication and leave it running: `mig sync`, read the dry-run plan,
   then `mig sync --execute`. It waits for the link and then runs `verify`.
6. Merge (do not deploy) the branch up to and including the
   `staging_central_redis_host` refactor. The flip commit stays out until the
   cutover.
7. Tell the app teams the staging window.

## T-1 hour

1. `mig verify` must pass. If the Nomad task restarted since T-1 day, verify
   reports both servers as masters. Run `mig sync --execute --force` to start
   again; the target holds only replicated data at this point, so `--force` is
   safe.
2. Note the baseline: error rates for each app in SigNoz, Sidekiq Busy/Enqueued/
   Retries in each app's `/sidekiq`, and `redis-cli -h
   lib-redis-staging1.princeton.edu info stats | grep instantaneous_ops`.
3. Make sure no one is deploying the five apps during the window.
4. `mig cutover` (dry run) shows the exact steps. It must say `replication link up`.

## Cutover

| # | Who | Step |
|---|---|---|
| 1 | Deployer | Quiet all workers so they finish running jobs and start no new ones (see below). Wait until Busy is 0 in each `/sidekiq`, or 5 minutes. |
| 2 | Operator | `mig cutover --execute`. It must log `target is now the master`, `reverse replication ... is up` and `verify passed`. The pause cap is `--pause-ms 30000`; the real pause is logged in ms. |
| 3 | Deployer | Deploy the flip commit to all apps at once (see below). Each playbook rewrites the env and restarts Passenger. |
| 4 | Deployer | Restart the workers so they come back un-quieted on nomad-redis (see below). |
| 5 | Watcher | Run the checks under Validation. |

If step 2 fails before `target is now the master`, the script unpauses staging1
and changes nothing else. Restart the quieted workers and stop there.

**Quiet workers** (Sidekiq 8: `TSTP` stops fetching new jobs):

```sh
ansible bibdata_staging -i inventory/all_projects -b -m ansible.builtin.shell -a 'systemctl is-active -q bibdata-workers && systemctl kill -s TSTP bibdata-workers || true'
ansible dpul_staging -i inventory/all_projects -b -m ansible.builtin.shell -a 'systemctl is-active -q sidekiq-workers && systemctl kill -s TSTP sidekiq-workers || true'
ansible orangelight_staging:orangelight_dedupe -i inventory/all_projects -b -m ansible.builtin.shell -a 'systemctl is-active -q sidekiq && systemctl kill -s TSTP sidekiq || true'
ansible pulfalight_staging -i inventory/all_projects -b -m ansible.builtin.shell -a 'systemctl is-active -q pulfalight-workers && systemctl kill -s TSTP pulfalight-workers || true'
```

**Deploy the flip**, one terminal each, in parallel:

```sh
git switch <branch-with-flip-commit>
ansible-playbook playbooks/bibdata.yml
ansible-playbook playbooks/dpul.yml
ansible-playbook playbooks/orangelight.yml
ansible-playbook playbooks/orangelight.yml -e runtime_env=dedupe
ansible-playbook playbooks/pulfalight.yml
```

**Restart workers**: run the same `ansible` lines as for quieting, with
`systemctl restart <service>` in place of `systemctl kill -s TSTP <service>`.

## Validation

Within 15 minutes of the cutover:

- `mig verify` passes (it now checks nomad-redis -> staging1 replication).
- Each app's env points at nomad-redis:
  `ansible <group> -i inventory/all_projects -b -m ansible.builtin.shell -a 'grep -h REDIS /home/deploy/app_configs/*'`
  (the `ruby_app` role writes the env there).
- App health checks pass and the home pages load. Error rates are back to the
  baseline in SigNoz. Look for `READONLY`, `NOAUTH`, `OOM command not allowed`
  and connection errors.
- `/sidekiq` in each app shows Processes > 0 and Busy moving. Enqueued drains.
  Queue depth straight from Redis:
  `redis-cli -h nomad-redis-client-staging1.lib.princeton.edu -n 6 llen queue:default`
  (use each app's db and queue names).
- **No app traffic is left on staging1.** Apart from nomad-redis's replication
  link, the client list must be empty:

  ```sh
  redis-cli -h lib-redis-staging1.princeton.edu client list | grep -v 'flags=M'
  redis-cli -h lib-redis-staging1.princeton.edu info stats | grep -E 'instantaneous_ops|rejected'
  ```

  `redis-cli -h lib-redis-staging1.princeton.edu monitor` (stop with Ctrl-C after
  about 30 s) should show only the replication stream from nomad-redis, with no
  commands from app IPs. `mig preflight` prints the same client breakdown with
  reverse DNS.
- `redis-cli -h nomad-redis-client-staging1.lib.princeton.edu info memory` shows
  `used_memory` well under `maxmemory` (1.5 GB).

## Rollback

**Roll back if** any of these happen within the first day:

- An app can't connect to nomad-redis, or errors stay above the baseline for 10 minutes.
- nomad-redis logs `OOM command not allowed`, or its Nomad allocation restarts repeatedly.
- `mig verify` fails and the cause is not understood.

**Lossless rollback** (staging1 still replicates nomad-redis):

1. Deployer: quiet the workers (as above).
2. Operator: `mig rollback`, then `mig rollback --execute`. It is the same switch in
   the other direction: pause writes on nomad-redis, wait for staging1 to catch
   up, promote staging1, make nomad-redis replicate it, and unpause.
3. Deployer: `git revert` the flip commit (or switch to a branch without it),
   re-run the same playbooks, and restart the workers.
4. Watcher: run the validation checks with the hosts swapped.

You are back in the T-1 hour state and can try again later with `mig cutover --execute`.

**Rollback that loses data.** If reverse replication is down, staging1 is
missing whatever was written to nomad-redis after the cutover: new jobs, job
state, sessions. Reverse replication can be down because staging1 restarted
(its replica role isn't in `redis.conf`), because the cutover ran with
`--no-reverse` or `--mode copy`, or because the link broke. The script refuses
unless you add `--accept-data-loss`. Before running it, consider copying the
missing data back with `mig sync --mode copy --source <nomad> --target <staging1>`
while the apps are quiet.

## Fallback: copy mode

Use this only if replication can't work (for example, nomad-redis can't open a
connection to staging1). `mig sync --mode copy --execute` bulk-copies every db
with DUMP/RESTORE REPLACE, keeping TTLs. At cutover, `mig cutover --mode copy
--execute --pause-ms 60000` pauses writes on staging1, copies everything again,
deletes keys that exist only on nomad-redis, compares DBSIZE, and then sets up
reverse replication. The pause lasts as long as the copy, which was tens of ms
for about 300 keys in testing. Run `mig sync --mode copy --execute` first to time
it, and set `--pause-ms` well above that.

## Decommission lib-redis-staging1

Do this once staging1 has had no app clients for **14 days**:

1. Each day, check that `redis-cli -h lib-redis-staging1.princeton.edu client list
   | grep -v 'flags=M'` is empty and `info stats` shows no new
   `total_connections_received` except your own.
2. Stop the reverse replication and keep a final copy:

   ```sh
   redis-cli -h lib-redis-staging1.princeton.edu replicaof no one
   redis-cli -h lib-redis-staging1.princeton.edu bgsave
   # copy /var/lib/redis/dump.rdb off the host and keep it for 30 days
   ```

3. Stop and disable the service: `sudo systemctl disable --now redis-server`.
4. In this repo, remove `lib-redis-staging1.princeton.edu` from
   `inventory/all_projects/redis.ini` and delete its table from
   `roles/redis/README.md`. Check `group_vars/redis/staging.yml` and the
   `redis_staging` group for anything that only existed for this host.
5. After another 14 days, delete the VM and its DNS record.
6. Follow-up: add `*_REDIS_PASSWORD` support to the four apps and turn the
   password back on in the Nomad job (see `nomad/redis-standalone/README.md`).
