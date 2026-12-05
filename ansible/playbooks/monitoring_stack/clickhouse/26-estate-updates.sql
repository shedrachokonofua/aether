-- Estate Updates (Metatron Hygiene / Custos) ClickHouse schema.
-- Numbered 26-* so it never collides with sibling branches' 24-address-identity.sql
-- and 24-k8s-flows.sql.
--
-- Idempotent DDL; reconciled by ansible/playbooks/monitoring_stack/site.yml
-- (tags: [clickhouse, estate-updates, metatron]).
--
-- Custos engineering guardrails encoded directly in this schema:
--   * R3: Every subject is keyed by stable subject_name (never Proxmox VMID,
--     which changes across NixOS blue/green migrations such as 1016 -> 1037).
--   * Temporal Rewind: observations is append-only MergeTree with TTL 120 DAY
--     (>= 90d Zeek retention) so ASOF JOIN answers "what version was host X
--     running last week when it contacted IOC Y?".
--   * C4: is_lxc flag skips kernel activation / reboot-required checks inside
--     Proxmox LXCs (which share the PVE host kernel).
--   * C5: status_current surfaces MISSING for config/vm.yml ghosts (e.g.
--     vyos-packer, bazzite-builder) present in inventory/policy with zero
--     observations.
--   * C7: policy rows mirror config/updates.yml in ClickHouse.
--   * C9: INTERMITTENT state prevents false STALE/MISSING alarms for on-demand
--     sleeping hosts (e.g. nix-builder).
--   * D7: is_tracked_exception exempts Keel-managed in-house :latest apps from
--     DECLARED_NOT_APPLIED noise while still tracking CVEs and freshness.
--   * R1: digest_only_soak_until tracks the 2-week weekly-digest-only rollout
--     soak before paging on SPOF EOL / silent probe.
--   * VulnCheck KEV, CISA KEV + BOD 26-04 72h deadline, EPSS v4, and OpenVEX
--     reachability status (Kubescape eBPF -> trivy --vex) are first-class columns.

CREATE DATABASE IF NOT EXISTS estate_updates;

-- =============================================================================
-- Append-only observations (TTL 120 DAY for Temporal Rewind ASOF JOIN)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.observations
(
    subject_name String COMMENT 'Stable subject key: <target>/<kind>[/<name>], never VMID (R3)',
    target_name LowCardinality(String) COMMENT 'Stable host/cluster/service name from config/vm.yml or K8s',
    kind LowCardinality(String) COMMENT 'nixos-generation | vyos-image | talos-os | kubernetes | chart | image | binary | os | kernel | packages | platform | macos-os | macos-app | pipeline',
    platform LowCardinality(String) COMMENT 'nixos | fedora | debian | ubuntu | proxmox | al2023 | vyos | talos | k8s | macos',
    is_lxc UInt8 DEFAULT 0 COMMENT '1 for Proxmox LXC guests — skips kernel checks (C4)',
    running_version String DEFAULT '',
    installed_version String DEFAULT '',
    nixpkgs_rev String DEFAULT '' COMMENT 'Git rev of nixpkgs input for NixOS rev-first comparison (C6/C7)',
    store_path String DEFAULT '' COMMENT 'Full /nix/store/... system closure path (compared after rev + kernel)',
    running_kernel String DEFAULT '',
    installed_kernel String DEFAULT '',
    pending_count UInt32 DEFAULT 0,
    pending_security_count UInt32 DEFAULT 0,
    reboot_required UInt8 DEFAULT 0,
    is_intermittent UInt8 DEFAULT 0 COMMENT '1 for on-demand / idle-shutdown hosts such as nix-builder (C9)',
    probe_source LowCardinality(String) COMMENT 'metatron-probe | otel-metric | fleet | k8s-observer | vyos-metric | pve-metric',
    probe_version LowCardinality(String) DEFAULT '',
    attributes String DEFAULT '{}' COMMENT 'JSON payload of platform-specific probe metadata',
    observed_at DateTime64(3, 'UTC'),
    ingested_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (subject_name, observed_at)
TTL toDateTime(observed_at) + INTERVAL 120 DAY;

ALTER TABLE estate_updates.observations
    MODIFY TTL toDateTime(observed_at) + INTERVAL 120 DAY;

-- =============================================================================
-- Declared pins extracted from git (append-only history per commit)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.declared
(
    subject_name String COMMENT 'Stable subject key matching observations.subject_name (R3)',
    target_name LowCardinality(String),
    kind LowCardinality(String),
    declared_version String DEFAULT '',
    nixpkgs_rev String DEFAULT '',
    declared_store_path String DEFAULT '',
    source_file String COMMENT 'Repo path where the pin is declared (e.g. flake.lock, tofu/home/cloud_images.tf)',
    commit_sha String,
    present_in_inventory UInt8 DEFAULT 1 COMMENT '1 if target is declared in config/vm.yml or K8s inventory (C5)',
    is_lxc UInt8 DEFAULT 0,
    declared_at DateTime64(3, 'UTC'),
    ingested_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(declared_at)
ORDER BY (subject_name, declared_at, commit_sha);

-- =============================================================================
-- Upstream release & EOL catalog (endoflife.date, registries, OS feeds)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.upstream
(
    track_id LowCardinality(String) COMMENT 'Canonical track key (e.g. nixos:26.11, vyos:rolling, talos:1.14, k8s:1.36, fedora:43, pve:9, al2023, macos:15)',
    subject_kind LowCardinality(String),
    latest_version String DEFAULT '',
    latest_digest String DEFAULT '',
    release_date Nullable(Date),
    eol_date Nullable(Date),
    source LowCardinality(String) COMMENT 'endoflife.date | github-releases | oci-registry | nix-channels | apple-sofa',
    observed_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree(observed_at)
ORDER BY (track_id)
TTL toDateTime(observed_at) + INTERVAL 365 DAY;

-- =============================================================================
-- Vulnerabilities (VulnCheck KEV, CISA KEV + BOD 26-04 72h, EPSS v4, OpenVEX)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.vulnerabilities
(
    subject_name String COMMENT 'Stable subject key (R3)',
    target_name LowCardinality(String),
    vuln_id String COMMENT 'CVE-YYYY-NNNNN, GHSA-..., or OSV id',
    package_name String DEFAULT '',
    installed_version String DEFAULT '',
    fixed_version String DEFAULT '',
    fixable UInt8 DEFAULT 0,
    severity Enum8(
        'unknown' = 0,
        'info' = 1,
        'low' = 2,
        'medium' = 3,
        'high' = 4,
        'critical' = 5
    ) DEFAULT 'unknown',
    cvss_score Float32 DEFAULT 0.0,
    vulncheck_kev UInt8 DEFAULT 0 COMMENT '1 if listed in VulnCheck Known Exploited Vulnerabilities',
    vulncheck_kev_added Nullable(Date),
    cisa_kev UInt8 DEFAULT 0 COMMENT '1 if listed in CISA KEV catalog',
    cisa_kev_added Nullable(Date),
    bod_26_04_deadline Nullable(DateTime64(3, 'UTC')) COMMENT 'BOD 26-04 / KEV 72h remediation deadline',
    epss_v4_score Float32 DEFAULT 0.0 COMMENT 'FIRST EPSS v4 exploit probability [0.0, 1.0]',
    epss_v4_percentile Float32 DEFAULT 0.0 COMMENT 'FIRST EPSS v4 percentile [0.0, 1.0]',
    openvex_status Enum8(
        'unknown' = 0,
        'affected' = 1,
        'not_affected' = 2,
        'fixed' = 3,
        'under_investigation' = 4
    ) DEFAULT 'unknown' COMMENT 'OpenVEX reachability status (Kubescape eBPF / trivy --vex)',
    openvex_justification LowCardinality(String) DEFAULT '' COMMENT 'e.g. vulnerable_code_not_in_execute_path, component_not_present',
    openvex_source LowCardinality(String) DEFAULT '' COMMENT 'kubescape-ebpf | trivy-vex | metatron-verifier | manual',
    exposed UInt8 DEFAULT 0 COMMENT '1 if subject is internet-exposed or cross-checked exposed in estate_scan',
    source LowCardinality(String) COMMENT 'trivy | sbomnix | vulnix | dnf-updateinfo | debsecan | fleet | metatron-verifier',
    first_seen_at DateTime64(3, 'UTC'),
    sla_due_at Nullable(DateTime64(3, 'UTC')),
    resolved_at Nullable(DateTime64(3, 'UTC')),
    observed_at DateTime64(3, 'UTC')
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(observed_at)
ORDER BY (subject_name, vuln_id, observed_at)
TTL toDateTime(observed_at) + INTERVAL 365 DAY;

-- =============================================================================
-- Policy rows published from config/updates.yml (C7)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.policy
(
    subject_name String COMMENT 'Resolved stable subject name (or wildcard pattern for class defaults)',
    subject_pattern String DEFAULT '',
    target_name LowCardinality(String),
    kind LowCardinality(String),
    update_class LowCardinality(String) COMMENT 'nixos-lock | nixos-release | vyos | talos | kubernetes | chart | image-stateless | image-stateful | fedora-patch | debian-pve-patch | al2023-release | macos-fleet',
    platform_target LowCardinality(String) DEFAULT '' COMMENT 'Desired target OS family for migration burn-down (e.g. nixos)',
    track_id LowCardinality(String) DEFAULT '' COMMENT 'Join key to estate_updates.upstream.track_id',
    apply_path LowCardinality(String) DEFAULT '' COMMENT 'pull | pipeline | policy | fleet | keel-exception',
    merge_policy LowCardinality(String) DEFAULT 'review' COMMENT 'auto | auto-patch | review',
    spof UInt8 DEFAULT 0,
    is_lxc UInt8 DEFAULT 0 COMMENT '1 for Proxmox LXC guests (C4)',
    skip_kernel_check UInt8 DEFAULT 0 COMMENT '1 skips PENDING_ACTIVATION kernel checks (C4)',
    is_canary UInt8 DEFAULT 0 COMMENT '1 for NixOS canary hosts: adguard-secondary, ids-stack (C9)',
    is_intermittent UInt8 DEFAULT 0 COMMENT '1 for sleeping/on-demand hosts: nix-builder (C9)',
    is_tracked_exception UInt8 DEFAULT 0 COMMENT '1 for tracked policy exceptions such as Keel in-house apps (D7)',
    exception_reason String DEFAULT '',
    expected_interval_hours UInt16 DEFAULT 2,
    behind_max_age_days UInt16 DEFAULT 14,
    pending_activation_max_age_days UInt16 DEFAULT 7,
    eol_warning_days UInt16 DEFAULT 60,
    digest_only_soak_until Nullable(Date) COMMENT '2-week digest-only rollout soak cutoff (R1)',
    exposed_ports Array(String) DEFAULT [],
    ram_mib UInt32 DEFAULT 0,
    inventory_present UInt8 DEFAULT 1 COMMENT '1 if expected in config/vm.yml or cluster inventory (C5)',
    policy_revision String DEFAULT '',
    loaded_at DateTime64(3, 'UTC') DEFAULT now64(3)
)
ENGINE = ReplacingMergeTree(loaded_at)
ORDER BY (subject_name);

-- =============================================================================
-- Supply & apply pipeline health ledger (Renovate, Cicada, Bell runner, pulls)
-- =============================================================================
CREATE TABLE IF NOT EXISTS estate_updates.pipeline_events
(
    event_id UUID,
    source LowCardinality(String) COMMENT 'renovate | nix-update | cicada | bell-runner | nixos-pull | fleet | metatron-hygiene',
    event_type LowCardinality(String) COMMENT 'run | mr_opened | mr_merged | canary_promoted | apply_started | apply_succeeded | apply_failed | rollback | digest_sent',
    target_name LowCardinality(String) DEFAULT '',
    subject_name String DEFAULT '',
    status LowCardinality(String) COMMENT 'ok | warn | failed | held | rolled_back',
    commit_sha String DEFAULT '',
    mr_url String DEFAULT '',
    details String DEFAULT '',
    ts DateTime64(3, 'UTC')
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (source, ts, event_id)
TTL toDateTime(ts) + INTERVAL 730 DAY;

-- =============================================================================
-- status_current view: authoritative live freshness & compliance state
-- =============================================================================
-- Supports:
--   CURRENT, BEHIND, PENDING_ACTIVATION, EOL, EOL_SOON, DECLARED_NOT_APPLIED,
--   MISSING (C5 config/vm.yml ghosts), INTERMITTENT (C9 nix-builder), STALE,
--   CVE_SLA_BREACH, CVE_FIXABLE, SECURITY_PENDING, UNMANAGED, MIGRATION_PENDING.
--
-- ClickHouse LEFT JOIN defaults unmatched non-nullable columns to '' / 0, so
-- explicit has_obs / has_decl / has_pol flags guard every presence check.
CREATE OR REPLACE VIEW estate_updates.status_current AS
WITH
    latest_obs AS (
        SELECT
            subject_name,
            toUInt8(1) AS has_obs,
            argMax(target_name, observed_at) AS target_name,
            argMax(kind, observed_at) AS kind,
            argMax(platform, observed_at) AS platform,
            argMax(is_lxc, observed_at) AS is_lxc,
            argMax(running_version, observed_at) AS running_version,
            argMax(installed_version, observed_at) AS installed_version,
            argMax(nixpkgs_rev, observed_at) AS nixpkgs_rev,
            argMax(store_path, observed_at) AS store_path,
            argMax(running_kernel, observed_at) AS running_kernel,
            argMax(installed_kernel, observed_at) AS installed_kernel,
            argMax(pending_count, observed_at) AS pending_count,
            argMax(pending_security_count, observed_at) AS pending_security_count,
            argMax(reboot_required, observed_at) AS reboot_required,
            argMax(is_intermittent, observed_at) AS is_intermittent,
            argMax(probe_source, observed_at) AS probe_source,
            max(observed_at) AS latest_observed_at
        FROM estate_updates.observations
        GROUP BY subject_name
    ),
    latest_decl AS (
        SELECT
            subject_name,
            toUInt8(1) AS has_decl,
            argMax(target_name, declared_at) AS target_name,
            argMax(kind, declared_at) AS kind,
            argMax(declared_version, declared_at) AS declared_version,
            argMax(nixpkgs_rev, declared_at) AS nixpkgs_rev,
            argMax(declared_store_path, declared_at) AS declared_store_path,
            argMax(source_file, declared_at) AS source_file,
            argMax(commit_sha, declared_at) AS commit_sha,
            argMax(present_in_inventory, declared_at) AS present_in_inventory,
            argMax(is_lxc, declared_at) AS is_lxc,
            max(declared_at) AS latest_declared_at
        FROM estate_updates.declared
        GROUP BY subject_name
    ),
    latest_pol AS (
        SELECT
            subject_name,
            toUInt8(1) AS has_pol,
            argMax(target_name, loaded_at) AS target_name,
            argMax(kind, loaded_at) AS kind,
            argMax(update_class, loaded_at) AS update_class,
            argMax(platform_target, loaded_at) AS platform_target,
            argMax(track_id, loaded_at) AS track_id,
            argMax(apply_path, loaded_at) AS apply_path,
            argMax(spof, loaded_at) AS spof,
            argMax(is_lxc, loaded_at) AS is_lxc,
            argMax(skip_kernel_check, loaded_at) AS skip_kernel_check,
            argMax(is_canary, loaded_at) AS is_canary,
            argMax(is_intermittent, loaded_at) AS is_intermittent,
            argMax(is_tracked_exception, loaded_at) AS is_tracked_exception,
            argMax(exception_reason, loaded_at) AS exception_reason,
            argMax(expected_interval_hours, loaded_at) AS expected_interval_hours,
            argMax(eol_warning_days, loaded_at) AS eol_warning_days,
            argMax(digest_only_soak_until, loaded_at) AS digest_only_soak_until,
            argMax(inventory_present, loaded_at) AS inventory_present
        FROM estate_updates.policy
        GROUP BY subject_name
    ),
    latest_upstream AS (
        SELECT
            track_id,
            argMax(latest_version, observed_at) AS latest_version,
            argMax(latest_digest, observed_at) AS latest_digest,
            argMax(eol_date, observed_at) AS eol_date,
            max(observed_at) AS upstream_observed_at
        FROM estate_updates.upstream
        GROUP BY track_id
    ),
    latest_vulns AS (
        SELECT
            subject_name,
            countIf(
                resolved_at IS NULL
                AND openvex_status NOT IN ('not_affected', 'fixed')
            ) AS open_vuln_count,
            countIf(
                resolved_at IS NULL
                AND openvex_status NOT IN ('not_affected', 'fixed')
                AND fixable = 1
            ) AS fixable_vuln_count,
            countIf(
                resolved_at IS NULL
                AND openvex_status NOT IN ('not_affected', 'fixed')
                AND (cisa_kev = 1 OR vulncheck_kev = 1)
            ) AS kev_vuln_count,
            countIf(
                resolved_at IS NULL
                AND openvex_status NOT IN ('not_affected', 'fixed')
                AND fixable = 1
                AND (
                    (sla_due_at IS NOT NULL AND sla_due_at < now64(3))
                    OR (bod_26_04_deadline IS NOT NULL AND bod_26_04_deadline < now64(3))
                )
            ) AS sla_breach_count,
            maxIf(
                epss_v4_score,
                resolved_at IS NULL AND openvex_status NOT IN ('not_affected', 'fixed')
            ) AS max_epss_v4
        FROM (
            SELECT
                subject_name,
                vuln_id,
                argMax(fixable, observed_at) AS fixable,
                argMax(cisa_kev, observed_at) AS cisa_kev,
                argMax(vulncheck_kev, observed_at) AS vulncheck_kev,
                argMax(bod_26_04_deadline, observed_at) AS bod_26_04_deadline,
                argMax(epss_v4_score, observed_at) AS epss_v4_score,
                argMax(openvex_status, observed_at) AS openvex_status,
                argMax(sla_due_at, observed_at) AS sla_due_at,
                argMax(resolved_at, observed_at) AS resolved_at
            FROM estate_updates.vulnerabilities
            GROUP BY subject_name, vuln_id
        )
        GROUP BY subject_name
    ),
    all_subjects AS (
        SELECT subject_name FROM latest_obs
        UNION DISTINCT
        SELECT subject_name FROM latest_decl
        UNION DISTINCT
        SELECT subject_name FROM latest_pol
    ),
    joined AS (
        SELECT
            s.subject_name AS subject_name,
            multiIf(
                obs.target_name != '', obs.target_name,
                pol.target_name != '', pol.target_name,
                decl.target_name
            ) AS target_name,
            multiIf(
                obs.kind != '', obs.kind,
                pol.kind != '', pol.kind,
                decl.kind
            ) AS kind,
            obs.platform AS platform,
            pol.platform_target AS platform_target,
            pol.update_class AS update_class,
            pol.track_id AS track_id,
            pol.apply_path AS apply_path,
            pol.spof AS spof,
            pol.is_canary AS is_canary,
            if(pol.has_pol = 1, pol.is_intermittent, obs.is_intermittent) AS is_intermittent,
            multiIf(
                obs.has_obs = 1, obs.is_lxc,
                pol.has_pol = 1, pol.is_lxc,
                decl.is_lxc
            ) AS is_lxc,
            pol.skip_kernel_check AS skip_kernel_check,
            pol.is_tracked_exception AS is_tracked_exception,
            pol.exception_reason AS exception_reason,
            pol.digest_only_soak_until AS digest_only_soak_until,
            toUInt8(pol.digest_only_soak_until IS NOT NULL AND today() <= pol.digest_only_soak_until) AS in_digest_only_soak,
            obs.has_obs AS has_obs,
            decl.has_decl AS has_decl,
            pol.has_pol AS has_pol,
            toUInt8(pol.inventory_present = 1 OR decl.present_in_inventory = 1) AS in_inventory,
            obs.running_version AS running_version,
            obs.installed_version AS installed_version,
            obs.nixpkgs_rev AS running_nixpkgs_rev,
            obs.store_path AS running_store_path,
            obs.running_kernel AS running_kernel,
            obs.installed_kernel AS installed_kernel,
            obs.pending_count AS pending_count,
            obs.pending_security_count AS pending_security_count,
            obs.reboot_required AS reboot_required,
            obs.probe_source AS probe_source,
            if(obs.has_obs = 1, obs.latest_observed_at, CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS observed_at,
            if(obs.has_obs = 1, dateDiff('hour', obs.latest_observed_at, now()), toInt64(-1)) AS obs_age_hours,
            greatest(toUInt32(if(pol.expected_interval_hours > 0, pol.expected_interval_hours, 2)) * 2, toUInt32(2)) AS stale_threshold_hours,
            decl.declared_version AS declared_version,
            decl.nixpkgs_rev AS declared_nixpkgs_rev,
            decl.declared_store_path AS declared_store_path,
            decl.source_file AS declared_source_file,
            decl.commit_sha AS declared_commit_sha,
            if(decl.has_decl = 1, decl.latest_declared_at, CAST(NULL AS Nullable(DateTime64(3, 'UTC')))) AS declared_at,
            up.latest_version AS upstream_latest_version,
            up.eol_date AS eol_date,
            if(pol.eol_warning_days > 0, pol.eol_warning_days, toUInt16(60)) AS eol_warning_days,
            v.open_vuln_count AS open_vuln_count,
            v.fixable_vuln_count AS fixable_vuln_count,
            v.kev_vuln_count AS kev_vuln_count,
            v.sla_breach_count AS sla_breach_count,
            v.max_epss_v4 AS max_epss_v4
        FROM all_subjects AS s
        LEFT JOIN latest_obs AS obs ON obs.subject_name = s.subject_name
        LEFT JOIN latest_decl AS decl ON decl.subject_name = s.subject_name
        LEFT JOIN latest_pol AS pol ON pol.subject_name = s.subject_name
        LEFT JOIN latest_upstream AS up ON up.track_id = pol.track_id AND pol.track_id != ''
        LEFT JOIN latest_vulns AS v ON v.subject_name = s.subject_name
    ),
    evaluated AS (
        SELECT
            *,
            -- C4: Skip kernel checks inside Proxmox LXCs (they share host kernel).
            toUInt8((is_lxc = 1 OR skip_kernel_check = 1) AND kind = 'kernel') AS kernel_check_skipped,
            -- C6/C7: For NixOS compare nixpkgs_rev + kernel first, then full store_path;
            -- D7: Keel-tracked exceptions do not trip DECLARED_NOT_APPLIED.
            toUInt8(
                is_tracked_exception = 0
                AND has_obs = 1
                AND has_decl = 1
                AND multiIf(
                    kind = 'nixos-generation' AND declared_nixpkgs_rev != '' AND running_nixpkgs_rev != '',
                        declared_nixpkgs_rev != running_nixpkgs_rev
                        OR (declared_store_path != '' AND running_store_path != '' AND declared_store_path != running_store_path),
                    declared_version != '' AND running_version != '',
                        declared_version != running_version,
                    0
                )
            ) AS declared_mismatch,
            toUInt8(
                has_obs = 1
                AND NOT ((is_lxc = 1 OR skip_kernel_check = 1) AND kind = 'kernel')
                AND (
                    (installed_version != '' AND running_version != '' AND installed_version != running_version)
                    OR (is_lxc = 0 AND skip_kernel_check = 0 AND installed_kernel != '' AND running_kernel != '' AND installed_kernel != running_kernel)
                    OR (is_lxc = 0 AND skip_kernel_check = 0 AND reboot_required = 1)
                )
            ) AS needs_activation
        FROM joined
    )
SELECT
    subject_name,
    target_name,
    kind,
    platform,
    platform_target,
    update_class,
    track_id,
    apply_path,
    spof,
    is_canary,
    is_intermittent,
    is_lxc,
    kernel_check_skipped,
    is_tracked_exception,
    exception_reason,
    in_digest_only_soak,
    digest_only_soak_until,
    multiIf(
        -- C9: Sleeping / on-demand hosts (e.g. nix-builder) report INTERMITTENT instead of STALE/MISSING
        is_intermittent = 1 AND (has_obs = 0 OR obs_age_hours > stale_threshold_hours), 'INTERMITTENT',
        -- C5: Inventory ghosts declared in config/vm.yml with zero observations
        has_obs = 0 AND in_inventory = 1, 'MISSING',
        has_obs = 0, 'MISSING',
        obs_age_hours > stale_threshold_hours, 'STALE',
        sla_breach_count > 0, 'CVE_SLA_BREACH',
        eol_date IS NOT NULL AND eol_date <= today(), 'EOL',
        eol_date IS NOT NULL AND eol_date <= addDays(today(), eol_warning_days), 'EOL_SOON',
        declared_mismatch = 1 AND declared_at IS NOT NULL AND dateDiff('hour', declared_at, now()) >= 24, 'DECLARED_NOT_APPLIED',
        needs_activation = 1, 'PENDING_ACTIVATION',
        fixable_vuln_count > 0, 'CVE_FIXABLE',
        pending_security_count > 0, 'SECURITY_PENDING',
        upstream_latest_version != '' AND running_version != '' AND running_version != upstream_latest_version, 'BEHIND',
        has_pol = 0, 'UNMANAGED',
        platform != '' AND platform_target != '' AND platform != platform_target, 'MIGRATION_PENDING',
        'CURRENT'
    ) AS status,
    running_version,
    installed_version,
    declared_version,
    upstream_latest_version,
    running_nixpkgs_rev,
    declared_nixpkgs_rev,
    running_kernel,
    installed_kernel,
    pending_count,
    pending_security_count,
    reboot_required,
    open_vuln_count,
    fixable_vuln_count,
    kev_vuln_count,
    sla_breach_count,
    max_epss_v4,
    eol_date,
    probe_source,
    observed_at,
    obs_age_hours,
    declared_source_file,
    declared_commit_sha,
    declared_at
FROM evaluated;
