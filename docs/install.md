# Install guide

This guide takes you from bare hardware to a running homelab: one K3s node,
managed by Argo CD from a fork of this repository. Each step is short and
links to the detailed doc.

## What you need

| Need | Used for |
| --- | --- |
| One x86-64 Linux server | The K3s node |
| A NAS with NFS | Photos, documents, media and some app data |
| A domain on Cloudflare | Let's Encrypt wildcard certificate (DNS-01) |
| A LAN DNS server you control | Points `*.<your domain>` at Traefik |
| A Tailscale account | Remote access (optional) |
| A small VM | qBittorrent for the media stack (optional) |
| An Intel or AMD iGPU | Jellyfin hardware transcoding (optional) |
| On your workstation | `git`, `kubectl`, `helm`, `jq`, `curl` |

## Overview

```mermaid
flowchart TD
  fork[1. Fork and set your values] --> prep
  subgraph prep[2. Outside the cluster]
    nas[NAS exports]
    dns[LAN DNS]
    accts[Cloudflare and Tailscale]
    vm[qBittorrent VM]
  end
  prep --> boot[3. K3s, Cilium, Argo CD]
  boot --> secrets[4. Secrets]
  secrets --> sync[5. Sync infra, then workloads]
  sync --> setup[6. First-run setup in the apps]
  setup --> check[7. Check]
```

## 1. Fork and set your values

Fork the repository. In your fork, delete `apps/workloads/labforge.yaml`;
that app is specific to this homelab. Then replace these values with your own:

| Value | Where |
| --- | --- |
| Repository URL | `repoURL` in `clusters/production/*.yaml` and `apps/**/*.yaml` |
| Domain | Find with `git grep -n shatadru.in` |
| Node IP | `bootstrap/k3s/config.yaml`, `bootstrap/k3s/cilium-values.yaml`, `charts/cilium/values.yaml` |
| LoadBalancer pool, LAN interface | `charts/metallb/values.yaml` |
| Traefik IP | `charts/traefik/values.yaml` |
| NAS address and export paths | `charts/nfs-csi/values.yaml`, `charts/jellyfin/values.yaml`, `charts/immich/templates/library-pv.yaml`, `charts/arr/templates/media-pv.yaml` |
| Upstream DNS | `bootstrap/k3s/resolv.conf` |
| Tailnet name | `charts/paperless-ngx/values.yaml` |
| Timezone | `kube-arr.global.timezone` in `charts/arr/values.yaml` |

Keep notes that must not be published in a `local/` folder in your clone.
Git ignores it.

## 2. Prepare outside the cluster

- **NAS:** export `/volume1/k8s`, `/volume1/IMMICH` and `/volume1/media` to
  the node; the qBittorrent VM also needs `/volume1/media`. See
  [Secrets and storage](secrets-and-storage.md#storage-map) and
  [Media automation](media-stack.md#storage).
- **LAN DNS:** point every `*.<your domain>` name at the Traefik IP.
- **Cloudflare:** create an API token with Zone DNS Edit and Zone Read for
  your zone.
- **Tailscale:** create an OAuth client for the operator.
- **qBittorrent VM:** install `qbittorrent-nox`, mount the media export at
  `/data` and install the service, using the files in `vm/qbittorrent/`.
  Set a Web UI login.

## 3. Bootstrap the cluster

Follow [Bootstrap](bootstrap.md). In short:

1. Install K3s with `bootstrap/k3s/config.yaml` and `resolv.conf`.
2. Install Cilium with `bootstrap/k3s/cilium-values.yaml`.
3. Run `bootstrap/argocd/install.sh`.
4. Give Argo CD a deploy key for your fork.

## 4. Create the Secrets

Apps read passwords and tokens from Secrets you create; Git never holds
them. [Secrets and storage](secrets-and-storage.md#secrets-you-create-out-of-band)
lists each Secret, its namespace and keys. Skip Secrets for apps you have
turned off. `arr-api-keys`, `arr-qbit-credentials`, `unpackerr-metrics`
and `jellyfin-api-key` come later, from the media bootstrap scripts.
For Live TV, also create the `epg-channels` ConfigMap
([Live TV guide](media-stack.md#live-tv-guide)).

Put the values in a file under `local/`, so they never appear on a command
line or in shell history:

```bash
kubectl create namespace monitoring
kubectl create secret generic grafana-admin-credentials -n monitoring \
  --from-env-file=local/grafana.env   # lines like admin-user=...
```

## 5. Sync

```bash
kubectl apply -f clusters/production/infra.yaml
kubectl get applications -n argocd -w   # wait until all are Healthy
kubectl apply -f clusters/production/workloads.yaml
```

Argo CD is then at `https://argocd.<your domain>`. The first admin password
is in the `argocd-initial-admin-secret` Secret in namespace `argocd`.

## 6. First-run setup in the apps

- **Jellyfin:** finish the setup wizard and create the admin account.
- **Cleanuparr:** create the login on first visit.
- **Dispatcharr:** create the admin right after the first sync, then add
  playlists.
- **Media stack:** run the two scripts, then add indexers in Prowlarr. See
  [Media automation](media-stack.md#first-setup). After that, the
  `app-settings` job keeps Cleanuparr, Bazarr, Jellyfin transcoding and
  plugins, and qBittorrent configured from Git.

  | Script | Needs |
  | --- | --- |
  | `scripts/arr-bootstrap.sh` | `QBIT_HOST`, `QBIT_USERNAME`; prompts for the qBittorrent password. Optional: `BAZARR_OSCOM_USERNAME`, `BAZARR_OSCOM_PASSWORD` |
  | `scripts/seerr-bootstrap.sh` | A Jellyfin admin login in `~/.jellyfin-admin` (user on line 1, password on line 2), or `JELLYFIN_USERNAME` and `JELLYFIN_PASSWORD` |

  Keep these in a `local/` file and load it with
  `set -a; . local/install.env; set +a` before running the scripts.
- **Homepage:** run `scripts/homepage-bootstrap.sh` after the media scripts.
  It copies the widget keys into `homepage-widgets` and asks for an Immich
  API key with the `server.statistics` permission and the NAS web UI URL.
  It also copies the Labforge tailnet URL from its Ingress, so run it
  again if Labforge was installed later.
- **Immich:** create the admin account on first visit.
- **Grafana:** sign in with `grafana-admin-credentials`.

Other app settings live in the apps' own databases on the node. A rebuild
that keeps the PVCs keeps them.

## 7. Check

- Every Application is Synced and Healthy:
  `kubectl get applications -n argocd`.
- The wildcard certificate is Ready: `kubectl get certificate -n traefik`.
- Gatus at `https://gatus.<your domain>` shows green.
- Stuck pods: see the
  [failure checklist](secrets-and-storage.md#quick-failure-checklist).

## Knobs

Change these in your fork and merge; Argo CD applies them.

| To | Change |
| --- | --- |
| Drop a whole app | Delete `apps/<group>/<app>.yaml`. Argo CD deletes its resources; PVCs marked `Delete=false` and NAS data stay, other `local-path` data goes |
| Pause OpenCloud or Collabora | `opencloud.opencloud.enabled`, `opencloud.collabora.enabled` in `charts/opencloud/values.yaml` |
| Pick media apps | `kube-arr.<app>.enabled`, `seerr.enabled`, `cleanuparr.enabled`, `dispatcharr.enabled`, `flaresolverr.enabled` in `charts/arr/values.yaml` |
| Change the dashboard | `configMaps.homepage` in `charts/homepage/values.yaml` |
| Change video quality | Profiles and sizes in `charts/arr/templates/configarr-configmap.yaml` |
| Change subtitle language | `BAZARR_LANGUAGE`, `BAZARR_PROFILE_NAME`, `BAZARR_PROVIDERS` for `arr-bootstrap.sh` |
| Change Cleanuparr, Bazarr, Jellyfin or qBittorrent settings | `charts/arr/templates/app-settings-configmap.yaml`; private values in `app-settings-local` |
| Run without a GPU | Drop `apps/infra/generic-device-plugin.yaml`, the `devic.es/dri` limit in `charts/jellyfin/values.yaml` and the `jellyfin` block in the app-settings ConfigMap |
| Run without Tailscale | Drop `apps/infra/tailscale-operator.yaml`, Immich's `ingress.tailscale`, and the Jellyfin and Paperless `tailscale-ingress.yaml` |
| Tune Paperless backups | `backup.enabled`, `backup.schedule`, `backup.keep` in `charts/paperless-ngx/values.yaml` |
| Change where alerts go | `kube-prometheus-stack.alertmanager.config` in `charts/monitoring-stack/values.yaml` |
| Hide monitoring UIs | `kube-prometheus-stack.<app>.ingress.enabled` in `charts/monitoring-stack/values.yaml` |
| Resize app storage or limits | `persistence`, `resources` and `kube-arr.appDefaults` in each chart's `values.yaml` |

Run `tox` before you open a pull request; see [Testing and CI](testing.md).
