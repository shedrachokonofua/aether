#!/usr/bin/env bb
;; Unit tests for build-budget-controller.bb (run with `bb build-budget-controller-test.bb`).

(ns build-budget-controller-test
  (:require [babashka.fs :as fs]
            [cheshire.core :as json]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing run-tests]]))

(load-file (str (fs/path (fs/parent *file*) "build-budget-controller.bb")))

(require '[build-budget-controller :as c])

(def green-local
  {:ok? true :cpu-psi-avg10 4.2 :mem-available-gib 14.0 :disk-free-gib 210.0
   :io-full-avg60 1.5})

(def green-metrics
  {:ok? true :neo-cpu-psi-pct 8.5 :etcd-fsync-p99-ms 6.2})

(defn running-state [heavy]
  {:ok? true :light 2 :medium 1 :heavy heavy :unattributed 0})

(defn run-ticks
  "Fold 15 s ticks over decide-budget, passing state on as run-tick! does.
  Each tick overrides :local, :metrics, or :running."
  [state ticks]
  (rest
   (reductions
    (fn [prev [i {:keys [local metrics running]}]]
      (c/decide-budget {:heavy (get-in prev [:limits :heavy])
                        :medium (get-in prev [:limits :medium])
                        :signals (:signals prev)
                        :calm-since-ms (:calm-since-ms prev)}
                       {:local (merge green-local local)
                        :metrics (merge green-metrics metrics)
                        :running (merge (running-state 4) running)
                        :now-ms (* 15000 i)}
                       {}))
    {:limits {:heavy (:heavy state) :medium (:medium state 4)}
     :calm-since-ms 0}
    (map-indexed vector ticks))))

(defn psi [sample-at pct]
  {:metrics {:neo-psi-sample-at sample-at :neo-cpu-psi-pct pct}})

(defn etcd [sample-at p99-ms]
  {:metrics {:etcd-fsync-sample-at sample-at :etcd-fsync-p99-ms p99-ms}})

(defn heavies [results] (mapv #(get-in % [:limits :heavy]) results))
(defn mediums [results] (mapv #(get-in % [:limits :medium]) results))

(deftest emergency-brake-is-immediate
  (testing "low memory brakes on the first reading and on every tick"
    (let [low {:local {:mem-available-gib 4.8}}
          rs (run-ticks {:heavy 4} [low low low])]
      (is (= [2 1 1] (heavies rs)))
      (is (= [2 2 2] (mediums rs)))
      (is (every? #(= :emergency (:mode %)) rs))
      (is (= 6 (:cargo-jobs (first rs))))
      (is (str/starts-with? (first (:reasons (first rs))) "build_stack_mem_low:"))))

  (testing "low disk brakes on the first reading"
    (let [[r] (run-ticks {:heavy 2} [{:local {:disk-free-gib 72.5}}])]
      (is (= :emergency (:mode r)))
      (is (= 1 (get-in r [:limits :heavy])))
      (is (str/starts-with? (first (:reasons r)) "build_stack_disk_low:"))))

  (testing "low memory brakes even when remote metrics are unreachable"
    (let [[r] (run-ticks {:heavy 2} [{:local {:mem-available-gib 3.0}
                                      :metrics {:ok? false :reason "metrics_unreachable"}}])]
      (is (= :emergency (:mode r)))
      (is (= 1 (get-in r [:limits :heavy]))))))

(deftest brake-needs-two-new-bad-samples
  (testing "one bad sample read on many ticks never brakes"
    (let [rs (run-ticks {:heavy 4} (repeat 6 (psi "t1" 60.0)))]
      (is (= [4 4 4 4 4 4] (heavies rs)))
      (is (= [4 4 4 4 4 4] (mediums rs)))
      (is (every? #(= :hold (:mode %)) rs))))

  (testing "from the second bad sample on, each new sample lowers heavy by 1, once"
    (let [rs (run-ticks {:heavy 4} [(psi "t1" 60.0) (psi "t1" 60.0)
                                    (psi "t2" 60.0) (psi "t2" 60.0)
                                    (psi "t3" 60.0) (psi "t3" 60.0)])]
      (is (= [4 4 3 3 2 2] (heavies rs)))
      (is (= [4 4 3 3 2 2] (mediums rs)))
      (is (= [:hold :hold :brake :hold :brake :hold] (mapv :mode rs)))
      (is (str/starts-with? (first (:reasons (nth rs 2))) "neo_cpu_psi_high:"))))

  (testing "a good sample between two bad ones resets the count"
    (is (= [4 4 4] (heavies (run-ticks {:heavy 4} [(psi "t1" 60.0) (psi "t2" 5.0) (psi "t3" 60.0)])))))

  (testing "a failed query between two bad samples does not reset the count"
    (is (= [2 2 1] (heavies (run-ticks {:heavy 2} [(psi "t1" 60.0)
                                                   {:metrics {:ok? false :reason "metrics_unreachable"}}
                                                   (psi "t2" 60.0)])))))

  (testing "one bad sample from each signal is not two in a row"
    (is (= [4 4] (heavies (run-ticks {:heavy 4} [(merge-with merge (psi "t1" 60.0) (etcd "e1" 5.0))
                                                 (merge-with merge (psi "t2" 5.0) (etcd "e2" 40.0))])))))

  (testing "etcd fsync p99 over 25 ms brakes under the same rule"
    (let [rs (run-ticks {:heavy 4} [(etcd "e1" 31.4) (etcd "e2" 31.4)])]
      (is (= [4 3] (heavies rs)))
      (is (str/starts-with? (first (:reasons (last rs))) "etcd_fsync_p99_high:"))))

  (testing "a confirmed brake still applies while the Docker socket is unavailable"
    (let [down {:running {:ok? false :reason "docker_socket_error"}}
          rs (run-ticks {:heavy 2} [(merge (etcd "e1" 40.0) down) (merge (etcd "e2" 40.0) down)])]
      (is (= [2 1] (heavies rs)))
      (is (= :fail-safe (:mode (last rs))))))

  (testing "readings without a sample time still brake"
    (is (= [4 3] (heavies (run-ticks {:heavy 4} [(psi nil 60.0) (psi nil 60.0)])))))

  (testing "neo CPU PSI threshold is 35%"
    (is (= [4 4 4] (heavies (run-ticks {:heavy 4} [(psi "t1" 34.9) (psi "t2" 34.9) (psi "t3" 34.9)]))))
    (is (= [4 3] (heavies (run-ticks {:heavy 4} [(psi "t1" 35.1) (psi "t2" 35.1)]))))))

(deftest io-pressure-only-blocks-scale-up
  (let [step (fn [io-full heavy medium]
               (c/decide-budget {:heavy heavy :medium medium :calm-since-ms 0}
                                {:local (assoc green-local :io-full-avg60 io-full)
                                 :metrics green-metrics
                                 :running (running-state heavy)
                                 :now-ms 600000}
                                {}))]
    (testing "over 20% keeps every limit where it is"
      (doseq [[heavy medium] [[4 4] [2 4] [2 2] [1 3]]]
        (let [r (step 95.0 heavy medium)]
          (is (= :hold (:mode r)))
          (is (= [heavy medium] [(get-in r [:limits :heavy]) (get-in r [:limits :medium])])))))
    (testing "names itself as the reason"
      (is (= ["scale_up_blocked:io_full_avg60:69.7%>20.0%"] (:reasons (step 69.7 2 4))))
      (is (= ["scale_up_blocked:io_psi_unavailable"] (:reasons (step nil 2 4)))))
    (testing "at or under 20% scale-up proceeds"
      (let [r (step 20.0 2 2)]
        (is (= :scale-up (:mode r)))
        (is (= 3 (get-in r [:limits :heavy])))
        (is (= 4 (get-in r [:limits :medium])))))
    (testing "io block clears calm cooldown so recovery must earn a fresh 60s window"
      (let [blocked (step 69.7 2 2)
            recovered (c/decide-budget {:heavy (get-in blocked [:limits :heavy])
                                        :medium (get-in blocked [:limits :medium])
                                        :calm-since-ms (:calm-since-ms blocked)}
                                       {:local (assoc green-local :io-full-avg60 5.0)
                                        :metrics green-metrics
                                        :running (running-state 2)
                                        :now-ms 615000}
                                       {})]
        (is (nil? (:calm-since-ms blocked)))
        (is (= :hold (:mode recovered)))
        (is (= 2 (get-in recovered [:limits :heavy])))
        (is (= 615000 (:calm-since-ms recovered)))))))

(deftest fail-safe-clamp-on-unreachable-or-stale
  (testing "unreachable metrics clamp 4 -> 2 and preserve cargo_jobs cap at 4 running heavy"
    (let [r (c/decide-budget {:heavy 4 :calm-since-ms 0}
                             {:local green-local
                              :metrics {:ok? false :reason "metrics_unreachable:timeout"}
                              :running (running-state 4)
                              :now-ms 90000}
                             {})]
      (is (= :fail-safe (:mode r)))
      (is (= 2 (get-in r [:limits :heavy])))
      (is (= 6 (:cargo-jobs r)))
      (is (nil? (:calm-since-ms r)))
      (is (= ["metrics_unreachable:timeout"] (:reasons r)))))

  (testing "fail-safe caps cargo_jobs at 8 when running heavy is low or Docker socket is down"
    (let [low-heavy (c/decide-budget {:heavy 4 :calm-since-ms 0}
                                     {:local green-local
                                      :metrics {:ok? false :reason "metrics_unreachable:timeout"}
                                      :running (running-state 2)
                                      :now-ms 90000}
                                     {})
          no-docker (c/decide-budget {:heavy 4 :calm-since-ms 0}
                                     {:local green-local
                                      :metrics green-metrics
                                      :running {:ok? false :reason "docker_socket_error"}
                                      :now-ms 90000}
                                     {})]
      (is (= 8 (:cargo-jobs low-heavy)))
      (is (= 8 (:cargo-jobs no-docker)))))

  (testing "stale metrics do not scale up from 1 while blind"
    (let [r (c/decide-budget {:heavy 1 :calm-since-ms 0}
                             {:local green-local
                              :metrics {:ok? false :reason "neo_psi_stale:age=185s"}
                              :running (running-state 1)
                              :now-ms 90000}
                             {})]
      (is (= :fail-safe (:mode r)))
      (is (= 1 (get-in r [:limits :heavy])))
      (is (= 8 (:cargo-jobs r)))))

  (testing "evaluate-clickhouse-rows flags missing and stale telemetry"
    (is (= {:ok? false :reason "neo_psi_missing"}
           (c/evaluate-clickhouse-rows [] [] 120)))
    (is (= {:ok? false :reason "neo_psi_stale:age=180s"}
           (c/evaluate-clickhouse-rows [{:psi_pct 5.0 :age_s 180 :observed_s 60}] [] 120)))
    (is (= {:ok? false :reason "etcd_fsync_missing"}
           (c/evaluate-clickhouse-rows [{:psi_pct 5.0 :age_s 15 :observed_s 60}] [] 120)))
    (is (= {:ok? false :reason "etcd_fsync_stale:age=200s"}
           (c/evaluate-clickhouse-rows [{:psi_pct 5.0 :age_s 15 :observed_s 60}]
                                       [{:age_s 200 :explicit_bounds [0.01] :bucket_counts [10 0]}]
                                       120)))
    (let [ok (c/evaluate-clickhouse-rows
              [{:psi_pct 9.2 :age_s 20 :observed_s 120}]
              ;; OTel BucketCounts are per-bucket (non-cumulative): delta = [0 80 18 2 0], total = 100.
              ;; p99 target = 99 -> midpoint of (0.016, 0.032] = 24.0 ms.
              [{:start_time_unix "t0" :age_s 15 :temporality 2
                :explicit_bounds [0.004 0.008 0.016 0.032]
                :bucket_counts [100 160 36 4 0]}
               {:start_time_unix "t0" :age_s 45 :temporality 2
                :explicit_bounds [0.004 0.008 0.016 0.032]
                :bucket_counts [100 80 18 2 0]}]
              120)]
      (is (:ok? ok))
      (is (= 9.2 (:neo-cpu-psi-pct ok)))
      (is (< 23.9 (:etcd-fsync-p99-ms ok) 24.1))))

  (testing "cumulative etcd histograms require a matching monotonic baseline from the same series"
    (let [psi [{:psi_pct 9.2 :age_s 20 :observed_s 120}]
          bounds [0.004 0.008 0.016 0.032]
          base {:instance_id "inst-a" :attributes {:node "talos-neo"}
                :start_time_unix "t0" :temporality 2 :explicit_bounds bounds}]
      ;; Missing prior sample fails safe instead of falling back to cumulative totals.
      (is (= {:ok? false :reason "etcd_fsync_no_baseline"}
             (c/evaluate-clickhouse-rows
              psi
              [(assoc base :time_unix "2027-01-02 03:01:00" :age_s 15 :bucket_counts [100 160 36 4 0])]
              120)))
      ;; Non-monotonic reset fails safe instead of emitting raw cumulative counts.
      (is (= {:ok? false :reason "etcd_fsync_no_baseline"}
             (c/evaluate-clickhouse-rows
              psi
              [(assoc base :time_unix "2027-01-02 03:01:00" :age_s 15 :bucket_counts [10 20 5 1 0])
               (assoc base :time_unix "2027-01-02 03:00:30" :age_s 45 :bucket_counts [100 80 18 2 0])]
              120)))
      ;; Shifted StartTimeUnix fails safe when no matching baseline exists.
      (is (= {:ok? false :reason "etcd_fsync_no_baseline"}
             (c/evaluate-clickhouse-rows
              psi
              [(assoc base :start_time_unix "t1" :time_unix "2027-01-02 03:01:00" :age_s 15 :bucket_counts [10 20 5 1 0])
               (assoc base :start_time_unix "t0" :time_unix "2027-01-02 03:00:30" :age_s 45 :bucket_counts [100 80 18 2 0])]
              120)))
      ;; Duplicate timestamp row is skipped, and interleaved foreign series are ignored.
      (let [mixed (c/evaluate-clickhouse-rows
                   psi
                   [(assoc base :time_unix "2027-01-02 03:01:00" :age_s 15 :bucket_counts [100 160 36 4 0])
                    (assoc base :time_unix "2027-01-02 03:01:00" :age_s 15 :bucket_counts [100 160 36 4 0])
                    (assoc base :instance_id "inst-b" :time_unix "2027-01-02 03:00:45" :age_s 30 :bucket_counts [999 999 999 999 0])
                    (assoc base :attributes {:node "talos-neo" :extra "1"} :time_unix "2027-01-02 03:00:40" :age_s 35 :bucket_counts [50 50 50 50 0])
                    (assoc base :time_unix "2027-01-02 03:00:30" :age_s 45 :bucket_counts [100 80 18 2 0])]
                   120)]
        (is (:ok? mixed))
        (is (< 23.9 (:etcd-fsync-p99-ms mixed) 24.1))))))

(deftest scale-up-cooldown-and-saturation-gating
  (testing "holds before 60s calm cooldown completes"
    (let [r (c/decide-budget {:heavy 2 :calm-since-ms 10000}
                             {:local green-local
                              :metrics green-metrics
                              :running (running-state 2)
                              :now-ms 69999}
                             {})]
      (is (= :hold (:mode r)))
      (is (= 2 (get-in r [:limits :heavy])))
      (is (= 10000 (:calm-since-ms r)))))

  (testing "scales up +1 (2 -> 3) after 60s calm window when saturated and resets cooldown"
    (let [r1 (c/decide-budget {:heavy 2 :calm-since-ms 10000}
                              {:local green-local
                               :metrics green-metrics
                               :running (running-state 2)
                               :now-ms 70000}
                              {})
          r2 (c/decide-budget {:heavy (get-in r1 [:limits :heavy])
                               :calm-since-ms (:calm-since-ms r1)}
                              {:local green-local
                               :metrics green-metrics
                               :running (running-state 3)
                               :now-ms 129999}
                              {})
          r3 (c/decide-budget {:heavy (get-in r2 [:limits :heavy])
                               :calm-since-ms (:calm-since-ms r2)}
                              {:local green-local
                               :metrics green-metrics
                               :running (running-state 3)
                               :now-ms 130000}
                              {})]
      (is (= :scale-up (:mode r1)))
      (is (= 3 (get-in r1 [:limits :heavy])))
      (is (= 70000 (:calm-since-ms r1)))
      (is (= :hold (:mode r2)))
      (is (= 3 (get-in r2 [:limits :heavy])))
      (is (= :scale-up (:mode r3)))
      (is (= 4 (get-in r3 [:limits :heavy])))))

  (testing "does NOT scale up when heavy lane is not saturated even after 10 minutes calm"
    (let [r (c/decide-budget {:heavy 2 :calm-since-ms 0}
                             {:local green-local
                              :metrics green-metrics
                              :running (running-state 1)
                              :now-ms 600000}
                             {})]
      (is (= :hold (:mode r)))
      (is (= 2 (get-in r [:limits :heavy]))))))

(deftest light-floor-and-cargo-jobs
  (testing "light reserved floor stays >= 4 even if configured lower"
    (let [r (c/decide-budget {:heavy 2 :calm-since-ms nil}
                             {:local (assoc green-local :mem-available-gib 2.0)
                              :metrics green-metrics
                              :running (running-state 2)
                              :now-ms 1000}
                             {:light-limit 2 :light-floor 4})]
      (is (= 4 (get-in r [:limits :light])))
      (is (= (+ 4 2 1) (get-in r [:limits :concurrent])))))

  (testing "cargo_jobs scales inversely with active heavy builds and clamps [4, 16]"
    (is (= 16 (c/cargo-jobs-for-heavy 0 {})))
    (is (= 16 (c/cargo-jobs-for-heavy 1 {})))
    (is (= 10 (c/cargo-jobs-for-heavy 2 {})))
    (is (= 8 (c/cargo-jobs-for-heavy 3 {})))
    (is (= 6 (c/cargo-jobs-for-heavy 4 {})))
    (is (= 6 (c/cargo-jobs-for-heavy 9 {})))
    (is (= 12 (c/cargo-jobs-for-heavy 1 {:cargo-jobs-max 12})))
    (is (= 8 (c/cargo-jobs-for-heavy 4 {:cargo-jobs-min 8})))))

(deftest parsers-and-lane-attribution
  (testing "proc pressure and meminfo parsers"
    (is (= 12.34 (c/parse-pressure "some avg10=12.34 avg60=5.00 avg300=1.20 total=999\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" "some" "avg10")))
    (is (= 69.71 (c/parse-pressure "some avg10=80.62 avg60=74.89 avg300=48.64 total=9\nfull avg10=72.33 avg60=69.71 avg300=43.55 total=8\n" "full" "avg60")))
    (is (nil? (c/parse-pressure "some avg10=1.00 avg60=1.00 avg300=1.00 total=1\n" "full" "avg60")))
    (is (= 16.0 (c/parse-mem-available-gib "MemTotal:       24576000 kB\nMemAvailable:   16777216 kB\n"))))

  (testing "env parser extracts url/token safely and rejects bad tokens without leaking them"
    (is (= {:url "https://gitlab.home.shdr.ch" :token "glrt-abc123"}
           (c/parse-env-text "# comment\nCI_SERVER_URL=https://gitlab.home.shdr.ch\nCI_SERVER_TOKEN=\"glrt-abc123\"\n" "light")))
    (let [bad-token "glrt-secret bad"
          ex (try (c/parse-env-text (str "CI_SERVER_URL=https://gitlab.home.shdr.ch\nCI_SERVER_TOKEN=" bad-token) "light")
                  nil
                  (catch Exception e e))]
      (is (some? ex))
      (is (not (str/includes? (.getMessage ex) bad-token)))))

  (testing "count-job-lanes counts distinct jobs across container types and states"
    (let [container (fn [state type job lane]
                      {"State" state "Names" [(str "/" job "-" type)]
                       "Labels" {"aether.build-stack.lane" lane
                                 "com.gitlab.gitlab-runner.type" type
                                 "com.gitlab.gitlab-runner.job.id" job}})]
      (is (= {:light 2 :medium 1 :heavy 1 :unattributed 0 :expired-inactive 0}
             (c/count-job-lanes
              [;; One job: finished helper, running build, two services.
               (container "exited" "predefined" "101" "heavy")
               (container "running" "build" "101" "heavy")
               (container "running" "service" "101" "heavy")
               (container "running" "service" "101" "heavy")
               ;; Still preparing: no build container yet.
               (container "running" "predefined" "102" "light")
               ;; Between stages: nothing is running.
               (container "exited" "predefined" "103" "light")
               (container "created" "build" "104" "medium")
               {"State" "running" "Names" ["/dagger-engine-mr"] "Labels" {}}]
              {} 10000)))))

  (testing "count-job-lanes falls back to runner ID and token prefix"
    (is (= {:light 1 :medium 1 :heavy 1 :unattributed 1 :expired-inactive 0}
           (c/count-job-lanes
            [{"Id" "a" "Names" ["/runner-abc12345-project-1-concurrent-0-build"]
              "Labels" {"com.gitlab.gitlab-runner.type" "build"}}
             {"Id" "b" "Names" ["/x"]
              "Labels" {"com.gitlab.gitlab-runner.type" "build" "com.gitlab.gitlab-runner.runner.id" "ROSdsrZFi"}}
             {"Id" "c" "Names" ["/y"]
              "Labels" {"com.gitlab.gitlab-runner.type" "build" "com.gitlab.gitlab-runner.runner.id" "113"}}
             {"Id" "d" "Names" ["/mystery"] "Labels" {"com.gitlab.gitlab-runner.type" "build"}}]
            {:runner-ids {:medium 113}
             :token-prefixes {:light "abc12345" :heavy "ROSdsrZF"}} 10000))))

  (testing "chunked HTTP decoding"
    (let [resp (c/parse-http-response "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")]
      (is (= 200 (:status resp)))
      (is (= "hello world" (:body resp))))))

(deftest toml-rendering-and-atomic-idempotency
  (let [toml (c/render-config-toml
              {:concurrent 14
               :check-interval 3
               :runners [{:name "build-stack-light"
                          :url "https://gitlab.home.shdr.ch"
                          :token "glrt-test-light"
                          :limit 8
                          :request-concurrency 4
                          :docker-host "unix:///run/docker-mr/docker.sock"
                          :docker-image "alpine:3.21"
                          :docker-pull-policy "if-not-present"
                          :docker-privileged false
                          :volumes ["/a:/b:ro"]
                          :extra-hosts ["gitlab.home.shdr.ch:10.0.2.2"]
                          :env-list ["CARGO_HOME=/var/cache/cargo"]
                          :lane-key "light"}
                         {:name "build-stack-heavy"
                          :url "https://gitlab.home.shdr.ch"
                          :token "glrt-test-heavy"
                          :limit 2
                          :request-concurrency 2
                          :docker-host "unix:///run/docker-mr/docker.sock"
                          :docker-image "alpine:3.21"
                          :docker-pull-policy "if-not-present"
                          :docker-privileged false
                          :volumes ["/a:/b:ro"]
                          :extra-hosts ["gitlab.home.shdr.ch:10.0.2.2"]
                          :env-list ["CARGO_HOME=/var/cache/cargo"]
                          :lane-key "heavy"}]})]
    (is (str/includes? toml "concurrent = 14\ncheck_interval = 3\n"))
    (is (str/includes? toml "[[runners]]\n  name = \"build-stack-light\"\n"))
    (is (str/includes? toml "  limit = 8\n"))
    (is (str/includes? toml "  limit = 2\n"))
    (is (str/includes? toml "[runners.docker.container_labels]\n      \"aether.build-stack.lane\" = \"heavy\""))

    (fs/with-temp-dir [dir {}]
      (let [cfg-path (str (fs/path dir "config.toml"))
            first-write (c/atomic-write-if-changed! cfg-path toml "rw-------")
            mtime-1 (fs/last-modified-time cfg-path)
            _ (Thread/sleep 20)
            second-write (c/atomic-write-if-changed! cfg-path toml "rw-------")
            mtime-2 (fs/last-modified-time cfg-path)
            third-write (c/atomic-write-if-changed! cfg-path (str/replace toml "limit = 2" "limit = 3") "rw-------")]
        (is (:wrote? first-write))
        (is (= "rw-------" (fs/posix->str (fs/posix-file-permissions cfg-path))))
        (is (not (:wrote? second-write)))
        (is (= mtime-1 mtime-2))
        (is (:wrote? third-write))
        (is (str/includes? (slurp cfg-path) "limit = 3"))
        (is (= ["config.toml"] (mapv fs/file-name (fs/list-dir dir))))))))

(deftest rendered-mr-config-mounts-cache-on-every-lane
  (let [volumes ["/var/cache/cargo-mr:/var/cache/cargo" "/var/cache/ci-tmp-mr:/ci/tmp" "/cache"]
        toml (c/build-config-toml-from-limits
              {:lanes (update-vals {:light "l" :medium "m" :heavy "h"}
                                   (fn [n] {:name n :request_concurrency 2}))
               :docker {:volumes volumes
                        :env_list ["CARGO_BUILD_JOBS=8" "CARGO_HOME=/var/cache/cargo"]}}
              (zipmap [:light :medium :heavy] (repeat {:url "https://gitlab.home.shdr.ch" :token "glrt-x"}))
              {:light 6 :medium 6 :heavy 4 :concurrent 16}
              10)
        lines (str/split-lines toml)
        volume-lines (filter #(str/includes? % "volumes = ") lines)
        env-lines (filter #(str/includes? % "environment = ") lines)]
    (is (= 3 (count volume-lines)))
    (is (every? #(str/includes? % "\"/var/cache/ci-tmp-mr:/ci/tmp\"") volume-lines))
    (is (every? #(str/includes? % "\"/cache\"]") volume-lines))
    (is (= 3 (count env-lines)))
    (is (every? #(str/includes? % "\"CARGO_BUILD_JOBS=10\"") env-lines))
    (is (not-any? #(str/includes? % "\"CARGO_BUILD_JOBS=8\"") env-lines))
    (is (= ["A=1" "CARGO_BUILD_JOBS=16"]
           (c/with-env-var ["A=1"] "CARGO_BUILD_JOBS" "16")))
    (is (= ["CARGO_BUILD_JOBS=6" "CARGO_HOME=/var/cache/cargo"]
           (c/with-env-var ["CARGO_BUILD_JOBS=8" "CARGO_HOME=/var/cache/cargo"] "CARGO_BUILD_JOBS" "6")))))

(deftest protected-load-is-read-from-cgroup-files
  (fs/with-temp-dir [dir {}]
    (spit (str (fs/path dir "io.pressure"))
          "some avg10=9.91 avg60=15.50 avg300=16.94 total=1\nfull avg10=9.91 avg60=15.46 avg300=16.86 total=1\n")
    (spit (str (fs/path dir "memory.current")) "2147483648\n")
    (is (= {:ok? true :io-full-avg60 15.46 :memory-gib 2.0} (c/read-protected-load! (str dir)))))
  (is (not (:ok? (c/read-protected-load! "/nonexistent"))))
  (is (= "protected_cgroup_unconfigured" (:reason (c/read-protected-load! nil)))))

(deftest runner-deadlines
  (let [now 100000
        container (fn [job lane state age timeout]
                    {"State" state "Created" (- now age)
                     "Labels" {c/lane-label-key lane c/job-id-label-key job
                               c/job-timeout-label-key timeout}})
        count-lanes #(c/count-job-lanes % {} now)
        old (container "1" "heavy" "exited" 3601 "1h0m0s")]
    (testing "one expired job for any number of abandoned helpers"
      (is (= {:light 0 :medium 0 :heavy 0 :unattributed 0 :expired-inactive 1}
             (count-lanes [old (assoc old "State" "created") (assoc old "State" "dead")]))))
    (testing "running, paused, restarting, unknown and fresh siblings retain the job in either order"
      (doseq [other (concat (for [state ["running" "paused" "restarting" nil "other"]]
                              (assoc old "State" state))
                            [(assoc old "Created" now "State" "created")
                             (dissoc old "Created")])
              pair [[old other] [other old]]]
        (is (= {:heavy 1 :expired-inactive 0}
               (select-keys (count-lanes pair) [:heavy :expired-inactive])))))
    (testing "each inactive job has its own full timeout, inclusive of the boundary"
      (doseq [[limit seconds] [["45s" 45] ["5m0s" 300] ["1h0m0s" 3600] ["72h3m1s" 259381]]]
        (let [at (+ seconds 100)
              item (assoc old "Created" 100 "Labels"
                          {c/job-id-label-key "42" c/job-timeout-label-key limit c/lane-label-key "light"})]
          (is (= 1 (:light (c/count-job-lanes [item] {} at))))
          (is (= 1 (:expired-inactive (c/count-job-lanes [item] {} (inc at))))))))
    (testing "missing or untrusted timing cannot manufacture spare capacity"
      (doseq [invalid (concat
                       (for [x [nil "1" -1 0 100001]] (assoc old "Created" x))
                       (for [x [nil "0s" "" "m" "-1s" "1hour" 60 "99999999999999999999999h0m0s"]]
                         (assoc-in old ["Labels" c/job-timeout-label-key] x))
                       (for [x [nil "" "x"]] (assoc-in old ["Labels" c/job-id-label-key] x)))]
        (is (= 1 (:heavy (count-lanes [invalid]))))))
    (testing "canceled residue cannot saturate the heavy lane on a calm tick"
      (let [running (assoc (count-lanes [old]) :ok? true)
            result (c/decide-budget {:heavy 1 :medium 2 :calm-since-ms 0}
                                    {:local green-local :metrics green-metrics :running running
                                     :now-ms 90000} {})]
        (is (= 1 (get-in result [:limits :heavy])))
        (is (= :hold (:mode result)))))
    (testing "orphaned running service containers expire once build/predefined are inactive past timeout"
      (let [svc (fn [state age]
                  {"State" state "Created" (- now age)
                   "Labels" {c/lane-label-key "heavy" c/job-id-label-key "99"
                             c/runner-type-label-key "service" c/job-timeout-label-key "1h0m0s"}})
            build (fn [state age]
                    {"State" state "Created" (- now age)
                     "Labels" {c/lane-label-key "heavy" c/job-id-label-key "99"
                               c/runner-type-label-key "build" c/job-timeout-label-key "1h0m0s"}})]
        ;; Exited build + predefined + running service all past timeout -> expired.
        (is (= {:heavy 0 :expired-inactive 1}
               (select-keys (count-lanes [(build "exited" 3601)
                                          (assoc (build "exited" 3601) "Labels"
                                                 {c/lane-label-key "heavy" c/job-id-label-key "99"
                                                  c/runner-type-label-key "predefined" c/job-timeout-label-key "1h0m0s"})
                                          (svc "running" 3601)])
                            [:heavy :expired-inactive])))
        ;; Still within timeout -> retained.
        (is (= {:heavy 1 :expired-inactive 0}
               (select-keys (count-lanes [(build "exited" 3600) (svc "running" 3600)])
                            [:heavy :expired-inactive])))
        ;; Running build past timeout -> retained.
        (is (= {:heavy 1 :expired-inactive 0}
               (select-keys (count-lanes [(build "running" 3601) (svc "running" 3601)])
                            [:heavy :expired-inactive])))
        ;; Service-only container without build/predefined pair -> retained.
        (is (= {:heavy 1 :expired-inactive 0}
               (select-keys (count-lanes [(svc "running" 3601)])
                            [:heavy :expired-inactive])))))))

(deftest uds-docker-query-and-dry-run-safety
  ;; Keep socket path under macOS's 104-byte sun_path limit.
  (let [sock-path (str "/tmp/bb-d-" (.pid (java.lang.ProcessHandle/current)) ".sock")
        addr (java.net.UnixDomainSocketAddress/of sock-path)
        server (java.nio.channels.ServerSocketChannel/open java.net.StandardProtocolFamily/UNIX)
        body (json/generate-string
              [{"State" "running" "Names" ["/j1"]
                "Labels" {c/lane-label-key "heavy" c/runner-type-label-key "build" c/job-id-label-key "7"}}
               {"State" "created" "Created" 1 "Names" ["/old"]
                "Labels" {c/lane-label-key "light" c/job-id-label-key "8" c/job-timeout-label-key "1h0m0s"}}
               {"State" "running" "Names" ["/dagger-engine-mr"] "Labels" {}}])
        resp (str "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" body)]
    (fs/delete-if-exists sock-path)
    (.bind server addr)
    (let [accept-fut (future
                       (with-open [client (.accept server)]
                         (let [in-buf (java.nio.ByteBuffer/allocate 4096)]
                           (.read client in-buf)
                           (.write client (java.nio.ByteBuffer/wrap (.getBytes resp "UTF-8"))))))]
      (try
        (let [res (c/query-job-lanes! sock-path {} {} 2000)]
          @accept-fut
          (is (:ok? res))
          (is (= 1 (:heavy res)))
          (is (= 0 (:light res)))
          (is (= 0 (:medium res)))
          (is (= 1 (:expired-inactive res)))
          (is (= 0 (:unattributed res))))
        (finally
          (.close server)
          (fs/delete-if-exists sock-path))))))

(deftest weighted-lane-borrowing
  (let [weights {:light 1 :medium 2 :heavy 4}
        total-w (fn [lims] (reduce-kv (fn [s k w] (+ s (* w (get lims k)))) 0 weights))
        base-cfg {:light 6 :medium 6 :heavy 4 :concurrent 16}
        borrow-policy {:light-floor 4 :light-limit 6 :medium-limit 6
                       :medium-pressure-limit 2 :min-heavy 1 :max-heavy 4
                       :enable-borrowing true :borrow-medium-max 8 :borrow-heavy-max nil}]
    (testing "disabled by default (strict no-op)"
      (let [res (c/apply-weighted-borrowing base-cfg {:light 0 :medium 6 :heavy 2} :hold false
                                            (assoc borrow-policy :enable-borrowing false))]
        (is (= base-cfg (:limits res)))
        (is (= 0 (get-in res [:borrowed :medium])))))

    (testing "saturated medium borrows +1 from idle light without touching heavy or light floor"
      (let [res (c/apply-weighted-borrowing base-cfg {:light 0 :medium 6 :heavy 4} :hold false borrow-policy)]
        (is (= {:light 4 :medium 7 :heavy 4 :concurrent 15} (:limits res)))
        (is (<= (total-w (:limits res)) (total-w base-cfg)))
        (is (= {:heavy 0 :medium 1 :lent {:light 2 :medium 0 :heavy 0}} (:borrowed res)))))

    (testing "saturated medium borrows +2 from idle light + idle heavy, preserving adaptive ceiling"
      (let [d (c/decide-budget {:heavy 4 :medium 6 :calm-since-ms 0}
                               {:local green-local
                                :metrics green-metrics
                                :running {:ok? true :light 0 :medium 6 :heavy 2 :unattributed 0}
                                :now-ms 600000}
                               borrow-policy)]
        (is (= {:light 4 :medium 8 :heavy 3 :concurrent 15} (:limits d)))
        (is (= {:heavy 4 :medium 6} (:adaptive d)))
        (is (<= (total-w (:limits d)) (total-w base-cfg)))
        (is (= {:heavy 0 :medium 2 :lent {:light 2 :medium 0 :heavy 1}} (:borrowed d)))))

    (testing "arriving light jobs reclaim borrowed slots so light floor+headroom hold"
      (let [res (c/apply-weighted-borrowing base-cfg {:light 4 :medium 6 :heavy 4} :hold false borrow-policy)]
        ;; light reserve = max(4, 4+1) = 5 -> only 1 weight unit spare (< 2 needed for medium)
        (is (= base-cfg (:limits res)))))

    (testing "heavy never exceeds max-heavy unless borrow-heavy-max is raised and ramp is complete"
      (let [capped (c/apply-weighted-borrowing base-cfg {:light 0 :medium 0 :heavy 4} :hold false borrow-policy)
            ramping (c/apply-weighted-borrowing {:light 6 :medium 6 :heavy 3 :concurrent 15}
                                                {:light 0 :medium 0 :heavy 3} :hold false
                                                (assoc borrow-policy :borrow-heavy-max 6))
            unlocked (c/apply-weighted-borrowing base-cfg {:light 0 :medium 2 :heavy 4} :hold false
                                                 (assoc borrow-policy :borrow-heavy-max 6))]
        (is (= 4 (get-in capped [:limits :heavy])))
        (is (= 3 (get-in ramping [:limits :heavy])))
        (is (= {:light 4 :medium 3 :heavy 6 :concurrent 13} (:limits unlocked)))
        (is (<= (total-w (:limits unlocked)) (total-w base-cfg)))))

    (testing "no borrowing under emergency, brake, fail-safe, or io PSI block"
      (doseq [mode [:emergency :brake :fail-safe]]
        (let [res (c/apply-weighted-borrowing base-cfg {:light 0 :medium 6 :heavy 2} mode false borrow-policy)]
          (is (= base-cfg (:limits res)))))
      (let [blocked (c/decide-budget {:heavy 4 :medium 6 :calm-since-ms 0}
                                     {:local (assoc green-local :io-full-avg60 25.0)
                                      :metrics green-metrics
                                      :running {:ok? true :light 0 :medium 6 :heavy 2 :unattributed 0}
                                      :now-ms 600000}
                                     borrow-policy)]
        (is (= base-cfg (:limits blocked)))
        (is (= 0 (get-in blocked [:borrowed :medium])))))

    (testing "replay preserves adaptive heavy=4 across lending, reclaim, and subsequent brake"
      (let [tick (fn [prev i local metrics running]
                   (c/decide-budget {:heavy (get-in prev [:adaptive :heavy])
                                     :medium (get-in prev [:adaptive :medium])
                                     :signals (:signals prev)
                                     :calm-since-ms (:calm-since-ms prev)}
                                    {:local (merge green-local local)
                                     :metrics (merge green-metrics metrics)
                                     :running (merge {:ok? true :unattributed 0} running)
                                     :now-ms (* 15000 i)}
                                    borrow-policy))
            t0 {:adaptive {:heavy 4 :medium 6} :calm-since-ms 0}
            t1 (tick t0 1 {} {} {:light 0 :medium 6 :heavy 2})
            t2 (tick t1 2 {} {} {:light 0 :medium 6 :heavy 4})
            t3 (tick t2 3 {} {} {:light 4 :medium 6 :heavy 4})
            t4 (tick t3 4 {} {:neo-psi-sample-at "s1" :neo-cpu-psi-pct 45.0} {:light 0 :medium 6 :heavy 4})
            t5 (tick t4 5 {} {:neo-psi-sample-at "s2" :neo-cpu-psi-pct 45.0} {:light 0 :medium 6 :heavy 4})]
        (is (= {:light 4 :medium 8 :heavy 3 :concurrent 15} (:limits t1)))
        (is (= {:heavy 4 :medium 6} (:adaptive t1)))
        (is (= {:light 4 :medium 7 :heavy 4 :concurrent 15} (:limits t2)))
        (is (= {:light 6 :medium 6 :heavy 4 :concurrent 16} (:limits t3)))
        ;; First bad PSI sample: hold, no borrowing.
        (is (= :hold (:mode t4)))
        (is (= {:light 6 :medium 6 :heavy 4 :concurrent 16} (:limits t4)))
        ;; Second bad PSI sample: brake steps from true adaptive 4 -> 3 (not 3 -> 2).
        (is (= :brake (:mode t5)))
        (is (= {:light 6 :medium 5 :heavy 3 :concurrent 14} (:limits t5)))
        (is (= {:heavy 3 :medium 5} (:adaptive t5)))))))

(deftest dry-run-never-writes-config-or-cargo-jobs
  (fs/with-temp-dir [dir {}]
    (let [cfg-path (str (fs/path dir "config.toml"))
          cargo-path (str (fs/path dir "cargo_jobs"))
          status-path (str (fs/path dir "status.json"))
          light-env (str (fs/path dir "light.env"))
          med-env (str (fs/path dir "medium.env"))
          heavy-env (str (fs/path dir "heavy.env"))]
      (doseq [[p tok] [[light-env "glrt-tok-light-secret"]
                       [med-env "glrt-tok-medium-secret"]
                       [heavy-env "glrt-tok-heavy-secret"]]]
        (spit p (str "CI_SERVER_URL=https://gitlab.home.shdr.ch\nCI_SERVER_TOKEN=" tok "\n")))
      (let [cfg {:config_toml_path cfg-path
                 :cargo_jobs_path cargo-path
                 :status_path status-path
                 :disk_path (str dir)
                 :docker {:socket_path (str (fs/path dir "missing.sock"))}
                 :metrics {:clickhouse_url nil}
                 :lanes {:light {:name "build-stack-light" :token_env_file light-env}
                         :medium {:name "build-stack-medium" :token_env_file med-env}
                         :heavy {:name "build-stack-heavy" :token_env_file heavy-env}}}]
        (c/run-tick! cfg c/default-policy {:heavy 4 :calm-since-ms nil} true)
        (is (not (fs/exists? cfg-path)))
        (is (not (fs/exists? cargo-path)))
        (is (fs/exists? status-path))
        (let [status-text (slurp status-path)]
          (is (not (str/includes? status-text "glrt-tok-")))
          (is (str/includes? status-text "\"fail-safe\""))
          (is (str/includes? status-text "metrics_unconfigured")))))))

(let [{:keys [fail error]} (run-tests 'build-budget-controller-test)]
  (when (pos? (+ fail error))
    (System/exit 1)))
