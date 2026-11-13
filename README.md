# kubernetes

Manifests and Helm values for a bare-metal homelab Kubernetes cluster
(Cilium CNI with BGP, Gateway API, cert-manager, ExternalDNS, Prometheus stack,
TopoLVM / NFS storage, and NVIDIA GPU workloads serving LLMs with vLLM and SGLang).

## Layout

| Directory | Contents |
|-----------|----------|
| `k8s/cilium` | Cilium Helm values, BGP peering, LB IP pool, per-node tunnel config |
| `k8s/gateway-api` | Gateway API CRDs (upstream, vendored) and the `cilium` GatewayClass |
| `k8s/traefik`, `k8s/ingress-nginx` | Ingress controllers (CRD and controller manifests are upstream, vendored) |
| `k8s/cert-manager` | cert-manager Helm values |
| `k8s/externaldns`, `k8s/ddns` | ExternalDNS (Pi-hole + Cloudflare) and Cloudflare dynamic DNS |
| `k8s/security` | Cilium network policies, Shadowsocks |
| `k8s/kyverno` | Kyverno Helm values, policies and alert rules |
| `k8s/monitoring` | kube-prometheus-stack values, Gateway, ServiceMonitors, exporters |
| `k8s/metrics-server` | metrics-server Helm values |
| `k8s/pdb` | PodDisruptionBudgets for workloads not defined in this repo |
| `k8s/nfscsi`, `k8s/topolvm` | Storage classes and drivers |
| `k8s/nvidia` | GPU operator / device plugin / time-slicing and vLLM + SGLang deployments |
| `k8s/registry` | Private container registry |
| `k8s/argocd`, `k8s/adguard`, `k8s/jupyter` | Application stubs |
| `k8s/sample` | `whoami` test app |

Each file's header comment has the install / apply command and its prerequisites.

## Placeholders

Environment-specific values have been replaced before publishing. Fill them in
for your own cluster:

| Placeholder | Meaning |
|-------------|---------|
| `homelab.test` | Your DNS zone |
| `x.x.x.x` | NFS server, BGP peer, LoadBalancer IP pool, Gateway and etcd host addresses |
| `x.x.x.x/16` | Cilium pod CIDR (`k8s/cilium/cilium-values.yaml`) |
| `<REDACTED>` | NFS export path in `k8s/monitoring/storage/persistencevolume.yaml` |

## Secrets

No credentials are stored in this repository. Create these Secrets out-of-band
before applying the manifests that reference them:

```sh
# Cloudflare API token (Zone:DNS:Edit) - ExternalDNS, DDNS
kubectl create secret generic cloudflare-api-token -n kube-system \
  --from-literal=CF_API_TOKEN='<your-token>'

# HuggingFace token - vLLM / SGLang deployments
kubectl create secret generic hf-token-secret -n llm-serving \
  --from-literal=token='<your-huggingface-token>'

# Shadowsocks password
kubectl create secret generic shadowsocks-secret -n shadowsocks \
  --from-literal=password="$(openssl rand -base64 24)"

# Grafana admin
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 24)"
```

Registry (`registry-htpasswd`, `registry-pull-secret`) and Postgres exporter
credentials are documented in the headers of `k8s/registry/registry.yaml` and
`k8s/monitoring/exporters/postgres-exporter.yaml`.
