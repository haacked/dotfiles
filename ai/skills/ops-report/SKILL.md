---
name: ops-report
description: Generate a 24-hour operational health report for a PostHog service listed in references/services.md by running its Prometheus queries through Grafana and its log queries through PostHog Logs. Produces a formatted markdown report with key metrics, anomalies, and recommendations.
model: sonnet
metadata:
  execution-tier: balanced
color: green
context: fork
agent: ops-reporter
allowed-tools: Bash, Read, Grep, Glob, Write, Edit, mcp__grafana__query_prometheus, mcp__grafana__query_prometheus_histogram, mcp__grafana__list_datasources, mcp__grafana__generate_deeplink, mcp__grafana-eu__query_prometheus, mcp__grafana-eu__query_prometheus_histogram, mcp__grafana-eu__list_datasources, mcp__grafana-eu__generate_deeplink
argument-hint: "[service] [--window day|week|month] [--region us|eu|both]"
---

# Ops Report

Generate a 24-hour operational health report for a PostHog service by running the Prometheus/VictoriaMetrics queries and PostHog Logs queries that `references/services.md` lists for it. The report reads no queries from Grafana dashboards. It uses dashboards only for links.

## Arguments (parsed from user input)

- **service** (optional): The service to report on, as a `## <service>` heading in `references/services.md` (default: `feature-flags-rust`). The other registered service is `flag-definitions`.
- **--window** (optional): Lookback window: `day` (24h), `week` (7d), or `month` (30d). Default: `day`
- **--region** (optional): Grafana region to query: `us`, `eu`, or `both` (default: `both`)

Example invocations:

- `/ops-report` - daily report for feature-flags-rust (both regions, the default)
- `/ops-report feature-flags-rust --window week` - weekly report for both regions
- `/ops-report flag-definitions --region eu` - daily flag-definitions report from EU only
- `/ops-report --region us` - US-only report

## MCP Server Mapping

| Region | MCP Server | Public Hostname |
| ------ | ---------- | --------------- |
| us | `mcp__grafana__*` | `grafana.prod-us.posthog.dev` |
| eu | `mcp__grafana-eu__*` | `grafana.prod-eu.posthog.dev` |

**Regional parallelism:** wherever a step says "for each active region", fire the region-specific MCP calls in parallel. Query examples in this skill show the US form only; for EU, use the `mcp__grafana-eu__*` equivalent with the EU datasource UID. Tag every metric, anomaly, and dashboard link with its region (`[US]` / `[EU]`) throughout.

**Logs are US only.** Step 8 reads logs through `posthog-cli`, which reaches one US PostHog project. Never run a log query for EU, and never tag a US log result `[EU]`. When EU is an active region, the report says that EU logs are not available, in the Warning and Error Logs section and in the Data Sources section.

## Your Task

Follow these steps in order.

### Step 1: Parse Arguments and Validate

Extract from user input:

- `service` - kebab-case service name, default "feature-flags-rust"
- `window` - one of `day`, `week`, `month`. Default "day"
- `region` - one of `us`, `eu`, `both`. Default "both"

Determine which MCP servers to use:

- `region=us` → `mcp__grafana__*` only
- `region=eu` → `mcp__grafana-eu__*` only
- `region=both` → both `mcp__grafana__*` and `mcp__grafana-eu__*` in parallel

Map the window to query parameters:

| Window | Hours | PromQL Step |
| ------ | ----- | ----------- |
| day | 24 | 300s (5min) |
| week | 168 | 1800s (30min) |
| month | 720 | 7200s (2h) |

Step 8 sets the log query range around each anomaly from the window.

Compute absolute UTC timestamps for the report window. All Prometheus and log queries must use these absolute timestamps; never use relative expressions like `now-24h`. Absolute timestamps ensure that spike times read from Prometheus responses correspond exactly to the report window, so log follow-up queries target the correct time.

For a `day` report generated on date D, the window is:

```text
window_start = {D - 1 day}T00:00:00Z   (e.g. 2026-03-17T00:00:00Z)
window_end   = {D}T00:00:00Z            (e.g. 2026-03-18T00:00:00Z)
```

For `week` and `month`, anchor the window end to `{D}T00:00:00Z` and subtract accordingly:

```text
week:  window_start = {D - 7 days}T00:00:00Z  (e.g. 2026-03-11T00:00:00Z)
month: window_start = {D - 30 days}T00:00:00Z (e.g. 2026-02-16T00:00:00Z)
```

Record these values:

- `{window_start}` and `{window_end}`: absolute RFC3339 timestamps for all query `start`/`end` parameters
- `{window_hours}`: 24, 168, or 720, for use in PromQL range selectors like `[{window_hours}h]`

State the computed `{window_start}`, `{window_end}`, and `{window_hours}` values before proceeding to Step 2.

Record the current session JSONL line count for token tracking:

```bash
claude-session-tokens --line-count
```

Store the output plus one as `{token_baseline_line}` (i.e., `line_count + 1`) so that `--sum-from` starts after the last pre-existing line.

### Step 2: Load the Service Entry

Read `references/services.md` and find the `## {service}` heading that matches the service exactly. If there is none, tell the user and stop. Name the registered services and say that the service needs an entry there. Do not search Grafana for dashboards: a slug such as `flag-definitions` matches no dashboard title, and the report reads its queries from the entry.

Record the entry's fields and use them in every later step. Later steps write the entry's Envoy cluster as `{envoy_cluster}`, its logs service as `{log_service}`, its log message key as `{log_message_key}`, and its worker keyword as `{service_keyword}`.

### Step 3: Discover Datasources

For each active region, discover the Prometheus datasources:

```text
mcp__grafana__list_datasources(type="prometheus")
```

For each region, use the datasource named "VictoriaMetrics" (or the default Prometheus datasource). Record each region's Prometheus UID. Do not hardcode UIDs; discover them here.

If discovery fails in every active region, because the Grafana tools are missing or every call errors, tell the user why and stop without writing a report. A DNS error such as `no such host` usually means Tailscale is down.

### Step 4: Collect the Key Queries

The entry's key queries section holds the queries for Step 5. They cover these categories:

1. **Request rate** - throughput over time
2. **Success/error rate** - 2xx/3xx vs 5xx responses
3. **Latency** - P50, P95, P99 percentiles
4. **Resource usage** - CPU, memory relative to requests/limits
5. **Pod/scaling** - HPA replica count, pod restarts
6. **DB/cache performance** - pool utilization, cache hit rates, connection times
7. **Evaluation errors** - service-specific error counters

When the entry has no query for a category, list that category as not covered in the report's Data Sources section.

### Step 5: Query Metrics

Run PromQL range queries against each active region's Prometheus datasource, storing results separately per region so they can be compared in the report:

- Use the absolute `{window_start}` and `{window_end}` timestamps computed in Step 1 as the query `startTime`/`endTime` parameters, never `now-{hours}h` or `now`
- Step size: use the value from the window mapping (300s for day, 1800s for week, 7200s for month)

**Note:** The ban on relative expressions applies to the query's `startTime`/`endTime` parameters. PromQL duration expressions *inside* the query (range selectors like `[5m]`, `[{window_hours}h]`, and subquery windows) remain as durations. These are lookback windows within PromQL, not the time range of the query itself.

**Important:** Replace any `$__rate_interval` or `$__interval` template variables with appropriate values. For `day` use `5m`/`1m`, for `week` use `30m`/`5m`, for `month` use `2h`/`30m`.

### Step 5b: Service-Specific Capacity Checks

Read `references/capacity-checks.md` and run the sections that the service's entry in `references/services.md` lists, for each active region.

When a check produces an anomaly, record its predicate in the shape Step 6 defines below, so Step 6b can re-evaluate it.

### Step 6: Analyze Results

An empty result from an error, failure, or miss counter means the counter did not increase in the window: report 0. A counter series does not exist until its first increment, so a healthy region returns no series for 5xx, cache misses, or rebuild failures. Write such queries with `or vector(0)`. That 0 holds only when the liveness series for the counter's metric source in `references/services.md` is non-empty. The Envoy liveness series vouches for Envoy 5xx counts and the Envoy success rate, and the application series vouches for application counters. When a source's liveness series is empty, report every metric from that source as NO DATA, even one whose query returned 0 or 1 through `or vector(...)`. Read a liveness series from the Step 5 results when Step 5 already ran it.

For each metric time series, compute:

- **Current value** (most recent data point)
- **Min/max over the window**
- **Mean over the window**
- **Notable spikes or dips** (values more than 2x the mean, or sudden step changes)

**All timestamps reported must come directly from Prometheus data point values, never from log entries, correlated signals, or inference.** A log message at time T is not evidence that a metric spike occurred at time T. For each detected spike, record its peak as `{spike_peak_utc}` (the exact timestamp from the Prometheus data point) for use in Step 8.

#### Error Spike Count

After querying the 5xx error count time series, compute a spike count:

1. Count the number of data points where 5xx errors exceeded the warning threshold (thresholds apply per data point regardless of step size)
2. Classify each spike by severity:
   - **Warning**: 50–299 errors per data point
   - **Critical**: ≥ 300 errors per data point
3. Record the timestamps of the worst spikes for investigation in Step 8
4. For each run of consecutive Critical data points, record how many points the run spans and its wall-clock duration. The Assessment Criteria read that number to separate Degraded from Unhealthy, and a lone Critical point is a run of 1.

Use the same spike count assessment labels as the Latency Spike Count table below.

#### Latency Spike Count

After querying the P99 latency time series, compute a spike count:

1. Compute the **median** of all P99 data points in the window
2. Set the spike threshold to **max(2 × median, 200ms)**
3. Count the number of sampling intervals where P99 exceeded the threshold
4. Classify each spike by severity:
   - **Minor**: threshold < P99 ≤ 300ms
   - **Warning**: 300ms < P99 ≤ 600ms
   - **Critical**: P99 > 600ms
5. Record the timestamps of the worst spikes for investigation in Step 8

Use these labels for the spike count assessment:

| Window | None | Occasional | Elevated | Frequent |
| ------ | ---- | ---------- | -------- | -------- |
| day | 0 | 1–3 | 4–10 | >10 |
| week | 0 | 1–10 | 11–30 | >30 |
| month | 0 | 1–30 | 31–90 | >90 |

Cross-correlate anomalies:

- Do error spikes correlate with latency spikes?
- Do latency spikes correlate with DB pool saturation?
- Do latency spikes cluster at specific times of day (e.g., peak traffic hours)?
- Do latency spikes correlate with DB pool utilization spikes?
- Do scaling events correlate with traffic surges?
- Is the HPA spending >20% of the window at max replicas? Does headroom correlate with latency?
- Are there any container restarts?
- Are any teams approaching resource or feature limits (e.g., max flag count)?
- Do task duration increases correlate with queue depth growth?
- Are batch refresh failures correlated with worker OOM kills?
- Do `sync_feature_flag_last_called` success rate drops correlate with worker log errors?
- Do billing aggregator flush errors or stale-flush alarms correlate with Redis latency or `flag_request_redis_error` spikes? Does pending queue growth precede `unflushed_requests_total{cause="cap_drop"}`?
- Has this anomaly happened before? Step 6b runs the recurrence check, and a repeat is investigated as a pattern rather than a fresh event.

For each anomaly, attempt to investigate the cause by querying additional metrics, checking for correlated events, and noting what you ruled out. The goal is to hand the reader a partially-investigated issue with clear next steps, not just a raw signal.

#### Record Each Anomaly's Predicate

When you flag an anomaly, record the exact test that flagged it. Step 6b re-evaluates that test over a longer lookback, and reconstructing it later from prose is how a recurrence count goes wrong:

- **Expression:** the PromQL that produced the series, keeping its `by (...)` labels.
- **Direction:** `>` when rising is the failure, `<` when falling is.
- **Threshold:** an absolute number. Resolve a mean-relative or median-relative rule to the number it produced in this window and carry that number, not the rule. A P99 threshold of `max(2 × median, 200)` against a 90ms median is 200; record 200. Recomputing the rule over 14 days would measure against a different median and silently change what counts as an occurrence.

Some anomalies have no such test. Record these as having no predicate: sudden step changes, any trend judged from the shape of a series over the window however it was computed (a `deriv` slope, pending queue depth growth), rules that fire on drift in either direction such as the records-in / entries-flushed ratio, window-wide ratios such as HPA time at max replicas, and log patterns with no counter behind them. Step 6b reports those as not checkable rather than guessing at a query.

### Step 6b: Recurrence Check

For each anomaly the report is going to flag, whether Step 6 found it or the Step 5b capacity checks did, work out whether the same thing has happened recently. A burst that clears itself reads as benign in isolation and is a standing production problem on its sixth appearance, so every flagged anomaly carries a recurrence line into the report. A log pattern that Step 8 later promotes to an action item runs this same check at that point: use its counter's predicate if one backs it, and record it as not checkable otherwise.

Re-run the anomaly's own predicate over a long lookback, bucketed as below:

- **Lookback:** `{recurrence_hours}` = `max(336, 2 × {window_hours})`, ending at `{window_end}`. Record it in days as `{recurrence_window}`: 14 for a day or week report, 60 for a month report. Anchoring to `{window_end}` rather than `now` keeps the lookback aligned with the period the report covers, and doubling it for long windows stops it from sitting inside that period, where it could not see a prior occurrence at all.
- **Bucket:** `{bucket}` = `max(1h, {step})`, so 1h for a day or week report and 2h for a month report. Substitute it for the `1h` in the aggregation below, for the `:1h` in the count query, and for the `minus 1h` in the timestamp rule. The worked examples below are a day report, where `{bucket}` is 1h. A bucket shorter than the report's own data point cannot hold one, so a month report bucketed hourly would miss the spike that triggered the check.
- **Step:** `{bucket}`. Never query the lookback at a finer resolution than the report's own step size.
- **Aggregation:** counters use `increase(metric[{bucket}])`; gauges use `max_over_time(metric[{bucket}])`, or `min_over_time` when falling is the failure. A latency percentile is a computed `histogram_quantile` rather than a stored metric, so it needs a subquery around the Expression recorded in Step 6: `max_over_time(({quantile_expr})[{bucket}:{resolution}])`, where `{resolution}` is the rate interval Step 5 substituted for this window, 5m for day, 30m for week, 1h for month. A resolution coarser than that rate interval leaves gaps between evaluation points, so a spike falling in one is invisible here even though Step 6 flagged it. Wrapping the quantile expression in `max_over_time(...[{bucket}])` alone is a parse error.
- **Predicate:** append the direction and threshold recorded for this anomaly in Step 6 or Step 5b. Do not scale the threshold up for the bucket: a bucket total is an upper bound on any data point inside it, so a bucket below the threshold cannot hide a qualifying spike. The reverse does not hold, so treat a bucket above the threshold as evidence of an occurrence rather than proof of one.
- **Breakdown:** keep the anomaly's `by (...)` labels when their values outlive a deploy: `pool`, `region`, `cause`, `task_name`, `error_type`. Drop `pod` and `instance`, since a `by (pod)` breakdown over a 14-day lookback returns one row per pod ever scheduled, over 800 of them on feature-flags. A label value that is the same in every occurrence (one connection pool, one shard) points at the cause, and one that varies rules it out. A bare total hides both.

Example, for a database acquire-timeout anomaly thresholded at 10 per hour:

```promql
sum by (pool) (increase(flags_acquire_timeout_total[1h])) > 10
```

Dedup on (expression, threshold, region) before firing, since Step 6 often flags several anomalies backed by one metric. Then run the checks in two batched rounds, so a predicate that matches most hours cannot flood the context with a 336-sample series:

1. **Count first.** One instant query per deduped predicate, evaluated at `{window_end}`, all in a single message:

   ```promql
   count_over_time((count(sum by (pool) (increase(flags_acquire_timeout_total[1h])) > 10))[{recurrence_hours}h:1h])
   ```

   The bare comparison is what makes this cheap: it drops the hours that do not match. Do not "fix" it to `> bool 10`, which yields 0 or 1 for every hour and counts all of them. The `count(...)` wrapper is what makes the result a count of buckets: it collapses the label sets, and over a bucket where nothing matched it emits no sample at all. Without it the query returns one row per label set, and their sum counts label-buckets, which on a wide breakdown runs into the thousands.

2. **Then fetch detail.** The count round returns one number per predicate: the distinct buckets in which any label set matched. At 24 or fewer, run the range query above over the lookback at `{bucket}` step, again batching every anomaly and region into one message. That range query keeps its `by (...)` labels, which is where the per-label detail the report quotes comes from. Above 24, the predicate is describing the service's normal state rather than the exception: skip the range query and report it as not checkable, giving the count as "N buckets above threshold in the last {recurrence_window} days". That is a count of buckets, not of occurrences, so never phrase it as an occurrence number.

Reading the results:

- `increase()` and `max_over_time()` over `[{bucket}]` report at the right edge of the range, so report the sample timestamp minus `{bucket}` (on a day report, a sample at 18:00 is the hour beginning 17:00).
- Consecutive above-threshold buckets are one occurrence, not two, because a burst that straddles the boundary lands in both samples.
- Count occurrences in ascending time order, including the current one.

Record one `{recurrence_line}` per anomaly, in one of three forms:

```text
First occurrence in {recurrence_window} days.
{N}th occurrence in {recurrence_window} days: {timestamps} UTC. {What the occurrences share.}
Recurrence not checkable: {reason}.
```

Filled in, the middle form reads: `6th occurrence in 14 days: Aug 17 17:00, Aug 19 20:00, Aug 20 19:00, Aug 25 09:00, Aug 26 01:00, Aug 27 14:00 UTC. Each burst hit exactly one connection pool, never two.`

That line comes from seven above-threshold samples, at Aug 17 18:00, Aug 19 21:00, Aug 20 20:00, Aug 25 10:00, Aug 26 02:00, Aug 26 03:00, and Aug 27 15:00. Each drops back an hour, and the consecutive pair on Aug 26 collapses to the single occurrence at 01:00.

Use the third form for an anomaly Step 6 recorded as having no predicate, and for one whose count round came back above 24. Never assert a first occurrence you did not measure, because a false first occurrence hides the very thing this step exists to surface. Write ordinals correctly: 2nd and 3rd, not 2th.

Recurrence does not change the Healthy / Degraded / Unhealthy assessment. It does change how a repeat is written up: on a third or later occurrence, the action item's next steps name a fix or an owner rather than "monitor for recurrence", which is what the earlier reports already said.

Do not take the count from prior reports under `~/dev/haacked/notes/PostHog/raw/ops-reports/{YYYY-MM-DD}/`. They are prose, they depend on whether an earlier report ran and noticed, and reading a fortnight of them costs more than every recurrence query combined.

### Step 7: Generate Dashboard Links

For each dashboard UID in the entry's Dashboards field, generate deep links with the time range for each active region. Dashboard links use relative time ranges (`now-{window_hours}h`) so they open correctly in the browser. This is the only place relative expressions are used:

```text
mcp__grafana__generate_deeplink(
  resourceType="dashboard",
  dashboardUid="{uid}",
  timeRange={"from": "now-{window_hours}h", "to": "now"}
)
```

### Step 8: Investigate Anomalies via PostHog Logs

When anomalies are detected in Step 6 (e.g., 5xx error spikes, latency spikes), query the access logs and application logs to investigate root causes before writing the report. This transforms "check the logs" from a next step into an already-completed investigation.

Logs come from the PostHog Logs product, queried with SQL over its `logs` table. Run every query through `scripts/logs-sql.sh`, which reads the SQL from a quoted heredoc so its quotes and backslashes reach the server unchanged:

```bash
scripts/logs-sql.sh <<'SQL'
SELECT …
FROM logs
WHERE …
SQL
```

The skill uses SQL rather than the `query-logs`, `logs-count`, and `logs-attribute-values-list` tools. `logs-attribute-values-list` ignores its `filterGroup`, so it cannot count messages by severity. The `logs-count` and `query-logs` filters on contour logs exceed the server's read limit.

Run independent log queries in one message: the logs check, the application scan, and the worker scan together, and every 5xx slice and application spike query for every spike and prior occurrence together.

Follow these rules in every log query. Each one prevents a wrong number that the server would return without an error:

- **Time bounds in UTC.** Write bounds as `toDateTime('{rfc3339}', 'UTC')`. The project's time zone is US Pacific, so a bare string such as `'2026-03-17 00:00:00'` reads as Pacific time and shifts the window by 8 hours. Format a log time for the report with `formatDateTime(..., '{log_time_format}', 'UTC')`, because a bare `timestamp` also renders in Pacific time. `{log_time_format}` is `%H:%i` for a `day` report and `%m-%d %H:%i` for a `week` or `month` report, so a time in a multi-day window carries its date.
- **US only.** Run log queries only when US is an active region. See the region note above. When US is not an active region, the Errors, Warnings, and Worker Task Logs sections each say that no logs were read because the report covers EU only. They never say that nothing was logged.
- **About 30 days of retention.** A window that starts more than about 30 days ago returns no logs for its oldest part. The logs check below returns the earliest and latest log times it found, and the report states the covered range when the logs cover only part of the window.
- **Sizes that fit.** The `contour` service logs hundreds of millions of lines an hour. A contour query fits in a 15-minute slice and exceeds the server's byte limit at 30 minutes during US peak traffic. Split a longer contour range into 15-minute slices, and run the slices in one message. Application queries fit in a single query over a 30-day window. The worker scan reads each line's `body`, so it fits over 14 days but exceeds the byte limit over 30 days. Split a `month` worker scan into 7-day slices.

#### Check that logs exist

Before reporting zero errors, count every log line for the service and for the worker in the window:

```sql
SELECT service_name,
       count() AS n,
       formatDateTime(min(timestamp), '%Y-%m-%d %H:%i', 'UTC') AS earliest_utc,
       formatDateTime(max(timestamp), '%Y-%m-%d %H:%i', 'UTC') AS latest_utc
FROM logs
WHERE service_name IN ('{log_service}', 'posthog-worker-django')
  AND timestamp >= toDateTime('{window_start}', 'UTC')
  AND timestamp < toDateTime('{window_end}', 'UTC')
GROUP BY service_name
```

A service with no row has no logs in the window. That means the CLI reads the wrong project, the CLI is logged out, or ingestion stopped. Report every log finding that depends on that service as NO DATA, and name the likely cause in the Data Sources section. When the CLI itself fails, report the error text the same way. In either case, do not write that the service logged no errors.

When `earliest_utc` is more than an hour after `{window_start}`, or `latest_utc` is more than an hour before `{window_end}`, the logs cover only part of the window. State the covered range in the Warning and Error Logs section and the Data Sources section, and phrase every zero-count claim as covering only that range.

#### Choose the spike window

**Use `{spike_peak_utc}` from Step 6 (the actual Prometheus data point timestamp) to place the log query window.** Never substitute a time from a log message or a guess. The goal is to look at logs *at the moment the metric spike occurred*, not at the moment of a correlated (but possibly unrelated) log entry. Set `{spike_start}` and `{spike_end}` from the report window:

- `day`: `{spike_peak_utc}` − 15 min to `{spike_peak_utc}` + 15 min, as two 15-minute slices.
- `week`: `{spike_peak_utc}` − 30 min to `{spike_peak_utc}`, as two slices. A week report's `increase(...[30m])` sample at `{spike_peak_utc}` counts the requests in those 30 minutes.
- `month`: `{spike_peak_utc}` − 2 h to `{spike_peak_utc}`, as eight slices, for the same reason with the `[2h]` range.

Each contour slice runs from `{slice_start}` to `{slice_end}`, consecutive 15-minute RFC3339 UTC bounds that together cover `{spike_start}` to `{spike_end}`.

**When Step 6b found a prior occurrence, query the most recent one too.** Run the same log queries a second time over that occurrence's bucket, from the bucket start that Step 6b reported to one `{bucket}` later: four contour slices for a 1h bucket and eight for a 2h bucket. Step 6b's timestamps are bucket-granular, so there is no `{spike_peak_utc}` to centre on and the full bucket is the correct window; this is the one exception to the peak-anchored rule above. Compare the two signatures: the same `response_code_details`, the same `x_forwarded_host`, and the same application error across both occurrences turns a correlation into a pattern, and a difference narrows what the occurrences actually share. Report what matched and what did not. Run these extra queries only for anomalies whose recurrence count is above 1. An occurrence more than about 30 days old has no logs left: say so instead of comparing.

#### Query 5xx errors

The Contour/Envoy access logs have `service_name = 'contour'`. Filter them on the `upstream_cluster` resource attribute, `{envoy_cluster}`. The `response_code` is a log attribute that holds a string, so match it with `LIKE '5%'`. For each error spike, run one query per slice:

```sql
SELECT attributes['response_code'] AS code,
       attributes['response_code_details'] AS details,
       count() AS n,
       topK(3)(attributes['x_forwarded_host']) AS top_forwarded_hosts
FROM logs
WHERE service_name = 'contour'
  AND resource_attributes['upstream_cluster'] = '{envoy_cluster}'
  AND attributes['response_code'] LIKE '5%'
  AND timestamp >= toDateTime('{slice_start}', 'UTC')
  AND timestamp < toDateTime('{slice_end}', 'UTC')
GROUP BY code, details
ORDER BY n DESC
```

Sum the slices. When any slice fails, the sum is a lower bound: report it as "at least N", and name the failed slice. When every slice succeeds and the sum is 0, run the same query once over the first slice without the `response_code` filter. A count of 0 there means the log side is missing data: report the 5xx logs as NO DATA, never as zero 5xx. A count above 0 means the access logs recorded no 5xx sent to clients. Prometheus counts upstream attempts, so Envoy may have retried the failed attempts and the retries succeeded. Report it that way.

Use `details` to classify errors:

- `upstream_reset_before_response_started{connection_termination}` - Pod scaling / connection drops
- `via_upstream` - Application-level error (check the app logs)
- `response_timeout` - Upstream took too long

`top_forwarded_hosts` lists the most frequent `x_forwarded_host` values for each row. A host that recurs across rows and slices points to a single customer proxy.

#### Group log messages

The application and worker queries group messages with this expression, written `{message_pattern}` in the queries below:

```sql
substring(replaceRegexpAll(attributes['{log_message_key}'], '''[^'']*''|\\b[0-9a-f-]{8,}\\b|\\b\\d+\\b', '<v>'), 1, 200)
```

The `replaceRegexpAll` call replaces quoted values, hex IDs, and numbers with `<v>`. Without it, a message that embeds a token, team ID, or distinct ID splits into thousands of rows, and the top rows stop being the top patterns. The `substring` call keeps the first 200 characters, because some worker errors carry stack traces of 20KB.

#### Query application logs

Check whether the application itself logged errors during the spike:

```sql
SELECT {message_pattern} AS pattern,
       count() AS n,
       formatDateTime(min(timestamp), '{log_time_format}', 'UTC') AS first_seen_utc
FROM logs
WHERE service_name = '{log_service}'
  AND severity_text = 'error'
  AND timestamp >= toDateTime('{spike_start}', 'UTC')
  AND timestamp < toDateTime('{spike_end}', 'UTC')
GROUP BY pattern
ORDER BY n DESC
LIMIT 10
```

#### Broad log scan for warnings and errors (full window)

Regardless of whether anomalies were detected in Step 6, find the top warning and error patterns across the **entire reporting window**:

```sql
SELECT severity_text,
       {message_pattern} AS pattern,
       count() AS n,
       formatDateTime(min(timestamp), '{log_time_format}', 'UTC') AS first_seen_utc,
       formatDateTime(max(timestamp), '{log_time_format}', 'UTC') AS last_seen_utc
FROM logs
WHERE service_name = '{log_service}'
  AND severity_text IN ('warn', 'error')
  AND timestamp >= toDateTime('{window_start}', 'UTC')
  AND timestamp < toDateTime('{window_end}', 'UTC')
GROUP BY severity_text, pattern
ORDER BY severity_text, n DESC
LIMIT 5 BY severity_text
```

`LIMIT 5 BY severity_text` returns the **top 5** patterns for each severity, so the much more numerous warnings do not crowd out the errors. Note whether any patterns are new compared to what would be expected background noise.

**Deduplication:** If a log pattern from a spike-anchored query is already covered in the Anomalies section, do not repeat it in Warning and Error Logs. Cross-reference instead.

#### Worker task logs

Regardless of whether anomalies were detected, scan the worker logs across the **entire reporting window** for errors and warnings related to the service being reported on. Use the broad scan query above with three changes:

- `service_name = 'posthog-worker-django'` in place of `'{log_service}'`
- `event` as `{log_message_key}` in `{message_pattern}`, because the Django worker logs its message under `event`
- `AND position(body, '{service_keyword}') > 0` added to the `WHERE` clause, to scope results to the service

For a `month` report, run the worker scan as consecutive 7-day slices in one message, with `LIMIT 20 BY severity_text` in each slice. Merge the slices by `severity_text` and `pattern`: sum `n`, take the earliest `first_seen_utc` and the latest `last_seen_utc`, and keep the top 5 per severity.

Deduplicate against the application scan: if a pattern already appeared there, do not repeat it. Cross-reference worker error patterns with the `sync_feature_flag_last_called` success rate from Step 5b; if error logs correlate with a low success rate, note the correlation.

### Step 9: Write the Report

Determine today's date from the system. The report path is:

```text
~/dev/haacked/notes/PostHog/raw/ops-reports/{YYYY-MM-DD}/{service}-{window}.md
```

For `day` window, the filename can omit the suffix (e.g., `feature-flags.md`). For `week` and `month`, include it (e.g., `feature-flags-week.md`).

If a report already exists at that path, never overwrite it. Write to the first free path that appends `-2`, `-3`, and so on to the file name (e.g., `feature-flags-2.md`). Give the path you wrote as the report's path, and mention the earlier file separately.

Read `templates/report-template.md` and follow its structure. Braced text in the template is authoring instruction, not literal content. The report leads with action items so the reader immediately knows what needs attention.

### Step 10: Token Usage, Lint, and Confirm

#### Token Usage

Query the token usage for this report:

```bash
claude-session-tokens --sum-from {token_baseline_line}
```

Parse the JSON output. Store `{report_tokens}` (the `total_tokens` value) and `{report_output_tokens}` (the `output_tokens` value) for use in the Data Sources section and Slack summary. The count is approximate (excludes the final message that writes the report).

The Step 6b recurrence check adds a batched round of instant count queries, one per distinct anomaly predicate per region, then range queries only for the predicates that matched 24 buckets or fewer. Those metric rounds cost a few hundred tokens each. Step 8's log queries return grouped counts rather than log lines, so each costs a few hundred tokens, and the extra queries for a repeat anomaly add little.

Append the following line to the Data Sources section of the report:

```text
**Report token usage (approximate):** ~{report_tokens} total ({report_output_tokens} output). Excludes the final report-writing message.
```

#### Lint

Run markdownlint on the report if available:

```bash
npx markdownlint-cli {report_path} 2>&1 || true
```

Fix any lint errors. Then tell the user where the report was saved and offer a brief summary of the findings.

### Step 11: Copy Slack Summary

After saving the report, generate a condensed Slack summary in HTML format and copy it to the clipboard.

#### HTML Structure

Build an HTML snippet containing:

1. **Overall status** with the executive summary
2. **Action items** (if any), each as a list item
3. **Key metrics** (1-2 lines of the most important numbers)

Use the same HTML conventions as the standup skill:

```html
<p><b>{Service Name} {Window} Health: {Healthy | Degraded | Unhealthy}</b></p>
<p>{Executive summary sentence}</p>
<p><b>Action Items:</b></p>
<ul>
<li>[{Priority}] {Action title}: {Brief description} ({N} occurrences in {recurrence_window} days)</li>
</ul>
<p><b>Key Metrics:</b></p>
<ul>
<li>Request rate: {value} | Error rate: {value} | P99 latency: {value}</li>
</ul>
<p><b>Tokens:</b> ~{report_tokens}</p>
<p>Full report: <code>{report_path}</code></p>
```

Append that parenthetical only when the anomaly has more than one measured occurrence. Omit it for a first occurrence and for one that is not checkable.

If there are no action items, replace the Action Items section with:

```html
<p>No action items. All metrics within normal ranges.</p>
```

#### Copy to Clipboard

```bash
swift ~/bin/copy-html-to-clipboard.swift <<'EOF'
{generated HTML}
EOF
```

Display: "Copied Slack summary to clipboard. Paste directly into Slack!"

## Assessment Criteria

Use these thresholds to determine the overall status. Severity measures a spike's peak; duration measures whether the service recovered on its own. A critical spike on its own does not make the window Unhealthy, so a two-minute burst that clears itself on a day with a 99.99% success rate lands at Degraded. Judge sustained against self-clearing by consecutive data points above the threshold, not by the peak value. Data points are step-sized, so the same two-point burst is 10 minutes on a day report and 4 hours on a month report; on week and month windows, sanity-check the wall-clock duration before calling a spike self-clearing.

| Status | Criteria |
| ------ | -------- |
| **Healthy** | Success rate >99%, P99 <500ms, no error spikes, no restarts, no latency spikes |
| **Degraded** | Success rate 95-99%, P99 500ms-2s, brief error spikes, scaling pressure, occasional minor latency spikes, or a critical spike confined to one or two consecutive data points while the window's success rate stays above 99% |
| **Unhealthy** | Success rate <95%, P99 >2s, sustained errors, restarts, pool exhaustion, frequent latency spikes, or a critical spike spanning three or more consecutive data points |

When the service's entry in `references/services.md` defines its success rate, use that definition.

## Writing Style

- Be factual and specific with numbers and timestamps
- Distinguish between transient blips (single data points) and sustained issues
- Don't alarm on known benign patterns (e.g., diurnal traffic drops)
- Note boundary artifacts (e.g., `increase()` at query range boundaries producing inflated first values)
- Cross-reference metrics to establish causation, not just correlation
- Lead with action items; the reader should know within 10 seconds whether the report needs their attention
- For each action item, document what investigation was already performed and what remains
- Keep next steps actionable and tied to specific observations
- Use UTC timestamps throughout
- Never use em dashes. Use commas, colons, parentheses, or periods instead
