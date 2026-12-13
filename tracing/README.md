# LLM tracing: Langfuse + Arize Phoenix

Two LLM observability tools, run locally in Docker, to see what they show and how they work. They complement the Prometheus/Grafana monitoring of the solutions and do not replace it:

| | Prometheus + Grafana (Solutions 1-3) | Langfuse / Phoenix (this folder) |
|---|---|---|
| Data comes from | The engine (`/metrics`) and exporters, scraped every few seconds | The **client**: each request is sent as a trace |
| You see | Throughput, latency percentiles, KV cache, GPU, RAM, CPU over time | Every single request: prompt, answer, reasoning, model, tokens, time to first token, pass/fail |
| Good for | "How fast and how loaded is the engine?" | "What did the model answer, how good was it, and how does it compare between runs?" |

Neither tool uses the GPU, so the stack can run next to any solution. The client here is `tools/lab.py`: with `--trace`, every task run becomes a trace in both tools.

## Start

```bash
cd tracing
./launch.sh                 # both; the first run creates .env with random secrets and API keys
./launch.sh phoenix         # only Phoenix: 1 container, ~0.5 GB RAM, starts in seconds
./launch.sh langfuse        # only Langfuse: 6 containers, ~2-3 GB RAM, first start 1-3 min (migrations)
./launch.sh status          # URLs and the Langfuse login
./launch.sh stop            # stop (traces are kept in Docker volumes)
./launch.sh reset           # stop and delete all traces (asks first)
```

Or start it together with a solution: `--trace` on any solution's `launch.sh` (`--trace=phoenix` or `--trace=langfuse` for one tool). It starts the stack without waiting for it, and the solution's `status` then shows the tracing URLs too. A solution's `stop` leaves tracing running, since it is shared by all solutions; stop it with `tracing/launch.sh stop`.

| Service | URL | Login |
|---|---|---|
| Langfuse | http://localhost:3050 | `admin@example.com` and the password in `.env` (`LANGFUSE_USER_PASSWORD`), also shown by `./launch.sh status` |
| Phoenix | http://localhost:6006 | none |

Langfuse needs Postgres, ClickHouse, Redis and MinIO next to its web and worker containers (`tr-*`). It is the setup from Langfuse's own `docker-compose.yml`, cut down for one local user: no AI gateway, no database ports on the host, telemetry off. Mind the RAM if you run it together with a `--cpu-offload-gb` vLLM experiment.

## Send traces

Start any engine (Solution 1, 2 or 3), then from the repo root:

```bash
tools/lab.py run -e llamacpp -m qwen3.5-4b -t all --no-think --trace
tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all --repeat 3 --trace phoenix     # only one tool
export LAB_TRACE=all                                                               # trace every run
```

`lab.py` reads the Langfuse keys from `tracing/.env`. To use other keys or URLs, set `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, `LANGFUSE_HOST` (default `http://127.0.0.1:3050`) or `PHOENIX_URL` (default `http://127.0.0.1:6006`). If a tool is not running, `lab.py` warns once and goes on without it; the run itself and its result files are not affected.

Each run becomes one trace:

```
lab-task <task>          the task: prompt in, answer out; tags engine:…, model:…, task:…, pass/fail
├── <engine> chat        the LLM call: messages, model, tokens, time to first token, prompt/generation tok/s
└── check expect         only for tasks with "expect": the regex and pass/fail
```

All runs of one `lab.py` command share a **session** (`lab-<time>-<engine>-<model>`), so `--repeat 3` or `-t all` are grouped.

The check result and the speeds are also attached as **scores** in Langfuse (`expect` true/false, `gen_tps`, `prompt_tps`, `ttft_s`) and as **annotations** in Phoenix (`expect`, `gen_tps`). That makes them filterable and chartable. The speeds come from `lab.py`'s measurement, the same numbers as in `results/` (engine timings where the engine reports them, otherwise client-side, see `source`).

## What to look at

**Langfuse** (project `ai-model-lab`)
- *Tracing → Traces*: one row per run. Filter by tag (`engine:vllm`, `fail`) or by score. Open a trace to see the timeline, the prompt and the answer, the reasoning under metadata, and the scores.
- *Sessions*: the runs of one command side by side.
- *Generations*: the LLM calls only, with model, tokens and latency. Time to first token comes from the completion start time `lab.py` sends.
- *Dashboard* / *Custom dashboards*: latency and token use per model, score charts (for example `gen_tps` per model).
- Worth trying: *Datasets* (turn the tasks into a dataset and run experiments), *LLM-as-a-judge evaluators* and the *Playground*. Those need an LLM connection, and Langfuse may refuse private addresses as LLM endpoints by default; they are not set up here.

**Phoenix** (project `ai-model-lab`)
- *Projects → ai-model-lab*: spans and traces with latency, tokens and status. Switch to *Sessions* for the grouped runs.
- Open a trace: the span tree, the chat messages of the LLM span, and the `expect`/`gen_tps` annotations.
- Filter with Python-like conditions, e.g. `span_kind == 'LLM' and latency_ms > 5000`.
- Worth trying: *Datasets & Experiments*, *Prompt Playground*, and evaluations with the `arize-phoenix-evals` Python package.

## How it works

Both tools accept OpenTelemetry traces (OTLP over HTTP). `tools/labtrace.py` builds the three spans and sends the same OTLP request to:
- Phoenix: `POST :6006/v1/traces`. Phoenix accepts only protobuf, so `labtrace.py` encodes the protobuf by hand: a few fields, no packages needed.
- Langfuse: `POST :3050/api/public/otel/v1/traces`, authenticated with the project's secret key.

The spans carry two sets of attributes. OpenInference names (`openinference.span.kind`, `llm.model_name`, `llm.token_count.*`, `input.value`…) are what Phoenix reads. `langfuse.*` names (`langfuse.observation.type=generation`, `…usage_details`, `…completion_start_time`…) are what Langfuse reads first. Scores go to `POST /api/public/scores` (Langfuse) and annotations to `POST /v1/trace_annotations` (Phoenix).

A real application would use the tools' SDKs or OpenTelemetry instrumentation (OpenInference instrumentors, the Langfuse SDK) instead. `lab.py` stays dependency-free, which is why it speaks OTLP directly.

**Not traced:** chats in Open WebUI and load tests (`vllm bench serve`, `llama-bench`) don't go through `lab.py`. To trace a chat UI you would put a proxy in between (for example LiteLLM with its Langfuse and Phoenix callbacks). That is not part of this setup.

## Tested

Checked on this machine (Langfuse 4.97, current Phoenix, vLLM 0.35 with `qwen3-0.6b`):
- Langfuse starts with the headless setup (`LANGFUSE_INIT_*`): login and project keys work.
- A `lab.py --trace` run arrives in both tools. In Langfuse the LLM span is a *generation* with model, token usage (`input`/`output`/`total`), completion start time (so time to first token) and the session. Phoenix shows the CHAIN → LLM + EVALUATOR spans.
- Scores and annotations are accepted without errors. Look at them in the UIs: Langfuse 4 runs in "events only" mode, where the old REST endpoints for reading traces and scores answer 404. That is expected; ingestion and `/api/public/v2/observations` work.
- Phoenix turns its own login on when it listens on all interfaces (as in Docker), and then rejects traces with 401. The compose file turns that off (`PHOENIX_ENABLE_AUTH=false`); the ports are bound to 127.0.0.1 only.

If an image can't be pulled later (`cgr.dev/chainguard/minio`, the pinned ClickHouse), compare with Langfuse's current `docker-compose.yml` and set `CLICKHOUSE_VERSION` in `.env`.

## Files

```
docker-compose.yml     Langfuse (web, worker, postgres, clickhouse, redis, minio) + Phoenix, profiles langfuse/phoenix
.env.example           settings; launch.sh copies it to .env and fills in random secrets (.env is git-ignored)
launch.sh              start / status / stop / reset
../tools/labtrace.py   the OTLP exporter used by lab.py --trace
```
