#!/usr/bin/env bash
#
# Fill Secret homepage/homepage-widgets with the keys the Homepage widgets
# use, copied from other Secrets and apps. Run after arr-bootstrap.sh and
# seerr-bootstrap.sh. Safe to re-run: keys it cannot find keep their current
# value. Values only travel through pipes and variables, never arguments.
#
#   ./scripts/homepage-bootstrap.sh
#
# It asks once for an Immich API key with the server.statistics permission
# (Immich: Account Settings > API Keys) and for the NAS web UI URL; press
# Enter to skip either.
set -euo pipefail

NAMESPACE="${NAMESPACE:-homepage}"
MEDIA_NAMESPACE="${MEDIA_NAMESPACE:-media}"
QBIT_PORT="${QBIT_PORT:-8080}"

for secret in arr-api-keys arr-qbit-credentials jellyfin-api-key; do
  kubectl get secret -n "$MEDIA_NAMESPACE" "$secret" >/dev/null || {
    echo "error: ${MEDIA_NAMESPACE}/${secret} is missing; run arr-bootstrap.sh and seerr-bootstrap.sh first" >&2
    exit 1
  }
done

# Seerr's pod has node, so it doubles as an in-cluster HTTP client. Reads a
# JSON request from stdin and prints the requested key.
# shellcheck disable=SC2016 # ${...} below is JavaScript, not shell.
http_client() {
  kubectl exec -i -n "$MEDIA_NAMESPACE" deploy/arr-seerr -- node -e '
    let input = "";
    process.stdin.on("data", (d) => (input += d)).on("end", async () => {
      const req = JSON.parse(input);
      if (req.kind === "jellyfin") {
        const base = "http://jellyfin.jellyfin.svc.cluster.local:8096";
        const headers = { Authorization: `MediaBrowser Token="${req.admin}"` };
        const find = async () =>
          (await (await fetch(`${base}/Auth/Keys`, { headers })).json()).Items.find((i) => i.AppName === "homepage");
        if (!(await find())) await fetch(`${base}/Auth/Keys?app=homepage`, { method: "POST", headers });
        const key = await find();
        if (key) process.stdout.write(key.AccessToken);
      } else if (req.kind === "argocd") {
        const base = "http://argo-cd-argocd-server.argocd.svc.cluster.local";
        const json = { "Content-Type": "application/json" };
        const session = await fetch(`${base}/api/v1/session`, {
          method: "POST", headers: json, body: JSON.stringify({ username: "admin", password: req.password }),
        });
        if (!session.ok) return;
        const auth = { ...json, Authorization: `Bearer ${(await session.json()).token}` };
        const res = await fetch(`${base}/api/v1/account/homepage/token`, {
          method: "POST", headers: auth, body: JSON.stringify({ id: "homepage" }),
        });
        if (res.ok) process.stdout.write((await res.json()).token);
      }
    });'
}

secret_json() { kubectl get secret -n "$1" "$2" -o json 2>/dev/null || echo '{}'; }

jellyfin_key() {
  secret_json "$MEDIA_NAMESPACE" jellyfin-api-key |
    jq -c '{kind: "jellyfin", admin: (.data.JELLYFIN_API_KEY | @base64d)}' | http_client
}

seerr_key() {
  kubectl exec -n "$MEDIA_NAMESPACE" deploy/arr-seerr -- \
    node -e 'process.stdout.write(require("/app/config/settings.json").main.apiKey)'
}

# Paperless counts only documents the user can see, so use the token of the
# user who owns the most documents. The shell prints notices on stdout too,
# so keep only the token line.
paperless_token() {
  kubectl exec -n paperless-ngx deploy/paperless-ngx -- python3 /usr/src/paperless/src/manage.py shell -c '
from django.contrib.auth.models import User
from rest_framework.authtoken.models import Token
from documents.models import Document
user = max(User.objects.all(), key=lambda u: Document.objects.filter(owner=u).count())
print(Token.objects.get_or_create(user=user)[0].key)' 2>/dev/null |
    grep -xE '[0-9a-f]{40}' | tr -d '\n' || true
}

# Needs the read-only "homepage" account from charts/argocd and the initial
# admin password. Otherwise generate a token in Argo CD (Settings > Accounts >
# homepage) and pass it as ARGOCD_TOKEN.
argocd_token() {
  secret_json argocd argocd-initial-admin-secret |
    jq -c 'select(.data.password) | {kind: "argocd", password: (.data.password | @base64d)}' | http_client
}

SEERR_KEY="$(seerr_key)"
JELLYFIN_KEY="$(jellyfin_key)"
if [[ -z "$SEERR_KEY" || -z "$JELLYFIN_KEY" ]]; then
  echo "error: could not read the Seerr or Jellyfin key" >&2
  exit 1
fi
PAPERLESS_TOKEN="$(paperless_token)"
EXISTING="$(secret_json "$NAMESPACE" homepage-widgets | jq -c '.data // {} | map_values(@base64d)')"
if [[ -z "${ARGOCD_TOKEN:-}" ]]; then
  ARGOCD_TOKEN="$(jq -r '.HOMEPAGE_VAR_ARGOCD_TOKEN // empty' <<<"$EXISTING")"
  [[ -n "$ARGOCD_TOKEN" ]] || ARGOCD_TOKEN="$(argocd_token || true)"
fi
IMMICH_API_KEY="${IMMICH_API_KEY:-}"
if [[ -z "$IMMICH_API_KEY" && -t 0 ]] && ! jq -e '.HOMEPAGE_VAR_IMMICH_KEY' <<<"$EXISTING" >/dev/null; then
  read -rsp "Immich API key (Enter to skip): " IMMICH_API_KEY
  echo
fi
# The storage card links to the NAS web UI on the LAN, e.g. https://<ip>:<port>.
NAS_URL="${NAS_URL:-}"
if [[ -z "$NAS_URL" && -t 0 ]] && ! jq -e '.HOMEPAGE_VAR_NAS_URL' <<<"$EXISTING" >/dev/null; then
  read -rp "NAS web UI URL (Enter to skip): " NAS_URL
fi
# The Labforge card links to its Tailscale host, which the operator writes
# to the Ingress status. Empty until the Ingress has a tailnet name.
LABFORGE_HOST="$(kubectl get ingress -n labforge labforge-labforge \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
LABFORGE_URL="${LABFORGE_HOST:+https://${LABFORGE_HOST}}"

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# Build the new values, merge them over the existing ones (empty values do not
# overwrite), and apply the Secret. A newline in any value would break
# Homepage's YAML, so trailing newlines are stripped.
{
  secret_json "$MEDIA_NAMESPACE" arr-api-keys | jq -c '.data | {
    HOMEPAGE_VAR_SONARR_KEY: (.SONARR_API_KEY | @base64d),
    HOMEPAGE_VAR_RADARR_KEY: (.RADARR_API_KEY | @base64d),
    HOMEPAGE_VAR_PROWLARR_KEY: (.PROWLARR_API_KEY | @base64d),
    HOMEPAGE_VAR_BAZARR_KEY: ((.BAZARR_API_KEY // "") | @base64d),
    HOMEPAGE_VAR_CLEANUPARR_KEY: ((.CLEANUPARR_API_KEY // "") | @base64d)}'
  secret_json "$MEDIA_NAMESPACE" arr-qbit-credentials | jq -c --arg port "$QBIT_PORT" '.data | {
    HOMEPAGE_VAR_QBIT_URL: "http://\(.QBIT_HOST | @base64d):\($port)",
    HOMEPAGE_VAR_QBIT_USERNAME: (.QBIT_USERNAME | @base64d),
    HOMEPAGE_VAR_QBIT_PASSWORD: (.QBIT_PASSWORD | @base64d)}'
  secret_json monitoring grafana-admin-credentials | jq -c '.data // {} | {
    HOMEPAGE_VAR_GRAFANA_USERNAME: ((.["admin-user"] // "") | @base64d),
    HOMEPAGE_VAR_GRAFANA_PASSWORD: ((.["admin-password"] // "") | @base64d)}'
  SEERR_KEY="$SEERR_KEY" JELLYFIN_KEY="$JELLYFIN_KEY" PAPERLESS_TOKEN="$PAPERLESS_TOKEN" \
    ARGOCD_TOKEN="$ARGOCD_TOKEN" IMMICH_API_KEY="$IMMICH_API_KEY" NAS_URL="$NAS_URL" \
    LABFORGE_URL="$LABFORGE_URL" jq -cn '{HOMEPAGE_VAR_SEERR_KEY: env.SEERR_KEY, HOMEPAGE_VAR_JELLYFIN_KEY: env.JELLYFIN_KEY,
    HOMEPAGE_VAR_PAPERLESS_TOKEN: (env.PAPERLESS_TOKEN // ""),
    HOMEPAGE_VAR_ARGOCD_TOKEN: (env.ARGOCD_TOKEN // ""),
    HOMEPAGE_VAR_IMMICH_KEY: (env.IMMICH_API_KEY // ""),
    HOMEPAGE_VAR_NAS_URL: (env.NAS_URL // ""),
    HOMEPAGE_VAR_LABFORGE_URL: (env.LABFORGE_URL // "")}'
} | jq -cs --argjson existing "$EXISTING" --arg ns "$NAMESPACE" '
    (add | with_entries(select(.value != ""))) as $new
    | {apiVersion: "v1", kind: "Secret", type: "Opaque",
       metadata: {name: "homepage-widgets", namespace: $ns},
       stringData: ($existing + $new | map_values(sub("\n+$"; "")))}' |
  kubectl apply -f - >/dev/null

kubectl get secret -n "$NAMESPACE" homepage-widgets -o json | jq -r '
  "Homepage widget keys in \(.metadata.namespace)/homepage-widgets: \(.data | keys | map(sub("HOMEPAGE_VAR_"; "")) | join(", "))"'
for key in IMMICH_KEY ARGOCD_TOKEN PAPERLESS_TOKEN GRAFANA_PASSWORD NAS_URL LABFORGE_URL; do
  kubectl get secret -n "$NAMESPACE" homepage-widgets -o json |
    jq -e --arg k "HOMEPAGE_VAR_${key}" '.data[$k]' >/dev/null || {
    if [[ "$key" == LABFORGE_URL ]]; then
      echo "  not set yet: ${key} (the Labforge card link is broken)"
    else
      echo "  not set yet: ${key} (that widget shows an error)"
    fi
  }
done

# Environment variables are read at start, so restart Homepage if it runs.
kubectl delete pod -n "$NAMESPACE" -l app.kubernetes.io/name=homepage --ignore-not-found >/dev/null
