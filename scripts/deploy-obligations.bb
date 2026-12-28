#!/usr/bin/env bb
(ns deploy-obligations
  (:require [babashka.process :as proc]
            [clj-yaml.core :as yaml]
            [clojure.set :as set]
            [clojure.string :as str]))

(def zero-sha-re #"^0+$")

;; Directories where a new path matching neither an active auto-applied Yuba
;; stack nor any declared manual obligation should be flagged as unclassified
;; rather than silently treated as auto-deployed.
(def unclassified-roots
  ["nix/hosts/" "ansible/playbooks/" "config/" "docker/" "router/" "secrets/" "tofu/"])

(defn expand-braces
  "Expands single-level brace globs such as `{a,b,c}` into plain globs compatible
  with both GitLab CI `rules:changes` and Cicada `path_matches_pattern`."
  [glob]
  (if-let [[full inner] (re-find #"\{([^{}]+)\}" glob)]
    (mapcat #(expand-braces (str/replace-first glob full (str/trim %)))
            (str/split inner #","))
    [glob]))

(def glob->regex
  "Covers the glob forms that yuba.yml, yuba.preview.yml, deploy-obligations.yml,
  and the CI `changes` lists use."
  (memoize
   (fn [glob]
     (re-pattern
      (str/replace glob #"\*\*/|\*\*|\*|\{|\}|,|[^*{},]+"
                   #(get {"**/" "(?:.*/)?" "**" ".*" "*" "[^/]*" "{" "(?:" "}" ")" "," "|"}
                         % (java.util.regex.Pattern/quote %)))))))

(defn matches? [globs file]
  (boolean (some #(re-matches (glob->regex %) file) globs)))

(defn valid-cicada-glob?
  "Returns nil if pattern is safe for both Cicada `paths.rs` and GitLab CI
  `rules:changes`, or an error string describing why it is rejected."
  [p]
  (cond
    (str/blank? p) "blank pattern"
    (str/starts-with? p "/") "leading slash"
    (some #{".."} (str/split p #"/")) "parent traversal `..`"
    (str/includes? p ":") "unexpected repo-qualified prefix `:`"
    (or (str/includes? p "{") (str/includes? p "}")) "brace expansion unsupported by Cicada"
    (str/includes? p "?") "`?` wildcard not supported by check-yuba-ci glob matcher"
    (str/ends-with? p "/*") "trailing `/*` is treated recursively by Cicada paths.rs:208"
    :else nil))

(defn subsumed-by?
  "True when pattern `a` is strictly covered by a broader pattern `b` in the set
  (for `dir/**` prefixes and single-segment `dir/*.ext` globs)."
  [a b]
  (and (not= a b)
       (cond
         (str/ends-with? b "/**")
         (str/starts-with? a (subs b 0 (- (count b) 2)))

         (re-matches #"^[^*]+\*[^*/]*$" b)
         (boolean (re-matches (glob->regex b) a))

         :else false)))

(defn load-config
  ([] (load-config "."))
  ([root]
   (let [active (:stacks (yaml/parse-string (slurp (str root "/yuba.yml"))))
         preview (:stacks (yaml/parse-string (slurp (str root "/yuba.preview.yml"))))
         stacks (merge active preview)
         obligations (:obligations (yaml/parse-string (slurp (str root "/config/deploy-obligations.yml"))))
         auto-applied? (fn [[_ {:keys [engine run apply_enabled]}]]
                         (and (not= run "local") (or (= engine "tofu") (true? apply_enabled))))]
     {:active-stacks active
      :preview-stacks preview
      :stacks stacks
      :auto-stacks (into {} (filter auto-applied? stacks))
      :manual-stacks (into {} (remove auto-applied? stacks))
      :obligations obligations})))

(defn derive-manual-paths
  "Derives the canonical, deduplicated, sorted list of manual deployment globs
  from manual (local/preview) Yuba stack watches plus explicit non-Yuba
  obligations in config/deploy-obligations.yml."
  [{:keys [manual-stacks obligations]}]
  (let [raw (->> (concat (mapcat :watch (vals manual-stacks))
                         (mapcat :paths (vals obligations)))
                 (mapcat expand-braces)
                 (map str/trim)
                 set)
        bad (keep (fn [p] (when-let [err (valid-cicada-glob? p)] [p err])) (sort raw))]
    (when (seq bad)
      (throw (ex-info (str "Invalid derived manual deploy pattern(s): " (pr-str bad)) {:invalid bad})))
    (->> raw
         (remove (fn [p] (some #(subsumed-by? p %) raw)))
         sort
         vec)))

(defn derive-manual-groups
  "Partitions derived manual deploy globs into disjoint `:yuba` (local/preview
  Yuba stacks) and `:non-yuba` (config/deploy-obligations.yml) slices so each
  GitLab CI `rules:changes` block stays well under GitLab's 50-entry limit."
  [{:keys [obligations] :as cfg}]
  (let [all (derive-manual-paths cfg)
        non-yuba-raw (set (mapcat expand-braces (mapcat :paths (vals obligations))))]
    {:all all
     :yuba (vec (remove non-yuba-raw all))
     :non-yuba (vec (filter non-yuba-raw all))}))

(defn stack-action [stack-name {:keys [engine run apply_enabled]}]
  (cond
    (and (= engine "nixos") (false? apply_enabled))
    (str "task configure:" (name stack-name)
         (when (= run "local") " (local runner; preview stack)"))
    (= run "local") (str "yuba apply " (name stack-name))
    (= engine "nixos") (str "task configure:" (name stack-name))
    (= engine "vyos") "after owner-approval and rollback drill, deploy router manually"
    :else (str "apply " (name stack-name) " manually")))

(defn classify-path
  "Classifies a single repo-relative path into its auto-applied Yuba stacks,
  unsatisfied manual targets (manual Yuba stacks + explicit non-Yuba
  obligations), and whether it is unclassified under a sensitive root."
  [{:keys [auto-stacks manual-stacks obligations]} file]
  (let [auto (vec (sort (for [[s {:keys [watch]}] auto-stacks
                              :when (matches? watch file)]
                          (name s))))
        manual-yuba (for [[s {:keys [watch] :as spec}] manual-stacks
                          :when (matches? watch file)]
                      {:target (name s)
                       :kind "yuba-manual"
                       :action (stack-action s spec)})
        manual-extra (for [[k {:keys [paths action]}] obligations
                           :when (matches? paths file)]
                       {:target (name k)
                        :kind "non-yuba"
                        :action action})
        manual (->> (concat manual-yuba manual-extra)
                    (sort-by :target)
                    vec)
        unclassified? (and (empty? auto)
                           (empty? manual)
                           (some #(str/starts-with? file %) unclassified-roots)
                           (not (str/ends-with? file "README.md")))]
    {:path file
     :auto auto
     :manual (if unclassified?
               [{:target "unclassified"
                 :kind "unclassified"
                 :action "classify in yuba.yml, yuba.preview.yml, or config/deploy-obligations.yml"}]
               manual)
     :unclassified? (boolean unclassified?)}))

(defn classify-paths [cfg files]
  (let [unique-files (->> files (remove str/blank?) set sort)
        entries (mapv #(classify-path cfg %) unique-files)
        manual-targets (->> entries
                            (mapcat :manual)
                            (reduce (fn [acc {:keys [target kind action]}]
                                      (assoc acc target {:target target :kind kind :action action}))
                                    (sorted-map))
                            vals
                            vec)
        auto-targets (->> entries (mapcat :auto) set sort vec)]
    {:files entries
     :auto-targets auto-targets
     :manual-targets manual-targets
     :manual? (boolean (seq manual-targets))}))

(defn format-report
  "Renders a concise human- and Cicada-readable summary of deployment obligations."
  [{:keys [base head incomplete? reason]} result]
  (let [out (StringBuilder.)
        append-line! (fn [s] (.append out (str s "\n")))]
    (if incomplete?
      (do
        (append-line! (str "WARNING: incomplete diff (" reason "); treating deployment obligations as UNKNOWN/MANUAL."))
        (append-line! (str "  base=" (or base "<unset>") " head=" (or head "HEAD")))
        (append-line! "  Review yuba.yml (local `core`), yuba.preview.yml, and config/deploy-obligations.yml manually."))
      (let [{:keys [files auto-targets manual-targets manual?]} result]
        (append-line! (str "Deployment obligations for " (or base "<explicit>") ".." (or head "HEAD")
                           " (" (count files) " changed path(s)):"))
        (when (seq auto-targets)
          (append-line! (str "  Auto-applied by yuba-apply: " (str/join ", " auto-targets))))
        (if manual?
          (do
            (append-line! "  Unsatisfied manual obligations:")
            (doseq [{:keys [target kind action]} manual-targets]
              (append-line! (str "    - " target " [" kind "]: " action)))
            (append-line! "  Changed paths requiring manual action:")
            (doseq [{:keys [path manual auto]} files
                    :when (seq manual)]
              (append-line! (str "    - " path " -> "
                                 (str/join ", " (map :target manual))
                                 (when (seq auto)
                                   (str " (also auto-applied: " (str/join ", " auto) ")"))))))
          (append-line! "  Unsatisfied manual obligations: none"))))
    (str/trimr (.toString out))))

(defn diff-files
  "Returns {:files [...] :base .. :head ..} or {:incomplete? true :reason ..}
  using `--name-only -z --no-renames` so both old and new names of a rename
  (and deletions) are evaluated."
  [base]
  (let [head (str/trim (:out (proc/shell {:out :string} "git" "rev-parse" "HEAD")))]
    (cond
      (or (str/blank? base) (re-matches zero-sha-re base))
      {:incomplete? true :base base :head head :reason "missing or all-zero base SHA"}

      :else
      (let [exists? (zero? (:exit (proc/shell {:continue true :out :string :err :string}
                                              "git" "cat-file" "-e" (str base "^{commit}"))))
            fetched? (or exists?
                         (zero? (:exit (proc/shell {:continue true :out :string :err :string}
                                                   "git" "fetch" "--no-tags" "--depth=1" "origin" base))))]
        (if-not fetched?
          {:incomplete? true :base base :head head :reason (str "could not fetch base commit " base)}
          (let [{:keys [exit out err]} (proc/shell {:continue true :out :string :err :string}
                                                   "git" "diff" "--name-only" "-z" "--no-renames" base "HEAD")]
            (if (zero? exit)
              {:incomplete? false
               :base base
               :head head
               :files (vec (remove str/blank? (str/split out #"\u0000")))}
              {:incomplete? true :base base :head head :reason (str "git diff failed: " (str/trim err))})))))))

(defn ci-base-sha []
  (let [source (System/getenv "CI_PIPELINE_SOURCE")]
    (cond
      (= source "merge_request_event") (System/getenv "CI_MERGE_REQUEST_DIFF_BASE_SHA")
      (= source "push") (System/getenv "CI_COMMIT_BEFORE_SHA")
      :else nil)))

(defn -main [& args]
  (let [cfg (load-config)
        cmd (first args)]
    (case cmd
      "derive"
      (doseq [p (derive-manual-paths cfg)]
        (println p))

      "report"
      (if (= (second args) "--files")
        (let [files (drop 2 args)
              res (classify-paths cfg files)]
          (println (format-report {:incomplete? false :base nil :head nil} res)))
        (let [info (diff-files (or (second args) (ci-base-sha)))]
          (if (:incomplete? info)
            (println (format-report info nil))
            (println (format-report info (classify-paths cfg (:files info)))))))

      (do
        (binding [*out* *err*]
          (println "Usage: bb scripts/deploy-obligations.bb <derive | report [base-sha | --files path...]>"))
        (System/exit 2)))))

(when (= *file* (System/getProperty "babashka.file"))
  (apply -main *command-line-args*))
