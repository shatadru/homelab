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
| Configarr | Applies the Sonarr, Radarr and Prowlarr config in Git every 30 minutes |
| App settings | Applies the Cleanuparr, Bazarr, Jellyfin and qBittorrent settings in Git every 30 minutes, and installs listed Jellyfin plugins (Jellyfin restarts for a new one when nothing is playing) |
| FlareSolverr | Proxy for Prowlarr indexers tagged `flaresolverr` |
| Dispatcharr | IPTV playlists and guides; one HDHomeRun-style tuner for Jellyfin Live TV |
| Unpackerr | Extracts RAR releases so Sonarr and Radarr can import them |
| EPG grabber | Daily CronJob that fetches the Live TV programme guide for Dispatcharr, and a small server for it |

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
2. Run the bootstrap. It creates `arr-api-keys`, `arr-qbit-credentials`
   and `unpackerr-metrics` (Unpackerr waits for it), sets qBittorrent
   paths and categories, connects Bazarr and starts Configarr. Add
   `BAZARR_OSCOM_USERNAME` and `BAZARR_OSCOM_PASSWORD` for
   OpenSubtitles.com.

   ```bash
   QBIT_HOST=<host> QBIT_USERNAME=<user> ./scripts/arr-bootstrap.sh
   ```

3. Add indexers in Prowlarr.
4. Run `./scripts/seerr-bootstrap.sh` with a Jellyfin admin login. The
   script header explains how to pass it. It also stores a Jellyfin API key
   in `jellyfin-api-key` for the app-settings job.
5. Create the Cleanuparr login in its UI, then re-run `arr-bootstrap.sh` so
   `arr-api-keys` gets Cleanuparr's API key. The app-settings job configures
   the rest.
6. Create the Dispatcharr admin in its UI right after the first sync
   (until then anyone on the LAN can), then add playlists and guides
   there. In Jellyfin's Live TV, add an HDHomeRun tuner at
   `http://arr-dispatcharr.media.svc.cluster.local:9191/hdhr` and an
   XMLTV guide at `http://arr-dispatcharr.media.svc.cluster.local:9191/output/epg`.

Both scripts are safe to re-run.

## Live TV guide

The `arr-epg-grab` CronJob runs the iptv-org grabber daily at 03:00 UTC
for the channels in `channels.xml` from the `epg-channels` ConfigMap,
which is created by hand because it names the channels. The `arr-epg`
Deployment serves the last guide it wrote. List channels in the iptv-org
[channels.xml format](https://github.com/iptv-org/epg#use-custom-channel-list), keep the
file in `local/`, then:

```bash
kubectl create configmap -n media epg-channels \
  --from-file=channels.xml=local/epg-channels.xml \
  --dry-run=client -o yaml | kubectl apply -f -
```

The next run picks up the change. To grab straight away, and once after
the first install (until then `guide.xml` is missing and its Gatus check
fails), run:

```bash
kubectl create job -n media --from=cronjob/arr-epg-grab "epg-grab-$(date +%s)"
```

A run of about 1300 channels takes about 15 minutes and needs about 2
GiB of memory. Leave out sites that download a whole guide file per
channel, such as `epgshare01.online`, `epg.iptvx.one` and `tv.dir.bg`:
each can hold up to 500 MB in memory and pushes the run past its limit.
A run that fails, or that gets no programmes at all (for example with no
network), raises `CronJobLastRunFailed`, and the previous guide stays in
place.

In Dispatcharr, add an XMLTV EPG source at
`http://arr-epg.media.svc.cluster.local:3000/guide.xml`.

## Configarr and app settings

Configarr reads `charts/arr/templates/configarr-configmap.yaml`. The
`app-settings` CronJob reads `charts/arr/templates/app-settings-configmap.yaml`
and writes only values that differ; a missing API key skips that app. Set
`appSettings.dryRun: "true"` to only log the changes.

Run either now instead of waiting for the schedule:

```bash
kubectl create job -n media --from=cronjob/configarr configarr-manual
kubectl create job -n media --from=cronjob/app-settings app-settings-manual
kubectl logs -n media job/app-settings-manual -c sync -f
```

### Local Configarr overrides

Settings that stay out of Git go in optional ConfigMaps: `configarr-local`
for Configarr (such as indexers and their `flaresolverr` tags) and
`app-settings-local` for the app-settings job. Each run merges them over the
Git config: maps by key, lists replaced whole.

```bash
kubectl create configmap configarr-local -n media \
  --from-file=indexers.yml --dry-run=client -o yaml | kubectl apply -f -
kubectl create configmap app-settings-local -n media \
  --from-file=settings.yml=local/app-settings-local.yml \
  --dry-run=client -o yaml | kubectl apply -f -
```

## Access

Each UI is at `<app>.home.shatadru.in`, LAN only. FlareSolverr has no
Ingress.
