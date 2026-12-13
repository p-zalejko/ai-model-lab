#!/usr/bin/env bash
# Run llama-bench on a model and push the result to Grafana.
#
#   scripts/bench.sh qwen3.5-4b                     # pp512 + tg128, 3 repetitions, ngl from models.conf
#   scripts/bench.sh qwen3.5-9b -ngl 12,16,20,24    # compare GPU layer counts (llama-bench takes lists)
#   scripts/bench.sh qwen3.5-4b -p 2048 -n 256 -ctk q8_0 -ctv q8_0
#   scripts/bench.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf
#
# The llama.cpp server is stopped first (llama-bench needs the GPU to itself) and not restarted;
# start it again with scripts/switch-model.sh.
# Output: results/bench/<time>_<name>.json (+ .md), pushed as lab_bench_tokens_per_second.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
ROOT="$(cd .. && pwd)"

target="${1:-}"; shift || true
[ -n "$target" ] || { echo "usage: $0 <name>|<user/repo/file.gguf> [llama-bench args]"; echo "models: $(model_names | tr '\n' ' ')"; exit 2; } >&2
model_lookup "$target"
[ -f "data/models/$MODEL_FILE" ] || scripts/get-models.sh "$target" --gguf

extra=("$@")
printf '%s\n' "${extra[@]}" | grep -qx -- '-ngl' || extra+=(-ngl "$MODEL_NGL")

if docker ps --format '{{.Names}}' | grep -qx p1-llamacpp; then
    echo "Stopping p1-llamacpp (it holds the GPU)"; docker compose --profile bench stop llamacpp
fi
docker ps --format '{{.Names}}' | grep -iE 'ollama|strata|llamacpp' \
    && echo "WARNING: the containers above may hold VRAM; results will be lower" >&2 || true

out="$ROOT/results/bench"; mkdir -p "$out"
json="$out/$(date +%Y-%m-%d_%H%M%S)_${MODEL_NAME}.json"

echo "== llama-bench $MODEL_FILE ${extra[*]}"
docker compose --profile bench run --rm --no-deps -T --entrypoint /app/llama-bench llamacpp \
    -m "/models/$MODEL_FILE" -fa 1 -r 3 -o json "${extra[@]}" > "$json"

python3 "$ROOT/tools/lab.py" push-bench "$json" --model "$MODEL_NAME" | tee "${json%.json}.md"
echo "Saved $json"
