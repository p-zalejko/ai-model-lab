#!/usr/bin/env bash
# Launch the LLM tracing stack: Langfuse and/or Arize Phoenix. No GPU; runs next to any solution.
#
#   ./launch.sh                 # both (Langfuse :3050, Phoenix :6006)
#   ./launch.sh langfuse        # only Langfuse (6 containers, ~2-3 GB RAM)
#   ./launch.sh phoenix         # only Phoenix (1 container, ~0.5 GB RAM)
#   ./launch.sh status          # containers, URLs, Langfuse login
#   ./launch.sh stop            # stop everything (traces kept in Docker volumes)
#   ./launch.sh reset           # stop and DELETE all stored traces (asks first)
#   ./launch.sh phoenix --no-wait   # start without waiting until the UIs answer
#
# The solutions start it too: solution-*/launch.sh ... --trace   (or --trace=phoenix / --trace=langfuse)
#
# Then send traces from the task runner (repo root):
#   tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all --trace
set -euo pipefail
cd "$(dirname "$0")"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
warn()  { printf '\033[33m%s\033[0m\n' "$*"; }
die()   { red "ERROR: $*"; exit 1; }
running() { docker ps --format '{{.Names}}' | grep -qx "$1"; }
env_get() { (grep -E "^$1=" .env 2>/dev/null || true) | tail -1 | cut -d= -f2-; }
compose() { docker compose --profile langfuse --profile phoenix "$@"; }

make_env() {
    [ -f .env ] && return 0
    command -v openssl >/dev/null || die "openssl is needed to generate secrets"
    cp .env.example .env
    # every CHANGEME gets its own random value; the encryption key must be 64 hex chars
    sed -i "s|^LANGFUSE_ENCRYPTION_KEY=CHANGEME|LANGFUSE_ENCRYPTION_KEY=$(openssl rand -hex 32)|" .env
    while grep -q CHANGEME .env; do
        sed -i "0,/CHANGEME/s//$(openssl rand -hex 16)/" .env
    done
    chmod 600 .env
    green "Created .env with random secrets and API keys"
}

show_status() {
    echo "== Tracing"
    docker ps --filter name='^tr-' --format '  {{.Names}}\t{{.Status}}' | sort
    if running tr-langfuse-web; then
        echo "  Langfuse  http://localhost:3050   login: $(env_get LANGFUSE_USER_EMAIL) / $(env_get LANGFUSE_USER_PASSWORD)"
        echo "            project ai-model-lab, keys in tracing/.env (lab.py reads them from there)"
    fi
    running tr-phoenix && echo "  Phoenix   http://localhost:6006   project ai-model-lab (no login)"
    if running tr-langfuse-web || running tr-phoenix; then
        echo "  Send traces: tools/lab.py run -e <engine> -m <model> -t all --trace     (from the repo root)"
    fi
    return 0
}

wait_http() {   # name url seconds
    local i
    for ((i = 0; i < $3; i += 3)); do
        curl -fsS -o /dev/null --max-time 3 "$2" 2>/dev/null && { green "$1 is up"; return 0; }
        sleep 3
    done
    warn "$1 did not answer at $2 within $3 s; check: docker logs ${4:-}"
    return 0
}

profiles=(); what=all; wait=true
for arg in "$@"; do
    case "$arg" in
        --no-wait) wait=false ;;
        *) what="$arg" ;;
    esac
done
case "$what" in
    stop)   [ -f .env ] || exit 0; compose stop; green "Tracing stopped (traces kept)"; exit 0 ;;
    status) show_status; exit 0 ;;
    reset)
        [ -f .env ] || exit 0
        read -r -p "Delete ALL Langfuse and Phoenix data (Docker volumes)? [y/N] " ans
        [[ "$ans" == [yY]* ]] || exit 0
        compose down -v; green "Tracing stack removed with its data (.env kept)"; exit 0 ;;
    all)      profiles=(--profile langfuse --profile phoenix) ;;
    langfuse) profiles=(--profile langfuse) ;;
    phoenix)  profiles=(--profile phoenix) ;;
    -h|--help) awk 'NR > 1 && /^#/ {print; next} NR > 1 {exit}' "$0"; exit 0 ;;
    *) die "unknown argument '$what' (see ./launch.sh --help)" ;;
esac

echo "== Checks"
docker info >/dev/null 2>&1 || die "Docker is not running (or this user cannot use it)"
command -v curl >/dev/null || die "curl is needed"
make_env
ports=()
[[ " ${profiles[*]} " == *langfuse* ]] && { running tr-langfuse-web || ports+=(3050 9590); }
[[ " ${profiles[*]} " == *phoenix* ]]  && { running tr-phoenix || ports+=(6006 4317); }
for p in "${ports[@]}"; do
    if ss -ltnH "sport = :$p" 2>/dev/null | grep -q .; then
        die "port $p is already in use: $(ss -ltnpH "sport = :$p" 2>/dev/null | head -1)"
    fi
done
green "Ports free"

echo "== Starting ${profiles[*]//--profile /}"
docker compose "${profiles[@]}" up -d

if ! $wait; then
    green "Started; Langfuse needs 1-3 min on its first start. Check: tracing/launch.sh status"
    exit 0
fi
echo "== Waiting"
[[ " ${profiles[*]} " == *phoenix* ]]  && wait_http Phoenix http://127.0.0.1:6006/ 90 tr-phoenix
# the first Langfuse start runs database migrations: 1-3 minutes
[[ " ${profiles[*]} " == *langfuse* ]] && wait_http Langfuse http://127.0.0.1:3050/api/public/health 300 tr-langfuse-web
show_status
