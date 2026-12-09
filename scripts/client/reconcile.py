#!/usr/bin/env python3
"""Reconcile a ledger log against the table, and compute the client-side write outage around a fault.

  reconcile.py --host lab-a-rw --log /out/ledger.jsonl[.gz] --fault-ts 1764880000.123
Memory-flat: the log is streamed into a TEMP table with COPY, and all the counting is done in SQL.
Output: one JSON line.
  data_loss            = acked (or acked_unconfirmed) ids missing from the table
  in_doubt_committed   = in_doubt ids present (the client got an error at COMMIT, but it committed)
  in_doubt_lost        = in_doubt ids absent (correctly not committed)
  failed_present       = 'failed' ids present (should be 0; would be a client-logic bug)
  rto_s                = the longest stretch with no acked commit (any writer), among gaps that end after the fault
  gap_start/gap_end    = the acks bounding that stretch; *_rel_s = relative to the fault; err_first_s = first error after it
"""
import argparse, gzip, io, json, os, psycopg2
ap = argparse.ArgumentParser(); ap.add_argument("--host", required=True); ap.add_argument("--log", required=True)
ap.add_argument("--fault-ts", type=float, required=True); a = ap.parse_args()

class Rows(io.RawIOBase):  # file-like: JSONL in, TSV (id, ev, t1) out, line by line
    def __init__(self, path):
        self.f = (gzip.open if path.endswith(".gz") else open)(path, "rt"); self.buf = b""
    def readable(self): return True
    def readinto(self, b):
        while len(self.buf) < len(b):
            l = self.f.readline()
            if not l: break
            r = json.loads(l)
            self.buf += f'{r.get("id", chr(92) + "N")}\t{r["ev"]}\t{r.get("t1") or r.get("t0")}\n'.encode()
        n = min(len(b), len(self.buf)); b[:n] = self.buf[:n]; self.buf = self.buf[n:]; return n

conn = psycopg2.connect(host=a.host, dbname=os.environ.get("PGDATABASE", "lab"), user=os.environ.get("PGUSER", "lab"),
                        password=os.environ["PGPASSWORD"], connect_timeout=5, options="-c statement_timeout=0")
c = conn.cursor()
c.execute("CREATE TEMP TABLE lg(id uuid, ev text, t1 float8)")
c.copy_expert("COPY lg FROM STDIN", io.BufferedReader(Rows(a.log), 1 << 20))
c.execute("CREATE INDEX ON lg(id); ANALYZE lg")
F = a.fault_ts
c.execute("""
SELECT
 count(*) FILTER (WHERE id IS NOT NULL),
 count(*) FILTER (WHERE ev='acked'), count(*) FILTER (WHERE ev='acked_unconfirmed'),
 count(*) FILTER (WHERE ev='in_doubt'), count(*) FILTER (WHERE ev='failed'), count(*) FILTER (WHERE ev='connect_fail'),
 count(*) FILTER (WHERE ev IN ('acked','acked_unconfirmed') AND NOT EXISTS (SELECT 1 FROM ledger l WHERE l.id=lg.id)),
 count(*) FILTER (WHERE ev='acked_unconfirmed' AND NOT EXISTS (SELECT 1 FROM ledger l WHERE l.id=lg.id)),
 count(*) FILTER (WHERE ev='in_doubt' AND EXISTS (SELECT 1 FROM ledger l WHERE l.id=lg.id)),
 count(*) FILTER (WHERE ev='in_doubt' AND NOT EXISTS (SELECT 1 FROM ledger l WHERE l.id=lg.id)),
 count(*) FILTER (WHERE ev='failed' AND EXISTS (SELECT 1 FROM ledger l WHERE l.id=lg.id)),
 min(t1) FILTER (WHERE ev IN ('in_doubt','failed','connect_fail') AND t1 > %(f)s)
FROM lg""", {"f": F})
(tx, acked, ack_u, ind, failed, cf, loss, loss_u, ind_c, ind_l, fail_p, err1) = c.fetchone()
c.execute("""
SELECT prev, t1 FROM (SELECT t1, lag(t1) OVER (ORDER BY t1) prev FROM lg WHERE ev IN ('acked','acked_unconfirmed')) s
WHERE t1 > %(f)s AND prev IS NOT NULL ORDER BY t1 - prev DESC LIMIT 1""", {"f": F})
g = c.fetchone(); gs, ge = (g if g else (None, None))
r3 = lambda x: round(x, 3) if x is not None else None
print(json.dumps({
  "log": os.path.basename(a.log), "fault_ts": F, "tx": tx, "acked": acked, "acked_unconfirmed": ack_u, "in_doubt": ind,
  "failed": failed, "connect_fail": cf, "data_loss": loss, "data_loss_unconfirmed": loss_u,
  "in_doubt_committed": ind_c, "in_doubt_lost": ind_l, "failed_present": fail_p,
  "gap_start": gs, "gap_end": ge, "rto_s": r3(ge - gs) if ge else None,
  "gap_start_rel_s": r3(gs - F) if gs else None, "gap_end_rel_s": r3(ge - F) if ge else None,
  "err_first_s": r3(err1 - F) if err1 else None}))
