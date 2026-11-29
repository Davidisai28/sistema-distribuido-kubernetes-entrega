#!/usr/bin/env python3
"""Prepare the existing JMeter plan and evaluate bounded fault windows."""

import argparse
import csv
import importlib.util
import json
import math
from pathlib import Path


def load_plan():
    spec = importlib.util.spec_from_file_location(
        "k8s_performance", Path(__file__).with_name("k8s-performance.py")
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.make_plan


def summarize(rows):
    if len(rows) < 100:
        return {"samples": len(rows), "pass": False, "reason": "fewer than 100 samples"}
    elapsed = sorted(int(row["elapsed"]) for row in rows)
    successes = sum(row["responseCode"] == "200" and row["success"] == "true" for row in rows)
    fast = sum(value <= 250 for value in elapsed)
    return {
        "samples": len(rows),
        "availability_pct": 100 * successes / len(rows),
        "within_250_ms_pct": 100 * fast / len(rows),
        "p95_ms": elapsed[math.ceil(0.95 * len(rows)) - 1],
        "errors": len(rows) - successes,
        "http_5xx": sum(row["responseCode"].startswith("5") for row in rows),
        "transport_errors": sum(not row["responseCode"].isdigit() for row in rows),
        "pass": successes * 100 >= 99 * len(rows) and fast * 100 >= 95 * len(rows),
    }


def report(args):
    windows = {"baseline": args.baseline, "pod": args.pod, "node": args.node}
    if args.pod_recovery:
        windows = {
            "baseline": args.baseline, "pod": args.pod, "pod_recovery": args.pod_recovery,
            "node": args.node, "node_recovery": args.node_recovery,
        }
    last_end = 0
    for name, (start, end) in windows.items():
        if start < last_end or end <= start:
            raise ValueError(f"Invalid or overlapping window: {name}")
        last_end = end
    with args.jtl.open(newline="") as stream:
        reader = csv.DictReader(stream)
        if not {"timeStamp", "elapsed", "responseCode", "success"} <= set(reader.fieldnames or []):
            raise ValueError("Expected JMeter CSV with epoch milliseconds and response fields")
        rows = [(int(row["timeStamp"]), row) for row in reader]
    summaries = {name: summarize([row for stamp, row in rows if start <= stamp < end])
                 for name, (start, end) in windows.items()}
    print(json.dumps({"windows_epoch_ms": windows, "results": summaries}, indent=2))
    return 0 if all(summary["pass"] for summary in summaries.values()) else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    prepare = actions.add_parser("prepare")
    prepare.add_argument("output", type=Path)
    prepare.add_argument("--seconds", type=int, choices=range(60, 601), default=240,
                         metavar="60..600")
    prepare.add_argument("--interval-ms", type=int, choices=range(100, 1001), default=1000,
                         metavar="100..1000")
    evaluate = actions.add_parser("report")
    evaluate.add_argument("jtl", type=Path)
    for name in ("baseline", "pod", "node"):
        evaluate.add_argument(f"--{name}", type=int, nargs=2, required=True,
                              metavar=("START_MS", "END_MS"))
    for name in ("pod-recovery", "node-recovery"):
        evaluate.add_argument(f"--{name}", type=int, nargs=2, metavar=("START_MS", "END_MS"))
    args = parser.parse_args()
    if args.action == "report" and bool(args.pod_recovery) != bool(args.node_recovery):
        parser.error("Provide both recovery windows")
    if args.action == "prepare":
        load_plan()(args.output, 5, 5, args.seconds, on_sample_error="continue", interval_ms=args.interval_ms)
        return 0
    return report(args)


if __name__ == "__main__":
    raise SystemExit(main())
