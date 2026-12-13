#!/usr/bin/env bash
# Load test the running vLLM server with vLLM's own client ("vllm bench serve", random prompts),
# at several concurrency levels. Watch the Grafana dashboard while it runs.
#
#   scripts/bench.sh                         # concurrency 1 2 4 8, 512 in / 128 out tokens, 16 prompts each
#   scripts/bench.sh -c "1 4" -i 1024 -o 256 -n 32
#
# Results: ../results/vllm-bench/<time>_<model>_c<N>.json, plus a summary table.
set -euo pipefail
cd "$(dirname "$0")/.."

conc="1 2 4 8"; in_len=512; out_len=128; n=16
while getopts "c:i:o:n:h" opt; do
    case "$opt" in
        c) conc="$OPTARG" ;; i) in_len="$OPTARG" ;; o) out_len="$OPTARG" ;; n) n="$OPTARG" ;;
        *) sed -n '2,8p' "$0"; exit 2 ;;
    esac
done

docker ps --format '{{.Names}}' | grep -qx p3-vllm || { echo "p3-vllm is not running: ./launch.sh" >&2; exit 1; }
curl -fs http://127.0.0.1:8280/health >/dev/null || { echo "vLLM is still loading: ./launch.sh logs" >&2; exit 1; }
model="$( (grep -E '^VLLM_MODEL=' .env || true) | cut -d= -f2- | tr -d '"')"
alias="$( (grep -E '^VLLM_ALIAS=' .env || true) | cut -d= -f2- | tr -d '"')"
stamp="$(date +%Y-%m-%d_%H%M%S)"
files=()

for c in $conc; do
    # Prompts must fit the context: input + output <= max model len (lower -i/-o if it fails)
    name="${stamp}_${alias}_c${c}.json"
    echo "== concurrency $c: $n prompts, $in_len in / $out_len out"
    docker exec p3-vllm vllm bench serve \
        --backend vllm --base-url http://localhost:8000 \
        --model "$model" --served-model-name "$alias" \
        --dataset-name random --random-input-len "$in_len" --random-output-len "$out_len" \
        --num-prompts "$n" --max-concurrency "$c" --ignore-eos \
        --save-result --result-dir /results --result-filename "$name" \
        | tail -25
    files+=("../results/vllm-bench/$name")
done

python3 - "${files[@]}" <<'PY'
import json, sys
print(f"\n{'file':52} {'req/s':>6} {'out tok/s':>9} {'TTFT ms':>8} {'TPOT ms':>8}")
for f in sys.argv[1:]:
    try:
        r = json.load(open(f))
    except OSError:
        print(f"{f:52} (no result)"); continue
    g = lambda k: r.get(k) or 0
    print(f"{f.split('/')[-1]:52} {g('request_throughput'):6.2f} {g('output_throughput'):9.1f} "
          f"{g('mean_ttft_ms'):8.0f} {g('mean_tpot_ms'):8.1f}")
print("out tok/s = total generation throughput over all parallel requests; TPOT = time per output token")
PY
