SELECT replaceRegexpOne(toString(id_orig_h), '^::ffff:', '') AS src, replaceRegexpOne(toString(id_resp_h), '^::ffff:', '') AS dst, toFloat64(count()) AS value
FROM zeek.conn
WHERE Timestamp > now() - INTERVAL 1 HOUR
  AND startsWith(replaceRegexpOne(toString(id_orig_h), '^::ffff:', ''), '10.0.5.')
  AND (startsWith(replaceRegexpOne(toString(id_resp_h), '^::ffff:', ''), '10.0.') OR startsWith(replaceRegexpOne(toString(id_resp_h), '^::ffff:', ''), '192.168.2.'))
  AND NOT startsWith(replaceRegexpOne(toString(id_resp_h), '^::ffff:', ''), '10.0.5.')
  AND resp_pkts > 0
  AND NOT (proto = 'tcp' AND NOT startsWith(history,'S') AND NOT startsWith(history,'^h') AND id_orig_p < 32768 AND id_resp_p >= 32768)
GROUP BY src, dst
HAVING value > 0
