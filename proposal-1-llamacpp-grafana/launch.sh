#!/usr/bin/env bash
# Launch Proposal 1 (llama.cpp + Ollama + Prometheus/Grafana), with checks first.
#
#   ./launch.sh                      # monitoring + llama.cpp with the model in .env (default qwen3.5-4b)
#   ./launch.sh qwen3.5-9b           # monitoring + llama.cpp with a model from models.conf
#   ./launch.sh qwen3.5-9b --ngl 24  # same, other GPU layer count for this start
#   ./launch.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf   # any Hugging Face GGUF
#   ./launch.sh --chat               # monitoring + Ollama + Open WebUI (stops llama.cpp)
#   ./launch.sh --monitoring         # monitoring only (Grafana, Prometheus, exporters)
#   ./launch.sh --build ...          # build the llama.cpp image first if missing (~15-25 min)
#   ./launch.sh ... --trace          # also start Langfuse + Phoenix (../tracing); --trace=phoenix for one
#   ./launch.sh status               # what runs, URLs, loaded model
#   ./launch.sh stop                 # stop all Proposal 1 containers (data kept)
#
# Only one engine should hold the 4 GB GPU: llama.cpp and Ollama are never started together here.
set -euo pipefail
cd "$(dirname "$0")"
source scripts/lib.sh

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*"; exit 1; }

COMPOSE=(docker compose --profile bench --profile chat)

# ------------------------------------------------------------------ tracing (../tracing, shared by all proposals)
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
sync_tracing_env() {   # copy the tracing logins into this proposal's .env, for reference only
    local src=../tracing/.env body
    [ -f "$src" ] && [ -f .env ] || return 0
    body="$(sed '/^# --- Tracing (copied/,/^# --- end of tracing/d' .env)"
    {
        printf '%s\n\n' "$body"
        echo "# --- Tracing (copied from ../tracing/.env by launch.sh; for reference, this proposal does not use it; Phoenix has no login)"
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
    if tracing_up; then warn "Tracing keeps running (shared by all proposals). Stop it with: tracing/launch.sh stop"; fi
    return 0
}
IMAGE=llamacpp-full:sm75

# ------------------------------------------------------------------ args
mode=bench; model=""; ngl=""; build=false
while [ $# -gt 0 ]; do
    case "$1" in
        stop)
            "${COMPOSE[@]}" stop
            green "Proposal 1 stopped (models, Prometheus and Grafana data kept)"; tracing_stop_note; exit 0 ;;
        status) mode=status; shift ;;
        --chat) mode=chat; shift ;;
        --monitoring) mode=monitoring; shift ;;
        --build) build=true; shift ;;
        --trace|--trace=*) trace_arg "$1"; shift ;;
        --ngl) ngl="${2:?--ngl needs a number}"; shift 2 ;;
        -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
        -*) die "unknown option $1 (see ./launch.sh --help)" ;;
        *) model="$1"; shift ;;
    esac
done

running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }

show_status() {
    echo "== Proposal 1"
    docker ps --filter name='^p1-' --format '  {{.Names}}\t{{.Status}}' | sort
    running p1-grafana    && echo "  Grafana     http://localhost:3001  (dashboard: AI Model Lab)"
    running p1-prometheus && echo "  Prometheus  http://localhost:9090/targets"
    if running p1-llamacpp; then
        local alias; alias="$( (grep -E '^LLAMA_ALIAS=' .env 2>/dev/null || true) | cut -d= -f2-)"
        echo "  llama.cpp   http://localhost:8090  model: ${alias:-?}"
        echo "              tools/lab.py run -e llamacpp -m ${alias:-<name>} -t all --push"
    fi
    if running p1-ollama; then
        echo "  Ollama      http://localhost:11444  loaded: $(docker exec p1-ollama ollama ps 2>/dev/null | awk 'NR>1 {print $1}' | tr '\n' ' ')"
        echo "  Open WebUI  http://localhost:3010"
    fi
    tracing_status
    return 0
}
[ "$mode" = status ] && { show_status; exit 0; }

# ------------------------------------------------------------------ checks
echo "== Checks"
docker info >/dev/null 2>&1 || die "Docker is not running (or this user cannot use it)"

if [ "$mode" != monitoring ]; then
    drv="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>&1)" \
        || die "nvidia-smi failed: $drv
       'Driver/library version mismatch' means: reboot (the NVIDIA driver was updated)."
    green "NVIDIA driver $drv"
fi
# The GPU exporter (always started) also needs the CDI spec
cdi_file=""
for f in /var/run/cdi/nvidia.yaml /etc/cdi/nvidia.yaml; do [ -f "$f" ] && cdi_file="$f" && break; done
[ -n "$cdi_file" ] || die "No CDI spec. Create it: sudo nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.yaml"
if [ -n "${drv:-}" ] && ! grep -q "libcuda.so.$drv" "$cdi_file"; then
    die "$cdi_file was made for another driver. Regenerate: sudo nvidia-ctk cdi generate --output=$cdi_file"
fi
green "CDI spec $cdi_file"

if [ ! -f .env ]; then cp .env.example .env; warn "Created .env from .env.example"; fi

# Ports: free, or already ours
check_port() {   # port container
    if ss -ltnH "( sport = :$1 )" 2>/dev/null | grep -q .; then
        running "$2" || die "Port $1 is taken by something else (needed by $2). See: ss -ltnp 'sport = :$1'"
    fi
}
check_port 3001 p1-grafana; check_port 9090 p1-prometheus; check_port 9091 p1-pushgateway
case "$mode" in
    bench) check_port 8090 p1-llamacpp ;;
    chat)  check_port 11444 p1-ollama; check_port 3010 p1-open-webui ;;
esac
green "Ports free"

# Other model engines on the GPU (Proposal 2, ../qwen4-35B-A3B, ...): warn only, never stopped here
others="$(docker ps --format '{{.Names}}' | grep -iE 'ollama|strata|llama' | grep -vE '^p1-' || true)"
if [ -n "$others" ] && [ "$mode" != monitoring ]; then
    warn "Other model containers are running and hold RAM/VRAM:"
    echo "$others" | sed 's/^/    /'
    warn "    Stop them first for clean numbers:  docker stop $(echo "$others" | tr '\n' ' ')"
fi

if [ "$mode" != monitoring ]; then
    vram_used=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
    avail_gib=$(awk '/MemAvailable/ {printf "%d", $2/1048576}' /proc/meminfo)
    green "VRAM in use: ${vram_used} MiB, RAM available: ${avail_gib} GiB"
    [ "$vram_used" -gt 600 ] && warn "Desktop/apps already use ${vram_used} MiB VRAM; fewer layers will fit"
fi

if [ "$mode" = bench ]; then
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
        $build || die "Image $IMAGE not found. Build it (~15-25 min, once):
       ./launch.sh --build ${model}     or     docker compose --profile bench build llamacpp"
        echo "== Building $IMAGE (llama.cpp for sm_75; ~15-25 min)"
        docker compose --profile bench build llamacpp
    fi
    green "Image $IMAGE found"
fi

# ------------------------------------------------------------------ start
start_tracing
echo "== Monitoring"
docker compose up -d
green "Grafana http://localhost:3001  Prometheus http://localhost:9090  Pushgateway http://localhost:9091"

case "$mode" in
    bench)
        if running p1-ollama; then
            echo "Stopping Ollama + Open WebUI (they share the GPU with llama.cpp)"
            docker compose --profile chat stop ollama open-webui
        fi
        if [ -z "$model" ]; then
            model="$( (grep -E '^LLAMA_ALIAS=' .env || true) | cut -d= -f2-)"
            model="${model:-qwen3.5-4b}"
            # The alias of an ad-hoc HF model is not in models.conf: fall back to its file
            model_lookup "$model" 2>/dev/null \
                || model="$( (grep -E '^LLAMA_MODEL_FILE=' .env || true) | cut -d= -f2-)"
        fi
        echo "== llama.cpp: $model"
        args=("$model"); [ -n "$ngl" ] && args+=(--ngl "$ngl")
        scripts/switch-model.sh "${args[@]}"     # downloads if missing, starts, waits for /health
        ;;
    chat)
        if running p1-llamacpp; then
            echo "Stopping llama.cpp (it shares the GPU with Ollama)"
            docker compose --profile bench stop llamacpp
        fi
        echo "== Ollama + Open WebUI"
        docker compose --profile chat up -d
        for _ in $(seq 1 30); do
            curl -fs http://127.0.0.1:11444/api/version >/dev/null 2>&1 && break; sleep 1
        done
        have="$(docker exec p1-ollama ollama list 2>/dev/null | awk 'NR>1 {print $1}' | tr '\n' ' ')"
        green "Ollama ready. Models: ${have:-none}"
        [ -z "$have" ] && warn "No models yet: scripts/get-models.sh all --ollama"
        echo "Chat: http://localhost:3010 (the first account becomes admin)"
        echo "Run:  tools/lab.py run -e ollama -m qwen3.5:4b -t all --no-think --push   (from the repo root)"
        ;;
esac

echo
show_status
