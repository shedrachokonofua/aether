# Runs on the Uptime Kuma host for the backup alert test. It prints only flags,
# never tokens, mail settings or log lines.
#   before <monitor>                  -> {"since": epoch, "last_id": n, "up": bool}
#   after <monitor> <since> <last_id> <was_up> -> sent | failed | unknown
import json
import sqlite3
import subprocess
import sys
import time

DB = "file:/opt/uptime-kuma/data/kuma.db?mode=ro"


def journal(*args):
    command = ["journalctl", "-u", "uptime-kuma", "-q", "-o", "cat", *args]
    return subprocess.run(command, check=True, capture_output=True).stdout


def monitor_id(db, name):
    return db.execute("SELECT id FROM monitor WHERE name=?", (name,)).fetchone()[0]


def before(name):
    db = sqlite3.connect(DB, uri=True)
    last_id, status = db.execute(
        "SELECT id, status FROM heartbeat WHERE monitor_id=? ORDER BY id DESC LIMIT 1",
        (monitor_id(db, name),),
    ).fetchone()
    return json.dumps({"since": int(time.time()), "last_id": last_id, "up": status == 1})


def after(name, since, last_id):
    # An empty journal proves nothing about send errors.
    if not journal("-n", "1"):
        return "unknown"
    window = journal("--since", f"@{since}", "--until", f"@{int(time.time())}")
    if b"Cannot send notification" in window:
        return "failed"
    db = sqlite3.connect(DB, uri=True)
    monitor = monitor_id(db, name)
    went_down = db.execute(
        "SELECT 1 FROM heartbeat WHERE monitor_id=? AND id>? AND status=0 "
        "AND important=1 AND msg='TEST'",
        (monitor, last_id),
    ).fetchone()
    configs = db.execute(
        "SELECT n.config FROM notification n JOIN monitor_notification m "
        "ON m.notification_id=n.id WHERE m.monitor_id=? AND n.active=1",
        (monitor,),
    ).fetchall()
    emails = any(json.loads(config).get("type") == "smtp" for (config,) in configs)
    return "sent" if went_down and emails else "unknown"


if __name__ == "__main__":
    mode, name, *rest = sys.argv[1:]
    if mode == "before":
        print(before(name))
    else:
        since, last_id, was_up = int(rest[0]), int(rest[1]), rest[2] == "True"
        result = after(name, since, last_id)
        print("unknown" if result == "sent" and not was_up else result)
