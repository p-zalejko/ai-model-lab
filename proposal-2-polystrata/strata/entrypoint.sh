#!/usr/bin/env bash
# 1. Runs PolyStrata's setup non-interactively (downloads the model into /data on first run)
# 2. Points the run config at the sm_75 engine and applies ENGINE_ARGS
# 3. Starts the OpenAI-compatible server on 0.0.0.0:$PORT
set -euo pipefail
cd /opt/PolyStrata

FAMILY="${FAMILY:-qwen4}"
MODEL="${MODEL:-UD-IQ2_XS}"
CONTEXT="${CONTEXT:-32768}"
PORT="${PORT:-8080}"
ENGINE_ARGS="${ENGINE_ARGS:---kv q8_0 --ram-experts-mib -1 --conversation-cache-mib 0 --tail-skip 4 --defer-rank 4 --threads 6}"

if [ -z "${API_KEY:-}" ]; then
    echo "API_KEY is not set (set STRATA_API_KEY in .env)" >&2
    exit 1
fi

echo "== GPU"
nvidia-smi --query-gpu=name,memory.total,driver_version,compute_cap --format=csv || echo "nvidia-smi failed: is the GPU passed to the container?"

echo "== Setup: family=$FAMILY model=$MODEL context=$CONTEXT"
# shellcheck disable=SC2086
./setup.sh --family "$FAMILY" --model "$MODEL" --data-dir /data \
    --context "$CONTEXT" --host 0.0.0.0 --port "$PORT" --api-key "$API_KEY" \
    --yes --no-start ${SETUP_EXTRA_ARGS:-}

config="$(ls -t terminal/strata-*.json 2>/dev/null | head -1 || true)"
if [ -z "$config" ]; then
    echo "Setup did not write terminal/strata-*.json; cannot start" >&2
    exit 1
fi

echo "== Run config: $config"
# shellcheck disable=SC2086
python3 /usr/local/bin/set-engine-args.py "$config" \
    --exe /opt/strata-poly-sm75/strata-poly \
    --max-context "$CONTEXT" $ENGINE_ARGS

cd terminal
py=.venv/bin/python
[ -x python/bin/python3 ] && py=python/bin/python3
echo "== Starting server on 0.0.0.0:$PORT"
# Same call as setup's run-<model>.sh: --engine defaults to "mock" (a scripted test engine)
# and --port defaults to 8095, so both must be given.
exec "$py" serve/server.py --engine strata --config "$(basename "$config")" \
    --host 0.0.0.0 --port "$PORT"
