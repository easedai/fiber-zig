#!/usr/bin/env python3
"""Enforce session-log storage budgets against measure results."""

import argparse
import json
import os
import platform
import sys

# Session-log storage budgets keyed by (turns, tool_calls, metric). Each value is
# 2x the Linux x64 baseline from the storage-bench job on ubuntu-24.04 at commit
# 31b11328, rounded up to three significant figures. The gate is Linux-only
# (see storage_budget). fsyncs, state_rewrite_bytes, and log_growth_bytes were
# byte-identical between macOS and Linux runs; turn_ms, fsync_ns, resume_ms, and
# rss_bytes vary by platform and load.
STORAGE_BUDGETS = {
    # turns=1 tool_calls=9
    (1, 9, "fsyncs"): 1410,
    (1, 9, "state_rewrite_bytes"): 374000,
    (1, 9, "fsync_ns"): 438000000,
    (1, 9, "turn_ms"): 826,
    (1, 9, "resume_ms"): 50,
    (1, 9, "rss_bytes"): 29800000,
    (1, 9, "log_growth_bytes"): 485000,
    # turns=1 tool_calls=159
    (1, 159, "fsyncs"): 21300,
    (1, 159, "state_rewrite_bytes"): 18800000,
    (1, 159, "fsync_ns"): 6400000000,
    (1, 159, "turn_ms"): 16400,
    (1, 159, "resume_ms"): 56,
    (1, 159, "rss_bytes"): 692000000,
    (1, 159, "log_growth_bytes"): 115000000,
    # turns=1 tool_calls=429
    (1, 429, "fsyncs"): 57100,
    (1, 429, "state_rewrite_bytes"): 112000000,
    (1, 429, "fsync_ns"): 16900000000,
    (1, 429, "turn_ms"): 64700,
    (1, 429, "resume_ms"): 46,
    (1, 429, "rss_bytes"): 4320000000,
    (1, 429, "log_growth_bytes"): 825000000,
    # turns=9 tool_calls=9
    (9, 9, "fsyncs"): 1410,
    (9, 9, "state_rewrite_bytes"): 1560000,
    (9, 9, "fsync_ns"): 383000000,
    (9, 9, "turn_ms"): 804,
    (9, 9, "resume_ms"): 86,
    (9, 9, "rss_bytes"): 35000000,
    (9, 9, "log_growth_bytes"): 533000,
    # turns=9 tool_calls=159
    (9, 159, "fsyncs"): 21300,
    (9, 159, "state_rewrite_bytes"): 31300000,
    (9, 159, "fsync_ns"): 6170000000,
    (9, 159, "turn_ms"): 16300,
    (9, 159, "resume_ms"): 100,
    (9, 159, "rss_bytes"): 726000000,
    (9, 159, "log_growth_bytes"): 116000000,
    # turns=9 tool_calls=429
    (9, 429, "fsyncs"): 57100,
    (9, 429, "state_rewrite_bytes"): 145000000,
    (9, 429, "fsync_ns"): 16600000000,
    (9, 429, "turn_ms"): 64900,
    (9, 429, "resume_ms"): 96,
    (9, 429, "rss_bytes"): 4540000000,
    (9, 429, "log_growth_bytes"): 827000000,
    # turns=31 tool_calls=9
    (31, 9, "fsyncs"): 1410,
    (31, 9, "state_rewrite_bytes"): 4830000,
    (31, 9, "fsync_ns"): 392000000,
    (31, 9, "turn_ms"): 928,
    (31, 9, "resume_ms"): 194,
    (31, 9, "rss_bytes"): 41400000,
    (31, 9, "log_growth_bytes"): 486000,
    # turns=31 tool_calls=159
    (31, 159, "fsyncs"): 21300,
    (31, 159, "state_rewrite_bytes"): 65500000,
    (31, 159, "fsync_ns"): 5870000000,
    (31, 159, "turn_ms"): 16200,
    (31, 159, "resume_ms"): 190,
    (31, 159, "rss_bytes"): 733000000,
    (31, 159, "log_growth_bytes"): 115000000,
    # turns=31 tool_calls=429
    (31, 429, "fsyncs"): 57100,
    (31, 429, "state_rewrite_bytes"): 233000000,
    (31, 429, "fsync_ns"): 16600000000,
    (31, 429, "turn_ms"): 65200,
    (31, 429, "resume_ms"): 204,
    (31, 429, "rss_bytes"): 4550000000,
    (31, 429, "log_growth_bytes"): 825000000,
    # turns=63 tool_calls=9
    (63, 9, "fsyncs"): 1410,
    (63, 9, "state_rewrite_bytes"): 9560000,
    (63, 9, "fsync_ns"): 409000000,
    (63, 9, "turn_ms"): 1100,
    (63, 9, "resume_ms"): 344,
    (63, 9, "rss_bytes"): 47200000,
    (63, 9, "log_growth_bytes"): 486000,
    # turns=63 tool_calls=159
    (63, 159, "fsyncs"): 21300,
    (63, 159, "state_rewrite_bytes"): 116000000,
    (63, 159, "fsync_ns"): 6000000000,
    (63, 159, "turn_ms"): 16600,
    (63, 159, "resume_ms"): 344,
    (63, 159, "rss_bytes"): 747000000,
    (63, 159, "log_growth_bytes"): 115000000,
    # turns=63 tool_calls=429
    (63, 429, "fsyncs"): 57100,
    (63, 429, "state_rewrite_bytes"): 361000000,
    (63, 429, "fsync_ns"): 16400000000,
    (63, 429, "turn_ms"): 65800,
    (63, 429, "resume_ms"): 348,
    (63, 429, "rss_bytes"): 4540000000,
    (63, 429, "log_growth_bytes"): 825000000,
    # turns=120 tool_calls=9
    (120, 9, "fsyncs"): 1410,
    (120, 9, "state_rewrite_bytes"): 18100000,
    (120, 9, "fsync_ns"): 402000000,
    (120, 9, "turn_ms"): 1390,
    (120, 9, "resume_ms"): 646,
    (120, 9, "rss_bytes"): 61700000,
    (120, 9, "log_growth_bytes"): 486000,
    # turns=120 tool_calls=159
    (120, 159, "fsyncs"): 21300,
    (120, 159, "state_rewrite_bytes"): 205000000,
    (120, 159, "fsync_ns"): 6030000000,
    (120, 159, "turn_ms"): 17300,
    (120, 159, "resume_ms"): 626,
    (120, 159, "rss_bytes"): 765000000,
    (120, 159, "log_growth_bytes"): 115000000,
    # turns=120 tool_calls=429
    (120, 429, "fsyncs"): 57100,
    (120, 429, "state_rewrite_bytes"): 589000000,
    (120, 429, "fsync_ns"): 16400000000,
    (120, 429, "turn_ms"): 66400,
    (120, 429, "resume_ms"): 628,
    (120, 429, "rss_bytes"): 4560000000,
    (120, 429, "log_growth_bytes"): 825000000,
}

METRICS = (
    "fsyncs",
    "state_rewrite_bytes",
    "fsync_ns",
    "turn_ms",
    "resume_ms",
    "rss_bytes",
    "log_growth_bytes",
)

DEFAULT_RESULTS = "benchmarks/results/storage.json"


def storage_budget(system_name, turns, tool_calls, metric):
    # Linux CI is the authoritative product budget. Local macOS process and
    # loader floors vary independently of fiber, so non-Linux runs report
    # measurements without assigning a substitute product budget — the same
    # contract as check_budgets.memory_budget and command_budget.
    if system_name != "Linux":
        return None
    return STORAGE_BUDGETS.get((turns, tool_calls, metric))


def cell_metric(cell, metric):
    if metric == "log_growth_bytes":
        return sum(cell["log_growth_by_kind"].values())
    return cell[metric]


def summary_markdown(data):
    lines = [
        "| turns | tool_calls | fsyncs | state_rewrite_bytes | fsync_ns | turn_ms | resume_ms | rss_bytes | log_growth_bytes |",
        "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for cell in data["cells"]:
        lines.append(
            "| {turns} | {tool_calls} | {fsyncs} | {state_rewrite_bytes} | {fsync_ns} | "
            "{turn_ms} | {resume_ms} | {rss_bytes} | {log_growth_bytes} |".format(
                turns=cell["turns"],
                tool_calls=cell["tool_calls"],
                fsyncs=cell["fsyncs"],
                state_rewrite_bytes=cell["state_rewrite_bytes"],
                fsync_ns=cell["fsync_ns"],
                turn_ms=cell["turn_ms"],
                resume_ms=cell["resume_ms"],
                rss_bytes=cell["rss_bytes"],
                log_growth_bytes=cell_metric(cell, "log_growth_bytes"),
            )
        )
    return "\n".join(lines)


def check_storage_results(results_path, system_name):
    if not os.path.isfile(results_path):
        if system_name != "Linux":
            print(f"  INFO  no storage results at {results_path} (Linux-only gate)")
            return True
        print(f"No storage results found at {results_path}")
        return False
    with open(results_path) as file:
        data = json.load(file)
    cells = data.get("cells")
    if not cells:
        print("No storage cells in results")
        return False

    failed = False
    for cell in cells:
        turns = cell["turns"]
        tool_calls = cell["tool_calls"]
        for metric in METRICS:
            measured = cell_metric(cell, metric)
            budget = storage_budget(system_name, turns, tool_calls, metric)
            label = f"turns={turns}  tool_calls={tool_calls}"
            if budget is None:
                why = (
                    "(Linux-only gate)"
                    if system_name != "Linux"
                    else "(no budget defined)"
                )
                print(f"  INFO  {metric:<20} {label}  measured={measured}  {why}")
                continue
            ok = measured <= budget
            tag = "PASS" if ok else "FAIL"
            delta = measured - budget
            print(
                f"  {tag}  {metric:<20} {label}  measured={measured}  "
                f"(limit: {budget}, delta: {delta:+})"
            )
            if not ok:
                print(
                    f"storage budget exceeded: metric={metric} turns={turns} "
                    f"tool_calls={tool_calls} measured={measured} budget={budget} "
                    f"delta={delta:+}"
                )
                failed = True
    return not failed


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--results",
        default=DEFAULT_RESULTS,
        help=f"storage measure JSON (default: {DEFAULT_RESULTS})",
    )
    parser.add_argument(
        "--summary",
        action="store_true",
        help="print a markdown table of all cells and exit",
    )
    args = parser.parse_args()
    if args.summary:
        if not os.path.isfile(args.results):
            print(f"No storage results were produced (missing {args.results}).")
            return 0
        with open(args.results) as file:
            print(summary_markdown(json.load(file)))
        return 0
    system_name = os.environ.get("FIBER_BENCH_SYSTEM", platform.system())
    ok = check_storage_results(args.results, system_name)
    if ok:
        if system_name != "Linux":
            print(
                f"\nStorage gate not evaluated on {system_name}; "
                "reported values are informational"
            )
            return 0
        print("\nAll cells within budget")
        return 0
    print("\nStorage budget exceeded")
    return 1


if __name__ == "__main__":
    sys.exit(main())
