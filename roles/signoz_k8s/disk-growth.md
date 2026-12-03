# ClickHouse disk growth on k8s-prod4

## Read-only triage

On the worker, read the existing Checkmk samples. Running the local check itself updates its history.

```sh
ssh pulsys@k8s-prod4.lib.princeton.edu 'df -T -B1 /var/lib/clickhouse
lsblk -bo NAME,SIZE,TYPE,MOUNTPOINT
awk "NR==1{t=\$1; f=\$2} END{if(\$1>t) print (f-\$2)*86400/(\$1-t)/1073741824, \"GiB/day net growth\"}" /var/lib/check_mk_agent/signoz_clickhouse_disk.history
sudo -n timeout 60 ionice -c3 nice -n19 du -x -B1 -d1 /var/lib/clickhouse/pv-signoz'
```

On k8s-prod1, use the primary's kubectl. Compare snapshots at the same UTC time on successive days. File and part sizes change while the queries run.

```sh
ch() {
  sudo -n microk8s kubectl -n platform exec chi-signoz-clickhouse-cluster-0-0-0 -c clickhouse -- \
    clickhouse-client --readonly 1 --max_threads 2 --max_execution_time 18 --max_memory_usage 360000000 -q "$1"
}
ch "SELECT name,path,total_space,free_space,unreserved_space FROM system.disks"
ch "SELECT database,table,active,count(),sum(rows),round(sum(bytes_on_disk)/1073741824,3) GiB
    FROM system.parts GROUP BY ALL ORDER BY GiB DESC"
ch "SELECT database,table,partition,count(),sum(rows),formatReadableSize(sum(bytes_on_disk)),
           min(delete_ttl_info_min),max(delete_ttl_info_max)
    FROM system.parts WHERE active GROUP BY ALL ORDER BY database,table,partition"
ch "SELECT database,table,count(),sum(bytes_on_disk) FROM system.detached_parts GROUP BY ALL"
ch "SELECT database,table,parts_to_do,latest_fail_time FROM system.mutations WHERE NOT is_done"
ch "SELECT database,table,merge_type,elapsed,progress,total_size_bytes_compressed FROM system.merges"
ch "SELECT database,name,extract(engine_full,' TTL (.*?)(?: SETTINGS|$)') ttl,total_bytes
    FROM system.tables WHERE engine LIKE '%MergeTree' ORDER BY database,name"
ch "SELECT max(event_time) FROM system.zookeeper_log"
ch "SELECT distinct partition FROM system.parts WHERE active AND database='signoz_logs' AND table='logs_v2'"
ch "SELECT database,round(sumIf(bytes_on_disk,delete_ttl_info_max>0 AND delete_ttl_info_max<now())/1073741824,2) fully_expired_GiB,
           round(sumIf(bytes_on_disk,delete_ttl_info_max=0)/1073741824,2) missing_expiry_GiB
    FROM system.parts WHERE active GROUP BY database"
ch "SELECT metric_name,JSONExtractString(labels,'service.name') svc,round(sum(sum)) records
    FROM signoz_meter.samples_agg_1d WHERE endsWith(metric_name,'.count')
    AND toDate(toDateTime(intDiv(unix_milli,1000)))=yesterday()
    GROUP BY ALL ORDER BY metric_name,records DESC LIMIT 10 BY metric_name"
```

## Production baseline, December 2, 2026 at 23:47 UTC

XFS on /dev/sdb1 reported 949.8 GiB total, 868.3 GiB used and 81.4 GiB free (92%). The worker's sole top-level directory was pv-signoz, about 848 GiB, almost entirely in store. Other directories collectively used under 1 MiB during the walk. One transient merge directory disappeared during traversal. All 158 store UUID directories resolved from a data or metadata link. Filesystem usage includes allocation outside the table counters. Treat the difference between df and du as unattributed.

The Checkmk free-space history fell from 96,055,885,824 to 87,590,252,544 bytes in 86,378 seconds. That is 7.9 GiB/day net, about 4 days to the existing 50 GiB critical free-space threshold and 10 days to full at that rate. A single day includes merges and expirations. Check the slope every shift while utilization exceeds the existing 85% critical threshold. The script and recent history were present on the worker. Notification delivery needs confirmation in Checkmk.

| Rank | Active data | GiB | December 1 UTC daily partitions, GiB | Largest tables, GiB |
| --- | --- | ---: | ---: | --- |
| 1 | Traces | 314.1 | 29.22 | signoz_index_v3 274.93, trace_summary 37.14 |
| 2 | Metrics | 248.9 | 11.76 | samples_v4 73.20, time_series_v4 50.03, 6-hour, daily and weekly series 36.34, 32.94 and 24.79 |
| 3 | Application logs | 198.2 | 19.24 | logs_v2 197.37 |
| 4 | Shared SigNoz metadata | 49.5 | 0.24 | attributes_metadata 49.46 |
| 5 | ClickHouse diagnostics | 24.1 | 3.61 | trace_log 7.00, query_log 4.64, processors_profile_log 4.36, part_log 2.52 |

Daily partition sizes describe compressed on-disk cohorts, including indexes and derived tables. Weekly and monthly partitions fall outside this daily breakdown. Net filesystem growth also includes retiring cohorts. November 29, November 30 and December 1 trace partitions grew from 26.03 to 28.37 to 29.22 GiB per day. December 1 alone added a retained 24.85 GiB trace index partition and a 19.15 GiB application log partition. December 1 metric partitions included 3.33 GiB raw samples and 2.73 GiB hourly series. The shared metadata cohorts varied from 10.61 GiB on November 29 to 0.24 GiB on December 1.

Inactive parts totaled 4.0 GiB across the databases. Detached parts totaled 2.94 GiB across 10,057 entries (8,409 without a reason label and 1,648 ignored). Those are logical part sizes. Never budget them as guaranteed recoverable space. Two regular log merges were running. There were zero unfinished mutations and no measurable fully expired active parts at the snapshot. About 0.67 GiB of system parts lacked recorded expiry.

### Retention and deployment

- SigNoz's SQLite ttl_setting records showed successful 15-day metrics and traces settings on November 25. The preceding trace setting was seven days. The primary and derived trace and metric tables had 1,296,000-second TTLs. Top-level trace operations use one month. Shared attributes metadata uses 30 days. Log TTLs use the per-row retention field. Its default and all active log partitions showed 15 days, with zero cold-storage days. SQLite had no log entries in ttl_setting. The repository delegates application retention to SigNoz.
- About 64.3 GiB of metric parts were in partitions preceding November 18. In samples_v4, November 2–23 still carried 30-day expiry, November 24–25 mixed expiries, and November 26 onward 15-day expiry. These older cohorts will roll off at their recorded deadlines. This is one reason a 15-day schema still occupies nearly a month of storage.
- Deployed chart 0.151.0 revision 34 matched /etc/signoz/values.yaml. The parsed values also matched a fresh production render from the checkout with the JWT redacted on both sides. The pod had the retention fragment in conf.d and the late-sorting ZooKeeper removal in config.d. Its preprocessed config contained no zookeeper_log element. The final row was December 1 at 01:23:55 UTC. The remaining 1.59 GiB had a seven-day TTL.
- All populated managed diagnostic tables inspected used seven days. The quiet crash_log and blob_storage_log retained 30-day definitions, consistent with the role's deferred migration. Eight renamed _0 tables existed with no active parts. The chart's three-day text and query-metric policies remained in place. A second migration or shorter diagnostic TTL would have little bearing on this incident.

### Ingestion and attribution

| Signal on December 1 | Metered records | Leading services |
| --- | ---: | --- |
| Spans | 239.70 million | PostgreSQL 96.85M, nginxplus-lb 38.00M, Traefik 26.26M, Figgy 23.54M |
| Metric datapoints | 1.036 billion | nginxplus-lb 499.82M, GitLab 241.24M, Traefik 102.99M |
| Application log records | 70.19 million | nginxplus-lb 30.21M, Traefik 17.89M, Solr 9.73M, DPUL 5.00M |

The meter reported 293.97 GB of span payload and 129.79 GB of log payload (decimal, before ClickHouse compression). The metric size counter returned zero. Day partitions contained 249.8M indexed spans, 68.5M log rows and 1.091B raw samples. Meter processing time, event time and collector-generated series can give different totals.

Four one-minute samples at 02:05, 08:05, 14:05 and 20:05 UTC on December 1 contained 94.1% access and 5.9% error records within nginxplus-lb, and 96.9% request and 3.0% GC records within Solr. Applying these shares to the daily meter gives approximately 28.4M NGINX access, 1.8M NGINX error, 9.4M Solr request and 0.3M Solr GC records/day. These estimates are sensitive to bursts. One December 2 minute contained over 43,000 PostgreSQL spans named SELECT orm_resources. Distinct trace/span pairs were close to span counts for the leading services in a one-minute sample. Sampling did not establish a duplicate collection or multiline incident.

The NGINX host collector receives Beyla over OTLP, separate status and host metrics every 30 seconds, and access/error logs from separate files. Its service-routed exporter has one logical destination per batch, ten queue consumers, capacity 5,000 and retries up to 300 seconds. Batches target 512 records with a 1,024 maximum and a 30-second timeout. GitLab also scrapes six local targets at 30-second intervals. PostgreSQL exports OTLP traces and collects database metrics and JSON logs. The debug exporter there writes locally. The central collector batches at 50,000 or one second, derives span metrics, drops signals over 360 hours old, and has 10-second log/trace and 45-second metric exporter timeouts. Its metering exporter disables its queue. The most recent 30-minute collector log check found zero matching queue-full, deadline or drop messages (up to 5,000 lines). These observations support targeting sustained volume before changing retry policy.

## Capacity decision and rollout

1. **Storage expansion verified December 3 at 17:17 UTC.** The worker saw a 1,100 GiB disk at /dev/sdb. Its /dev/sdb1 XFS filesystem reported 1,099.8 GiB total, 890.3 GiB used and 209.4 GiB available (81%). Use Checkmk history entirely after the resize for the next growth forecast. A window spanning the capacity increase understates the rate of consumption.
2. **Canary the source change after approval.** A 1-in-128 sample of December 1 nginxplus-lb metric fingerprints found 63,018 distinct bucket series across the four OBI HTTP body-size histograms (about 8.1M extrapolated). Histograms multiply across routes, addresses, statuses and bucket boundaries. A search of 15 saved SigNoz dashboards and nine alert-rule records found no explicit body-size metric reference. Confirm external consumers before approval. The filter costs zero immediate recovery. Its steady-state byte savings depend on compression, series churn and the other services. A bounded attempt to attribute raw samples hit the scan limit. Keep the existing filesystem alert in force.
3. Identify the standby using the load-balancer playbook's VIP check. Run check mode on one named host from the repository's normal Vault-enabled environment. During triage adc-prod2 had no service VIP and ran otelcol-contrib 0.164.0. Recheck immediately before rollout. The explicit limit is essential because skipping `always` also skips the playbook's limit guard and chat notifications.

   ```sh
   ansible-playbook playbooks/nginxplus.yml -e runtime_env=production \
     --limit adc-prod2.princeton.edu --tags otel_config --skip-tags always --check --diff
   ```

   Review the whole rendered config diff. Require only the intended processor and pipeline insertion. After approval, use the same host and tag, remove `--check --diff --skip-tags always` to retain the playbook's normal limit guard and notifications. Only the config template and its collector restart handler need change. Expect a short otelcol-contrib interruption on that ADC. The in-memory queue and file tail can lose telemetry during restart. Confirm collector health with `systemctl is-active otelcol-contrib` and inspect `journalctl -u otelcol-contrib --since "-10 min"`. Repeat the check and approved rollout separately on the other host. Validate on a host carrying traffic before counting savings.
4. In SigNoz, compare new samples of the following two metrics on that host across the rollout. Select service.name=nginxplus-lb and the ADC's host.name, metric `http.server.request.body.size.count` and control `http.server.request.duration.count`. Expect the body-size series to stop and latency, HTTP status metrics, traces and logs to keep arriving. Compare daily metered volume and the trace, metric and log partitions above after 24 and 48 hours. Existing body-size series remain queryable until expiry. Revert the processor and its pipeline reference in production vars to restore future samples, then repeat the same host-by-host config rollout. The skipped interval cannot be backfilled by the collector.
5. If the post-expansion forecast again approaches the 50 GiB floor, request a **separate retention decision** from the tracing owner. A candidate is moving only SigNoz trace retention from 15 to 10 days via the supported SigNoz retention control. The November 18–22 trace cohorts occupied about 110.7 GiB at measurement. That estimates eventual exposure for five days, with zero guaranteed immediate recovery. Recompute against the actual change date. Review whether the installed UI schedules rewrites before applying. A rewrite could add sustained I/O and temporary space pressure. Defer it if space for merges is uncertain. No planned outage. Increasing the window later only protects future data. Restoring expired history requires backups. Expansion preserves the existing diagnostic horizon and is preferable while service requirements are unconfirmed.

### Compare the canary and active ADC

Use completed UTC days for the before/after comparison. The service meter includes all of the host's metrics. Compare the counts with request traffic and the two individual series above.

```sh
ch "SELECT toDate(toDateTime(intDiv(unix_milli,1000))) day,
           JSONExtractString(labels,'host.name') host,metric_name,round(sum(sum)) records
    FROM signoz_meter.samples_agg_1d
    WHERE day BETWEEN today()-3 AND yesterday()
      AND endsWith(metric_name,'.count') AND JSONExtractString(labels,'service.name')='nginxplus-lb'
    GROUP BY ALL ORDER BY day,host,metric_name"
ch "SELECT extract(partition,'[0-9]{4}-[0-9]{2}-[0-9]{2}') day,database,
           round(sum(bytes_on_disk)/1073741824,2) GiB
    FROM system.parts WHERE active AND day BETWEEN toString(today()-3) AND toString(yesterday())
    GROUP BY ALL ORDER BY day,GiB DESC"
```
