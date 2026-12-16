# Service Registry

The ops-report skill reports only on a service with a `## <service>` heading here, and `bin/ops-report-run` refuses to start for a slug without one. Every query, metric selector, log label, and dashboard link the report uses comes from the service's entry. A service slug does not always match its Grafana dashboard titles, its Envoy cluster, or its logs service name, so the skill never searches for them. Names and UIDs are the same in US and EU.

## Fields

- **Dashboards:** UIDs that Step 7 links to from the report. The report reads no queries from them.
- **Envoy cluster:** the `envoy_cluster_name` label on `envoy_cluster_upstream_rq` and `envoy_cluster_upstream_rq_time_bucket`. The same string is the `upstream_cluster` resource attribute on the `contour` service's access logs in PostHog Logs.
- **Namespace / container:** the Kubernetes labels for restarts, CPU, memory, and HPA queries.
- **Logs service:** the `service_name` of the application's logs in PostHog Logs.
- **Log message key:** the log attribute that holds the message text. Step 8 groups warnings and errors by it.
- **Worker keyword:** the text that Step 8 requires in the body of a `posthog-worker-django` log line.
- **Liveness series:** one query per metric source, such as Envoy, the application, Kubernetes, or Celery. An empty result means that source, or its scrape, is down. Step 6 reads these before it reports a counter from that source as 0.
- **Capacity checks:** the sections of `capacity-checks.md` that Step 5b runs.
- **Key queries:** the Step 5 queries for each metric category. Each was checked to return a series in both regions on a healthy day, except a sparse error counter, which returns nothing until its first increment. The `[5m]` ranges match the day step. For a week report, change them to `[30m]`, and for a month report to `[2h]`, the same values Step 5 uses for `$__rate_interval`. A query with a `[{window_hours}h]` range is a window total: run it as an instant query at `{window_end}`. A range query would evaluate the full lookback at every step, so its early points would read the previous window.

## feature-flags-rust

The Rust `/flags` evaluation service.

- **Dashboards:** `feature-flags-general` (Feature Flags - General), `feature-flags-performance`, `feature-flags-cache`, `feature-flags-pods`
- **Envoy cluster:** `feature-flags_feature-flags_3001`
- **Namespace / container:** `feature-flags` / `feature-flags`. The HPAs are `keda-hpa-feature-flags-1a`, `-1b`, and `-1c`, one per zone.
- **Logs service:** `feature-flags`
- **Log message key:** `fields.message`
- **Worker keyword:** `feature_flags`
- **Liveness series:**
  - Envoy and Kubernetes: `sum(rate(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m]))`
  - Application: `count(flags_db_connection_pool_max_total)`
- **Capacity checks:** "Feature Flag Count Capacity", "Scheduled Task Performance", "Sync Task Health", "HPA Scaling Efficiency", and "Billing Aggregator"

### feature-flags-rust key queries

**Request rate:**

```promql
sum(rate(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m]))
```

**5xx count** (the Error Spike Count in Step 6 reads this series):

```promql
sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001", envoy_response_code=~"5.."}[5m])) or vector(0)
```

**Connect timeouts** (requests that never reached a pod, so they carry no response code):

```promql
sum(increase(envoy_cluster_upstream_cx_connect_timeout{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m])) or vector(0)
```

**Success rate** (the General dashboard's "Server Success Rate": 2xx and 3xx over every request that did not get a 4xx, plus connect timeouts):

```promql
(sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001", envoy_response_code=~"(2|3).."}[5m])) + 1 or on() vector(1))
/ ((sum(increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001", envoy_response_code!~"4.."}[5m])) or vector(0)) + (sum(increase(envoy_cluster_upstream_cx_connect_timeout{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m])) or vector(0)) + 1)
```

The Assessment Criteria success rate for this service is this rate. Clients that send a bad key or a malformed body produce 4xx, about 1.7% of US traffic and 5.4% of EU traffic on a normal day, mostly 401 and 400. Rate limiting produces 429. Report the 4xx split as information only.

**Response codes** (for the 4xx split):

```promql
sum by (envoy_response_code) (increase(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags_feature-flags_3001"}[{window_hours}h]))
```

**Latency** (repeat with 0.5 and 0.95):

```promql
histogram_quantile(0.99, sum by (le) (rate(envoy_cluster_upstream_rq_time_bucket{envoy_cluster_name="feature-flags_feature-flags_3001"}[5m])))
```

**Evaluation errors** (the error reasons that the General dashboard counts as failures). Other reasons, such as `missing_requested_flag_key`, come from client input and run to hundreds of millions a day:

```promql
sum by (reason) (increase(flags_flag_evaluation_error_total{reason=~"database_error|database_unavailable|hash_key_override_error|timeout_error|timeout:.+"}[5m]))
```

**CPU and memory against requests** (percent):

```promql
100 * sum(rate(container_cpu_usage_seconds_total{namespace="feature-flags", container="feature-flags"}[5m])) / sum(kube_pod_container_resource_requests{resource="cpu", namespace="feature-flags", container="feature-flags"})
100 * sum(container_memory_working_set_bytes{namespace="feature-flags", container="feature-flags"}) / sum(kube_pod_container_resource_requests{resource="memory", namespace="feature-flags", container="feature-flags"})
```

**Restarts and pods:**

```promql
sum(increase(kube_pod_container_status_restarts_total{namespace="feature-flags", container="feature-flags"}[{window_hours}h])) or vector(0)
count(kube_pod_container_status_ready{namespace="feature-flags", container="feature-flags"})
```

**HPA replicas against the per-zone maximum:**

```promql
max by (horizontalpodautoscaler) (kube_horizontalpodautoscaler_status_current_replicas{namespace="feature-flags"})
max by (horizontalpodautoscaler) (kube_horizontalpodautoscaler_spec_max_replicas{namespace="feature-flags"})
```

**DB pool utilization** (fraction of each pool's maximum in use):

```promql
sum by (pool) (flags_db_connection_pool_active_total) / sum by (pool) (flags_db_connection_pool_max_total)
```

**DB acquire timeouts and errors:**

```promql
sum by (pool) (increase(flags_acquire_timeout_total[{window_hours}h]))
sum by (error_type) (increase(flags_database_error_total{error_type=~"timeout|connection"}[{window_hours}h]))
```

**Redis hit rate** (percent of flag cache reads served from Redis):

```promql
100 * sum(rate(posthog_hypercache_get_from_cache{namespace="feature_flags", result="hit_redis"}[5m])) / sum(rate(posthog_hypercache_get_from_cache{namespace="feature_flags"}[5m]))
```

**Rate-limited requests:**

```promql
sum(increase(flags_rate_limit_exceeded_total[{window_hours}h])) or vector(0)
sum(increase(flags_ip_rate_limit_exceeded_total[{window_hours}h])) or vector(0)
```

## flag-definitions

The Rust service behind `/flags/definitions` and `/api/feature_flag/local_evaluation`, which SDKs poll for local evaluation. It runs in its own namespace, separate from `feature-flags`.

- **Dashboards:** `dcfcxexi6vn4zkf` (Feature Flags - Definitions), `feature-flags-self-heal` (Feature Flags - Definitions Self-Heal)
- **Envoy cluster:** `feature-flags-definitions_feature-flags-definitions_3001`
- **Namespace / container:** `feature-flags-definitions` / `feature-flags-definitions`. The HPAs are `keda-hpa-feature-flags-definitions-1a`, `-1b`, and `-1c`, one per zone, with 8 max replicas each.
- **Logs service:** `feature-flags-definitions`
- **Log message key:** `fields.message`
- **Worker keyword:** `flag_definitions`. It matches the `drain_flag_definitions_rebuild_requests` Celery task.
- **Liveness series:**
  - Envoy: `sum(rate(envoy_cluster_upstream_rq{envoy_cluster_name="feature-flags-definitions_feature-flags-definitions_3001"}[5m]))`
  - Application: `sum(rate(flags_flag_definitions_requests_total[5m]))`
  - Kubernetes: `count(kube_pod_container_status_ready{namespace="feature-flags-definitions", container="feature-flags-definitions"})`
  - Celery self-heal task: `max(posthog_flag_definitions_rebuild_queue_depth)`
- **Capacity checks:** "flag-definitions: Self-Heal Rebuild Queue"

### flag-definitions key queries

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
