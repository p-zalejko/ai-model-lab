#!/usr/bin/env bash
# Download PolyStrata's own Grafana dashboard ("Strata (and vLLM)") for the "metrics" profile
# and point it at the provisioned Prometheus datasource (uid "prometheus").
#   scripts/fetch-dashboard.sh            # uses POLYSTRATA_REF from .env, falls back to main
set -euo pipefail
cd "$(dirname "$0")/.."
ref="$( (grep -E '^POLYSTRATA_REF=' .env 2>/dev/null || true) | cut -d= -f2-)"; ref="${ref:-v0.2.20-poly.12}"
out=grafana/dashboards/grafana-strata.json
base=https://raw.githubusercontent.com/simplexai-labs/PolyStrata

for r in "$ref" main; do
    if curl -fsSL "$base/$r/docs/monitoring/grafana-strata.json" -o "$out.tmp"; then
        echo "Downloaded docs/monitoring/grafana-strata.json from $r"; break
    fi
    echo "Not found at $r" >&2
done
[ -s "$out.tmp" ] || { echo "Download failed" >&2; rm -f "$out.tmp"; exit 1; }

# Dashboards exported for import use ${DS_PROMETHEUS}; file provisioning does not resolve it.
python3 - "$out.tmp" "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.pop("__inputs", None); d.pop("__requires", None); d.pop("id", None)
s = json.dumps(d).replace("${DS_PROMETHEUS}", "prometheus")
json.dump(json.loads(s), open(sys.argv[2], "w"), indent=2)
print("Wrote", sys.argv[2])
PY
rm -f "$out.tmp"
echo "Grafana picks it up within a minute: http://localhost:3021 -> Dashboards -> PolyStrata"
