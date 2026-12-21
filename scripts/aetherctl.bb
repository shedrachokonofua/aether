#!/usr/bin/env bb

(ns scripts.aetherctl
  (:require [babashka.process :as proc]
            [cheshire.core :as json]
            [clojure.string :as str]
            [clojure.java.io :as io])
  (:import [java.net URI URLEncoder]
           [java.net.http HttpClient HttpClient$Redirect
            HttpRequest HttpRequest$BodyPublishers HttpResponse$BodyHandlers]
           [java.nio.charset StandardCharsets]))

(def http-client
  (-> (HttpClient/newBuilder)
      (.followRedirects HttpClient$Redirect/NORMAL)
      (.build)))

(def grafana-url "https://grafana.home.shdr.ch")
(def hyperdx-url "https://hyperdx.home.shdr.ch")
(def repo-root (delay (-> (or *file* ".") io/file .getParentFile .getParentFile .getCanonicalPath)))

(def red "\u001b[0;31m")
(def green "\u001b[0;32m")
(def yellow "\u001b[1;33m")
(def blue "\u001b[0;34m")
(def nc "\u001b[0m")

(defn ansi [color s]
  (str color s nc))

(defn url-encode [s]
  (URLEncoder/encode (str s) StandardCharsets/UTF_8))

(defn escape-sql [s]
  (-> (str s)
      (str/replace "\\" "\\\\")
      (str/replace "'" "\\'")))

(defn sql-lit [s]
  (str "'" (escape-sql s) "'"))

(defn cpu-dashboard-url [node]
  (if (str/blank? node)
    (str grafana-url "/d/talos-kubelet-cpu/talos-kubelet-cpu-profiles")
    (str grafana-url "/d/talos-kubelet-cpu/talos-kubelet-cpu-profiles?var-target=" (url-encode node))))

(defn correlation-dashboard-url []
  (str grafana-url "/d/otel-correlation-health/otel-correlation-coverage-and-health"))

(defn incident-dashboard-url [{:keys [service namespace node trace-id from-ms to-ms]}]
  (let [params (cond-> []
                 from-ms (conj (str "from=" from-ms))
                 to-ms (conj (str "to=" to-ms))
                 (not (str/blank? service)) (conj (str "var-service=" (url-encode service)))
                 (not (str/blank? namespace)) (conj (str "var-namespace=" (url-encode namespace)))
                 (not (str/blank? node)) (conj (str "var-node=" (url-encode node)))
                 (not (str/blank? trace-id)) (conj (str "var-trace_id=" (url-encode trace-id))))]
    (str grafana-url "/d/incident-landing/incident-landing"
         (when (seq params) (str "?" (str/join "&" params))))))

(defn explore-trace-url [trace-id from-ms to-ms]
  (let [sql (str "SELECT TraceId AS traceID, SpanId AS spanID, ParentSpanId AS parentSpanID, "
                 "ServiceName AS serviceName, SpanName AS operationName, Timestamp AS startTime, "
                 "Duration / 1e6 AS duration, StatusCode AS statusCode "
                 "FROM otel.otel_traces WHERE TraceId = " (sql-lit trace-id) " ORDER BY Timestamp LIMIT 1000")
        panes {:t1 {:datasource "clickhouse"
                    :queries [{:refId "A"
                               :datasource {:type "grafana-clickhouse-datasource" :uid "clickhouse"}
                               :queryType "traces"
                               :editorType "sql"
                               :format 1
                               :rawSql sql}]
                    :range {:from (str from-ms) :to (str to-ms)}}}]
    (str grafana-url "/explore?schemaVersion=1&orgId=1&panes=" (url-encode (json/generate-string panes)))))

(defn explore-logs-url [trace-id from-ms to-ms]
  (let [sql (str "SELECT Timestamp, SeverityText, ServiceName, SpanId, Body "
                 "FROM otel.otel_logs WHERE TraceId = " (sql-lit trace-id) " ORDER BY Timestamp LIMIT 500")
        panes {:l1 {:datasource "clickhouse"
                    :queries [{:refId "A"
                               :datasource {:type "grafana-clickhouse-datasource" :uid "clickhouse"}
                               :queryType "logs"
                               :editorType "sql"
                               :format 2
                               :rawSql sql}]
                    :range {:from (str from-ms) :to (str to-ms)}}}]
    (str grafana-url "/explore?schemaVersion=1&orgId=1&panes=" (url-encode (json/generate-string panes)))))

(defn hyperdx-trace-url [trace-id from-ms to-ms]
  (str hyperdx-url "/search?q=" (url-encode (str "TraceId:\"" trace-id "\""))
       "&from=" from-ms "&to=" to-ms))

(defn http-request! [{:keys [method url headers body]}]
  (try
    (let [builder (HttpRequest/newBuilder (URI/create url))]
      (doseq [[k v] headers]
        (.header builder (name k) (str v)))
      (.method builder
               (str/upper-case (name method))
               (if body
                 (HttpRequest$BodyPublishers/ofString (str body))
                 (HttpRequest$BodyPublishers/noBody)))
      (let [request (.build builder)
            response (.send http-client request (HttpResponse$BodyHandlers/ofString))]
        {:status (.statusCode response)
         :body (.body response)}))
    (catch Throwable t
      {:status 500
       :body (str "Request failed: " (ex-message t))})))

(defn get-grafana-token []
  (if-let [env-token (System/getenv "GRAFANA_SA_TOKEN")]
    (str/trim env-token)
    (try
      (let [res (proc/process ["bash" "-c" (str "sops -d " @repo-root "/secrets/secrets.yml | yq -o json")]
                              {:dir @repo-root :out :string :err :string})
            res-data @res]
        (if (zero? (:exit res-data))
          (try
            (let [parsed (json/parse-string (:out res-data) true)
                  token (:grafana_sa_token parsed)]
              (if token token nil))
            (catch Throwable parse-err
              (binding [*out* *err*]
                (println (ansi red (str "✗ Failed to parse secrets JSON: " (ex-message parse-err)))))
              nil))
          (do
            (binding [*out* *err*]
              (println (ansi red "✗ Failed to read secrets")))
            nil)))
      (catch Throwable t
        (binding [*out* *err*]
          (println (ansi red (str "✗ Error reading token: " (ex-message t)))))
        nil))))

(def clickhouse-ds {:type "grafana-clickhouse-datasource" :uid "clickhouse"})

(defn query-clickhouse-window [token sql from-ms to-ms]
  ;; ClickHouse SQL via Grafana /api/ds/query on the fixed uid `clickhouse`
  ;; (same pattern as scripts/router-drift.py); returns decoded row maps.
  (let [payload (json/generate-string
                 {:from (str from-ms)
                  :to (str to-ms)
                  :queries [{:datasource clickhouse-ds
                             :format 1
                             :rawSql sql
                             :refId "A"
                             :queryType "sql"
                             :editorType "sql"}]})
        res (http-request! {:method :post
                            :url (str grafana-url "/api/ds/query")
                            :headers {"Authorization" (str "Bearer " token)
                                      "Content-Type" "application/json"}
                            :body payload})]
    (when (= 200 (:status res))
      (try
        (let [parsed (json/parse-string (:body res) true)
              result (get-in parsed [:results :A])]
          (when (str/blank? (str (:error result)))
            (let [frame (first (:frames result))
                  names (mapv (comp keyword :name) (get-in frame [:schema :fields]))
                  columns (get-in frame [:data :values])]
              (if (and (seq names) (seq columns))
                (mapv (fn [row] (zipmap names row))
                      (apply map vector columns))
                []))))
        (catch Throwable _
          nil)))))

(defn query-clickhouse [token sql]
  (let [now-ms (System/currentTimeMillis)]
    (query-clickhouse-window token sql (- now-ms (* 3600 1000)) now-ms)))

(defn query-grafana-alerts [token]
  ;; ALERTS has no ClickHouse equivalent; use Grafana's own alert API.
  (let [res (http-request! {:method :get
                            :url (str grafana-url "/api/prometheus/grafana/api/v1/alerts")
                            :headers {"Authorization" (str "Bearer " token)}})]
    (when (= 200 (:status res))
      (try
        (get-in (json/parse-string (:body res) true) [:data :alerts])
        (catch Throwable _
          nil)))))

(defn format-target-status [target status]
  (if (= (str status) "1")
    (str "  " (ansi green "✓") " " target)
    (str "  " (ansi red "✗") " " target " (DOWN)")))

(defn status-command [token]
  (when-not token
    (binding [*out* *err*]
      (println (ansi red "✗ Failed to authenticate with Grafana")))
    (System/exit 1))

  (println)
  (println (ansi blue "=== Cluster Status ==="))
  (println)

  (println (ansi blue "Target Status:"))
  (let [down (query-clickhouse
              token
              (str "SELECT ServiceName AS job, ResourceAttributes['service.instance.id'] AS instance, "
                   "argMax(Value, TimeUnix) AS value FROM otel.otel_metrics_gauge "
                   "WHERE MetricName = 'up' AND TimeUnix > now() - INTERVAL 5 MINUTE "
                   "GROUP BY job, instance HAVING value = 0 ORDER BY job, instance"))]
    (cond
      (nil? down) (println (ansi red "✗ ClickHouse query failed (datasource uid clickhouse)"))
      (seq down) (doseq [{:keys [job instance]} down]
                   (println (format-target-status (str job " " instance) 0)))
      :else (println (ansi green "✓ All targets up"))))

  (println)
  (println (ansi blue "Firing Alerts:"))
  (let [alerts (query-grafana-alerts token)
        firing (filter #(= "Alerting" (:state %)) alerts)]
    (cond
      (nil? alerts) (println (ansi red "✗ Failed to fetch Grafana alerts"))
      (seq firing) (doseq [alert firing]
                     (let [labels (:labels alert)
                           alert-name (or (:alertname labels) "unknown")
                           severity (or (:severity labels) "unknown")]
                       (println (str "  " (ansi yellow "⚠") " " alert-name " [" severity "]"))))
      :else (println (ansi green "✓ No firing alerts"))))
  (println)
  (System/exit 0))

(defn backups-command [token]
  (when-not token
    (binding [*out* *err*]
      (println (ansi red "✗ Failed to authenticate with Grafana")))
    (System/exit 1))

  (println)
  (println (ansi blue "=== Backup Health ==="))
  (println)

  (println (ansi blue "Searching for backup metrics..."))
  (let [found (query-clickhouse
               token
               (str "SELECT DISTINCT MetricName AS metric FROM otel.otel_metrics_gauge "
                    "WHERE (MetricName LIKE 'aether_restic%' OR MetricName LIKE 'backrest%' "
                    "OR MetricName LIKE 'restic%') AND TimeUnix > now() - INTERVAL 1 HOUR "
                    "ORDER BY metric"))]
    (cond
      (nil? found) (println (ansi red "✗ ClickHouse query failed (datasource uid clickhouse)"))
      (empty? found) (println (ansi yellow "⚠ No backup metrics found (searched: aether_restic.*, backrest.*, restic.*)"))
      :else
      (do
        (println (ansi green "✓ Found backup metrics:"))
        (doseq [{:keys [metric]} found]
          (println (str "  - " metric)))
        (println)
        (println (ansi blue "Recent Backup Operations:"))
        (let [rows (query-clickhouse
                    token
                    (str "SELECT Attributes['host_name'] AS host, MetricName AS metric, "
                         "argMax(Value, TimeUnix) AS value FROM otel.otel_metrics_gauge "
                         "WHERE MetricName IN ('aether_restic_snapshot_last_success_timestamp_seconds', "
                         "'aether_restic_metrics_last_success_timestamp_seconds', "
                         "'aether_restic_metrics_generation_success', 'aether_restic_plan_check_success') "
                         "AND TimeUnix > now() - INTERVAL 1 HOUR GROUP BY host, metric ORDER BY host, metric"))]
          (if (seq rows)
            (doseq [{:keys [host metric value]} rows]
              (println (str "    " host " " metric " = " value)))
            (println "    No recent backup data")))
        (println)
        (println (ansi yellow "Note: Check Grafana dashboards for detailed backup metrics")))))
  (println)
  (System/exit 0))

(defn cpu-command [token as-json]
  (let [sql (slurp (io/file @repo-root "tofu/k8s-platform/grafana_assets/sql/workload-regressions.sql"))
        rows (when token (query-clickhouse token sql))]
    (when-not (seq rows)
      (binding [*out* *err*]
        (println "CPU triage unavailable. Check Grafana access and node telemetry."))
      (System/exit 1))
    (let [coverage (->> rows
                        (map #(select-keys % [:node :baseline_minutes :first_minutes :second_minutes :covered
                                              :node_cpu_wait_pct :node_cpu_wait_baseline_pct :node_cpu_wait_threshold_pct]))
                        distinct
                        (sort-by :node)
                        (mapv (fn [c]
                                (assoc c
                                       :dashboard_url (cpu-dashboard-url (:node c))
                                       :incident_url (incident-dashboard-url {:node (:node c)})))))
          missing (filter #(not= 1 (:covered %)) coverage)
          findings (->> rows
                        (filter #(pos? (or (:position %) 0)))
                        (mapv (fn [f]
                                (assoc f
                                       :dashboard_url (cpu-dashboard-url (:node f))
                                       :incident_url (incident-dashboard-url {:node (:node f)
                                                                              :namespace (:namespace f)})))))
          end (:end_utc (first rows))
          links {:incident_landing (incident-dashboard-url {})
                 :cpu_profiles (cpu-dashboard-url nil)
                 :correlation_health (correlation-dashboard-url)}]
      (if as-json
        (println (json/generate-string {:end_utc end :links links :coverage coverage :findings findings}))
        (do
          (println (format "CPU changes through %s UTC    %d/%d observed nodes covered"
                           end (- (count coverage) (count missing)) (count coverage)))
          (doseq [{:keys [node baseline_minutes first_minutes second_minutes dashboard_url]} missing]
            (println (format "  Insufficient coverage on %s (%d/15, %d/5, %d/5 minutes)  %s"
                             node baseline_minutes first_minutes second_minutes dashboard_url)))
          (if (seq findings)
            (do
              (println "Sampled CPU in millicores    15 min baseline → 5 min → 5 min")
              (doseq [{:keys [node namespace workload baseline_status baseline_mcpu
                              w1_mcpu w2_mcpu node_cpu_wait_pct node_cpu_wait_baseline_pct
                              node_cpu_wait_threshold_pct dashboard_url incident_url]} findings]
                (println (format "  %s/%s on %s    %.1f → %.1f → %.1f    node CPU wait %s (normal %s, gate %s)    %s"
                                 namespace workload node (double baseline_mcpu) (double w1_mcpu) (double w2_mcpu)
                                 (if (nil? node_cpu_wait_pct) "unknown" (format "%.1f%%" (double node_cpu_wait_pct)))
                                 (if (nil? node_cpu_wait_baseline_pct) "no baseline" (format "%.1f%%" (double node_cpu_wait_baseline_pct)))
                                 (if (nil? node_cpu_wait_threshold_pct) "unknown" (format "%.1f%%" (double node_cpu_wait_threshold_pct)))
                                 (case baseline_status
                                   "known_baseline" "sustained increase"
                                   "newly_observed" "newly observed on this node"
                                   "sparse baseline")))
                (println (format "    CPU: %s  |  Incident: %s" dashboard_url incident_url)))
              (println "Check job schedules and deployments, then compare node pressure with service latency and errors."))
            (when (< (count missing) (count coverage))
              (println "No sustained increases met the thresholds on covered nodes.")))
          (println (format "Dashboards: %s  |  %s" (:cpu_profiles links) (:incident_landing links)))))
      (when (= (count missing) (count coverage)) (System/exit 1)))))

(defn fetch-coverage-data [token]
  (let [signals-sql
        (str "SELECT 'metrics' AS signal, count() AS rows_15m, "
             "if(count()=0, NULL, dateDiff('second', max(TimeUnix), now())) AS age_sec "
             "FROM otel.otel_metrics_sum WHERE TimeUnix > now() - INTERVAL 15 MINUTE "
             "UNION ALL "
             "SELECT 'logs' AS signal, count() AS rows_15m, "
             "if(count()=0, NULL, dateDiff('second', max(Timestamp), now())) AS age_sec "
             "FROM otel.otel_logs WHERE Timestamp > now() - INTERVAL 15 MINUTE "
             "UNION ALL "
             "SELECT 'traces' AS signal, count() AS rows_15m, "
             "if(count()=0, NULL, dateDiff('second', max(Timestamp), now())) AS age_sec "
             "FROM otel.otel_traces WHERE Timestamp > now() - INTERVAL 15 MINUTE "
             "UNION ALL "
             "SELECT 'profiles' AS signal, sum(sample_count) AS rows_15m, "
             "if(count()=0, NULL, dateDiff('second', max(bucket), now())) AS age_sec "
             "FROM otel.profile_cpu_by_workload WHERE sample_source='ebpf' AND bucket > now() - INTERVAL 15 MINUTE")
        nodes-sql
        (str "WITH fleet AS ("
             "  SELECT DISTINCT Attributes['node'] AS node "
             "  FROM otel.otel_metrics_sum "
             "  WHERE ServiceName='node-exporter' AND MetricName='node_cpu_seconds_total' "
             "    AND TimeUnix > now() - INTERVAL 1 HOUR AND startsWith(Attributes['node'], 'talos-')"
             "), prof AS ("
             "  SELECT node, uniqExact(bucket) AS mins_60m, "
             "    uniqExactIf(bucket, bucket >= now() - INTERVAL 25 MINUTE) AS mins_25m, "
             "    max(bucket) AS latest_bucket, "
             "    sum(sample_count) AS samples_60m, "
             "    sum(trace_linked_rows) AS trace_linked_rows, "
             "    sum(span_linked_rows) AS span_linked_rows "
             "  FROM otel.profile_cpu_by_workload "
             "  WHERE sample_source='ebpf' AND bucket > now() - INTERVAL 1 HOUR "
             "  GROUP BY node"
             ") "
             "SELECT f.node AS node, ifNull(p.mins_25m, 0) AS mins_25m, ifNull(p.mins_60m, 0) AS mins_60m, "
             "  if(p.mins_60m IS NULL OR p.mins_60m = 0, NULL, dateDiff('second', p.latest_bucket, now())) AS age_sec, "
             "  ifNull(p.samples_60m, 0) AS samples_60m, "
             "  ifNull(p.trace_linked_rows, 0) AS trace_linked_rows, "
             "  ifNull(p.span_linked_rows, 0) AS span_linked_rows "
             "FROM fleet AS f LEFT JOIN prof AS p ON f.node = p.node ORDER BY f.node")
        pipeline-sql
        (str "SELECT 'refused_5m' AS metric, toFloat64(sum(delta)) AS value FROM ("
             "  SELECT arraySum(arrayMap((d,x)->if(d<0,x,d), arrayDifference(arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value))))), arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value)))))) AS delta "
             "  FROM otel.otel_metrics_sum "
             "  WHERE MetricName IN ('otelcol_receiver_refused_metric_points','otelcol_receiver_refused_log_records','otelcol_receiver_refused_spans') "
             "    AND TimeUnix > now() - INTERVAL 5 MINUTE "
             "  GROUP BY ServiceName, MetricName, ResourceAttributes['service.instance.id'], Attributes, StartTimeUnix"
             ") "
             "UNION ALL "
             "SELECT 'derived_send_failed_5m' AS metric, toFloat64(sum(delta)) AS value FROM ("
             "  SELECT arraySum(arrayMap((d,x)->if(d<0,x,d), arrayDifference(arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value))))), arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value)))))) AS delta "
             "  FROM otel.otel_metrics_sum "
             "  WHERE MetricName IN ('otelcol_exporter_send_failed_metric_points','otelcol_exporter_send_failed_log_records','otelcol_exporter_send_failed_spans') "
             "    AND Attributes['exporter']='clickhouse/otel_derived' AND TimeUnix > now() - INTERVAL 5 MINUTE "
             "  GROUP BY ServiceName, MetricName, ResourceAttributes['service.instance.id'], Attributes, StartTimeUnix"
             ") "
             "UNION ALL "
             "SELECT 'servicegraph_dropped_5m' AS metric, toFloat64(sum(delta)) AS value FROM ("
             "  SELECT arraySum(arrayMap((d,x)->if(d<0,x,d), arrayDifference(arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value))))), arrayMap(p->p.2, arraySort(groupArray((TimeUnix,Value)))))) AS delta "
             "  FROM otel.otel_metrics_sum "
             "  WHERE MetricName='otelcol_connector_servicegraph_dropped_spans' AND TimeUnix > now() - INTERVAL 5 MINUTE "
             "  GROUP BY ServiceName, MetricName, ResourceAttributes['service.instance.id'], Attributes, StartTimeUnix"
             ") "
             "UNION ALL "
             "SELECT 'derived_queue_pct' AS metric, "
             "  round(100.0 * maxIf(Value, MetricName='otelcol_exporter_queue_size') / nullIf(maxIf(Value, MetricName='otelcol_exporter_queue_capacity'), 0), 1) AS value "
             "FROM otel.otel_metrics_gauge "
             "WHERE MetricName IN ('otelcol_exporter_queue_size','otelcol_exporter_queue_capacity') "
             "  AND Attributes['exporter']='clickhouse/otel_derived' AND TimeUnix > now() - INTERVAL 5 MINUTE")
        signals (query-clickhouse token signals-sql)
        nodes (query-clickhouse token nodes-sql)
        pipeline (query-clickhouse token pipeline-sql)]
    (when (and signals nodes)
      (let [classified-signals
            (mapv (fn [{:keys [signal rows_15m age_sec] :as s}]
                    (assoc s :status (cond
                                       (or (nil? rows_15m) (zero? rows_15m)) "MISSING"
                                       (and age_sec (> age_sec 180)) "STALE"
                                       :else "OK")))
                  signals)
            classified-nodes
            (mapv (fn [{:keys [node mins_25m age_sec] :as n}]
                    (assoc n
                           :status (cond
                                     (zero? (or mins_25m 0)) "MISSING"
                                     (or (< (or mins_25m 0) 20) (and age_sec (> age_sec 180))) "DEGRADED"
                                     :else "OK")
                           :dashboard_url (cpu-dashboard-url node)))
                  nodes)]
        {:signals classified-signals
         :profiler_nodes classified-nodes
         :pipeline (into {} (map (fn [{:keys [metric value]}] [(keyword metric) (or value 0)]) (or pipeline [])))
         :links {:correlation_health (correlation-dashboard-url)
                 :incident_landing (incident-dashboard-url {})
                 :cpu_profiles (cpu-dashboard-url nil)}}))))

(defn coverage-command [token as-json]
  (when-not token
    (binding [*out* *err*]
      (println (ansi red "✗ Failed to authenticate with Grafana")))
    (System/exit 1))
  (let [data (fetch-coverage-data token)]
    (when-not data
      (binding [*out* *err*]
        (println (ansi red "✗ Coverage query failed against Grafana ClickHouse datasource")))
      (System/exit 1))
    (if as-json
      (println (json/generate-string data))
      (let [{:keys [signals profiler_nodes pipeline links]} data
            ok-nodes (count (filter #(= "OK" (:status %)) profiler_nodes))
            degraded (filter #(not= "OK" (:status %)) profiler_nodes)]
        (println)
        (println (ansi blue "=== 4-Signal Freshness (last 15m) ==="))
        (doseq [{:keys [signal rows_15m age_sec status]} signals]
          (let [badge (case status
                        "OK" (ansi green "OK      ")
                        "STALE" (ansi yellow "STALE   ")
                        (ansi red "MISSING "))]
            (println (format "  %-10s %s  rows=%-10s  age=%s"
                             signal badge (or rows_15m 0)
                             (if (nil? age_sec) "none" (str age_sec "s"))))))
        (println)
        (println (ansi blue (format "=== Talos eBPF Profiler Coverage (%d/%d nodes healthy) ===" ok-nodes (count profiler_nodes))))
        (doseq [{:keys [node mins_25m mins_60m age_sec samples_60m span_linked_rows status dashboard_url]} profiler_nodes]
          (let [badge (case status
                        "OK" (ansi green "OK      ")
                        "DEGRADED" (ansi yellow "DEGRADED")
                        (ansi red "MISSING "))]
            (println (format "  %-14s %s  25m=%2d/25  60m=%2d/60  age=%-6s  samples=%-8d  span_linked=%d"
                             node badge (or mins_25m 0) (or mins_60m 0)
                             (if (nil? age_sec) "none" (str age_sec "s"))
                             (or samples_60m 0) (or span_linked_rows 0)))
            (when (not= "OK" status)
              (println (str "    Inspect: " dashboard_url)))))
        (when (seq degraded)
          (println (ansi yellow (str "  Warning: missing/degraded profile coverage on "
                                     (str/join ", " (map :node degraded))
                                     " blinds CPU regression alerts on those nodes."))))
        (println)
        (println (ansi blue "=== Collector Pipeline Health (last 5m) ==="))
        (println (format "  refused=%s  derived_send_failed=%s  derived_queue=%s%%  servicegraph_dropped=%s"
                         (:refused_5m pipeline 0)
                         (:derived_send_failed_5m pipeline 0)
                         (:derived_queue_pct pipeline 0)
                         (:servicegraph_dropped_5m pipeline 0)))
        (println)
        (println (str "Dashboards: " (:correlation_health links) "  |  " (:incident_landing links)))
        (println)))
    (System/exit 0)))

(defn parse-triage-args [args]
  (loop [rem args
         opts {:window-min 30 :as-json false}]
    (if (empty? rem)
      opts
      (let [[k v & more] rem]
        (case k
          "--service" (if v (recur more (assoc opts :service v)) {:error "--service requires a value"})
          "--namespace" (if v (recur more (assoc opts :namespace v)) {:error "--namespace requires a value"})
          "--node" (if v (recur more (assoc opts :node v)) {:error "--node requires a value"})
          "--window-min" (if (and v (re-matches #"\d+" v))
                           (recur more (assoc opts :window-min (max 5 (min 360 (Long/parseLong v)))))
                           {:error "--window-min requires an integer (minutes)"})
          "--json" (recur (rest rem) (assoc opts :as-json true))
          {:error (str "Unknown flag: " k)})))))

(defn triage-command [token args]
  (when-not token
    (binding [*out* *err*]
      (println (ansi red "✗ Failed to authenticate with Grafana")))
    (System/exit 1))
  (let [opts (parse-triage-args args)]
    (when (:error opts)
      (binding [*out* *err*]
        (println (ansi red (str "✗ " (:error opts))))
        (println "Usage: task ctl -- triage [--service <svc>] [--namespace <ns>] [--node <node>] [--window-min <N>] [--json]"))
      (System/exit 1))
    (let [{:keys [service namespace node window-min as-json]} opts
          now-ms (System/currentTimeMillis)
          from-ms (- now-ms (* window-min 60 1000))
          w-sec (* window-min 60)
          svc-trace-cond (if service (str " AND ServiceName = " (sql-lit service)) "")
          ns-trace-cond (if namespace (str " AND ResourceAttributes['k8s.namespace.name'] = " (sql-lit namespace)) "")
          node-trace-cond (if node (str " AND (ResourceAttributes['k8s.node.name'] = " (sql-lit node) " OR ResourceAttributes['host.name'] = " (sql-lit node) ")") "")
          svc-spanm-cond (if service (str " AND (Attributes['service.name'] = " (sql-lit service) " OR ServiceName = " (sql-lit service) ")") "")
          ns-spanm-cond (if namespace (str " AND (ResourceAttributes['k8s.namespace.name'] = " (sql-lit namespace) " OR Attributes['service.namespace'] = " (sql-lit namespace) ")") "")
          node-spanm-cond (if node (str " AND (ResourceAttributes['k8s.node.name'] = " (sql-lit node) " OR Attributes['host_name'] = " (sql-lit node) ")") "")

          ;; 1. Coverage
          coverage (fetch-coverage-data token)

          ;; 2. RED current vs baseline (preceding window of equal duration)
          red-sql
          (str "WITH calls AS ("
               "  SELECT Attributes['service.name'] AS svc, Attributes['status.code'] AS st, "
               "    TimeUnix >= now() - INTERVAL " w-sec " SECOND AS is_curr, "
               "    toFloat64(if(argMax(Value,TimeUnix)>=argMin(Value,TimeUnix), argMax(Value,TimeUnix)-argMin(Value,TimeUnix), argMax(Value,TimeUnix))) AS inc "
               "  FROM otel.otel_metrics_sum "
               "  WHERE MetricName='traces.span.metrics.calls' AND TimeUnix >= now() - INTERVAL " (* 2 w-sec) " SECOND "
               svc-spanm-cond ns-spanm-cond node-spanm-cond
               "  GROUP BY svc, st, is_curr, Attributes, StartTimeUnix"
               "), lat AS ("
               "  SELECT ServiceName AS svc, "
               "    Timestamp >= now() - INTERVAL " w-sec " SECOND AS is_curr, "
               "    round(quantile(0.95)(Duration)/1e6, 2) AS p95_ms, "
               "    countIf(SpanAttributes['latency.category'] IN ('slow','very_slow')) AS slow_spans, "
               "    countIf(StatusCode IN ('STATUS_CODE_ERROR','Error')) AS err_spans, "
               "    minIf(Timestamp, SpanAttributes['latency.category'] IN ('slow','very_slow') OR StatusCode IN ('STATUS_CODE_ERROR','Error')) AS onset "
               "  FROM otel.otel_traces "
               "  WHERE Timestamp >= now() - INTERVAL " (* 2 w-sec) " SECOND "
               "    AND SpanKind IN ('SPAN_KIND_SERVER','SPAN_KIND_CONSUMER','Server','Consumer') "
               svc-trace-cond ns-trace-cond node-trace-cond
               "  GROUP BY svc, is_curr"
               "), c_agg AS ("
               "  SELECT svc, "
               "    sumIf(inc, is_curr) AS curr_calls, sumIf(inc, NOT is_curr) AS prev_calls, "
               "    sumIf(inc, is_curr AND st IN ('STATUS_CODE_ERROR','Error')) AS curr_errs, "
               "    sumIf(inc, NOT is_curr AND st IN ('STATUS_CODE_ERROR','Error')) AS prev_errs "
               "  FROM calls GROUP BY svc"
               "), l_agg AS ("
               "  SELECT svc, "
               "    maxIf(p95_ms, is_curr) AS curr_p95_ms, maxIf(p95_ms, NOT is_curr) AS prev_p95_ms, "
               "    sumIf(slow_spans, is_curr) AS slow_spans, sumIf(err_spans, is_curr) AS err_spans, "
               "    minIf(onset, is_curr AND onset > toDateTime64(0, 9)) AS onset "
               "  FROM lat GROUP BY svc"
               ") "
               "SELECT coalesce(nullIf(c.svc,''), l.svc) AS service, "
               "  round(ifNull(c.curr_calls,0) / " w-sec ", 3) AS req_per_sec, "
               "  round(ifNull(c.prev_calls,0) / " w-sec ", 3) AS prev_req_per_sec, "
               "  round(100.0 * ifNull(c.curr_errs,0) / nullIf(ifNull(c.curr_calls,0), 0), 2) AS err_pct, "
               "  round(100.0 * ifNull(c.prev_errs,0) / nullIf(ifNull(c.prev_calls,0), 0), 2) AS prev_err_pct, "
               "  l.curr_p95_ms AS p95_ms, l.prev_p95_ms AS prev_p95_ms, "
               "  ifNull(l.slow_spans, 0) AS slow_spans, ifNull(l.err_spans, 0) AS err_spans, "
               "  toString(l.onset, 'UTC') AS onset_utc "
               "FROM c_agg AS c FULL OUTER JOIN l_agg AS l ON c.svc = l.svc "
               "WHERE coalesce(nullIf(c.svc,''), l.svc) != '' "
               "ORDER BY err_spans DESC, slow_spans DESC, req_per_sec DESC LIMIT 10")
          red-rows (or (query-clickhouse-window token red-sql from-ms now-ms) [])

          ;; 3. Top slow/error representative traces + correlated log counts
          traces-sql
          (str "WITH reps AS ("
               "  SELECT Timestamp, ServiceName AS service, SpanName AS operation, "
               "    round(Duration/1e6, 2) AS duration_ms, StatusCode AS status, "
               "    SpanAttributes['latency.category'] AS latency_category, "
               "    ResourceAttributes['service.version'] AS version, "
               "    ResourceAttributes['k8s.namespace.name'] AS namespace, "
               "    coalesce(nullIf(ResourceAttributes['k8s.node.name'],''), ResourceAttributes['host.name']) AS node, "
               "    TraceId AS trace_id "
               "  FROM otel.otel_traces "
               "  WHERE Timestamp >= now() - INTERVAL " w-sec " SECOND "
               "    AND (SpanAttributes['latency.category'] IN ('slow','very_slow') OR StatusCode IN ('STATUS_CODE_ERROR','Error')) "
               svc-trace-cond ns-trace-cond node-trace-cond
               "  ORDER BY (StatusCode IN ('STATUS_CODE_ERROR','Error')) DESC, Duration DESC LIMIT 5"
               "), log_cnt AS ("
               "  SELECT TraceId AS trace_id, count() AS log_count "
               "  FROM otel.otel_logs "
               "  WHERE Timestamp >= now() - INTERVAL " (+ w-sec 1800) " SECOND "
               "    AND TraceId IN (SELECT trace_id FROM reps) "
               "  GROUP BY TraceId"
               ") "
               "SELECT toString(r.Timestamp, 'UTC') AS timestamp_utc, r.service, r.operation, r.duration_ms, "
               "  r.status, r.latency_category, r.version, r.namespace, r.node, r.trace_id, "
               "  ifNull(l.log_count, 0) AS matching_logs "
               "FROM reps AS r LEFT JOIN log_cnt AS l ON r.trace_id = l.trace_id "
               "ORDER BY (r.status IN ('STATUS_CODE_ERROR','Error')) DESC, r.duration_ms DESC")
          trace-rows (->> (or (query-clickhouse-window token traces-sql from-ms now-ms) [])
                          (mapv (fn [t]
                                  (assoc t
                                         :explore_trace_url (explore-trace-url (:trace_id t) from-ms now-ms)
                                         :explore_logs_url (explore-logs-url (:trace_id t) from-ms now-ms)
                                         :hyperdx_url (hyperdx-trace-url (:trace_id t) from-ms now-ms)))))

          ;; 4. Dependency graph failures / top edges
          deps-sql
          (str "WITH reqs AS ("
               "  SELECT Attributes['client'] AS client, Attributes['server'] AS server, MetricName, "
               "    toFloat64(if(argMax(Value,TimeUnix)>=argMin(Value,TimeUnix), argMax(Value,TimeUnix)-argMin(Value,TimeUnix), argMax(Value,TimeUnix))) AS inc "
               "  FROM otel.otel_metrics_sum "
               "  WHERE MetricName IN ('traces_service_graph_request_total','traces_service_graph_request_failed_total') "
               "    AND TimeUnix >= now() - INTERVAL " w-sec " SECOND "
               (if service (str " AND (Attributes['client'] = " (sql-lit service) " OR Attributes['server'] = " (sql-lit service) ")") "")
               "  GROUP BY client, server, MetricName, Attributes, StartTimeUnix"
               ") "
               "SELECT client, server, "
               "  round(sumIf(inc, MetricName='traces_service_graph_request_total'), 0) AS calls, "
               "  round(sumIf(inc, MetricName='traces_service_graph_request_failed_total'), 0) AS failed, "
               "  round(100.0 * sumIf(inc, MetricName='traces_service_graph_request_failed_total') / nullIf(sumIf(inc, MetricName='traces_service_graph_request_total'), 0), 2) AS err_pct "
               "FROM reqs GROUP BY client, server HAVING calls > 0 OR failed > 0 "
               "ORDER BY failed DESC, calls DESC LIMIT 8")
          dep-rows (or (query-clickhouse-window token deps-sql from-ms now-ms) [])

          ;; 5. Restarts / OOM / CFS throttling
          restarts-sql
          (str "SELECT Attributes['namespace'] AS namespace, Attributes['pod'] AS pod, Attributes['container'] AS container, "
               "  round(sum(toFloat64(if(argMax(Value,TimeUnix)>=argMin(Value,TimeUnix), argMax(Value,TimeUnix)-argMin(Value,TimeUnix), argMax(Value,TimeUnix)))), 0) AS restarts "
               "FROM otel.otel_metrics_sum "
               "WHERE ServiceName='kube-state-metrics' AND MetricName='kube_pod_container_status_restarts_total' "
               "  AND TimeUnix >= now() - INTERVAL " w-sec " SECOND "
               (if namespace (str " AND Attributes['namespace'] = " (sql-lit namespace)) "")
               (if node (str " AND (Attributes['namespace'], Attributes['pod']) IN (SELECT Attributes['namespace'], Attributes['pod'] FROM otel.otel_metrics_gauge WHERE ServiceName='kube-state-metrics' AND MetricName='kube_pod_info' AND Attributes['node'] = " (sql-lit node) " AND TimeUnix >= now() - INTERVAL " w-sec " SECOND)") "")
               "GROUP BY namespace, pod, container, StartTimeUnix HAVING restarts > 0 ORDER BY restarts DESC LIMIT 10")
          restart-rows (or (query-clickhouse-window token restarts-sql from-ms now-ms) [])

          throttle-sql
          (str "WITH s AS ("
               "  SELECT Attributes['namespace'] AS ns, Attributes['pod'] AS pod, MetricName, "
               "    toFloat64(if(argMax(Value,TimeUnix)>=argMin(Value,TimeUnix), argMax(Value,TimeUnix)-argMin(Value,TimeUnix), argMax(Value,TimeUnix))) AS inc "
               "  FROM otel.otel_metrics_sum "
               "  WHERE ServiceName='kubelet-cadvisor' AND MetricName IN ('container_cpu_cfs_throttled_periods_total','container_cpu_cfs_periods_total') "
               "    AND Attributes['namespace'] != '' AND TimeUnix >= now() - INTERVAL " w-sec " SECOND "
               (if namespace (str " AND Attributes['namespace'] = " (sql-lit namespace)) "")
               (if node (str " AND (Attributes['namespace'], Attributes['pod']) IN (SELECT Attributes['namespace'], Attributes['pod'] FROM otel.otel_metrics_gauge WHERE ServiceName='kube-state-metrics' AND MetricName='kube_pod_info' AND Attributes['node'] = " (sql-lit node) " AND TimeUnix >= now() - INTERVAL " w-sec " SECOND)") "")
               "  GROUP BY ns, pod, MetricName, Attributes['id'], StartTimeUnix"
               ") "
               "SELECT ns AS namespace, pod, "
               "  round(100.0 * sumIf(inc, MetricName='container_cpu_cfs_throttled_periods_total') / nullIf(sumIf(inc, MetricName='container_cpu_cfs_periods_total'), 0), 1) AS throttled_pct "
               "FROM s GROUP BY ns, pod HAVING sumIf(inc, MetricName='container_cpu_cfs_periods_total') > 100 AND throttled_pct >= 10 "
               "ORDER BY throttled_pct DESC LIMIT 8")
          throttle-rows (or (query-clickhouse-window token throttle-sql from-ms now-ms) [])

          ;; 6. Releases / service.version transitions
          versions-sql
          (str "SELECT ServiceName AS service, "
               "  if(ResourceAttributes['service.version']!='', ResourceAttributes['service.version'], '(unversioned)') AS version, "
               "  toString(min(Timestamp), 'UTC') AS first_seen_utc, count() AS spans "
               "FROM otel.otel_traces "
               "WHERE Timestamp >= now() - INTERVAL " (* 2 w-sec) " SECOND "
               svc-trace-cond ns-trace-cond node-trace-cond
               "GROUP BY service, version ORDER BY first_seen_utc DESC LIMIT 10")
          version-rows (or (query-clickhouse-window token versions-sql from-ms now-ms) [])

          ;; 7. Workload CPU delta (sanitized otel.profile_cpu_by_workload)
          cpu-sql
          (str "WITH rows AS ("
               "  SELECT node, k8s_namespace AS ns, workload, bucket >= now() - INTERVAL " w-sec " SECOND AS is_curr, "
               "    bucket, estimated_cpu_seconds AS cpu, sample_count AS n, trace_linked_rows AS tl, span_linked_rows AS sl "
               "  FROM otel.profile_cpu_by_workload "
               "  WHERE sample_source='ebpf' AND bucket >= now() - INTERVAL " (* 2 w-sec) " SECOND "
               "    AND k8s_namespace != '' AND workload != '' "
               (if service (str " AND (service_name = " (sql-lit service) " OR workload = " (sql-lit service) ")") "")
               (if namespace (str " AND k8s_namespace = " (sql-lit namespace)) "")
               (if node (str " AND node = " (sql-lit node)) "")
               "), nm AS ("
               "  SELECT node, uniqExactIf(bucket, NOT is_curr) AS pm, uniqExactIf(bucket, is_curr) AS cm FROM rows GROUP BY node"
               ") "
               "SELECT r.node AS node, r.ns AS namespace, r.workload AS workload, "
               "  round(1000.0 * sumIf(r.cpu, NOT r.is_curr) / nullIf(60.0 * any(nm.pm), 0), 1) AS prev_mcpu, "
               "  round(1000.0 * sumIf(r.cpu, r.is_curr) / nullIf(60.0 * any(nm.cm), 0), 1) AS curr_mcpu, "
               "  round((1000.0 * sumIf(r.cpu, r.is_curr) / nullIf(60.0 * any(nm.cm), 0)) - ifNull(1000.0 * sumIf(r.cpu, NOT r.is_curr) / nullIf(60.0 * any(nm.pm), 0), 0), 1) AS delta_mcpu, "
               "  sumIf(r.sl, r.is_curr) AS span_linked_rows, "
               "  multiIf(sumIf(r.sl, r.is_curr)>0, 'exact_span_linked', sumIf(r.tl, r.is_curr)>0, 'trace_linked_only', 'same_workload_and_time_unlinked') AS correlation_confidence "
               "FROM rows AS r INNER JOIN nm ON r.node = nm.node "
               "GROUP BY r.node, r.ns, r.workload "
               "HAVING sumIf(r.n, r.is_curr) >= 20 AND delta_mcpu >= 30 "
               "ORDER BY delta_mcpu DESC LIMIT 5")
          cpu-rows (or (query-clickhouse-window token cpu-sql from-ms now-ms) [])

          ;; Deterministic ranked causes (explicitly separated from impact)
          failing-deps (filterv #(pos? (or (:failed %) 0)) dep-rows)
          multi-ver-svcs (->> version-rows (group-by :service) (filter #(> (count (val %)) 1)) keys vec)
          causes (cond-> []
                   (seq failing-deps)
                   (conj {:rank 1
                          :category "dependency_failure"
                          :confidence "high"
                          :summary (format "Failing dependency edge %s -> %s (%s failed / %s calls)"
                                           (:client (first failing-deps)) (:server (first failing-deps))
                                           (:failed (first failing-deps)) (:calls (first failing-deps)))})
                   (seq restart-rows)
                   (conj {:rank 2
                          :category "container_restarts"
                          :confidence "high"
                          :summary (format "Container restarts in window: %s/%s (+%s)"
                                           (:namespace (first restart-rows)) (:pod (first restart-rows))
                                           (:restarts (first restart-rows)))})
                   (seq throttle-rows)
                   (conj {:rank 3
                          :category "cpu_cfs_throttling"
                          :confidence "medium"
                          :summary (format "CPU CFS throttling on %s/%s (%.1f%% throttled)"
                                           (:namespace (first throttle-rows)) (:pod (first throttle-rows))
                                           (double (:throttled_pct (first throttle-rows))))})
                   (seq cpu-rows)
                   (conj {:rank 4
                          :category "workload_cpu_surge"
                          :confidence (if (pos? (or (:span_linked_rows (first cpu-rows)) 0)) "high" "medium_approx_unlinked")
                          :summary (format "Workload CPU delta on %s/%s (%s): +%.1f mCPU (%s)"
                                           (:namespace (first cpu-rows)) (:workload (first cpu-rows))
                                           (:node (first cpu-rows)) (double (:delta_mcpu (first cpu-rows)))
                                           (:correlation_confidence (first cpu-rows)))})
                   (seq multi-ver-svcs)
                   (conj {:rank 5
                          :category "release_transition"
                          :confidence "medium"
                          :summary (format "Multiple service.version values observed in window for: %s"
                                           (str/join ", " multi-ver-svcs))}))
          ranked-causes (mapv (fn [idx c] (assoc c :rank (inc idx))) (range) causes)
          degraded-nodes (filterv #(not= "OK" (:status %)) (:profiler_nodes coverage))
          top-trace (first trace-rows)
          links {:incident_landing (incident-dashboard-url {:service service :namespace namespace :node node
                                                            :trace-id (:trace_id top-trace) :from-ms from-ms :to-ms now-ms})
                 :cpu_profiles (cpu-dashboard-url (or node (:node top-trace)))
                 :correlation_health (correlation-dashboard-url)
                 :top_trace_waterfall (when top-trace (:explore_trace_url top-trace))
                 :top_trace_logs (when top-trace (:explore_logs_url top-trace))
                 :top_trace_hyperdx (when top-trace (:hyperdx_url top-trace))}
          next-check (cond
                       (seq degraded-nodes)
                       (str "task ctl -- coverage && kubectl -n observability logs -l app.kubernetes.io/name=otel-profiler --field-selector spec.nodeName=" (:node (first degraded-nodes)) " --tail=100")
                       top-trace
                       (str "Inspect TraceId " (:trace_id top-trace) " in Explore/HyperDX and check logs for " (:service top-trace))
                       :else
                       "task ctl -- cpu && task ctl -- coverage")
          recovery-criteria
          ["Error rate returns to <= baseline (<1% or 0 errors across two consecutive 5m windows)"
           "p95 latency returns within baseline and rolling latency stops tagging slow/very_slow spans"
           "Zero new container restarts/OOMs and all 8/8 Talos nodes reporting fresh eBPF profile coverage"]
          bundle {:scope {:service (or service "ALL")
                          :namespace (or namespace "ALL")
                          :node (or node "ALL")
                          :window_min window-min}
                  :impact {:red red-rows :representative_traces trace-rows}
                  :context {:versions version-rows :dependencies dep-rows
                            :restarts restart-rows :throttling throttle-rows :cpu_deltas cpu-rows}
                  :ranked_causes ranked-causes
                  :evidence_quality {:signals (:signals coverage)
                                     :degraded_profiler_nodes (mapv :node degraded-nodes)
                                     :profiles_span_linked (boolean (some #(pos? (or (:span_linked_rows %) 0)) cpu-rows))}
                  :links links
                  :next_check next-check
                  :recovery_criteria recovery-criteria}]
      (if as-json
        (println (json/generate-string bundle))
        (do
          (println)
          (println (ansi blue (format "=== Incident Triage (window=%dm · service=%s · ns=%s · node=%s) ==="
                                      window-min (or service "ALL") (or namespace "ALL") (or node "ALL"))))
          (println)
          (println (ansi blue "1. Affected Services & User Impact (RED vs preceding window):"))
          (if (seq red-rows)
            (doseq [{:keys [service req_per_sec prev_req_per_sec err_pct p95_ms prev_p95_ms slow_spans err_spans onset_utc]} (take 6 red-rows)]
              (println (format "  %-20s rps=%.2f (prev %.2f)  err=%.2f%% (%d err spans)  p95=%sms (prev %sms)  slow=%d  onset=%s"
                               service (double (or req_per_sec 0)) (double (or prev_req_per_sec 0))
                               (double (or err_pct 0)) (or err_spans 0)
                               (or p95_ms "—") (or prev_p95_ms "—") (or slow_spans 0) (or onset_utc "—"))))
            (println "  No server/consumer RED telemetry matched the selected scope in this window."))
          (println)
          (println (ansi blue "2. Node / Release Observations:"))
          (if (seq version-rows)
            (doseq [{:keys [service version first_seen_utc spans]} (take 6 version-rows)]
              (println (format "  %-20s version=%-22s first_seen=%s  spans=%d" service version first_seen_utc spans)))
            (println "  No service.version observations in window."))
          (println)
          (println (ansi blue "3. Ranked Likely Causes (separated from symptoms/impact):"))
          (if (seq ranked-causes)
            (doseq [{:keys [rank category confidence summary]} ranked-causes]
              (println (format "  #%d [%s | %s] %s" rank category confidence summary)))
            (println "  No dominant automated cause met thresholds — inspect representative traces and logs below."))
          (println)
          (println (ansi blue "4. Representative Slow / Failed Traces & Correlated Logs:"))
          (if (seq trace-rows)
            (doseq [{:keys [service operation duration_ms status latency_category trace_id matching_logs explore_trace_url explore_logs_url hyperdx_url]} trace-rows]
              (println (format "  %s :: %s  %.1fms  status=%s  cat=%s  logs=%d  trace=%s"
                               service operation (double (or duration_ms 0)) status (or latency_category "—") matching_logs trace_id))
              (println (format "    Waterfall: %s" explore_trace_url))
              (println (format "    Logs:      %s" explore_logs_url))
              (println (format "    HyperDX:   %s" hyperdx_url)))
            (println "  No slow/very_slow or Error spans observed in this window."))
          (println)
          (println (ansi blue "5. Evidence Quality & Uncertainty:"))
          (doseq [{:keys [signal status age_sec rows_15m]} (:signals coverage)]
            (println (format "  %-10s %-8s rows_15m=%-10s age=%s"
                             signal status (or rows_15m 0) (if (nil? age_sec) "none" (str age_sec "s")))))
          (when (seq degraded-nodes)
            (println (ansi yellow (str "  ⚠ Degraded/missing eBPF profiler nodes: " (str/join ", " (map :node degraded-nodes))))))
          (when (and (seq cpu-rows) (not (:profiles_span_linked (:evidence_quality bundle))))
            (println (ansi yellow "  ℹ CPU deltas are same-workload/time overlap (0 span-linked profile rows).")))
          (println)
          (println (ansi blue "6. Direct Links & Next Check:"))
          (println (str "  Incident landing:   " (:incident_landing links)))
          (println (str "  CPU profiles:       " (:cpu_profiles links)))
          (println (str "  Correlation health: " (:correlation_health links)))
          (println (str "  Next check:         " next-check))
          (println)
          (println (ansi blue "7. Recovery Verification Criteria:"))
          (doseq [c recovery-criteria]
            (println (str "  - " c)))
          (println))))
    (System/exit 0)))

(defn help-text []
  (str/join
   "\n"
   ["Usage: aetherctl.bb <command>"
    ""
    "Commands:"
    "  cpu [--json]       Rank sustained workload CPU increases across nodes (with dashboard links)"
    "  coverage [--json]  Summarize 4-signal freshness, Talos profiler coverage, and collector health"
    "  triage [flags]     Cross-signal incident triage (--service, --namespace, --node, --window-min, --json)"
    "  status             Show cluster and ops health status"
    "  backups            Show backup health and recent operations"
    "  help               Show this help text"]))

(defn -main [& args]
  (let [cmd (first args)]
    (cond
      (or (nil? cmd) (= cmd "help") (= cmd "--help") (= cmd "-h"))
      (do
        (println (help-text))
        (System/exit 0))

      (= cmd "cpu")
      (if (or (= args ["cpu"]) (= args ["cpu" "--json"]))
        (cpu-command (get-grafana-token) (= (second args) "--json"))
        (do (binding [*out* *err*] (println "Usage: task ctl -- cpu [--json]"))
            (System/exit 1)))

      (= cmd "coverage")
      (if (or (= args ["coverage"]) (= args ["coverage" "--json"]))
        (coverage-command (get-grafana-token) (= (second args) "--json"))
        (do (binding [*out* *err*] (println "Usage: task ctl -- coverage [--json]"))
            (System/exit 1)))

      (= cmd "triage")
      (triage-command (get-grafana-token) (rest args))

      (= cmd "status")
      (status-command (get-grafana-token))

      (= cmd "backups")
      (backups-command (get-grafana-token))

      :else
      (do
        (binding [*out* *err*]
          (println (ansi red (str "✗ Unknown command: " cmd)))
          (println)
          (println (help-text)))
        (System/exit 1)))))

(apply -main *command-line-args*)
