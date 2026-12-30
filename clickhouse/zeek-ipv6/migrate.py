"""Owner-run migration. The ingest default is the authoritative routing fence."""

import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path

ID = "001_ipv6_addresses"
TABLES = [
    "conn",
    "conn_long",
    "ssh",
    "mdns",
    "ssdp",
    "vpn_tunnel",
    "notice",
    "weird",
    "dns",
    "http",
    "ssl",
    "files",
]
HOURLY = ("conn_hourly", "dns_hourly")
ROOT = Path(__file__).parent
RUN = str(uuid.uuid4())
SHA = os.environ["ARTIFACT"]
CLIENT = sys.argv[2:]
# util-linux logger cuts a message at 1024 bytes unless a size is set.
LINE_LIMIT = 4000
LOGGER = ["logger", "-t", "zeek-ipv6", "--size", str(LINE_LIMIT), "--"]


def require(test, reason):
    if not test:
        sys.exit(f"{ID}: {reason}")


def report(kind, status="ok", run_id=RUN, **fields):
    line = "ZEEK_IPV6_REPORT " + json.dumps(
        dict(
            run_id=run_id,
            migration=ID,
            artifact_sha=SHA,
            kind=kind,
            status=status,
            **fields,
        ),
        separators=(",", ":"),
    )
    size = len(line.encode())
    require(
        size <= LINE_LIMIT,
        f"report line {kind} has {size} bytes, the logger limit is {LINE_LIMIT}; line not written",
    )
    print(line, flush=True)
    if os.environ.get("JOURNAL"):
        subprocess.run(LOGGER + [line], check=True)


def checkpoint(name):
    if (
        os.getenv("ZEEK_IPV6_TEST_CLICKHOUSE_DISPOSABLE") == "1"
        and os.getenv("KILL_AT") == name
    ):
        os.kill(os.getpid(), signal.SIGKILL)


def client(sql):
    # One outstanding request.
    return subprocess.run(
        CLIENT
        + [
            "--max_threads=2",
            "--max_execution_time=3600",
            "--log_comment=" + ID,
            "--multiquery",
        ],
        input=sql,
        text=True,
        capture_output=True,
        check=False,
    )


def q(sql):
    # Do not print SQL or event fields on an exception.
    result = client(sql)
    require(
        not result.returncode,
        f"{sql.split()[0]} failed (client status {result.returncode}), inspect the server query log for {ID}",
    )
    return result.stdout.rstrip("\n")


def rows(sql):
    return [json.loads(line) for line in q(sql + " FORMAT JSONEachRow").splitlines()]


def catalog():
    return {
        r["name"]: r
        for r in rows("""SELECT name, uuid, engine, sorting_key, partition_key,
        create_table_query AS ddl, as_select AS projection, target_table, dependencies_table
        FROM system.tables WHERE database='zeek'""")
    }


def settle(source, reason):
    # Wait only for the work that exists now. Later work starts after the
    # change that the caller made, so it already follows that change.
    ids = q(f"SELECT arrayStringConcat(groupArray(id), ',') FROM ({source})")
    until = time.monotonic() + 120
    while (
        ids
        and q(
            f"SELECT count() FROM ({source}) WHERE has(splitByChar(',', '{ids}'), id)"
        )
        != "0"
    ):
        require(time.monotonic() < until, reason + ", resume with same artifact")
        time.sleep(0.5)


def drain():
    # Capture IDs AFTER the ALTER. A queued, not yet executing async flush
    # binds the new default. New inserts need not stop for the barrier.
    settle(
        "SELECT hex(query_id) AS id FROM system.processes "
        "WHERE query_kind IN ('Insert','AsyncInsertFlush')",
        "drain incomplete",
    )


def record(phase, fields):
    payload = json.dumps(fields, separators=(",", ":")).encode().hex()
    q(
        f"INSERT INTO zeek.schema_migrations SELECT '{ID + phase}', '{SHA}', now64(6), unhex('{payload}')"
    )
    records[phase] = fields


def retention(on):
    # A TTL merge between a count and its check would read as lost rows, and
    # the ledger could never complete. Pause row expiry until the copies are
    # verified, then restore the TTL from the sealed pre-migration DDL.
    want = {}
    for t in TABLES:
        for suffix in ("", "_ipv4", "_stage"):
            want[t + suffix] = original[t]["ddl"]
    for h in HOURLY:
        want[original[h]["target_table"]] = want[h + "_data"] = original[h]["ddl"]
    live = catalog()
    for name, source in want.items():
        # A move consumes rows but keeps the empty staging table.
        ddl = live[name]["ddl"]
        ttl = re.search(r" TTL (.+?)(?= SETTINGS | AS SELECT |$)", source)
        require(ttl, "original has no TTL: " + name)
        if on:
            q(f"ALTER TABLE zeek.`{name}` MODIFY TTL {ttl.group(1)}")
            checkpoint("retention")
        elif " TTL " in ddl:
            q(f"ALTER TABLE zeek.`{name}` REMOVE TTL")
    if not on:
        # A merge that started earlier still applies the old TTL.
        settle(
            "SELECT concat(table,'/',result_part_name) AS id FROM system.merges WHERE database='zeek'",
            "merge incomplete",
        )


def disk(backfills):
    # disk.sql carries both prices. The full estimate pays for the data copy.
    # Once every copy is recorded, that size is already on disk under the
    # public and retained names, so a resume requires only the scratch
    # allowance. The caller supplies the recorded backfill count. It passes
    # zero before the ledger exists and for preflight, so preflight always
    # prices the full copy.
    sql = (ROOT / "disk.sql").read_text().strip().rstrip(";")
    require(sql.count("__BACKFILLS__") == 1, "disk estimate drift")
    sql = sql.replace("__BACKFILLS__", str(backfills))
    required, free = map(
        int,
        q(f"SELECT ({sql}), free_space FROM system.disks WHERE name='default'").split(),
    )
    if free >= required and sys.argv[1] != "preflight":
        return
    report(
        "disk" if free >= required else "refusal",
        "ok" if free >= required else "error",
        reason="disk",
        required_bytes=required,
        free_bytes=free,
    )
    require(free >= required, "insufficient disk")


def check_original(c):
    keyed = {"conn", "conn_long", "ssh", "mdns", "ssdp", "vpn_tunnel"}
    require(c["ingest"]["engine"] == "Null", "unexpected ingest engine")
    for t in TABLES:
        src = c[t]
        writer = c[t + "_mv"]
        require(
            src["engine"] == "MergeTree"
            and not src["partition_key"]
            and ("id_orig_h" in src["sorting_key"]) == (t in keyed)
            and src["dependencies_table"]
            == ([t + "_hourly"] if t + "_hourly" in HOURLY else [])
            and writer["target_table"] == t
            and " FROM zeek.ingest WHERE " in writer["projection"]
            and writer["projection"].count("toIPv4OrDefault(")
            == (4 if t == "notice" else 2)
            and src["ddl"].count(" IPv4") == (4 if t == "notice" else 2),
            f"unexpected catalog: {t}",
        )
        require(
            not any(k in c for k in (t + "_ipv4", t + "_stage", t + "_stage_mv")),
            "unexpected migration objects",
        )
    for h in HOURLY:
        require(
            c[h]["target_table"] == ".inner_id." + c[h]["uuid"]
            and "SummingMergeTree" in c[h]["ddl"],
            h,
        )
    require(
        "migration_route" not in c["ingest"]["ddl"]
        and "^ssh" in c["ssh_mv"]["projection"],
        "unexpected ingest route",
    )


def writer(t, route):
    # Always derive both sides from the same sealed, pre-migration projection.
    select, where = original[t + "_mv"]["projection"].split(" FROM zeek.ingest WHERE ")
    if t == "http":
        for col in ("host", "uri", "user_agent"):
            expr = f"LogAttributes['{col}']"
            select = select.replace(
                f"{expr} AS {col}", f"mask_web_text({expr}) AS {col}"
            )
    if t == "dns":
        where = f"({where}) AND NOT endsWith(LogAttributes['log.file.name'],'mdns.log')"
    if route:
        select = select.replace("toIPv4OrDefault(", "toIPv6OrDefault(")
    return f"{select}, now64(6) AS stored_at{', ' + str(route) + ' AS migration_source' if route else ''} FROM zeek.ingest WHERE ({where}) AND migration_route={route}"


def prepare():
    q(
        "ALTER TABLE zeek.ingest ADD COLUMN IF NOT EXISTS migration_route UInt8 DEFAULT 0"
    )
    for t in TABLES:
        ddl = (
            original[t]["ddl"]
            .replace(" IPv4", " IPv6")
            .replace(
                ") ENGINE =",
                ", `stored_at` DateTime64(6,'UTC') DEFAULT now64(6), migration_source UInt8 DEFAULT 2) ENGINE =",
            )
        )
        q(
            f"ALTER TABLE zeek.{t} ADD COLUMN IF NOT EXISTS stored_at DateTime64(6,'UTC') DEFAULT 0;"
            + ";".join(
                ddl.replace(
                    "CREATE TABLE zeek." + t,
                    "CREATE TABLE IF NOT EXISTS zeek." + t + suffix,
                )
                for suffix in ("_ipv4", "_stage")
            )
            + f";CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.{t}_stage_mv TO zeek.{t}_stage AS {writer(t, 1)};"
            f"ALTER TABLE zeek.{t}_mv MODIFY QUERY {writer(t, 0)}"
        )
    for h in HOURLY:
        t = h.split("_")[0]
        key = (
            "id_orig_h IPv6, connections UInt64, bytes_sent UInt64, bytes_received UInt64, unique_destinations UInt64"
            if t == "conn"
            else "query String, queries UInt64, unique_clients UInt64"
        )
        q(f"""CREATE TABLE IF NOT EXISTS zeek.{h}_data (hour DateTime, {key}, stored_at DateTime64(6,'UTC'), migration_source UInt8 DEFAULT 2)
          ENGINE=SummingMergeTree ORDER BY (hour,{key.split()[0]},stored_at,migration_source) TTL hour + INTERVAL 365 DAY;
          CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.{h}_stage_mv TO zeek.{h}_data AS {aggregate(h, "_stage")}""")
        checkpoint("hourly-" + t)
    drain()


def aggregate(h, suffix):
    t = h.split("_")[0]
    return original[h]["projection"].replace(
        " FROM zeek." + t,
        ", max(stored_at) AS stored_at, max(migration_source) AS migration_source FROM zeek."
        + t
        + suffix,
    )


def publish():
    c = catalog()
    for t in TABLES:
        old = original[t]["uuid"]
        if c[t]["uuid"] == old:
            require(
                "`id_orig_h` IPv6" in c[t + "_ipv4"]["ddl"],
                "missing prepared destination",
            )
            q(f"EXCHANGE TABLES zeek.{t} AND zeek.{t}_ipv4")
            checkpoint("exchange-" + t)
        else:
            require(c[t + "_ipv4"]["uuid"] == old, f"unknown exchange {t}")
        q(f"ALTER TABLE zeek.{t}_mv MODIFY QUERY {writer(t, 2)}")
    for h in HOURLY:
        t = h.split("_")[0]
        if h + "_ipv4" not in c:
            select = original[h]["projection"].replace(
                " FROM zeek." + t, " FROM zeek." + t + "_ipv4"
            )
            q(
                f"ALTER TABLE zeek.{h} MODIFY QUERY {select}; RENAME TABLE zeek.{h} TO zeek.{h}_ipv4"
            )
        q(
            f"CREATE MATERIALIZED VIEW IF NOT EXISTS zeek.{h} TO zeek.{h}_data AS {aggregate(h, '')}"
        )


def switch(n):
    c = catalog()
    for t in TABLES:
        for route in (1, 0 if n == 1 else 2):
            v = c[t + ("_stage_mv" if route == 1 else "_mv")]
            require(
                f"migration_route = {route}" in v["projection"]
                and v["target_table"] == t + ("_stage" if route == 1 else "")
                and ("toIPv6OrDefault" in v["projection"]) == bool(route),
                f"route mismatch: {t}",
            )
    if ":cutover" not in records:
        record(":cutover", {})
        checkpoint("cutover")
    q(f"ALTER TABLE zeek.ingest MODIFY COLUMN migration_route UInt8 DEFAULT {n}")


def freeze(name, select):
    # Rename is the commit point. A disconnected INSERT may have produced
    # only a prefix. Never reuse that prefix as an input on retry.
    if q("EXISTS TABLE zeek." + name) == "0":
        q(f"""DROP TABLE IF EXISTS zeek.{name}_building SYNC;
              CREATE TABLE zeek.{name}_building ENGINE=MergeTree ORDER BY tuple() AS {select};
              RENAME TABLE zeek.{name}_building TO zeek.{name}""")


METRICS = {
    "conn_hourly": (
        "id_orig_h",
        ["connections", "bytes_sent", "bytes_received"],
        "unique_destinations",
    ),
    "dns_hourly": ("query", ["queries"], "unique_clients"),
}


def hourly_snapshot(h):
    key, metrics, distinct = METRICS[h]
    t = h.split("_")[0]
    raw = (
        "count() AS connections,sum(orig_bytes) AS bytes_sent,sum(resp_bytes) AS bytes_received"
        if t == "conn"
        else "count() AS queries"
    )
    fields = ",".join(f"sum({m}) AS {m}" for m in metrics + [distinct])
    split = ",".join(f"a.{m}-b.{m} AS {m}, b.{m} AS late_{m}" for m in metrics)
    invalid = " OR ".join(f"a.{m}<b.{m}" for m in metrics)
    norm = "toIPv6(id_orig_h)" if t == "conn" else "query"
    freeze(
        h + "_snapshot",
        f"""SELECT hour,{norm} AS normalized,{split},a.{distinct} AS {distinct},
            throwIf({invalid},'late metric exceeds drained total') AS checked
        FROM (SELECT hour,{key},{fields} FROM zeek.{h}_ipv4 GROUP BY hour,{key}) a
        FULL JOIN (SELECT toStartOfHour(Timestamp) AS hour,{key},{raw} FROM zeek.{t}_ipv4
            WHERE stored_at >= {cut} GROUP BY hour,{key}) b USING (hour,{key})""",
    )
    late = ",".join("late_" + m for m in metrics)
    return f"""SELECT hour, normalized, {",".join(metrics)}, {distinct}, toDateTime64(0,6,'UTC'),0
                 FROM zeek.{h}_snapshot
               UNION ALL SELECT hour, normalized, {late},0,{cut},0 FROM zeek.{h}_snapshot WHERE late_{metrics[0]}>0"""


def event_copy(t):
    replacements = []
    join = ""
    if t in ("conn", "conn_long"):
        join = (
            " LEFT JOIN zeek.ipv6_census AS b USING (community_id,id_orig_p,id_resp_p)"
        )
        lost = "a.id_orig_h=toIPv4('0.0.0.0') AND a.id_resp_h=toIPv4('0.0.0.0') AND a.proto IN ('icmp','icmp6','ipv6-icmp') AND b.n>0"
        for side in ("orig", "resp"):
            replacements.append(
                f"if({lost}, b.{side},toIPv6(a.id_{side}_h)) AS id_{side}_h"
            )
    else:
        for col in ["id_orig_h", "id_resp_h"] + (
            ["src", "dst"] if t == "notice" else []
        ):
            replacements.append(f"toIPv6({col}) AS {col}")
    if t == "http":
        replacements.extend(
            f"mask_web_text({col}) AS {col}" for col in ("host", "uri", "user_agent")
        )
    return (
        f"SELECT a.* REPLACE ({','.join(replacements)}),0 FROM zeek.{t}_ipv4 AS a{join}"
    )


def snapshot():
    census = (
        (ROOT / "recovery.sql")
        .read_text()
        .replace(
            "SELECT sum(n) AS candidates, sumIf(n,orig!=toIPv6('::')) AS recovered, candidates-recovered AS unmatched FROM census",
            "SELECT * FROM census",
        )
    )
    freeze("ipv6_census", census)
    copies = {h: hourly_snapshot(h) for h in HOURLY}
    if ":snapshot" not in records:
        counts = {}
        for t in TABLES:
            counts[t] = list(
                map(
                    int,
                    q(f"""SELECT countIf(stored_at<{cut}),countIf(stored_at>={cut}),
                (SELECT count() FROM zeek.{t}_stage) FROM zeek.{t}_ipv4""").split(),
                )
            )
        record(":snapshot", counts)
        checkpoint("snapshot")
    return copies


def move(src, dst):
    if q(f"SELECT count() FROM zeek.{src}") != "0":
        q(f"ALTER TABLE zeek.{src} MOVE PARTITION tuple() TO TABLE zeek.{dst}")


def backfill(t, select):
    mark = ":backfill:" + t
    if mark in records:
        return
    dst = t + "_data" if t in HOURLY else t
    scratch = t + "_copy"
    # MOVE consumes the scratch parts. After a kill, move only remaining
    # parts. A prepared marker with an empty source means already moved.
    if ":prepared:" + t not in records:
        q(f"""DROP TABLE IF EXISTS zeek.{scratch} SYNC;
              CREATE TABLE zeek.{scratch} AS zeek.{dst};
              INSERT INTO zeek.{scratch} {select}""")
        record(":prepared:" + t, {})
    move(scratch, dst)
    checkpoint("move-" + t)
    record(mark, {})


def cleanup():
    # The census (recovered address pairs) and the hourly snapshots (DNS
    # queries, source addresses) only build and check the copies. They have no
    # TTL and the readers have SELECT on zeek.*, so completion drops them with
    # the scratch tables. Call only after ":verified": no later step reads them.
    # The ledger and the retained _ipv4 originals stay.
    names = ["ipv6_census", "ipv6_census_building"]
    names += [h + s for h in HOURLY for s in ("_snapshot", "_snapshot_building")]
    names += [t + "_copy" for t in TABLES + list(HOURLY)]
    q("; ".join(f"DROP TABLE IF EXISTS zeek.{n}" for n in names))
    checkpoint("cleanup")


def verify_hourly(h):
    key, metrics, distinct = METRICS[h]
    checks = " OR ".join(
        f"sumIf({m},stored_at<{cut})!=any(s.{m}) OR sumIf({m},stored_at>={cut})!=any(s.late_{m})"
        for m in metrics
    )
    checks = checks.replace("sumIf(", "sumIf(d.")
    require(
        q(f"""SELECT count() FROM (
        SELECT hour,normalized FROM (SELECT *,{key} AS normalized FROM zeek.{h}_data WHERE migration_source=0) d
        FULL JOIN zeek.{h}_snapshot s USING(hour,normalized) GROUP BY hour,normalized
        HAVING {checks} OR sum(d.{distinct})!=any(s.{distinct}))""")
        == "0",
        "hourly copy differs: " + h,
    )
    totals = ",".join(
        f"sumIf({m},stored_at<{cut}),sumIf({m},stored_at>={cut}),sum({m})"
        for m in metrics
    )
    first, last, hours, whole, *values = (
        q(f"""SELECT formatDateTime(min(hour),'%FT%TZ','UTC'),
        formatDateTime(max(hour),'%FT%TZ','UTC'),uniqExact(hour),sum({distinct}),{totals} FROM zeek.{h}_data""").split()
    )
    sums = {
        k: dict(zip(metrics, map(int, values[i::3])))
        for i, k in enumerate(("copied_sum", "late_sum", "total"))
    }
    for kind in ("history", "hourly_counts") if h == "conn_hourly" else ("dns_hourly",):
        report(
            kind,
            table=h,
            oldest_hour=first,
            window_end=last,
            hours_present=int(hours),
            whole_history={distinct: int(whole)},
            **sums,
        )


def verify_schema(c):
    for t in TABLES:
        require(
            c[t + "_ipv4"]["uuid"] == original[t]["uuid"]
            and c[t]["ddl"].count(" IPv6") == (4 if t == "notice" else 2)
            and "IPv4" not in c[t + "_mv"]["projection"]
            and "toIPv6OrDefault" in c[t + "_mv"]["projection"],
            t,
        )
    require(
        "<redacted>" in c["http_mv"]["projection"]
        and "^ssh" in c["ssh_mv"]["projection"],
        "mask or SSH drift",
    )


def verify():
    c = catalog()
    verify_schema(c)
    counts = {}
    for t in TABLES:
        copied, late, staged, new = map(
            int,
            q(f"""SELECT countIf(migration_source=0 AND stored_at<{cut}),
            countIf(migration_source=0 AND stored_at>={cut}),countIf(migration_source=1),countIf(migration_source=2)
            FROM zeek.{t}""").split(),
        )
        require([copied, late, staged] == records[":snapshot"][t], "row mismatch: " + t)
        counts[t] = {
            "copied": copied,
            "late": late + staged + new,
            "total": copied + late + staged + new,
        }
    for h in HOURLY:
        require(
            c[h + "_ipv4"]["uuid"] == original[h]["uuid"]
            and c[h + "_ipv4"]["target_table"] == original[h]["target_table"],
            h,
        )
        verify_hourly(h)
    report(
        "rows",
        counts=counts,
        snapshot={k: v[0] for k, v in records[":snapshot"].items()},
    )
    report(
        "originals",
        retained_tables=TABLES,
        snapshot=records[":snapshot"],
        counts=counts,
    )
    total, recovered = map(
        int,
        q("SELECT sum(n),sumIf(n,orig!=toIPv6('::')) FROM zeek.ipv6_census").split(),
    )
    for kind in ("recovery", "old_addresses"):
        report(kind, candidates=total, recovered=recovered, unmatched=total - recovered)


# zeek_external_ip_sql!("id_resp_h") from so/metatron 5ef00abe, zeek.rs.
NON_GLOBAL_IPV4 = [
    "10.0.0.0/8",
    "192.168.0.0/16",
    "172.16.0.0/12",
    "100.64.0.0/10",
    "224.0.0.0/4",
    "240.0.0.0/4",
    "169.254.0.0/16",
    "127.0.0.0/8",
    "0.0.0.0/8",
]
NON_GLOBAL_IPV6 = ["::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8"]


def external():
    ip = "replaceRegexpOne(toString(id_resp_h), '^::ffff:', '')"
    kept = " AND ".join(
        f"NOT isIPAddressInRange({ip}, '{net}')"
        for net in NON_GLOBAL_IPV4 + NON_GLOBAL_IPV6
    )
    # Judge locality on the stored IPv6 form, so a broken prefix strip in the
    # reader's conditions cannot also hide the local row from this check.
    mapped = [
        f"::ffff:{address}/{96 + int(bits)}"
        for address, bits in (net.split("/") for net in NON_GLOBAL_IPV4)
    ]
    local = " OR ".join(
        f"isIPAddressInRange(toString(id_resp_h), '{net}')"
        for net in mapped + NON_GLOBAL_IPV6
    )
    # One local address inside every excluded range, then two global ones.
    samples = [f"::ffff:{net.split('/')[0][:-1]}1" for net in NON_GLOBAL_IPV4]
    samples += ["::", "::1", "fd00::10", "fe80::1", "ff02::1"]
    samples += ["2001:db8::1", "::ffff:8.8.8.8"]
    leaked, public = map(
        int,
        q(f"""SELECT countIf({local}), countIf(NOT ({local})) FROM
        (SELECT toIPv6(arrayJoin({samples})) AS id_resp_h) WHERE {kept}""").split(),
    )
    live = int(
        q(f"""SELECT count() FROM zeek.conn
        WHERE Timestamp > now() - INTERVAL 15 MINUTE AND {kept} AND ({local})""")
    )
    errors = int(
        q("""SELECT count() FROM system.query_log WHERE event_date>=today()-1
        AND event_time>=now()-INTERVAL 15 MINUTE AND user='metatron' AND exception_code!=0
        AND (positionCaseInsensitive(exception,'IPv')>0 OR position(exception,'id_orig_h')>0
        OR position(exception,'id_resp_h')>0)""")
    )
    passed = leaked == 0 and public == 2 and live == 0 and errors == 0
    report(
        "external",
        "ok" if passed else "error",
        local_as_external=leaked,
        global_returned=public,
        live_local_returned=live,
        digest=os.environ["METATRON_PIN"],
        type_errors=errors,
        interval_minutes=15,
    )
    require(passed, "external destination classification or Metatron query errors")


def media_device_reader():
    # The exact rawSql of the Grafana rule. Zero rows is a valid answer.
    sql = (ROOT / "media_device_cross_zone.sql").read_text()
    result = client(sql)
    error = None
    if result.returncode:
        # Only the server's error code: the message can quote row values.
        code = re.search(r"Code: (\d+)", result.stderr)
        name = re.search(r"\(([A-Z][A-Z0-9_]+)\)", result.stderr)
        error = " ".join(
            [f"client status {result.returncode}"]
            + [m.group(1) for m in (code, name) if m]
        )
    report(
        "readers",
        "error" if error else "ok",
        rule_uid="media-device-cross-zone",
        sql_sha256=hashlib.sha256(sql.encode()).hexdigest(),
        rows_returned=None if error else len(result.stdout.splitlines()),
        query_error=error,
        reader_revision="90afd184fd4a2e516751e5030d37664cca0a2793",
    )
    require(not error, "media-device-cross-zone query failed")


def readers():
    q("SELECT dictGet('network.identity','name',tuple(toIPv6('::1')))")
    q("SELECT count() FROM metatron.v_pqc_wire_summary LIMIT 0")
    require(
        q(
            "SELECT count() FROM system.dictionaries WHERE database='network' AND status='FAILED'"
        )
        == "0",
        "dictionary failure",
    )
    media_device_reader()
    external()


def observe():
    native = """NOT startsWith(toString(id_orig_h),'::ffff:') AND NOT startsWith(toString(id_resp_h),'::ffff:')
        AND id_orig_h!=toIPv6('::') AND id_resp_h!=toIPv6('::')"""
    zero = """toString(id_orig_h) IN ('::','::ffff:0.0.0.0')
        OR toString(id_resp_h) IN ('::','::ffff:0.0.0.0')"""
    recent = "Timestamp > now() - INTERVAL 15 MINUTE"
    attributed = int(
        q("SELECT count() FROM aether.tailnet_attributed_conn(from=now()-900,to=now())")
    )
    natives, zeros = map(
        int,
        q(f"""SELECT countIf({native}),countIf(migration_source!=0 AND ({zero}))
        FROM zeek.conn WHERE {recent}""").split(),
    )
    report(
        "tailnet",
        "ok" if attributed else "empty",
        native_rows=natives,
        zero_rows=zeros,
        interval_minutes=15,
        attributed_rows_in_interval=attributed,
    )
    # The newest full clock hour, only if it began after the cutover.
    start, full = map(
        int,
        q(f"""WITH toStartOfHour(now('UTC')) - INTERVAL 1 HOUR AS hour
        SELECT toUnixTimestamp(hour), hour > {cut}""").split(),
    )
    hour_start, hour_end = (
        time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t)) if full else None
        for t in (start, start + 3600)
    )
    window = (
        f"Timestamp >= toDateTime({start}) AND Timestamp < toDateTime({start + 3600})"
        if full
        else "0"
    )
    natives, zeros, pair = q(f"""SELECT countIf({native}),countIf({zero}),
        anyIf(concat(toString(id_orig_h),'/',toString(id_resp_h)),{native})
        FROM zeek.conn WHERE migration_source=2 AND {window}""").split("\t")
    for kind in ("pairs", "kept"):
        report(
            kind,
            "ok" if int(natives) else "empty",
            hour_start=hour_start,
            hour_end=hour_end,
            native_rows=int(natives),
            zero_rows=int(zeros),
            ipv6_text=pair,
        )
    counts = {t: int(q(f"SELECT count() FROM zeek.{t} WHERE {window}")) for t in TABLES}
    report(
        "ingest",
        "ok" if any(counts.values()) else "empty",
        hour_start=hour_start,
        hour_end=hour_end,
        counts=counts,
        inserts_accepted=int(
            q(f"SELECT count() FROM zeek.conn WHERE stored_at>={cut}")
        ),
    )


def main():
    global records, original, cut
    records = {}
    require(
        q(
            "SELECT count() FROM system.processes WHERE Settings['log_comment']='001_ipv6_addresses' AND query_id!=currentQueryID()"
        )
        == "0",
        "prior request still active",
    )
    if q("EXISTS TABLE zeek.schema_migrations") == "1":
        for r in rows(
            f"SELECT * FROM zeek.schema_migrations WHERE startsWith(migration_id,'{ID}')"
        ):
            phase = r["migration_id"][len(ID) :]
            require(
                r["checksum"] == SHA and phase not in records,
                "artifact or ledger drift",
            )
            records[phase] = json.loads(r["milestone"])
    original = records.get(":progress") or catalog()
    check_original(original)
    if "" not in records or sys.argv[1] == "preflight":
        backfills = 0
        if sys.argv[1] != "preflight":
            backfills = sum(p.startswith(":backfill:") for p in records)
        disk(backfills)
    if sys.argv[1] == "preflight":
        report("preflight", completed="" in records)
        return
    if not records:
        checkpoint("before")
        q("""CREATE TABLE IF NOT EXISTS zeek.schema_migrations (migration_id String,checksum FixedString(64),
            applied_at DateTime64(6,'UTC'),milestone String) ENGINE=MergeTree ORDER BY migration_id""")
        record(":progress", original)
    route = q(
        "SELECT default_expression FROM system.columns WHERE database='zeek' AND table='ingest' AND name='migration_route'"
    )
    live = catalog()
    for t in TABLES + list(HOURLY):
        require(
            any(
                live.get(t + suffix, {}).get("uuid") == original[t]["uuid"]
                for suffix in ("", "_ipv4")
            ),
            "original changed: " + t,
        )
    if route in ("", "0"):
        require(":snapshot" not in records, "route rollback")
        prepare()
        retention(False)
        switch(1)
        checkpoint("stage")
        route = "1"
    require(route in ("1", "2") and ":cutover" in records, "unexpected route")
    cut = f"(SELECT applied_at FROM zeek.schema_migrations WHERE migration_id='{ID}:cutover')"
    if route == "1":
        drain()
        publish()
        switch(2)
    if "" not in records:
        # ":verified" names the run that printed the counts. Rows may expire
        # once retention returns, so a later run must not count them again.
        if ":verified" not in records:
            drain()
            copies = snapshot()
            for t in TABLES:
                move(t + "_stage", t)
                backfill(t, event_copy(t))
            for h, select in copies.items():
                backfill(h, select)
            verify()
            checkpoint("verified")
            record(":verified", {"run_id": RUN})
        retention(True)
        cleanup()
        record("", records[":verified"])
        checkpoint("complete")
    else:
        verify_schema(live)
        readers()
        observe()
        report("types", address_type="IPv6", tables=TABLES)
        report(
            "schema",
            address_type="IPv6",
            tables=TABLES,
            http_masking=True,
            ipv4_writers=[],
        )
        report(
            "repeat",
            first_run_id=records[""]["run_id"],
            second_run_id=RUN,
            rows_changed=0,
            completion_timestamp_changed=False,
        )
    # The counts belong to the report of the ":verified" run. That run, or a
    # resume, can stop before it prints the completion line. So every later run
    # prints that line again under the first run ID, then prints its own.
    cutover_at = q("SELECT " + cut)
    first = records[""]["run_id"]
    if first != RUN:
        report("completion", run_id=first, cutover_at=cutover_at)
    report("completion", cutover_at=cutover_at)


if __name__ == "__main__":
    main()
