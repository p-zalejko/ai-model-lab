# Solution 3: vLLM + Prometheus/Grafana

[vLLM](https://github.com/vllm-project/vllm) is a high-throughput inference server: PagedAttention KV cache, continuous batching, prefix caching and an OpenAI-compatible API. It shines when **many requests run at once**. This solution runs it on the 4 GB GTX 1650 (sm_75) and monitors it with Prometheus and Grafana.

```
tools/lab.py ──┐                      ┌── /metrics (vllm:*) ──┐
scripts/bench.sh ─► vLLM :8280 (/v1) ─┘                        ├──► Prometheus :9290 ──► Grafana :3031
node-exporter (CPU/RAM), gpu-exporter (VRAM/GPU), cAdvisor ────┘
```

**Status: not tested on this laptop yet.** The model list and memory settings are a best guess for 4 GB; see "Verify on the first run".

## How it differs from the other solutions

| | llama.cpp / Ollama (P1) | PolyStrata (P2) | vLLM (P3) |
|---|---|---|---|
| Model format | GGUF | GGUF (its own families) | Hugging Face safetensors (FP16, AWQ, GPTQ, …) |
| Weights that don't fit in VRAM | Layers run on the CPU (`-ngl`) | Experts in RAM | Must fit, or `--cpu-offload-gb` (slow: weights are copied to the GPU every step) |
| Strength | One user, any hardware | Big MoE models on a small GPU | Many parallel requests: total tok/s grows with concurrency |
| Speed numbers | Engine timings | Engine timings | Measured by the client (`source: client` in `lab.py` results), plus Prometheus histograms |

On a 4 GB card this means **small models**: 4-bit AWQ/GPTQ builds up to ~4B, or FP16 models up to ~1.5B. Turing has no bf16, so the compose file sets `--dtype half`. Turing also has no FP8/Marlin kernels.

## Services

| Service | Container | Port (localhost) |
|---|---|---|
| vLLM (OpenAI API, `/metrics`, `/health`) | `p3-vllm` | 8280 |
| Grafana, with the "vLLM Lab" dashboard as home | `p3-grafana` | 3031 |
| Prometheus | `p3-prometheus` | 9290 |
| node-exporter, gpu-exporter, cAdvisor | `p3-*` | internal |
| Open WebUI (profile `chat`) | `p3-open-webui` | 3030 |

The ports and names don't collide with Solution 1 (`p1-*`) or Solution 2 (`p2-*`). All three share the GPU, so run one engine at a time.

## Launching

```bash
cd solution-3-vllm
./launch.sh qwen2.5-1.5b-awq     # first start: pulls the vLLM image (~10 GB) and the model, then loads it
./launch.sh qwen3-4b-awq         # switch model (any name from models.conf)
./launch.sh Qwen/Qwen3-0.6B      # any Hugging Face repo, without editing models.conf
./launch.sh --chat               # + Open WebUI on :3030
./launch.sh --trace              # + Langfuse :3050 and Phoenix :6006 (../tracing); --trace=phoenix for one
./launch.sh status | logs | stop
```

`launch.sh` does the following:
- Checks Docker, the driver, the CDI spec, the ports and other GPU containers.
- Checks that `gpu-memory-utilization × total VRAM` is actually free. vLLM refuses to start otherwise, and the desktop uses part of this GPU.
- Writes the model to `.env` and starts vLLM plus monitoring.
- Shows the vLLM log until `/health` answers, or prints the end of the log and the common causes if the container stops.

## Models (`models.conf`)

| Name | Repo | Notes |
|---|---|---|
| `qwen2.5-1.5b-awq` (default) | `Qwen/Qwen2.5-1.5B-Instruct-AWQ` | ~1.1 GB. A smoke test that should fit easily |
| `qwen3-0.6b` | `Qwen/Qwen3-0.6B` | FP16, ~1.2 GB, thinking model |
| `qwen3-4b-awq` | `Qwen/Qwen3-4B-AWQ` | ~2.7 GB. Right at the limit of 4 GB with the desktop running |
| `qwen3.5-4b` | `Qwen/Qwen3.5-4B` | Experiment: FP16 with `--cpu-offload-gb 7`. Expect very low tok/s |
| `qwen3.5-9b` | `Qwen/Qwen3.5-9B` | Experiment: FP16 with `--cpu-offload-gb 17` (~18 GB download, ~20 GB free RAM). Slower still |

Adding a model is one line: `name  repo  [vLLM flags]`. Those flags override the defaults in `.env`, for example `--max-model-len 2048` or `--gpu-memory-utilization 0.85`. Models download to `data/hf-cache/` on their first start. For gated repos, set `HF_TOKEN` in `.env`.

Thinking models get `--reasoning-parser qwen3`, so the reasoning arrives separately (`reasoning_content`). `lab.py` saves it in its own section of the result file. `lab.py --no-think` turns thinking off per request.

## Monitoring

The Grafana "vLLM Lab" dashboard (http://localhost:3031, admin/admin) has these rows:

| Row | Panels |
|---|---|
| Throughput | Generation tok/s summed over all requests. **Per-request** tok/s (1 / inter-token latency), comparable with the other engines. Prompt tok/s. Running/waiting requests. Totals for the selected range |
| Latency | TTFT, inter-token latency, end-to-end latency (p50/p95), queue time |
| KV cache and scheduler | KV cache usage, prefix cache hit rate, preemptions, finished requests by reason |
| GPU | Utilization, VRAM, temperature and power (nvidia_gpu_exporter) |
| Host and containers | CPU, RAM, memory and CPU per container (`p1-`/`p2-`/`p3-*`) |

The raw metrics are at `curl -s localhost:8280/metrics | grep ^vllm:`. Older vLLM versions name some of them differently (`gpu_cache_usage_perc`, `time_per_output_token_seconds`), and the dashboard queries accept both names.

## Testing

Single-user tasks, comparable with the other solutions:

```bash
cd .. && tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all --repeat 3
tools/lab.py compare
```

A load test with vLLM's own client (`vllm bench serve`, random prompts) at several concurrency levels. Watch Grafana while it runs:

```bash
scripts/bench.sh                              # concurrency 1 2 4 8, 512 in / 128 out, 16 prompts each
scripts/bench.sh -c "1 8 16" -i 1024 -o 256   # input + output must fit --max-model-len
```

It prints requests/s, total output tok/s, TTFT and time per output token for each concurrency level, and saves the JSON to `../results/vllm-bench/`. Total tok/s should rise with concurrency until the KV cache or the GPU is full. That rise is the batching that llama.cpp and Ollama, tuned here for one request, don't do.

## Tracing (Langfuse + Arize Phoenix)

Grafana shows the engine over time: throughput, latency, GPU, RAM. [Langfuse and Arize Phoenix](../tracing/) show each run on its own: the prompt, the answer and reasoning, the model, tokens, time to first token, tok/s and the task's pass/fail check. Runs of one `lab.py` command are grouped as a session, so `--repeat 3` or `-t all` can be read side by side. Both tools run in Docker, use no GPU and are shared by all three solutions.

```bash
./launch.sh qwen2.5-1.5b-awq --trace             # vLLM + monitoring + Langfuse + Phoenix (--trace=phoenix for one)
cd .. && tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all --repeat 3 --trace
```

| Tool | URL | What to open |
|---|---|---|
| Langfuse | http://localhost:3050 (login: `../tracing/launch.sh status`) | *Traces* (filter by tag `engine:…`, `model:…`, `fail`), *Sessions*, *Generations*, scores `expect`, `gen_tps`, `prompt_tps`, `ttft_s` |
| Phoenix | http://localhost:6006 | Project `ai-model-lab`: spans, traces and sessions; annotations `expect` and `gen_tps` |

vLLM sends no per-request timings, so the speeds in the traces are measured by `lab.py` on the client (`source: client`); the Grafana dashboard has vLLM's own TTFT and latency percentiles to compare with. Not traced: `scripts/bench.sh` (its requests go from `vllm bench serve` inside the container, not through `lab.py`) and chats in Open WebUI.

`launch.sh stop` leaves tracing running; stop it with `../tracing/launch.sh stop`. Details, and what is still unverified, are in [tracing/README.md](../tracing/README.md).

## Settings (`.env`)

| Setting | Default | Why |
|---|---|---|
| `VLLM_VERSION` | `latest` | Pin it once a version works |
| `VLLM_GPU_MEM` | `0.80` | The share of **total** VRAM vLLM takes (weights + KV cache). It must be free at start, so keep it ≤ 0.85 with the desktop on this GPU |
| `VLLM_MAX_LEN` | `4096` | Context length. Lower values leave room for more parallel requests |
| `VLLM_MAX_SEQS` | `8` | Maximum number of parallel requests |
| `VLLM_EXTRA_ARGS` | `--enforce-eager` | No CUDA graphs: less VRAM and a faster start, slightly slower generation. Remove it to compare |

## Verify on the first run (not tested yet)

- **vLLM must still support sm_75 in the version you pull.** If the engine reports an unsupported GPU or a kernel error, pin an older `VLLM_VERSION`.
- **Context length.** `long-prompt` is ~17k tokens and does not fit the 4096-token context used here (`lab.py` skips it with HTTP 400). Use `-t long-prompt-4k` (~3.4k tokens) for the prompt-speed test.
- **Model fit.** Each model must actually fit: watch the "VRAM" panel, and if loading fails, lower `--max-model-len` or `VLLM_GPU_MEM`.
- **"available KV cache memory (0.1 GiB)" with vLLM ≥ 0.35.** Its new *extensible KV cache* sizes the cache from what is left after reserving room for activations, and with the desktop on this GPU that can be almost nothing. Give the model a fixed cache in `models.conf` instead, as `qwen3-0.6b` does: `--kv-cache-memory 805306368` (bytes). The failed log suggests a value (`Replace gpu_memory_utilization config with --kv-cache-memory=...`). With a fixed cache vLLM goes back to its strict start check (*"Free memory on device ... is less than desired GPU memory utilization"*): `--gpu-memory-utilization` × total VRAM must be free, so lower it too (`0.70` there). `launch.sh` warns before starting when it won't fit.
- **Qwen3.5.** It uses a newer hybrid architecture. Its kernels may need a recent vLLM, and may not run on Turing at all.
- **Repo names.** The repos in `models.conf` must exist. They were not checked on Hugging Face.
- **`vllm bench serve` flags.** They change between versions. If `scripts/bench.sh` fails, check `docker exec p3-vllm vllm bench serve --help`.

## Stop and clean up

```bash
./launch.sh stop                                   # data kept
docker compose --profile chat down -v              # remove containers + Prometheus/Grafana data
rm -rf data/hf-cache                               # downloaded models
docker image rm vllm/vllm-openai:latest            # the image (~10 GB)
```
