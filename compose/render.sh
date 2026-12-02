#!/usr/bin/env bash
# Generates compose/generated/ from the Helm templates, so Kong's routes, Prometheus' targets and
# Grafana's dashboard have ONE source of truth (the chart) and the Compose setup cannot drift from
# the Kubernetes one. Needs `helm`, or just Docker (it falls back to the alpine/helm image).
set -euo pipefail
cd "$(dirname "$0")/.."   # orchestration repo root

if [ -f compose/.env ]; then set -a; . compose/.env; set +a; fi
RATE_LIMIT="${RATE_LIMIT_PER_MINUTE:-600}"

OUT=compose/generated
rm -rf "$OUT"
mkdir -p "$OUT/grafana/provisioning/datasources" "$OUT/grafana/provisioning/dashboards" "$OUT/grafana/dashboards"

# A throwaway chart with only this repo's own templates: `helm template` on the real umbrella
# chart would also demand every service repo checked out as a sibling, which Compose does not need
# (it pulls the published images).
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp -r templates files values.yaml "$WORK"/
printf 'apiVersion: v2\nname: compose-render\nversion: 0.0.0\n' > "$WORK/Chart.yaml"

# The public key travels in a values file (a PEM has newlines, which --set cannot carry). .env stores it \n-escaped.
{
  printf 'compose:\n  render: true\njwt:\n  publicKeyPem: |\n'
  printf '%b' "${JWT_PUBLIC_KEY_PEM:-}" | sed 's/^/    /'
} > "$WORK/render-values.yaml"

helm_template() {
  local flags=(--set "kong.rateLimitPerMinute=$RATE_LIMIT" --show-only "$1")
  if command -v helm >/dev/null 2>&1; then
    helm template fiap-games "$WORK" -f "$WORK/render-values.yaml" "${flags[@]}"
  else
    docker run --rm -v "$WORK":/chart alpine/helm:latest template fiap-games /chart -f /chart/render-values.yaml "${flags[@]}"
  fi
}

# Prints the body of a `  <key>: |` block from rendered YAML (2-space key, 4-space body).
extract() {
  awk -v key="  $2: |" '
    $0 == key { on = 1; next }
    on && /^---/ { on = 0 }
    on && /^  [^ ]/ { on = 0 }
    on { sub(/^    /, ""); print }
  ' <<< "$1"
}

KONG_YAML="$(helm_template templates/kong/secret.yaml)"
extract "$KONG_YAML" kong.yml > "$OUT/kong.yml"

PROM_YAML="$(helm_template templates/monitoring/prometheus-config.yaml)"
extract "$PROM_YAML" prometheus.yml > "$OUT/prometheus.yml"

GRAFANA_YAML="$(helm_template templates/monitoring/grafana.yaml)"
extract "$GRAFANA_YAML" datasource.yaml > "$OUT/grafana/provisioning/datasources/datasource.yaml"
extract "$GRAFANA_YAML" dashboards.yaml > "$OUT/grafana/provisioning/dashboards/dashboards.yaml"
cp files/dashboards/fiap-games-http.json "$OUT/grafana/dashboards/fiap-games-http.json"

for f in kong.yml prometheus.yml grafana/provisioning/datasources/datasource.yaml grafana/provisioning/dashboards/dashboards.yaml; do
  [ -s "$OUT/$f" ] || { echo "render failed: $OUT/$f is empty" >&2; exit 1; }
done
echo "Rendered compose/generated/ from the Helm templates (Kong, Prometheus, Grafana)."
