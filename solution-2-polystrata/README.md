# Solution 2: PolyStrata (strata-poly) for the GTX 1650 (sm_75)

[PolyStrata](https://github.com/simplexai-labs/PolyStrata) runs mixture-of-experts models with the experts in RAM and only a small part of the model on the GPU. That suits a 4 GB card. This folder builds its engine for sm_75 and runs it in Docker. **Monitoring comes from PolyStrata itself.**

It is based on the working setup in `../qwen4-35B-A3B` (23.8 tok/s with Qwen4-35B-A3B on this laptop, 2026-12-09). The `strata/` folder there is copied here unchanged.

## What runs

| Service | Container | Port (localhost) | Profile |
|---|---|---|---|
| PolyStrata API + Monitor page | `p2-strata` | 8180 | always |
| Open WebUI (connected to Strata) | `p2-open-webui` | 3020 | `chat` |
| Prometheus (scrapes `/metrics`) | `p2-prometheus` | 9190 | `metrics` |
| Grafana with PolyStrata's dashboard | `p2-grafana` | 3021 | `metrics` |

The ports and names differ from `../qwen4-35B-A3B` (whose container `strata` uses :8080), so both projects can stay installed side by side. They share the GPU, so run only one model at a time.

## Models

PolyStrata runs only the MoE architectures it knows, so **qwen3.5:4b and qwen3.5:9b (dense) cannot run here**. They are tested in Solution 1 (the reason is in [../docs/MODELS.md](../docs/MODELS.md#why-qwen35-is-not-in-solution-2)). The defaults are PolyStrata's smallest models that fit this laptop:

| `STRATA_FAMILY` | `STRATA_MODEL` | Download |
|---|---|---|
| `qwen36` (default) | `UD-Q3_K_M` | ~13 GB |
| `gemma4` | `UD-Q3_K_M` | ~11 GB |
| `lfm25` | `UD-Q4_K_XL` | ~11 GB |

The model is downloaded by PolyStrata's `setup.sh` on the first start. Nothing needs fetching by hand.

## First start

```bash
cd solution-2-polystrata

# 1-2. Stop other engines (Ollama, llama.cpp, ../qwen4-35B-A3B's strata), then build and start.
#      Same Dockerfile and args as ../qwen4-35B-A3B, so BuildKit reuses the compiled engine from
#      its cache (seconds). Without that cache: 10-30 min, no GPU needed for the build.
./launch.sh --build          # checks, creates .env with a random API key, builds, starts, follows the log
#    first start: setup downloads the model into data/polystrata/ (the 2nd file has no progress line)
#    wait for: ready: http://127.0.0.1:8080/v1   (inside the container; the host port is 8180)

# 3. Check it answers
source .env
curl -s http://127.0.0.1:8180/v1/models -H "Authorization: Bearer $STRATA_API_KEY"

# 4. Run the lab tasks
cd .. && tools/lab.py run -e strata -m "$STRATA_FAMILY" -t all --repeat 3   # key read from .env by lab.py
tools/lab.py compare
```

Switching model: `./launch.sh gemma4 UD-Q3_K_M` saves the family and model to `.env`, then restarts (editing `.env` and running `./launch.sh` does the same). The new model is downloaded, and the old one stays in `data/polystrata/models/`.

`launch.sh` options:

```bash
./launch.sh                      # start with the model in .env and follow the log (Ctrl+C stops following only)
./launch.sh qwen36 UD-Q2_K_XL    # other family/model
./launch.sh --metrics --chat     # also Prometheus/Grafana and Open WebUI
./launch.sh --trace              # also Langfuse :3050 and Phoenix :6006 (../tracing); --trace=phoenix for one
./launch.sh --no-logs            # do not follow the log
./launch.sh status | stop
```

## Monitoring (provided by PolyStrata)

| What | Where |
|---|---|
| **Monitor page**: active model, GPU/CPU/RAM use, request log (Requests tab, switch it on), settings (About) | http://localhost:8180 |
| **Per-request timings**: `prompt_per_second`, `predicted_per_second`, MTP draft counts in every `/v1/chat/completions` answer | `tools/lab.py` records them (`source: engine`) |
| **`/metrics`**: Prometheus text with vLLM names (`vllm:generation_tokens_total`, `vllm:time_to_first_token_seconds`, …) and `strata:*` (`strata:live_tok_s`, `strata:gpu_mem_used_bytes`, `strata:ram_used_bytes`, …). It needs the API key as a bearer token | `curl -s localhost:8180/metrics -H "Authorization: Bearer $STRATA_API_KEY"` |
| **History in Grafana**: `./launch.sh --metrics` downloads PolyStrata's own `docs/monitoring/grafana-strata.json` (`scripts/fetch-dashboard.sh`), then starts Prometheus and Grafana | http://localhost:3021 → Dashboards → PolyStrata → "Strata (and vLLM)" |
| **Built-in benchmark** (prompt processing and generation tok/s, memory) | `docker exec -it p2-strata bash -c 'cd /opt/PolyStrata && terminal/.venv/bin/python polystrata.py benchmark --model "$MODEL" --prompt-tokens 6000'` |

To see these results next to Solution 1's, also pass `--push` to `lab.py` while Solution 1's monitoring runs. The Grafana "Task runs" row there then shows PolyStrata's runs beside Ollama and llama.cpp.

## Tracing (Langfuse + Arize Phoenix)

Grafana shows the engine over time: throughput, latency, GPU, RAM. [Langfuse and Arize Phoenix](../tracing/) show each run on its own: the prompt, the answer and reasoning, the model, tokens, time to first token, tok/s and the task's pass/fail check. Runs of one `lab.py` command are grouped as a session, so `--repeat 3` or `-t all` can be read side by side. Both tools run in Docker, use no GPU and are shared by all three solutions.

```bash
./launch.sh --trace                              # PolyStrata + Langfuse + Phoenix (--trace=phoenix for one)
cd .. && tools/lab.py run -e strata -m qwen36 -t all --trace
```

| Tool | URL | What to open |
|---|---|---|
| Langfuse | http://localhost:3050 (login: `../tracing/launch.sh status`) | *Traces* (filter by tag `engine:…`, `model:…`, `fail`), *Sessions*, *Generations*, scores `expect`, `gen_tps`, `prompt_tps`, `ttft_s` |
| Phoenix | http://localhost:6006 | Project `ai-model-lab`: spans, traces and sessions; annotations `expect` and `gen_tps` |

The speeds in the traces come from PolyStrata's own `timings` (`source: engine`). PolyStrata's Monitor page also has a request log; the traces add the answer, the pass/fail check and the history across runs and models, next to the traces of Solutions 1 and 3. Not traced: chats in Open WebUI and PolyStrata's built-in benchmark, which don't go through `lab.py`.

`launch.sh stop` leaves tracing running; stop it with `../tracing/launch.sh stop`. Details, and what is still unverified, are in [tracing/README.md](../tracing/README.md).

## Files

| File | Purpose |
|---|---|
| `strata/Dockerfile`, `entrypoint.sh`, `set-engine-args.py` | Copied from `../qwen4-35B-A3B/strata`: compiles `strata-poly` for sm_75, runs `setup.sh` non-interactively, applies `STRATA_ENGINE_ARGS`, starts the server with `--engine strata` |
| `docker-compose.yml` | `strata` plus the optional `chat` and `metrics` profiles. The image tag is `polystrata:sm75-<POLYSTRATA_REF>` |
| `.env.example` | API key, PolyStrata ref, family/model/context, engine flags, Grafana login |
| `launch.sh` | `stop`, `status`, family/model arguments. Checks the driver, CDI, `.env`, the image, other GPU containers, port 8180, RAM and VRAM. Writes `data/strata-api-key` for Prometheus. Starts the service |
| `prometheus/prometheus.yml` | Scrapes `strata:8080/metrics` with the bearer key file, following PolyStrata's `docs/monitoring/prometheus.yml` |
| `scripts/fetch-dashboard.sh` | Downloads PolyStrata's dashboard for the pinned ref (falling back to main) and sets its datasource |

## Engine flags (`STRATA_ENGINE_ARGS`)

The default is `--kv q8_0 --ram-experts-mib -1 --conversation-cache-mib 0 --threads 6 --vram-reserve-mib 512`. It is the `../qwen4-35B-A3B` setting without `--tail-skip 4 --defer-rank 4`, which were tuned for qwen4. Add those two back to try for more speed (their quality cost hasn't been measured). The flag meanings and the troubleshooting table are in `../qwen4-35B-A3B/README.md`, and they apply unchanged. Keep `--vram-reserve-mib 512`: without it the desktop, which runs on the same GPU, froze.

## Results

Fill this in after the first runs. Settings: context 16384, default flags, medians of 3 runs.

| Family | Model | TTFT (s) | Prompt tok/s (`long-prompt`) | Gen tok/s (`code-linked-list`) | VRAM | RAM | Tasks passed |
|---|---|---|---|---|---|---|---|
| qwen36 | UD-Q3_K_M | | | | | | |
| gemma4 | UD-Q3_K_M | | | | | | |

## Verify on the first run (not tested yet)

- **`POLYSTRATA_REF=v0.2.20-poly.12` must know `qwen36`/`gemma4`.** If setup says the family is unknown, set a newer tag in `.env` and run `docker compose build strata` (this time it is a full compile).
- **`/metrics` and the dashboard.** These come from PolyStrata's main-branch docs. If `/metrics` returns 404 on the pinned ref, the Monitor page and the per-request timings still work.
- **Model names in `/v1/models`.** `lab.py -m` sends the family name, the same way `../qwen4-35B-A3B` used `"model":"qwen4"`. If the server wants another id, use the one `/v1/models` lists.

## Stop and clean up

```bash
docker compose --profile chat --profile metrics stop         # data kept
docker compose --profile chat --profile metrics down -v      # remove containers + Prometheus/Grafana data
sudo rm -rf data/polystrata/models/<family>*                 # models (written as root by the container)
```
