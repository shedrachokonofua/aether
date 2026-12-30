#!/usr/bin/env bb
(ns ci-yuba-apply
  (:require [babashka.fs :as fs]
            [babashka.http-client :as http]
            [babashka.process :as proc]
            [cheshire.core :as json]
            [clojure.string :as str])
  (:import [java.time Instant]))

(def endpoint (or (System/getenv "YUBA_OTLP_ENDPOINT") "https://otel.home.shdr.ch"))
(def audit-dir (fs/path (System/getenv "HOME") ".local/state/yuba"))
(defn warn [msg] (binding [*out* *err*] (println msg)))

;; Source credentials and run Yuba in the same child. The parent receives only
;; the exit code and the last phase, never credential exports or command output.
;; Check the release-pin files before any apply, and check the Molecule artifact
;; manifest whenever k8s-apps has unapplied changes to daimyo.tf,
;; daimyo_release.tf, config/daimyo-molecule-artifact.json, or ci-molecule-pin.sh
;; (or when its ledger SHA is missing/unknown), closing the push-diff gap where a
;; later unrelated push catches up k8s-apps.
(def run-script
  "set -euo pipefail
   mark_phase() { printf '%s' \"$1\" > \"$YUBA_PHASE_FILE\"; }
   source scripts/ci-yuba-env.sh
   mark_phase status
   status_file=\"$(dirname \"$YUBA_PHASE_FILE\")/status.out\"
   yuba status --why | tee \"$status_file\"
   mark_phase release-pins
   bb scripts/ci-yuba-release-pins.bb
   mark_phase molecule-pin
   mainline_sha=\"$(awk '$1 == \"k8s-apps\" { print $3; exit }' \"$status_file\")\"
   if [[ ! \"$mainline_sha\" =~ ^[0-9a-f]{7,40}$ ]] || ! git diff --quiet \"$mainline_sha..HEAD\" -- tofu/k8s-apps/daimyo.tf tofu/k8s-apps/daimyo_release.tf config/daimyo-molecule-artifact.json scripts/ci-molecule-pin.sh 2>/dev/null; then
     if command -v crane >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
       bash scripts/ci-molecule-pin.sh
     else
       sh scripts/ci-nix-run.sh bash crane gnutar jq coreutils -- bash scripts/ci-molecule-pin.sh
     fi
   fi
   mark_phase apply
   yuba apply --local --changed --skip-local --defer-wip --wait-lease 10m --yes")

(defn run-job [audit-file]
  (fs/with-temp-dir [dir {}]
    (let [marker (str (fs/path dir "phase"))
          env {"YUBA_PHASE_FILE" marker "YUBA_AUDIT_FILE" audit-file
               "YUBA_OTLP_ENDPOINT" endpoint}
          result @(proc/process ["bash" "-c" run-script] {:inherit true :extra-env env})]
      [(if (fs/exists? marker) (slurp marker) "bootstrap") (:exit result)])))

(defn attributes [m]
  (for [[k v] m :when (some? v)]
    {:key (name k) :value {:stringValue (str v)}}))

(defn export! [event]
  (let [record {:timeUnixNano (str (System/currentTimeMillis) "000000")
                :body {:stringValue "yuba.ci_job"}
                :attributes (attributes (:attributes event))}
        batch {:resourceLogs [{:resource {:attributes (attributes {:service.name "yuba"})}
                               :scopeLogs [{:scope {:name "aether.ci"} :logRecords [record]}]}]}]
    (http/post (str (str/replace endpoint #"/+$" "") "/v1/logs")
               {:client (http/client {:follow-redirects :never :connect-timeout 3000})
                :timeout 3000 :headers {"Content-Type" "application/json"}
                :body (json/generate-string batch)})))

(defn report! [file event]
  (let [line (json/generate-string event)]
    (println line)
    (try
      (when-not (fs/exists? file)
        (fs/create-file file {:posix-file-permissions "rw-------"}))
      (spit file (str line "\n") :append true)
      (catch Exception _ (warn "warning: Yuba audit write failed"))))
  (when-not (str/blank? endpoint)
    (try (export! event)
         (catch Exception _ (warn "warning: Yuba job telemetry export failed")))))

(defn -main []
  (let [started (Instant/now)
        file (str (fs/path audit-dir (str "aether-" (subs (str started) 0 7) ".jsonl")))]
    (try (fs/create-dirs audit-dir {:posix-file-permissions "rwx------"})
         (catch Exception _ (warn "warning: Yuba audit directory unavailable")))
    (let [[phase rc] (run-job file)
          deferred? (and (= phase "apply") (= rc 2))
          finished (Instant/now)]
      (report! file
               {:event "ci_job" :started_at (str started) :finished_at (str finished)
                :attributes {:repo "aether" :phase phase :exit_code rc
                             :outcome (cond (zero? rc) "success" deferred? "deferred" :else "failed")
                             :duration_ms (- (.toEpochMilli finished) (.toEpochMilli started))
                             :ci.job (System/getenv "CI_JOB_ID")
                             :ci.pipeline (System/getenv "CI_PIPELINE_ID")
                             :ci.user (System/getenv "GITLAB_USER_LOGIN")
                             :sha (System/getenv "CI_COMMIT_SHA")}})
      ;; GitLab allows exit 2 exclusively for Yuba WIP deferrals.
      (if (and (= rc 2) (not deferred?)) 1 rc))))

(System/exit (-main))
