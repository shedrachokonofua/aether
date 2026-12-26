#!/usr/bin/env bb

;; 100% Agentless Read-Only SSH Patch & Closure Sweep for Home LAN & Cloud VPS Hosts.
;;
;; Collects live OS version, NixOS nixpkgs_rev, /run/current-system vs /run/booted-system,
;; running vs installed kernel (skipping kernels on Proxmox LXCs per C4), cached DNF
;; updates on Fedora (`gitlab`) and Amazon Linux 2023 (`link`), and cached APT updates +
;; `/var/run/reboot-required` on Debian (`vigilant`) and Ubuntu (`rama`), with ZERO
;; daemons installed on any guest.
;;
;; Writes observations directly into ClickHouse `estate_updates.observations` via SSH to
;; monitoring-stack.

(ns scripts.metatron-sweep-hosts
  (:require [babashka.process :as proc]
            [cheshire.core :as json]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [clojure.tools.cli :as cli])
  (:import [java.time Instant ZoneOffset]
           [java.time.format DateTimeFormatter]
           [java.util.concurrent Semaphore]
           [java.util.regex Pattern]))

(def default-repo-root
  (delay
    (-> (or *file* (System/getProperty "babashka.file") ".")
        io/file .getCanonicalFile .getParentFile .getParentFile .getPath)))

(def ^DateTimeFormatter ch-ts-fmt
  (.withZone (DateTimeFormatter/ofPattern "yyyy-MM-dd HH:mm:ss'.000'") ZoneOffset/UTC))

(def ^DateTimeFormatter log-ts-fmt
  (.withZone (DateTimeFormatter/ofPattern "yyyy-MM-dd HH:mm:ss") ZoneOffset/UTC))

(def ^:private log-lock (Object.))

(defn now-ch []
  (.format ch-ts-fmt (Instant/now)))

(defn- log! [level msg]
  (let [line (str (.format log-ts-fmt (Instant/now)) " " level ": " msg)]
    (locking log-lock
      (binding [*out* *err*]
        (println line)))))

(defn log-info  [msg] (log! "INFO" msg))
(defn log-warn  [msg] (log! "WARNING" msg))
(defn log-error [msg] (log! "ERROR" msg))

(def security-pkg-prefixes
  ["linux-image" "linux-headers" "kernel" "openssl" "libssl" "openssh"
   "libc6" "glibc" "systemd" "libsystemd" "libpam-systemd" "libnss-systemd"
   "sudo" "curl" "libcurl" "ca-certificates" "gnupg" "gnutls" "libgnutls"
   "krb5" "zlib" "xz" "python3" "crowdsec" "cloudflared" "caddy"
   "libnftables" "nftables" "wireguard"])

;; Exact IPs from config/vm.yml
(def lan-hosts
  [;; NixOS VMs & LXCs
   {:subject "adguard"              :ip "192.168.2.236" :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "adguard-secondary"    :ip "192.168.2.237" :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "bastion"              :ip "10.0.2.10"     :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "metatron-vantage"     :ip "10.0.2.13"     :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "home-gateway-stack"   :ip "10.0.2.2"      :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "ids-stack"            :ip "10.0.2.7"      :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "iot-management-stack" :ip "10.0.3.9"      :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "keycloak"             :ip "10.0.2.8"      :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "management-stack"     :ip "192.168.2.241" :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "monitoring-stack"     :ip "10.0.2.3"      :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "network-file-server"  :ip "10.0.2.4"      :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "nix-builder"          :ip "10.0.2.12"     :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 1 :key-path "" :extra-meta {}} ;; CUTOVER: remove after VM 1033 retires.
   {:subject "build-stack"             :ip "10.0.2.18"     :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "notifications-stack"  :ip "10.0.2.6"      :user "aether" :platform "nixos"  :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "openbao"              :ip "10.0.2.9"      :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "seaweedfs"            :ip "10.0.2.11"     :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   {:subject "step-ca"              :ip "192.168.2.235" :user "aether" :platform "nixos"  :is-lxc 1 :is-intermittent 0 :key-path "" :extra-meta {}}
   ;; Non-NixOS Linux VMs
   {:subject "gitlab"               :ip "10.0.3.7"      :user "aether" :platform "fedora" :is-lxc 0 :is-intermittent 0 :key-path "" :extra-meta {}}])

;; Cloud VPS hosts resolved dynamically from secrets/tf-outputs.json
(def cloud-vps-specs
  [{:subject "link"     :tf-key "aws_public_gateway_ip"    :user "ec2-user" :platform "al2023" :key-rel "secrets/public_gateway_private_key.pem" :site "aws" :wg-ip "10.1.0.10"}
   {:subject "vigilant" :tf-key "google_uptime_monitor_ip" :user "debian"   :platform "debian" :key-rel "secrets/uptime_monitor_private_key.pem" :site "gcp" :wg-ip "10.2.0.10"}
   {:subject "rama"     :tf-key "oci_a1_ip"                :user "ubuntu"   :platform "ubuntu" :key-rel "secrets/oci_a1_private_key.pem"         :site "oci" :wg-ip "10.3.0.10"}])

(def remote-cmd
  (str
   "\nset +e\n"
   "echo \"---OS_RELEASE---\"\n"
   "cat /etc/os-release 2>/dev/null\n"
   "echo \"---META---\"\n"
   "echo \"UNAME=$(uname -r 2>/dev/null)\"\n"
   "echo \"ARCH=$(uname -m 2>/dev/null)\"\n"
   "echo \"CUR_SYS=$(readlink -f /run/current-system 2>/dev/null)\"\n"
   "echo \"BOOT_SYS=$(readlink -f /run/booted-system 2>/dev/null)\"\n"
   "echo \"CUR_KERN=$(readlink -f /run/current-system/kernel 2>/dev/null)\"\n"
   "echo \"BOOT_KERN=$(readlink -f /run/booted-system/kernel 2>/dev/null)\"\n"
   "echo \"REBOOT_FILE=$(test -f /var/run/reboot-required && echo 1 || echo 0)\"\n"
   "echo \"SSH_KEX=$(sudo -n sshd -T 2>/dev/null | awk '$1==\"kexalgorithms\"{split($2,a,\",\"); print a[1]; exit}')\"\n"
   "echo \"ROSENPASS=$(systemctl is-active rosenpass 2>/dev/null || echo inactive)\"\n"
   "if command -v dnf >/dev/null 2>&1; then\n"
   "  echo \"---DNF_SEC---\"\n"
   "  dnf -C -q updateinfo list --security --available 2>/dev/null | head -n 100\n"
   "  echo \"---DNF_ALL---\"\n"
   "  dnf -C -q check-update 2>/dev/null | grep -E '^[A-Za-z0-9_.+-]+\\.[A-Za-z0-9_]+\\s' | head -n 120\n"
   "  echo \"---RPM_KERN---\"\n"
   "  (rpm -q kernel-core --qf '%{VERSION}-%{RELEASE}.%{ARCH}\\n' 2>/dev/null; rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\\n' 2>/dev/null) | grep -v \"is not installed\" | sort -V | tail -n 1\n"
   "fi\n"
   "if command -v apt >/dev/null 2>&1; then\n"
   "  echo \"---APT_UPG---\"\n"
   "  apt list --upgradable 2>/dev/null | grep -v '^Listing' | head -n 120\n"
   "  echo \"---DPKG_KERN---\"\n"
   "  dpkg-query -W -f='${Status}\\t${Package}\\n' 'linux-image-[0-9]*' 2>/dev/null | awk -F'\\t' '$1==\"install ok installed\"{sub(/^linux-image-/,\"\",$2); print $2}' | sort -V | tail -n 1\n"
   "fi\n"))

(defn extract-kernel-from-nix-path [path]
  (or (second (re-find #"-linux-([0-9]+\.[0-9]+[^/]*)/" (or path ""))) ""))

(defn security-pkg? [pkg-name origin]
  (let [orig-l (str/lower-case (or origin ""))
        name-l (str/lower-case (or pkg-name ""))]
    (boolean
     (or (str/includes? orig-l "security")
         (some #(str/starts-with? name-l %) security-pkg-prefixes)))))

(defn rsplit-n-head
  "Equivalent to Python's s.rsplit(sep, maxsplit)[0]."
  [s sep maxsplit]
  (let [parts (str/split (or s "") (re-pattern (Pattern/quote sep)) -1)
        n     (count parts)]
    (if (<= n maxsplit)
      (first parts)
      (str/join sep (subvec parts 0 (- n maxsplit))))))

(defn- ws-split [line]
  (let [trimmed (str/trim (or line ""))]
    (if (str/blank? trimmed) [] (str/split trimmed #"\s+"))))

(defn parse-sections [stdout]
  (first
   (reduce
    (fn [[sections cur] line]
      (if (and (str/starts-with? line "---") (str/ends-with? line "---"))
        (let [sec (str/replace line #"^-+|-+$" "")]
          [(assoc sections sec []) sec])
        (if (seq cur)
          [(update sections cur conj line) cur]
          [sections cur])))
    [{} ""]
    (str/split-lines (or stdout "")))))

(defn- parse-kv [lines strip-quotes?]
  (reduce
   (fn [acc ln]
     (if (str/includes? ln "=")
       (let [[k v] (str/split ln #"=" 2)
             v     (str/trim v)]
         (assoc acc (str/trim k)
                (if strip-quotes? (str/replace v #"^\"+|\"+$" "") v)))
       acc))
   {}
   lines))

(defn- sort-pending [pkgs]
  (vec (sort-by (juxt (comp not :security) :name) pkgs)))

(defn- parse-dnf-packages [platform sections]
  (let [[sec-pkgs sec-entries]
        (reduce
         (fn [[seen acc] ln]
           (let [parts (ws-split ln)]
             (if (>= (count parts) 3)
               (let [pkg (rsplit-n-head (nth parts 2) "-" 2)]
                 [(conj seen pkg)
                  (conj acc {:name      pkg
                             :installed ""
                             :available (nth parts 2)
                             :origin    (str (str/upper-case platform) "-Security (" (nth parts 0) ")")
                             :security  true})])
               [seen acc])))
         [#{} []]
         (get sections "DNF_SEC"))
        [_ all-entries]
        (reduce
         (fn [[seen acc] ln]
           (let [parts (ws-split ln)]
             (if (>= (count parts) 2)
               (let [pname  (first (str/split (nth parts 0) #"\." -1))
                     origin (if (> (count parts) 2) (nth parts 2) platform)]
                 (if (contains? seen pname)
                   [seen acc]
                   (let [sec? (security-pkg? pname origin)]
                     [(if sec? (conj seen pname) seen)
                      (conj acc {:name      pname
                                 :installed ""
                                 :available (nth parts 1)
                                 :origin    origin
                                 :security  sec?})])))
               [seen acc])))
         [sec-pkgs sec-entries]
         (get sections "DNF_ALL"))]
    (sort-pending all-entries)))

(def ^:private apt-upgradable-re
  #"^([^/\s]+)/(\S+)\s+(\S+)\s+\S+\s+\[upgradable from:\s+([^\]]+)\]")

(defn- parse-apt-packages [sections]
  (->> (get sections "APT_UPG")
       (keep (fn [ln]
               (when-let [[_ pname suites avail cur-v] (re-find apt-upgradable-re (str/trim ln))]
                 {:name      pname
                  :installed (str/trim cur-v)
                  :available (str/trim avail)
                  :origin    (str/trim suites)
                  :security  (security-pkg? pname suites)})))
       sort-pending))

(defn parse-probe-output
  "Parse raw remote SSH stdout for a target host into an estate_updates.observations row."
  [{:keys [subject ip platform is-lxc is-intermittent extra-meta]} stdout ts]
  (let [sections     (parse-sections stdout)
        os-rel       (parse-kv (get sections "OS_RELEASE") true)
        meta         (parse-kv (get sections "META") false)
        lxc?         (pos? (long is-lxc))
        ;; C4 invariant: never track kernel or reboot-required drift on Proxmox LXCs.
        running-kern (if lxc? "" (get meta "UNAME" ""))
        base-reboot  (if (and (not lxc?) (= (get meta "REBOOT_FILE") "1")) 1 0)
        base-ver     (or (not-empty (get os-rel "PRETTY_NAME"))
                         (not-empty (get os-rel "VERSION_ID"))
                         platform)
        base-attrs   (cond-> (merge {:ip ip} extra-meta)
                       (seq (get meta "ARCH"))    (assoc :arch (get meta "ARCH"))
                       (seq (get meta "SSH_KEX")) (assoc :ssh_kex (get meta "SSH_KEX"))
                       (= subject "link")         (assoc :rosenpass_active (= (get meta "ROSENPASS") "active")))
        base         {:kind           "os"
                      :running-ver    base-ver
                      :installed-ver  base-ver
                      :nixpkgs-rev    ""
                      :store-path     ""
                      :installed-kern running-kern
                      :pending-count  0
                      :pending-sec    0
                      :reboot-req     base-reboot
                      :attrs          base-attrs}
        parsed
        (merge
         base
         (case platform
           "nixos"
           (let [build-id    (get os-rel "BUILD_ID" "")
                 ver-id      (get os-rel "VERSION_ID" "")
                 ver         (cond
                               (seq build-id) (str "NixOS " build-id)
                               (seq ver-id)   (str "NixOS " ver-id)
                               :else          base-ver)
                 parts       (when (seq build-id) (str/split build-id #"\."))
                 nixpkgs-rev (if (and (>= (count parts) 3)
                                      (re-matches #"[0-9a-f]{7,40}" (peek parts)))
                               (subs (peek parts) 0 7)
                               "")
                 cur-k-path  (get meta "CUR_KERN" "")
                 boot-k-path (get meta "BOOT_KERN" "")
                 k-inst      (when-not lxc? (extract-kernel-from-nix-path cur-k-path))]
             {:kind           "nixos-generation"
              :running-ver    ver
              :installed-ver  ver
              :nixpkgs-rev    nixpkgs-rev
              :store-path     (get meta "CUR_SYS" "")
              :installed-kern (if (seq k-inst) k-inst running-kern)
              :reboot-req     (if (and (not lxc?) (seq cur-k-path) (seq boot-k-path)
                                       (not= cur-k-path boot-k-path))
                                1 base-reboot)
              :attrs          (assoc base-attrs
                                     :booted_system (get meta "BOOT_SYS" "")
                                     :support_end   (get os-rel "SUPPORT_END" ""))})

           ("fedora" "al2023")
           (let [pending-pkgs (parse-dnf-packages platform sections)
                 rpm-k        (str/trim (or (first (get sections "RPM_KERN")) ""))]
             {:installed-kern (if (seq rpm-k) rpm-k running-kern)
              :pending-count  (count pending-pkgs)
              :pending-sec    (count (filter :security pending-pkgs))
              :reboot-req     (if (and (seq rpm-k) (seq running-kern) (not= rpm-k running-kern))
                                1 base-reboot)
              :attrs          (assoc base-attrs :pending_packages (vec (take 80 pending-pkgs)))})

           ("debian" "ubuntu")
           (let [pending-pkgs (parse-apt-packages sections)
                 dpkg-k       (str/trim (or (first (get sections "DPKG_KERN")) ""))]
             {:installed-kern (if (seq dpkg-k) dpkg-k running-kern)
              :pending-count  (count pending-pkgs)
              :pending-sec    (count (filter :security pending-pkgs))
              :reboot-req     (if (and (seq dpkg-k) (seq running-kern)
                                       (not= dpkg-k running-kern)
                                       (not (str/starts-with? running-kern dpkg-k)))
                                1 base-reboot)
              :attrs          (assoc base-attrs :pending_packages (vec (take 80 pending-pkgs)))})

           {}))]
    {:subject_name           subject
     :target_name            subject
     :kind                   (:kind parsed)
     :platform               platform
     :is_lxc                 is-lxc
     :running_version        (:running-ver parsed)
     :installed_version      (:installed-ver parsed)
     :nixpkgs_rev            (:nixpkgs-rev parsed)
     :store_path             (:store-path parsed)
     :running_kernel         running-kern
     :installed_kernel       (:installed-kern parsed)
     :pending_count          (:pending-count parsed)
     :pending_security_count (:pending-sec parsed)
     :reboot_required        (:reboot-req parsed)
     :is_intermittent        is-intermittent
     :probe_source           "otel-metric"
     :probe_version          "agentless-ssh-sweep"
     :attributes             (json/generate-string (:attrs parsed))
     :observed_at            ts}))

(defn load-cloud-vps-hosts [repo-root]
  (let [tf-file (io/file repo-root "secrets" "tf-outputs.json")]
    (if-not (.isFile tf-file)
      (do
        (log-info (str "secrets/tf-outputs.json not found at " (.getPath tf-file) "; skipping cloud VPS sweep"))
        [])
      (let [tf (try
                 (json/parse-string (slurp tf-file))
                 (catch Throwable exc
                   (log-warn (str "Failed parsing " (.getPath tf-file) ": " (ex-message exc)))
                   nil))]
        (if-not (map? tf)
          []
          (reduce
           (fn [out {:keys [subject tf-key user platform key-rel site wg-ip]}]
             (let [entry    (get tf tf-key)
                   ip       (str/trim (str (if (map? entry) (get entry "value") (or entry ""))))
                   key-file (io/file repo-root key-rel)]
               (cond
                 (str/blank? ip)
                 (do (log-warn (str "[" subject "] missing " tf-key " in tf-outputs.json")) out)

                 (not (.isFile key-file))
                 (do (log-warn (str "[" subject "] SSH key missing at " (.getPath key-file))) out)

                 :else
                 (conj out {:subject subject :ip ip :user user :platform platform
                            :is-lxc 0 :is-intermittent 0 :key-path (.getPath key-file)
                            :extra-meta {:site site :wg_ip wg-ip}}))))
           []
           cloud-vps-specs))))))

(defn- run-proc-with-timeout
  "Run a subprocess with a wall-clock timeout (ms), destroying the process tree on timeout."
  [cmd {:keys [in timeout-ms] :or {timeout-ms 25000}}]
  (let [opts (cond-> {:out :string :err :string}
               (some? in) (assoc :in in))
        p    (try (proc/process cmd opts)
                  (catch Throwable t t))]
    (if (instance? Throwable p)
      {:error p}
      (let [fut (future @p)
            res (deref fut timeout-ms ::timeout)]
        (if (= res ::timeout)
          (do
            (try (proc/destroy-tree p) (catch Throwable _ nil))
            (future-cancel fut)
            {:timeout? true
             :error    (ex-info (str "Command timed out after " (quot timeout-ms 1000) "s") {:cmd cmd})})
          res)))))

(defn probe-host [{:keys [subject ip user key-path] :as target} ts]
  (let [cmd (cond-> ["ssh" "-o" "BatchMode=yes" "-o" "ConnectTimeout=6"
                     "-o" "StrictHostKeyChecking=accept-new"]
              (seq key-path) (into ["-i" key-path])
              true           (into [(str user "@" ip) remote-cmd]))
        res (run-proc-with-timeout cmd {:in "" :timeout-ms 25000})]
    (cond
      (:error res)
      (do (log-warn (str "[" subject "] ssh failed: " (or (ex-message (:error res)) (str (:error res)))))
          nil)

      (and (not (zero? (long (:exit res))))
           (not (str/includes? (or (:out res) "") "---OS_RELEASE---")))
      (let [err-s (str/trim (or (:err res) ""))]
        (log-warn (str "[" subject "] (" ip ") unreachable: " (subs err-s 0 (min 120 (count err-s)))))
        nil)

      :else
      (parse-probe-output target (:out res) ts))))

(defn sweep-targets [targets ts max-workers]
  (let [sem  (Semaphore. (int (max 1 max-workers)))
        futs (mapv (fn [target]
                     (future
                       (.acquire sem)
                       (try (probe-host target ts)
                            (finally (.release sem)))))
                   targets)]
    (->> futs (keep deref) (sort-by :subject_name) vec)))

(defn format-dry-run-row [r]
  (format "%-24s %-8s lxc=%d ver=%-34s rev=%-8s kern=%-28s pend=%d/%d reboot=%d"
          (:subject_name r) (:platform r) (:is_lxc r)
          (:running_version r) (:nixpkgs_rev r) (:running_kernel r)
          (:pending_count r) (:pending_security_count r) (:reboot_required r)))

(defn rows->json-each-row [rows]
  (str (str/join "\n" (map json/generate-string rows)) "\n"))

(defn insert-observations! [monitoring-stack-ssh rows]
  (let [payload    (rows->json-each-row rows)
        insert-cmd ["ssh" "-o" "BatchMode=yes" "-o" "ConnectTimeout=10" monitoring-stack-ssh
                    (str "sudo podman exec -i clickhouse clickhouse-client --user aether "
                         "--query 'INSERT INTO estate_updates.observations FORMAT JSONEachRow'")]
        res        (run-proc-with-timeout insert-cmd {:in payload :timeout-ms 30000})]
    (cond
      (:error res)
      (do (log-error (str "ClickHouse insert failed: " (or (ex-message (:error res)) (str (:error res)))))
          false)

      (not (zero? (long (:exit res))))
      (do (log-error (str "ClickHouse insert failed: " (:err res)))
          false)

      :else
      (do (log-info (str "Inserted " (count rows) " live host observations into estate_updates.observations"))
          true))))

(defn- expand-host-filter [host-args]
  (->> host-args (mapcat #(str/split % #",")) (map str/trim) (remove str/blank?) vec))

(defn cli-options []
  [[nil "--monitoring-stack-ssh USER@HOST" "SSH destination for monitoring-stack ClickHouse"
    :default "aether@10.0.2.3"]
   [nil "--repo-root PATH" "Aether repository root (for secrets/tf-outputs.json)"
    :default @default-repo-root]
   [nil "--hosts NAMES" "Optional comma-separated (or repeated) subset of host names to sweep"
    :multi true :default [] :update-fn conj]
   [nil "--dry-run" "Probe hosts and print summary table without writing to ClickHouse"
    :default false]
   ["-h" "--help" "Show this help text"]])

(defn usage [summary]
  (str/join "\n"
            ["Usage: metatron-sweep-hosts.bb [options]"
             ""
             "Agentless SSH patch sweep for LAN & Cloud VPS hosts."
             ""
             "Options:"
             summary]))

(defn -main [& args]
  (let [{:keys [options arguments errors summary]} (cli/parse-opts args (cli-options))]
    (cond
      (:help options)
      (do (println (usage summary)) 0)

      (seq errors)
      (do (binding [*out* *err*]
            (doseq [e errors] (println e))
            (println)
            (println (usage summary)))
          2)

      (seq arguments)
      (do (binding [*out* *err*]
            (println (str "Unexpected positional arguments: " (str/join " " arguments)))
            (println)
            (println (usage summary)))
          2)

      :else
      (let [ts          (now-ch)
            all-targets (into (vec lan-hosts) (load-cloud-vps-hosts (:repo-root options)))
            host-filter (expand-host-filter (:hosts options))
            targets     (if (seq host-filter)
                          (let [wanted  (set host-filter)
                                known   (set (map :subject all-targets))
                                unknown (remove known host-filter)]
                            (when (seq unknown)
                              (log-warn (str "Requested host(s) not in target inventory: " (str/join ", " unknown))))
                            (filterv #(contains? wanted (:subject %)) all-targets))
                          all-targets)
            rows        (sweep-targets targets ts 12)]
        (log-info (str "Swept " (count rows) "/" (count targets) " hosts cleanly"))
        (cond
          (:dry-run options)
          (do (doseq [r rows] (println (format-dry-run-row r))) 0)

          (empty? rows)
          (do (log-error "No hosts swept; aborting ClickHouse insert") 1)

          (insert-observations! (:monitoring-stack-ssh options) rows) 0
          :else 1)))))

(when (= *file* (System/getProperty "babashka.file"))
  (System/exit (apply -main *command-line-args*)))
