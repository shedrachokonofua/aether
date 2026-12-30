-- One read-only census. For a preflight use unsuffixed conn and conn_long.
WITH
    hosts AS (
        SELECT DISTINCT lower(replaceAll(mac, ':', '')) AS m FROM (
            SELECT mac FROM network.mac_ip_history WHERE last_seen >= now() - INTERVAL 90 DAY
            UNION ALL SELECT mac FROM network.address_declared_current
            UNION ALL SELECT mac FROM zeek.dhcp WHERE Timestamp >= now() - INTERVAL 90 DAY
            UNION ALL SELECT arrayJoin([src_mac,dst_mac]) AS mac FROM zeek.arp WHERE Timestamp >= now() - INTERVAL 90 DAY
        ) WHERE match(m,'^[0-9a-f]{12}$') ORDER BY m LIMIT 512
    ),
    addresses AS (
        SELECT DISTINCT toIPv6(addr) AS ip FROM (
            SELECT arrayJoin(['::1','fe80::1','ff02::1','ff02::2','ff02::9','ff02::c','ff02::16',
                'ff02::1:2','ff02::1:3','ff02::fb','ff05::1:3','ff05::2','ff0e::1']) AS addr
            UNION ALL SELECT concat('fe80::', hex(bitXor(reinterpretAsUInt8(unhex(substring(m,1,2))),2)),
                substring(m,3,2),':',substring(m,5,2),'ff:fe',substring(m,7,2),':',substring(m,9,4)) FROM hosts
            UNION ALL (SELECT DISTINCT ip FROM network.mac_ip_history
                WHERE last_seen >= now() - INTERVAL 90 DAY AND isIPv6String(ip) AND ip!='::' ORDER BY ip LIMIT 512)
        )
    ),
    lost AS (
        SELECT community_id, id_orig_p, id_resp_p, count() AS n FROM (
            SELECT community_id,id_orig_p,id_resp_p,proto,id_orig_h,id_resp_h FROM zeek.conn_ipv4 WHERE Timestamp >= now()-INTERVAL 90 DAY
            UNION ALL SELECT community_id,id_orig_p,id_resp_p,proto,id_orig_h,id_resp_h FROM zeek.conn_long_ipv4 WHERE Timestamp >= now()-INTERVAL 90 DAY
        ) WHERE id_orig_h=toIPv4('0.0.0.0') AND id_resp_h=toIPv4('0.0.0.0')
          AND proto IN ('icmp','icmp6','ipv6-icmp') AND id_orig_p BETWEEN 128 AND 255
        GROUP BY community_id,id_orig_p,id_resp_p
    ),
    pairs AS (
        SELECT a.ip AS src, b.ip AS dst, id_orig_p, id_resp_p,
            (least(id_orig_p,id_resp_p) IN (128,130,133,135,139,144,146)
                AND greatest(id_orig_p,id_resp_p)=least(id_orig_p,id_resp_p)+1 AND dst<src) AS flip,
            concat('1:',base64Encode(SHA1(concat(unhex('0000'),
                IPv6StringToNum(toString(if(flip,dst,src))), IPv6StringToNum(toString(if(flip,src,dst))),
                unhex('3a00'),unhex(leftPad(hex(if(flip,id_resp_p,id_orig_p)),4,'0')),
                unhex(leftPad(hex(if(flip,id_orig_p,id_resp_p)),4,'0')))))) AS community_id
        FROM addresses a CROSS JOIN addresses b CROSS JOIN (SELECT DISTINCT id_orig_p,id_resp_p FROM lost) ports
        WHERE src!=dst AND NOT isIPAddressInRange(toString(src),'ff00::/8')
    ),
    matches AS (
        SELECT community_id,id_orig_p,id_resp_p,any(src) AS orig,any(dst) AS resp
        FROM pairs WHERE (community_id,id_orig_p,id_resp_p) IN (SELECT community_id,id_orig_p,id_resp_p FROM lost)
        GROUP BY community_id,id_orig_p,id_resp_p HAVING count()=1
    ),
    census AS (SELECT * FROM lost LEFT JOIN matches USING (community_id,id_orig_p,id_resp_p))
SELECT sum(n) AS candidates, sumIf(n,orig!=toIPv6('::')) AS recovered, candidates-recovered AS unmatched FROM census
SETTINGS max_bytes_to_read=53687091200, max_execution_time=300, max_threads=2, max_memory_usage=2147483648
