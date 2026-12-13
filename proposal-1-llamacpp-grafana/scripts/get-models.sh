#!/usr/bin/env bash
# Download models listed in models.conf (GGUF for llama.cpp and/or the Ollama tag).
#
#   scripts/get-models.sh all                    # every model in models.conf, both engines
#   scripts/get-models.sh qwen3.5-9b --gguf      # one model, only the GGUF
#   scripts/get-models.sh qwen3.5-4b --ollama    # only the Ollama tag (needs: docker compose --profile chat up -d ollama)
#   scripts/get-models.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf   # any HF GGUF, no models.conf entry
#
# GGUFs go to data/models/<file> (resumable: run again after an interruption).
# Set HF_TOKEN in .env for gated repos.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

target="${1:-}"; what="${2:-both}"
[ -n "$target" ] || { echo "usage: $0 <name>|all|<user/repo/file.gguf> [--gguf|--ollama]" >&2; exit 2; }
HF_TOKEN="${HF_TOKEN:-$( (grep -E '^HF_TOKEN=' .env 2>/dev/null || true) | cut -d= -f2-)}"

get_gguf() {
    mkdir -p data/models
    if [ -f "data/models/$MODEL_FILE" ]; then echo "[ok] data/models/$MODEL_FILE already there"; return; fi
    if [ -z "$MODEL_URL" ]; then
        echo "[!!] $MODEL_NAME: data/models/$MODEL_FILE is missing and models.conf gives no Hugging Face path" >&2
        return 1
    fi
    echo "== $MODEL_URL"
    local auth=()
    [ -n "$HF_TOKEN" ] && auth=(-H "Authorization: Bearer $HF_TOKEN")
    curl -fL --retry 3 -C - "${auth[@]}" -o "data/models/$MODEL_FILE.part" "$MODEL_URL"
    mv "data/models/$MODEL_FILE.part" "data/models/$MODEL_FILE"
    echo "[ok] data/models/$MODEL_FILE ($(du -h "data/models/$MODEL_FILE" | cut -f1))"
}

get_ollama() {
    [ -n "$MODEL_OLLAMA" ] || { echo "[skip] $MODEL_NAME: no Ollama tag in models.conf"; return; }
    if ! docker ps --format '{{.Names}}' | grep -qx p1-ollama; then
        echo "[skip] $MODEL_OLLAMA: p1-ollama is not running (docker compose --profile chat up -d ollama)" >&2
        return
    fi
    echo "== ollama pull $MODEL_OLLAMA"
    docker exec p1-ollama ollama pull "$MODEL_OLLAMA"
}

if [ "$target" = all ]; then mapfile -t targets < <(model_names); else targets=("$target"); fi
for t in "${targets[@]}"; do
    model_lookup "$t"
    if [ "$what" != "--ollama" ]; then get_gguf; fi
    if [ "$what" != "--gguf" ]; then get_ollama; fi
done
echo "Done. llama.cpp: scripts/switch-model.sh <name>   Ollama: docker exec p1-ollama ollama list"
