# Architecture

The homelab is a GitOps platform on a single K3s node. Networking, storage,
ingress, and databases are installed as infrastructure. User facing services
sit on top as workloads.

## High level

```mermaid
graph TD
  git[Git repository] --> argo[Argo CD]
  argo --> infra[Infrastructure]
  argo --> work[Workloads]

  subgraph cluster[K3s cluster]
    cilium[Cilium CNI]
    metallb[MetalLB]
    traefik[Traefik]
    cnpg[CloudNativePG]
    storage[local-path and nfs-csi]
    apps[Application pods]
    cilium --> traefik
    metallb --> traefik
    traefik --> apps
    cnpg --> apps
    storage --> apps
  end

  infra --> cluster
  work --> apps
  nas[NAS] --> storage
  tailscale[Tailscale] --> apps
```

## Layers

| Layer | Job | Examples |
| --- | --- | --- |
| Bootstrap | Get a kubeconfig and a working Argo CD | K3s install, `bootstrap/argocd` |
| Infrastructure | Shared platform services | Cilium, MetalLB, Traefik, cert-manager, CNPG, monitoring |
| Workloads | Things you use day to day | Immich, Paperless-ngx, Homepage, OpenCloud, Jellyfin, Arr |
| Access | How you reach services | Traefik on LAN, Tailscale on the tailnet |

## Networking snapshot

| Network | Purpose |
| --- | --- |
| Node LAN | Node and MetalLB VIP pool |
| NAS network | NFS only (not Kubernetes node traffic) |
| `10.42.0.0/16` | Pod CIDR |
| `10.43.0.0/16` | Service CIDR |

The first node is `minisforum-server`. Traefik requests a fixed VIP from
the MetalLB pool. Gatus checks every app through its LAN hostname, or
its Service when it has none, and a failing check alerts in Slack.
Traefik listens on 8000. The Service still publishes 80 and 443, and port
80 redirects to HTTPS. Setting the container port back to 80 makes the
non-root pod fail. The node is multi-homed, so the
`L2Advertisement` is pinned to the LAN interface; without that MetalLB also
answers ARP for the VIP on the NAS interface and the unused ports.

Addresses and router DNS are kept out of Git, in the gitignored `local/`
folder of your clone.

## Storage split

Two patterns show up again and again:

- **local-path** for databases and small state that should stay on the node
- **nfs-csi / static NFS PVs** for large media libraries and shared datasets on
  the NAS

Workloads choose one or both. Immich keeps Postgres on local-path and the photo
library on a static NFS volume. Paperless keeps media on `nas-nfs` and Valkey
on local-path. Jellyfin keeps config/cache on local-path and media on
`nas-nfs`. Paperless also accepts `paperless.shatadru.in`, described in
its values as a Cloudflare Tunnel host. That tunnel is not defined in this
repository.

## Why wrapper charts

Each app under `charts/` is a thin Helm chart that depends on an upstream chart.
Homelab specific values live in that wrapper. Renovate can bump the upstream
version. Argo CD deploys the wrapper path, not a raw upstream URL with ad hoc
flags.
