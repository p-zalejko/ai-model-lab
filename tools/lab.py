#!/usr/bin/env python3
"""AI model lab: give a model a task, keep the answer, measure speed.

Standard library only. Works against:
  ollama    native API  (/api/chat, NDJSON stream with eval_count/eval_duration)
  llamacpp  OpenAI API  (/v1/chat/completions, SSE stream, "timings" in the last chunk)
  strata    OpenAI API  (PolyStrata, same as llamacpp; needs an API key)
  vllm      OpenAI API  (no "timings": speed is measured on the client, from usage + stream timing)

Examples:
  tools/lab.py tasks
  tools/lab.py run -e llamacpp -m qwen3.5-4b -t code-linked-list --no-think
  tools/lab.py run -e ollama   -m qwen3.5:9b -t all --repeat 3 --push
  tools/lab.py run -e vllm     -m qwen2.5-1.5b-awq -t all --trace      # + Langfuse/Phoenix (tracing/)
  tools/lab.py compare
  tools/lab.py push-bench results/bench/2026-12-11_qwen3.5-4b.json --model qwen3.5-4b

Every run writes results/<time>_<engine>_<model>_<task>.md (prompt, answer, metrics)
and appends one JSON line to results/results.jsonl.
"""
import argparse
import base64
import datetime as dt
import json
import os
import re
import statistics
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import labtrace

ROOT = Path(__file__).resolve().parent.parent
TASKS_DIR = ROOT / "tasks"
RESULTS_DIR = ROOT / "results"

# Default ports of the solutions' compose files. Override with --url or the env vars.
ENGINES = {
    "ollama":   {"url": os.environ.get("LAB_OLLAMA_URL", "http://127.0.0.1:11444"), "api": "ollama"},
    "llamacpp": {"url": os.environ.get("LAB_LLAMACPP_URL", "http://127.0.0.1:8090"), "api": "openai"},
    "strata":   {"url": os.environ.get("LAB_STRATA_URL", "http://127.0.0.1:8180"), "api": "openai"},
    "vllm":     {"url": os.environ.get("LAB_VLLM_URL", "http://127.0.0.1:8280"), "api": "openai"},
}
PUSHGATEWAY = os.environ.get("LAB_PUSHGATEWAY", "http://127.0.0.1:9091")
STRATA_ENV_FILE = ROOT / "solution-2-polystrata" / ".env"


def strata_api_key():
    """PolyStrata's key: $STRATA_API_KEY if exported, else read from solution-2-polystrata/.env.
    (A plain "source .env" does not export variables, so child processes like this one miss them.)"""
    key = os.environ.get("STRATA_API_KEY")
    if key:
        return key
    if STRATA_ENV_FILE.exists():
        for line in STRATA_ENV_FILE.read_text().splitlines():
            if line.startswith("STRATA_API_KEY="):
                return line.split("=", 1)[1].strip().strip('"').strip("'") or None
    return None


# ---------------------------------------------------------------- tasks

def load_task(name):
    """A task is tasks/<name>.md, with optional front matter:
    ---
    max_tokens: 512
    expect: regex the answer must match (case-insensitive), for a quick pass/fail
    system: optional system prompt
    ---
    prompt text...
    """
    path = TASKS_DIR / f"{name}.md"
    if not path.exists():
        sys.exit(f"unknown task {name!r}; see: tools/lab.py tasks")
    text = path.read_text()
    meta = {}
    m = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if m:
        for line in m.group(1).splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                meta[k.strip()] = v.strip()
        text = text[m.end():]
    return {"name": name, "prompt": text.strip(), **meta}


def task_names():
    return sorted(p.stem for p in TASKS_DIR.glob("*.md"))


# ---------------------------------------------------------------- engines

class RequestRejected(Exception):
    """The engine refused this one request (HTTP 400/413/422, e.g. prompt longer than the context).
    The run skips the task and goes on; other errors (engine down, bad key) still stop it."""


def _post_stream(url, body, headers, timeout):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", **headers})
    try:
        return urllib.request.urlopen(req, timeout=timeout)
    except urllib.error.HTTPError as e:
        hint = ""
        if e.code == 401:
            hint = ("\n  -> wrong or missing API key. lab.py sent "
                    + ("a key" if headers.get("Authorization") else "NO key")
                    + ". Pass --api-key, or check STRATA_API_KEY in solution-2-polystrata/.env;"
                    "\n     if you changed the key after starting, restart: solution-2-polystrata/launch.sh")
        detail = e.read().decode(errors='replace')[:500]
        if e.code in (400, 413, 422):
            raise RequestRejected(f"HTTP {e.code}: {detail}")
        sys.exit(f"HTTP {e.code} from {url}: {detail}{hint}")
    except urllib.error.URLError as e:
        sys.exit(f"cannot reach {url}: {e.reason}  (is the engine running?)")


def run_ollama(base, model, messages, max_tokens, no_think, timeout, **_):
    body = {"model": model, "messages": messages, "stream": True,
            "options": {"num_predict": max_tokens}}
    if no_think:
        body["think"] = False
    t0 = time.perf_counter()
    ttft, answer, reasoning, final = None, [], [], {}
    with _post_stream(f"{base}/api/chat", body, {}, timeout) as resp:
        for raw in resp:
            line = raw.strip()
            if not line:
                continue
            chunk = json.loads(line)
            if "error" in chunk:
                sys.exit(f"ollama error: {chunk['error']}")
            msg = chunk.get("message", {})
            piece, think = msg.get("content", ""), msg.get("thinking", "")
            if (piece or think) and ttft is None:
                ttft = time.perf_counter() - t0
            answer.append(piece)
            reasoning.append(think)
            if chunk.get("done"):
                final = chunk
    total = time.perf_counter() - t0
    ns = 1e9
    m = {
        "ttft_s": ttft, "total_s": total,
        "prompt_tokens": final.get("prompt_eval_count"),
        "completion_tokens": final.get("eval_count"),
        "load_s": final.get("load_duration", 0) / ns,
    }
    if final.get("prompt_eval_duration"):
        m["prompt_tps"] = final["prompt_eval_count"] / (final["prompt_eval_duration"] / ns)
    if final.get("eval_duration"):
        m["gen_tps"] = final["eval_count"] / (final["eval_duration"] / ns)
    m["source"] = "engine"
    return "".join(answer), "".join(reasoning), m


def run_openai(base, model, messages, max_tokens, no_think, timeout, api_key=None, **_):
    body = {"model": model, "messages": messages, "stream": True, "max_tokens": max_tokens,
            "stream_options": {"include_usage": True}}
    if no_think:
        # llama.cpp (and Qwen chat templates) read this; servers that don't know it ignore it
        body["chat_template_kwargs"] = {"enable_thinking": False}
    headers = {"Authorization": f"Bearer {api_key}"} if api_key else {}
    t0 = time.perf_counter()
    ttft, answer, reasoning, usage, timings, n_chunks = None, [], [], {}, {}, 0
    with _post_stream(f"{base}/v1/chat/completions", body, headers, timeout) as resp:
        for raw in resp:
            line = raw.decode(errors="replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            chunk = json.loads(data)
            for choice in chunk.get("choices", []):
                delta = choice.get("delta", {})
                piece = delta.get("content") or ""
                think = delta.get("reasoning_content") or delta.get("reasoning") or ""
                if piece or think:
                    n_chunks += 1
                    if ttft is None:
                        ttft = time.perf_counter() - t0
                answer.append(piece)
                reasoning.append(think)
            usage = chunk.get("usage") or usage
            timings = chunk.get("timings") or timings
    total = time.perf_counter() - t0
    m = {"ttft_s": ttft, "total_s": total,
         "prompt_tokens": usage.get("prompt_tokens") or timings.get("prompt_n"),
         "completion_tokens": usage.get("completion_tokens") or timings.get("predicted_n") or n_chunks}
    if timings.get("predicted_per_second"):
        # llama.cpp and PolyStrata report their own timings: more exact than the client clock
        m["prompt_tps"] = timings.get("prompt_per_second")
        m["gen_tps"] = timings["predicted_per_second"]
        if timings.get("draft_n") is not None:
            m["draft_n"], m["draft_accepted"] = timings.get("draft_n"), timings.get("draft_n_accepted")
        m["source"] = "engine"
    else:
        # Client-side estimate: generated tokens over the time after the first token
        if ttft and m["completion_tokens"] and total > ttft:
            m["gen_tps"] = m["completion_tokens"] / (total - ttft)
        if ttft and m["prompt_tokens"]:
            m["prompt_tps"] = m["prompt_tokens"] / ttft
        m["source"] = "client"
    return "".join(answer), "".join(reasoning), m


RUNNERS = {"ollama": run_ollama, "openai": run_openai}


# ---------------------------------------------------------------- pushgateway

def _label_path(labels):
    # base64url label values: model names contain ':', '.' and sometimes '/'
    parts = []
    for k, v in labels.items():
        enc = base64.urlsafe_b64encode(str(v).encode()).decode().rstrip("=") or "="
        parts.append(f"{k}@base64/{enc}")
    return "/".join(parts)


def push(job, labels, metrics, url):
    """PUT replaces the group (job + labels), so the latest run of a task wins."""
    lines = []
    for name, (value, help_text) in metrics.items():
        if value is None:
            continue
        lines += [f"# HELP {name} {help_text}", f"# TYPE {name} gauge", f"{name} {float(value)}"]
    if not lines:
        return
    target = f"{url}/metrics/job/{job}/{_label_path(labels)}"
    req = urllib.request.Request(target, data=("\n".join(lines) + "\n").encode(), method="PUT")
    try:
        urllib.request.urlopen(req, timeout=10).read()
    except (urllib.error.URLError, OSError) as e:
        print(f"  ! push to {url} failed: {e}  (is Solution 1's pushgateway running?)", file=sys.stderr)


# ---------------------------------------------------------------- commands

def slug(s):
    return re.sub(r"[^A-Za-z0-9._-]+", "-", s).strip("-")


def cmd_tasks(_):
    for name in task_names():
        t = load_task(name)
        first = t["prompt"].splitlines()[0][:70]
        print(f"{name:24} max_tokens={t.get('max_tokens', '-'):>5}  {first}")


def cmd_run(a):
    eng = ENGINES[a.engine]
    base = (a.url or eng["url"]).rstrip("/")
    api_key = a.api_key or (strata_api_key() if a.engine == "strata" else None)
    if a.engine == "strata" and not api_key:
        sys.exit(f"no PolyStrata API key: set STRATA_API_KEY in {STRATA_ENV_FILE} or pass --api-key")
    names = task_names() if a.task == "all" else a.task.split(",")
    RESULTS_DIR.mkdir(exist_ok=True)
    tracer = None
    targets = labtrace.parse_targets(a.trace)
    if targets:
        session = f"lab-{dt.datetime.now():%Y%m%d-%H%M%S}-{a.engine}-{slug(a.model)}"
        tracer = labtrace.Tracer(targets, session)

    skipped = []
    for name in names:
        task = load_task(name)
        messages = ([{"role": "system", "content": task["system"]}] if task.get("system") else []) \
            + [{"role": "user", "content": task["prompt"]}]
        max_tokens = a.max_tokens or int(task.get("max_tokens", 512))
        for i in range(a.repeat):
            print(f"== {a.engine} / {a.model} / {name}  (run {i + 1}/{a.repeat})", flush=True)
            start_ns = time.time_ns()
            try:
                answer, reasoning, m = RUNNERS[eng["api"]](
                    base, a.model, messages, max_tokens, a.no_think, a.timeout, api_key=api_key)
            except RequestRejected as e:
                msg = str(e)
                if re.search(r"context length|context window|maximum context|too long|exceeds", msg, re.I):
                    msg += ("\n     -> the prompt does not fit the model's context. Start the engine with a longer"
                            " context, or use a shorter task (long-prompt-4k)")
                print(f"  ! skipped {name}: {msg}", file=sys.stderr)
                skipped.append(name)
                break       # the repeats would be rejected the same way
            end_ns = time.time_ns()
            passed = None
            if task.get("expect"):
                passed = bool(re.search(task["expect"], answer, re.I | re.S))
            stamp = dt.datetime.now().strftime("%Y-%m-%d_%H%M%S")
            rec = {"time": stamp, "engine": a.engine, "model": a.model, "task": name,
                   "no_think": a.no_think, "max_tokens": max_tokens, "passed": passed,
                   "label": a.label, **m}
            fmt = lambda v: f"{v:.2f}" if isinstance(v, float) else str(v)
            print("   " + "  ".join(f"{k}={fmt(rec[k])}" for k in
                  ("ttft_s", "prompt_tps", "gen_tps", "completion_tokens", "total_s", "passed") if k in rec))

            md = RESULTS_DIR / f"{stamp}_{a.engine}_{slug(a.model)}_{name}_r{i + 1}.md"
            md.write_text(
                f"# {name} — {a.engine} / {a.model}\n\n"
                f"```json\n{json.dumps(rec, indent=2)}\n```\n\n"
                f"## Prompt\n\n{task['prompt']}\n\n"
                + (f"## Reasoning\n\n{reasoning}\n\n" if reasoning.strip() else "")
                + f"## Answer\n\n{answer}\n")
            rec["file"] = str(md.relative_to(ROOT))
            with open(RESULTS_DIR / "results.jsonl", "a") as f:
                f.write(json.dumps(rec) + "\n")

            if a.push:
                push("lab_task", {"engine": a.engine, "model": a.model, "task": name}, {
                    "lab_task_gen_tokens_per_second": (m.get("gen_tps"), "Generation speed of the last run"),
                    "lab_task_prompt_tokens_per_second": (m.get("prompt_tps"), "Prompt processing speed"),
                    "lab_task_ttft_seconds": (m.get("ttft_s"), "Time to first token"),
                    "lab_task_duration_seconds": (m.get("total_s"), "Wall time of the request"),
                    "lab_task_completion_tokens": (m.get("completion_tokens"), "Generated tokens"),
                    "lab_task_prompt_tokens": (m.get("prompt_tokens"), "Prompt tokens"),
                    "lab_task_passed": (None if passed is None else int(passed), "1 if the answer matched 'expect'"),
                    "lab_task_last_run_timestamp_seconds": (time.time(), "When the run finished"),
                }, a.pushgateway)
            if tracer:
                tracer.send({"engine": a.engine, "model": a.model, "task": name, "run": i + 1,
                             "prompt": task["prompt"], "messages": messages, "answer": answer,
                             "reasoning": reasoning, "metrics": m, "passed": passed,
                             "expect": task.get("expect"), "no_think": a.no_think,
                             "max_tokens": max_tokens, "label": a.label, "file": rec["file"],
                             "start_ns": start_ns, "end_ns": end_ns})
            print(f"   -> {md.relative_to(ROOT)}")

    if skipped:
        print(f"\nskipped (rejected by the engine): {', '.join(skipped)}", file=sys.stderr)


def cmd_compare(a):
    path = RESULTS_DIR / "results.jsonl"
    if not path.exists():
        sys.exit("no results yet; run: tools/lab.py run ...")
    groups = {}
    for line in path.read_text().splitlines():
        r = json.loads(line)
        if a.task and r["task"] != a.task:
            continue
        groups.setdefault((r["task"], r["engine"], r["model"]), []).append(r)

    def med(rows, k):
        vals = [r[k] for r in rows if isinstance(r.get(k), (int, float))]
        return statistics.median(vals) if vals else None

    hdr = f"{'task':22} {'engine':9} {'model':16} {'runs':>4} {'ttft s':>7} {'pp t/s':>8} {'tg t/s':>7} {'tokens':>7} {'pass':>5}"
    print(hdr + "\n" + "-" * len(hdr))
    for (task, eng, model), rows in sorted(groups.items()):
        p = [r["passed"] for r in rows if r.get("passed") is not None]
        cells = [med(rows, k) for k in ("ttft_s", "prompt_tps", "gen_tps", "completion_tokens")]
        f = lambda v, w, d=1: f"{v:{w}.{d}f}" if v is not None else f"{'-':>{w}}"
        print(f"{task:22} {eng:9} {model:16} {len(rows):>4} {f(cells[0], 7, 2)} {f(cells[1], 8)} "
              f"{f(cells[2], 7)} {f(cells[3], 7, 0)} {(f'{sum(p)}/{len(p)}' if p else '-'):>5}")
    print("\nmedians over runs; pp = prompt processing, tg = generation")


def cmd_push_bench(a):
    """Push llama-bench JSON (-o json) to the Pushgateway: one gauge per test (pp512, tg128...)."""
    rows = json.loads(Path(a.file).read_text())
    for r in rows:
        n_p, n_g = r.get("n_prompt", 0), r.get("n_gen", 0)
        test = f"pp{n_p}" if n_p and not n_g else f"tg{n_g}" if n_g and not n_p else f"pp{n_p}+tg{n_g}"
        labels = {"model": a.model, "test": test, "ngl": r.get("n_gpu_layers", "")}
        push("lab_bench", labels, {
            "lab_bench_tokens_per_second": (r.get("avg_ts"), "llama-bench average tokens/s"),
            "lab_bench_tokens_per_second_stddev": (r.get("stddev_ts"), "llama-bench stddev tokens/s"),
        }, a.pushgateway)
        print(f"{a.model:16} {test:12} ngl={labels['ngl']:<3} {r.get('avg_ts', 0):8.2f} ± {r.get('stddev_ts', 0):.2f} t/s")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("tasks", help="list tasks in tasks/").set_defaults(fn=cmd_tasks)

    r = sub.add_parser("run", help="send a task to a model")
    r.add_argument("-e", "--engine", choices=ENGINES, required=True)
    r.add_argument("-m", "--model", required=True,
                   help="ollama: tag (qwen3.5:4b); llamacpp: alias (qwen3.5-4b); strata: family (qwen36); vllm: served name")
    r.add_argument("-t", "--task", required=True, help="task name, comma list, or 'all'")
    r.add_argument("--repeat", type=int, default=1)
    r.add_argument("--max-tokens", type=int, help="override the task's max_tokens")
    r.add_argument("--no-think", action="store_true", help="turn off Qwen3.5 thinking")
    r.add_argument("--url", help="engine base URL (default per engine, see ENGINES)")
    r.add_argument("--api-key", help="bearer key (strata: $STRATA_API_KEY, else read from solution-2-polystrata/.env)")
    r.add_argument("--label", help="free text saved with the result, e.g. 'ngl=20 ctx=8k'")
    r.add_argument("--timeout", type=float, default=900)
    r.add_argument("--push", action="store_true", help="push metrics to the Pushgateway (Solution 1)")
    r.add_argument("--pushgateway", default=PUSHGATEWAY)
    r.add_argument("--trace", nargs="?", const="all", default=os.environ.get("LAB_TRACE"),
                   metavar="TARGETS",
                   help="send each run as a trace to Langfuse and Phoenix (tracing/ stack); "
                        "--trace langfuse or --trace phoenix for one. Default: $LAB_TRACE")
    r.set_defaults(fn=cmd_run)

    c = sub.add_parser("compare", help="table of median results per task/engine/model")
    c.add_argument("--task")
    c.set_defaults(fn=cmd_compare)

    b = sub.add_parser("push-bench", help="push llama-bench JSON to the Pushgateway")
    b.add_argument("file")
    b.add_argument("--model", required=True)
    b.add_argument("--pushgateway", default=PUSHGATEWAY)
    b.set_defaults(fn=cmd_push_bench)

    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
