#!/usr/bin/env bb
(ns check-yuba-ci
  (:require [babashka.fs :as fs]
            [babashka.process :as proc]
            [cheshire.core :as json]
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
      (doseq [file ["ci-yuba-env.sh" "ci-yuba-apply.bb"]]
        (fs/copy (fs/path "scripts" file) scripts))
      (stub! bin "bao" "exit \"$LOGIN_RC\"")
      (stub! bin "yuba" "if [[ $1 == status ]]; then exit \"$STATUS_RC\"; fi; exit \"$APPLY_RC\"")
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

(let [{:keys [fail error]} (run-tests 'check-yuba-ci)]
  (System/exit (if (zero? (+ fail error)) 0 1)))
