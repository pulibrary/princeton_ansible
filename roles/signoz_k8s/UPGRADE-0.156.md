# SigNoz upgrade to v0.156.0 (chart 0.151.0 → 1.0.0 → 1.1.2)

Staging first, production only after the go/no-go in Phase I. Staging is
being rebuilt; it is installed on chart 0.151.0 like production, so the
whole upgrade path is rehearsed on it, and moves to 1.1.2 only through
Phases E and F. Nothing in this
repository upgrades production on its own: production stays pinned to chart
0.151.0 in `group_vars/signoz/production.yml`, and the role refuses to cross
chart 1.0.0 without `-e signoz_chart_major_change_confirmed=true`
(`tasks/chart_guard.yml`).

**Status on 2026-12-23.** Staging is on chart 1.1.2 (Phases E and F done;
the ClickHouse PVC was kept at 450Gi). The ClickHouse filesystem on
k8s-prod4 is 2.0 TiB with 52% used. Production waits only on:

- the JSON log body ratio from a complete UTC day of staging dual ingestion
  (Phase F; about 1.3x from the first hours);
- the production preflight against 1.1.2 ending in GO. Backups are not
  required there (`signoz_preflight_require_backups: false`); the backup and
  restore-check playbooks were proven on staging and stay available.

## Version matrix

| Component | Now (repo pin) | Step 1: chart 1.0.0 | Target: chart 1.1.2 |
| --- | --- | --- | --- |
| SigNoz | v0.151.0 | v0.152.0 | **v0.156.0** |
| SigNoz collector (`signoz/signoz-otel-collector`) | v0.144.16 | v0.144.19 | **v0.166.0** |
| ClickHouse server | 25.12.5 | 25.12.5 | 25.12.5 (unchanged) |
| Altinity ClickHouse operator | 0.21.2 (in the clickhouse subchart) | 0.27.4 (own subchart) | 0.27.4 |
| Coordination | ZooKeeper 3.7.1, 3 members | ZooKeeper 3.7.1 (`zookeeper.enabled: true`, `keeper.enabled: false`) | same |
| Metadata store | SQLite on PVC `signoz-db-signoz-0` | SQLite (unchanged) | SQLite |

Sources: the chart index at `https://charts.signoz.io/index.yaml` (1.1.2 has
appVersion v0.156.0), each chart's `values.yaml`, the charts'
[UPGRADING.md](https://github.com/SigNoz/charts/blob/main/charts/signoz/UPGRADING.md),
<https://signoz.io/docs/operate/migration/upgrade-0-152/> and
<https://signoz.io/docs/operate/migration/upgrade-0-156/>.

- **Collector.** v0.166.0 is the version chart 1.1.2 ships, and the 1.1.2
  step pins it by digest. It is SigNoz's collector build, not upstream
  `otelcol-contrib`. The host collectors from `roles/otel_collector`
  (otelcol-contrib, which send to NodePorts 32317/32318) are a separate
  deployment. This upgrade does not touch them; upgrading them is its own
  change.
- **ClickHouse.** Not upgraded. Both charts use 25.12.5.
- **Keeper.** Not required. Chart 1.x defaults to a new, empty ClickHouse
  Keeper, which would leave every replicated table read-only. The role
  renders `keeper.enabled: false` and `zookeeper.enabled: true`. Moving to
  Keeper later is optional and separate
  (<https://signoz.io/docs/operate/clickhouse/migrate-zookeeper-to-keeper/>).
  After that move, going back to chart 0.151.0 is impossible.
- **Intermediate step.** SigNoz gives v0.152.0 (chart 1.0.0) as the required
  stop before v0.156.0, so staging, and later production, runs 1.0.0 first
  and then 1.1.2. No 0.x chart after 0.151.0 is needed.
- **Version discrepancy.** The request says the deployed chart is ~0.139.0
  with collector v0.144.14. The repository has pinned 0.151.0 since
  2026-12-04 and left the chart unpinned (latest) before that. The README
  records collector v0.144.14 against chart 0.147.0. **Phase A must confirm
  what is actually deployed.** If it is older than 0.151.0, first upgrade
  within 0.x to 0.151.0 (`signoz_chart_version` stays 0.x, so the guard
  allows it) and repeat Phase A.

### What is forward-only

| Change | Reversible? |
| --- | --- |
| ClickHouse schema migrations (Job `signoz-telemetrystore-migrator-<rev>`, `schema_migrations_v2`) | **No.** `helm rollback` does not undo them. The old collector must cope with the new columns, or ClickHouse is restored from backup. |
| SigNoz SQLite migrations (run by the `signoz` pod on start) | **No.** Undoing them means restoring the SQLite backup, which loses any UI changes made since. |
| Operator CRDs 0.21.2 → 0.27.4 | Stay at the new version after a rollback (SigNoz documents this). |
| Data written in the JSON body columns (`body_v2`, `body_promoted`) | Stays on disk until its TTL expires. |
| ZooKeeper → Keeper | Not done here. Once done, no rollback below chart 1.0.0. |

## What the repository change does

- `templates/signoz-values.yaml.j2` renders the 0.x layout or the 1.x layout
  from `signoz_chart_version` (`vars/main.yml: signoz_chart_is_v1`).
  Production values and manifests on 0.151.0 are byte-identical to before.
- 1.x layout:
  - `clickhouse.securityContext` becomes `clickhouse.podSecurityContext`.
  - `clickhouse.zookeeper.*` moves to the top-level `zookeeper.*`, with
    `preAllocSize: 65536` kept.
  - `keeper.enabled: false`.
  - System-log TTLs move from `clickhouse.clickhouseOperator.*.ttl` to the
    same engine text as before under
    `altinity-clickhouse-operator.configs.configdFiles`. Identical text means
    no table is renamed to `_N`.
  - The stock-table TTL file moves from `conf.d` to `config.d`. The
    subchart's schema rejects a map for `confdFiles`, and nothing else in
    `config.d` defines those three tables.
  - `hooks.uninstall.enabled: false` and `helm.sh/resource-policy: keep` on
    the CHI, so `helm uninstall` cannot delete ClickHouse.
  - Image tags from `signoz_*_image_tag`: SigNoz, the collector and
    ZooKeeper with digests; ClickHouse by tag only, because chart 1.x
    copies `clickhouse.image.tag` into the `app.kubernetes.io/version`
    label, which cannot hold `@sha256:...` (the role refuses it).
- `tasks/chart_guard.yml` refuses to cross chart 1.0.0 without confirmation,
  and refuses to go back below it at all.
- `tasks/alerts.yml` lists channels from `GET /api/v2/notification_channels`
  and matches on `displayName`, instead of `/api/v1/channels`, which v0.156.0
  closes. The v2 route exists in v0.151.0 too, so this works before and after
  the upgrade.
- `tasks/preflight.yml` and `playbooks/signoz_preflight.yml` add the
  read-only preflight.

Rendered with `helm template`, 0.151.0 → 1.0.0 → 1.1.2 for staging values
(release `signoz`, namespace `platform`):

- **Unchanged:**
  - the CHI's name, `defaults`, `volumeClaimTemplates` (20Gi, `k8s-fs-nfs`,
    Retain), cluster layout and ZooKeeper nodes;
  - for the `signoz-zookeeper` and `signoz` StatefulSets: `selector`,
    `serviceName`, `volumeClaimTemplates`, `podManagementPolicy` and
    `replicas`;
  - the ZooKeeper PDB and anti-affinity;
  - Service ports and NodePorts;
  - the collector's pipelines, `memory_limiter` and telemetry readers.
- **No** PersistentVolumeClaim, PersistentVolume or StorageClass is rendered.
- **Changes, all expected:**
  - The ClickHouse image string changes (`docker.io/` prefix dropped), so **ClickHouse restarts**, and the role then restarts the
    collector.
  - The ZooKeeper image gets a digest, a rolling restart of one member at a
    time.
  - The chart drops `events.proto` and the `scripts` mount.
  - The chart raises the timeouts of `clickhouselogsexporter` and
    `metadataexporter` from 10s to 45s. `clickhousetraces` stays at the role's
    10s; see the open risks.

The CHI's volume claim template says 20Gi on `k8s-fs-nfs` while the real PVC
is the 450Gi local PV. That mismatch is unchanged and existed under operator
0.21.2. Whether operator 0.27.4 leaves the bound PVC alone is **checked in
Phase F**: the role asserts the PVC spec after Helm, and the operator log must
show no PVC patch errors.

## Compatibility audit

| Item | Found | Action |
| --- | --- | --- |
| `/api/v1/channels` | `tasks/alerts.yml` (and the molecule fake) | **Fixed**: `/api/v2/notification_channels?limit=200`, matched on `displayName`. |
| Other `/api/v1` calls, v3/v4 `query_range`, autocomplete, metric metadata, PromQL endpoints | none in the repo. `/api/v3/rules` and `/api/v2/rules[/{id}]` are not gated in v0.156.0. | none |
| Removed endpoints (quick filters, entry-point ops, logs list/aggregate, funnel analytics, third-party domains, ingestion-key limits, saved views v1) | none in the repo | none |
| SigNoz MCP server | no reference in the repo | Phase A asks whether one runs elsewhere. It needs ≥ 0.15.0. |
| Rules' PromQL | `ruleType: promql_rule` rules evaluate inside SigNoz, not through `/api/v1/query` | Validated with `/api/v2/rules/test` in Phase D/H. |
| Dashboards, raw ClickHouse SQL, dashboard variables, saved views | **none in the repo**; they live only in SigNoz's SQLite | Live audit in Phase D. |
| Notification channel destinations | Names only (`datadog-alerts` in staging, `Datadog Alerts` in production). Email goes through SMTP `lib-ponyexpr-prod.princeton.edu:25`. | Live audit in Phase D: private/loopback/link-local targets and redirects. |
| `signoz.env` keys named `SIGNOZ_SQLSTORE_*` / `POSTGRES_*` (1.x overrides) | none | none |
| Chart value renames (UPGRADING.md 1.0.0) | `clickhouse.zookeeper`, `clickhouse.clickhouseOperator`, `clickhouse.securityContext` | **Fixed** in the 1.x layout. The chart's own validator passes. |

Temporary escape hatches go in `signoz_extra_env` and are **not set**. Use one
only if Phase D finds a dependency that cannot be fixed before the upgrade,
and record why:

```yaml
signoz_extra_env:
  signoz_flagger_config_boolean_enable__legacy__channel__endpoints: true   # /api/v1/channels
  signoz_flagger_config_boolean_enable__legacy__query__endpoints: true     # v3/v4 query_range, /api/v1 PromQL
  signoz_flagger_config_boolean_reject__invalid__clickhousesql: false      # accept invalid ClickHouse SQL
  signoz_alertmanager_signoz_global_http__config_follow__redirects: true
  signoz_alertmanager_signoz_egress_allow__list: "host.example,10.0.0.0/24"
```

## Capacity

The preflight measures, and never assumes:

- **Disk**: free and total space from `system.disks`; size and parts per
  database and table; the largest active part.
- **Disk headroom limit**: used + JSON body growth + one largest part (merge
  reserve) must stay ≤ `signoz_checkmk_clickhouse_disk_warn_percent` (75%),
  with at least `signoz_checkmk_clickhouse_disk_free_crit_gib` (50 GiB) free.
- **JSON body growth**: `daily body bytes × retained days × ratio`.
  - `daily body bytes` is the mean compressed size of `signoz_logs.logs_v2`'s
    `body` column per full daily partition.
  - `ratio` is `(body_v2 + body_promoted) / body` over full days written with
    dual ingestion. **Only staging can measure it**, after Phase F has run a
    full day. Production must be given that ratio
    (`signoz_preflight_json_body_ratio`), or the preflight fails.
- **Collector**: queue size and capacity, `send_failed_*` and
  `enqueue_failed_*` (and whether they rose during a 60 s sample),
  retry/drop log lines, RSS, and CPU cores over the sample.
- **Pods**: CPU and memory now, from metrics-server.

Production on 2026-12-21: 2.0 TiB, 1.1 TiB used. The 75% limit is ~1.5 TiB,
so ~400 GiB is left for the merge reserve plus JSON growth. The preflight
reports the exact surplus or deficit once the ratio is known.

**Not measured by the preflight:** peak memory and CPU over time.
metrics-server gives only current values. Take peaks from SigNoz's own
infrastructure metrics over at least 7 days before (Phase C) and 1 day after
(Phase F) the upgrade, for the `collector` and `clickhouse` containers:
`k8s.container.memory.working_set` max and `k8s.container.cpu.utilization`
p99. Production collector memory is bounded by `memory_limiter` at 12 GiB.
If the staging peak after the upgrade, scaled by production's log volume,
comes within the 3 GiB spike allowance of that limit, raise
`signoz_otel_memory_limiter_limit_mib` and the node's capacity **before**
production.

## Phases

Common helpers, on the primary node (k8s-staging1 or k8s-prod1):

```bash
NS=platform; CH=chi-signoz-clickhouse-cluster-0-0-0
ch() { microk8s kubectl -n $NS exec $CH -c clickhouse -- clickhouse-client -q "$1"; }
API=https://signoz-staging.lib.princeton.edu      # or https://signoz.lib.princeton.edu
# KEY: a SigNoz API key from the vault (vault_signoz_staging_api_key / vault_signoz_api_key);
# read it into the shell without echoing it.
api() { curl -fsS -H "SigNoz-Api-Key: $KEY" "$API$1" "${@:2}"; }
```

### Soak times

How long each environment stays at a step before the next one. The minimum
is a gate; "recommended" is what to plan the calendar around.

| Where | Step | Minimum before moving on | Recommended |
| --- | --- | --- | --- |
| Staging | 0.151.0, before Phase E | Restored backup loaded and the staging preflight ends in `GO` | No fixed wait |
| Staging | 1.0.0, between Phase E and F | Phase G done, Phase H checks 1–5 pass, collector failure counters flat for 2 hours | Overnight |
| Staging | 1.1.2, after Phase F | One **complete UTC day** (00:00–24:00 UTC) of dual ingestion | Two to three complete UTC days |
| Production | 1.0.0, between the two Phase J steps | Phase G done and Phase H checks 1–5 pass | A few hours; same window is fine |
| Production | 1.1.2, Phase K | — | 7 days of daily checks |

The staging ratio only counts days on which every log row has the new body
columns, so the upgrade day itself never counts. Upgrading on a Monday
afternoon (US Eastern) makes Tuesday UTC the first complete day, and the
preflight can be run from Wednesday morning: 36–48 hours after Phase F, not
24. With two or three complete days, compare the per-day ratios: if they
agree, use the highest; if they differ widely, keep staging soaking and find
out why before giving production a number.

### Phase A: repository and live-state inventory

```bash
microk8s helm3 list -n platform -o json                 # chart and app version actually deployed
microk8s helm3 history signoz -n platform               # revisions; note the current one
microk8s helm3 get values signoz -n platform > /root/signoz-values-$(date +%F).yaml
microk8s kubectl -n platform get pods,pvc,svc,jobs,chi,statefulsets,deploy -o wide
microk8s kubectl get pv -o wide; microk8s kubectl get sc
microk8s kubectl -n platform get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .status.containerStatuses[*]}{.image}{" "}{end}{"\n"}{end}'
```

Done when: the deployed chart is known. If it is not 0.151.0, see the version
discrepancy above. Also ask whether any SigNoz MCP server or script outside
this repository calls the SigNoz API, and record it.

### Phase B: backup and restore verification

Both are needed before production is upgraded. Backups go to
`gs://pul-lib-backup/signoz/<env>/<timestamp>/` with the HMAC key of the
`signoz-backup` service account (`vault_signoz_backup_hmac_id`,
`vault_signoz_backup_hmac_secret`), which can write only under `signoz/`.
The bucket deletes objects 90 days after upload and keeps deleted versions
30 more days, so a backup lasts about 120 days. Take one when needed, not on
a schedule: production is about 1.1 TiB per full backup.

1. **Take the backup** (`tasks/backup.yml`):

   ```bash
   ansible-playbook playbooks/signoz_backup.yml -e runtime_env=staging      # first: measures throughput
   ansible-playbook playbooks/signoz_backup.yml -e runtime_env=production   # within 24 h of the go/no-go
   ```

   - ClickHouse: native `BACKUP` of every `signoz_*` database to
     `<timestamp>/clickhouse/`, asynchronous, polled for up to 8 hours. The
     query reaches `clickhouse-client` on stdin, so the key is in no argv;
     the run then checks that `system.backups` does not show the secret.
   - SQLite: `signoz.db` and its WAL are copied out of `signoz-0` in one tar
     stream, checked with `PRAGMA integrity_check`, compacted with
     `VACUUM INTO` into `/root/signoz-backups/signoz-<timestamp>.db` (mode
     0600) and uploaded to `<timestamp>/sqlite/`. Installs the `sqlite3`
     client on the primary node.
   - The `Report` prints the backup location, the three preflight arguments
     and the restore-check command.

2. **Check the restore, on staging** (`tasks/backup_restore_check.yml`),
   with the command the backup run printed:

   ```bash
   ansible-playbook playbooks/signoz_backup_restore_check.yml \
     -e signoz_backup_restore_url=https://storage.googleapis.com/pul-lib-backup/signoz/<env>/<timestamp> \
     -e signoz_backup_restore_sqlite_sha256=<sha256>
   ```

   - Restores `signoz_metadata`, `signoz_analytics` and `signoz_meter` as
     `restore_check_*`, counts their tables and rows, downloads the SQLite
     backup and checks its integrity and sha256, then drops the
     `restore_check_*` databases whatever happened.
   - Refuses to start if a `restore_check_*` database is left over, or if a
     replicated table in those databases has no `{uuid}` in its ZooKeeper
     path (the copy would then share the live table's path).
   - Ends with `Restore verified.`, or fails with the reasons.

3. **Pass the results to the preflight** of the environment the backup came
   from: the three `preflight_args` from step 1 plus
   `-e signoz_preflight_backup_restore_verified=true`.

Done when: the preflight's backup checks pass, or the environment sets
`signoz_preflight_require_backups: false` (production does: losing its
SigNoz data is accepted). Then a failed upgrade is recovered by reinstalling
SigNoz, not by restoring.

### Phase C: capacity baseline

```bash
ansible-playbook playbooks/signoz_preflight.yml -e runtime_env=staging -e signoz_chart_version=1.0.0 \
  -e signoz_image_tag=v0.152.0@sha256:27ed50b3a022f72646675082c65b3011a00df28568488faada71a664651e5387 \
  -e signoz_otel_collector_image_tag=v0.144.19@sha256:0d1fbafa9ee8aecc9fead3d577362d04a771158f3622d0e3fcde792017f5faae
ansible-playbook playbooks/signoz_preflight.yml -e runtime_env=production -e signoz_chart_version=1.1.2 \
  -e signoz_image_tag=v0.156.0@sha256:4bcaf7af38b3c33b315bc88917988f90b2601f8e49ef1ff8e541f5f1ffc73fb9 \
  -e signoz_otel_collector_image_tag=v0.166.0@sha256:304876ba20a1da1f018bc63a0404fc51a4281159585fd1d557ed7de2affffac2 \
  -e signoz_clickhouse_image_tag=25.12.5 \
  -e signoz_zookeeper_image_tag=3.7.1@sha256:fcc4a3288154ccaa3bdb5ae6dc10180c084d29a8a6a26b62ac8e30a8940dc2e6
```

Both are read-only. Staging is checked against its next step (1.0.0);
its own pin stays at 0.151.0 until the rehearsal is done. Keep the `Report` output, and add the 7-day peak CPU and
memory from SigNoz's infrastructure metrics. Production is expected to be
NO-GO here (no ratio yet, no backup).

### Phase D: API, SQL and notification audit (live, read-only)

```bash
api /api/v2/notification_channels?limit=200 | jq '.data.channels[] | {name, displayName, kind}'
api "/api/v2/notification_channels/<id>" | jq '.data.config'      # URLs/hosts: check each target
api /api/v3/rules?limit=200 | jq '.data.rules[] | {id, alert, ruleType}'
api /api/v1/dashboards | jq '[.data[] | {id, title: .data.title}]'
api /api/v2/saved_views | jq '.data | length'
```

For each check, a pass condition and the action if it fails:

- **Channels.**
  - Pass: every name in `signoz_alert_channels` is a `displayName`.
  - Pass: no webhook or other HTTP target resolves to `127.0.0.0/8`, `::1`,
    `10/8`, `172.16/12`, `192.168/16`, `169.254/16` or `fe80::/10` (check with
    `getent ahosts <host>`).
  - Pass: `curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' <url>`
    does not return a 3xx.
  - Fail: point the channel at the final URL or at a public endpoint. If the
    target is genuinely internal, set
    `signoz_alertmanager_signoz_egress_allow__list` to that exact host/CIDR.
- **ClickHouse SQL in dashboards, variables and rules.**
  - Find it: in the JSON from `api /api/v1/dashboards/<id>` (and
    `api /api/v2/rules/<id>`), look for `queryType` `clickhouse_sql` and
    variables of type `QUERY`.
  - Pass: before the upgrade, each such query runs in ClickHouse
    (`ch "EXPLAIN SYNTAX <query with variables substituted>"`).
  - Fail: fix the query in the UI before Phase F. v0.156.0 rejects it, and a
    rejected rule stops notifying.
- **Alert rules.**
  - Run `api /api/v2/rules/test -X POST -H 'Content-Type: application/json' -d @rule.json`
    for every rule's body.
  - Pass: HTTP 200 and no error.
- **Scripts and MCP.**
  - Pass: anything found in Phase A uses only `/api/v5/query_range`,
    `/api/v2/notification_channels` and `/api/v2|v3/rules`, and any MCP
    server is ≥ 0.15.0.

### Phase E: required intermediate upgrade (staging, chart 1.0.0)

```bash
# 1. Pause the watchdog if it is on for this run, and the Checkmk notifications for the window.
signoz-collector-watchdog inhibit --duration 3h --reason "SigNoz chart 1.0.0"   # where installed
# 2. Check mode first: values diff and the guard; Helm itself does not run in check mode.
ansible-playbook playbooks/signoz.yml -e runtime_env=staging --check --diff \
  -e signoz_chart_version=1.0.0 -e signoz_chart_major_change_confirmed=true \
  -e signoz_image_tag=v0.152.0@sha256:27ed50b3a022f72646675082c65b3011a00df28568488faada71a664651e5387 \
  -e signoz_otel_collector_image_tag=v0.144.19@sha256:0d1fbafa9ee8aecc9fead3d577362d04a771158f3622d0e3fcde792017f5faae \
  -e signoz_clickhouse_image_tag=25.12.5 \
  -e signoz_zookeeper_image_tag=3.7.1@sha256:fcc4a3288154ccaa3bdb5ae6dc10180c084d29a8a6a26b62ac8e30a8940dc2e6
# 3. The run itself: same command without --check --diff.
```

Helm runs the pre-upgrade hooks in order: CRD install (operator 0.27.4) and
deletion of the 0.21.2 operator Deployment. Then it applies the release and
the migrator Job. Go to Phase G while it runs.

Done when: Phase G passes, Phase H's ingestion checks (1–5) pass on
v0.152.0, and the collector failure counters stay flat for 2 hours
(overnight recommended; see "Soak times").

### Phase F: v0.156.0 and collector v0.166.0 (staging, chart 1.1.2)

```bash
ansible-playbook playbooks/signoz.yml -e runtime_env=staging --check --diff -e signoz_chart_version=1.1.2 \
  -e signoz_image_tag=v0.156.0@sha256:4bcaf7af38b3c33b315bc88917988f90b2601f8e49ef1ff8e541f5f1ffc73fb9 \
  -e signoz_otel_collector_image_tag=v0.166.0@sha256:304876ba20a1da1f018bc63a0404fc51a4281159585fd1d557ed7de2affffac2 \
  -e signoz_clickhouse_image_tag=25.12.5 \
  -e signoz_zookeeper_image_tag=3.7.1@sha256:fcc4a3288154ccaa3bdb5ae6dc10180c084d29a8a6a26b62ac8e30a8940dc2e6
# The run itself: same command without --check --diff.
```

No confirmation flag is needed: 1.0.0 → 1.1.2 stays within 1.x. Once
staging is on 1.x, a run with the repository pin (0.151.0) is refused by the
chart guard, so pass these pins on every staging run until the rehearsal is
over. Then commit `signoz_chart_version: "1.1.2"` and the four image pins to
`group_vars/signoz/staging.yml`.

Then run dual ingestion for **at least one complete UTC day**, two to
three recommended (see "Soak times": in practice 36–48 hours after Phase F
at the earliest), and rerun the
staging preflight with the same 1.1.2 pins (so it renders the deployed chart):

```bash
ansible-playbook playbooks/signoz_preflight.yml -e runtime_env=staging -e signoz_chart_version=1.1.2 \
  -e signoz_image_tag=v0.156.0@sha256:4bcaf7af38b3c33b315bc88917988f90b2601f8e49ef1ff8e541f5f1ffc73fb9 \
  -e signoz_otel_collector_image_tag=v0.166.0@sha256:304876ba20a1da1f018bc63a0404fc51a4281159585fd1d557ed7de2affffac2 \
  -e signoz_clickhouse_image_tag=25.12.5 \
  -e signoz_zookeeper_image_tag=3.7.1@sha256:fcc4a3288154ccaa3bdb5ae6dc10180c084d29a8a6a26b62ac8e30a8940dc2e6
```

It prints `json_log_body.ratio_measured_here`. That number
goes to production as `signoz_preflight_json_body_ratio`; with several
complete days, use the highest daily ratio.

### Phase G: migration-job monitoring

```bash
microk8s kubectl -n platform get jobs -w
microk8s kubectl -n platform logs -f job/signoz-telemetrystore-migrator-<revision>
microk8s kubectl -n platform logs -f statefulset/signoz | grep -iE 'migrat|error'
ch "SELECT database, table FROM system.tables WHERE name = 'schema_migrations_v2'"
ch "SELECT migration_id, status, count() FROM signoz_logs.schema_migrations_v2 GROUP BY 1, 2 HAVING status != 'finished' OR count() > 1"   # per database
ch "SELECT count() FROM system.distributed_ddl_queue WHERE status != 'Finished'"
ch "SELECT database, table, command, parts_to_do, latest_fail_reason FROM system.mutations WHERE NOT is_done"
microk8s kubectl -n platform get chi -o wide         # STATUS Completed, VERSION 0.27.4
microk8s kubectl -n platform logs deploy/signoz-clickhouse-operator | grep -iE 'pvc|volume|error' | tail -50
```

Success means all of the following:

- one migrator Job per Helm revision, `succeeded=1`;
- every `schema_migrations_v2` row `finished`, with no migration id
  repeated after `FINAL`;
- an empty DDL queue and no unfinished mutations;
- the CHI `Completed` on 0.27.4;
- the PVC unchanged (the role asserts it after Helm);
- no PVC patch errors in the operator log.

### Phase H: functional and failure testing (staging)

Run each check below; it passes when the success condition on the right
holds.

1. **Pods and stores.**
   - Command: `microk8s kubectl -n platform get pods`.
   - Success: every non-Job pod is `Running` and Ready; restarts have not
     grown over 30 min. The staging preflight's ClickHouse, ZooKeeper and
     migration checks pass.
   - ZooKeeper: `zkServer.sh status` on each member gives 1 leader and 2
     followers.
2. **Ingestion resumes.**
   - Command: the README's freshness query, plus
     `ch "SELECT max(timestamp) FROM signoz_traces.signoz_index_v3 WHERE ts_bucket_start >= toUInt64(toUnixTimestamp(now()) - 3600)"`
     and the equivalent on `signoz_metrics.samples_v4` (`max(unix_milli)`).
   - Success: logs, traces and metrics lag < 300 s, and keep advancing.
3. **End-to-end trace (NGINX Plus → Solr → downstream).**
   - Command:
     `TP=00-$(openssl rand -hex 16)-$(openssl rand -hex 8)-01; curl -sS -H "traceparent: $TP" https://<staging app behind NGINX Plus that queries Solr>/<search path>`,
     then
     `ch "SELECT serviceName, name, spanID, parentSpanID FROM signoz_traces.signoz_index_v3 WHERE traceID = '$(cut -d- -f2 <<<$TP)' ORDER BY timestamp"`.
   - Success: spans from the NGINX Plus service, Solr and the downstream
     service, in one trace, with the parent chain intact.
4. **Logs carry the IDs.**
   - Command:
     `ch "SELECT resources_string['service.name'], trace_id, span_id FROM signoz_logs.logs_v2 WHERE trace_id = '<trace id>' AND ts_bucket_start >= toUInt64(toUnixTimestamp(now()) - 3600)"`.
   - Success: NGINX and Solr log rows with a non-empty `trace_id` and
     `span_id` that match spans from step 3.
5. **Dashboards render.**
   - Command: open each dashboard from Phase D. For API checks, use only
     `/api/v5/query_range`.
   - Success: no panel errors; no `400` or `gate_closed` responses in the
     browser network log.
6. **Alert queries validate.**
   - Command: `POST /api/v2/rules/test` for each rule;
     `api /api/v3/rules?limit=200`.
   - Success: 200 for every rule, and none shows an error state.
7. **A disposable alert fires.**
   - Command: create the rule
     `"preflight canary <date>"` (threshold `above 0` on
     `otelcol_process_uptime`, every channel), wait 2 eval windows, then
     delete it.
   - Success: it fires, and every channel receives it.
8. **Each channel delivers.**
   - Command: `POST /api/v2/notification_channels/test` with each channel's
     config.
   - Success: 2xx, the message arrives, and there is no `egress_denied`.
9. **Saved explorer links.**
   - Command: `api /api/v2/saved_views`, then open each one, plus 3
     bookmarked explorer URLs.
   - Success: each loads with its filters.
10. **Supported APIs only.**
    - Command: `microk8s kubectl -n platform logs statefulset/signoz --since=24h | grep -c gate_closed`.
    - Success: 0.
11. **Collector recovery after a backend interruption.**
    - Command: start a generator (`telemetrygen logs --otlp-endpoint k8s-staging1:32317 --otlp-insecure --rate 50 --duration 20m --otlp-attributes 'run_id="int-<date>"'`).
      After 5 min, apply a NetworkPolicy denying egress from the collector
      pods to ClickHouse port 9000 for 5 min, then delete it.
    - Success: queue size rises and then returns to its baseline within
      10 min; `send_failed`/`enqueue_failed` stop rising; the
      `logs_v2 WHERE attributes_string['run_id']='int-<date>'` count equals
      the number sent.
12. **Collector restart loss.**
    - Command: the same generator with `run_id="restart-<date>"`; at minute
      5, `kubectl rollout restart deploy/signoz-otel-collector`.
    - Success: records lost ≤ the acceptance threshold. Proposed threshold:
      ≤ 0.1% of records sent and ≤ 1 queue's worth (the sending queue is in
      memory, so a restart loses what is queued). **Confirm the threshold
      before using it.**
13. **ClickHouse settles.**
    - Command: the staging preflight, 24 h after Phase F.
    - Success: it passes on merges, mutations and parts per partition, and
      disk growth per day matches `daily body × (1 + ratio)` within 20%.
14. **Dual ingestion within capacity.**
    - Command: 1-day peak collector and ClickHouse memory and CPU, compared
      with the Phase C peaks.
    - Success: collector peak RSS < `signoz_otel_memory_limiter_limit_mib`
      − spike; no OOMKilled; ClickHouse memory below its cgroup limit.

### Phase I: production go/no-go

GO only if every one of these holds:

1. Staging passed Phases E–H, including checks 11 and 12 against the
   confirmed loss threshold.
2. `ansible-playbook playbooks/signoz_preflight.yml -e runtime_env=production`
   with the 1.1.2 target (Phase C command), the staging ratio and the backup
   variables ends in `GO`. That one run proves:
   - projected disk ≤ 75% and ≥ 50 GiB free;
   - all pods Ready, with no OOMKilled;
   - ZooKeeper has 1 leader and 2 followers;
   - no read-only replica or expired session;
   - no pending migration, mutation or DDL;
   - no long merges, and parts per partition below half of
     `parts_to_delay_insert`;
   - collector failure counters flat and its queue below 80%;
   - ingestion lag below 300 s;
   - a fresh ClickHouse backup and SQLite backup, with their restore
     verified;
   - the rendered 1.1.2 manifest changes no StatefulSet immutable field and
     no CHI storage, layout or ZooKeeper field, renders no
     PVC/PV/StorageClass, no Keeper, and no pre-delete hook.
3. Projected collector memory, from the staging peak scaled by production log
   volume, fits under the production `memory_limiter` limit (12 GiB) minus
   the spike allowance (3 GiB).
4. A maintenance window is agreed, Checkmk downtime is set, and someone owns
   rollback.

### Phase J: production rollout

Run the same two steps as staging, with the production pins changed in a
reviewed commit: first `signoz_chart_version: "1.0.0"` plus its two image
pins, then `"1.1.2"` plus the four pins from Phase F.

- Inhibit the watchdog first: `signoz-collector-watchdog inhibit --duration 3h --reason "SigNoz 0.156.0"`.
- Run `--check --diff`, then the real run with
  `-e signoz_chart_major_change_confirmed=true` for the 1.0.0 step only.
- Watch Phase G at each step.
- Stop rule: if Phase G does not succeed within 60 minutes of Helm
  returning, follow "Stopping the rollout" below.

### Phase K: observation and cleanup

- For 7 days, watch daily the Checkmk ingestion and disk services, the
  collector alert rules, the production preflight (read-only), and disk
  growth against the estimate.
- Then lift the watchdog inhibit and remove any `signoz_extra_env` escape
  hatch that was added. The legacy flags are temporary upstream: SigNoz
  issues #9079 and #14014.
- Delete the `restore_check_*` databases on staging. Keep backups per the
  retention you choose.
- Plan, separately, the ZooKeeper → Keeper migration and the host
  `otel_collector` upgrade.

## Rollback and recovery

**What Helm can and cannot undo.** `helm rollback` restores Kubernetes
objects. It does **not** undo ClickHouse schema migrations, SQLite
migrations, operator CRDs, or data already written.

- **Last safe rollback point**: Helm revision on chart 0.151.0, **before**
  Phase E's migrator Job finished. After that, rolling back the application
  runs v0.151.0 against a newer schema. SigNoz's migrations add columns and
  tables, so the old version usually still runs, but this is **not
  guaranteed**. Test it on staging after Phase E: roll back, run Phase H
  checks 1–2, and roll forward again.
- **Application rollback (1.x → 0.151.0)**, per SigNoz's upgrade-0-152 guide,
  only while ClickHouse still uses ZooKeeper, which it always does here:

  ```bash
  microk8s kubectl -n platform get chi -l app.kubernetes.io/instance=signoz -o jsonpath='{.items[0].spec.configuration.zookeeper}'   # must list signoz-zookeeper-*
  microk8s helm3 history signoz -n platform
  microk8s kubectl -n platform delete deployment signoz-clickhouse-operator   # the 0.27.4 operator; the CHI and PVCs stay
  microk8s helm3 rollback signoz <0.151.0 revision> -n platform --wait --timeout 1h
  microk8s kubectl -n platform get chi -w
  ```

  The role cannot do this: its guard refuses to go below 1.0.0. After
  rolling back, set the environment's pins back to 0.151.0 in the repository
  before the next playbook run.
- **Collector only**: set `signoz_otel_collector_image_tag` to the previous
  tag/digest and run the playbook. The collector speaks to the migrated
  schema, so the previous 1.x collector (v0.144.19 from chart 1.0.0) is the
  safe fallback. A 0.151.0-era collector against the new schema is
  untested.
- **Configuration**: revert the values commit and run the playbook. Retention
  TTL changes apply forward; deleted rows do not return.
- **Database (ClickHouse data/schema)**: the only way back is `RESTORE` from
  the Phase B backup into the existing ClickHouse:
  1. stop the collector (`kubectl scale deploy/signoz-otel-collector --replicas=0`);
  2. `RESTORE DATABASE <db> FROM S3(...) SETTINGS allow_non_empty_tables=false`
     into freshly dropped databases.

  This loses everything ingested after the backup. Do it only with an
  explicit decision. It is the one step here that deletes data, so it is not
  scripted.
- **SQLite**: scale `statefulset/signoz` to 0, copy the backup over
  `/var/lib/signoz/signoz.db` through a helper pod mounting `signoz-db-signoz-0`,
  then scale back to 1.

**Migration Job unschedulable or failing.**

- Inspect it: `kubectl -n platform describe job signoz-telemetrystore-migrator-<rev>`,
  then look at events and logs.
- Unschedulable: fix the cause (node pressure, missing image). Do not delete
  the PVCs. The Job is re-created by the next `helm upgrade` with the same
  values.
- Failed on a migration: leave ClickHouse as it is. `schema_migrations_v2`
  records the failed id, and the next run resumes. Fix the cause and rerun
  the playbook.
- Do not run the migrator with `force` or "down" options.

**Collector queue grows while SigNoz/ClickHouse is unavailable.**

- `memory_limiter` (12 GiB) refuses new data before the node runs out of
  memory, and senders retry.
- Restore ClickHouse first; then the role, or the watchdog, restarts the
  collector.
- If ClickHouse will be down longer than the senders' retry budget, accept
  the loss rather than raising limits during the incident.
- The NGINX Plus and Solr exporters retry on their side, within their own
  queue sizes.

**Stopping the rollout without deleting PVCs.**

- Interrupt the playbook. Helm `--wait` stops; the release may be
  `pending-upgrade`.
- Never run `helm uninstall`, `kubectl delete pvc` or `kubectl delete chi`.
- If the release is stuck, `microk8s helm3 rollback signoz <last good revision>`
  per the rules above.
- The ClickHouse PV is `Retain` and the CHI carries
  `helm.sh/resource-policy: keep`. The 1.x uninstall hook is disabled.

**Confirming a rollback restored ingestion and alerting**:

- Phase H checks 1, 2 and 6–8 pass;
- the Checkmk "SigNoz log exporter" service is OK;
- `otelcol_exporter_send_failed_log_records` is flat for 15 min.

## Open risks

- **Operator 0.27.4 vs the 20Gi/`k8s-fs-nfs` CHI template over a 450Gi local
  PVC.** The render shows no change, but how the operator reconciles PVCs is
  only proven by Phase F.
- **Collector loss threshold for Phase H check 12.** Proposed (0.1%), not
  agreed.
- **`clickhousetraces` timeout.** The role pins 10s, raised from the old
  chart's 5s. Chart 1.x defaults every other ClickHouse exporter to 45s.
  Decide whether traces should follow; it was not changed here.
- **The `scripts` mount and `events.proto` dropped by chart 1.x.** They are
  unused by this repository. Phase H check 1 confirms nothing else needs
  them.
- **Backup size and time.** About 1.1 TiB for production. Not yet measured.
- **Staging traffic.** The preflight needs fresh logs, traces and metrics.
  Staging can be quiet, so start a generator before running it there.
- **Staging logs may not look like production's.** The ratio is measured on
  whatever staging ingests. If staging gets only its own applications' logs,
  the share of JSON bodies can differ from production's in either direction.
  The per-day ratios show the spread, not whether staging is representative.
  Sending staging a sample of production logs changes production collectors
  and is a separate decision.
- **Staging data size** is not in this repository. The staging preflight
  reports it.
