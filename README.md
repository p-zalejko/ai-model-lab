# AI model lab

A local test bench for LLMs. Give a model a task, keep its answer and measure the speed (time to first token, prompt tok/s, generation tok/s). Watch RAM, CPU, VRAM and GPU while it runs. Compare engines and models on the same tasks.

Target machine: a GTX 1650 with 4 GB VRAM (sm_75), 31 GiB RAM and 6 cores.

| | [Proposal 1: llama.cpp + Grafana](proposal-1-llamacpp-grafana/) | [Proposal 2: PolyStrata](proposal-2-polystrata/) | [Proposal 3: vLLM](proposal-3-vllm/) |
|---|---|---|---|
| Engines | Ollama + Open WebUI (daily work), llama.cpp (test bench) | PolyStrata `strata-poly`, built for sm_75 | vLLM (OpenAI-compatible server with batching) |
| Models | **qwen3.5:4b, qwen3.5:9b** | MoE models PolyStrata supports: `qwen36` (default), `gemma4`, `lfm25` | Small safetensors/AWQ models (`models.conf`), qwen3.5-4b/9b as experiments |
| Metrics | Prometheus + Grafana, with exporters for host, GPU and containers, llama.cpp `/metrics`, task results and llama-bench | PolyStrata's Monitor page and `/metrics`, plus optional Prometheus/Grafana with PolyStrata's own dashboard | vLLM `/metrics` (throughput, TTFT/latency percentiles, KV cache) + GPU/host/containers in Grafana; load test with `vllm bench serve` |
| Start | `./launch.sh [model]` or `./launch.sh --chat` | `./launch.sh [family model]` | `./launch.sh [model]` |
| UI | Grafana :3001, Open WebUI :3010, llama.cpp :8090 | Monitor :8180, Open WebUI :3020, Grafana :3021 | vLLM :8280, Grafana :3031, Open WebUI :3030 |

> **Why are qwen3.5:4b/9b only in Proposal 1?** They are dense models. PolyStrata runs only the mixture-of-experts architectures it knows, and it refuses a GGUF of any other architecture. See [docs/MODELS.md](docs/MODELS.md#why-qwen35-is-not-in-proposal-2).

## Layout

```
spec.md, PLAN.md          requirements and design
docs/MODELS.md            how to get the models (Ollama, Hugging Face GGUF, PolyStrata)
docs/USAGE.md             how to use the tools: tasks, runs, comparison, dashboards
tools/lab.py              shared task runner (Python standard library only)
tasks/*.md                sample tasks (code, reasoning, JSON extraction, summary, long prompt)
results/                  answers + metrics from every run (git-ignored)
proposal-1-llamacpp-grafana/
proposal-2-polystrata/
proposal-3-vllm/
```

## Quick start

Only **one** engine should hold the GPU at a time. Stop the other setups first, including `../qwen4-35B-A3B`.

```bash
# Proposal 1
cd proposal-1-llamacpp-grafana
./launch.sh --build qwen3.5-4b                     # checks, builds llama.cpp once (~15-25 min), downloads
                                                   # the model, starts monitoring + llama.cpp
./launch.sh qwen3.5-9b                             # switch model (any name from models.conf or an HF path)
./launch.sh --chat                                 # Ollama + Open WebUI instead of llama.cpp
./launch.sh status | stop
cd .. && tools/lab.py run -e llamacpp -m qwen3.5-9b -t all --no-think --push

# Proposal 2
cd proposal-2-polystrata
./launch.sh --build                                # checks, builds (reuses ../qwen4-35B-A3B's compiled
                                                   # engine if cached), starts; first start downloads the model
./launch.sh gemma4 UD-Q3_K_M --metrics             # other model + Prometheus/Grafana
./launch.sh status | stop
cd .. && tools/lab.py run -e strata -m qwen36 -t all

# Proposal 3
cd proposal-3-vllm
./launch.sh qwen2.5-1.5b-awq                       # checks, pulls vLLM + the model, starts vLLM + monitoring
scripts/bench.sh                                   # load test at concurrency 1/2/4/8, watch Grafana :3031
cd .. && tools/lab.py run -e vllm -m qwen2.5-1.5b-awq -t all     # API key is read from proposal-2-polystrata/.env
```

Then run `tools/lab.py compare`. The full guide is in [docs/USAGE.md](docs/USAGE.md).

## Worth testing in the future

None of these tools are set up here, and none have been tried on this machine. The notes on how well they fit a 4 GB GPU are a first impression, not a test result.

**Inference engines.** `tools/lab.py` can test any of these that serve an OpenAI-compatible API: pass `-e llamacpp --url <server>`.

| Tool | What it is | Why it is interesting here |
|---|---|---|
| [ik_llama.cpp](https://github.com/ikawrakow/ik_llama.cpp) | A llama.cpp fork with faster CPU kernels and extra quantization types | Built for hybrid CPU+GPU and MoE offload, which is the same problem PolyStrata solves |
| [KTransformers](https://github.com/kvcache-ai/ktransformers) | MoE inference with the experts on the CPU and attention on the GPU | A direct alternative to PolyStrata for large MoE models on a small GPU |
| [llama-swap](https://github.com/mostlygeek/llama-swap) | A proxy that starts and stops llama.cpp (or any server) per requested model | Switches models on demand, replacing `switch-model.sh` |
| [SGLang](https://github.com/sgl-project/sglang) | A high-throughput server, an alternative to vLLM | Prefix caching and structured output |
| [ExLlamaV2](https://github.com/turboderp-org/exllamav2) + [TabbyAPI](https://github.com/theroyallab/tabbyAPI) | GPU-only inference in the EXL2 format, with an OpenAI API | Very fast while the whole model fits in VRAM |
| [KoboldCpp](https://github.com/LostRuins/koboldcpp), [llamafile](https://github.com/Mozilla-Ocho/llamafile) | Single-binary builds of llama.cpp | Simple to run. Useful to compare against a plain llama.cpp build |
| [LocalAI](https://github.com/mudler/LocalAI), [LM Studio](https://lmstudio.ai/), [Jan](https://jan.ai/) | Alternatives to Ollama with one API and several backends (LM Studio and Jan are desktop apps) | Day-to-day alternatives to Ollama + Open WebUI |

**Quality and benchmarks.** `tasks/` covers only a few hand-written checks.

| Tool | What it is |
|---|---|
| [promptfoo](https://github.com/promptfoo/promptfoo) | Runs prompts across many models and providers with assertions, including LLM-as-judge, and shows a side-by-side web view. It is the closest grown-up version of `tools/lab.py` |
| [lm-evaluation-harness](https://github.com/EleutherAI/lm-evaluation-harness) | Standard academic benchmarks (MMLU, GSM8K, HellaSwag, …) run against a local OpenAI-compatible server |
| [Inspect](https://github.com/UKGovernmentBEIS/inspect_ai) | An evaluation framework for tasks, agents and tool use, with a log viewer |
| [lighteval](https://github.com/huggingface/lighteval) | Hugging Face's evaluation toolkit |
| [EvalPlus](https://github.com/evalplus/evalplus), [Aider's benchmark](https://github.com/Aider-AI/aider/tree/main/benchmark) | Coding benchmarks: HumanEval+/MBPP+ and Aider's code-editing exercises |
| [GuideLLM](https://github.com/vllm-project/guidellm), [LLMPerf](https://github.com/ray-project/llmperf) | Load and performance tests: throughput and latency under many concurrent requests |
| llama.cpp `llama-perplexity` | Measures how much quality a quantization loses, in the image already built for Proposal 1 |

**Observability.**

| Tool | What it is |
|---|---|
| [Langfuse](https://github.com/langfuse/langfuse), [Arize Phoenix](https://github.com/Arize-ai/phoenix) | Trace every prompt and answer, with latency, token counts, scores and datasets. Self-hosted in Docker |
| [OpenLIT](https://github.com/openlit/openlit) | OpenTelemetry for LLM apps plus GPU metrics. It could feed the existing Prometheus/Grafana |
| [LiteLLM proxy](https://github.com/BerriAI/litellm) | One OpenAI-compatible endpoint in front of Ollama, llama.cpp and PolyStrata, with routing, logging and Prometheus metrics |
| [nvtop](https://github.com/Syllo/nvtop), [btop](https://github.com/aristocratos/btop) | Live GPU and system monitoring in the terminal, with no setup |
