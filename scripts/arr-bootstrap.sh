#!/usr/bin/env bash
#
# One-time bootstrap for the Arr stack.
#
# The Servarr apps generate their own API keys on first start. This script
# reads those keys from the running pods, creates the Kubernetes Secret that
# Configarr consumes, and sets qBittorrent's save paths, torrent management
# mode, and the categories used by Sonarr and Radarr.
#
# Run this after the Arr Argo application is Synced and the pods are Ready:
#
#   QBIT_USERNAME=admin QBIT_PASSWORD='...' ./scripts/arr-bootstrap.sh
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-media}"
QBIT_URL="${QBIT_URL:-http://100.120.81.20:8080}"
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
curl -fsS -b "$cookie" \
  --data-urlencode 'json={"save_path":"/data/torrents","temp_path_enabled":true,"temp_path":"/data/torrents/incomplete","auto_tmm_enabled":true}' \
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

echo "Arr bootstrap complete. Watch Configarr:"
echo "  kubectl logs -n ${NAMESPACE} job/configarr-manual -f"
