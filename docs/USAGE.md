# Using the lab

The workflow is the same for every engine:

1. Start **one** engine (it holds the GPU).
2. Send tasks with `tools/lab.py run`. It saves the answer and its metrics, and can push them to Grafana.
3. Read the answers in `results/*.md`, compare speeds with `tools/lab.py compare`, and watch Grafana while it runs.

## 1. Engines and model names

| Engine (`-e`) | Start | `-m` (model name) | Default URL |
|---|---|---|---|
| `ollama` | `cd proposal-1-llamacpp-grafana && ./launch.sh --chat` | Ollama tag: `qwen3.5:4b`, `qwen3.5:9b` | `http://127.0.0.1:11444` |
| `llamacpp` | `cd proposal-1-llamacpp-grafana && ./launch.sh qwen3.5-4b` | Name from `models.conf`: `qwen3.5-4b`, `qwen3.5-9b`, … | `http://127.0.0.1:8090` |
| `vllm` | `cd proposal-3-vllm && ./launch.sh qwen2.5-1.5b-awq` | Name from `proposal-3-vllm/models.conf` | `http://127.0.0.1:8280` |
| `strata` | `cd proposal-2-polystrata && ./launch.sh` | Family: `qwen36`, `gemma4`, … | `http://127.0.0.1:8180` (key: `$STRATA_API_KEY`) |

To test other models, add a line to `proposal-1-llamacpp-grafana/models.conf`. See [Adding another model](../proposal-1-llamacpp-grafana/README.md#adding-another-model). For Ollama, any pulled tag works as it is.

Override a URL with `--url` or with the variables `LAB_OLLAMA_URL`, `LAB_LLAMACPP_URL`, `LAB_STRATA_URL` and `LAB_VLLM_URL`. The same code can then test a model on **another server**, for example `--url http://gpu-box:8080`. The `--label` text is saved with every result, so you can tell runs apart later.

Switching between engines on this 4 GB GPU:

```bash
# from Ollama to llama.cpp (launch.sh stops the other one of the pair)
proposal-1-llamacpp-grafana/launch.sh qwen3.5-9b

# from Proposal 1 to PolyStrata
proposal-1-llamacpp-grafana/launch.sh stop
proposal-2-polystrata/launch.sh

# what is running
proposal-1-llamacpp-grafana/launch.sh status; proposal-2-polystrata/launch.sh status
```

## 2. Tasks

A task is a Markdown file in `tasks/`. Its front matter is optional:

```markdown
---
max_tokens: 600
expect: def \w+\(          # regex the answer must match (case-insensitive) -> "passed" column
system: You are a terse senior engineer.
---
Prompt text...
```

`tools/lab.py tasks` lists them. The sample tasks are:

| Task | Measures |
|---|---|
| `code-linked-list` | Code generation (generation speed, `def` present) |
| `math-reasoning` | Multi-step arithmetic. The expected answer is 24 |
| `json-extract` | Instruction following / structured output |
| `summarize` | A short summary of a paragraph |
| `long-prompt` | ~400 log lines with a short question. This is the **prompt processing** test |

Add your own by dropping a new `.md` file into `tasks/`.

## 3. Running

```bash
tools/lab.py run -e llamacpp -m qwen3.5-4b -t code-linked-list
tools/lab.py run -e llamacpp -m qwen3.5-4b -t all --no-think --repeat 3 --push
tools/lab.py run -e ollama   -m qwen3.5:9b -t long-prompt,json-extract --push --label "ollama default"
tools/lab.py run -e strata -m qwen36 -t all       # key read from proposal-2-polystrata/.env
tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all --trace      # + traces in Langfuse and Phoenix
```

| Option | Meaning |
|---|---|
| `--no-think` | Turns off Qwen3.5's thinking: `think:false` on Ollama, `chat_template_kwargs.enable_thinking=false` on the OpenAI API. Without it, the thinking tokens count as generated tokens and the answer takes longer |
| `--repeat N` | Runs each task N times. `compare` shows medians |
| `--push` | Sends the metrics to Proposal 1's Pushgateway, which feeds the Grafana "Task runs" row. This works for any engine, PolyStrata included, as long as Proposal 1's monitoring is up |
| `--max-tokens` | Overrides the task's `max_tokens` |
| `--trace [langfuse\|phoenix]` | Sends each run as a trace to Langfuse and Arize Phoenix (both, or the one named). Start them first with `tracing/launch.sh`. `LAB_TRACE=all` turns it on for every run. See [tracing/README.md](../tracing/README.md) |

Each run prints `ttft_s`, `prompt_tps`, `gen_tps`, `completion_tokens`, `total_s` and `passed`, and it writes two things:
- `results/<time>_<engine>_<model>_<task>.md`, with the metrics, the prompt, the reasoning (if any) and the answer, so you can **check the result**.
- One line in `results/results.jsonl`.

Where the numbers come from (`source` in the record):
- `engine`: from the engine's own timings. llama.cpp and PolyStrata send `timings`, and Ollama sends `eval_count/eval_duration`.
- `client`: when the server sends no timings, generation speed is estimated as completion tokens / (total time − TTFT).

## 4. Comparing

```bash
tools/lab.py compare
tools/lab.py compare --task long-prompt
```

```
task                   engine    model            runs  ttft s   pp t/s  tg t/s  tokens  pass
----------------------------------------------------------------------------------------------
code-linked-list       llamacpp  qwen3.5-4b          3    0.21    850.0    45.0     310   3/3
code-linked-list       ollama    qwen3.5:4b          3    ...
```

(The numbers above only show the format. They are not measured.)

## 5. Synthetic benchmark (llama-bench, Proposal 1)

`llama-bench` measures the raw speed of prompt processing (`pp`) and generation (`tg`) without the server, and it can sweep settings:

```bash
cd proposal-1-llamacpp-grafana
scripts/bench.sh qwen3.5-4b                  # pp512 + tg128, 3 repetitions
scripts/bench.sh qwen3.5-9b -ngl 12,16,20,24 # find the best GPU layer count for 9b
scripts/bench.sh qwen3.5-4b -p 4096 -n 256   # longer prompt
```

The script stops the llama.cpp server first, because llama-bench needs the GPU. It saves `results/bench/*.json` and pushes the results to Grafana (row "llama-bench"). Start the server again afterwards with `scripts/switch-model.sh`.

## 6. Dashboards

**Proposal 1, Grafana: http://localhost:3001** (admin/admin, change it in `.env`). The home dashboard "AI Model Lab" has these rows:

| Row | Shows | Source |
|---|---|---|
| llama.cpp server | Live generation and prompt tok/s, requests, tokens | llama.cpp `/metrics`, labelled with the model by `switch-model.sh` |
| Task runs | Generation tok/s, prompt tok/s and TTFT per engine/model/task, plus a table of everything | `tools/lab.py --push` → Pushgateway |
| llama-bench | pp/tg tok/s per model and `ngl` | `scripts/bench.sh` → Pushgateway |
| GPU | Utilization, VRAM used/total, temperature, power | nvidia_gpu_exporter |
| Host | CPU, RAM, swap, load, disk reads (paging the model from the NVMe shows up here) | node-exporter |
| Containers | RAM and CPU per container (`p1-*`, `p2-*`) | cAdvisor |

Ollama has no Prometheus endpoint, so its speed appears only through `lab.py --push`. Its memory and CPU appear in the Containers row.

**Proposal 3, vLLM: http://localhost:3031** (dashboard "vLLM Lab"). It shows throughput, both summed over requests and per request, TTFT, inter-token and end-to-end latency percentiles, KV cache use, prefix cache hits and preemptions. It also has GPU, host and container rows. `proposal-3-vllm/scripts/bench.sh` runs a load test at several concurrency levels. See [proposal-3-vllm/README.md](../proposal-3-vllm/README.md#monitoring).

**Proposal 2, PolyStrata:**
- http://localhost:8180 is PolyStrata's Monitor page: the active model, GPU/CPU/RAM and the request log (turn it on in the Requests tab).
- `./launch.sh --metrics` also starts Prometheus (:9190) and Grafana (:3021) with PolyStrata's own dashboard "Strata (and vLLM)". It shows `vllm:*` request and latency metrics and `strata:*` engine, GPU and RAM metrics.
- Prometheus at :9190 holds only PolyStrata's own metrics. For host, GPU and per-container graphs while PolyStrata runs, keep Proposal 1's monitoring up (`docker compose up -d` in proposal 1): the exporters and cAdvisor see every container.

**Tracing, any proposal: Langfuse http://localhost:3050, Phoenix http://localhost:6006.** These show single runs rather than graphs over time: the prompt, the answer and reasoning, tokens, time to first token, speed and the pass/fail check. Runs of one `lab.py` command are grouped as a session. Start with `tracing/launch.sh`, then use `lab.py run ... --trace`. See [tracing/README.md](../tracing/README.md).

## 7. Recording results

When a run is worth keeping, copy the `compare` line into the results table in the proposal's README, together with the settings (quant, `ngl`, context, `--no-think`). `results/` itself is git-ignored.
