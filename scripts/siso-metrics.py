#!/usr/bin/env python3
"""Summarizes Siso's per-step metrics (siso_metrics.json) as Markdown.

Usage: siso-metrics.py <siso_metrics.json>

Counts how the steps that ran were satisfied: from the cache, locally with
their result uploaded to the cache, or locally without one, and lists the GN
targets with the most uncached step time.
"""
import collections
import json
import sys


def steps(path):
    with open(path, encoding="utf-8") as f:
        text = f.read().strip()
    if text.startswith("["):
        yield from json.loads(text)
        return
    for line in text.splitlines():
        line = line.strip()
        if line:
            yield json.loads(line)


def main():
    counts = collections.Counter()
    seconds = collections.Counter()
    uncached = collections.Counter()
    for step in steps(sys.argv[1]):
        if not isinstance(step, dict) or "step_id" not in step and "rule" not in step:
            continue
        duration = step.get("duration_nanos", 0) / 1e9
        if step.get("no_exec"):
            kind = "no command"
        elif step.get("cached"):
            kind = "cache hit"
        elif step.get("cache_write"):
            kind = "local, uploaded"
        elif step.get("cache_write_err"):
            kind = "local, upload failed"
        else:
            kind = "local, not cacheable"
        if step.get("err"):
            kind += " (failed)"
        counts[kind] += 1
        seconds[kind] += duration
        if kind.startswith("local"):
            uncached[step.get("gn_target") or step.get("rule") or "?"] += duration
    total = sum(counts.values())
    print()
    print(f"| Steps ({total}) | Count | Step time |")
    print("|---|---|---|")
    for kind, count in counts.most_common():
        print(f"| {kind} | {count} | {seconds[kind] / 3600:.1f} h |")
    print()
    print("Most uncached step time by GN target:")
    print()
    for target, duration in uncached.most_common(10):
        print(f"- `{target}`: {duration / 60:.0f} min")


if __name__ == "__main__":
    main()
