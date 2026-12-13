#!/usr/bin/env python3
"""Set the engine binary and engine flags in a PolyStrata run config (terminal/strata-<model>.json).

Usage: set-engine-args.py CONFIG [--exe PATH] [--flag [value]] ...
Each --flag given replaces any existing occurrence of that flag in the config's "args" list.
A token is a flag's value when it does not start with "--" (so "-1" is a value).
"""
import json
import sys


def parse(tokens):
    """Split ['--a', '1', '--b', '--c', 'x'] into [('--a', ['1']), ('--b', []), ('--c', ['x'])]."""
    out, i = [], 0
    while i < len(tokens):
        flag = tokens[i]
        if not flag.startswith("--"):
            raise SystemExit(f"expected a --flag, got {flag!r}")
        vals = []
        if i + 1 < len(tokens) and not tokens[i + 1].startswith("--"):
            vals.append(tokens[i + 1])
            i += 1
        out.append((flag, vals))
        i += 1
    return out


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    path, tokens = sys.argv[1], sys.argv[2:]
    with open(path) as f:
        cfg = json.load(f)

    wanted = parse(tokens)
    exe = next((v[0] for k, v in wanted if k == "--exe" and v), None)
    wanted = [(k, v) for k, v in wanted if k != "--exe"]
    if exe:
        cfg["exe"] = exe

    current = parse(cfg.get("args", []))
    names = {k for k, _ in wanted}
    merged = [(k, v) for k, v in current if k not in names] + wanted
    cfg["args"] = [t for k, v in merged for t in [k, *v]]

    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
    print("exe :", cfg.get("exe"))
    print("args:", " ".join(cfg["args"]))


if __name__ == "__main__":
    main()
