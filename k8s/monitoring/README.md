# Monitoring

Prometheus + Alertmanager + Grafana (kube-prometheus-stack, driven by the
Prometheus Operator) in the `monitoring` namespace, plus the metrics exposure
and ServiceMonitors for everything else running in this cluster.

## What gets scraped

89 targets across 26 jobs. The `Enabled by` column is where to look when a
target goes missing.

| Component | Endpoint | Enabled by |
|---|---|---|
| kube-apiserver | `:6443/metrics` | `kube-prometheus-stack-values.yaml` |
| kubelet + cAdvisor + probes + resource | `:10250` | same |
| CoreDNS | `kube-dns:9153` | same |
| kube-state-metrics, node-exporter | chart-managed | same |
| Prometheus, Alertmanager, Grafana, operator | chart-managed | same |
| cilium-agent | `:9962` | `k8s/cilium/cilium-values.yaml` |
| cilium-operator | `:9963` | same |
| cilium-envoy (L7 proxy for every Gateway) | `:9964` | same |
| Hubble flows (dns/drop/tcp/icmp/port-distribution) | `:9965` | same |
| cert-manager, cainjector, webhook | `:9402` | `k8s/cert-manager/cert-manager-values.yaml` |
| topolvm controller / node / lvmd | `:8080` | `k8s/topolvm/topo-values.yaml` |
| node-feature-discovery master / worker / gc | `:8081` | `k8s/nvidia/node-feature-discovery-values.yaml` |
| nvidia-dcgm-exporter (per-GPU) | `:9400` | `k8s/nvidia/gpu-operator-values.yaml` |
| gpu-operator controller | `:8080` | same |
| ExternalDNS (Cloudflare) | `:7979` | `k8s/externaldns/externaldns-cloudflare.yaml` + `servicemonitors.yaml` |
| registry (distribution debug listener) | `:5001` | `k8s/registry/registry.yaml` + `servicemonitors.yaml` |
| vLLM | `vllm-service:80/metrics` | `k8s/nvidia/vllm-deployment-27b.yaml` + `servicemonitors.yaml` |
| telnyx-sms | `:8081` | `apps/telnyx-sms` + `k8s/telnyx-sms/telnyx-sms.yaml` + `servicemonitors.yaml` |
| Valkey (reward-program) | `exporters/valkey-exporter.yaml` | `servicemonitors.yaml` |
| Postgres (reward-program) | `exporters/postgres-exporter.yaml` | `servicemonitors.yaml` |

Convention: a component's metrics *exposure* (container port, env var,
Service, helm flag) lives with that component; every hand-written
ServiceMonitor lives in `servicemonitors.yaml`, so there is one file that
answers "what does Prometheus scrape?".

Prometheus runs with `serviceMonitorSelectorNilUsesHelmValues: false` (and the
same for PodMonitor/Rule/Probe/ScrapeConfig), so monitors are discovered from
every namespace with no `release:` label required. That is what lets the
cilium, topolvm, cert-manager, NFD and gpu-operator charts' own monitors work
without being relabelled.

### Deliberately not scraped

| Component | Why | To enable |
|---|---|---|
| kube-controller-manager | `--bind-address=127.0.0.1`, `:10257` unreachable from the pod network | edit `/etc/kubernetes/manifests/kube-controller-manager.yaml` on kube-server-01..03 to `0.0.0.0`, then `kubeControllerManager.enabled: true` |
| kube-scheduler | same, `:10259` | same for `kube-scheduler.yaml`, then `kubeScheduler.enabled: true` |
| etcd | external to the cluster (`https://x.x.x.{1,2,3}:2379`); metrics port 2381 not listening | add `--listen-metrics-urls=http://0.0.0.0:2381` on the etcd hosts, then `kubeEtcd.enabled: true` |
| kube-proxy | Cilium runs `kubeProxyReplacement: true`, so kube-proxy is not in the datapath | n/a - the leftover DaemonSet in kube-system should be removed instead |
| cloudflare-ddns | `favonia/cloudflare-ddns` exposes no metrics endpoint | n/a |
| snapshot-controller | applied from an upstream URL, needs `--http-endpoint` | patch the upstream manifest |

The corresponding `defaultRules` are switched off in the values file, so none
of these produce permanently-firing `*Down` alerts.

## Access

| URL | Public DNS | Auth |
|---|---|---|
| https://grafana.homelab.test | yes (external-dns) | Grafana login |
| https://prometheus.homelab.test | **no** | none |
| https://alertmanager.homelab.test | **no** | none |

All three terminate TLS on the Cilium Gateway at `x.x.x.x` with a real
Let's Encrypt certificate (DNS-01 via `letsencrypt-cloudflare`, so a cert is
issued whether or not the name resolves publicly).

Only `grafana` carries the `external-dns.alpha.kubernetes.io/cloudflare`
annotation. Prometheus and Alertmanager have no authentication of their own -
Prometheus exposes every metric in the cluster and Alertmanager can silence
alerts - so they get no DNS record and are reached by pointing at the VIP:

```
x.x.x.x prometheus.homelab.test alertmanager.homelab.test
```

Note that the published Grafana record points at `x.x.x.x`, an RFC1918
address, exactly like `registry.homelab.test` does today: the name resolves
from anywhere, the address only routes on the LAN.

Grafana admin credentials live in the `grafana-admin` Secret, created
out-of-band and never committed:

```bash
kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

## Install order

The CRDs (`monitoring.coreos.com/v1`) must exist before anything that creates a
ServiceMonitor, so kube-prometheus-stack goes first.

```bash
# 1. namespace + Grafana credentials
kubectl create namespace monitoring
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"
```

```bash
# 2. the stack itself (brings in the CRDs)
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace monitoring --version 91.4.1 \
  --values k8s/monitoring/kube-prometheus-stack-values.yaml --wait --timeout 15m
```

```bash
# 3. component upgrades that add their own monitors
helm upgrade cert-manager jetstack/cert-manager -n cert-manager --version v1.21.1 \
  --values k8s/cert-manager/cert-manager-values.yaml --wait
helm upgrade topolvm topolvm/topolvm -n topolvm-system --version 17.0.0 \
  --values k8s/topolvm/topo-values.yaml --wait
helm upgrade node-feature-discovery nfd/node-feature-discovery -n node-feature-discovery \
  --version 0.19.0 --values k8s/nvidia/node-feature-discovery-values.yaml --wait
helm upgrade gpu-operator-1785543917 nvidia/gpu-operator -n gpu-operator --version v26.3.3 \
  --values k8s/nvidia/gpu-operator-values.yaml --wait
helm upgrade cilium cilium/cilium -n kube-system --version 1.20.0 \
  --values k8s/cilium/cilium-values.yaml --wait --timeout 15m
```

The cilium upgrade rolls the agent DaemonSet on all 7 nodes - do it last, and
not during anything that cares about brief datapath interruptions.

```bash
# 4. exposure changes + monitors + routing
kubectl apply -f k8s/externaldns/externaldns-cloudflare.yaml
kubectl apply -f k8s/registry/registry.yaml
kubectl apply -f k8s/nvidia/vllm-deployment-27b.yaml
kubectl apply -f k8s/monitoring/exporters/valkey-exporter.yaml
kubectl apply -f k8s/monitoring/servicemonitors.yaml
kubectl apply -f k8s/monitoring/gateway.yaml
```

## Storage

topolvm is the only dynamic provisioner here and only `kube-agent-gpu-01`
carries `storage=topolvm-capable`, so all three monitoring PVCs (Prometheus
50Gi, Grafana 10Gi, Alertmanager 5Gi) land on that one node - as does the
registry, the telnyx-sms database and the model caches. The CSIDriver has
`storageCapacity: true`, so the default scheduler places the pods there on its
own; no nodeSelector is needed. The tradeoff is that monitoring goes down with
that node. Label a second node `storage=topolvm-capable` if that matters.

`topolvm_volumegroup_available_bytes` is the metric to watch - it is the one
number shared by every stateful workload in the cluster.

## Checking it

```bash
kubectl port-forward -n monitoring svc/kube-prometheus-stack-prometheus 9090:9090
```

then http://localhost:9090/targets, or:

```bash
curl -s 'http://localhost:9090/api/v1/query?query=count(up==0)'
```
