# PodDisruptionBudgets and node upgrades

What protects this cluster's workloads when a node is drained for an upgrade,
what deliberately is not protected, and why.

## The one thing to know first

A PDB does not keep a pod running. It only tells the eviction API "refuse this
eviction if it would drop availability below X". `kubectl drain` then waits.

Two consequences shape every decision below:

1. **At 1 replica, `minAvailable: 1` is not protection - it is a deadlock.**
   No eviction of that pod can ever satisfy the budget, so the drain blocks
   forever and has to be rescued with `--disable-eviction` or by deleting the
   PDB. A PDB is therefore only written for a workload running 2+ replicas.
2. **A PDB cannot reschedule anything.** If a pod's volume only exists on one
   node, a budget cannot move it to another. It can only turn a short outage
   into a stuck drain.

## Where each budget is defined

Budgets live with the thing they protect, not in one central file.

| Workload | Replicas | Budget defined in |
|---|---|---|
| `cilium-operator` | 2 | `k8s/cilium/cilium-values.yaml` (`operator.podDisruptionBudget`) |
| `cert-manager` | 2 | `k8s/cert-manager/cert-manager-values.yaml` |
| `cert-manager-webhook` | 2 | same, `webhook.podDisruptionBudget` |
| `cert-manager-cainjector` | 2 | same, `cainjector.podDisruptionBudget` |
| `kyverno-admission-controller` | 2 | `k8s/kyverno/kyverno-values.yaml` |
| `kube-state-metrics` | 2 | `k8s/monitoring/kube-prometheus-stack-values.yaml` |
| `prometheus` | 2 | same, `prometheus.podDisruptionBudget` |
| `alertmanager` | 2 | same, `alertmanager.podDisruptionBudget` |
| `nfd-master` | 2 | `k8s/nvidia/node-feature-discovery-values.yaml` (key is `enable`, not `enabled`) |
| `metrics-server` | 2 | `k8s/metrics-server/metrics-server-values.yaml` |
| `topolvm-controller` | 2 | topolvm chart default - already present, nothing to configure |
| `coredns` | 2 | `k8s/pdb/cluster-pdbs.yaml` |
| `snapshot-controller` | 2 | `k8s/pdb/cluster-pdbs.yaml` |
| `reward-program` | 2 | `k8s/pdb/cluster-pdbs.yaml` |

`cluster-pdbs.yaml` holds only the three whose Deployments are not defined
anywhere in this repo (kubeadm addon, an upstream kubectl-applied manifest,
and an app deployed from its own repo).

Every budget configured by this repo is `minAvailable: 1` with
`unhealthyPodEvictionPolicy: AlwaysAllow`. (`topolvm-controller` is the
exception: its chart ships `maxUnavailable: 1` and is not configured here.
At 2 replicas the two forms are equivalent - both allow exactly one eviction
at a time - so it is left alone.) The default policy (`IfHealthyBudget`) refuses to evict a pod
that is not Ready, which during an upgrade means a crash-looping pod can pin
the drain in place. `AlwaysAllow` evicts the already-broken pod and keeps
protecting the healthy one. GA since Kubernetes 1.31; this cluster runs 1.35.
The cilium chart is the exception - 1.20.0 exposes no field for it, so that
one budget keeps the default policy.

Where a chart set no anti-affinity of its own, a spread rule was added next to
the budget (cert-manager ×3, kube-state-metrics, nfd-master). Without one the
scheduler may place both replicas on the same node, which satisfies the budget
on paper while a single node failure still takes the component out. Kyverno and
cilium already ship a soft podAntiAffinity for these components.

## What has no budget, on purpose

**Pinned to one node by a topolvm volume.** `topolvm` volumes are local to the
node that provisioned them, so a pod using one can only run where its volume
is. As of 2026-10-20 **three** nodes carry `storage=topolvm-capable` and are
Ready - `kube-agent-01` (79 GiB free), `kube-agent-gpu-01` (68 GiB free) and
`kube-agent-gpu-02` (196 GiB free, back in service 2026-10-20). Having more
than one is what made HA possible for the two monitoring components that now
have budgets above. Everything else below still has exactly one copy of its
data on one node:

- `grafana` (monitoring) - see below, singleton by choice
- `registry`
- `telnyx-sms`
- `postgres`, `valkey` (reward-program)
- `vllm` / `sglang` (llm-serving)

Draining the node holding one of these takes it down for the length of the
reboot no matter what is configured, because there is nowhere else for it to
run. A budget would only convert that into a drain that never completes.

Two things to keep in mind for `prometheus` and `alertmanager`:

- **A volume does not follow the label.** Each replica's PVC stays on the node
  that provisioned it. Labelling a third node did not rebalance anything - as
  of 2026-10-20 replica 0 of each is still on `kube-agent-gpu-01` and replica
  1 on `kube-agent-01`. `kube-agent-gpu-02` only receives *new* volumes.
- **The budgets are only meaningful while the replicas sit on different
  nodes.** If the label is removed until one node is left, both replicas of
  each land on it and `minAvailable: 1` blocks that node's drain instead of
  protecting anything. Check
  `kubectl get nodes -l storage=topolvm-capable` and
  `kubectl get pods -n monitoring -o wide` before a maintenance window.

**Singletons by design.** More than one would be incorrect, not merely
wasteful: `external-dns-cloudflare` (no leader election - two writers would
race on the same Cloudflare zone), `cloudflare-ddns` (same), `registry` and
`telnyx-sms` (filesystem/sqlite backends that are unsafe for concurrent
writers), and `grafana` - its users, preferences, UI-saved dashboards and
annotations live in a SQLite file, so a second replica needs an external
database or no persistence at all. The rationale and the two ways to revisit
it are in `k8s/monitoring/kube-prometheus-stack-values.yaml` under `grafana:`.

**Cheap to lose.** Kyverno's background, reports and cleanup controllers are
leader-elected and off the admission path; they lose the lease, get
rescheduled, and carry on. Each has a ready-to-uncomment block in the values
file. `prometheus-operator` is the same idea, but note that the chart
hardcodes its Deployment to `replicas: 1` with no value to raise it, so its
`podDisruptionBudget.enabled` flag must stay off or it will deadlock drains.

**DaemonSets** (`cilium`, `cilium-envoy`, `kube-proxy`, `node-exporter`,
`topolvm-node`, the nvidia set) get none. `kubectl drain` requires
`--ignore-daemonsets` and skips their pods rather than evicting them, so a
budget would never be consulted.

## Draining a node

```bash
# 1. See what a drain would have to move, before touching anything.
kubectl get pods --field-selector spec.nodeName=<node> -A -o wide

# 2. Confirm every budget currently allows a disruption. Any row showing
#    ALLOWED DISRUPTIONS 0 will stall the drain - fix that first.
kubectl get pdb -A

# 3. Drain. --ignore-daemonsets is mandatory; emptyDir data is lost.
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=10m

# 4. Upgrade / reboot, then put it back in rotation.
kubectl uncordon <node>
```

If the drain stalls, the message names the pod. Check why its budget is at
zero rather than reaching for `--force` or `--disable-eviction`:

```bash
kubectl get pdb -A -o wide
kubectl describe pdb -n <ns> <name>
# A pod stuck Pending after eviction usually means its replacement cannot be
# scheduled - a topolvm volume on the drained node is the usual cause here.
kubectl get events -n <ns> --sort-by=.lastTimestamp | tail -20
```

**Drain `kube-agent-gpu-01` last and deliberately.** It holds the GPU
workloads plus one replica each of Prometheus and Alertmanager, Grafana, the
registry, telnyx-sms and the reward-program database. Prometheus and
Alertmanager now survive it - their other replica is on `kube-agent-01` - but
Grafana, the registry, telnyx-sms and the database will be down until it is
back. Expect the drain to need `--delete-emptydir-data` and some patience
while the nvidia operator pods shut down.

**Never drain `kube-agent-01` and `kube-agent-gpu-01` at the same time.**
Between them they hold both replicas of Prometheus and both of Alertmanager -
and they still do even though `kube-agent-gpu-02` is now also
`storage=topolvm-capable`, because an existing PVC never migrates to a newly
labelled node. The budgets stop you from evicting the second replica while the
first is gone, which is the intended behaviour - but it means the second drain
will hang rather than fail fast. Drain one, let its replicas come back Ready,
then start the other.

Confirm where the replicas actually are before planning a window, rather than
trusting this paragraph:

```bash
kubectl get pods -n monitoring -o wide | grep -E 'prometheus-kube|alertmanager-kube'
```

Control-plane nodes (`kube-server-01..03`) run etcd: drain and reboot them one
at a time, waiting for the previous one to rejoin and for etcd to report a
healthy quorum before starting the next.

## Applying the changes

```bash
kubectl apply -f k8s/pdb/cluster-pdbs.yaml
```

The chart-side budgets need their releases upgraded - each values file carries
its own `helm upgrade` line in the header. Watch for the replica bumps on
cert-manager, kyverno-admission-controller, kube-state-metrics and nfd-master
rolling out before relying on the budgets.
