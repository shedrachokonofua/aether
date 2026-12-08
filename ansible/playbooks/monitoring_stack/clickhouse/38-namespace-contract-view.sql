-- Namespace contract labels from kube_namespace_labels; replaces the retired
-- Prometheus recording rules (prometheus-rules/namespace-contract.yml).
--
-- Reads aether.alert_metrics_gauge (36-alert-metric-slices.sql), which keeps
-- every kube_namespace_labels row with the namespace and contract label keys,
-- instead of otel.otel_metrics_gauge (2026-12-08, ClickHouse read-volume
-- work). Same rows, same answer; the raw table made every join of this view
-- read the current hour of kube_namespace_labels with all its labels (~30 MB),
-- and most tier-routed alert rules join it once or twice every minute.
--
-- Moved here from 20-otel-schema.sql so it is declared after the table it
-- reads. Apply only once the slice holds five minutes of rows (its view has
-- run that long, or the backfill in 36-alert-metric-slices.sql has run):
-- until then this view would return no namespaces.
CREATE OR REPLACE VIEW aether.namespace_contract
SQL SECURITY INVOKER
AS SELECT
    Attributes['namespace'] AS namespace,
    argMax(Attributes['label_aether_shdr_ch_tier'], TimeUnix) AS tier,
    argMax(Attributes['label_aether_shdr_ch_owner'], TimeUnix) AS owner,
    argMax(Attributes['label_aether_shdr_ch_backup'], TimeUnix) AS backup,
    argMax(Attributes['label_aether_shdr_ch_criticality'], TimeUnix) AS criticality,
    argMax(Attributes['label_aether_shdr_ch_exposure'], TimeUnix) AS exposure
FROM aether.alert_metrics_gauge
WHERE MetricName = 'kube_namespace_labels' AND TimeUnix > now() - INTERVAL 5 MINUTE
GROUP BY namespace;
