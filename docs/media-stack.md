# Media automation

`charts/arr` runs the request-to-library pipeline in the `media` namespace.
qBittorrent runs on a separate VM; Jellyfin is its own app.

| App | Role |
| --- | --- |
| Seerr | Request UI; users sign in with Jellyfin |
| Sonarr, Radarr | TV and movies |
| Prowlarr | Indexers, synced to Sonarr and Radarr |
| Bazarr | Subtitles |
| Cleanuparr | Clears stalled and failed downloads |
| Configarr | Applies the config in Git every 30 minutes |
| FlareSolverr | Proxy for Prowlarr indexers tagged `flaresolverr` |

```text
Seerr → Sonarr/Radarr → qBittorrent VM → /data/torrents
                     → hardlink import → /data/media → Jellyfin
```

## Storage

The apps and the VM mount `/volume1/media` at `/data`; Jellyfin mounts
`/volume1/media/media` read-only at `/media`. `media-pv.yaml` explains the
`nosharecache` mount option.

App config lives on `local-path` PVCs that Argo CD never prunes. Delete the
`arr-*-config` PVCs by hand when retiring the stack.

## Quality

Everything is 1080p, configured by Configarr from TRaSH Guides:

- TV: `HD-1080p Compact` (default, original audio) and
  `HD-1080p Compact (English audio)`
- Movies: `HD Bluray + WEB` (original audio)
- x265 is scored 0

## First setup

1. Sync `arr` and wait for the pods.
2. Run the bootstrap. It creates `arr-api-keys` and `arr-qbit-credentials`,
   sets qBittorrent paths and categories, connects Bazarr and starts
   Configarr. Add `BAZARR_OSCOM_USERNAME` and `BAZARR_OSCOM_PASSWORD` for
   OpenSubtitles.com.

   ```bash
   QBIT_HOST=<host> QBIT_USERNAME=<user> ./scripts/arr-bootstrap.sh
   ```

3. Add indexers in Prowlarr.
4. Run `./scripts/seerr-bootstrap.sh` with a Jellyfin admin login. The
   script header explains how to pass it.
5. In Cleanuparr, create the login, add Sonarr, Radarr and qBittorrent, and
   enable the Queue Cleaner. Its settings stay in its database.

Both scripts are safe to re-run.

## Configarr

Run it now instead of waiting for the schedule:

```bash
kubectl create job -n media --from=cronjob/configarr configarr-manual
kubectl logs -n media job/configarr-manual -f
```

### Local Configarr overrides

Settings that stay out of Git, such as indexers and their `flaresolverr`
tags, go in an optional `configarr-local` ConfigMap. Each run merges it over
the Git config: maps by key, lists replaced whole.

```bash
kubectl create configmap configarr-local -n media \
  --from-file=indexers.yml --dry-run=client -o yaml | kubectl apply -f -
```

## Access

Each UI is at `<app>.home.shatadru.in`, LAN only. FlareSolverr has no
Ingress.
