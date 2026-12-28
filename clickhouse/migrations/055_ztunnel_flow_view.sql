-- +goose NO TRANSACTION
-- +goose Up
-- ztunnel rows count tunnelled (HBONE) connections only, one for each inbound
-- "connection complete" line that carries dst.hbone_addr. A plaintext
-- connection adds no ztunnel row because the Hubble view already counts it.
-- If Cilium stops collecting flows, plaintext connections disappear from
-- aether.k8s_flows.
-- The producer is matched by resource attributes. ServiceName does not name
-- the DaemonSet.
ALTER TABLE aether.k8s_flows_ztunnel_mv MODIFY QUERY
SELECT
    toStartOfMinute(toDateTime(Timestamp)) AS Minute,
    'ztunnel' AS Source,
    'pod' AS SrcKind,
    extract(Body, 'src\\.namespace="([^"]*)"') AS SrcNamespace,
    replaceRegexpOne(extract(Body, 'src\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS SrcWorkload,
    '' AS SrcIP,
    'pod' AS DstKind,
    extract(Body, 'dst\\.namespace="([^"]*)"') AS DstNamespace,
    replaceRegexpOne(extract(Body, 'dst\\.workload="([^"]*)"'), '-[a-f0-9]{8,10}-[a-z0-9]{5}$', '') AS DstWorkload,
    '' AS DstIP,
    '' AS DstName,
    'tcp' AS Proto,
    toUInt16OrZero(coalesce(
        nullIf(extract(Body, 'dst\\.hbone_addr=\\S+:(\\d+)'), ''),
        extract(Body, 'dst\\.addr=\\S+:(\\d+)'))) AS DPort,
    'FORWARDED' AS Verdict,
    '' AS DropReason,
    count() AS Flows,
    sum(toUInt64OrZero(extract(Body, 'bytes_sent=(\\d+)'))) AS BytesSent,
    sum(toUInt64OrZero(extract(Body, 'bytes_recv=(\\d+)'))) AS BytesRecv
FROM otel.otel_logs
WHERE ResourceAttributes['k8s.namespace.name'] = 'istio-system'
  AND ResourceAttributes['k8s.daemonset.name'] = 'ztunnel'
  AND position(Body, 'connection complete') > 0
  AND position(Body, 'direction="inbound"') > 0
  AND position(Body, 'dst.hbone_addr=') > 0
  AND SrcNamespace != ''
  AND DstNamespace != ''
GROUP BY Minute, Source, SrcKind, SrcNamespace, SrcWorkload, SrcIP, DstKind, DstNamespace, DstWorkload,
         DstIP, DstName, Proto, DPort, Verdict, DropReason;
