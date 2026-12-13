#!/usr/bin/env bash
# Point llama.cpp at another model and (re)start it.
#
#   scripts/switch-model.sh qwen3.5-4b               # a name from models.conf
#   scripts/switch-model.sh qwen3.5-9b --ngl 24      # other GPU layer count for this start
#   scripts/switch-model.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf   # any HF GGUF (downloads it)
#   scripts/switch-model.sh qwen3.5-4b --no-start    # only update .env and the Prometheus label
#
# Downloads the GGUF if missing, writes LLAMA_MODEL_FILE/LLAMA_ALIAS/LLAMA_NGL to .env and the
# "model" label to prometheus/targets/llamacpp.yml, then recreates the llamacpp container.
# The model name for tools/lab.py is printed at the end (= the name, or the file name for HF paths).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

target="${1:-}"; shift || true
ngl=""; start=true
while [ $# -gt 0 ]; do
    case "$1" in
        --ngl) ngl="$2"; shift 2 ;;
        --no-start) start=false; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
[ -n "$target" ] || { echo "usage: $0 <name>|<user/repo/file.gguf> [--ngl N] [--no-start]"; echo "models: $(model_names | tr '\n' ' ')"; exit 2; } >&2
model_lookup "$target"
ngl="${ngl:-$MODEL_NGL}"

[ -f "data/models/$MODEL_FILE" ] || scripts/get-models.sh "$target" --gguf

[ -f .env ] || { cp .env.example .env; echo "Created .env from .env.example"; }
env_set() {
    if grep -qE "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}
env_set LLAMA_MODEL_FILE "$MODEL_FILE"
env_set LLAMA_ALIAS "$MODEL_NAME"
env_set LLAMA_NGL "$ngl"
cat > prometheus/targets/llamacpp.yml <<YML
# Written by scripts/switch-model.sh. Edit by hand only if you start llama.cpp yourself.
- targets: ["llamacpp:8080"]
  labels:
    model: $MODEL_NAME
    ngl: "$ngl"
YML
echo "llama.cpp -> data/models/$MODEL_FILE  name=$MODEL_NAME  ngl=$ngl"

if $start; then
    docker compose --profile bench up -d --force-recreate llamacpp
    echo "Waiting for the model to load (Ctrl+C is safe; it keeps loading)..."
    for _ in $(seq 1 120); do
        if curl -fs http://127.0.0.1:8090/health >/dev/null 2>&1; then
            echo "Ready: http://127.0.0.1:8090"
            echo "Run:   tools/lab.py run -e llamacpp -m $MODEL_NAME -t all"; exit 0
        fi
        sleep 2
    done
    echo "Not ready after 4 min; check: docker logs --tail 50 p1-llamacpp" >&2; exit 1
fi
