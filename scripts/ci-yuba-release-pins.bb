#!/usr/bin/env bb
(ns ci-yuba-release-pins
  (:require [clojure.string :as str])
  (:import [java.nio ByteBuffer]
           [java.nio.charset CodingErrorAction StandardCharsets]
           [java.nio.file Files LinkOption Path Paths]))

(def ^:private sha40-or-digest-re #"^(?:[0-9a-f]{40}|sha256:[0-9a-f]{64})$")
(def ^:private blank-re #"^[ \t]*$")
(def ^:private comment-re #"^[ \t]*#.*$")
(def ^:private assign-re #"^[ \t]*([a-z][a-z0-9_]*)[ \t]+=[ \t]+\"([^\"]*)\"[ \t]*(?:#.*)?$")
(def ^:private hcl-block-re #"^[ \t]*(?:resource|data|module|variable|output|provider|terraform|moved|import|check|removed)\b.*$")
(def ^:private locals-like-re #"^[ \t]*locals\b.*$")
(def ^:private close-like-re #"^[ \t]*\}.*$")
(def ^:private assign-like-re #"^[ \t]*[a-z][a-z0-9_]*[ \t]*=.*$")

(def ^:private no-follow (into-array LinkOption [LinkOption/NOFOLLOW_LINKS]))

(defn- format-err [file line reason]
  (str file ":" line ": " reason))

(defn- decode-utf8 [^bytes data]
  (let [decoder (-> (.newDecoder StandardCharsets/UTF_8)
                    (.onMalformedInput CodingErrorAction/REPORT)
                    (.onUnmappableCharacter CodingErrorAction/REPORT))]
    (str (.decode decoder (ByteBuffer/wrap data)))))

(defn- find-disallowed-control-char [^String line]
  (loop [i 0]
    (when (< i (.length line))
      (let [ch (.charAt line i)]
        (cond
          (= ch \return) "carriage return (CR) is not allowed"
          (and (Character/isISOControl ch) (not= ch \tab))
          (format "control character U+%04X is not allowed" (int ch))
          (or (= ch \u2028) (= ch \u2029))
          (format "line separator character U+%04X is not allowed" (int ch))
          :else (recur (inc i)))))))

(defn- classify-value-error [^String val]
  (cond
    (or (str/includes? val "${") (str/includes? val "%{"))
    "interpolation is not allowed in release pin value"
    (or (str/includes? val "@") (str/includes? val "/"))
    "image repository reference is not allowed; keep repository in gated .tf file"
    :else
    "value must match [0-9a-f]{40} or sha256:[0-9a-f]{64}"))

(defn- classify-line-error [^String line]
  (cond
    (or (str/includes? line "/*") (str/includes? line "*/"))
    "block comments are not allowed"
    (re-matches #"^[ \t]*//.*$" line)
    "// comments are not allowed; use #"
    (re-matches hcl-block-re line)
    "only locals blocks are allowed"
    (re-matches locals-like-re line)
    "locals opener must be exactly 'locals {'"
    (re-matches close-like-re line)
    "closing brace must be exactly '}'"
    (or (str/includes? line "${") (str/includes? line "%{"))
    "interpolation is not allowed"
    (re-matches assign-like-re line)
    "invalid assignment (expected <name> = \"<value>\" with bare string literal)"
    :else
    "line does not match release-file grammar"))

(defn check-text
  "Validates raw UTF-8 text of a *_release.tf file. Returns a vector of error strings."
  [file ^String text]
  (let [lines (str/split text #"\n" -1)]
    (loop [idx 0
           in-locals? false
           open-line nil
           seen #{}
           errs []]
      (if (>= idx (count lines))
        (if in-locals?
          (conj errs (format-err file open-line "unclosed locals block"))
          errs)
        (let [line-no (inc idx)
              ^String line (nth lines idx)]
          (if-let [ctrl-err (find-disallowed-control-char line)]
            (recur (inc idx) in-locals? open-line seen
                   (conj errs (format-err file line-no ctrl-err)))
            (cond
              (or (re-matches blank-re line) (re-matches comment-re line))
              (recur (inc idx) in-locals? open-line seen errs)

              (= line "locals {")
              (if in-locals?
                (recur (inc idx) true open-line seen
                       (conj errs (format-err file line-no "nested locals block is not allowed")))
                (recur (inc idx) true line-no seen errs))

              (= line "}")
              (if in-locals?
                (recur (inc idx) false nil seen errs)
                (recur (inc idx) false nil seen
                       (conj errs (format-err file line-no "unexpected closing brace outside locals block"))))

              :else
              (if-let [[_ name val] (re-matches assign-re line)]
                (cond
                  (not in-locals?)
                  (recur (inc idx) in-locals? open-line seen
                         (conj errs (format-err file line-no "assignment outside locals block")))

                  (not (re-matches sha40-or-digest-re val))
                  (recur (inc idx) in-locals? open-line seen
                         (conj errs (format-err file line-no (classify-value-error val))))

                  (contains? seen name)
                  (recur (inc idx) in-locals? open-line seen
                         (conj errs (format-err file line-no (str "duplicate local name '" name "'"))))

                  :else
                  (recur (inc idx) in-locals? open-line (conj seen name) errs))
                (recur (inc idx) in-locals? open-line seen
                       (conj errs (format-err file line-no (classify-line-error line))))))))))))

(defn check-file
  "Reads and validates one *_release.tf file. Fails closed on read or UTF-8 errors."
  [^Path path]
  (let [label (str path)]
    (try
      (cond
        (not (Files/isRegularFile path no-follow))
        [(format-err label 0 "release file must be a regular file (symlinks and directories are rejected)")]
        :else
        (let [raw (Files/readAllBytes path)
              text (decode-utf8 raw)]
          (check-text label text)))
      (catch Exception e
        [(format-err label 0 (str "failed to read or decode file: " (.getMessage e)))]))))

(defn discover-release-files
  "Returns sorted java.nio.file.Path entries matching tofu/**/*_release.tf."
  []
  (let [root (Paths/get "tofu" (into-array String []))]
    (when-not (Files/isDirectory root no-follow)
      (throw (ex-info "missing directory: tofu" {:file "tofu"})))
    (with-open [stream (Files/walk root (make-array java.nio.file.FileVisitOption 0))]
      (let [paths (->> (.iterator stream)
                       iterator-seq
                       (filter (fn [^Path p]
                                 (let [fname (some-> (.getFileName p) str)]
                                   (and fname (str/ends-with? fname "_release.tf")))))
                       (sort-by str)
                       vec)]
        (when (empty? paths)
          (throw (ex-info "no tofu/**/*_release.tf files found" {:file "tofu"})))
        paths))))

(defn -main [& args]
  (if (seq args)
    (do
      (binding [*out* *err*]
        (println "ci-yuba-release-pins: unexpected arguments (scans tofu/**/*_release.tf)"))
      1)
    (try
      (let [files (discover-release-files)
            errors (mapcat check-file files)]
        (if (seq errors)
          (do
            (binding [*out* *err*]
              (doseq [e errors]
                (println e)))
            1)
          (do
            (println (str "release-pins: ok (" (count files) " files)"))
            0)))
      (catch Exception e
        (binding [*out* *err*]
          (println (format-err (or (:file (ex-data e)) "tofu") 0 (.getMessage e))))
        1))))

(System/exit (apply -main *command-line-args*))
