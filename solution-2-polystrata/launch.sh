#!/usr/bin/env bash
# Launch PolyStrata (Solution 2) on the GTX 1650, with checks first.
#
#   ./launch.sh                # check, start strata, follow the log
#   ./launch.sh --metrics      # same + Prometheus/Grafana (PolyStrata's dashboard)
#   ./launch.sh --chat         # same + Open WebUI (http://localhost:3020)
#   ./launch.sh --no-logs      # do not follow the log
#   ./launch.sh qwen36 UD-Q2_K_XL   # another family/model (saved to .env; downloads on first start)
#   ./launch.sh --build        # build the image first if missing
#   ./launch.sh --trace        # also start Langfuse + Phoenix (../tracing); --trace=phoenix for one
#   ./launch.sh status         # what runs, URLs, model
#   ./launch.sh stop           # stop all Solution 2 containers (models kept)
#
# Next steps (details in README.md):
#   1. Wait in the log for "ready: http://127.0.0.1:8080/v1" (inside the container; host port 8180).
#      The first start downloads the model into data/polystrata/ (10-25 GB, part of it without a progress line).
#   2. Monitor page:  http://localhost:8180
#   3. Run tasks:     cd .. && tools/lab.py run -e strata -m <STRATA_FAMILY> -t all   (key read from .env)
#   4. Stop:          ./launch.sh stop                (the model stays in data/)
set -euo pipefail
cd "$(dirname "$0")"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*"; exit 1; }

follow_logs=true; metrics=false; chat=false; build=false; family=""; model=""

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
running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }
show_status() {
    echo "== Solution 2"
    docker ps --filter name='^p2-' --format '  {{.Names}}\t{{.Status}}' | sort
    if running p2-strata; then
        local fam mod
        fam="$( (grep -E '^STRATA_FAMILY=' .env 2>/dev/null || true) | cut -d= -f2-)"
        mod="$( (grep -E '^STRATA_MODEL=' .env 2>/dev/null || true) | cut -d= -f2-)"
        echo "  PolyStrata  http://localhost:8180  (Monitor page; API /v1)  model: ${fam:-?} ${mod:-?}"
        echo "              tools/lab.py run -e strata -m ${fam:-qwen36} -t all   (from the repo root)"
    fi
    running p2-open-webui && echo "  Open WebUI  http://localhost:3020"
    running p2-grafana    && echo "  Grafana     http://localhost:3021  Prometheus http://localhost:9190"
    tracing_status
    return 0
}
while [ $# -gt 0 ]; do
    case "$1" in
        stop)
            docker compose --profile chat --profile metrics stop
            green "Solution 2 stopped (models kept in data/polystrata/)"; tracing_stop_note; exit 0 ;;
        status) show_status; exit 0 ;;
        --no-logs) follow_logs=false ;;
        --metrics) metrics=true ;;
        --chat) chat=true ;;
        --build) build=true ;;
        --trace|--trace=*) trace_arg "$1" ;;
        -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
        -*) die "unknown option $1 (see ./launch.sh --help)" ;;
        *) if [ -z "$family" ]; then family="$1"; elif [ -z "$model" ]; then model="$1"; else die "too many arguments"; fi ;;
    esac
    shift
done

echo "== Checks"

# 1. Driver loaded and matching its libraries
drv="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>&1)" \
    || die "nvidia-smi failed: $drv
       'Driver/library version mismatch' means: reboot (the NVIDIA driver was updated)."
green "NVIDIA driver $drv"

# 2. CDI spec matches the driver
cdi_file=""
for f in /var/run/cdi/nvidia.yaml /etc/cdi/nvidia.yaml; do [ -f "$f" ] && cdi_file="$f" && break; done
[ -n "$cdi_file" ] || die "No CDI spec. Create it: sudo nvidia-ctk cdi generate --output=/var/run/cdi/nvidia.yaml"
grep -q "libcuda.so.$drv" "$cdi_file" \
    || die "$cdi_file was made for another driver. Regenerate: sudo nvidia-ctk cdi generate --output=$cdi_file"
green "CDI spec $cdi_file matches the driver"

# 3. .env with a real API key
if [ ! -f .env ]; then
    cp .env.example .env
    sed -i "s/^STRATA_API_KEY=.*/STRATA_API_KEY=$(openssl rand -hex 24)/" .env
    warn "Created .env with a new random STRATA_API_KEY"
fi
env_set() { if grep -qE "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi; }
[ -n "$family" ] && env_set STRATA_FAMILY "$family"
[ -n "$model" ] && env_set STRATA_MODEL "$model"
grep -q '^STRATA_API_KEY=change-me$' .env && die "Set STRATA_API_KEY in .env (it is still 'change-me')"
grep -qE '^STRATA_ENGINE_ARGS=.+' .env || die "STRATA_ENGINE_ARGS in .env is empty (see .env.example)"
# shellcheck disable=SC1091
set -a; source .env; set +a
green ".env ready: family=$STRATA_FAMILY model=$STRATA_MODEL context=$STRATA_CONTEXT"

# 4. Key file for Prometheus (bind-mounted; must exist as a file before compose starts)
mkdir -p data
printf '%s' "$STRATA_API_KEY" > data/strata-api-key
chmod 600 data/strata-api-key

# 5. Image built (the engine compile takes 10-30 min, so it is never started implicitly)
image="polystrata:sm75-${POLYSTRATA_REF:-v0.2.20-poly.12}"
if ! docker image inspect "$image" >/dev/null 2>&1; then
    $build || die "Image $image not found. Build it (10-30 min; reuses ../qwen4-35B-A3B's cache if present):
       ./launch.sh --build     or     docker compose build strata"
    echo "== Building $image"
    docker compose build strata
fi
green "Image $image found"

# 6. Anything else holding the GPU (this laptop has 4 GB; one engine at a time)
others="$(docker ps --format '{{.Names}}' | grep -iE 'ollama|strata|llamacpp|llama' | grep -vE '^p2-' || true)"
if [ -n "$others" ]; then
    warn "Other model containers are running (they hold RAM/VRAM):"
    echo "$others" | sed 's/^/    /'
    warn "    Stop them first, e.g.: docker stop $(echo "$others" | tr '\n' ' ')"
fi

# 7. Host port free
if ss -ltn 2>/dev/null | grep -q '127.0.0.1:8180 '; then
    docker ps --format '{{.Names}}' | grep -qx p2-strata || die "Port 8180 is taken by another program"
fi

# 8. RAM and VRAM (warnings only)
avail_gib=$(awk '/MemAvailable/ {printf "%d", $2/1048576}' /proc/meminfo)
[ "$avail_gib" -lt 16 ] && warn "Only ${avail_gib} GiB RAM available; close the browser/IDE if it struggles" \
    || green "${avail_gib} GiB RAM available"
vram_used=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
[ "$vram_used" -gt 600 ] && warn "Already ${vram_used} MiB of VRAM in use; close GPU-heavy apps if the engine fails" \
    || green "VRAM in use before start: ${vram_used} MiB"

start_tracing
echo "== Starting p2-strata"
# --build only rebuilds the script layers (seconds); the compiled engine is cached
docker compose up -d --build strata
if $metrics; then
    [ -f grafana/dashboards/grafana-strata.json ] || scripts/fetch-dashboard.sh \
        || warn "Dashboard download failed; Grafana starts without it"
    docker compose --profile metrics up -d prometheus grafana
    green "Grafana: http://localhost:3021   Prometheus: http://localhost:9190"
fi
if $chat; then
    docker compose --profile chat up -d open-webui
    green "Open WebUI: http://localhost:3020 (the first account becomes admin)"
fi
green "Started. Monitor page: http://localhost:8180   API: http://127.0.0.1:8180/v1 (key in .env)"
[ -n "$trace" ] && green "Tracing: Langfuse http://localhost:3050, Phoenix http://localhost:6006 (login: tracing/launch.sh status); run lab.py with --trace"

if $follow_logs; then
    echo "== Following the log (Ctrl+C stops following, not the container)"
    docker logs -f p2-strata
fi
