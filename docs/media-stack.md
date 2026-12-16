# Media automation

The media automation stack is split between Kubernetes and the isolated
qBittorrent VM.

- **Kubernetes:** Prowlarr, Sonarr, Radarr, Bazarr
- **VM:** qBittorrent, behind the GL.iNet NordVPN client
- **Storage:** one shared NFS export at `/volume1/media`
- **Configuration:** Configarr, driven by the same TRaSH Guides used by Recyclarr

```text
Prowlarr → Sonarr/Radarr → qBittorrent VM
                              ↓
                        /data/torrents
                              ↓
                     import / hardlink
                              ↓
                        /data/media
                              ↓
                         Jellyfin
```

## Why this chart

`charts/arr` wraps `simplyzee/kube-arr`. It provides:

- tested LinuxServer.io images
- one shared media volume mounted at `/data` in every app
- `Recreate` updates for SQLite config volumes
- probes, services, and optional ingress
- stable service names such as `arr-sonarr` and `arr-radarr`

Configarr then applies the settings that would otherwise require clicking
through each UI:

- root folders
- qBittorrent download client
- TRaSH WEB-1080p and HD Blu-ray/WEB quality profiles
- custom formats and media naming
- Prowlarr applications and indexer sync

## Storage layout

```text
/volume1/media
├── torrents
│   ├── incomplete
│   ├── movies
│   └── tv
└── media
    ├── movies
    └── tv
```

The apps mount `/volume1/media` at `/data` through the static PV `arr-media-pv`
(`charts/arr/templates/media-pv.yaml`). It sets `nosharecache` so it does not
collide with Jellyfin's mount of the same filesystem; see
[Secrets and storage](secrets-and-storage.md). Jellyfin mounts
`/volume1/media/media` at `/media` read-only.

App config (databases, API keys, indexers) lives on `local-path` PVCs
declared by the wrapper chart (`charts/arr/templates/config-pvcs.yaml`)
with Argo CD `Prune=false,Delete=false`, like Jellyfin's config volume.
Deleting the arr Application therefore does not delete the config data;
remove the `arr-*-config` PVCs manually when retiring the stack.

## First sync

After `arr` is Synced and the pods are Ready, run the bootstrap script once:

```bash
QBIT_USERNAME=admin QBIT_PASSWORD='your-qbittorrent-password' \
  ./scripts/arr-bootstrap.sh
```

It reads the generated API keys from the running pods, creates:

- `arr-api-keys`
- `arr-qbit-credentials`

and starts a Configarr job.

## Configarr

Configarr runs as a CronJob every 30 minutes. It reads `charts/arr/templates/configarr-configmap.yaml`.

Trigger it manually:

```bash
kubectl delete job -n media configarr-manual --ignore-not-found
kubectl create job -n media --from=cronjob/configarr configarr-manual
kubectl logs -n media job/configarr-manual -f
```

## Remaining manual steps

- **Indexers:** add Usenet/torrent indexers once in Prowlarr. Configarr already
  configured Prowlarr’s Sonarr/Radarr applications and enables indexer sync, so
  new indexers propagate automatically.
- **Bazarr:** connect it to Sonarr/Radarr once in its UI. Configarr does not
  manage Bazarr.
- **Seerr:** optional; add it after the core stack if you want a request UI.

qBittorrent save paths and categories are set by the bootstrap script. If you
change the qBittorrent Web UI password, update `arr-qbit-credentials` and
rerun Configarr.

## qBittorrent VM

The VM mounts the same export at `/data`. The bootstrap script sets these
qBittorrent settings through its Web API:

- default save path `/data/torrents`, incomplete downloads in
  `/data/torrents/incomplete`
- default torrent management mode **Automatic**. Sonarr and Radarr send only a
  category; in Manual mode qBittorrent ignores the category path and
  downloads to its default path, which the arr pods cannot see.
- category `tv` → `/data/torrents/tv`
- category `movies` → `/data/torrents/movies`

Other expectations:

- Web UI on `http://100.120.81.20:8080`, LAN/Tailscale only
- no port forwarding
- runs as `cloud-user` (uid 1000, same as the arr apps' `PUID`) from
  `qbittorrent-nox.service`, which waits for the `/data` mount

The service and fstab sample are in `vm/qbittorrent/`. Configarr connects to
qBittorrent at `100.120.81.20:8080`.

## FlareSolverr

Some indexers sit behind a Cloudflare challenge that Prowlarr cannot pass on
its own. `charts/arr` runs FlareSolverr in the `media` namespace, and the
Configarr config registers it in Prowlarr as an indexer proxy pointing at
`http://flaresolverr:8191/`.

A proxy only applies to an indexer when their tags intersect, so an indexer
must carry the `flaresolverr` tag before FlareSolverr is used for it. In the
Configarr config:

```yaml
prowlarr:
  main:
    indexers:
      data:
        - name: <indexer name>
          definition: <indexer name>
          enable: true
          sync_profile: Standard
          tags:
            - flaresolverr
```

The same tag can be set on an existing indexer in the Prowlarr UI. Indexers
without the tag are contacted directly and never touch FlareSolverr.

Disable the deployment with `flaresolverr.enabled: false` in
`charts/arr/values.yaml`.

## Ingress

The chart creates:

- `prowlarr.home.shatadru.in`
- `sonarr.home.shatadru.in`
- `radarr.home.shatadru.in`
- `bazarr.home.shatadru.in`

LAN only. Do not expose them publicly.

## Optional additions

- **Seerr** for requests
- **Recyclarr** is unnecessary while Configarr manages the same TRaSH profiles
- additional quality profiles for 4K/anime
- Tailscale ingress for remote access
