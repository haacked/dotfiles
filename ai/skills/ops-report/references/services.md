# Service Registry

A service slug does not always match its Grafana dashboard titles, its Envoy cluster, or its Loki labels. For example, `search_dashboards("flag-definitions")` and `search_dashboards("feature-flags-rust")` both return nothing, because the dashboards are titled "Feature Flags - Definitions" and "Feature Flags - General". Every step that needs a dashboard, a metric selector, or a log label reads it from this file when the service has an entry here. Names and UIDs are the same in US and EU.

## Fields

- **Dashboards:** UIDs to fetch with `get_dashboard_panel_queries`, in priority order. The first one is the overview.
- **Envoy cluster:** the `envoy_cluster_name` label on `envoy_cluster_upstream_rq` and `envoy_cluster_upstream_rq_time_bucket`. The same string is the `upstream_cluster` label on `{app="contour"}` access logs.
- **Namespace / container:** the Kubernetes labels for restarts, CPU, memory, and HPA queries.
- **Loki app:** the `app` label for application logs.
- **Worker keyword:** the `|= "..."` line filter for `{app="posthog-worker-django"}` logs in Step 8.
- **Liveness series:** one query per metric source, such as Envoy, the application, Kubernetes, or Celery. An empty result means that source, or its scrape, is down. Step 6 reads these before it reports a counter from that source as 0.
- **Capacity checks:** the sections of `capacity-checks.md` that Step 5b runs.

## feature-flags (also `feature-flags-rust`)

The Rust `/flags` evaluation service.

- **Dashboards:** `feature-flags-general` (Feature Flags - General), `feature-flags-performance`, `feature-flags-cache`, `feature-flags-pods`
- **Envoy cluster:** `feature-flags_feature-flags_3001`
- **Namespace / container:** `feature-flags` / `feature-flags`. The HPAs are `keda-hpa-feature-flags-1a`, `-1b`, and `-1c`, one per zone.
- **Loki app:** `feature-flags`
- **Worker keyword:** `feature_flags`
- **Liveness series:** Envoy and every other source: `sum(rate(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m]))`
- **Capacity checks:** "Feature Flag Count Capacity", "Scheduled Task Performance", "Sync Task Health", "HPA Scaling Efficiency", and "Billing Aggregator"

## flag-definitions

The Rust service behind `/flags/definitions` and `/api/feature_flag/local_evaluation`, which SDKs poll for local evaluation. It runs in its own namespace, separate from `feature-flags`.

- **Dashboards:** `dcfcxexi6vn4zkf` (Feature Flags - Definitions), `feature-flags-self-heal` (Feature Flags - Definitions Self-Heal)
- **Envoy cluster:** `feature-flags-definitions_feature-flags-definitions_3001`
- **Namespace / container:** `feature-flags-definitions` / `feature-flags-definitions`. The HPAs are `keda-hpa-feature-flags-definitions-1a`, `-1b`, and `-1c`, one per zone, with 8 max replicas each.
- **Loki app:** `feature-flags-definitions`. The `level` field is in the JSON body, not a stream label. The app logs about 114M lines a day in the US, so a week or month scan runs one query per day.
- **Worker keyword:** `flag_definitions`. It matches the `drain_flag_definitions_rebuild_requests` Celery task.
- **Liveness series:**
  - Envoy: `sum(rate(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001"}[5m]))`
  - Application: `sum(rate(flags_flag_definitions_requests_total[5m]))`
  - Kubernetes: `count(kube_pod_container_status_ready{namespace="feature-flags-definitions", container="feature-flags-definitions"})`
  - Celery self-heal task: `max(posthog_flag_definitions_rebuild_queue_depth)`
- **Capacity checks:** "flag-definitions: Self-Heal Rebuild Queue"

### Key queries

Use these in Step 5 in place of the categories that Step 4 extracts from the dashboards. Every query was checked to return a series in both regions on a healthy day. The `[5m]` ranges match the day step. For a week report, change them to `[30m]`, and for a month report to `[2h]`, the same values Step 5 uses for `$__rate_interval`. A query with a `[{window_hours}h]` range is a window total: run it as an instant query at `{window_end}`. A range query would evaluate the full lookback at every step, so its early points would read the previous window.

**Request rate:**

```promql
sum(rate(flags_flag_definitions_requests_total[5m]))
```

**5xx count** (the Error Spike Count in Step 6 reads this series):

```promql
sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001", envoy_response_code=~"5.."}[5m])) or vector(0)
```

**Success rate** (the Definitions dashboard's own formula: requests that did not return 5xx, over all requests):

```promql
(sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001", envoy_response_code!~"5.."}[5m])) + 1 or on() vector(1))
/ (sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001"}[5m])) + 1 or on() vector(1))
```

The Assessment Criteria success rate for this service is this non-5xx rate. Clients that poll with a bad or revoked key produce 4xx: about 4% of US traffic and 11% of EU traffic is 401, 402, 403, or 404 on a normal day. A 2xx/3xx success rate would read that as Unhealthy, so report the 4xx split, and 429s from rate limiting, as information only.

**Response codes** (for the 4xx split):

```promql
sum by (envoy_response_code) (increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001"}[{window_hours}h]))
```

**Latency** (repeat with 0.5 and 0.95):

```promql
histogram_quantile(0.99, sum by (le) (rate(envoy_cluster_upstream_rq_time_bucket{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001"}[5m])))
```

**Cache hit rate** (percent of requests served from Redis or S3 rather than missing):

```promql
100 * sum(rate(flags_flag_definitions_cache_hit_total[5m])) / (sum(rate(flags_flag_definitions_cache_hit_total[5m])) + (sum(rate(flags_flag_definitions_cache_miss_total[5m])) or vector(0)))
```

**Rate-limited requests:**

```promql
sum(increase(flags_flag_definitions_rate_limited_total[{window_hours}h])) or vector(0)
```

**Restarts and pods:**

```promql
sum(increase(kube_pod_container_status_restarts_total{namespace="feature-flags-definitions", container="feature-flags-definitions"}[{window_hours}h])) or vector(0)
count(kube_pod_container_status_ready{namespace="feature-flags-definitions", container="feature-flags-definitions"})
```

**HPA replicas against the per-zone maximum:**

```promql
max by (horizontalpodautoscaler) (kube_horizontalpodautoscaler_status_current_replicas{namespace="feature-flags-definitions"})
max by (horizontalpodautoscaler) (kube_horizontalpodautoscaler_spec_max_replicas{namespace="feature-flags-definitions"})
```
