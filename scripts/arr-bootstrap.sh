#!/usr/bin/env bash
#
# One-time bootstrap for the arr stack; see docs/media-stack.md. Safe to
# re-run. Prompts for the qBittorrent password if QBIT_PASSWORD is unset.
#
#   QBIT_HOST=<host> QBIT_USERNAME=<user> ./scripts/arr-bootstrap.sh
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

# Secrets go through stdin (printf is a builtin), never on a command line.
put_secret() {
  kubectl create secret generic "$1" -n "$NAMESPACE" --from-env-file=/dev/stdin \
    --dry-run=client -o yaml | kubectl apply -f -
}

printf '%s\n' "QBIT_HOST=${QBIT_HOST}" "QBIT_USERNAME=${QBIT_USERNAME}" \
  "QBIT_PASSWORD=${QBIT_PASSWORD}" | put_secret arr-qbit-credentials

cookie="$(mktemp)"
trap 'rm -f "$cookie"' EXIT
# qBittorrent 5.x answers bad credentials with 401, so -f stops here.
curl -fsS -c "$cookie" \
  --data-urlencode "username=${QBIT_USERNAME}" \
  --data-urlencode "password=${QBIT_PASSWORD}" \
  "${QBIT_URL}/api/v2/auth/login" >/dev/null

# Sonarr and Radarr send only a category; Automatic mode applies its path.
curl -fsS -b "$cookie" \
  --data-urlencode 'json={"save_path":"/data/torrents","temp_path_enabled":true,"temp_path":"/data/torrents/incomplete","auto_tmm_enabled":true,"upnp":false}' \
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

# >>> bazarr-bootstrap >>>
# Configarr cannot manage Bazarr, so use its settings API, which takes
# dash-separated form keys. BAZARR_RUNNER lets tests target a container.
BAZARR_RUNNER="${BAZARR_RUNNER:-kubectl exec -n ${NAMESPACE} deploy/arr-bazarr --}"
BAZARR_URL="${BAZARR_URL:-http://localhost:6767}"
BAZARR_LANGUAGE="${BAZARR_LANGUAGE:-en}"
BAZARR_PROFILE_NAME="${BAZARR_PROFILE_NAME:-English}"
# No-account providers; BAZARR_OSCOM_USERNAME/PASSWORD add opensubtitlescom.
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

# profileId 1 is the first free id, so re-runs update the same profile.
profile_json="$(printf '[{"profileId":1,"name":"%s","cutoff":null,"items":[{"id":1,"language":"%s","hi":"False","forced":"False","audio_exclude":"False","audio_only_include":"False"}],"mustContain":[],"mustNotContain":[],"originalFormat":null,"tag":null}]' \
  "$BAZARR_PROFILE_NAME" "$BAZARR_LANGUAGE")"

settings_args=(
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
  --data-urlencode "settings-general-use_sonarr=true"
  --data-urlencode "settings-general-use_radarr=true"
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

# Bazarr reports the Sonarr/Radarr versions only once it can reach them.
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

# Cleanuparr has an API key only after its login is created in the UI.
CLEANUPARR_API_KEY="$(kubectl exec -n "$NAMESPACE" deploy/arr-cleanuparr -- python3 -I -c '
import sqlite3
con = sqlite3.connect("file:/config/users.db?mode=ro", uri=True)
row = con.execute("select api_key from users limit 1").fetchone()
print(row[0] if row and row[0] else "", end="")
' 2>/dev/null || true)"
if [[ -z "$CLEANUPARR_API_KEY" ]]; then
  echo "  warning: no Cleanuparr login yet; create it, then re-run this script." >&2
fi

printf '%s\n' "SONARR_API_KEY=${SONARR_API_KEY}" "RADARR_API_KEY=${RADARR_API_KEY}" \
  "PROWLARR_API_KEY=${PROWLARR_API_KEY}" "BAZARR_API_KEY=${BAZARR_API_KEY}" \
  "CLEANUPARR_API_KEY=${CLEANUPARR_API_KEY}" | put_secret arr-api-keys

# Unpackerr's /metrics key (sent by Prometheus) and its UI login, which
# is not exposed. Kept across re-runs; recreated if either key is
# missing. Only "not found" counts as missing: other errors stop here.
both_keys='{{with .data}}{{if and (index . "key") (index . "ui-password")}}'
both_keys+='complete{{end}}{{end}}'
unpackerr_secret="$(kubectl get secret -n "$NAMESPACE" unpackerr-metrics \
  --ignore-not-found -o go-template="$both_keys")"
if [[ "$unpackerr_secret" != complete ]]; then
  metrics_key="$(od -An -N40 -tx1 /dev/urandom | tr -d ' \n')"
  # 48 hex characters (24 random bytes).
  ui_pass="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  [[ ${#metrics_key} -eq 80 && ${#ui_pass} -eq 48 ]] || {
    echo "error: could not generate the Unpackerr keys" >&2
    exit 1
  }
  printf '%s\n' "key=${metrics_key}" "ui-password=admin:${ui_pass}" |
    put_secret unpackerr-metrics
  unset metrics_key ui_pass
  # Unpackerr reads the keys only at start.
  if [[ -n "$(kubectl get deploy -n "$NAMESPACE" arr-unpackerr \
    --ignore-not-found -o name)" ]]; then
    kubectl rollout restart -n "$NAMESPACE" deploy/arr-unpackerr
  fi
fi
unset unpackerr_secret both_keys

kubectl delete job -n "$NAMESPACE" configarr-manual --ignore-not-found >/dev/null
kubectl create job -n "$NAMESPACE" --from=cronjob/configarr configarr-manual

echo "Arr bootstrap complete. Watch Configarr:"
echo "  kubectl logs -n ${NAMESPACE} job/configarr-manual -f"
