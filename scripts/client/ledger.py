#!/usr/bin/env python3
"""Ledger client: N writers, one INSERT per transaction, every outcome logged (JSON lines).

Per transaction the client records exactly what it knows:
  acked           COMMIT returned, no warning
  acked_unconfirmed COMMIT returned with "canceling wait for synchronous replication":
                  committed locally, replication NOT confirmed (Franck Pachot's in-doubt case)
  in_doubt        the INSERT succeeded, then COMMIT raised or timed out: outcome unknown to the client
  failed          error before COMMIT was sent: the transaction cannot have committed
  connect_fail    could not connect (counted per attempt, no id)
reconcile.py later checks every id against the table.
"""
import argparse, json, os, sys, threading, time, uuid, queue
import psycopg2

ap = argparse.ArgumentParser()
ap.add_argument("--host", required=True)          # e.g. lab-a-rw
ap.add_argument("--writers", type=int, default=8)
ap.add_argument("--seconds", type=int, default=600)   # hard cap; run.sh normally ends the load earlier via --stop-file
ap.add_argument("--stop-file", default="/out/stop")
ap.add_argument("--out", required=True)
ap.add_argument("--timeout-ms", type=int, default=5000)  # statement_timeout (server-side: cannot fire if the server is gone)
ap.add_argument("--tcp-user-timeout-ms", type=int, default=0)  # libpq tcp_user_timeout; 0 = OS default (tcp_retries2, ~15 min)
a = ap.parse_args()

DSN = dict(host=a.host, port=5432, dbname=os.environ.get("PGDATABASE", "lab"), user=os.environ.get("PGUSER", "lab"),
           password=os.environ["PGPASSWORD"], connect_timeout=2, application_name="ledger",
           keepalives=1, keepalives_idle=1, keepalives_interval=1, keepalives_count=3,
           options=f"-c statement_timeout={a.timeout_ms}")
if a.tcp_user_timeout_ms: DSN["tcp_user_timeout"] = a.tcp_user_timeout_ms
q = queue.Queue(); stop = time.time() + a.seconds
now = lambda: round(time.time(), 3)

def writer(w):
    conn = None; seq = 0; dirty = False   # dirty: an error since the last ack; the stop file is honoured only when clean
    while time.time() < stop and (dirty or not os.path.exists(a.stop_file)):
        if conn is None:
            t0 = now()
            try:
                conn = psycopg2.connect(**DSN); conn.autocommit = False
                q.put({"ev": "connect", "w": w, "t0": t0, "t1": now()})
            except Exception as e:
                q.put({"ev": "connect_fail", "w": w, "t0": t0, "t1": now(), "err": str(e).strip()[:120]}); dirty = True
                time.sleep(0.2); continue
        seq += 1; tid = str(uuid.uuid4()); t0 = now(); stage = "insert"
        try:
            with conn.cursor() as c:
                c.execute("INSERT INTO ledger(id, writer, seq) VALUES (%s, %s, %s)", (tid, w, seq))
            stage = "commit"; del conn.notices[:]
            conn.commit()
            warn = any("synchronous replication" in n for n in conn.notices)
            q.put({"ev": "acked_unconfirmed" if warn else "acked", "w": w, "seq": seq, "id": tid, "t0": t0, "t1": now()}); dirty = False
        except Exception as e:
            ev = "in_doubt" if stage == "commit" else "failed"; dirty = True
            q.put({"ev": ev, "w": w, "seq": seq, "id": tid, "t0": t0, "t1": now(), "err": str(e).strip()[:120]})
            try: conn.close()
            except Exception: pass
            conn = None; time.sleep(0.2)
    if conn: conn.close()

def sink():
    with open(a.out, "a", buffering=1) as f:
        while True:
            r = q.get()
            if r is None: return
            f.write(json.dumps(r) + "\n")

s = threading.Thread(target=sink); s.start()
ts = [threading.Thread(target=writer, args=(i,)) for i in range(a.writers)]
[t.start() for t in ts]; [t.join() for t in ts]
q.put(None); s.join()
