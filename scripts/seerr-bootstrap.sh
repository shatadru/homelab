#!/usr/bin/env bash
#
# One-time setup for Jellyfin libraries and Seerr. Safe to re-run.
#
# 1. Jellyfin: replace a "mixed" library pointing at /media with typed
#    libraries Movies (/media/movies) and Shows (/media/tv). Movies and shows
#    in one mixed library do not group episodes into series properly. Store
#    an API key for the app-settings sync job in Secret jellyfin-api-key.
# 2. Seerr: create the owner account from a Jellyfin admin login, connect the
#    existing Jellyfin, enable its libraries, add Sonarr and Radarr with the
#    Configarr quality profiles and root folders, and finish the setup wizard.
#
# Needs a Jellyfin ADMIN account. Put it in a file only you can read:
#
#   printf '%s\n%s\n' 'admin-user' 'admin-password' > ~/.jellyfin-admin
#   chmod 600 ~/.jellyfin-admin
#   ./scripts/seerr-bootstrap.sh
#
# or export JELLYFIN_USERNAME and JELLYFIN_PASSWORD. Secrets never go on a
# command line: they travel through environment variables, stdin, or files in
# a private temp directory.
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-media}"
JELLYFIN_NAMESPACE="${JELLYFIN_NAMESPACE:-jellyfin}"
JELLYFIN_ADMIN_FILE="${JELLYFIN_ADMIN_FILE:-$HOME/.jellyfin-admin}"

# How this script reaches the apps. By default it port-forwards the Services;
# tests point these at containers and set PORT_FORWARD=0.
PORT_FORWARD="${PORT_FORWARD:-1}"
JELLYFIN_URL="${JELLYFIN_URL:-http://127.0.0.1:18096}"
SEERR_URL="${SEERR_URL:-http://127.0.0.1:15055}"

# How Seerr reaches the other apps from inside the cluster, and the URLs it
# shows to users.
JELLYFIN_INTERNAL_HOST="${JELLYFIN_INTERNAL_HOST:-jellyfin.jellyfin.svc.cluster.local}"
JELLYFIN_INTERNAL_PORT="${JELLYFIN_INTERNAL_PORT:-8096}"
JELLYFIN_EXTERNAL_URL="${JELLYFIN_EXTERNAL_URL:-https://jellyfin.home.shatadru.in}"
SONARR_HOST="${SONARR_HOST:-arr-sonarr}"
RADARR_HOST="${RADARR_HOST:-arr-radarr}"
SONARR_EXTERNAL_URL="${SONARR_EXTERNAL_URL:-https://sonarr.home.shatadru.in}"
RADARR_EXTERNAL_URL="${RADARR_EXTERNAL_URL:-https://radarr.home.shatadru.in}"

# Quality profiles created by Configarr, and the shared-media root folders.
SONARR_PROFILE="${SONARR_PROFILE:-HD-1080p Compact}"
RADARR_PROFILE="${RADARR_PROFILE:-HD Bluray + WEB}"
SONARR_ROOT="${SONARR_ROOT:-/data/media/tv}"
RADARR_ROOT="${RADARR_ROOT:-/data/media/movies}"

die() { echo "error: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required"; }
need curl
need jq

# --- credentials -------------------------------------------------------------
if [[ -z "${JELLYFIN_USERNAME:-}" || -z "${JELLYFIN_PASSWORD:-}" ]]; then
  [[ -r "$JELLYFIN_ADMIN_FILE" ]] ||
    die "set JELLYFIN_USERNAME/JELLYFIN_PASSWORD or create $JELLYFIN_ADMIN_FILE (line 1 user, line 2 password)"
  if [[ "$(stat -c %a "$JELLYFIN_ADMIN_FILE")" != "600" && "$(stat -c %a "$JELLYFIN_ADMIN_FILE")" != "400" ]]; then
    die "$JELLYFIN_ADMIN_FILE must be chmod 600"
  fi
  { IFS= read -r JELLYFIN_USERNAME; IFS= read -r JELLYFIN_PASSWORD; } <"$JELLYFIN_ADMIN_FILE" || true
  [[ -n "${JELLYFIN_USERNAME:-}" && -n "${JELLYFIN_PASSWORD:-}" ]] ||
    die "$JELLYFIN_ADMIN_FILE must contain the username on line 1 and the password on line 2"
fi
export JELLYFIN_USERNAME JELLYFIN_PASSWORD

if [[ -z "${SONARR_API_KEY:-}" || -z "${RADARR_API_KEY:-}" ]]; then
  # Created by scripts/arr-bootstrap.sh.
  SONARR_API_KEY="$(kubectl get secret -n "$NAMESPACE" arr-api-keys -o jsonpath='{.data.SONARR_API_KEY}' | base64 -d)"
  RADARR_API_KEY="$(kubectl get secret -n "$NAMESPACE" arr-api-keys -o jsonpath='{.data.RADARR_API_KEY}' | base64 -d)"
  [[ -n "$SONARR_API_KEY" && -n "$RADARR_API_KEY" ]] ||
    die "secret ${NAMESPACE}/arr-api-keys is missing; run scripts/arr-bootstrap.sh first"
fi
export SONARR_API_KEY RADARR_API_KEY

TMP="$(mktemp -d)"
chmod 700 "$TMP"
PF_PIDS=()
cleanup() {
  # Close the sessions this script opened, then remove its private files.
  if [[ -s "$TMP/jf-header" ]]; then
    curl -sS -o /dev/null -X POST -H @"$TMP/jf-header" "${JELLYFIN_URL}/Sessions/Logout" || true
  fi
  if [[ -s "$TMP/seerr-cookies" ]]; then
    curl -sS -o /dev/null -X POST -b "$TMP/seerr-cookies" "${SEERR_URL}/api/v1/auth/logout" || true
  fi
  for pid in "${PF_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP"
}
trap cleanup EXIT

# --- reach the apps ----------------------------------------------------------
if [[ "$PORT_FORWARD" == "1" ]]; then
  kubectl rollout status -n "$NAMESPACE" deploy/arr-seerr --timeout=300s >/dev/null
  kubectl port-forward -n "$JELLYFIN_NAMESPACE" svc/jellyfin 18096:8096 >/dev/null 2>&1 &
  PF_PIDS+=($!)
  kubectl port-forward -n "$NAMESPACE" svc/arr-seerr 15055:5055 >/dev/null 2>&1 &
  PF_PIDS+=($!)
fi
for _ in $(seq 1 60); do
  curl -fsS -o /dev/null "${JELLYFIN_URL}/System/Info/Public" 2>/dev/null &&
    curl -fsS -o /dev/null "${SEERR_URL}/api/v1/status" 2>/dev/null && break
  sleep 2
done
curl -fsS -o /dev/null "${JELLYFIN_URL}/System/Info/Public" || die "cannot reach Jellyfin at ${JELLYFIN_URL}"
curl -fsS -o /dev/null "${SEERR_URL}/api/v1/status" || die "cannot reach Seerr at ${SEERR_URL}"

# ============================================================================
# 1. Jellyfin libraries
# ============================================================================
jf_client='MediaBrowser Client="homelab-bootstrap", Device="seerr-bootstrap", DeviceId="homelab-seerr-bootstrap", Version="1.0"'
printf 'Authorization: %s\n' "$jf_client" >"$TMP/jf-header"
jq -n '{Username: env.JELLYFIN_USERNAME, Pw: env.JELLYFIN_PASSWORD}' |
  curl -fsS -H 'Content-Type: application/json' -H @"$TMP/jf-header" --data-binary @- \
    "${JELLYFIN_URL}/Users/AuthenticateByName" >"$TMP/jf-auth.json" ||
  die "Jellyfin login failed for user '${JELLYFIN_USERNAME}'"
[[ "$(jq -r '.User.Policy.IsAdministrator' "$TMP/jf-auth.json")" == "true" ]] ||
  die "Jellyfin user '${JELLYFIN_USERNAME}' is not an administrator"
printf 'Authorization: %s, Token="%s"\n' "$jf_client" "$(jq -r .AccessToken "$TMP/jf-auth.json")" >"$TMP/jf-header"
rm -f "$TMP/jf-auth.json"

jf() { curl -fsS -H @"$TMP/jf-header" "$@"; }

jf "${JELLYFIN_URL}/Library/VirtualFolders" >"$TMP/jf-libs.json"

# A library pointing only at /media with no type is the old mixed library.
jq -r '.[] | select(.Locations == ["/media"] and ((.CollectionType // "mixed") == "mixed")) | .Name' "$TMP/jf-libs.json" |
  while IFS= read -r name; do
    echo "Jellyfin: removing mixed library '${name}' (/media)"
    jf -X DELETE "${JELLYFIN_URL}/Library/VirtualFolders?name=$(jq -rn --arg n "$name" '$n|@uri')&refreshLibrary=false" >/dev/null
  done

ensure_library() {
  local name="$1" type="$2" path="$3" existing
  existing="$(jq -r --arg p "$path" '.[] | select(.Locations | index($p)) | "\(.Name) (\(.CollectionType // "mixed"))"' "$TMP/jf-libs.json")"
  if [[ -n "$existing" ]]; then
    echo "Jellyfin: ${path} already in library ${existing}"
    return
  fi
  echo "Jellyfin: creating library '${name}' (${type}) at ${path}"
  jq -n --arg p "$path" '{LibraryOptions: {PathInfos: [{Path: $p}]}}' |
    jf -X POST -H 'Content-Type: application/json' --data-binary @- \
      "${JELLYFIN_URL}/Library/VirtualFolders?name=$(jq -rn --arg n "$name" '$n|@uri')&collectionType=${type}&refreshLibrary=true" >/dev/null
}
ensure_library Movies movies /media/movies
ensure_library Shows tvshows /media/tv

# API key for the app-settings sync job, stored in Secret jellyfin-api-key.
jf_key_app=app-settings-sync
jf_key() { jf "${JELLYFIN_URL}/Auth/Keys" | jq -j --arg a "$jf_key_app" '[.Items[] | select(.AppName == $a)][0].AccessToken // empty'; }
if [[ -z "$(jf_key)" ]]; then
  echo "Jellyfin: creating API key '${jf_key_app}'"
  jf -X POST "${JELLYFIN_URL}/Auth/Keys?app=${jf_key_app}" >/dev/null
fi
jf_key | kubectl create secret generic jellyfin-api-key -n "$NAMESPACE" \
  --from-file=JELLYFIN_API_KEY=/dev/stdin --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "Jellyfin: API key '${jf_key_app}' stored in ${NAMESPACE}/jellyfin-api-key"

# ============================================================================
# 2. Seerr
# ============================================================================
seerr() { curl -fsS -b "$TMP/seerr-cookies" -c "$TMP/seerr-cookies" "$@"; }
: >"$TMP/seerr-cookies"

public="$(curl -fsS "${SEERR_URL}/api/v1/settings/public")"
# MediaServerType: 1 Plex, 2 Jellyfin, 3 Emby, 4 not configured.
media_server_type="$(jq -r '.mediaServerType' <<<"$public")"
case "$media_server_type" in
  4)
    echo "Seerr: first run, creating the owner account from Jellyfin user '${JELLYFIN_USERNAME}'"
    export JELLYFIN_INTERNAL_HOST JELLYFIN_INTERNAL_PORT
    login_filter='{username: env.JELLYFIN_USERNAME, password: env.JELLYFIN_PASSWORD,
      hostname: env.JELLYFIN_INTERNAL_HOST, port: (env.JELLYFIN_INTERNAL_PORT | tonumber),
      useSsl: false, urlBase: "", serverType: 2}'
    ;;
  2)
    echo "Seerr: already connected to Jellyfin, signing in as '${JELLYFIN_USERNAME}'"
    login_filter='{username: env.JELLYFIN_USERNAME, password: env.JELLYFIN_PASSWORD}'
    ;;
  *) die "Seerr is set up for media server type ${media_server_type}, not Jellyfin" ;;
esac
jq -n "$login_filter" |
  seerr -o "$TMP/seerr-me.json" -H 'Content-Type: application/json' --data-binary @- \
    "${SEERR_URL}/api/v1/auth/jellyfin" ||
  die "Seerr could not sign in with the Jellyfin account (check the account and that Seerr reaches ${JELLYFIN_INTERNAL_HOST})"
# Permission bit 2 is ADMIN.
(( ($(jq -r '.permissions' "$TMP/seerr-me.json") & 2) == 2 )) ||
  die "Seerr user '${JELLYFIN_USERNAME}' is not a Seerr admin; sign in with the owner account"

# Links shown to users point at the LAN hostname, not the in-cluster Service.
jq -n --arg u "$JELLYFIN_EXTERNAL_URL" '{externalHostname: $u}' |
  seerr -o /dev/null -H 'Content-Type: application/json' --data-binary @- "${SEERR_URL}/api/v1/settings/jellyfin"

seerr -X POST "${SEERR_URL}/api/v1/settings/jellyfin/library/sync" >"$TMP/seerr-libs.json"
jq -r '.[] | select(.enabled != true) | .id' "$TMP/seerr-libs.json" | while IFS= read -r id; do
  seerr -o /dev/null -X PUT -H 'Content-Type: application/json' -d '{"enabled":true}' \
    "${SEERR_URL}/api/v1/settings/jellyfin/library/${id}"
done

# Add or update one Sonarr/Radarr server. $1 sonarr|radarr.
configure_dvr() {
  local kind="$1" host port key_var profile root external name test body id
  if [[ "$kind" == sonarr ]]; then
    host="$SONARR_HOST" port=8989 key_var=SONARR_API_KEY profile="$SONARR_PROFILE" root="$SONARR_ROOT" external="$SONARR_EXTERNAL_URL" name=Sonarr
  else
    host="$RADARR_HOST" port=7878 key_var=RADARR_API_KEY profile="$RADARR_PROFILE" root="$RADARR_ROOT" external="$RADARR_EXTERNAL_URL" name=Radarr
  fi
  export DVR_HOST="$host" DVR_PORT="$port" DVR_KEY_VAR="$key_var"

  test="$(jq -n '{hostname: env.DVR_HOST, port: (env.DVR_PORT|tonumber), apiKey: env[env.DVR_KEY_VAR], useSsl: false, baseUrl: ""}' |
    seerr -H 'Content-Type: application/json' --data-binary @- "${SEERR_URL}/api/v1/settings/${kind}/test")" ||
    die "Seerr cannot reach ${name} at ${host}:${port}"

  local profile_id
  profile_id="$(jq -r --arg p "$profile" '.profiles[] | select(.name == $p) | .id' <<<"$test")"
  [[ -n "$profile_id" ]] ||
    die "${name} has no quality profile '${profile}' (has: $(jq -r '[.profiles[].name] | join(", ")' <<<"$test"))"
  jq -e --arg r "$root" '.rootFolders | map(.path | rtrimstr("/")) | index($r | rtrimstr("/"))' <<<"$test" >/dev/null ||
    die "${name} has no root folder '${root}' (has: $(jq -r '[.rootFolders[].path] | join(", ")' <<<"$test"))"

  export DVR_NAME="$name" DVR_PROFILE="$profile" DVR_PROFILE_ID="$profile_id" DVR_ROOT="$root" DVR_EXTERNAL="$external"
  body="$(jq -n --arg kind "$kind" '
    {name: env.DVR_NAME, hostname: env.DVR_HOST, port: (env.DVR_PORT|tonumber),
     apiKey: env[env.DVR_KEY_VAR], useSsl: false, baseUrl: "",
     activeProfileId: (env.DVR_PROFILE_ID|tonumber), activeProfileName: env.DVR_PROFILE,
     activeDirectory: env.DVR_ROOT, tags: [], is4k: false, isDefault: true,
     externalUrl: env.DVR_EXTERNAL, syncEnabled: true, preventSearch: false,
     tagRequests: false, overrideRule: []}
    + (if $kind == "sonarr" then
        {seriesType: "standard", animeSeriesType: "anime",
         activeAnimeProfileId: (env.DVR_PROFILE_ID|tonumber), activeAnimeProfileName: env.DVR_PROFILE,
         activeAnimeDirectory: env.DVR_ROOT, animeTags: [],
         enableSeasonFolders: true, monitorNewItems: "all"}
       else {minimumAvailability: "released"} end)')"

  id="$(seerr "${SEERR_URL}/api/v1/settings/${kind}" | jq -r --arg n "$name" '.[] | select(.name == $n) | .id' | head -n1)"
  if [[ -n "$id" ]]; then
    printf '%s' "$body" | seerr -o /dev/null -X PUT -H 'Content-Type: application/json' --data-binary @- \
      "${SEERR_URL}/api/v1/settings/${kind}/${id}"
    echo "Seerr: updated ${name} (${host}:${port}, profile '${profile}', ${root})"
  else
    printf '%s' "$body" | seerr -o /dev/null -H 'Content-Type: application/json' --data-binary @- \
      "${SEERR_URL}/api/v1/settings/${kind}"
    echo "Seerr: added ${name} (${host}:${port}, profile '${profile}', ${root})"
  fi
}
configure_dvr sonarr
configure_dvr radarr

seerr -o /dev/null -X POST "${SEERR_URL}/api/v1/settings/initialize"
# Pick up anything already in the Jellyfin libraries.
seerr -o /dev/null -X POST "${SEERR_URL}/api/v1/settings/jobs/jellyfin-full-scan/run" || true

# --- summary -----------------------------------------------------------------
jf "${JELLYFIN_URL}/Library/VirtualFolders" |
  jq -r '"Jellyfin libraries: " + ([.[] | "\(.Name) (\(.CollectionType // "mixed")) \(.Locations | join(","))"] | join("; "))'
seerr "${SEERR_URL}/api/v1/settings/jellyfin/library" |
  jq -r '"Seerr libraries:    " + ([.[] | "\(.name) [\(if .enabled then "on" else "off" end)]"] | join(", "))'
curl -fsS "${SEERR_URL}/api/v1/settings/public" | jq -r '"Seerr initialized:  \(.initialized)"'
echo "Seerr is ready at https://seerr.home.shatadru.in (sign in with your Jellyfin account)."
