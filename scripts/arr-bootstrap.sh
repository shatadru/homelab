#!/usr/bin/env bash
#
# One-time bootstrap for the Arr stack.
#
# The Servarr apps generate their own API keys on first start. This script
# reads those keys from the running pods, creates the Kubernetes Secret that
# Configarr consumes, and creates the qBittorrent categories used by Sonarr
# and Radarr.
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

# Create the qBittorrent categories so imports land in the right directories.
cookie="$(mktemp)"
trap 'rm -f "$cookie"' EXIT
curl -fsS -c "$cookie" \
  --data-urlencode "username=${QBIT_USERNAME}" \
  --data-urlencode "password=${QBIT_PASSWORD}" \
  "${QBIT_URL}/api/v2/auth/login" >/dev/null

for category in tv movies; do
  curl -fsS -b "$cookie" \
    --data-urlencode "category=${category}" \
    --data-urlencode "savePath=/data/torrents/${category}" \
    "${QBIT_URL}/api/v2/torrents/createCategory" >/dev/null || true
done

kubectl delete job -n "$NAMESPACE" configarr-manual --ignore-not-found >/dev/null
kubectl create job -n "$NAMESPACE" --from=cronjob/configarr configarr-manual

echo "Arr bootstrap complete. Watch Configarr:"
echo "  kubectl logs -n ${NAMESPACE} job/configarr-manual -f"
