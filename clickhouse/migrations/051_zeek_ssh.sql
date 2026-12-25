-- +goose NO TRANSACTION
-- +goose Up
-- !248. Include rotated SSH logs, including the timestamped variants.
ALTER TABLE zeek.ssh_mv MODIFY QUERY
SELECT
    Timestamp,
    LogAttributes['uid'] AS uid,
    toIPv4OrDefault(LogAttributes['id.orig_h']) AS id_orig_h,
    toUInt16OrZero(LogAttributes['id.orig_p']) AS id_orig_p,
    toIPv4OrDefault(LogAttributes['id.resp_h']) AS id_resp_h,
    toUInt16OrZero(LogAttributes['id.resp_p']) AS id_resp_p,
    toUInt8OrZero(LogAttributes['version']) AS version,
    toUInt16OrZero(LogAttributes['auth_attempts']) AS auth_attempts,
    LogAttributes['direction'] AS direction,
    LogAttributes['client'] AS client,
    LogAttributes['server'] AS server,
    LogAttributes['auth_success'] = 'true' AS auth_success,
    LogAttributes['kex_alg'] AS kex_alg,
    LogAttributes['cipher_alg'] AS cipher_alg,
    LogAttributes['mac_alg'] AS mac_alg,
    LogAttributes['hassh'] AS hassh,
    if(LogAttributes['hassh_server'] != '', LogAttributes['hassh_server'], LogAttributes['hasshServer']) AS hassh_server,
    LogAttributes['community_id'] AS community_id
FROM zeek.ingest
WHERE match(LogAttributes['log.file.name'], '^ssh([.-][0-9][0-9T:._-]+)?\\.log$');
