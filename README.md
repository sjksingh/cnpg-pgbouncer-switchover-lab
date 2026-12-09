# cnpg-pgbouncer-switchover-lab

Companion lab for the Medium post **[PgBouncer Doubled My Postgres Switchover. One Setting Fixed That, and One Role Made the Pause Procedure Work](https://medium.com/@sjksingh/pgbouncer-doubled-my-postgres-switchover-4ce0a935bee0)**.

The question: *does a CloudNativePG `Pooler` (PgBouncer) hide a switchover or failover from your apps?*
This lab answers it by switching over and killing the primary while 8 writers commit, and counting every commit.

![What the apps saw during a planned switchover](graphics/fig-switchover.png)

## Results (median outage = longest stretch with no acknowledged commit after the event)

| Path | Planned switchover | Primary killed |
|---|---|---|
| Direct to `-rw` | 8.5 s (8.4–8.5, 3 runs) | 23.4 s (23.4–23.5, 2 runs) |
| Pooler, CNPG defaults | 15.3 s (all 3 runs) | 30.3 s (30.3–30.4, 2 runs) |
| Pooler, defaults, pause → switchover → resume (app = `initdb` owner) | 21.8 s (21.5–22.1, 2 runs), every waiting client dropped (`SSL connection has been closed unexpectedly`; PgBouncer log: `password authentication failed`) | n/a |
| Pooler, `server_login_retry: "1"` (shorter, still errors: 72–92 / 704–713 per run) | 8.5 s (all 3 runs) | 23.6 s (23.5–23.6, 2 runs) |
| Pooler, defaults, pause procedure, app = **managed role** (`inRoles: [owner]`) | 9.4 s (all 3 runs), **0 errors** | not tested |

0 acknowledged commits lost in 23 runs (+2 verification runs of these scripts: [`results/verify/`](results/verify/)). The two fixes were tested separately, not together. Every run: [`results/results.tsv`](results/results.tsv); per path × event: [`results/summary.tsv`](results/summary.tsv); per-run marks and reconcile output: [`results/runs/`](results/runs/).

**The password failure is [cloudnative-pg#11676](https://github.com/cloudnative-pg/cloudnative-pg/issues/11676)** (open): a newly promoted primary re-applies the unchanged `initdb` owner password, producing a new SCRAM verifier, which breaks PgBouncer's SCRAM pass-through for clients that stay connected through the switchover. The managed-role workaround is from that issue. This lab reproduces it on CNPG 1.30.2 / PgBouncer 1.26.1 / PostgreSQL 17.5 and measures the client impact.

## Setup

- CloudNativePG 1.30.2, PostgreSQL 17.5, 3 instances (one per AZ), `synchronous: {method: any, number: 1, dataDurability: required, failoverQuorum: true}`: [`scripts/k8s/gen-cluster.py b`](scripts/k8s/gen-cluster.py) (setup **b**; the other setups are from the previous lab and unused here).
- Poolers, `type: rw`, transaction mode, 2 pods, default image (`pgbouncer:1.26.1`): [`pool-tx.yaml`](scripts/k8s/pool-tx.yaml) (defaults) and [`pool-txt.yaml`](scripts/k8s/pool-txt.yaml) (one change: `server_login_retry: "1"`).
- Managed role for the workaround: [`scripts/k8s/managed-role.sh`](scripts/k8s/managed-role.sh).
- The app role has `statement_timeout = 5000` set on the role (`ALTER ROLE … SET`), because the CNPG Pooler ignores the `options` startup parameter.
- Client: [`scripts/client/ledger.py`](scripts/client/ledger.py), 8 writers, one INSERT per transaction, every outcome logged; [`reconcile.py`](scripts/client/reconcile.py) checks every id against the table afterwards. Runs on a node the test never touches ([`client.yaml`](scripts/k8s/client.yaml)).
- EKS 1.34, m7a.2xlarge lab nodes (one per AZ, tainted `lab=pg-maz`), gp3 100 GiB.

## Run

```bash
export LAB_CTX=<your sandbox kubectl context> LAB_ACCOUNT=<sandbox AWS account id> LAB_AWS_PROFILE=<profile>
scripts/bin/setup.sh b                    # namespace, storage classes, app secret, client code, CNPG cluster lab-b, ledger pod + table
scripts/bin/pooling-setup.sh              # Poolers pool-tx + pool-txt, statement_timeout on the app role
bash scripts/k8s/managed-role.sh          # only for the txm path: managed role lab_app (inRoles: [lab])
scripts/bin/prun.sh <direct|tx|txt|txm> <sw|swp|swpn|kill> <run#>
scripts/bin/batch.sh <file of "path event n" lines> <stop HH:MM UTC>
```

| Path | Clients connect to |
|---|---|
| `direct` | `lab-b-rw` |
| `tx` | Pooler `pool-tx` (defaults) |
| `txt` | Pooler `pool-txt` (`server_login_retry: "1"`) |
| `txm` | Pooler `pool-tx`, logging in as the managed role `lab_app` |

| Event | What happens |
|---|---|
| `sw` | planned switchover: the status patch `kubectl cnpg promote` makes |
| `swp` | `pgbouncer.paused: true` → switchover → `paused: false` once `pg_is_in_recovery()` through `-rw` returns false |
| `swpn` | same, but resume as soon as `status.currentPrimary` flips (too early) |
| `kill` | primary pod force-deleted (`--grace-period=0 --force`) |

The guards in `scripts/bin/lib.sh` refuse to run against any kubectl context or AWS account other than the ones you export.

## What this lab does not show

Session pooling mode; more than one Pooler per cluster; `auth_type` other than CNPG's default; load other than short write transactions; your driver's reconnect behaviour (the ledger reconnects 0.2 s after an error).

## Sources

- cloudnative-pg#11676: https://github.com/cloudnative-pg/cloudnative-pg/issues/11676
- CNPG connection pooling: https://cloudnative-pg.io/docs/1.30/connection_pooling
- PgBouncer `server_login_retry`, `PAUSE`: https://www.pgbouncer.org/config.html

