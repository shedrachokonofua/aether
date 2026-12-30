#!/usr/bin/env bb
(ns check-yuba-ci
  (:require [babashka.fs :as fs]
            [babashka.process :as proc]
            [cheshire.core :as json]
            [clj-yaml.core :as yaml]
            [clojure.set :as set]
            [clojure.string :as str]
            [clojure.test :refer [deftest is testing run-tests]]))

(defn stub! [bin name body]
  (let [file (fs/path bin name)]
    (spit (str file) (str "#!/usr/bin/env bash\n" body "\n"))
    (fs/set-posix-file-permissions file "rwx------")))

(deftest exit-classification
  (fs/with-temp-dir [dir {}]
    (let [bin (fs/create-dirs (fs/path dir "bin"))
          scripts (fs/create-dirs (fs/path dir "scripts"))]
      (doseq [file ["ci-yuba-env.sh" "ci-yuba-apply.bb" "ci-yuba-release-pins.bb"]]
        (fs/copy (fs/path "scripts" file) scripts))
      (fs/create-dirs (fs/path dir "tofu/k8s-apps"))
      (spit (str (fs/path dir "tofu/k8s-apps/daimyo_release.tf"))
            "locals {\n  daimyo_chart_release = \"0123456789abcdef0123456789abcdef01234567\"\n}\n")
      (stub! bin "bao" "exit \"$LOGIN_RC\"")
      (stub! bin "git" "exit 0")
      (stub! bin "yuba" "if [[ $1 == status ]]; then printf 'k8s-apps  tofu  aaaa1111  aaaa1111  -  converged\\n'; exit \"$STATUS_RC\"; fi; exit \"$APPLY_RC\"")
      (doseq [[login status apply-rc expected stage outcome]
              [[2 0 0 1 "openbao" "failed"]
               [0 2 0 1 "status" "failed"]
               [0 0 2 2 "apply" "deferred"]
               [0 0 1 1 "apply" "failed"]
               [0 0 0 0 "apply" "success"]]]
        (testing (str stage " " outcome)
          (let [env {"HOME" (str dir) "PATH" (str bin ":" (System/getenv "PATH"))
                     "YUBA_OTLP_ENDPOINT" "" "YUBA_LEDGER_BUCKET" "test" "YUBA_LEDGER_KMS_KEY" "test"
                     "YUBA_RUNNER_MANAGEMENT_STACK_HOST" "test" "AWS_ACCESS_KEY_ID" "test"
                     "BAO_TOKEN" "never-record-this" "LOGIN_RC" (str login)
                     "STATUS_RC" (str status) "APPLY_RC" (str apply-rc)}
                {:keys [exit out err]} @(proc/process ["bb" "scripts/ci-yuba-apply.bb"]
                                                      {:dir (str dir) :env env :out :string :err :string})
                line (last (str/split-lines out))]
            (is (= expected exit) err)
            (is (not (str/includes? out "never-record-this")))
            (is (= {:phase stage :outcome outcome}
                   (select-keys (:attributes (json/parse-string line true)) [:phase :outcome]))))))
      (let [history (slurp (str (first (fs/glob dir ".local/state/yuba/*.jsonl"))))]
        (is (= 5 (count (str/split-lines history))))
        (is (not (str/includes? history "never-record-this")))))))

;; Shared obligation derivation/classification logic (single source of truth).
(load-file "scripts/deploy-obligations.bb")

;; Stack selection and the manual gate, read from yuba.yml, yuba.preview.yml,
;; config/deploy-obligations.yml, and .gitlab-ci.yml.
(def obligations-cfg (deploy-obligations/load-config))
(def active-stacks (:active-stacks obligations-cfg))
(def preview-stacks (:preview-stacks obligations-cfg))
(def stacks (:stacks obligations-cfg))
(def derived-manual-groups (deploy-obligations/derive-manual-groups obligations-cfg))
(def derived-manual-paths (:all derived-manual-groups))
(defn load-ci [path]
  (let [root (yaml/parse-string (slurp path))
        locals (keep :local (:include root))]
    (apply merge root (map #(yaml/parse-string (slurp %)) locals))))
(def ci (load-ci ".gitlab-ci.yml"))
(def vm (yaml/parse-string (slurp "config/vm.yml")))
(def tracked
  (str/split-lines (:out (proc/shell {:out :string} "git" "ls-files"))))
(def tofu-stacks #{:identity :core :k8s-platform :k8s-apps :kestra-flows})
;; Stacks whose real apply and probes have passed. Add one here in the same
;; change that sets its apply_enabled and takes it out of the manual gate.
(def verified #{:monitoring-stack :clickhouse :notifications-stack})
(def new-stacks (remove (comp tofu-stacks key) stacks))
(def hosts (into {} (filter #(= "nixos" (:engine (val %))) stacks)))

(def glob->regex deploy-obligations/glob->regex)
(def matches? deploy-obligations/matches?)
(defn select [& files]
  (set (for [[name {:keys [watch]}] stacks :when (some #(matches? watch %) files)] name)))
(defn ci-changes [job] (mapcat :changes (get-in ci [job :rules])))
(defn gated? [& files] (boolean (some #(matches? (ci-changes :deploy-obligations-report) %) files)))
(defn auto-applied? [name]
  (let [{:keys [engine run apply_enabled]} (stacks name)]
    (and (not= run "local") (or (= engine "tofu") apply_enabled))))

(deftest stacks-stay-gated
  (is (set/subset? tofu-stacks (set (keys active-stacks))))
  (is (empty? (set/intersection (set (keys active-stacks)) (set (keys preview-stacks))))
      "active and preview configs must not declare the same stack")
  (doseq [[name _] active-stacks]
    (is (or (tofu-stacks name) (contains? verified name))
        (str name " must stay in yuba.preview.yml until verified so yuba plan --changed works")))
  (doseq [[name stack] new-stacks]
    (is (= (contains? verified name) (:apply_enabled stack)) name))
  (testing "a runner never applies to itself"
    (is (= "local" (:run (:core stacks)) (:run (:management-stack stacks)))))
  (testing "yuba.yml decides what may deploy; yuba.preview.yml stays apply_enabled: false"
    (is (matches? (ci-changes :owner-approval) "yuba.yml"))
    (is (every? #(false? (:apply_enabled %)) (vals preview-stacks)))))

(deftest hosts-match-the-flake-and-the-inventory
  (let [flake (set (map (comp keyword second)
                        (re-seq #"(?m)^\s*\./nix/hosts/([a-z0-9-]+)$" (slurp "flake.nix"))))
        address {:metatron-vantage [:estate_scanner :ip]
                 :network-file-server [:nfs :ip :vyos]
                 :management-stack [:management_stack :ip :gigahub]}]
    (is (= flake (conj (set (keys hosts)) :morpheus)))
    (doseq [[name stack] hosts
            :let [path (address name [(keyword (str/replace (clojure.core/name name) "-" "_")) :ip])]]
      (is (= [name] (keys (:hosts stack))) "one host per stack")
      (is (= (str "root@" (get-in vm path)) (get-in stack [:hosts name :address])) name))
    (is (= (str "aether@" (get-in vm [:management_stack :gateway :vyos]))
           (get-in stacks [:router :vyos :address])))))

(deftest selection
  (let [all-hosts (set (keys hosts))]
    (doseq [[label files expected]
            [["one host" ["nix/hosts/keycloak/default.nix"] #{:keycloak}]
             ["a module that another host imports" ["nix/hosts/estate-scanner/aether-scan.bb"] #{:metatron-vantage}]
             ["shared Nix inputs" ["flake.lock"] all-hosts]
             ["shared facts" ["nix/lib/facts.nix"] all-hosts]
             ["shared modules" ["nix/modules/base.nix"] all-hosts]
             ["user CA" ["nix/hosts/step-ca/certs/ssh_user_ca_key.pub"] (conj all-hosts :router)]
             ["inventory" ["config/vm.yml"] (conj all-hosts :router :identity :core)]
             ["migration with its host" ["clickhouse/migrations/047_baseline.sql"] #{:monitoring-stack :clickhouse}]
             ["migration helper" ["nix/hosts/monitoring-stack/clickhouse-goose.sh"] #{:monitoring-stack :clickhouse}]
             ["legacy schema path" ["ansible/playbooks/monitoring_stack/clickhouse/48-x.sql"] #{:monitoring-stack :clickhouse}]
             ["host without migrations" ["nix/hosts/monitoring-stack/exporters.nix"] #{:monitoring-stack}]
             ["technitium pair" ["config/technitium-settings.json"] #{:adguard :adguard-secondary}]
             ["technitium module" ["nix/hosts/common/technitium-resolver.nix"] #{:adguard :adguard-secondary}]
             ["router" ["router/config.set"] #{:router}]
             ["collector image" ["config/otel-collector-image.txt"] #{:monitoring-stack :router}]
             ["molecule artifact" ["config/daimyo-molecule-artifact.json"] #{:k8s-apps}]
             ["existing Tofu stack" ["tofu/k8s-apps/litellm.tf"] #{:k8s-apps}]
             ["unrelated" ["README.md" "docs/yuba.md"] #{}]
             ["unknown" ["nix/hosts/not-a-host/default.nix"] #{}]
             ["mixed" ["tofu/k8s-apps/litellm.tf" "router/config.set" "README.md"] #{:k8s-apps :router}]]]
      (testing label (is (= expected (apply select files)))))))

(deftest order
  (is (= ["adguard"] (get-in stacks [:adguard-secondary :depends_on])))
  (is (= ["monitoring-stack"] (get-in stacks [:clickhouse :depends_on]))))

(deftest watch-globs-are-real
  (doseq [[name {:keys [watch]}] new-stacks
          glob watch
          ;; Moved to clickhouse/. A branch from before the move can bring it back.
          :when (not= glob "ansible/playbooks/monitoring_stack/clickhouse/**")]
    (is (some #(matches? [glob] %) tracked) (str name " watches no file with " glob))))

(defn resolve-from [file path]
  (str (fs/relativize (fs/cwd) (fs/normalize (fs/absolutize (fs/path (fs/parent file) path))))))
(defn nix-inputs
  "Tracked files that a Nix file reads by path. A directory counts whole, unless
  the file only appends names to the variable it is bound to."
  [file]
  (let [code (str/replace (slurp file) #"(?m)^\s*#.*$" "")
        joined (for [[_ v path] (re-seq #"(\w+)\s*=\s*((?:\.\./)+[\w./-]+);" code)
                     [_ tail] (re-seq (re-pattern (str "\\b" v " \\+ \"(/[^\"]+)\"")) code)]
                 [path (str path tail)])
        paths (concat (map second joined)
                      (remove (set (map first joined))
                              (re-seq #"(?<![\w/.])\.{1,2}/[\w./-]+" code)))]
    (for [path (map #(resolve-from file %) paths)
          t tracked
          :when (or (= t path) (str/starts-with? t (str path "/")))]
      t)))

(deftest hosts-watch-what-their-nix-files-read
  (is (some #{"clickhouse/migrations/047_baseline.sql"}
            (nix-inputs "nix/hosts/monitoring-stack/clickhouse.nix")))
  (doseq [[name {:keys [watch]}] hosts
          file (filter #(and (str/starts-with? % "nix/hosts/") (str/ends-with? % ".nix")
                             (matches? watch %)) tracked)
          :let [facts (set (map second (re-seq #"\bfacts\.(k8s|network|ssh_authorized_keys)" (slurp file))))]
          input (concat (nix-inputs file)
                        (keep {"k8s" "tofu/home/talos_cluster.tf"
                               "network" "ansible/playbooks/home_router/configure_router.yml"
                               "ssh_authorized_keys" "config/authorized_keys"} facts))]
    (is (matches? watch input) (str name " reads " input " through " file))))

(deftest manual-gate-covers-every-unapplied-stack
  (let [unapplied (remove auto-applied? (keys stacks))]
    (is (= (set unapplied) (conj (set/difference (set (map key new-stacks)) verified) :core)))
    (is (empty? (for [file tracked
                      :when (and (some #(matches? (:watch (stacks %)) file) unapplied)
                                 (not (gated? file)))]
                  file))))
  (testing "static checklist play buttons are removed and replaced by non-manual report"
    (is (nil? (get ci :manual-deploy-required)))
    (is (nil? (get ci :manual-deploy-pending)))
    (is (some? (get ci :deploy-obligations-report)))
    (is (false? (get-in ci [:deploy-obligations-report :allow_failure])))
    (is (every? #(not= "manual" (:when %)) (get-in ci [:deploy-obligations-report :rules])))
    (is (= "$NIX_CI_IMAGE" (get-in ci [:deploy-obligations-report :image])))
    (is (not (str/includes? (str/join "\n" (get-in ci [:owner-approval :script]))
                            "It goes live with the merge."))))
  (testing "active Yuba-only paths are auto-applied and NOT manual"
    (doseq [file ["nix/hosts/monitoring-stack/collector.nix"
                  "nix/hosts/monitoring-stack/default.nix"
                  "nix/hosts/notifications-stack/default.nix"
                  "ansible/playbooks/monitoring_stack/blackbox.yml"
                  "ansible/playbooks/monitoring_stack/argos/baseline.edn"
                  "config/updates.yml"
                  "clickhouse/migrations/047_baseline.sql"
                  "config/daimyo-molecule-artifact.json"
                  "tofu/k8s-apps/litellm.tf"]]
      (let [res (deploy-obligations/classify-path obligations-cfg file)]
        (is (not (gated? file)) file)
        (is (seq (:auto res)) file)
        (is (empty? (:manual res)) file))))
  (testing "preview, core, shared, and non-Yuba paths stay manual"
    (doseq [file ["nix/hosts/ids-stack/suricata.nix"
                  "ansible/playbooks/backup_stack/sanoid.conf.j2"
                  "ansible/playbooks/network_file_server/configure_zfs.yml"
                  "tofu/main.tf"
                  "tofu/.terraform.lock.hcl"
                  "flake.lock"
                  "config/tenants.yml"
                  "config/otel-collector-image.txt"
                  "router/config.set"
                  "nix/hosts/morpheus/default.nix"]]
      (let [res (deploy-obligations/classify-path obligations-cfg file)]
        (is (gated? file) file)
        (is (seq (:manual res)) file))))
  (testing "unclassified host is flagged manual by classify-paths"
    (let [res (deploy-obligations/classify-paths obligations-cfg ["nix/hosts/not-a-host/default.nix"])]
      (is (:manual? res))
      (is (= ["unclassified"] (map :target (:manual-targets res))))))
  (testing "every tracked host and non-doc monitoring_stack file is classified"
    (is (empty? (for [file tracked
                      :when (or (str/starts-with? file "nix/hosts/")
                                (and (str/starts-with? file "ansible/playbooks/monitoring_stack/")
                                     (not (str/ends-with? file ".md"))))
                      :when (:unclassified? (deploy-obligations/classify-path obligations-cfg file))]
                  file))))
  (testing "mixed changes stay manual while reporting auto-applied stacks too"
    (is (gated? "nix/hosts/monitoring-stack/collector.nix" "nix/hosts/ids-stack/suricata.nix"))
    (let [res (deploy-obligations/classify-paths
               obligations-cfg
               ["nix/hosts/monitoring-stack/collector.nix" "nix/hosts/ids-stack/suricata.nix"])]
      (is (:manual? res))
      (is (= ["monitoring-stack"] (:auto-targets res)))
      (is (= ["ids-stack"] (map :target (:manual-targets res))))))
  (testing "auto-applied and unrelated changes stay free"
    (is (not (gated? "tofu/k8s-apps/litellm.tf" "README.md")))
    (is (not (gated? "nix/hosts/monitoring-stack/collector.nix" "README.md"))))
  (testing "rename, deletion, and incomplete diff reporting"
    (fs/with-temp-dir [dir {}]
      (let [run-git (fn [& args]
                      (str/trim (:out (apply proc/shell {:dir (str dir) :out :string :err :string} "git" args))))
            ids-file (fs/path dir "nix/hosts/ids-stack/suricata.nix")
            readme (fs/path dir "README.md")]
        (fs/create-dirs (fs/parent ids-file))
        (spit (str ids-file) "{}\n")
        (run-git "init" "-b" "main")
        (run-git "config" "user.name" "Test")
        (run-git "config" "user.email" "test@example.invalid")
        (run-git "add" ".")
        (run-git "commit" "-m" "base")
        (let [base-sha (run-git "rev-parse" "HEAD")]
          (run-git "mv" "nix/hosts/ids-stack/suricata.nix" "README.md")
          (run-git "commit" "-m" "rename preview host file")
          (let [diff (proc/shell {:dir (str dir) :out :string}
                                 "git" "diff" "--name-only" "-z" "--no-renames" base-sha "HEAD")
                changed (vec (remove str/blank? (str/split (:out diff) #"\u0000")))
                res (deploy-obligations/classify-paths obligations-cfg changed)
                report (deploy-obligations/format-report {:incomplete? false :base base-sha :head "HEAD"} res)]
            (is (= ["README.md" "nix/hosts/ids-stack/suricata.nix"] (sort changed)))
            (is (:manual? res))
            (is (= ["ids-stack"] (map :target (:manual-targets res))))
            (is (str/includes? report "ids-stack [yuba-manual]"))))
        (let [incomplete (deploy-obligations/format-report
                          {:incomplete? true :base "0000000000000000" :head "HEAD" :reason "missing or all-zero base SHA"}
                          nil)]
          (is (str/includes? incomplete "WARNING: incomplete diff"))
          (is (not (str/includes? incomplete "Unsatisfied manual obligations: none"))))))))

(defn cicada-manual-deploy-paths []
  (let [lines (str/split-lines (slurp ".cicada/workflow.toml"))
        in-repo (->> lines
                     (drop-while #(not= (str/trim %) "[repo]"))
                     rest
                     (take-while #(not (re-matches #"\s*\[.*\]\s*" %)))
                     (map #(str/replace % #"\s+#.*$" ""))
                     (str/join "\n"))
        [_ body] (re-find #"(?s)\bmanual_deploy_paths\s*=\s*\[(.*?)\]" in-repo)]
    (when (nil? body)
      (throw (ex-info "missing [repo] manual_deploy_paths in .cicada/workflow.toml" {})))
    (let [entries (vec (map second (re-seq #"\"([^\"]*)\"" body)))
          leftover (-> body
                       (str/replace #"\"[^\"]*\"" "")
                       (str/replace #"[\s,]+" ""))]
      (when-not (str/blank? leftover)
        (throw (ex-info (str "unexpected tokens in manual_deploy_paths: " leftover) {})))
      entries)))

(deftest cicada-manual-deploy-paths-parity
  (let [paths (cicada-manual-deploy-paths)
        ci-yuba (vec (get ci :.manual-deploy-yuba-changes))
        ci-non-yuba (vec (get ci :.manual-deploy-non-yuba-changes))]
    (is (seq paths))
    (testing "every glob satisfies cicada-policy and check-yuba-ci safety rules"
      (doseq [p paths]
        (is (nil? (deploy-obligations/valid-cicada-glob? p)) (str p ": " (deploy-obligations/valid-cicada-glob? p)))))
    (testing "exact canonical parity between derived manifest, .gitlab/ci/deploy.yml, and .cicada/workflow.toml"
      (is (= (:yuba derived-manual-groups) ci-yuba)
          "update .manual-deploy-yuba-changes in .gitlab/ci/deploy.yml")
      (is (= (:non-yuba derived-manual-groups) ci-non-yuba)
          "update .manual-deploy-non-yuba-changes in .gitlab/ci/deploy.yml")
      (is (= derived-manual-paths (vec (sort (concat ci-yuba ci-non-yuba)))))
      (is (= derived-manual-paths paths)
          "run `bb scripts/deploy-obligations.bb derive` and update .cicada/workflow.toml"))
    (testing "every CI rules:changes block stays within GitLab's 50-entry limit"
      (doseq [job [:deploy-obligations-report :yuba-validate]
              rule (get-in ci [job :rules])
              :when (:changes rule)]
        (is (<= (count (:changes rule)) 50)
            (str (name job) " rule has " (count (:changes rule)) " entries (GitLab max is 50)"))))
    (testing "yuba-validate runs when obligation inputs change"
      (doseq [file [".cicada/workflow.toml"
                    "config/deploy-obligations.yml"
                    "scripts/deploy-obligations.bb"
                    ".gitlab/ci/deploy.yml"
                    ".gitlab/ci/alerts.yml"]]
        (is (matches? (ci-changes :yuba-validate) file) file)))))

(deftest ci-image-pins-and-defaults
  (testing "shared NIX_CI_IMAGE variable is used across .gitlab/ci/*.yml"
    (is (= "nixos/nix:2.36.0" (get-in ci [:variables :NIX_CI_IMAGE])))
    (doseq [f (fs/glob ".gitlab/ci" "*.yml")]
      (is (not (re-find #"(?m)^\s*image:\s*nixos/nix:" (slurp (str f))))
          (str f " must reference $NIX_CI_IMAGE instead of hardcoding nixos/nix"))))
  (testing "grafana-alerts-test tracks clickhouse.nix image pin"
    (let [ch-nix (slurp "nix/hosts/monitoring-stack/clickhouse.nix")
          [_ ch-image] (re-find #"(?m)^\s*image\s*=\s*\"([^\"]+)\";" ch-nix)
          service-image (-> ci :grafana-alerts-test :services first :name)]
      (is (some? ch-image))
      (is (= ch-image service-image))
      (is (= [""] (get-in ci [:grafana-alerts-test :image :entrypoint])))
      (is (matches? (ci-changes :grafana-alerts-test) "nix/hosts/monitoring-stack/clickhouse.nix"))))
  (testing "yuba.yml and management-stack omit redundant defaults"
    (let [yuba-cfg (yaml/parse-string (slurp "yuba.yml"))
          runner-nix (slurp "nix/hosts/management-stack/default.nix")]
      (is (= "30m" (get-in yuba-cfg [:defaults :max_duration])))
      (doseq [s [:core :k8s-platform :k8s-apps]]
        (is (nil? (get-in yuba-cfg [:stacks s :max_duration])) (str s " must inherit defaults.max_duration")))
      (doseq [s [:identity :kestra-flows]]
        (is (= "15m" (get-in yuba-cfg [:stacks s :max_duration])) (str s " must keep 15m override")))
      (is (re-find #"(?m)^\s*concurrent\s*=\s*1;" runner-nix))
      (is (not (re-find #"(?m)^\s*limit\s*=\s*1;" runner-nix))))))

(deftest this-check-runs-when-its-inputs-change
  (is (empty? (for [file tracked
                    :when (and (some #(matches? (:watch (val %)) file) new-stacks)
                               (not (matches? (ci-changes :yuba-validate) file)))]
                file)))
  (is (matches? (ci-changes :yuba-validate) ".gitlab/ci/services.yml")))

(deftest molecule-pin-gates-yuba-apply
  (let [apply-needs (get-in ci [:yuba-apply :needs])
        pin-rules (get-in ci [:molecule-pin :rules])
        push-mr-rule (first (filter :changes pin-rules))
        unconditional-rules (remove :changes pin-rules)]
    (is (some #(= {:job "molecule-pin" :optional true} %) apply-needs)
        "yuba-apply must wait on molecule-pin when present without failing unrelated pipelines")
    (is (not (get-in ci [:molecule-pin :allow_failure]))
        "molecule-pin must fail closed")
    (is (some? push-mr-rule))
    (is (str/includes? (:if push-mr-rule) "$CI_PIPELINE_SOURCE == \"merge_request_event\""))
    (is (str/includes? (:if push-mr-rule) "$CI_PIPELINE_SOURCE == \"push\""))
    (doseq [file ["tofu/k8s-apps/daimyo.tf"
                  "tofu/k8s-apps/daimyo_release.tf"
                  "config/daimyo-molecule-artifact.json"
                  "scripts/ci-molecule-pin.sh"
                  "scripts/ci-nix-run.sh"
                  "flake.lock"
                  ".gitlab-ci.yml"
                  ".gitlab/ci/services.yml"
                  ".gitlab/ci/yuba.yml"]]
      (is (matches? (:changes push-mr-rule) file) file))
    (is (not (matches? (:changes push-mr-rule) "README.md")))
    (is (not (matches? (:changes push-mr-rule) "tofu/k8s-apps/litellm.tf")))
    (is (some #(and (str/includes? (:if %) "$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH")
                    (str/includes? (:if %) "$CI_PIPELINE_SOURCE == \"web\"")
                    (str/includes? (:if %) "$CI_PIPELINE_SOURCE == \"api\""))
              unconditional-rules)
        "web and api pipelines on main must unconditionally run molecule-pin")))

(deftest molecule-pin-runs-on-ledger-lag
  (fs/with-temp-dir [dir {}]
    (let [bin (fs/create-dirs (fs/path dir "bin"))
          scripts (fs/create-dirs (fs/path dir "scripts"))
          daimyo (fs/path dir "tofu/k8s-apps/daimyo.tf")
          daimyo-release (fs/path dir "tofu/k8s-apps/daimyo_release.tf")
          artifact (fs/path dir "config/daimyo-molecule-artifact.json")
          readme (fs/path dir "README.md")
          marker (fs/path dir "applied")
          nix-marker (fs/path dir "nix-run")
          run-git (fn [& args]
                    (let [res (apply proc/shell {:dir (str dir) :out :string :err :string} "git" args)]
                      (str/trim (:out res))))]
      (doseq [file ["ci-yuba-env.sh" "ci-yuba-apply.bb" "ci-yuba-release-pins.bb"]]
        (fs/copy (fs/path "scripts" file) scripts))
      (fs/create-dirs (fs/parent daimyo))
      (fs/create-dirs (fs/parent artifact))
      (spit (str daimyo) "pin = \"v1\"\n")
      (spit (str daimyo-release)
            "locals {\n  daimyo_chart_release = \"0123456789abcdef0123456789abcdef01234567\"\n}\n")
      (spit (str artifact) "{}\n")
      (spit (str readme) "hello\n")
      (spit (str (fs/path scripts "ci-molecule-pin.sh"))
            "#!/usr/bin/env bash\nexit \"${PIN_RC:-0}\"\n")
      (fs/set-posix-file-permissions (fs/path scripts "ci-molecule-pin.sh") "rwx------")
      (spit (str (fs/path scripts "ci-nix-run.sh"))
            (str "#!/usr/bin/env bash\ntouch " nix-marker "\n"
                 "while [ $# -gt 0 ] && [ \"$1\" != \"--\" ]; do shift; done\n"
                 "shift\nexec \"$@\"\n"))
      (fs/set-posix-file-permissions (fs/path scripts "ci-nix-run.sh") "rwx------")
      (run-git "init" "-b" "main")
      (run-git "config" "user.name" "Test")
      (run-git "config" "user.email" "test@example.invalid")
      (run-git "add" ".")
      (run-git "commit" "-m" "baseline")
      (let [sha-base (subs (run-git "rev-parse" "HEAD") 0 8)]
        ;; Push A updates daimyo.tf (failing molecule-pin); push B only touches README.md;
        ;; push C updates only config/daimyo-molecule-artifact.json; push D only touches README.md;
        ;; push E updates only tofu/k8s-apps/daimyo_release.tf; push F only touches README.md.
        (spit (str daimyo) "pin = \"v2-broken\"\n")
        (run-git "add" "tofu/k8s-apps/daimyo.tf")
        (run-git "commit" "-m" "push A")
        (spit (str readme) "updated\n")
        (run-git "add" "README.md")
        (run-git "commit" "-m" "push B")
        (let [sha-after-b (subs (run-git "rev-parse" "HEAD") 0 8)]
          (spit (str artifact) "{\"schema_version\":1}\n")
          (run-git "add" "config/daimyo-molecule-artifact.json")
          (run-git "commit" "-m" "push C")
          (spit (str readme) "updated again\n")
          (run-git "add" "README.md")
          (run-git "commit" "-m" "push D")
          (let [sha-after-d (subs (run-git "rev-parse" "HEAD") 0 8)]
            (spit (str daimyo-release)
                  "locals {\n  daimyo_chart_release = \"fedcba9876543210fedcba9876543210fedcba98\"\n}\n")
            (run-git "add" "tofu/k8s-apps/daimyo_release.tf")
            (run-git "commit" "-m" "push E")
            (spit (str readme) "updated third\n")
            (run-git "add" "README.md")
            (run-git "commit" "-m" "push F")
            (let [sha-head (subs (run-git "rev-parse" "HEAD") 0 8)]
              (stub! bin "bao" "exit 0")
              (stub! bin "crane" "exit 0")
              (stub! bin "jq" "exit 0")
              (stub! bin "yuba"
                     (str "if [[ $1 == status ]]; then printf '%s\\n' \"$STATUS_LINE\"; exit 0; fi\n"
                          "touch " marker "\nexit 0"))
              (let [base-env {"HOME" (str dir) "PATH" (str bin ":" (System/getenv "PATH"))
                              "YUBA_OTLP_ENDPOINT" "" "YUBA_LEDGER_BUCKET" "test"
                              "YUBA_LEDGER_KMS_KEY" "test" "YUBA_RUNNER_MANAGEMENT_STACK_HOST" "test"
                              "AWS_ACCESS_KEY_ID" "test" "BAO_TOKEN" "test"}
                    run! (fn [extra]
                           (fs/delete-if-exists marker)
                           (fs/delete-if-exists nix-marker)
                           (let [{:keys [exit out err]} @(proc/process ["bb" "scripts/ci-yuba-apply.bb"]
                                                                       {:dir (str dir) :env (merge base-env extra)
                                                                        :out :string :err :string})]
                             {:exit exit :err err
                              :event (json/parse-string (last (str/split-lines out)) true)
                              :applied? (fs/exists? marker)
                              :used-nix-run? (fs/exists? nix-marker)}))]
                (testing "ledger lag with failing pin blocks yuba apply"
                  (let [r (run! {"STATUS_LINE" (str "k8s-apps  tofu  " sha-base "  " sha-base "  -  converged")
                                 "PIN_RC" "1"})]
                    (is (= 1 (:exit r)) (:err r))
                    (is (= {:phase "molecule-pin" :outcome "failed"}
                           (select-keys (:attributes (:event r)) [:phase :outcome])))
                    (is (not (:applied? r)))))
                (testing "ledger lag on manifest-only change blocks yuba apply"
                  (let [r (run! {"STATUS_LINE" (str "k8s-apps  tofu  " sha-after-b "  " sha-after-b "  -  converged")
                                 "PIN_RC" "1"})]
                    (is (= 1 (:exit r)) (:err r))
                    (is (= {:phase "molecule-pin" :outcome "failed"}
                           (select-keys (:attributes (:event r)) [:phase :outcome])))
                    (is (not (:applied? r)))))
                (testing "ledger lag on daimyo_release.tf-only change blocks yuba apply"
                  (let [r (run! {"STATUS_LINE" (str "k8s-apps  tofu  " sha-after-d "  " sha-after-d "  -  converged")
                                 "PIN_RC" "1"})]
                    (is (= 1 (:exit r)) (:err r))
                    (is (= {:phase "molecule-pin" :outcome "failed"}
                           (select-keys (:attributes (:event r)) [:phase :outcome])))
                    (is (not (:applied? r)))))
                (testing "ledger lag falls back to ci-nix-run.sh when crane is absent"
                  (let [no-crane-bin (fs/create-dirs (fs/path dir "no-crane-bin"))]
                    (stub! no-crane-bin "bao" "exit 0")
                    (stub! no-crane-bin "yuba"
                           (str "if [[ $1 == status ]]; then printf '%s\\n' \"$STATUS_LINE\"; exit 0; fi\n"
                                "touch " marker "\nexit 0"))
                    (let [stripped-path (str/join ":" (cons (str no-crane-bin)
                                                            (remove #(fs/exists? (fs/path % "crane"))
                                                                    (str/split (System/getenv "PATH") #":"))))
                          r (run! {"PATH" stripped-path
                                   "STATUS_LINE" (str "k8s-apps  tofu  " sha-base "  " sha-base "  -  converged")
                                   "PIN_RC" "0"})]
                      (is (= 0 (:exit r)) (:err r))
                      (is (:used-nix-run? r))
                      (is (:applied? r)))))
                (testing "missing or unknown k8s-apps ledger SHA fails closed"
                  (let [r (run! {"STATUS_LINE" "k8s-apps  tofu  -  -  -  converged"
                                 "PIN_RC" "1"})]
                    (is (= 1 (:exit r)) (:err r))
                    (is (= "molecule-pin" (get-in r [:event :attributes :phase])))
                    (is (not (:applied? r)))))
                (testing "converged k8s-apps with no daimyo.tf, release pin, or manifest diff skips pin check"
                  (let [r (run! {"STATUS_LINE" (str "k8s-apps  tofu  " sha-head "  " sha-head "  -  converged")
                                 "PIN_RC" "1"})]
                    (is (= 0 (:exit r)) (:err r))
                    (is (:applied? r))))
                (testing "invalid release file blocks yuba apply even when converged"
                  (spit (str daimyo-release) "resource \"kubernetes_role_binding\" \"x\" {}\n")
                  (let [r (run! {"STATUS_LINE" (str "k8s-apps  tofu  " sha-head "  " sha-head "  -  converged")
                                 "PIN_RC" "0"})]
                    (is (= 1 (:exit r)) (:err r))
                    (is (= {:phase "release-pins" :outcome "failed"}
                           (select-keys (:attributes (:event r)) [:phase :outcome])))
                    (is (str/includes? (:err r) "daimyo_release.tf:1:"))
                    (is (not (:applied? r)))))))))))))

(deftest release-pin-guard
  (let [guard (str (fs/absolutize "scripts/ci-yuba-release-pins.bb"))]
    (testing "current repository release files pass"
      (doseq [f ["tofu/k8s-apps/daimyo_release.tf"
                 "tofu/k8s-apps/metatron_release.tf"
                 "tofu/k8s-apps/orion_release.tf"]]
        (is (fs/exists? f) f))
      (let [{:keys [exit out err]} @(proc/process ["bb" guard] {:out :string :err :string})]
        (is (= 0 exit) (str out err))))
    (testing "yuba-validate watches all release files and guard script"
      (doseq [file ["tofu/k8s-apps/daimyo_release.tf"
                    "tofu/k8s-apps/metatron_release.tf"
                    "tofu/k8s-apps/orion_release.tf"
                    "tofu/other/example_release.tf"
                    "scripts/ci-yuba-release-pins.bb"]]
        (is (matches? (ci-changes :yuba-validate) file) file)))
    (testing "owner-approval keeps gating daimyo.tf and guard while excluding daimyo_release.tf"
      (is (matches? (ci-changes :owner-approval) "tofu/k8s-apps/daimyo.tf"))
      (is (matches? (ci-changes :owner-approval) "scripts/ci-yuba-release-pins.bb"))
      (is (not (matches? (ci-changes :owner-approval) "tofu/k8s-apps/daimyo_release.tf"))))
    (testing "valid release file syntax is accepted"
      (fs/with-temp-dir [dir {}]
        (let [file (fs/path dir "tofu/k8s-apps/sample_release.tf")]
          (fs/create-dirs (fs/parent file))
          (spit (str file)
                (str "# top comment\n"
                     "\n"
                     "locals {\n"
                     "  # pipeline 34247\n"
                     "  daimyo_chart_release = \"cac5635df7e7fc7ba04371ea790014e061129d78\"\n"
                     "\tdaimyo_server_tag   = \"sha256:" (apply str (repeat 64 "a")) "\" # trailing comment\n"
                     "}\n"))
          (let [{:keys [exit out err]} @(proc/process ["bb" guard] {:dir (str dir) :out :string :err :string})]
            (is (= 0 exit) (str out err))))))
    (testing "invalid release files fail closed with file, line, and reason"
      (let [hex64 (apply str (repeat 64 "0"))]
        (doseq [[label content expected-line expected-substr]
                [["resource block"
                  "resource \"kubernetes_role_binding\" \"x\" {}\n"
                  ":1:" "locals"]
                 ["variable block"
                  "variable \"x\" {}\n"
                  ":1:" "locals"]
                 ["module block"
                  "module \"x\" {}\n"
                  ":1:" "locals"]
                 ["second repository string"
                  (str "locals {\n  daimyo_echo_digest = \"registry.example/other@sha256:" hex64 "\"\n}\n")
                  ":2:" "repository"]
                 ["interpolation"
                  "locals {\n  daimyo_chart_release = \"${local.other}\"\n}\n"
                  ":2:" "interpolation"]
                 ["function call"
                  "locals {\n  daimyo_chart_release = lower(\"ABCDEF\")\n}\n"
                  ":2:" "invalid assignment"]
                 ["non-hex tag value"
                  "locals {\n  daimyo_server_tag = \"latest\"\n}\n"
                  ":2:" "[0-9a-f]{40}"]
                 ["block comment"
                  "/* comment */\nlocals {\n}\n"
                  ":1:" "block comment"]
                 ["carriage return comment smuggle"
                  "locals {\n  # ok\rresource \"kubernetes_role_binding\" \"x\" {}\n}\n"
                  ":2:" "CR"]
                 ["unclosed locals block"
                  "locals {\n  daimyo_chart_release = \"0123456789abcdef0123456789abcdef01234567\"\n"
                  ":1:" "unclosed"]
                 ["nested locals block"
                  "locals {\nlocals {\n}\n}\n"
                  ":2:" "nested"]
                 ["stray closing brace"
                  "}\n"
                  ":1:" "unexpected closing brace"]
                 ["duplicate local name"
                  "locals {\n  a = \"0123456789abcdef0123456789abcdef01234567\"\n  a = \"fedcba9876543210fedcba9876543210fedcba98\"\n}\n"
                  ":3:" "duplicate"]
                 ["uppercase name"
                  "locals {\n  Bad = \"0123456789abcdef0123456789abcdef01234567\"\n}\n"
                  ":2:" "release-file grammar"]
                 ["vertical tab control char"
                  "locals {\n  # ok\u000b\n}\n"
                  ":2:" "control character"]]]
          (testing label
            (fs/with-temp-dir [dir {}]
              (let [file (fs/path dir "tofu/k8s-apps/bad_release.tf")]
                (fs/create-dirs (fs/parent file))
                (spit (str file) content)
                (let [{:keys [exit err]} @(proc/process ["bb" guard] {:dir (str dir) :out :string :err :string})]
                  (is (not= 0 exit) label)
                  (is (str/includes? err "bad_release.tf") (str label ": " err))
                  (is (str/includes? err expected-line) (str label ": " err))
                  (is (str/includes? err expected-substr) (str label ": " err)))))))))
    (testing "missing or invalid UTF-8 bytes and empty tofu dir fail closed"
      (fs/with-temp-dir [dir {}]
        (let [{:keys [exit err]} @(proc/process ["bb" guard] {:dir (str dir) :out :string :err :string})]
          (is (not= 0 exit))
          (is (str/includes? err "tofu"))))
      (fs/with-temp-dir [dir {}]
        (let [file (fs/path dir "tofu/k8s-apps/raw_release.tf")]
          (fs/create-dirs (fs/parent file))
          (java.nio.file.Files/write file (byte-array [(byte -1) (byte -2)]) (make-array java.nio.file.OpenOption 0))
          (let [{:keys [exit err]} @(proc/process ["bb" guard] {:dir (str dir) :out :string :err :string})]
            (is (not= 0 exit))
            (is (str/includes? err "raw_release.tf"))
            (is (str/includes? err ":0:"))))))))

(let [{:keys [fail error]} (run-tests 'check-yuba-ci)]
  (System/exit (if (zero? (+ fail error)) 0 1)))
