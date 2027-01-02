#!/usr/bin/env bb
;; Proves the Backrest receipt exporter and its deployment tag. It runs the
;; unmodified playbook with real ansible-playbook against the local machine and
;; a recording systemctl stub, then runs the exporter that the playbook wrote
;; against a local Backrest stub.
;;
;; The run writes the fixed paths of the playbook (/usr/local/bin, /var/lib), so
;; it needs root in a disposable container and refuses to start without CI set.
;; It needs ansible-playbook and python3 on PATH and reads no repository secret.
(require '[babashka.fs :as fs]
         '[babashka.process :as p]
         '[cheshire.core :as json]
         '[clojure.java.io :as io]
         '[clojure.set :as set]
         '[clojure.string :as str])
(import '[java.io ByteArrayOutputStream]
        '[java.net InetAddress InetSocketAddress ServerSocket Socket])

(def repo (str (fs/parent (fs/parent (fs/canonicalize *file*)))))
(def playbook (str repo "/ansible/playbooks/backup_stack/configure_offsite_backups/site.yml"))
(def tag "backrest-operation-metrics")
(def exporter-task "Create restic metrics HTTP exporter")
(def exporter-path "/usr/local/bin/aether-prometheus-file-exporter")
(def exporter-unit "aether-restic-metrics-exporter.service")
(def exporter-port 19100)
(def restic-metrics "/var/lib/aether-restic-metrics/metrics.prom")
(def talos-metrics "/var/lib/aether-talos-etcd-metrics/metrics.prom")
(def scrape-timeout-ms 10000)
(def max-body-bytes (* 16 1024 1024))
(def loopback (InetAddress/getByName "127.0.0.1"))

(when (str/blank? (System/getenv "CI"))
  (println "Refusing to run: this check writes system paths. Use a disposable container and set CI=1.")
  (System/exit 2))

(def tmp (str (fs/create-temp-dir {:prefix "backrest-receipt-"})))
;; The dummy backrest_port: free now, and closed until a case starts its stub.
(def backrest-port (with-open [s (ServerSocket. 0 1 loopback)] (.getLocalPort s)))

(defn check! [ok message]
  (when-not ok (throw (ex-info message {}))))

(defn equal! [expected actual what]
  (check! (= expected actual) (str what ": expected " (pr-str expected) ", got " (pr-str actual))))

;; ---------------------------------------------------------------------------
;; Results

(def expected-cases
  ["deploy/syntax-check" "deploy/tag-selection" "deploy/tagged-run-scope"
   "exporter/complete-and-idle" "exporter/busy" "exporter/saturated"
   "exporter/invalid-json" "exporter/missing-operations" "exporter/empty-operations"
   "exporter/unknown-status" "exporter/invalid-timestamp" "exporter/unexpected-instance"
   "exporter/http-500" "exporter/refused-connection" "exporter/truncated-body"
   "exporter/body-above-byte-limit" "exporter/slow-answer"
   "exporter/concurrent-scrapes-share-one-read"
   "exporter/file-metrics-with-successful-read" "exporter/file-metrics-with-failed-read"
   "exporter/no-metrics-files" "exporter/answer-marker-not-exposed"])

(def results (atom {}))

(defn run-case [case-name f]
  (try
    (f)
    (swap! results assoc case-name true)
    (println "PASS" case-name)
    (catch Exception e
      (swap! results assoc case-name false)
      (println "FAIL" (str case-name ": " (or (ex-message e) (str (class e)))))))
  (flush))

;; ---------------------------------------------------------------------------
;; Ansible fixtures

(defn write! [path content]
  (fs/create-dirs (fs/parent path))
  (spit path content)
  path)

(def systemctl-log (str tmp "/systemctl.log"))

(def inventory
  (write!
   (str tmp "/inventory/hosts.yml")
   (json/generate-string
    {:all {:hosts {:backup-stack {:ansible_connection "local"
                                  :ansible_become false
                                  :ansible_python_interpreter "{{ ansible_playbook_python }}"}}
           :vars {:aether_root (str tmp "/no-repository")
                  :backrest_port backrest-port
                  :vm {:backup_stack {:ports {:backrest backrest-port}}}
                  :secrets {} :tf_outputs {}}}})))

;; A container image can lack this directory, and copy does not create it.
(fs/create-dirs (fs/parent exporter-path))

(write! (str tmp "/ansible.cfg") "")
(write! (str tmp "/roles/common/tasks/main.yml") "[]\n")

;; Records every call. The answers describe a loaded, enabled and active unit.
(write! (str tmp "/bin/systemctl")
        (str "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> '" systemctl-log "'\n"
             "for arg in \"$@\"; do\n"
             "  case \"$arg\" in\n"
             "    show) printf 'LoadState=loaded\\nActiveState=active\\nSubState=running\\nUnitFileState=enabled\\n'; exit 0 ;;\n"
             "    is-enabled) echo enabled; exit 0 ;;\n"
             "    is-active) echo active; exit 0 ;;\n"
             "  esac\n"
             "done\n"
             "exit 0\n"))
(fs/set-posix-file-permissions (str tmp "/bin/systemctl") "rwxr-xr-x")

(defn ansible
  "Runs ansible-playbook on the real playbook with the given roles path."
  [roles-path & args]
  (let [result @(p/process (into ["ansible-playbook" "-i" inventory] (concat args [playbook]))
                           {:dir tmp
                            :out :string
                            :err :string
                            :extra-env {"ANSIBLE_CONFIG" (str tmp "/ansible.cfg")
                                        "ANSIBLE_ROLES_PATH" roles-path
                                        "ANSIBLE_LOCAL_TEMP" (str tmp "/ansible-local")
                                        "ANSIBLE_REMOTE_TEMP" (str tmp "/ansible-remote")
                                        "ANSIBLE_RETRY_FILES_ENABLED" "False"
                                        "ANSIBLE_NOCOLOR" "1"
                                        "HOME" (str tmp "/home")
                                        "LC_ALL" "C.UTF-8"
                                        "PATH" (str tmp "/bin:" (System/getenv "PATH"))}})]
    (check! (zero? (:exit result))
            (str "ansible-playbook exited " (:exit result) "\n" (:out result) (:err result)))
    (:out result)))

(def real-roles (str repo "/ansible/roles"))

;; ---------------------------------------------------------------------------
;; Deployment scope

(defn syntax-check []
  (ansible real-roles "--syntax-check"))

(defn tag-selection []
  (let [listed (->> (str/split-lines (ansible real-roles "--list-tasks" "--tags" tag))
                    (keep #(re-matches #"\s+(.*?)\s*\tTAGS: \[(.*)\]\s*" %))
                    (remove (fn [[_ task _]] (str/starts-with? task "play #")))
                    (map (fn [[_ task tags]] {:task task :tags (set (str/split tags #",\s*"))})))
        expected ["Load VM config" "Load tenant config" "Load secrets" "Load tf outputs"
                  "Check if AWS stack output directory exists" "Find AWS stack output files"
                  "Load AWS stack outputs"]]
    (equal! (conj (mapv #(hash-map :task (str "common : " %) :tags #{"always"}) expected)
                  {:task exporter-task :tags #{tag}})
            (vec listed) "selected tasks")))

(defn snapshot
  "Record system paths without reading file contents. Ignore directory timestamps:
   installing the exporter also updates its parent."
  []
  (let [entries (atom {})
        visit (fn [path attrs]
                (swap! entries assoc (str path)
                       (if (.isDirectory attrs)
                         :directory
                         [(.size attrs) (.lastModifiedTime attrs) (.fileKey attrs)]))
                :continue)]
    (doseq [root ["/etc" "/usr" "/var/lib" "/var/spool" "/root" "/home" "/mnt" "/opt" "/srv"]
            :when (fs/exists? root)]
      (fs/walk-file-tree root {:pre-visit-dir visit :visit-file visit}))
    @entries))

(defn systemctl-calls []
  (if (fs/exists? systemctl-log) (str/split-lines (slurp systemctl-log)) []))

(defn permitted-systemctl? [call]
  (let [[verb & units] (remove #(str/starts-with? % "-") (str/split call #"\s+"))]
    (or (contains? #{"show" "is-enabled" "is-active" "is-failed" "status" "cat"
                     "list-units" "list-unit-files" "is-system-running"} verb)
        (and (= "daemon-reload" verb) (empty? units))
        (and (= "restart" verb) (= [exporter-unit] units)))))

(defn tagged-run-scope []
  ;; Directories that the real host has before this playbook runs.
  (run! fs/create-dirs [(fs/parent exporter-path) "/etc/systemd/system"
                        (fs/parent restic-metrics) (fs/parent talos-metrics)])
  (doseq [path [exporter-path restic-metrics talos-metrics]]
    (check! (not (fs/exists? path {:nofollow-links true})) (str "refusing to replace " path)))
  (let [before (snapshot)
        _ (ansible (str tmp "/roles") "--tags" tag)
        after (snapshot)
        changed (->> (set/union (set (keys before)) (set (keys after)))
                     (filter #(not= (before %) (after %)))
                     sort
                     vec)
        calls (systemctl-calls)]
    (equal! [exporter-path] changed "files changed by the tagged run")
    (equal! "rwxr-xr-x" (fs/posix->str (fs/posix-file-permissions exporter-path)) "exporter mode")
    (equal! [] (vec (remove permitted-systemctl? calls)) "systemctl calls that are not permitted")
    (equal! [(str "restart " exporter-unit)] (filterv #(str/starts-with? % "restart ") calls)
            "exporter restart")))

;; ---------------------------------------------------------------------------
;; Backrest stub

(defn read-request [input]
  (let [head (ByteArrayOutputStream.)]
    (loop []
      (when-not (str/ends-with? (str head) "\r\n\r\n")
        (let [b (.read input)]
          (check! (not= -1 b) "request ended inside its headers")
          (.write head b)
          (recur))))
    (let [[request-line & header-lines] (str/split (str head) #"\r\n")
          [method path] (str/split request-line #" ")
          headers (into {} (for [line header-lines
                                 :let [[k v] (str/split line #":\s*" 2)]]
                             [(str/lower-case k) v]))
          length (parse-long (get headers "content-length" "0"))]
      {:method method
       :path path
       :headers headers
       :body (String. (.readNBytes input length) "UTF-8")})))

(defn answer!
  "Writes one answer. :declared above the body size truncates it. :trickle sends
   one body byte at a time, so each read succeeds and only a total deadline ends it."
  [output {:keys [status body declared trickle gate] :or {status 200}}]
  (let [payload (.getBytes (str body) "UTF-8")]
    (when gate (deref gate 30000 nil))
    (.write output (.getBytes (str "HTTP/1.1 " status " Stub\r\nContent-Type: application/json\r\n"
                                   "Content-Length: " (or declared (alength payload)) "\r\n"
                                   "Connection: close\r\n\r\n")
                              "UTF-8"))
    (if trickle
      (doseq [b payload]
        (.write output (int b))
        (.flush output)
        (Thread/sleep 500))
      (.write output payload))
    (.flush output)))

(defn start-stub [answer]
  (let [server (doto (ServerSocket.)
                 (.setReuseAddress true)
                 (.bind (InetSocketAddress. loopback backrest-port)))
        requests (atom [])
        received (promise)
        sockets (atom [])
        acceptor (future
                   (try
                     (loop []
                       (let [socket (.accept server)]
                         (swap! sockets conj socket)
                         (future
                           (try
                             (with-open [socket socket]
                               (swap! requests conj (read-request (.getInputStream socket)))
                               (deliver received true)
                               (answer! (.getOutputStream socket) answer))
                             ;; The exporter closes early on a rejected answer.
                             (catch Exception _ nil))))
                       (recur))
                     (catch java.net.SocketException e
                       (if (.isClosed server) true (throw e)))))]
    {:requests requests
     :received received
     :stop (fn []
             (.close server)
             ;; The port stays bound until the blocked accept returns.
             (check! (deref acceptor 5000 false) "stub did not stop")
             (run! #(.close %) @sockets))}))

;; ---------------------------------------------------------------------------
;; Exporter process and scrapes

(defn connect []
  (try
    (doto (Socket.)
      (.connect (InetSocketAddress. loopback (int exporter-port)) 1000)
      (.setSoTimeout scrape-timeout-ms))
    (catch java.net.ConnectException _ nil)))

(defn send-get [path]
  (let [socket (connect)]
    (check! socket "the exporter refused the connection")
    (doto (.getOutputStream socket)
      (.write (.getBytes (str "GET " path " HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")))
      (.flush))
    socket))

(defn read-response [socket]
  (with-open [socket socket]
    (let [text (slurp (.getInputStream socket))
          [head body] (str/split text #"\r\n\r\n" 2)]
      (check! (re-find #"^HTTP/1\.[01] \d+" (str head)) "the exporter sent no HTTP response")
      {:status (parse-long (second (re-find #" (\d+)" head))) :body (str body)})))

(defn scrape []
  (let [response (read-response (send-get "/metrics"))]
    (equal! 200 (:status response) "scrape status")
    (:body response)))

(defn with-exporter
  "Starts a new exporter, calls (f log-file) when it accepts connections and
   stops it. One read stays valid for 60 seconds, so cases cannot share one."
  [f]
  (when-let [socket (connect)]
    (.close socket)
    (check! false (str "another process already listens on port " exporter-port)))
  (let [log (str (fs/create-temp-file {:dir tmp :prefix "exporter-" :suffix ".log"}))
        process (p/process ["python3" "-u" exporter-path] {:out (io/file log) :err :out})]
    (try
      (let [deadline (+ (System/currentTimeMillis) 60000)]
        (loop []
          (check! (p/alive? process) (str "the exporter exited: " (slurp log)))
          (if-let [socket (connect)]
            (.close socket)
            (do (check! (< (System/currentTimeMillis) deadline) "the exporter did not listen within 60 s")
                (Thread/sleep 20)
                (recur)))))
      (f log)
      (finally
        (p/destroy-tree process)
        (deref process)))))

(defn observe
  "One scrape of a new exporter while the stub gives the answer. A nil answer
   leaves the Backrest port closed."
  [answer]
  (let [stub (when answer (start-stub answer))]
    (try
      (with-exporter
        (fn [log]
          (let [started (System/nanoTime)
                metrics (scrape)]
            {:metrics metrics
             :elapsed-ms (quot (- (System/nanoTime) started) 1000000)
             :requests (if stub (count @(:requests stub)) 0)
             :log (slurp log)})))
      (finally
        (when stub ((:stop stub)))))))

(defn backrest-gauges
  "The aether_backrest_operations_* samples, keyed without the prefix."
  [metrics]
  (let [samples (for [line (str/split-lines metrics)
                      :when (str/starts-with? line "aether_backrest_operations_")
                      :let [[_ gauge value] (re-matches #"aether_backrest_operations_(\w+)\s+(\S+)" line)]]
                  (do (check! gauge "invalid Backrest sample")
                      [gauge value]))]
    (check! (or (empty? samples) (apply distinct? (map first samples))) "a gauge appears twice")
    (into {} samples)))

;; ---------------------------------------------------------------------------
;; Backrest answers

(defn operation [status start-ms & {:as extra}]
  (merge {:id "1" :instanceId "backup-stack" :status status :unixTimeStartMs (str start-ms)} extra))

(defn answer-with [& operations]
  {:body (json/generate-string {:operations (vec operations)})})

(def terminal-statuses
  ["STATUS_SUCCESS" "STATUS_WARNING" "STATUS_ERROR" "STATUS_SYSTEM_CANCELLED" "STATUS_USER_CANCELLED"])

(def valid-answer (answer-with (operation "STATUS_SUCCESS" 1700000000000)))

(defn expect-success [answer covered pending due in-progress next-ms]
  (let [gauges (backrest-gauges (:metrics (observe answer)))]
    (equal! {"covered" (str covered)
             "pending" (str pending)
             "due_pending" (str due)
             "in_progress" (str in-progress)
             "next_pending_timestamp_seconds" (format "%d.%03d" (quot next-ms 1000) (mod next-ms 1000))
             "read_success" "1"}
            (dissoc gauges "observed_timestamp_seconds" "response_bytes" "read_duration_seconds")
            "gauges")
    (equal! (str (count (.getBytes (:body answer) "UTF-8"))) (gauges "response_bytes") "response_bytes")
    (check! (< (abs (- (parse-double (get gauges "observed_timestamp_seconds" "0"))
                       (/ (System/currentTimeMillis) 1000.0)))
               60)
            "observed_timestamp_seconds is not the time of this read")))

(defn expect-rejected
  "read_success is 0 and no count, timestamp or size gauge exists."
  [{:keys [metrics]}]
  (equal! {"read_success" "0"} (backrest-gauges metrics) "gauges of a rejected read"))

(defn complete-and-idle []
  (let [now (System/currentTimeMillis)
        soon (+ now 600000)]
    (expect-success
     (apply answer-with
            (operation "STATUS_PENDING" (+ now 7200000))
            (operation "STATUS_PENDING" soon)
            (map #(operation % 1700000000000) terminal-statuses))
     7 2 0 0 soon)))

(defn busy []
  ;; 12, 13 and 14 digit start times: text order differs from number order.
  (let [soon (+ (System/currentTimeMillis) 600000)]
    (expect-success
     (answer-with (operation "STATUS_INPROGRESS" 1700000000000)
                  (operation "STATUS_PENDING" 999999999999)
                  (operation "STATUS_PENDING" 10000000000000)
                  (operation "STATUS_PENDING" soon))
     4 3 1 1 soon)))

;; Each rejected answer is otherwise acceptable, so only the named fault can
;; cause the rejection.
(def rejected-answers
  {"exporter/saturated" (apply answer-with (repeat 10001 (operation "STATUS_SUCCESS" 1700000000000)))
   "exporter/invalid-json" {:body "{\"operations\": ["}
   "exporter/missing-operations" {:body "{}"}
   "exporter/empty-operations" (answer-with)
   "exporter/unknown-status" (answer-with (operation "STATUS_UNKNOWN" 1700000000000))
   "exporter/invalid-timestamp" (answer-with (operation "STATUS_SUCCESS" "17e11"))
   "exporter/unexpected-instance" (answer-with (operation "STATUS_SUCCESS" 1700000000000
                                                          :instanceId "other-host"))
   "exporter/http-500" (assoc valid-answer :status 500)
   "exporter/truncated-body" (assoc valid-answer :declared (+ 1024 (count (:body valid-answer))))
   "exporter/body-above-byte-limit"
   (update valid-answer :body #(str % (.repeat " " (- (inc max-body-bytes) (count %)))))})

(defn refused-connection []
  (try
    (.close (Socket. loopback (int backrest-port)))
    (check! false "the Backrest port is not closed")
    (catch java.net.ConnectException _ nil))
  (expect-rejected (observe nil)))

(defn slow-answer []
  (let [result (observe (assoc valid-answer :trickle true))]
    (equal! 1 (:requests result) "requests at the stub")
    (check! (< (:elapsed-ms result) scrape-timeout-ms)
            (str "the scrape took " (:elapsed-ms result) " ms"))
    (expect-rejected result)))

(defn concurrent-scrapes []
  (let [gate (promise)
        stub (start-stub (assoc valid-answer :gate gate))]
    (try
      (with-exporter
        (fn [_]
          (let [first-scrape (send-get "/metrics")
                _ (check! (deref (:received stub) 5000 false) "no request reached the stub")
                others (doall (repeatedly 3 #(send-get "/metrics")))
                ;; Accepts are ordered: an answer here means the exporter has
                ;; taken the scrapes above while the first read is still open.
                _ (equal! 404 (:status (read-response (send-get "/ready"))) "unknown path status")
                _ (deliver gate true)
                responses (mapv read-response (cons first-scrape others))
                bodies (mapv :body responses)
                requests @(:requests stub)
                request (first requests)]
            (equal! [200 200 200 200] (mapv :status responses) "scrape statuses")
            (equal! 1 (count requests) "requests at the stub")
            (equal! "POST" (:method request) "method")
            (equal! "/v1.Backrest/GetOperations" (:path request) "path")
            (equal! "application/json" (get-in request [:headers "content-type"]) "Content-Type")
            (equal! "1" (get-in request [:headers "connect-protocol-version"]) "Connect-Protocol-Version")
            (equal! {"selector" {"instanceId" "backup-stack"} "lastN" "10001"}
                    (json/parse-string (:body request)) "request body")
            (equal! "1" (get (backrest-gauges (first bodies)) "read_success") "read_success")
            (equal! 1 (count (distinct bodies)) "distinct answers to the concurrent scrapes"))))
      (finally
        (deliver gate true)
        ((:stop stub))))))

(def restic-sample "aether_check_restic_sample 11")
(def talos-sample "aether_check_talos_sample 22")

(defn with-metrics-files [f]
  (try
    (write! restic-metrics (str restic-sample "\n"))
    (write! talos-metrics (str talos-sample "\n"))
    (f)
    (finally
      (run! fs/delete-if-exists [restic-metrics talos-metrics]))))

(defn file-metrics [answer read-success]
  (with-metrics-files
    #(let [{:keys [metrics]} (observe answer)
           lines (set (str/split-lines metrics))]
       (equal! read-success (get (backrest-gauges metrics) "read_success") "read_success")
       (check! (contains? lines restic-sample) "the restic sample is missing")
       (check! (contains? lines talos-sample) "the Talos sample is missing"))))

(defn no-metrics-files []
  (run! fs/delete-if-exists [restic-metrics talos-metrics])
  (doseq [[answer read-success] [[valid-answer "1"] [(assoc valid-answer :status 500) "0"]]]
    (let [{:keys [metrics]} (observe answer)]
      (equal! read-success (get (backrest-gauges metrics) "read_success") "read_success")
      (check! (contains? (set (str/split-lines metrics)) "aether_restic_metrics_generation_success 0")
              "aether_restic_metrics_generation_success 0 is missing"))))

(defn marker-not-exposed []
  (let [marker "zz-answer-marker-5f1c"
        ok (operation "STATUS_SUCCESS" 1700000000000 :displayMessage marker)]
    (doseq [[answer read-success]
            [[(answer-with ok) "1"]
             [(assoc (answer-with ok) :status 500) "0"]
             [{:body (str "{\"operations\": " marker)} "0"]
             [(answer-with (assoc ok :instanceId marker)) "0"]
             [(answer-with (assoc ok :status marker)) "0"]
             [(answer-with (assoc ok :unixTimeStartMs marker)) "0"]]]
      (let [{:keys [metrics log requests]} (observe answer)]
        (equal! 1 requests "requests at the stub")
        (equal! read-success (get (backrest-gauges metrics) "read_success") "read_success")
        (check! (not (str/includes? metrics marker)) "the marker is in the metrics output")
        (check! (not (str/includes? log marker)) "the marker is in the exporter log")))))

;; ---------------------------------------------------------------------------

(try
  (run-case "deploy/syntax-check" syntax-check)
  (run-case "deploy/tag-selection" tag-selection)
  ;; Never execute an unexpectedly broad tag or an existing system exporter.
  (check! (every? true? (vals @results)) "unsafe deployment selection")
  (run-case "deploy/tagged-run-scope" tagged-run-scope)
  (check! (@results "deploy/tagged-run-scope") "unsafe deployment result")
  (run-case "exporter/complete-and-idle" complete-and-idle)
  (run-case "exporter/busy" busy)
  (doseq [case-name (filter rejected-answers expected-cases)]
    (run-case case-name #(let [result (observe (rejected-answers case-name))]
                           (equal! 1 (:requests result) "requests at the stub")
                           (expect-rejected result))))
  (run-case "exporter/refused-connection" refused-connection)
  (run-case "exporter/slow-answer" slow-answer)
  (run-case "exporter/concurrent-scrapes-share-one-read" concurrent-scrapes)
  (run-case "exporter/file-metrics-with-successful-read" #(file-metrics valid-answer "1"))
  (run-case "exporter/file-metrics-with-failed-read"
            #(file-metrics (assoc valid-answer :status 500) "0"))
  (run-case "exporter/no-metrics-files" no-metrics-files)
  (run-case "exporter/answer-marker-not-exposed" marker-not-exposed)
  (catch Exception e (println "Stopped:" (ex-message e)))
  (finally
    (fs/delete-tree tmp)))

(doseq [case-name (remove #(contains? @results %) expected-cases)]
  (println "FAIL" (str case-name ": did not run")))

(let [passed (count (filter true? (vals @results)))]
  (println (str passed "/" (count expected-cases) " cases passed"))
  (System/exit (if (= @results (zipmap expected-cases (repeat true))) 0 1)))
