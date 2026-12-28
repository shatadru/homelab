#!/usr/bin/env bash
#
# One-time bootstrap for the Arr stack.
#
# The Servarr apps generate their own API keys on first start. This script
# reads those keys from the running pods, creates the Kubernetes Secret that
# Configarr consumes, sets qBittorrent's save paths, torrent management mode,
# and categories, and connects Bazarr to Sonarr and Radarr with a language
# profile and free subtitle providers.
#
# Run this after the Arr Argo application is Synced and the pods are Ready:
#
#   QBIT_HOST=<host> QBIT_USERNAME=admin QBIT_PASSWORD='...' ./scripts/arr-bootstrap.sh
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-media}"
QBIT_HOST="${QBIT_HOST:?set QBIT_HOST to the qBittorrent Web UI host}"
QBIT_URL="${QBIT_URL:-http://${QBIT_HOST}:8080}"
QBIT_USERNAME="${QBIT_USERNAME:-admin}"

if [[ -z "${QBIT_PASSWORD:-}" ]]; then
  read -rsp "qBittorrent Web UI password: " QBIT_PASSWORD
  echo
fi

for app in sonarr radarr prowlarr; do
  kubectl rollout status -n "$NAMESPACE" "deploy/arr-${app}" --timeout=300s >/dev/null
done

api_key() {
  local app="$1"
  kubectl exec -n "$NAMESPACE" "deploy/arr-${app}" -- \
    sh -c 'cat /config/config.xml' |
    sed -n 's:.*<ApiKey>\([^<]*\)</ApiKey>.*:\1:p' |
    head -n1
}

SONARR_API_KEY="$(api_key sonarr)"
RADARR_API_KEY="$(api_key radarr)"
PROWLARR_API_KEY="$(api_key prowlarr)"

for key in SONARR_API_KEY RADARR_API_KEY PROWLARR_API_KEY; do
  if [[ -z "${!key}" ]]; then
    echo "error: could not read ${key}; are the pods running?" >&2
    exit 1
  fi
done

kubectl create secret generic arr-api-keys -n "$NAMESPACE" \
  --from-literal=SONARR_API_KEY="$SONARR_API_KEY" \
  --from-literal=RADARR_API_KEY="$RADARR_API_KEY" \
  --from-literal=PROWLARR_API_KEY="$PROWLARR_API_KEY" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl create secret generic arr-qbit-credentials -n "$NAMESPACE" \
  --from-literal=QBIT_HOST="$QBIT_HOST" \
  --from-literal=QBIT_USERNAME="$QBIT_USERNAME" \
  --from-literal=QBIT_PASSWORD="$QBIT_PASSWORD" \
  --dry-run=client -o yaml | kubectl apply -f -

# Configure qBittorrent so downloads land on the shared export.
cookie="$(mktemp)"
trap 'rm -f "$cookie"' EXIT
# qBittorrent 5.x answers bad credentials with 401, so -f stops here.
curl -fsS -c "$cookie" \
  --data-urlencode "username=${QBIT_USERNAME}" \
  --data-urlencode "password=${QBIT_PASSWORD}" \
  "${QBIT_URL}/api/v2/auth/login" >/dev/null

# Sonarr and Radarr add torrents with only a category. In qBittorrent's
# default Manual torrent management mode the category save path is ignored
# and files go to the default save path (~/Downloads on the VM), which the
# arr pods cannot see. Automatic mode makes the category paths apply.
#
# Seeding stops at ratio 2 or after 14 days (20160 minutes), whichever comes
# first. max_ratio_act 0 is "Stop" (1 would remove the torrent, 3 would also
# delete its files); Sonarr and Radarr then remove stopped torrents they have
# imported, and the library copies stay because imports are hardlinks.
# UPnP is off: the VM sits behind the router's VPN, so it serves no purpose.
curl -fsS -b "$cookie" \
  --data-urlencode 'json={"save_path":"/data/torrents","temp_path_enabled":true,"temp_path":"/data/torrents/incomplete","auto_tmm_enabled":true,"max_ratio_enabled":true,"max_ratio":2,"max_seeding_time_enabled":true,"max_seeding_time":20160,"max_ratio_act":0,"upnp":false}' \
  "${QBIT_URL}/api/v2/app/setPreferences" >/dev/null

# Create the categories, or fix their save path if they already exist.
for category in tv movies; do
  args=(--data-urlencode "category=${category}" --data-urlencode "savePath=/data/torrents/${category}")
  code="$(curl -sS -o /dev/null -w '%{http_code}' -b "$cookie" "${args[@]}" \
    "${QBIT_URL}/api/v2/torrents/createCategory")"
  case "$code" in
    200) ;;
    409)
      curl -fsS -b "$cookie" "${args[@]}" \
        "${QBIT_URL}/api/v2/torrents/editCategory" >/dev/null
      ;;
    *)
      echo "error: qBittorrent createCategory ${category} returned HTTP ${code}" >&2
      exit 1
      ;;
  esac
done

kubectl delete job -n "$NAMESPACE" configarr-manual --ignore-not-found >/dev/null
kubectl create job -n "$NAMESPACE" --from=cronjob/configarr configarr-manual

# >>> bazarr-bootstrap >>>
# Bazarr ships unconfigured: it points at 127.0.0.1 with empty API keys and has
# no language profile or providers, so it does nothing. Configarr cannot manage
# it, so drive Bazarr's own settings API (POST /api/system/settings), which
# takes dash-separated form keys matching its nested config and returns 204.
#
# BAZARR_RUNNER exists so the tests can exercise this same code against a
# throwaway container instead of the cluster pod.
BAZARR_RUNNER="${BAZARR_RUNNER:-kubectl exec -n ${NAMESPACE} deploy/arr-bazarr --}"
BAZARR_URL="${BAZARR_URL:-http://localhost:6767}"
BAZARR_LANGUAGE="${BAZARR_LANGUAGE:-en}"
BAZARR_PROFILE_NAME="${BAZARR_PROFILE_NAME:-English}"
# Providers that need no account at all. opensubtitlescom (the best general
# provider) needs a free account: export BAZARR_OSCOM_USERNAME and
# BAZARR_OSCOM_PASSWORD to add it.
BAZARR_PROVIDERS="${BAZARR_PROVIDERS:-embeddedsubtitles subf2m subtitlecat animetosho}"

# shellcheck disable=SC2086
bazarr() { ${BAZARR_RUNNER} "$@"; }

BAZARR_API_KEY="$(bazarr sh -c 'sed -n "s/^  apikey: //p" /config/config/config.yaml | head -n1' | tr -d '\r"')"
if [[ -z "$BAZARR_API_KEY" ]]; then
  echo "error: could not read the Bazarr API key from /config/config/config.yaml" >&2
  exit 1
fi

bazarr_get() {
  bazarr curl -sS -H "X-API-KEY: ${BAZARR_API_KEY}" "${BAZARR_URL}/api/$1"
}

# One profile with the requested language. profileId 1 is Bazarr's first free
# id on a fresh install; re-running updates the same profile.
profile_json="$(printf '[{"profileId":1,"name":"%s","cutoff":null,"items":[{"id":1,"language":"%s","hi":"False","forced":"False","audio_exclude":"False","audio_only_include":"False"}],"mustContain":[],"mustNotContain":[],"originalFormat":null,"tag":null}]' \
  "$BAZARR_PROFILE_NAME" "$BAZARR_LANGUAGE")"

settings_args=(
  # Sonarr / Radarr connections, using the keys read from the app pods.
  --data-urlencode "settings-sonarr-ip=arr-sonarr"
  --data-urlencode "settings-sonarr-port=8989"
  --data-urlencode "settings-sonarr-base_url=/"
  --data-urlencode "settings-sonarr-ssl=false"
  --data-urlencode "settings-sonarr-apikey=${SONARR_API_KEY}"
  --data-urlencode "settings-radarr-ip=arr-radarr"
  --data-urlencode "settings-radarr-port=7878"
  --data-urlencode "settings-radarr-base_url=/"
  --data-urlencode "settings-radarr-ssl=false"
  --data-urlencode "settings-radarr-apikey=${RADARR_API_KEY}"
  # Turn the integrations on (Bazarr keeps these as general.* toggles).
  --data-urlencode "settings-general-use_sonarr=true"
  --data-urlencode "settings-general-use_radarr=true"
  # Language profile handling is separate from the settings map.
  --data-urlencode "languages-enabled=${BAZARR_LANGUAGE}"
  --data-urlencode "languages-profiles=${profile_json}"
)

for provider in $BAZARR_PROVIDERS; do
  settings_args+=(--data-urlencode "settings-general-enabled_providers=${provider}")
done

if [[ -n "${BAZARR_OSCOM_USERNAME:-}" && -n "${BAZARR_OSCOM_PASSWORD:-}" ]]; then
  settings_args+=(
    --data-urlencode "settings-opensubtitlescom-username=${BAZARR_OSCOM_USERNAME}"
    --data-urlencode "settings-opensubtitlescom-password=${BAZARR_OSCOM_PASSWORD}"
  )
  BAZARR_PROVIDERS="${BAZARR_PROVIDERS} opensubtitlescom"
fi

settings_code="$(bazarr curl -sS -o /dev/null -w '%{http_code}' -X POST \
  -H "X-API-KEY: ${BAZARR_API_KEY}" "${settings_args[@]}" \
  "${BAZARR_URL}/api/system/settings")"
if [[ "$settings_code" != "204" ]]; then
  echo "error: Bazarr settings update returned HTTP ${settings_code}" >&2
  exit 1
fi

# Read it back, then wait for Bazarr to report the Sonarr/Radarr versions,
# which only happens once the connections actually work.
bazarr_settings="$(bazarr_get system/settings)"
for key in use_sonarr use_radarr; do
  if ! printf '%s' "$bazarr_settings" | grep -Eq "\"${key}\": ?true"; then
    echo "error: Bazarr did not record general.${key}=true" >&2
    exit 1
  fi
done

sonarr_version=""; radarr_version=""
for _ in $(seq 1 30); do
  status_json="$(bazarr_get system/status)"
  sonarr_version="$(printf '%s' "$status_json" | sed -n 's/.*"sonarr_version": *"\([^"]*\)".*/\1/p')"
  radarr_version="$(printf '%s' "$status_json" | sed -n 's/.*"radarr_version": *"\([^"]*\)".*/\1/p')"
  [[ -n "$sonarr_version" && -n "$radarr_version" ]] && break
  sleep 2
done

echo "Bazarr configured: languages=${BAZARR_LANGUAGE}, providers=${BAZARR_PROVIDERS}"
if [[ -n "$sonarr_version" && -n "$radarr_version" ]]; then
  echo "  connected: Sonarr ${sonarr_version}, Radarr ${radarr_version}"
else
  echo "  warning: Bazarr has not reported the Sonarr/Radarr versions yet." >&2
  echo "  Check System > Status in the Bazarr UI." >&2
fi
# <<< bazarr-bootstrap <<<

echo "Arr bootstrap complete. Watch Configarr:"
echo "  kubectl logs -n ${NAMESPACE} job/configarr-manual -f"
