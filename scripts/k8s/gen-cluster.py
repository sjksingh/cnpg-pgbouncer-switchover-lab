#!/usr/bin/env python3
"""Render the CNPG Cluster for one setup: gen-cluster.py z|a|b|c > cluster.yaml
Same Postgres, same resources, same parameters for every setup; only instances/storage/sync/zones differ."""
import sys, json
S = {
 "z": dict(instances=1, sc="lab-gp3-1az",    zones=["us-east-1a"],                           sync=None),
 "a": dict(instances=1, sc="lab-gp3-maz-ab", zones=["us-east-1a", "us-east-1b"],             sync=None),
 "b": dict(instances=3, sc="lab-gp3-1az",    zones=["us-east-1a", "us-east-1b", "us-east-1c"], sync="required"),
 "c": dict(instances=2, sc="lab-gp3-maz-ab", zones=["us-east-1a", "us-east-1b"],             sync="required"),
}
k = sys.argv[1]; s = S[k]
spec = {
  "instances": s["instances"],
  "imageName": "ghcr.io/cloudnative-pg/postgresql:17.5",
  # Explicit (the sandbox defaults would otherwise apply silently; see RUNBOOK P0):
  "primaryUpdateStrategy": "unsupervised",
  "primaryUpdateMethod": "switchover",
  "failoverDelay": 0, "switchoverDelay": 3600, "stopDelay": 1800, "smartShutdownTimeout": 180, "startDelay": 3600,
  "enablePDB": True,
  "bootstrap": {"initdb": {"database": "lab", "owner": "lab", "secret": {"name": "lab-app-creds"}}},
  "postgresql": {"parameters": {
      "max_connections": "200", "shared_buffers": "4GB", "effective_cache_size": "12GB",
      "max_wal_size": "8GB", "checkpoint_timeout": "5min", "wal_compression": "on",
      "log_checkpoints": "on", "log_connections": "off", "log_min_messages": "warning"}},
  "storage": {"size": "100Gi", "storageClass": s["sc"]},
  "resources": {"requests": {"cpu": "3", "memory": "16Gi"}, "limits": {"memory": "16Gi"}},
  "affinity": {
      "enablePodAntiAffinity": True, "topologyKey": "topology.kubernetes.io/zone", "podAntiAffinityType": "required",
      "nodeSelector": {"lab": "pg-maz"},
      "tolerations": [{"key": "lab", "operator": "Equal", "value": "pg-maz", "effect": "NoSchedule"}],
      "nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [
          {"matchExpressions": [{"key": "topology.kubernetes.io/zone", "operator": "In", "values": s["zones"]}]}]},
        "preferredDuringSchedulingIgnoredDuringExecution": [{"weight": 100, "preference": {"matchExpressions": [
          {"key": "topology.kubernetes.io/zone", "operator": "In", "values": ["us-east-1a"]}]}}]}},
}
if s["sync"]:
    # Replica setups keep 16 GB of WAL as a stand-in for a WAL archive (prod CNPG normally has one; the lab has no
    # object store). Without it, a former primary failed to rejoin after pg_rewind: B F2-N run 1, 2026-12-06.
    spec["postgresql"]["parameters"]["wal_keep_size"] = "16GB"
    spec["postgresql"]["synchronous"] = {"method": "any", "number": 1, "dataDurability": s["sync"], "failoverQuorum": True}
doc = {"apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster",
       "metadata": {"name": f"lab-{k}", "namespace": "pg-maz-lab", "labels": {"purpose": "multiaz-ebs-lab", "setup": k}},
       "spec": spec}
print(json.dumps(doc, indent=1))
