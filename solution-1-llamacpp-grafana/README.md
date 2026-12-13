# Solution 1: Ollama + llama.cpp + Prometheus/Grafana

- **Ollama + Open WebUI** stay for daily chat.
- **llama.cpp** is the test bench: the server with `/metrics` and `timings`, plus `llama-bench`.
- **Prometheus + Pushgateway + Grafana**, with exporters for the host (node-exporter), the GPU (nvidia_gpu_exporter) and the containers (cAdvisor), feed one dashboard that shows all of it.
- Everything runs in Docker Compose.

```
              tools/lab.py ──push──► Pushgateway ─┐
   Open WebUI ─► Ollama :11444          ▲         │
               ─► llama.cpp :8090 ──/metrics──────┤
   scripts/bench.sh ─► llama-bench ──push─┘       ├──► Prometheus :9090 ──► Grafana :3001
   node-exporter (CPU/RAM) ───────────────────────┤
   gpu-exporter (VRAM/GPU) ───────────────────────┤
   cAdvisor (RAM/CPU per container) ──────────────┘
```

## Services and profiles

| Service | Container | Port (localhost) | Profile |
|---|---|---|---|
| Grafana | `p1-grafana` | 3001 | always |
| Prometheus | `p1-prometheus` | 9090 | always |
| Pushgateway | `p1-pushgateway` | 9091 | always |
| node-exporter, gpu-exporter, cAdvisor | `p1-*` | internal only | always |
| llama.cpp server | `p1-llamacpp` | 8090 (API, `/metrics`, built-in web UI) | `bench` |
| Ollama | `p1-ollama` | 11444 | `chat` |
| Open WebUI | `p1-open-webui` | 3010 | `chat` |

The ports differ from `../qwen4-35B-A3B` (11434, 3000, 8080, 8081), so the two setups never collide. They do share the GPU, so run only one model at a time.

## Launching

`launch.sh` does the checks and starts everything in one command:
- It checks Docker, the driver, the CDI spec, free ports, other GPU containers, VRAM and RAM.
- It creates `.env` and starts monitoring.
- It then starts llama.cpp (downloading the model if missing) or Ollama. It never runs both, because they share the GPU.

```bash
./launch.sh --build qwen3.5-4b     # first time: also builds the llama.cpp image (~15-25 min)
./launch.sh qwen3.5-9b             # monitoring + llama.cpp with this model (name from models.conf)
./launch.sh qwen3.5-9b --ngl 24    # other GPU layer count for this start
./launch.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf   # any Hugging Face GGUF
./launch.sh                        # the model from the last run (.env)
./launch.sh --chat                 # monitoring + Ollama + Open WebUI (stops llama.cpp)
./launch.sh qwen3.5-4b --trace     # also Langfuse :3050 and Phoenix :6006 (../tracing); --trace=phoenix for one
./launch.sh --monitoring           # monitoring only
./launch.sh status                 # containers, URLs, loaded model
./launch.sh stop                   # stop everything (data kept)
```

The step-by-step version of the same thing follows.

## First start (by hand)

```bash
cd solution-1-llamacpp-grafana
cp .env.example .env

# 1. Monitoring (small images, no GPU load)
docker compose up -d
#    Grafana http://localhost:3001 (admin/admin) -> "AI Model Lab" is the home dashboard
#    Prometheus targets: http://localhost:9090/targets (llamacpp stays DOWN until it runs)

# 2. Build llama.cpp for sm_75 (llama-server + llama-bench, one image, ~15-25 min)
docker compose --profile bench build llamacpp

# 3. Models (see ../docs/MODELS.md)
scripts/get-models.sh all --gguf

# 4. Start llama.cpp with a model
scripts/switch-model.sh qwen3.5-4b    # or qwen3.5-9b; writes .env and the Prometheus model label

# 5. Run tasks and watch Grafana
cd .. && tools/lab.py run -e llamacpp -m qwen3.5-4b -t all --no-think --push
```

For Ollama:

```bash
docker compose --profile bench stop llamacpp          # free the GPU
docker compose --profile chat up -d                   # Ollama + Open WebUI (http://localhost:3010)
scripts/get-models.sh all --ollama
cd .. && tools/lab.py run -e ollama -m qwen3.5:4b -t all --no-think --push
```

Open WebUI lists the Ollama models. It also lists the llama.cpp model whenever the `bench` profile is running.

## Comparing qwen3.5:4b and qwen3.5:9b

```bash
# llama.cpp
scripts/switch-model.sh qwen3.5-4b && (cd .. && tools/lab.py run -e llamacpp -m qwen3.5-4b -t all --no-think --repeat 3 --push)
scripts/switch-model.sh qwen3.5-9b && (cd .. && tools/lab.py run -e llamacpp -m qwen3.5-9b -t all --no-think --repeat 3 --push)
scripts/bench.sh qwen3.5-4b
scripts/bench.sh qwen3.5-9b -ngl 12,16,20,24
# Ollama: same tasks with -e ollama -m qwen3.5:4b / qwen3.5:9b
cd .. && tools/lab.py compare
```

## Tracing (Langfuse + Arize Phoenix)

Grafana shows the engine over time: throughput, latency, GPU, RAM. [Langfuse and Arize Phoenix](../tracing/) show each run on its own: the prompt, the answer and reasoning, the model, tokens, time to first token, tok/s and the task's pass/fail check. Runs of one `lab.py` command are grouped as a session, so `--repeat 3` or `-t all` can be read side by side. Both tools run in Docker, use no GPU and are shared by all three solutions.

```bash
./launch.sh qwen3.5-4b --trace                   # llama.cpp + monitoring + Langfuse + Phoenix (--trace=phoenix for one)
cd .. && tools/lab.py run -e llamacpp -m qwen3.5-4b -t all --no-think --push --trace
tools/lab.py run -e ollama -m qwen3.5:4b -t all --no-think --trace     # after ./launch.sh --chat
```

| Tool | URL | What to open |
|---|---|---|
| Langfuse | http://localhost:3050 (login: `../tracing/launch.sh status`) | *Traces* (filter by tag `engine:…`, `model:…`, `fail`), *Sessions*, *Generations*, scores `expect`, `gen_tps`, `prompt_tps`, `ttft_s` |
| Phoenix | http://localhost:6006 | Project `ai-model-lab`: spans, traces and sessions; annotations `expect` and `gen_tps` |

`--push` and `--trace` go well together: the Grafana "Task runs" row shows the trend, a trace shows what was behind one point of it. The speeds in the traces come from the engines' own timings (llama.cpp `timings`, Ollama `eval_count/eval_duration`), the same numbers as in `results/`. Not traced: chats in Open WebUI and `llama-bench`, which don't go through `lab.py`.

`launch.sh stop` leaves tracing running; stop it with `../tracing/launch.sh stop`. Details, and what is still unverified, are in [tracing/README.md](../tracing/README.md).

## Adding another model

The scripts need no changes. Each model is one line in `models.conf`:

```
# name          gguf (Hugging Face <user>/<repo>/<file>)                    ngl  ollama
gemma3-4b       unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf       99   gemma3:4b
```

Then use the name everywhere:

```bash
scripts/get-models.sh gemma3-4b              # GGUF + Ollama tag (or --gguf / --ollama)
scripts/switch-model.sh gemma3-4b            # downloads the GGUF if missing, starts llama.cpp
scripts/bench.sh gemma3-4b
cd .. && tools/lab.py run -e llamacpp -m gemma3-4b -t all --push
         tools/lab.py run -e ollama   -m gemma3:4b -t all --push
```

**Quick try without editing anything.** Pass the Hugging Face path itself. The model's name is then the file name, lower-cased and without `.gguf`, and `switch-model.sh` prints it:

```bash
scripts/switch-model.sh unsloth/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf
cd .. && tools/lab.py run -e llamacpp -m gemma-3-4b-it-q4_k_m -t all
```

- **Your own file.** Put it into `data/models/` and either add a line with just the file name (`my-model  my-model-Q5_K_M.gguf  99  -`) or pass the file name to the scripts.
- **Ollama only.** No file or line is needed: `docker exec p1-ollama ollama pull <tag>`, then `tools/lab.py run -e ollama -m <tag>`.
- **Finding models.** GGUF repos are at https://huggingface.co/models?library=gguf (the file names are on each repo's "Files" tab), and Ollama tags at https://ollama.com/library.
- **Picking `ngl`.** Weights up to ~3 GB fit fully on this 4 GB GPU (`99`). For larger ones, start lower and tune with `scripts/bench.sh <name> -ngl 10,20,30`.
- **Architecture support.** A new architecture may need a newer llama.cpp. Raise `LLAMA_CPP_REF` in `.env`, then run `docker compose --profile bench build llamacpp`.

## Files

| File | Purpose |
|---|---|
| `launch.sh` | Checks, then starts monitoring plus llama.cpp or Ollama. Also `status` and `stop` |
| `docker-compose.yml` | All services. `x-gpu` gives the GPU to Ollama, llama.cpp and the GPU exporter through CDI |
| `models.conf` | **The model list**: name, Hugging Face GGUF path, GPU layers, Ollama tag |
| `.env.example` | llama.cpp version, active model (written by `switch-model.sh`), context, Grafana login |
| `prometheus/prometheus.yml` | Scrape jobs (5 s interval) |
| `prometheus/targets/llamacpp.yml` | llama.cpp target plus `model`/`ngl` labels. Rewritten by `switch-model.sh`, and Prometheus reloads it by itself |
| `grafana/provisioning/` | Prometheus datasource (uid `prometheus`) and the dashboard provider |
| `grafana/dashboards/ai-model-lab.json` | The dashboard. Rows are described in [../docs/USAGE.md](../docs/USAGE.md#6-dashboards) |
| `scripts/lib.sh` | Reads `models.conf` (used by the three scripts below) |
| `scripts/get-models.sh` | GGUF downloads and Ollama pulls |
| `scripts/switch-model.sh` | Chooses a model (name or HF path), downloads it if missing, sets `ngl`, restarts llama.cpp and waits for `/health` |
| `scripts/bench.sh` | llama-bench → `../results/bench/` → Grafana |

## Settings worth knowing

| Setting | Where | Default | Why |
|---|---|---|---|
| `ngl` column | `models.conf` | 99 / 20 | GPU layers per model. 9b does not fit in 4 GB. Tune it with `bench.sh qwen3.5-9b -ngl ...`, or try one value with `switch-model.sh <name> --ngl N` |
| `LLAMA_CONTEXT` | `.env` | 8192 | Context size. The KV cache is q8_0 (`-ctk/-ctv q8_0`, flash attention on) |
| `LLAMA_EXTRA_ARGS` | `.env` | — | For example `--reasoning-budget 0`, which turns thinking off server-wide |
| `OLLAMA_*` | compose/.env | flash attention, q8_0 KV, ctx 8192, 1 model, keep-alive 5 min | Same tuning as `../qwen4-35B-A3B` |

## Results

Fill this in after the first runs. Settings: Q4_K_M, ctx 8192, `--no-think`, medians of 3 runs.

| Engine | Model | ngl | TTFT (s) | Prompt tok/s (`long-prompt`) | Gen tok/s (`code-linked-list`) | VRAM | RAM | Tasks passed |
|---|---|---|---|---|---|---|---|---|
| llama.cpp | qwen3.5-4b | 99 | | | | | | |
| llama.cpp | qwen3.5-9b | 20 | | | | | | |
| Ollama | qwen3.5:4b | auto | | | | | | |
| Ollama | qwen3.5:9b | auto | | | | | | |

## Verify on the first run (not tested yet)

- **Metric names.** Check `curl -s localhost:8090/metrics | grep llamacpp:` against the dashboard queries: `llamacpp:tokens_predicted_total`, `llamacpp:tokens_predicted_seconds_total`, `llamacpp:prompt_tokens_total`, `llamacpp:prompt_seconds_total`, `llamacpp:requests_processing` and `llamacpp:requests_deferred`.
- **GPU exporter.** `p1-gpu-exporter` needs `nvidia-smi` inside the container, which CDI injects. If its target is DOWN, check `docker logs p1-gpu-exporter`.
- **cAdvisor.** On cgroup v2 with Docker's containerd image store, per-container names may be missing. If the Containers row is empty, check http://localhost:9090/targets and `docker logs p1-cadvisor`.
- **Image tags.** `prom/prometheus:v3.5.0`, `grafana/grafana:12.1.0`, `prom/pushgateway:v1.11.1`, `prom/node-exporter:v1.9.1`, `utkuozdemir/nvidia_gpu_exporter:1.3.2` and `gcr.io/cadvisor/cadvisor:v0.52.1` are pinned. Raise them if a pull fails.

## Stop and clean up

```bash
docker compose --profile bench --profile chat stop          # everything, data kept
docker compose --profile bench --profile chat down          # remove containers (volumes kept)
docker compose --profile bench --profile chat down -v       # also delete Prometheus/Grafana/Pushgateway data
rm -rf data/models data/ollama                              # models
```
