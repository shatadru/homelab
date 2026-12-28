# Media automation

The media automation stack is split between Kubernetes and the isolated
qBittorrent VM.

- **Kubernetes:** Prowlarr, Sonarr, Radarr, Bazarr, Seerr, Cleanuparr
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
- quality profiles (1080p):
  - TV: `HD-1080p Compact` (default), any 1080p source, no upgrades
  - TV: `HD-1080p Compact (English audio)` for dubbed non-English shows
  - Movies: TRaSH `HD Bluray + WEB`
  - x265 scored 0; releases without the original language rejected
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

It reads the generated API keys from the running pods, then:

- creates `arr-api-keys` and `arr-qbit-credentials`
- points qBittorrent at `/data/torrents` and creates the `tv`/`movies` categories
- connects Bazarr to Sonarr and Radarr with a language profile and providers
- starts a Configarr job

## Configarr

Configarr runs as a CronJob every 30 minutes. It reads `charts/arr/templates/configarr-configmap.yaml`.

Trigger it manually:

```bash
kubectl delete job -n media configarr-manual --ignore-not-found
kubectl create job -n media --from=cronjob/configarr configarr-manual
kubectl logs -n media job/configarr-manual -f
```

## Remaining manual steps

- **Indexers:** add torrent indexers once in Prowlarr. Configarr already
  configured Prowlarr’s Sonarr/Radarr applications and enables indexer sync, so
  new indexers propagate automatically.
- **Subtitle provider accounts:** the bootstrap script enables the providers
  that need no account (`embeddedsubtitles`, `subf2m`, `subtitlecat`,
  `animetosho`). `opensubtitlescom`, the best general provider, needs a free
  account; run the bootstrap with `BAZARR_OSCOM_USERNAME` and
  `BAZARR_OSCOM_PASSWORD` set to add it.
- **Seerr:** run `scripts/seerr-bootstrap.sh` once; see [Seerr](#seerr).

## Bazarr

Bazarr starts unconfigured: it points at `127.0.0.1` with empty API keys and
has no language profile or providers, so it does nothing until it is
connected. Configarr cannot manage Bazarr, so `scripts/arr-bootstrap.sh` drives
Bazarr's own settings API (`POST /api/system/settings`) as part of the
bootstrap. It sets:

- Sonarr at `http://arr-sonarr:8989` and Radarr at `http://arr-radarr:7878`,
  using the API keys read from the pods
- `general.use_sonarr` and `general.use_radarr` on
- an English language profile (change with `BAZARR_PROFILE_NAME`,
  `BAZARR_LANGUAGE`)
- the no-account providers listed above

The script then reads the settings back and waits until Bazarr reports the
Sonarr and Radarr versions, which only happens once the connections really
work. Re-running it is safe: it updates the same profile and the same provider
list. Note that it replaces the enabled provider list, so add providers in the
script rather than only in the UI.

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
- seeding stops at ratio 2 or after 14 days; the torrent is stopped, then
  Sonarr/Radarr remove it (their download clients have *Remove Completed*
  on). The library copy stays because imports are hardlinks.
- UPnP off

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
must carry the `flaresolverr` tag before FlareSolverr is used for it. Tagging
every indexer is safe: Prowlarr tries each request directly first and only
hands it to FlareSolverr when Cloudflare answers with a challenge.

Which indexers are used is kept out of Git. Tag them either in the Prowlarr UI,
or in the out-of-band `configarr-local` ConfigMap (see
[Local Configarr overrides](#local-configarr-overrides)), so Configarr keeps
the tag applied:

```yaml
prowlarr:
  main:
    indexers:
      data:
        - name: <display name in Prowlarr>
          definition: <definition name>
          tags:
            - flaresolverr
```

Configarr matches indexers by display name and only changes what the entry
sets, so priority, sync profile and fields stay as set in the UI.

Sonarr and Radarr need no FlareSolverr settings. The indexers Prowlarr syncs to
them point back at Prowlarr, so every search goes through Prowlarr and its
proxy.

FlareSolverr has no Ingress on purpose: it has no UI, only Prowlarr calls it,
and exposing it would give the LAN an open proxy that drives a browser.

Disable the deployment with `flaresolverr.enabled: false` in
`charts/arr/values.yaml`.

## Local Configarr overrides

Some Configarr settings should not be committed, such as which Prowlarr
indexers are in use. The Configarr CronJob deep-merges an optional ConfigMap
named `configarr-local` over `charts/arr/templates/configarr-configmap.yaml`
before each run (an init container running `yq`). It is created with
`kubectl`, like the Secrets, and is not in Git. Without it, Configarr uses the
Git config unchanged.

Maps merge key by key; a list in the overlay replaces the same list from Git.
Every `*.yml` / `*.yaml` key in the ConfigMap is merged, in name order.

```bash
kubectl create configmap configarr-local -n media \
  --from-file=indexers.yml=./indexers.yml \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl delete job -n media configarr-manual --ignore-not-found
kubectl create job -n media --from=cronjob/configarr configarr-manual
kubectl logs -n media job/configarr-manual -c merge-config
```

## Ingress

The chart creates:

- `prowlarr.home.shatadru.in`
- `sonarr.home.shatadru.in`
- `radarr.home.shatadru.in`
- `bazarr.home.shatadru.in`
- `seerr.home.shatadru.in`
- `cleanuparr.home.shatadru.in`

LAN only. Do not expose them publicly.

## Cleanuparr

Removes stalled and failed downloads, blocklists them and searches again.
UI: `cleanuparr.home.shatadru.in`. Settings live in its database, not in Git:
create the login on first visit, add Sonarr, Radarr and the download client,
then enable the Queue Cleaner.

## Optional additions

- **Recyclarr** is unnecessary while Configarr manages the same TRaSH profiles
- additional quality profiles for 4K/anime
- Tailscale ingress for remote access

## Seerr

Seerr is the request UI: browse movies and shows, click Request, and Seerr
adds them to Radarr or Sonarr. Users sign in with their Jellyfin accounts. It
runs from `charts/arr/templates/seerr.yaml` (config on a protected
`local-path` PVC) at `seerr.home.shatadru.in`, LAN only.

It connects to the existing Jellyfin (`jellyfin.jellyfin.svc.cluster.local`);
it does not run its own. Its first-run setup needs a Jellyfin **admin**
account, because Seerr creates its owner account from that login. Run once,
after `scripts/arr-bootstrap.sh`:

```bash
printf '%s\n%s\n' 'jellyfin-admin-user' 'jellyfin-admin-password' > ~/.jellyfin-admin
chmod 600 ~/.jellyfin-admin
./scripts/seerr-bootstrap.sh
rm ~/.jellyfin-admin   # optional; only needed for re-runs
```

The script:

- replaces a Jellyfin library of the mixed type pointing at `/media` with
  typed libraries **Movies** (`/media/movies`) and **Shows** (`/media/tv`);
  mixed libraries do not group episodes into series properly
- creates the Seerr owner from the Jellyfin admin, points Jellyfin links at
  `https://jellyfin.home.shatadru.in`, and enables the Jellyfin libraries
- adds Sonarr (`HD-1080p Compact`, `/data/media/tv`) and Radarr (`HD Bluray + WEB`,
  `/data/media/movies`) as the default servers, then finishes the wizard

It is safe to re-run: existing libraries and servers are updated, not
duplicated. Secrets are never passed as command-line arguments; the script
reaches Jellyfin and Seerr through `kubectl port-forward`. Other Jellyfin users
can sign in to Seerr and request with the default permissions; adjust them
under Settings → Users.
