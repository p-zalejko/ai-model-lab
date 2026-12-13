# Shared helpers for the Proposal 1 scripts. Source it after cd-ing to the proposal folder.
# shellcheck shell=bash

MODELS_CONF="${MODELS_CONF:-models.conf}"

# All model names in models.conf, one per line
model_names() {
    awk '!/^[[:space:]]*(#|$)/ {print $1}' "$MODELS_CONF"
}

# model_lookup <name | user/repo/file.gguf>
# Sets MODEL_NAME, MODEL_FILE (file in data/models), MODEL_URL (empty for local files),
# MODEL_NGL, MODEL_OLLAMA ("" if none). A Hugging Face path not in models.conf also works:
# its name is the file name without .gguf, lower-cased, and ngl defaults to 99.
model_lookup() {
    local arg="$1" line gguf
    line="$(awk -v n="$arg" '!/^[[:space:]]*(#|$)/ && $1 == n' "$MODELS_CONF" | head -1)"
    if [ -n "$line" ]; then
        read -r MODEL_NAME gguf MODEL_NGL MODEL_OLLAMA <<<"$line"
    elif [[ "$arg" == */*/*.gguf || "$arg" == *.gguf ]]; then
        gguf="$arg"; MODEL_NGL=99; MODEL_OLLAMA="-"
        MODEL_NAME="$(basename "$arg" .gguf | tr '[:upper:]' '[:lower:]')"
    else
        echo "Unknown model '$arg'. Known: $(model_names | tr '\n' ' ')" >&2
        echo "Add a line to $MODELS_CONF, or pass a Hugging Face path: <user>/<repo>/<file.gguf>" >&2
        return 1
    fi
    MODEL_FILE="$(basename "$gguf")"
    MODEL_URL=""
    if [[ "$gguf" == */*/* ]]; then
        local repo="${gguf%/*}"          # user/repo (file may not contain '/')
        MODEL_URL="https://huggingface.co/${repo}/resolve/main/${MODEL_FILE}"
    fi
    [ "${MODEL_NGL:--}" = "-" ] && MODEL_NGL=99
    [ "${MODEL_OLLAMA:--}" = "-" ] && MODEL_OLLAMA=""
    return 0
}
