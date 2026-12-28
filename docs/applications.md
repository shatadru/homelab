# Applications

Two groups: infrastructure (shared platform) and workloads (services you use).

## Infrastructure (`apps/infra`)

| Application | Chart | Namespace | Role |
| --- | --- | --- | --- |
| argo-cd | `charts/argocd` | `argocd` | GitOps UI and controllers |
| cilium | `charts/cilium` | `kube-system` | CNI and network policy |
| cert-manager | `charts/cert-manager` | `cert-manager` | Certificate requests |
| metallb | `charts/metallb` | `metallb-system` | LAN LoadBalancer IPs |
| traefik | `charts/traefik` | `traefik` | Ingress for internal hostnames |
| local-path | `charts/local-path` | `local-path-storage` | Node local StorageClass |
| nfs-csi | `charts/nfs-csi` | `nfs-csi` | Dynamic NFS StorageClass `nas-nfs` |
| cnpg | `charts/cnpg` | `cnpg-system` | Postgres operator |
| monitoring-stack | `charts/monitoring-stack` | `monitoring` | Prometheus, Grafana, Alertmanager |
| gatus | `charts/gatus` | `gatus` | Synthetic uptime checks |
| tailscale-operator | `charts/tailscale-operator` | `tailscale` | Tailnet Ingress |
| gateway-api-crds | upstream Gateway API repository | `kube-system` | Gateway API CRDs |
| generic-device-plugin | `charts/generic-device-plugin` | `kube-system` | Hands the AMD iGPU (`devic.es/dri`) to Jellyfin for VAAPI |

## Workloads (`apps/workloads`)

| Application | Chart | Namespace | Notes |
| --- | --- | --- | --- |
| immich | `charts/immich` | `immich` | Photos. CNPG + NFS library volume |
| paperless-ngx | `charts/paperless-ngx` | `paperless-ngx` | Documents. CNPG + nas-nfs |
| homarr | `charts/homarr` | `homarr` | Dashboard. sqlite on local-path |
| opencloud | `charts/opencloud` | `opencloud` | Files. nas-nfs data, local-path state |
| jellyfin | `charts/jellyfin` | `jellyfin` | Media server. Official chart, local-path config/cache, shared `/volume1/media` |
| arr | `charts/arr` | `media` | Prowlarr, Sonarr, Radarr, Bazarr, Seerr, Configarr, Cleanuparr. External qBittorrent VM |
| labforge | `charts/labforge` | `labforge` | KVM lab control plane. Pocket ID + oauth2-proxy login, ntfy chat |

## How traffic reaches apps

```mermaid
flowchart LR
  lan[LAN client] --> vip[MetalLB VIP]
  vip --> traefik[Traefik]
  traefik --> svc[Service]
  svc --> pod[Pod]

  tailnet[Tailnet client] --> ts[Tailscale Ingress]
  ts --> svc
```

LAN DNS is served by the router's AdGuard Home, not by an in-cluster workload.
Point the router's DHCP DNS at the router address and configure these rewrites
there, all to Traefik (`192.168.8.11`):
`argocd.home.shatadru.in`, `grafana.home.shatadru.in`,
`prometheus.home.shatadru.in`, `alertmanager.home.shatadru.in`,
`gatus.home.shatadru.in`, `homarr.home.shatadru.in`,
`immich.home.shatadru.in`, `paperless.home.shatadru.in`,
`cloud.home.shatadru.in`, `collabora.home.shatadru.in`,
`companion.home.shatadru.in`, and `jellyfin.home.shatadru.in`. The router's
own UI is at `http://192.168.8.1`; add an `adguard.home.shatadru.in` rewrite
on the router itself only if that hostname is still wanted.
`prowlarr.home.shatadru.in`, `sonarr.home.shatadru.in`,
`radarr.home.shatadru.in`, `bazarr.home.shatadru.in`, `seerr.home.shatadru.in`, and
`cleanuparr.home.shatadru.in` are the media automation UIs.
`id.home.shatadru.in` is the Pocket ID LAN alias from `charts/labforge`.
Tailscale Ingress short names are `immich`, `paperless`, `jellyfin`,
`labforge`, and `pocket-id`. Paperless also allows `paperless.tail8fbf37.ts.net` and
`paperless.shatadru.in`. The tunnel for `paperless.shatadru.in` is not in
this repository. `photos.shatadru.in`, `shatadru.in`, and `sonalstudio.in`
are Gatus checks, not Ingresses.

## Chart extras

A few wrappers ship more than values:

- Immich: CNPG `Cluster`, library PV and PVC templates
- Paperless: CNPG `Cluster`, Tailscale Ingress template
- Jellyfin: official chart; shared `/volume1/media` mount and Tailscale Ingress template
- Arr: wrapper over `simplyzee/kube-arr` with Configarr, FlareSolverr, and a shared NFS media mount
- LabForge: thin wrapper over the released OCI chart (`ghcr.io/shatadru/charts/labforge`); login and chat are subcharts of that chart
- MetalLB: `IPAddressPool` and `L2Advertisement`
- NFS CSI: `StorageClass` named `nas-nfs`
- Tailscale operator: default `ProxyClass` with resource limits
