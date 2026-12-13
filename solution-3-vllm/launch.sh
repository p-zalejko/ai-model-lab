#!/usr/bin/env bash
# Launch Solution 3 (vLLM + Prometheus/Grafana), with checks first.
#
#   ./launch.sh                          # monitoring + vLLM with the model in .env
#   ./launch.sh qwen3-4b-awq             # a model from models.conf (written to .env)
#   ./launch.sh Qwen/Qwen3-0.6B          # any Hugging Face repo (safetensors), name = repo name lower-cased
#   ./launch.sh qwen3-0.6b --chat        # + Open WebUI (http://localhost:3030)
#   ./launch.sh qwen3-0.6b --trace       # + Langfuse and Phoenix (../tracing); --trace=phoenix for one
#   ./launch.sh status                   # containers, URLs, served model
#   ./launch.sh stop                     # stop all Solution 3 containers (downloads kept)
#   ./launch.sh logs                     # follow the vLLM log
#
# The first start of a model downloads it into data/hf-cache/ and takes minutes.
set -euo pipefail
cd "$(dirname "$0")"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*"; exit 1; }
running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }
env_get() { (grep -E "^$1=" .env 2>/dev/null || true) | tail -1 | cut -d= -f2- | sed 's/^"//; s/"$//'; }
env_set() {
    local v="$2"; [[ "$v" == *" "* ]] && v="\"$v\""
    if grep -qE "^$1=" .env; then
        local esc; esc="$(printf '%s' "$v" | sed 's/[&|\\]/\\&/g')"
        sed -i "s|^$1=.*|$1=$esc|" .env
    else
        echo "$1=$v" >> .env
    fi
}

show_status() {
    echo "== Solution 3"
    docker ps --filter name='^p3-' --format '  {{.Names}}\t{{.Status}}' | sort
    if running p3-vllm; then
        echo "  vLLM        http://localhost:8280/v1  model: $(env_get VLLM_ALIAS) ($(env_get VLLM_MODEL))"
        echo "              tools/lab.py run -e vllm -m $(env_get VLLM_ALIAS) -t all     (from the repo root)"
        echo "              solution-3-vllm/scripts/bench.sh                            (load test)"
    fi
    running p3-grafana    && echo "  Grafana     http://localhost:3031  (dashboard: vLLM Lab)"
    running p3-prometheus && echo "  Prometheus  http://localhost:9290/targets"
    running p3-open-webui && echo "  Open WebUI  http://localhost:3030"
    tracing_status
    return 0
}

# ------------------------------------------------------------------ tracing (../tracing, shared by all solutions)
trace=""
trace_arg() {   # --trace -> both tools, --trace=phoenix|langfuse -> one
    case "$1" in
        --trace) trace=all ;;
        --trace=langfuse|--trace=phoenix|--trace=all) trace="${1#--trace=}" ;;
        *) die "$1: use --trace, --trace=langfuse or --trace=phoenix" ;;
    esac
}
tracing_up() { docker ps --format '{{.Names}}' | grep -q '^tr-'; }
start_tracing() {
    [ -n "$trace" ] || return 0
    echo "== Tracing: ${trace/all/langfuse + phoenix}"
    ../tracing/launch.sh "$trace" --no-wait || warn "Tracing did not start (see above); going on without it"
    sync_tracing_env
    return 0
}
sync_tracing_env() {   # copy the tracing logins into this solution's .env, for reference only
    local src=../tracing/.env body
    [ -f "$src" ] && [ -f .env ] || return 0
    body="$(sed '/^# --- Tracing (copied/,/^# --- end of tracing/d' .env)"
    {
        printf '%s\n\n' "$body"
        echo "# --- Tracing (copied from ../tracing/.env by launch.sh; for reference, this solution does not use it; Phoenix has no login)"
        echo "LANGFUSE_URL=http://localhost:3050"
        grep -E '^LANGFUSE_USER_(EMAIL|PASSWORD)=' "$src"
        echo "PHOENIX_URL=http://localhost:6006"
        echo "# --- end of tracing"
    } > .env
    chmod 600 .env
    return 0
}
tracing_status() { if tracing_up; then sync_tracing_env; echo; ../tracing/launch.sh status; fi; return 0; }
tracing_stop_note() {
    if tracing_up; then warn "Tracing keeps running (shared by all solutions). Stop it with: tracing/launch.sh stop"; fi
    return 0
}


# ------------------------------------------------------------------ args
target=""; chat=false
while [ $# -gt 0 ]; do
    case "$1" in
        stop) docker compose --profile chat stop; green "Solution 3 stopped (models kept in data/hf-cache/)"; tracing_stop_note; exit 0 ;;
        status) [ -f .env ] || cp .env.example .env; show_status; exit 0 ;;
        logs) exec docker logs -f p3-vllm ;;
        --chat) chat=true ;;
        --trace|--trace=*) trace_arg "$1" ;;
        -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
        -*) die "unknown option $1 (see ./launch.sh --help)" ;;
        *) target="$1" ;;
    esac
    shift
done

echo "== Checks"
docker info >/dev/null 2>&1 || die "Docker is not running (or this user cannot use it)"
drv="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>&1)" \
    || die "nvidia-smi failed: $drv
       'Driver/library version mismatch' means: reboot (the NVIDIA driver was updated)."
green "NVIDIA driver $drv"
cdi_file=""
for f in /var/run/cdi/nvidia.yaml /etc/cdi/nvidia.yaml; do [ -f "$f" ] && cdi_file="$f" && break; done
[ -n "$cdi_file" ] || die "No CDI spec. Create it: sudo nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.yaml"
grep -q "libcuda.so.$drv" "$cdi_file" \
    || die "$cdi_file was made for another driver. Regenerate: sudo nvidia-ctk cdi generate --output=$cdi_file"
green "CDI spec $cdi_file matches the driver"

[ -f .env ] || { cp .env.example .env; warn "Created .env from .env.example"; }

# ------------------------------------------------------------------ model
if [ -n "$target" ]; then
    line="$(awk -v n="$target" '!/^[[:space:]]*(#|$)/ && $1 == n' models.conf | head -1)"
    if [ -n "$line" ]; then
        read -r alias repo margs <<<"$line"
    elif [[ "$target" == */* ]]; then
        repo="$target"; alias="$(basename "$target" | tr '[:upper:]' '[:lower:]')"; margs=""
    else
        die "Unknown model '$target'. Known: $(awk '!/^[[:space:]]*(#|$)/ {print $1}' models.conf | tr '\n' ' ')
       Add a line to models.conf, or pass a Hugging Face repo: <user>/<repo>"
    fi
    env_set VLLM_MODEL "$repo"
    env_set VLLM_ALIAS "$alias"
    env_set VLLM_MODEL_ARGS "${margs:-}"
fi
model="$(env_get VLLM_MODEL)"; alias="$(env_get VLLM_ALIAS)"; margs="$(env_get VLLM_MODEL_ARGS)"
green "Model: $alias = $model ${margs}"

# Ports: free, or already ours
check_port() {
    if ss -ltnH "( sport = :$1 )" 2>/dev/null | grep -q .; then
        running "$2" || die "Port $1 is taken by something else (needed by $2). See: ss -ltnp 'sport = :$1'"
    fi
}
check_port 8280 p3-vllm; check_port 3031 p3-grafana; check_port 9290 p3-prometheus
$chat && check_port 3030 p3-open-webui
green "Ports free"

# Other engines on the GPU: warn only, never stopped here
others="$(docker ps --format '{{.Names}}' | grep -iE 'ollama|strata|llama|vllm' | grep -vE '^p3-' || true)"
if [ -n "$others" ]; then
    warn "Other model containers are running and hold VRAM; vLLM will probably not fit next to them:"
    echo "$others" | sed 's/^/    /'
    warn "    Stop them first:  docker stop $(echo "$others" | tr '\n' ' ')"
fi

# vLLM refuses to start unless (gpu-memory-utilization x total VRAM) is free at start.
# p3-vllm itself is stopped/recreated below, so its own VRAM does not count.
util="$(env_get VLLM_GPU_MEM)"; util="${util:-0.80}"
[[ " $margs " =~ --gpu-memory-utilization[[:space:]]+([0-9.]+) ]] && util="${BASH_REMATCH[1]}"
# total as vLLM sees it: used + free (~3.6 GiB of the 4 GiB card; the driver keeps the rest)
read -r used gpufree < <(nvidia-smi --query-gpu=memory.used,memory.free --format=csv,noheader,nounits | head -1 | tr -d ',')
total=$(( used + gpufree ))
own=0
if running p3-vllm; then
    # only the running vLLM's own processes (python / VLLM::EngineCore), not the desktop's GPU apps
    own="$(nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader,nounits 2>/dev/null \
        | awk -F', *' 'tolower($1) ~ /python|vllm/ {s+=$NF} END {print s+0}')"
fi
free=$(( total - used + own ))
need="$(awk -v u="$util" -v t="$total" 'BEGIN {printf "%d", u*t}')"
kvnote=""
[[ " $margs " =~ --kv-cache-memory[[:space:]]+([0-9]+) ]] && kvnote=", fixed KV cache $(( BASH_REMATCH[1] / 1048576 )) MiB"
if [ "$need" -gt "$free" ]; then
    warn "vLLM wants ${need} MiB (${util} x ${total})${kvnote} but only ~${free} MiB VRAM is free; it will refuse to start."
    warn "    Close GPU apps (nvidia-smi), stop other engines, or lower --gpu-memory-utilization"
    warn "    (VLLM_GPU_MEM in .env, or the model's line in models.conf)."
else
    green "VRAM: vLLM wants ${need} MiB (${util} x ${total})${kvnote}, ~${free} MiB free"
fi

mkdir -p data/hf-cache ../results/vllm-bench

# ------------------------------------------------------------------ start
start_tracing
echo "== Starting vLLM + monitoring"
docker compose up -d
$chat && docker compose --profile chat up -d open-webui
green "Grafana http://localhost:3031  Prometheus http://localhost:9290"

echo "== Waiting for vLLM to load $model (first start downloads it; Ctrl+C is safe, it keeps loading)"
last=""
for _ in $(seq 1 180); do
    if curl -fs http://127.0.0.1:8280/health >/dev/null 2>&1; then
        green "vLLM ready"; echo; show_status; exit 0
    fi
    if ! running p3-vllm; then
        red "p3-vllm stopped. End of its log:"; docker logs --tail 40 p3-vllm 2>&1
        warn "Common causes: not enough free VRAM (lower VLLM_GPU_MEM / --max-model-len, or a fixed"
        warn "--kv-cache-memory <bytes> in models.conf; vLLM's log suggests a value), a model too big for"
        warn "4 GB (use an AWQ build or --cpu-offload-gb), or an architecture this vLLM version does not know."
        exit 1
    fi
    line="$(docker logs --tail 1 p3-vllm 2>&1 | cut -c1-150)"
    [ "$line" != "$last" ] && echo "  $line" && last="$line"
    sleep 5
done
die "Not ready after 15 min; follow the log: ./launch.sh logs"
