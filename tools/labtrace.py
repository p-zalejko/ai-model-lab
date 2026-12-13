"""Send lab.py runs as traces to Langfuse and Arize Phoenix (tracing/ stack). Standard library only.

One trace per run:
    lab-task <task>            root span: task prompt in, answer out, engine/model/task as tags
    ├── <engine> chat          LLM span: messages, model, token counts, time to first token, speeds
    └── check expect           evaluator span (only for tasks with 'expect'): regex and pass/fail

Both tools take OpenTelemetry (OTLP over HTTP). Phoenix accepts only protobuf, so this module
encodes the OTLP ExportTraceServiceRequest by hand (a few protobuf fields, no dependencies) and
sends the same bytes to both. Attributes follow two conventions at once:
  - OpenInference (openinference.*, llm.*, input.value...): what Phoenix reads
  - langfuse.*: what Langfuse reads first (it also understands OpenInference as a fallback)
The pass/fail check and the speeds are also sent as scores (Langfuse) and annotations (Phoenix),
so they can be filtered and charted there.
"""
import base64
import datetime as dt
import json
import os
import secrets
import struct
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TRACING_ENV = ROOT / "tracing" / ".env"
PROJECT = "ai-model-lab"          # Phoenix project name; Langfuse project id default
TARGETS = ("langfuse", "phoenix")


def read_env_file(path, key):
    """Value of KEY=... in a .env file (a plain 'source .env' does not export it to child processes)."""
    if path.exists():
        for line in path.read_text().splitlines():
            if line.startswith(f"{key}="):
                return line.split("=", 1)[1].strip().strip('"').strip("'") or None
    return None


def setting(env_name, file_key=None, default=None):
    return os.environ.get(env_name) or read_env_file(TRACING_ENV, file_key or env_name) or default


# ---------------------------------------------------------------- minimal protobuf / OTLP encoder

def _varint(n):
    n &= (1 << 64) - 1                      # int64 two's complement
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _key(field, wire):
    return _varint(field << 3 | wire)


def _len(field, data):
    return _key(field, 2) + _varint(len(data)) + data


def _str(field, s):
    return _len(field, s.encode())


def _uint(field, n):
    return _key(field, 0) + _varint(n)


def _fixed64(field, n):
    return _key(field, 1) + struct.pack("<Q", n)


def _any_value(v):
    # opentelemetry.proto.common.v1.AnyValue
    if isinstance(v, bool):
        return _uint(2, int(v))
    if isinstance(v, int):
        return _uint(3, v)
    if isinstance(v, float):
        return _key(4, 1) + struct.pack("<d", v)
    if isinstance(v, (list, tuple)):
        return _len(5, b"".join(_len(1, _any_value(x)) for x in v))     # ArrayValue
    return _str(1, str(v))


def _attrs(field, attrs):
    out = b""
    for k, v in attrs.items():
        if v is None:
            continue
        out += _len(field, _str(1, k) + _len(2, _any_value(v)))          # KeyValue
    return out


SPAN_KIND_INTERNAL, SPAN_KIND_CLIENT = 1, 3


def _span(s):
    # opentelemetry.proto.trace.v1.Span
    out = _len(1, s["trace_id"]) + _len(2, s["span_id"])
    if s.get("parent_id"):
        out += _len(4, s["parent_id"])
    out += _str(5, s["name"]) + _uint(6, s.get("kind", SPAN_KIND_INTERNAL))
    out += _fixed64(7, s["start_ns"]) + _fixed64(8, s["end_ns"])
    out += _attrs(9, s.get("attrs", {}))
    out += _len(15, _uint(3, 1))                                         # Status{code: OK}
    return out


def encode_request(spans, resource_attrs):
    """ExportTraceServiceRequest{resource_spans: [{resource, scope_spans: [{scope, spans}]}]}"""
    scope = _str(1, "ai-model-lab/tools/lab.py") + _str(2, "1")
    scope_spans = _len(1, scope) + b"".join(_len(2, _span(s)) for s in spans)
    resource_spans = _len(1, _attrs(1, resource_attrs)) + _len(2, scope_spans)
    return _len(1, resource_spans)


# ---------------------------------------------------------------- building the spans of one run

def _iso(ns):
    return dt.datetime.fromtimestamp(ns / 1e9, dt.timezone.utc).isoformat().replace("+00:00", "Z")


def _clip(s, n=20000):
    return s if len(s) <= n else s[:n] + f"\n... [{len(s) - n} more characters cut by lab.py]"


def build_spans(run):
    """run: dict made by lab.py (see Tracer.send)."""
    m = run["metrics"]
    trace_id, root_id, llm_id = secrets.token_bytes(16), secrets.token_bytes(8), secrets.token_bytes(8)
    start, end = run["start_ns"], run["end_ns"]
    first_ns = start + int(m["ttft_s"] * 1e9) if m.get("ttft_s") else None
    tags = [f"engine:{run['engine']}", f"model:{run['model']}", f"task:{run['task']}"]
    if run.get("label"):
        tags.append(f"label:{run['label']}")
    if run["passed"] is not None:
        tags.append("pass" if run["passed"] else "fail")
    speeds = {k: m.get(k) for k in ("ttft_s", "prompt_tps", "gen_tps", "total_s", "source")}
    speeds = {k: (round(v, 3) if isinstance(v, float) else v) for k, v in speeds.items() if v is not None}
    meta = {"engine": run["engine"], "model": run["model"], "task": run["task"], "run": run["run"],
            "no_think": run["no_think"], "max_tokens": run["max_tokens"], "label": run.get("label"),
            "result_file": run.get("file"), **speeds}
    usage = {"input": m.get("prompt_tokens"), "output": m.get("completion_tokens")}
    usage = {k: v for k, v in usage.items() if isinstance(v, int)}
    params = {"max_tokens": run["max_tokens"], "stream": True}
    if run["no_think"]:
        params["enable_thinking"] = False

    root = {
        "trace_id": trace_id, "span_id": root_id, "name": f"lab-task {run['task']}",
        "start_ns": start, "end_ns": end + 1_000_000,  # the check runs just after the answer
        "attrs": {
            "openinference.span.kind": "CHAIN",
            "input.value": run["prompt"], "input.mime_type": "text/plain",
            "output.value": _clip(run["answer"]), "output.mime_type": "text/plain",
            "session.id": run["session"], "tag.tags": tags, "metadata": json.dumps(meta),
            "langfuse.trace.name": f"lab-task {run['task']}",
            "langfuse.session.id": run["session"], "langfuse.trace.tags": tags,
            **{f"langfuse.trace.metadata.{k}": v for k, v in meta.items() if v is not None},
        },
    }
    llm_attrs = {
        "openinference.span.kind": "LLM",
        "llm.model_name": run["model"], "llm.provider": run["engine"], "llm.system": run["engine"],
        "llm.invocation_parameters": json.dumps(params),
        "input.value": json.dumps({"messages": run["messages"]}), "input.mime_type": "application/json",
        "output.value": _clip(run["answer"]), "output.mime_type": "text/plain",
        "llm.output_messages.0.message.role": "assistant",
        "llm.output_messages.0.message.content": _clip(run["answer"]),
        "llm.token_count.prompt": usage.get("input"), "llm.token_count.completion": usage.get("output"),
        "llm.token_count.total": sum(usage.values()) if usage else None,
        "session.id": run["session"], "metadata": json.dumps(speeds),
        "langfuse.observation.type": "generation",
        "langfuse.observation.model.name": run["model"],
        "langfuse.observation.model.parameters": json.dumps(params),
        "langfuse.observation.input": json.dumps(run["messages"]),
        "langfuse.observation.output": _clip(run["answer"]),
        "langfuse.observation.usage_details": json.dumps(usage) if usage else None,
        "langfuse.observation.completion_start_time": _iso(first_ns) if first_ns else None,
        **{f"langfuse.observation.metadata.{k}": v for k, v in speeds.items()},
    }
    for i, msg in enumerate(run["messages"]):
        llm_attrs[f"llm.input_messages.{i}.message.role"] = msg["role"]
        llm_attrs[f"llm.input_messages.{i}.message.content"] = msg["content"]
    if run.get("reasoning", "").strip():
        llm_attrs["lab.reasoning"] = _clip(run["reasoning"])
        llm_attrs["langfuse.observation.metadata.reasoning"] = _clip(run["reasoning"])
    llm = {"trace_id": trace_id, "span_id": llm_id, "parent_id": root_id, "kind": SPAN_KIND_CLIENT,
           "name": f"{run['engine']} chat", "start_ns": start, "end_ns": end, "attrs": llm_attrs}
    spans = [root, llm]

    if run["passed"] is not None:
        verdict = "pass" if run["passed"] else "fail"
        spans.append({
            "trace_id": trace_id, "span_id": secrets.token_bytes(8), "parent_id": root_id,
            "name": "check expect", "start_ns": end, "end_ns": end + 1_000_000,
            "attrs": {
                "openinference.span.kind": "EVALUATOR",
                "input.value": f"regex: {run['expect']}", "output.value": verdict,
                "langfuse.observation.type": "evaluator",
                "langfuse.observation.input": f"regex: {run['expect']}",
                "langfuse.observation.output": verdict,
                "langfuse.observation.level": "DEFAULT" if run["passed"] else "WARNING",
            },
        })
    return trace_id.hex(), llm_id.hex(), spans


# ---------------------------------------------------------------- sending

def _post(url, data, headers, timeout=10):
    req = urllib.request.Request(url, data=data, method="POST", headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read()


class Tracer:
    def __init__(self, targets, session):
        self.session = session
        self.targets = []
        self.phoenix_url = setting("PHOENIX_URL", default="http://127.0.0.1:6006").rstrip("/")
        self.langfuse_url = setting("LANGFUSE_HOST", default="http://127.0.0.1:3050").rstrip("/")
        self.lf_public = setting("LANGFUSE_PUBLIC_KEY")
        self.lf_secret = setting("LANGFUSE_SECRET_KEY")
        self.lf_project = setting("LANGFUSE_PROJECT_ID", default=PROJECT)
        self.lf_basic = False   # switched on if Bearer auth is refused (older Langfuse versions)
        for t in targets:
            if t == "langfuse" and not (self.lf_public and self.lf_secret):
                print(f"  ! no Langfuse keys: start tracing/launch.sh (it writes {TRACING_ENV}) "
                      "or export LANGFUSE_PUBLIC_KEY / LANGFUSE_SECRET_KEY; not tracing to Langfuse",
                      file=sys.stderr)
                continue
            self.targets.append(t)

    def _lf_headers(self, content_type):
        if self.lf_basic:
            token = base64.b64encode(f"{self.lf_public}:{self.lf_secret}".encode()).decode()
            auth = f"Basic {token}"
        else:
            auth = f"Bearer {self.lf_secret}"
        return {"Content-Type": content_type, "Authorization": auth,
                "langfuse-project-id": self.lf_project, "x-langfuse-ingestion-version": "4"}

    def _lf_post(self, path, data, content_type):
        url = f"{self.langfuse_url}{path}"
        try:
            return _post(url, data, self._lf_headers(content_type))
        except urllib.error.HTTPError as e:
            if e.code in (401, 403) and not self.lf_basic:
                self.lf_basic = True
                return _post(url, data, self._lf_headers(content_type))
            raise

    def _fail(self, target, err):
        detail = err
        if isinstance(err, urllib.error.HTTPError):
            detail = f"HTTP {err.code}: {err.read().decode(errors='replace')[:300]}"
        url = self.langfuse_url if target == "langfuse" else self.phoenix_url
        print(f"  ! trace to {target} ({url}) failed: {detail}\n"
              f"    (is it running? tracing/launch.sh status) - not tracing to {target} for the rest of this run",
              file=sys.stderr)
        self.targets.remove(target)

    def send(self, run):
        """run: engine, model, task, run, prompt, messages, answer, reasoning, metrics, passed,
        expect, no_think, max_tokens, label, file, start_ns, end_ns (session is added here)."""
        if not self.targets:
            return
        run = {**run, "session": self.session}
        trace_id, llm_span_id, spans = build_spans(run)
        res = {"service.name": "ai-model-lab", "openinference.project.name": PROJECT,
               "lab.engine": run["engine"]}
        body = encode_request(spans, res)
        m = run["metrics"]
        sent = []

        if "phoenix" in self.targets:
            try:
                _post(f"{self.phoenix_url}/v1/traces", body,
                      {"Content-Type": "application/x-protobuf", "x-project-name": PROJECT})
                self._phoenix_annotate(trace_id, run, m)
                sent.append("phoenix")
            except (urllib.error.URLError, OSError) as e:
                self._fail("phoenix", e)

        if "langfuse" in self.targets:
            try:
                self._lf_post("/api/public/otel/v1/traces", body, "application/x-protobuf")
                self._langfuse_scores(trace_id, llm_span_id, run, m)
                sent.append("langfuse")
            except (urllib.error.URLError, OSError) as e:
                self._fail("langfuse", e)

        if sent:
            print(f"   trace {trace_id} -> {', '.join(sent)}")

    # Scores and annotations are extras: a failure here is only a warning.

    def _langfuse_scores(self, trace_id, obs_id, run, m):
        scores = []
        if run["passed"] is not None:
            scores.append({"traceId": trace_id, "name": "expect", "dataType": "BOOLEAN",
                           "value": 1 if run["passed"] else 0, "comment": f"regex: {run['expect']}"})
        for name in ("gen_tps", "prompt_tps", "ttft_s"):
            if isinstance(m.get(name), (int, float)):
                scores.append({"traceId": trace_id, "observationId": obs_id, "name": name,
                               "dataType": "NUMERIC", "value": round(float(m[name]), 3),
                               "comment": f"measured by lab.py ({m.get('source')})"})
        for s in scores:
            s["id"] = f"{trace_id}-{s['name']}"          # idempotency key
            try:
                self._lf_post("/api/public/scores", json.dumps(s).encode(), "application/json")
            except (urllib.error.URLError, OSError) as e:
                print(f"  ! Langfuse score {s['name']} not saved: {e}", file=sys.stderr)
                return

    def _phoenix_annotate(self, trace_id, run, m):
        items = []
        if run["passed"] is not None:
            items.append({"trace_id": trace_id, "name": "expect", "annotator_kind": "CODE",
                          "result": {"label": "pass" if run["passed"] else "fail",
                                     "score": 1.0 if run["passed"] else 0.0,
                                     "explanation": f"regex: {run['expect']}"}})
        if isinstance(m.get("gen_tps"), (int, float)):
            items.append({"trace_id": trace_id, "name": "gen_tps", "annotator_kind": "CODE",
                          "result": {"score": round(float(m["gen_tps"]), 3)}})
        if not items:
            return
        try:
            # sync=false: queued, so it works although the spans are still being ingested
            _post(f"{self.phoenix_url}/v1/trace_annotations?sync=false",
                  json.dumps({"data": items}).encode(), {"Content-Type": "application/json"})
        except (urllib.error.URLError, OSError) as e:
            print(f"  ! Phoenix annotations not saved: {e}", file=sys.stderr)


def parse_targets(value):
    if value in (None, "", "none", "off"):
        return []
    if value in ("all", "both", "1", "true", "yes"):
        return list(TARGETS)
    out = [t.strip() for t in value.split(",") if t.strip()]
    bad = [t for t in out if t not in TARGETS]
    if bad:
        sys.exit(f"--trace: unknown target {bad}; use langfuse, phoenix or langfuse,phoenix")
    return out
