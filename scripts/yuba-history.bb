#!/usr/bin/env bb
(ns yuba-history
  (:require [babashka.fs :as fs]
            [babashka.process :as proc]))

(def root (-> *file* fs/absolutize fs/parent fs/parent))
(def reader ".agents/skills/investigate-aether/scripts/grafana-read.bb")

(defn trace-query [id]
  (str "SELECT Timestamp, Body, LogAttributes, SpanId FROM otel.otel_logs
        WHERE ServiceName='yuba' AND LogAttributes['repo']='aether'
          AND Timestamp > now()-INTERVAL 119 DAY AND TraceId='" id "'
        ORDER BY Timestamp LIMIT 500"))

(defn summary-query [hours]
  (str "SELECT
  Body AS event,
  LogAttributes['stack'] AS stack,
  LogAttributes['mode'] AS mode,
  LogAttributes['runner'] AS runner,
  LogAttributes['outcome'] AS outcome,
  coalesce(nullIf(LogAttributes['reason'],''),LogAttributes['phase']) AS reason,
  count() AS events,
  uniqExactIf(TraceId,TraceId!='') AS traces,
  quantileExact(0.5)(toUInt64OrZero(LogAttributes['duration_ms'])) AS p50_ms,
  quantileExact(0.95)(toUInt64OrZero(LogAttributes['duration_ms'])) AS p95_ms,
  round(sum(toUInt64OrZero(LogAttributes['duration_ms']))/60000,2) AS minutes,
  argMax(TraceId,Timestamp) AS latest_trace,
  argMax(LogAttributes['ci.job'],Timestamp) AS latest_job
FROM otel.otel_logs
WHERE Timestamp > now()-INTERVAL " hours " HOUR AND ServiceName='yuba' AND LogAttributes['repo']='aether'
GROUP BY event,stack,mode,runner,outcome,reason
ORDER BY events DESC, minutes DESC LIMIT 500"))

(defn query [arg]
  (cond
    (re-matches #"[0-9a-f]{32}" arg) (trace-query arg)
    (and (re-matches #"[1-9][0-9]{0,2}" arg) (<= (parse-long arg) 720))
    (summary-query arg)))

(let [args *command-line-args*
      sql (when (<= (count args) 1) (query (or (first args) "24")))]
  (when-not sql
    (binding [*out* *err*]
      (println "usage: bb scripts/yuba-history.bb [1-720 hours | lowercase trace ID]"))
    (System/exit 64))
  (System/exit (:exit @(proc/process ["bb" reader "sql" sql] {:dir (str root) :inherit true}))))
