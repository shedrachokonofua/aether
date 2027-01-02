#!/usr/bin/env bb
;; Persistent adaptive slot controller for build-stack MR runner lanes (light/medium/heavy).
;; Zero TOML parsing: renders config.toml directly from Nix-owned settings and
;; OpenBao-rendered 0400 env files, writing atomically only when bytes change.
;; Strictly isolated to build-mr; never reads build-protected tokens or lane 115.

(ns build-budget-controller
  (:require [babashka.fs :as fs]
            [babashka.http-client :as http]
            [cheshire.core :as json]
            [clojure.java.io :as io]
            [clojure.string :as str])
  (:import [java.math BigInteger]
           [java.net StandardProtocolFamily UnixDomainSocketAddress]
           [java.nio ByteBuffer]
           [java.nio.channels FileChannel SelectionKey Selector SocketChannel]
           [java.nio.charset StandardCharsets]
           [java.nio.file Files OpenOption Paths StandardCopyOption StandardOpenOption]
           [java.nio.file.attribute PosixFilePermissions]
           [java.security MessageDigest]
           [java.time Duration Instant]
           [java.util Base64]))

(def default-policy
  {:light-floor 4
   :light-limit 8
   :medium-limit 4
   :medium-pressure-limit 2
   :min-heavy 1
   :max-heavy 4
   :fail-safe-heavy 2
   :fail-safe-cargo-jobs 8
   :cargo-jobs-min 4
   :cargo-jobs-max 16
   :neo-psi-max-pct 35.0
   :etcd-fsync-p99-max-ms 25.0
   :mem-available-min-gib 6.0
   :disk-free-min-gib 80.0
   ;; Blocks scale-up only; never lowers a limit.
   :io-full-max-pct 20.0
   ;; Bad samples in a row, per remote signal, before a brake.
   :brake-samples 2
   :scale-up-cooldown-ms 60000
   :interval-seconds 15
   ;; Weighted lane borrowing (opt-in; keep off until /builds leaves vda3).
   :enable-borrowing false
   :weight-light 1
   :weight-medium 2
   :weight-heavy 4
   :borrow-medium-max 8
   :borrow-heavy-max nil})

(def lane-label-key "aether.build-stack.lane")
(def runner-type-label-key "com.gitlab.gitlab-runner.type")
(def runner-id-label-key "com.gitlab.gitlab-runner.runner.id")
(def job-id-label-key "com.gitlab.gitlab-runner.job.id")
(def job-timeout-label-key "com.gitlab.gitlab-runner.job.timeout")
(def lane-order [:light :medium :heavy])

(defn now-iso []
  (str (Instant/now)))

(defn log-event! [level event data]
  (let [payload (merge {:ts (now-iso)
                        :level (name level)
                        :event (name event)}
                       data)]
    (println (json/generate-string payload))
    (flush)))

(defn sha256-hex ^String [^String s]
  (let [digest (MessageDigest/getInstance "SHA-256")
        bytes (.digest digest (.getBytes s StandardCharsets/UTF_8))]
    (format "%064x" (BigInteger. 1 bytes))))

(defn clamp [x lo hi]
  (max lo (min hi x)))

;; --- Pure TOML rendering (zero TOML parser) ---------------------------------

(defn toml-str
  "Render a TOML basic string, rejecting ASCII control characters."
  ^String [s]
  (let [v (str s)]
    (when (re-find #"[\u0000-\u001F\u007F]" v)
      (throw (ex-info "Refusing to render TOML string with control character"
                      {:length (count v)})))
    (str "\""
         (-> v
             (str/replace "\\" "\\\\")
             (str/replace "\"" "\\\""))
         "\"")))

(defn toml-str-array [items]
  (str "[" (str/join ", " (map toml-str items)) "]"))

(defn render-runner-block
  [{:keys [name url token limit request-concurrency docker-host docker-image
           docker-pull-policy docker-privileged volumes extra-hosts env-list lane-key]}]
  (when (str/blank? token)
    (throw (ex-info "Refusing to render runner block with blank token" {:runner name})))
  (when (str/blank? url)
    (throw (ex-info "Refusing to render runner block with blank url" {:runner name})))
  (str/join
   "\n"
   ["[[runners]]"
    (str "  name = " (toml-str name))
    (str "  url = " (toml-str url))
    (str "  token = " (toml-str token))
    "  executor = \"docker\""
    (str "  limit = " (long limit))
    (str "  request_concurrency = " (long request-concurrency))
    (str "  environment = " (toml-str-array env-list))
    "  [runners.docker]"
    (str "    host = " (toml-str docker-host))
    (str "    image = " (toml-str docker-image))
    (str "    privileged = " (if docker-privileged "true" "false"))
    (str "    pull_policy = " (toml-str-array [(or docker-pull-policy "if-not-present")]))
    (str "    volumes = " (toml-str-array volumes))
    (str "    extra_hosts = " (toml-str-array extra-hosts))
    "    [runners.docker.container_labels]"
    (str "      " (toml-str lane-label-key) " = " (toml-str lane-key))]))

(defn render-config-toml
  "Render the complete GitLab Runner config.toml for the MR lanes only."
  [{:keys [concurrent check-interval runners]}]
  (str (str/join "\n"
                 [(str "concurrent = " (long concurrent))
                  (str "check_interval = " (long (or check-interval 3)))
                  "shutdown_timeout = 0"])
       "\n\n"
       (str/join "\n\n" (map render-runner-block runners))
       "\n"))

;; --- Safe secret env parsing (never logs token values) ----------------------

(defn- strip-optional-quotes [s]
  (let [t (str/trim s)]
    (if (and (>= (count t) 2)
             (or (and (str/starts-with? t "\"") (str/ends-with? t "\""))
                 (and (str/starts-with? t "'") (str/ends-with? t "'"))))
      (subs t 1 (dec (count t)))
      t)))

(defn parse-env-text
  "Parse KEY=VALUE lines from an OpenBao-rendered runner env file."
  [text label]
  (let [pairs (->> (str/split-lines (or text ""))
                   (map str/trim)
                   (remove #(or (str/blank? %) (str/starts-with? % "#")))
                   (keep (fn [line]
                           (let [idx (.indexOf line "=")]
                             (when (pos? idx)
                               [(str/trim (subs line 0 idx))
                                (strip-optional-quotes (subs line (inc idx)))]))))
                   (into {}))
        url (get pairs "CI_SERVER_URL")
        token (get pairs "CI_SERVER_TOKEN")]
    (when (str/blank? url)
      (throw (ex-info "Missing CI_SERVER_URL in runner env file" {:lane label})))
    (when (str/blank? token)
      (throw (ex-info "Missing CI_SERVER_TOKEN in runner env file" {:lane label})))
    (when (re-find #"[\s\"'\u0000-\u001F\u007F]" token)
      (throw (ex-info "Invalid characters in CI_SERVER_TOKEN" {:lane label})))
    (when (re-find #"[\s\"'\u0000-\u001F\u007F]" url)
      (throw (ex-info "Invalid characters in CI_SERVER_URL" {:lane label})))
    {:url url :token token}))

(defn load-runner-credentials! [lanes]
  (reduce-kv
   (fn [acc lane-key lane-cfg]
     (let [path (:token_env_file lane-cfg)]
       (when-not (and path (fs/exists? path))
         (throw (ex-info "Runner token env file missing" {:lane (name lane-key) :path path})))
       (assoc acc lane-key (parse-env-text (slurp path) (name lane-key)))))
   {}
   lanes))

(defn shorten-token
  "Match GitLab Runner helpers.ShortenToken fallback prefix for pre-label containers."
  [token]
  (when-not (str/blank? token)
    (let [stripped (cond
                     (str/starts-with? token "glrt-") (subs token 5)
                     (str/starts-with? token "GR1348941") (subs token 9)
                     :else token)]
      (subs stripped 0 (min 8 (count stripped))))))

;; --- Local telemetry parsers ------------------------------------------------

(defn parse-pressure
  "Read one PSI percentage, e.g. (parse-pressure text \"full\" \"avg60\")."
  [text kind window]
  (when (string? text)
    (some (fn [line]
            (let [[k & fields] (str/split (str/trim line) #"\s+")]
              (when (= k kind)
                (some #(when-let [[_ w v] (re-matches #"(\w+)=([0-9]+(?:\.[0-9]+)?)" %)]
                         (when (= w window) (Double/parseDouble v)))
                      fields))))
          (str/split-lines text))))

(defn parse-mem-available-gib
  "Parse MemAvailable from /proc/meminfo into GiB."
  [text]
  (when (string? text)
    (some (fn [line]
            (when-let [[_ kb] (re-matches #"MemAvailable:\s+(\d+)\s+kB" (str/trim line))]
              (/ (double (Long/parseLong kb)) 1048576.0)))
          (str/split-lines text))))

(defn- read-proc-file!
  "Read Linux /proc virtual files via FileInputStream; babashka 1.13's String
  slurp fails with EINVAL on non-seekable /proc pseudo-files."
  [^String path]
  (with-open [in (java.io.FileInputStream. path)]
    (slurp in)))

(defn- read-io-full-avg60! [path]
  (try
    (parse-pressure (read-proc-file! path) "full" "avg60")
    (catch Exception _ nil)))

(defn read-local-telemetry! [disk-path]
  (try
    (let [cpu-psi (parse-pressure (read-proc-file! "/proc/pressure/cpu") "some" "avg10")
          mem-gib (parse-mem-available-gib (read-proc-file! "/proc/meminfo"))
          disk-bytes (.getUsableSpace (io/file (or disk-path "/")))
          readings {:cpu-psi-avg10 cpu-psi
                    :mem-available-gib mem-gib
                    :disk-free-gib (/ (double disk-bytes) 1073741824.0)
                    ;; nil blocks scale-up in decide-budget; it never clamps.
                    :io-full-avg60 (read-io-full-avg60! "/proc/pressure/io")}]
      (if (and (some? cpu-psi) (some? mem-gib) (pos? disk-bytes))
        (assoc readings :ok? true)
        (assoc readings :ok? false :reason "local_telemetry_incomplete")))
    (catch Exception e
      {:ok? false
       :reason (str "local_telemetry_error: " (.getMessage e))})))

(defn read-protected-load!
  "Report the protected daemon's load from its world-readable cgroup files.
  It shares this disk. Its Docker socket grants full control of the protected
  daemon, so the MR user must never get access to it. Status output only."
  [cgroup-path]
  (if (str/blank? cgroup-path)
    {:ok? false :reason "protected_cgroup_unconfigured"}
    (try
      (let [io-full (parse-pressure (read-proc-file! (str cgroup-path "/io.pressure")) "full" "avg60")
            mem-bytes (parse-long (str/trim (read-proc-file! (str cgroup-path "/memory.current"))))]
        (if (and io-full mem-bytes)
          {:ok? true
           :io-full-avg60 io-full
           :memory-gib (/ (double mem-bytes) 1073741824.0)}
          {:ok? false :reason "protected_cgroup_incomplete"}))
      (catch Exception e
        {:ok? false :reason (str "protected_cgroup_error:" (.getMessage e))}))))

;; --- Histogram p99 (OTel ClickHouse otel_metrics_histogram) -----------------

(defn- cumulative-buckets [counts]
  (vec (reductions + counts)))

(defn- histogram-series-key [row]
  [(:instance_id row)
   (:attributes row)
   (:start_time_unix row)
   (long (or (:temporality row) 2))
   (:explicit_bounds row)])

(defn histogram-bucket-deltas
  "Return per-bucket counts for an OTel histogram window, or nil when a
  cumulative histogram lacks a matching monotonic baseline sample.
  AggregationTemporality 1 = delta (use latest directly);
  AggregationTemporality 2 = cumulative (subtract previous from same series)."
  [latest prev]
  (let [temporality (long (or (:temporality latest) 2))
        cur-counts (mapv #(long (or % 0)) (:bucket_counts latest))]
    (cond
      (= temporality 1) cur-counts
      (and prev
           (= (histogram-series-key prev) (histogram-series-key latest))
           (= (count (:bucket_counts prev)) (count cur-counts))
           (every? true? (map <= (mapv #(long (or % 0)) (:bucket_counts prev)) cur-counts)))
      (mapv - cur-counts (mapv #(long (or % 0)) (:bucket_counts prev)))
      :else nil)))

(defn histogram-quantile-ms
  "Linearly interpolate quantile q (0..1) from OTel histogram buckets (seconds -> ms)."
  [bounds bucket-counts q]
  (let [counts (mapv #(max 0 (long (or % 0))) bucket-counts)
        total (reduce + 0 counts)]
    (when (and (pos? total) (= (count counts) (inc (count bounds))))
      (let [target (* (double q) (double total))
            cum (cumulative-buckets counts)
            n-bounds (count bounds)]
        (loop [i 0
               prev-bound 0.0
               prev-cum 0]
          (let [cur-cum (nth cum i)]
            (if (or (>= cur-cum target) (>= i n-bounds))
              (let [upper-sec (if (< i n-bounds)
                                (double (nth bounds i))
                                (double (or (last bounds) 0.0)))
                    bucket-count (double (nth counts i))
                    sec (if (and (< i n-bounds) (pos? bucket-count))
                          (+ prev-bound (* (- upper-sec prev-bound)
                                           (/ (- target (double prev-cum)) bucket-count)))
                          upper-sec)]
                (* 1000.0 sec))
              (recur (inc i) (double (nth bounds i)) cur-cum))))))))

;; --- Pure container lane attribution ----------------------------------------

(defn- container-lane
  "Lane of one container: explicit label, then runner ID, then token prefix."
  [labels names id->lane prefix->lane]
  (let [explicit-lane (some-> (get labels lane-label-key) str/trim keyword)
        runner-id (some-> (get labels runner-id-label-key) str)
        lane-for-prefix (fn [text before]
                          (some (fn [[pfx lane]]
                                  (when (str/starts-with? text (str before pfx)) lane))
                                prefix->lane))]
    (or (some #{explicit-lane} lane-order)
        (get id->lane runner-id)
        (some-> runner-id str/lower-case (lane-for-prefix ""))
        (some #(lane-for-prefix (str/lower-case (str/replace (str %) #"^/" "")) "runner-")
              names))))

(defn- past-timeout?
  "True when a labeled GitLab Runner container has outlived its full timeout."
  [container labels now-sec]
  (let [job-id (get labels job-id-label-key)
        created (get container "Created")
        timeout (get labels job-timeout-label-key)]
    (and (string? job-id) (re-matches #"[1-9][0-9]*" job-id)
         (integer? created) (pos? created) (< created now-sec)
         (string? timeout)
         (re-matches #"(?:[0-9]+h)?(?:[0-9]+m)?[0-9]+s" timeout)
         (try
           (let [seconds (.getSeconds (Duration/parse (str "PT" timeout)))]
             (and (pos? seconds) (> (- now-sec created) seconds)))
           (catch Exception _ false)))))

(defn- expired-inactive?
  "Runner reports the job timeout as whole seconds in Go duration form (1h0m0s).
  Every container was created at or after its job started. Allow it the full
  timeout from its own creation, even if it is just a helper between stages.
  Count live work and ambiguous observations conservatively."
  [container labels now-sec]
  (and (#{"created" "exited" "dead"} (get container "State"))
       (past-timeout? container labels now-sec)))

(defn count-job-lanes
  "Count distinct GitLab jobs, including preparation and gaps between stages.
  A job expires when every container is inactive past its labeled timeout, or
  when only service containers remain running after all build/predefined
  containers are inactive and every container is past its labeled timeout.
  Containers without a job ID count individually. Ignore the Dagger engines."
  [containers {:keys [runner-ids token-prefixes]} now-sec]
  (let [id->lane (into {} (keep (fn [[lane id]] (when (some? id) [(str id) lane]))) runner-ids)
        prefix->lane (into {} (keep (fn [[lane pfx]]
                                      (when-not (str/blank? pfx) [(str/lower-case pfx) lane])))
                           token-prefixes)
        runners (for [c containers
                      :let [labels (get c "Labels")
                            names (get c "Names")
                            job-id (get labels job-id-label-key)
                            rtype (get labels runner-type-label-key)]
                      :when (or job-id rtype (get labels lane-label-key))
                      :when (not-any? #(str/includes? (str %) "dagger-engine") names)]
                  {:key (if job-id [:job job-id] [:container (or (get c "Id") names)])
                   :lane (container-lane labels names id->lane prefix->lane)
                   :service? (= rtype "service")
                   :expired? (expired-inactive? c labels now-sec)
                   :past-timeout? (past-timeout? c labels now-sec)})
        job-expired? (fn [parts]
                       (let [non-services (remove :service? parts)]
                         (or (every? :expired? parts)
                             (and (seq non-services)
                                  (every? :expired? non-services)
                                  (every? :past-timeout? parts)))))
        job-lane (fn [parts]
                   (if (job-expired? parts)
                     :expired-inactive
                     (or (some :lane parts) :unattributed)))]
    (merge {:light 0 :medium 0 :heavy 0 :unattributed 0 :expired-inactive 0}
           (frequencies (map job-lane (vals (group-by :key runners)))))))

;; --- Pure decision function (asymmetric hysteresis + cooldown) --------------

(defn cargo-jobs-for-heavy
  "Map active heavy count -> adaptive CARGO_BUILD_JOBS, clamped to [min, max]."
  [active-heavy policy]
  (let [n (long (max 1 (or active-heavy 1)))
        raw (case n
              1 16
              2 10
              3 8
              6)]
    (clamp raw (:cargo-jobs-min policy 4) (:cargo-jobs-max policy 16))))

(defn emergency-step-down
  "Ladder for low memory or disk: 4 -> 2 -> 1 (3 -> 2, 1 -> 1)."
  [current min-heavy]
  (max min-heavy
       (cond
         (>= current 3) 2
         :else 1)))

(defn emergency-reasons
  "Local memory and disk readings that brake at once, on every tick."
  [local policy]
  (cond-> []
    (and (some? (:mem-available-gib local))
         (< (:mem-available-gib local) (:mem-available-min-gib policy)))
    (conj (format "build_stack_mem_low:%.2fGiB<%.1fGiB"
                  (double (:mem-available-gib local))
                  (double (:mem-available-min-gib policy))))

    (and (some? (:disk-free-gib local))
         (< (:disk-free-gib local) (:disk-free-min-gib policy)))
    (conj (format "build_stack_disk_low:%.1fGiB<%.1fGiB"
                  (double (:disk-free-gib local))
                  (double (:disk-free-min-gib policy))))))

(defn track-signal
  "Fold one reading into a signal's {:sample-at :bad-samples}. Only a sample time
  not seen before changes the streak, so re-reading one sample cannot brake twice.
  A reading without a sample time counts as new, so a lost timestamp cannot
  disable the brake."
  [previous sample-at bad?]
  (let [new? (or (nil? sample-at) (not= sample-at (:sample-at previous)))]
    {:sample-at sample-at
     :new? new?
     :bad-samples (cond
                    (not new?) (:bad-samples previous 0)
                    bad? (inc (:bad-samples previous 0))
                    :else 0)}))

(def remote-signals
  [{:id :neo-cpu-psi :value :neo-cpu-psi-pct :sampled :neo-psi-sample-at
    :limit :neo-psi-max-pct :text "neo_cpu_psi_high:%.1f%%>%.1f%%"}
   {:id :etcd-fsync :value :etcd-fsync-p99-ms :sampled :etcd-fsync-sample-at
    :limit :etcd-fsync-p99-max-ms :text "etcd_fsync_p99_high:%.1fms>%.1fms"}])

(defn track-remote-signals
  "Update every remote signal. Unusable metrics leave the streaks unchanged."
  [signals metrics policy]
  (if-not (:ok? metrics)
    (update-vals (or signals {}) #(assoc % :new? false))
    (into {}
          (map (fn [{:keys [id value sampled limit text]}]
                 (let [v (double (get metrics value))
                       threshold (double (get policy limit))]
                   [id (assoc (track-signal (get signals id) (get metrics sampled) (> v threshold))
                              :reason (format text v threshold))])))
          remote-signals)))

(defn scale-up-block-reason
  "Why disk pressure forbids raising a limit, or nil. Never a reason to cut one:
  fewer jobs would not remove the filesystem sync that causes the stall."
  [local policy]
  (let [io-full (:io-full-avg60 local)
        limit (double (:io-full-max-pct policy))]
    (cond
      (nil? io-full) "scale_up_blocked:io_psi_unavailable"
      (> io-full limit) (format "scale_up_blocked:io_full_avg60:%.1f%%>%.1f%%" (double io-full) limit))))

(defn- lane-reserve
  "Minimum limit retained by a lender lane: never below floor, and keep +1
  headroom above running jobs when base-limit allows."
  [base-limit floor-limit running-count]
  (min (long base-limit)
       (max (long floor-limit) (inc (long (max 0 (or running-count 0)))))))

(defn- grant-one-slot
  "Fund one slot of weight unit-w for borrower using free-w plus whole spare
  slots from lenders (lowest priority first). Returns updated state or nil."
  [lims reserves weights free-w borrower unit-w lenders]
  (loop [cur-lims lims
         cur-free free-w
         rem-lenders lenders]
    (cond
      (>= cur-free unit-w)
      {:limits (update cur-lims borrower inc)
       :free-w (- cur-free unit-w)}

      (empty? rem-lenders) nil

      :else
      (let [lk (first rem-lenders)
            lw (long (get weights lk))
            spare (max 0 (- (long (get cur-lims lk)) (long (get reserves lk))))
            want (if (pos? lw)
                   (long (Math/ceil (/ (double (- unit-w cur-free)) (double lw))))
                   0)
            take-n (min spare want)]
        (recur (update cur-lims lk - take-n)
               (+ cur-free (* take-n lw))
               (rest rem-lenders))))))

(defn apply-weighted-borrowing
  "Reallocate unused weighted budget from idle lanes to saturated :heavy/:medium
  lanes while preserving every lane's floor, total weight, and adaptive caps.
  Only active when enabled, mode is :hold/:scale-up, and disk I/O is unblocked."
  [base-limits running mode io-blocked? policy]
  (let [no-borrow {:limits base-limits
                   :borrowed {:heavy 0 :medium 0 :lent {:light 0 :medium 0 :heavy 0}}}]
    (if (or (not (true? (:enable-borrowing policy)))
            io-blocked?
            (not (#{:hold :scale-up} mode)))
      no-borrow
      (let [weights {:light (long (:weight-light policy 1))
                     :medium (long (:weight-medium policy 2))
                     :heavy (long (:weight-heavy policy 4))}
            base-h (long (:heavy base-limits))
            base-m (long (:medium base-limits))
            base-l (long (:light base-limits))
            max-h (long (:max-heavy policy))
            h-cap (long (or (:borrow-heavy-max policy) max-h))
            m-cap (long (or (:borrow-medium-max policy) base-m))
            reserves {:light (lane-reserve base-l (:light-floor policy) (:light running))
                      :medium (lane-reserve base-m (:medium-pressure-limit policy) (:medium running))
                      :heavy (lane-reserve base-h (:min-heavy policy) (:heavy running))}
            ;; Heavy may borrow only once its adaptive ceiling reaches max-heavy,
            ;; so borrowing never bypasses the calm cooldown ramp.
            targets (cond-> []
                      (and (>= base-h max-h)
                           (> h-cap base-h)
                           (>= (long (or (:heavy running) 0)) base-h))
                      (conj [:heavy h-cap])
                      (and (> m-cap base-m)
                           (>= (long (or (:medium running) 0)) base-m))
                      (conj [:medium m-cap]))
            final (reduce
                   (fn [st [borrower cap]]
                     (let [unit-w (long (get weights borrower))
                           lenders (remove #{borrower} lane-order)]
                       (loop [cur st]
                         (if (>= (long (get-in cur [:limits borrower])) cap)
                           cur
                           (if-let [next-st (grant-one-slot (:limits cur) reserves weights
                                                            (:free-w cur) borrower unit-w lenders)]
                             (recur next-st)
                             cur)))))
                   {:limits {:light base-l :medium base-m :heavy base-h}
                    :free-w 0}
                   targets)
            eff (:limits final)
            eff-limits (assoc eff :concurrent (+ (:light eff) (:medium eff) (:heavy eff)))]
        {:limits eff-limits
         :borrowed {:heavy (max 0 (- (:heavy eff) base-h))
                    :medium (max 0 (- (:medium eff) base-m))
                    :lent {:light (max 0 (- base-l (:light eff)))
                           :medium (max 0 (- base-m (:medium eff)))
                           :heavy (max 0 (- base-h (:heavy eff)))}}}))))

(defn decide-budget
  "Pure adaptive budget step.
  Returns {:limits {:light :medium :heavy :concurrent}
           :adaptive {:medium :heavy}
           :borrowed {:heavy :medium :lent {:light :medium :heavy}}
           :cargo-jobs <int>
           :mode <:emergency | :brake | :fail-safe | :scale-up | :hold>
           :reasons [<string> ...]
           :signals <streaks to pass back in state>
           :calm-since-ms <long or nil>}."
  [state {:keys [local metrics running now-ms]} policy]
  (let [p (merge default-policy policy)
        min-h (long (:min-heavy p))
        max-h (long (:max-heavy p))
        fail-h (min max-h (long (:fail-safe-heavy p)))
        light-limit (long (max (:light-floor p) (:light-limit p)))
        med-default (long (max 1 (:medium-limit p)))
        med-pressure (long (max 1 (min med-default (:medium-pressure-limit p))))
        cur-h (clamp (long (or (:heavy state) fail-h)) min-h max-h)
        cur-m (clamp (long (or (:medium state) med-default)) med-pressure med-default)
        running-heavy (long (or (:heavy running) 0))
        unavailable (cond-> []
                      (not (true? (:ok? local))) (conj (or (:reason local) "local_telemetry_unavailable"))
                      (not (true? (:ok? metrics))) (conj (or (:reason metrics) "metrics_unavailable"))
                      (not (true? (:ok? running))) (conj (or (:reason running) "docker_socket_unavailable")))
        emergencies (emergency-reasons local p)
        signals (track-remote-signals (:signals state) metrics p)
        needed (long (:brake-samples p))
        bad (filterv #(pos? (:bad-samples %)) (vals signals))
        brakes (filterv #(and (:new? %) (>= (:bad-samples %) needed)) bad)
        normal-jobs (cargo-jobs-for-heavy running-heavy p)
        capped-jobs (clamp (min normal-jobs (long (:fail-safe-cargo-jobs p)))
                           (:cargo-jobs-min p)
                           (:cargo-jobs-max p))
        result (fn [mode medium heavy jobs reasons calm-since io-blocked?]
                 (let [base-limits {:light light-limit
                                    :medium medium
                                    :heavy heavy
                                    :concurrent (+ light-limit medium heavy)}
                       {:keys [limits borrowed]} (apply-weighted-borrowing base-limits running mode io-blocked? p)]
                   {:limits limits
                    :adaptive {:medium medium :heavy heavy}
                    :borrowed borrowed
                    :cargo-jobs jobs
                    :mode mode
                    :reasons reasons
                    :signals (update-vals signals #(select-keys % [:sample-at :bad-samples]))
                    :calm-since-ms calm-since}))]
    (cond
      ;; 1. Low local memory or disk: brake now, and again on each tick.
      (seq emergencies)
      (result :emergency med-pressure (emergency-step-down cur-h min-h) capped-jobs emergencies nil true)

      ;; 2. Fail-safe clamp when any required input is unreachable or stale.
      (seq unavailable)
      ;; A confirmed brake still counts, so its sample is not lost.
      (result :fail-safe med-pressure
              (min fail-h (if (seq brakes) (max min-h (dec cur-h)) cur-h))
              capped-jobs
              (into unavailable (map :reason) brakes) nil true)

      ;; 3. Sustained remote pressure: one step per new sample.
      (seq brakes)
      (result :brake (max med-pressure (dec cur-m)) (max min-h (dec cur-h)) capped-jobs
              (mapv :reason brakes) nil true)

      ;; 4. Bad sample not confirmed yet, or already acted on: change nothing.
      (seq bad)
      (result :hold cur-m cur-h capped-jobs
              (mapv #(format "%s(bad_samples=%d,brake_at=%d,new=%s)"
                             (:reason %) (:bad-samples %) needed (:new? %))
                    bad)
              nil true)

      ;; 5. All green: restore medium, and raise heavy by 1 per calm cooldown when
      ;; it is saturated. Disk pressure blocks both.
      :else
      (let [calm-since (long (or (:calm-since-ms state) now-ms))
            elapsed (- (long now-ms) calm-since)
            cooldown (long (:scale-up-cooldown-ms p))
            block-reason (scale-up-block-reason local p)
            saturated? (>= running-heavy cur-h)
            step-up? (and (nil? block-reason) (< cur-h max-h) saturated? (>= elapsed cooldown))
            next-h (if step-up? (inc cur-h) cur-h)
            io-blocking? (and block-reason (or (< cur-h max-h) (< cur-m med-default)))
            reason (cond
                     step-up? (format "calm_saturated_scale_up:%d->%d(elapsed=%dms)" cur-h next-h elapsed)
                     io-blocking? block-reason
                     (>= cur-h max-h) "at_max_heavy"
                     (not saturated?) (format "heavy_not_saturated:%d<%d" running-heavy cur-h)
                     :else (format "cooldown:%dms<%dms" elapsed cooldown))
            next-calm-since (cond
                              step-up? (long now-ms)
                              io-blocking? nil
                              :else calm-since)]
        (result (if step-up? :scale-up :hold)
                (if block-reason cur-m med-default)
                next-h normal-jobs [reason]
                next-calm-since
                (some? block-reason))))))

;; --- Atomic file writer (temp + fsync + chmod + atomic rename + dir fsync) --

(defn- fsync-dir! [dir-path]
  (let [ch (FileChannel/open (Paths/get (str dir-path) (into-array String []))
                             (into-array OpenOption [StandardOpenOption/READ]))]
    (try
      (.force ch true)
      (finally
        (.close ch)))))

(defn atomic-write-if-changed!
  "Write content atomically to path with POSIX mode (e.g. \"rw-------\") only if
  bytes differ from the current file. Returns {:wrote? bool :sha256 str}."
  [target-path ^String content mode-str]
  (let [target (Paths/get (str target-path) (into-array String []))
        parent (.getParent target)
        desired-hash (sha256-hex content)
        existing-hash (when (Files/exists target (into-array java.nio.file.LinkOption []))
                        (sha256-hex (slurp (str target))))]
    (if (= existing-hash desired-hash)
      {:wrote? false :sha256 desired-hash}
      (do
        (Files/createDirectories parent (into-array java.nio.file.attribute.FileAttribute []))
        (let [tmp (Paths/get (str target-path ".tmp-" (.pid (java.lang.ProcessHandle/current)))
                             (into-array String []))
              bytes (.getBytes content StandardCharsets/UTF_8)
              buf (ByteBuffer/wrap bytes)
              opts (into-array OpenOption [StandardOpenOption/CREATE
                                           StandardOpenOption/TRUNCATE_EXISTING
                                           StandardOpenOption/WRITE])
              ch (FileChannel/open tmp opts)]
          (try
            (while (.hasRemaining buf)
              (.write ch buf))
            (.force ch true)
            (finally
              (.close ch)))
          (Files/setPosixFilePermissions tmp (PosixFilePermissions/fromString mode-str))
          (Files/move tmp target
                      (into-array java.nio.file.CopyOption
                                  [StandardCopyOption/ATOMIC_MOVE
                                   StandardCopyOption/REPLACE_EXISTING]))
          (fsync-dir! parent)
          {:wrote? true :sha256 desired-hash})))))

;; --- Unix-domain-socket HTTP client for Docker Engine API -------------------

(defn- decode-chunked-body [^String raw]
  (loop [s raw
         out (StringBuilder.)]
    (let [crlf (.indexOf s "\r\n")]
      (if (neg? crlf)
        (throw (ex-info "Malformed chunked HTTP response" {}))
        (let [size-hex (-> (subs s 0 crlf) (str/split #";" 2) first str/trim)
              sz (Integer/parseInt size-hex 16)]
          (if (zero? sz)
            (str out)
            (let [start (+ crlf 2)
                  end (+ start sz)]
              (.append out (subs s start end))
              (recur (subs s (+ end 2)) out))))))))

(defn parse-http-response [^String raw]
  (let [sep (.indexOf raw "\r\n\r\n")]
    (when (neg? sep)
      (throw (ex-info "Incomplete HTTP response over Unix socket" {})))
    (let [head (subs raw 0 sep)
          body (subs raw (+ sep 4))
          lines (str/split head #"\r\n")
          status-line (first lines)
          [_ code-str] (re-matches #"HTTP/\d\.\d\s+(\d{3}).*" (or status-line ""))
          status (when code-str (Integer/parseInt code-str))
          chunked? (some #(re-find #"(?i)^transfer-encoding:\s*.*chunked" %) (rest lines))]
      {:status status
       :body (if chunked? (decode-chunked-body body) body)})))

(defn uds-http-get!
  "Perform an HTTP/1.0 GET over a Unix domain socket with Selector timeout."
  [sock-path request-path timeout-ms]
  (let [addr (UnixDomainSocketAddress/of (str sock-path))
        selector (Selector/open)
        ch (SocketChannel/open StandardProtocolFamily/UNIX)]
    (try
      (.configureBlocking ch false)
      (when-not (.connect ch addr)
        (.register ch selector SelectionKey/OP_CONNECT)
        (when (zero? (.select selector (long timeout-ms)))
          (throw (ex-info "Unix socket connect timeout" {:socket sock-path})))
        (.finishConnect ch))
      (let [req (str "GET " request-path " HTTP/1.0\r\nHost: localhost\r\n\r\n")
            req-buf (ByteBuffer/wrap (.getBytes req StandardCharsets/UTF_8))
            deadline (+ (System/currentTimeMillis) (long timeout-ms))]
        (while (.hasRemaining req-buf)
          (.write ch req-buf)
          (when (.hasRemaining req-buf)
            (let [rem (- deadline (System/currentTimeMillis))]
              (when (<= rem 0)
                (throw (ex-info "Unix socket write timeout" {:socket sock-path})))
              (.register ch selector SelectionKey/OP_WRITE)
              (.select selector rem))))
        (.register ch selector SelectionKey/OP_READ)
        (let [buf (ByteBuffer/allocate 65536)
              baos (java.io.ByteArrayOutputStream.)]
          (loop []
            (let [rem (- deadline (System/currentTimeMillis))]
              (when (<= rem 0)
                (throw (ex-info "Unix socket read timeout" {:socket sock-path})))
              (let [ready (.select selector rem)]
                (when (zero? ready)
                  (throw (ex-info "Unix socket read timeout" {:socket sock-path})))
                (.clear (.selectedKeys selector))
                (.clear buf)
                (let [n (.read ch buf)]
                  (cond
                    (neg? n) (String. (.toByteArray baos) StandardCharsets/UTF_8)
                    (zero? n) (recur)
                    :else (do
                            (.write baos (.array buf) 0 n)
                            (recur)))))))))
      (finally
        (try (.close ch) (catch Exception _))
        (try (.close selector) (catch Exception _))))))

(defn query-job-lanes! [docker-sock runner-ids token-prefixes timeout-ms]
  (try
    (let [raw (uds-http-get!
               docker-sock
               "/containers/json?all=true"
               timeout-ms)
          {:keys [status body]} (parse-http-response raw)]
      (if (= status 200)
        (let [containers (json/parse-string body)
              counts (count-job-lanes containers {:runner-ids runner-ids
                                                  :token-prefixes token-prefixes}
                                      (.getEpochSecond (Instant/now)))]
          (assoc counts :ok? true))
        {:ok? false :reason (str "docker_http_status:" status)}))
    (catch Exception e
      {:ok? false :reason (str "docker_socket_error:" (.getMessage e))})))

;; --- ClickHouse HTTP metrics client (neo CPU PSI + talos-neo etcd fsync) ----

(def neo-psi-sql
  "SELECT
     round(100 * sumIf(v - pv, ok) / nullIf(sumIf(dt, ok), 0), 2) AS psi_pct,
     dateDiff('second', max(t), now()) AS age_s,
     toString(max(t)) AS sample_at,
     sumIf(dt, ok) AS observed_s
   FROM (
     SELECT
       t, v, pv,
       dateDiff('second', pt, t) AS dt,
       (pt >= now() - INTERVAL 3 MINUTE AND v >= pv AND dt > 0 AND dt <= 180) AS ok
     FROM (
       SELECT
         TimeUnix AS t,
         Value AS v,
         lagInFrame(Value, 1) OVER w AS pv,
         lagInFrame(TimeUnix, 1) OVER w AS pt
       FROM otel.otel_metrics_sum
       WHERE ServiceName = 'proxmox-hosts-node'
         AND MetricName = 'node_pressure_cpu_waiting_seconds_total'
         AND ResourceAttributes['service.instance.id'] = {instance:String}
         AND bitAnd(Flags, 1) = 0
         AND TimeUnix >= now() - INTERVAL 4 MINUTE
       WINDOW w AS (ORDER BY TimeUnix ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)
     )
   )
   FORMAT JSON")

(def etcd-fsync-sql
  "SELECT
     ResourceAttributes['service.instance.id'] AS instance_id,
     Attributes AS attributes,
     StartTimeUnix AS start_time_unix,
     TimeUnix AS time_unix,
     dateDiff('second', TimeUnix, now()) AS age_s,
     AggregationTemporality AS temporality,
     ExplicitBounds AS explicit_bounds,
     BucketCounts AS bucket_counts
   FROM otel.otel_metrics_histogram
   WHERE ServiceName = 'etcd'
     AND MetricName = 'etcd_disk_wal_fsync_duration_seconds'
     AND Attributes['node'] = {node:String}
     AND bitAnd(Flags, 1) = 0
     AND TimeUnix >= now() - INTERVAL 4 MINUTE
   ORDER BY TimeUnix DESC
   LIMIT 10
   FORMAT JSON")

(defn- ch-query! [metrics-cfg sql params]
  (let [url (:clickhouse_url metrics-cfg)
        user (:clickhouse_user metrics-cfg)
        pw-file (:clickhouse_password_file metrics-cfg)
        pw (when (and pw-file (fs/exists? pw-file))
             (str/trim (slurp pw-file)))
        headers (cond-> {"Content-Type" "text/plain; charset=utf-8"}
                  (not (str/blank? user)) (assoc "X-ClickHouse-User" user)
                  (not (str/blank? pw)) (assoc "X-ClickHouse-Key" pw))
        query-params (into {} (map (fn [[k v]] [(str "param_" (name k)) (str v)]) params))
        resp (http/post url {:body sql
                             :headers headers
                             :query-params query-params
                             :timeout (long (or (:timeout_ms metrics-cfg) 3000))
                             :throw false})]
    (when (not= 200 (:status resp))
      (throw (ex-info (str "clickhouse_http_status:" (:status resp))
                      {:status (:status resp)})))
    (:data (json/parse-string (:body resp) true))))

(defn evaluate-clickhouse-rows
  "Pure evaluation of neo PSI and etcd WAL fsync query results with staleness checks."
  [psi-rows etcd-rows max-age-s]
  (let [psi-row (first psi-rows)
        psi-pct (some-> (:psi_pct psi-row) double)
        psi-age (some-> (:age_s psi-row) long)
        psi-obs (some-> (:observed_s psi-row) long)
        etcd-latest (first etcd-rows)
        target-key (when etcd-latest (histogram-series-key etcd-latest))
        latest-ts (:time_unix etcd-latest)
        etcd-prev (when etcd-latest
                    (first
                     (filter (fn [row]
                               (and (= target-key (histogram-series-key row))
                                    (or (nil? latest-ts)
                                        (nil? (:time_unix row))
                                        (not= (:time_unix row) latest-ts))))
                             (rest etcd-rows))))
        etcd-age (some-> (:age_s etcd-latest) long)
        etcd-deltas (when etcd-latest (histogram-bucket-deltas etcd-latest etcd-prev))
        etcd-p99 (when (and etcd-latest etcd-deltas)
                   (histogram-quantile-ms (:explicit_bounds etcd-latest) etcd-deltas 0.99))]
    (cond
      (or (nil? psi-row) (nil? psi-pct) (nil? psi-obs) (<= psi-obs 0))
      {:ok? false :reason "neo_psi_missing"}

      (or (nil? psi-age) (> psi-age max-age-s))
      {:ok? false :reason (str "neo_psi_stale:age=" psi-age "s")}

      (nil? etcd-latest)
      {:ok? false :reason "etcd_fsync_missing"}

      (or (nil? etcd-age) (> etcd-age max-age-s))
      {:ok? false :reason (str "etcd_fsync_stale:age=" etcd-age "s")}

      (nil? etcd-deltas)
      {:ok? false :reason "etcd_fsync_no_baseline"}

      (nil? etcd-p99)
      {:ok? false :reason "etcd_fsync_empty_window"}

      :else
      {:ok? true
       :neo-cpu-psi-pct psi-pct
       :neo-psi-age-s psi-age
       :neo-psi-sample-at (:sample_at psi-row)
       :etcd-fsync-p99-ms etcd-p99
       :etcd-fsync-age-s etcd-age
       :etcd-fsync-sample-at (:time_unix etcd-latest)})))

(defn query-remote-metrics! [metrics-cfg]
  (let [url (:clickhouse_url metrics-cfg)
        max-age-s (long (or (:max_age_seconds metrics-cfg) 120))]
    (if (str/blank? url)
      {:ok? false :reason "metrics_unconfigured"}
      (try
        (let [psi-rows (ch-query! metrics-cfg neo-psi-sql
                                  {:instance (or (:neo_instance metrics-cfg) "192.168.2.205:9100")})
              etcd-rows (ch-query! metrics-cfg etcd-fsync-sql
                                   {:node (or (:talos_neo_node metrics-cfg) "talos-neo")})]
          (evaluate-clickhouse-rows psi-rows etcd-rows max-age-s))
        (catch Exception e
          {:ok? false :reason (str "metrics_unreachable:" (.getMessage e))})))))

;; --- Config assembly & runtime loop -----------------------------------------

(defn with-env-var
  "Replace KEY=... in env-list if present, otherwise append it."
  [env-list k v]
  (let [prefix (str k "=")
        entry (str prefix v)
        replaced? (atom false)
        updated (mapv (fn [item]
                        (if (str/starts-with? (str item) prefix)
                          (do (reset! replaced? true) entry)
                          item))
                      (or env-list []))]
    (if @replaced? updated (conj updated entry))))

(defn build-config-toml-from-limits
  ([cfg creds limits]
   (build-config-toml-from-limits cfg creds limits nil))
  ([cfg creds limits cargo-jobs]
   (let [lanes (:lanes cfg)
         docker (:docker cfg)
         env-list (cond-> (:env_list docker)
                    (some? cargo-jobs) (with-env-var "CARGO_BUILD_JOBS" (str (long cargo-jobs))))
         runners (mapv (fn [lk]
                         (let [lc (get lanes lk)
                               {:keys [url token]} (get creds lk)]
                           {:name (:name lc)
                            :url url
                            :token token
                            :limit (get limits lk)
                            :request-concurrency (:request_concurrency lc)
                            :docker-host (:host docker)
                            :docker-image (:image docker)
                            :docker-pull-policy (:pull_policy docker)
                            :docker-privileged (boolean (:privileged docker))
                            :volumes (:volumes docker)
                            :extra-hosts (:extra_hosts docker)
                            :env-list env-list
                            :lane-key (name lk)}))
                       lane-order)]
     (render-config-toml {:concurrent (:concurrent limits)
                          :check-interval (or (:check_interval cfg) 3)
                          :runners runners}))))

(defn load-runtime-config [path]
  (json/parse-string (slurp path) true))

(defn policy-from-config [cfg]
  (let [p (:policy cfg)]
    (merge default-policy
           (cond-> {}
             (:light_floor p) (assoc :light-floor (:light_floor p))
             (:light_limit p) (assoc :light-limit (:light_limit p))
             (:medium_limit p) (assoc :medium-limit (:medium_limit p))
             (:medium_pressure_limit p) (assoc :medium-pressure-limit (:medium_pressure_limit p))
             (:min_heavy p) (assoc :min-heavy (:min_heavy p))
             (:max_heavy p) (assoc :max-heavy (:max_heavy p))
             (:fail_safe_heavy p) (assoc :fail-safe-heavy (:fail_safe_heavy p))
             (:fail_safe_cargo_jobs p) (assoc :fail-safe-cargo-jobs (:fail_safe_cargo_jobs p))
             (:cargo_jobs_min p) (assoc :cargo-jobs-min (:cargo_jobs_min p))
             (:cargo_jobs_max p) (assoc :cargo-jobs-max (:cargo_jobs_max p))
             (:neo_psi_max_pct p) (assoc :neo-psi-max-pct (:neo_psi_max_pct p))
             (:etcd_fsync_p99_max_ms p) (assoc :etcd-fsync-p99-max-ms (:etcd_fsync_p99_max_ms p))
             (:mem_available_min_gib p) (assoc :mem-available-min-gib (:mem_available_min_gib p))
             (:disk_free_min_gib p) (assoc :disk-free-min-gib (:disk_free_min_gib p))
             (:io_full_max_pct p) (assoc :io-full-max-pct (:io_full_max_pct p))
             (:brake_samples p) (assoc :brake-samples (:brake_samples p))
             (:scale_up_cooldown_ms p) (assoc :scale-up-cooldown-ms (:scale_up_cooldown_ms p))
             (:interval_seconds p) (assoc :interval-seconds (:interval_seconds p))
             (contains? p :enable_borrowing) (assoc :enable-borrowing (boolean (:enable_borrowing p)))
             (:weight_light p) (assoc :weight-light (:weight_light p))
             (:weight_medium p) (assoc :weight-medium (:weight_medium p))
             (:weight_heavy p) (assoc :weight-heavy (:weight_heavy p))
             (:borrow_medium_max p) (assoc :borrow-medium-max (:borrow_medium_max p))
             (contains? p :borrow_heavy_max) (assoc :borrow-heavy-max (:borrow_heavy_max p))))))

(defn seed-once! [cfg]
  (let [policy (policy-from-config cfg)
        creds (load-runner-credentials! (:lanes cfg))
        limits {:light (long (max (:light-floor policy) (:light-limit policy)))
                :medium (long (max 1 (min (:medium-limit policy) (:medium-pressure-limit policy))))
                :heavy (long (min (:max-heavy policy) (:fail-safe-heavy policy)))}
        limits (assoc limits :concurrent (+ (:light limits) (:medium limits) (:heavy limits)))
        cargo-jobs (clamp (:fail-safe-cargo-jobs policy)
                          (:cargo-jobs-min policy)
                          (:cargo-jobs-max policy))
        toml (build-config-toml-from-limits cfg creds limits cargo-jobs)
        cfg-res (atomic-write-if-changed! (:config_toml_path cfg) toml "rw-------")
        cargo-res (atomic-write-if-changed! (:cargo_jobs_path cfg)
                                            (str cargo-jobs "\n")
                                            "rw-r--r--")]
    (log-event! :info :seeded
                {:limits limits
                 :cargo_jobs cargo-jobs
                 :config_wrote (:wrote? cfg-res)
                 :cargo_jobs_wrote (:wrote? cargo-res)})))

(defn run-tick! [cfg policy state dry-run?]
  (let [now-ms (System/currentTimeMillis)
        local (read-local-telemetry! (:disk_path cfg))
        protected-load (read-protected-load! (:protected_cgroup_path cfg))
        metrics (query-remote-metrics! (:metrics cfg))
        creds-res (try
                    {:ok? true :creds (load-runner-credentials! (:lanes cfg))}
                    (catch Exception e
                      {:ok? false :reason (str "credentials_error:" (.getMessage e))}))
        runner-ids (into {} (map (fn [[lk lc]] [lk (:runner_id lc)]) (:lanes cfg)))
        token-prefixes (when (:ok? creds-res)
                         (into {} (map (fn [[lk {:keys [token]}]] [lk (shorten-token token)])
                                       (:creds creds-res))))
        running (query-job-lanes! (get-in cfg [:docker :socket_path])
                                  runner-ids
                                  token-prefixes
                                  (long (or (get-in cfg [:metrics :timeout_ms]) 3000)))
        decision (decide-budget state {:local local :metrics metrics :running running :now-ms now-ms} policy)
        write-results
        (if dry-run?
          {:config_wrote false :cargo_jobs_wrote false :dry_run true}
          (let [cargo-res (atomic-write-if-changed! (:cargo_jobs_path cfg)
                                                      (str (:cargo-jobs decision) "\n")
                                                      "rw-r--r--")
                cfg-res (if (:ok? creds-res)
                          (let [toml (build-config-toml-from-limits cfg (:creds creds-res) (:limits decision) (:cargo-jobs decision))]
                            (atomic-write-if-changed! (:config_toml_path cfg) toml "rw-------"))
                          {:wrote? false :skipped_reason (:reason creds-res)})]
            {:config_wrote (:wrote? cfg-res)
             :config_skipped (:skipped_reason cfg-res)
             :cargo_jobs_wrote (:wrote? cargo-res)
             :dry_run false}))
        status (merge {:ts (now-iso)
                       :dry_run dry-run?
                       :mode (name (:mode decision))
                       :reasons (:reasons decision)
                       :limits (:limits decision)
                       :adaptive (:adaptive decision)
                       :borrowed (:borrowed decision)
                       :cargo_jobs (:cargo-jobs decision)
                       :local local
                       :metrics metrics
                       :running running
                       :protected protected-load}
                      write-results)]
    (when-let [status-path (:status_path cfg)]
      (atomic-write-if-changed! status-path (str (json/generate-string status {:pretty true}) "\n") "rw-r--r--"))
    (log-event! (if (#{:emergency :brake :fail-safe} (:mode decision)) :warn :info)
                :tick
                (dissoc status :ts))
    ;; Persist pre-borrowing adaptive ceilings so lending a slot never erases
    ;; the controller's remembered capacity or restarts scale-up cooldown.
    {:heavy (get-in decision [:adaptive :heavy])
     :medium (get-in decision [:adaptive :medium])
     :signals (:signals decision)
     :calm-since-ms (:calm-since-ms decision)}))

(defn parse-cli [args]
  (loop [xs args
         opts {:config "/etc/build-budget/config.json"
               :mode :loop
               :dry-run-override nil}]
    (if (empty? xs)
      opts
      (let [[a b & more] xs]
        (case a
          "--config" (recur more (assoc opts :config b))
          "--seed-once" (recur (rest xs) (assoc opts :mode :seed-once))
          "--once" (recur (rest xs) (assoc opts :mode :once))
          "--dry-run" (recur (rest xs) (assoc opts :dry-run-override true))
          "--live" (recur (rest xs) (assoc opts :dry-run-override false))
          (throw (ex-info (str "Unknown CLI argument: " a) {:arg a})))))))

(defn -main [& args]
  (let [{:keys [config mode dry-run-override]} (parse-cli args)
        cfg (load-runtime-config config)
        policy (policy-from-config cfg)
        env-dry-run (System/getenv "DRY_RUN")
        dry-run? (cond
                   (some? dry-run-override) dry-run-override
                   (some? env-dry-run) (not (#{"0" "false" "no"} (str/lower-case env-dry-run)))
                   :else (if (contains? cfg :dry_run) (boolean (:dry_run cfg)) true))]
    (if (= mode :seed-once)
      (seed-once! cfg)
      (let [interval-ms (* 1000 (long (:interval-seconds policy)))]
        (log-event! :info :startup {:dry_run dry-run? :mode (name mode) :interval_seconds (:interval-seconds policy)})
        ;; Start from the limits that seed-once! writes.
        (loop [state {:heavy (min (:max-heavy policy) (:fail-safe-heavy policy))
                      :medium (max 1 (min (:medium-limit policy) (:medium-pressure-limit policy)))
                      :calm-since-ms nil}]
          (let [next-state (try
                             (run-tick! cfg policy state dry-run?)
                             (catch Exception e
                               (log-event! :error :tick_failed {:error (.getMessage e)})
                               state))]
            (when (not= mode :once)
              (Thread/sleep interval-ms)
              (recur next-state))))))))

(when (= *file* (System/getProperty "babashka.file"))
  (apply -main *command-line-args*))
