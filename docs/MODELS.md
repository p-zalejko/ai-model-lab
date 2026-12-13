# Getting the models

| Model | Engine | Source | Size (Q4_K_M) | Where it lands |
|---|---|---|---|---|
| qwen3.5:4b | Ollama (P1) | [ollama.com/library/qwen3.5](https://ollama.com/library/qwen3.5) tag `qwen3.5:4b` | ~3.4 GB | `proposal-1-llamacpp-grafana/data/ollama/` |
| qwen3.5:9b | Ollama (P1) | tag `qwen3.5:9b` | ~6.6 GB | same |
| Qwen3.5-4B | llama.cpp (P1) | [unsloth/Qwen3.5-4B-GGUF](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF), file `Qwen3.5-4B-Q4_K_M.gguf` | ~2.7 GB | `proposal-1-llamacpp-grafana/data/models/` |
| Qwen3.5-9B | llama.cpp (P1) | [unsloth/Qwen3.5-9B-GGUF](https://huggingface.co/unsloth/Qwen3.5-9B-GGUF), file `Qwen3.5-9B-Q4_K_M.gguf` | ~5.7 GB | same |
| qwen36 / gemma4 / lfm25 | PolyStrata (P2) | Downloaded by PolyStrata's `setup.sh` on the first start | 11–23 GB | `proposal-2-polystrata/data/polystrata/` |

The sizes are approximate. Check the model pages before downloading. Ollama's tags include the vision projector, which is why they are larger than the bare GGUFs.

## Proposal 1: models.conf

All Proposal 1 models are listed in `proposal-1-llamacpp-grafana/models.conf`, one line each: name, Hugging Face GGUF path, GPU layers and Ollama tag. The scripts take the name. Adding a model is one new line; see [Adding another model](../proposal-1-llamacpp-grafana/README.md#adding-another-model).

## Proposal 1: Ollama

Ollama must be running (profile `chat`):

```bash
cd proposal-1-llamacpp-grafana
docker compose --profile chat up -d ollama
scripts/get-models.sh all --ollama          # pulls the ollama column of models.conf (qwen3.5:4b, qwen3.5:9b)
docker exec p1-ollama ollama list
```

Other tags of the same model, such as `qwen3.5:4b-q8_0`, are listed on the [tags page](https://ollama.com/library/qwen3.5/tags). Pull them with `docker exec p1-ollama ollama pull <tag>`.

## Proposal 1: llama.cpp (GGUF files)

```bash
scripts/get-models.sh all --gguf                       # every model in models.conf, resumable
scripts/get-models.sh qwen3.5-9b --gguf                # one model
scripts/get-models.sh unsloth/Qwen3.5-4B-GGUF/Qwen3.5-4B-Q8_0.gguf   # any file, e.g. another quantization
```

The script downloads `https://huggingface.co/<user>/<repo>/resolve/main/<file>` with `curl -C -` into `data/models/<file>`. If a download is cut off, run it again and it resumes. To keep another quantization, add it to `models.conf` as its own line, such as `qwen3.5-4b-q8`.

Doing it by hand gives the same result:

```bash
curl -L -o data/models/Qwen3.5-4B-Q4_K_M.gguf \
  https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf
```

Or use the Hugging Face CLI:

```bash
hf download unsloth/Qwen3.5-4B-GGUF Qwen3.5-4B-Q4_K_M.gguf --local-dir data/models
```

Before the first download, open the repository's "Files" tab and check the exact file name. If it differs, fix the path in `models.conf`.

**Will it fit in 4 GB of VRAM?**
- The 4b Q4_K_M weights (~2.7 GB) fit, with all layers on the GPU (`ngl` 99 in `models.conf`).
- The 9b weights (~5.7 GB) do not fit. The other layers run on the CPU, so expect several times lower generation speed. `ngl` 20 is a starting point. Find the best value with `scripts/bench.sh qwen3.5-9b -ngl 12,16,20,24`.
- The desktop also runs on this GPU, so keep ~400 MB free.

## Proposal 2: PolyStrata

PolyStrata downloads its models itself. On the first start, the container's entrypoint runs PolyStrata's `setup.sh --family $STRATA_FAMILY --model $STRATA_MODEL --data-dir /data --yes`. That downloads the model and checks its SHA-256, so there is nothing to fetch by hand. To switch model, change `STRATA_FAMILY`/`STRATA_MODEL` in `proposal-2-polystrata/.env` and run `./launch.sh` again.

| `STRATA_FAMILY` | `STRATA_MODEL` | Download | Notes |
|---|---|---|---|
| `qwen36` | `UD-Q3_K_M` (default), `UD-Q2_K_XL`, `UD-Q4_K_M` | ~13–23 GB | Qwen3.6 MoE (`qwen35moe` architecture); the closest relative of qwen3.5 that PolyStrata runs |
| `gemma4` | `UD-Q3_K_M`, `UD-Q2_K_XL`, `UD-Q4_K_M`, `QAT-UD-Q4_K_XL` | ~11–17 GB | Gemma 4 26B-A4B |
| `lfm25` | `UD-Q4_K_XL`, `UD-Q3_K_XL`, `Q8_0`, … | ~11–25 GB | LFM2.5-24B-A2B |

These names come from PolyStrata's README and `docs/AI_REFERENCE.md` on the main branch. The pinned `POLYSTRATA_REF` may not know all of them. If setup rejects a family, set a newer `POLYSTRATA_REF` in `.env` and run `docker compose build strata`.

You already have GGUF files: PolyStrata's setup also accepts `--custom-gguf PATH` and `--gguf-dir DIR`. Pass them through `STRATA_SETUP_EXTRA_ARGS`, with the path under `/data/...`. Setup matches the file to a known family, so it must be one of the architectures above.

### Why qwen3.5 is not in Proposal 2

`qwen3.5:4b` and `qwen3.5:9b` are dense models (GGUF architecture `qwen35`). PolyStrata's engine ships classes only for MoE architectures: `qwen35moe`, `gemma4`, `glm5-next`, `deepseek4`, `lfm2moe`, `kolibri1` and `clover_moe`. Its docs say that "a file of an architecture the engine does not have is refused with its name". Its whole speed trick (experts in RAM, attention on the GPU) has nothing to work with in a dense model. That is why the two qwen3.5 models are compared on Ollama and llama.cpp, and PolyStrata is tested with the small MoE models above. All engines run the same `tasks/`, so the results tables can still be compared side by side.
