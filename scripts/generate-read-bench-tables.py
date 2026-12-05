#!/usr/bin/env python3
"""
Automatically generates Markdown summary tables and JSON aggregate summaries
from raw benchmark JSON files in benchmarks/results/raw/ to guarantee 100%
numeric consistency and full-working-set verification coverage across reports.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import statistics
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
RAW_DIR = REPO_ROOT / "benchmarks" / "results" / "raw"

WORKLOADS = [
    ("seq1m_qd1", "1 MiB Seq Read (256 KiB xfer)", 1),
    ("seq1m_qd8", "1 MiB Seq Read (256 KiB xfer)", 8),
    ("rand4k_qd8", "4 KiB Rand Read (4 KiB xfer)", 8),
]
SCHEDULER_ALIASES = [
    ("standard", ("standard", "legacy")),
    ("range-ordered", ("range-ordered", "experimental")),
]
ROUNDS = [1, 2, 3]


def summarize_series(values: list[float]) -> dict:
    mean_v = statistics.mean(values)
    med_v = statistics.median(values)
    std_v = statistics.stdev(values) if len(values) > 1 else 0.0
    return {
        "rounds": [round(x, 4) for x in values],
        "mean": round(mean_v, 4),
        "median": round(med_v, 4),
        "stddev": round(std_v, 4),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--raw-dir",
        type=pathlib.Path,
        default=RAW_DIR,
        help="Directory containing read_*.json files",
    )
    parser.add_argument(
        "--output",
        type=pathlib.Path,
        default=None,
        help="Optional output path for the aggregate JSON summary",
    )
    args = parser.parse_args(argv)
    raw_dir = args.raw_dir.resolve()
    try:
        rel_dir = str(raw_dir.relative_to(REPO_ROOT))
    except ValueError:
        rel_dir = str(raw_dir)

    summary = {
        "schemaVersion": "1.1",
        "sourceDirectory": rel_dir,
        "workloads": {},
    }
    saw_canonical_input = False

    md_lines = []
    md_lines.append("| 工作负载 | 调度器 | 轮次 | `elapsedSeconds` (s) | `throughputMBps` (MB/s) | `iops` | `requestReadLatencyMs` (`p50 / p95 / p99` ms) | `scsiReadCompletionLatencyMs` (`p50 / p95 / p99` ms) | `schedulerWaitLatencyMs.p99Ms` (ms) | `cpuUtilizationPercent` (%) | `maxRSSMiB` (MiB) | `verifiedRequests / completedRequests` (`coverage`, `errors`) |")
    md_lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")

    agg_lines = []
    agg_lines.append("| 工作负载 | 调度器 | 吞吐均值 / 中位数 / 标准差 (MB/s) | IOPS 均值 / 中位数 | 全程 `requestReadLatencyMs` 中位 (`p50 / p95 / p99` ms) | 全程 `scsiReadCompletionLatencyMs` 中位 (`p50 / p95 / p99` ms) | 中位 `sched_p99` (ms) | 中位 CPU (%) / Peak RSS (MiB) | 3 轮总时长 (s) / 累计全量校验请求 (`coverage` / `errors`) |")
    agg_lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|")

    for wl_key, wl_label, qd in WORKLOADS:
        summary["workloads"][wl_key] = {}
        for sched, file_tokens in SCHEDULER_ALIASES:
            runs = []
            for r in ROUNDS:
                canonical_candidates = [
                    raw_dir / f"read_{wl_key}_{tok}_r{r}.json"
                    for tok in file_tokens
                ]
                candidates = canonical_candidates
                path = next((p for p in candidates if p.exists()), candidates[0])
                if not path.exists():
                    print(f"Missing raw JSON: {path}", file=sys.stderr)
                    return 1
                if path in canonical_candidates:
                    saw_canonical_input = True
                data = json.loads(path.read_text(encoding="utf-8"))
                comp_reqs = data["completedRequests"]
                ver_reqs = data["verifiedRequests"]
                ver_bytes = data["verifiedBytes"]
                tot_bytes = data["totalBytesMoved"]
                cov = data["verificationCoverageRatio"]
                errs = data["verifyErrorCount"]
                verified = data["verified"]
                el = data["elapsedSeconds"]

                if el < 30.0:
                    print(f"FAIL {path.name}: elapsedSeconds={el} < 30.0", file=sys.stderr)
                    return 1
                if not verified or errs != 0 or ver_reqs != comp_reqs or ver_bytes != tot_bytes or cov != 1.0 or comp_reqs <= 0:
                    print(
                        f"FAIL {path.name}: verified={verified}, errs={errs}, "
                        f"ver_reqs={ver_reqs}/{comp_reqs}, ver_bytes={ver_bytes}/{tot_bytes}, cov={cov}",
                        file=sys.stderr,
                    )
                    return 1

                runs.append((r, path.name, data))

                tel = data["telemetry"]
                req_lat = tel["requestReadLatencyMs"]
                scsi_lat = tel["scsiReadCompletionLatencyMs"]
                sched_lat = tel["schedulerWaitLatencyMs"]

                md_lines.append(
                    f"| `{wl_key}` ({wl_label}, QD={qd}) | `{sched}` | R{r} | "
                    f"`{data['elapsedSeconds']:.4f}` | `{data['throughputMBps']:.3f}` | `{data['iops']:.2f}` | "
                    f"`{req_lat['p50Ms']:.3f} / {req_lat['p95Ms']:.3f} / {req_lat['p99Ms']:.3f}` | "
                    f"`{scsi_lat['p50Ms']:.3f} / {scsi_lat['p95Ms']:.3f} / {scsi_lat['p99Ms']:.3f}` | "
                    f"`{sched_lat['p99Ms']:.3f}` | "
                    f"`{data['cpuUtilizationPercent']:.2f}` | `{data['maxRSSMiB']:.2f}` | "
                    f"`{ver_reqs} / {comp_reqs} (100.0%, {errs})` |"
                )

            mbps_list = [d["throughputMBps"] for _, _, d in runs]
            iops_list = [d["iops"] for _, _, d in runs]
            el_list = [d["elapsedSeconds"] for _, _, d in runs]
            req_p50_list = [d["telemetry"]["requestReadLatencyMs"]["p50Ms"] for _, _, d in runs]
            req_p95_list = [d["telemetry"]["requestReadLatencyMs"]["p95Ms"] for _, _, d in runs]
            req_p99_list = [d["telemetry"]["requestReadLatencyMs"]["p99Ms"] for _, _, d in runs]
            scsi_p50_list = [d["telemetry"]["scsiReadCompletionLatencyMs"]["p50Ms"] for _, _, d in runs]
            scsi_p95_list = [d["telemetry"]["scsiReadCompletionLatencyMs"]["p95Ms"] for _, _, d in runs]
            scsi_p99_list = [d["telemetry"]["scsiReadCompletionLatencyMs"]["p99Ms"] for _, _, d in runs]
            sched_p99_list = [d["telemetry"]["schedulerWaitLatencyMs"]["p99Ms"] for _, _, d in runs]
            cpu_list = [d["cpuUtilizationPercent"] for _, _, d in runs]
            rss_list = [d["maxRSSMiB"] for _, _, d in runs]
            comp_sum = sum(d["completedRequests"] for _, _, d in runs)
            ver_sum = sum(d["verifiedRequests"] for _, _, d in runs)
            ver_bytes_sum = sum(d["verifiedBytes"] for _, _, d in runs)
            tot_bytes_sum = sum(d["totalBytesMoved"] for _, _, d in runs)
            err_sum = sum(d["verifyErrorCount"] for _, _, d in runs)
            all_verified = all(d["verified"] for _, _, d in runs)

            wl_sched_summary = {
                "files": [fn for _, fn, _ in runs],
                "elapsedSeconds": summarize_series(el_list),
                "throughputMBps": summarize_series(mbps_list),
                "iops": summarize_series(iops_list),
                "requestReadP50Ms": summarize_series(req_p50_list),
                "requestReadP95Ms": summarize_series(req_p95_list),
                "requestReadP99Ms": summarize_series(req_p99_list),
                "scsiReadP50Ms": summarize_series(scsi_p50_list),
                "scsiReadP95Ms": summarize_series(scsi_p95_list),
                "scsiReadP99Ms": summarize_series(scsi_p99_list),
                "schedulerWaitP99Ms": summarize_series(sched_p99_list),
                "cpuUtilizationPercent": summarize_series(cpu_list),
                "maxRSSMiB": summarize_series(rss_list),
                "completedRequestsTotal": comp_sum,
                "verifiedRequestsTotal": ver_sum,
                "totalBytesMovedTotal": tot_bytes_sum,
                "verifiedBytesTotal": ver_bytes_sum,
                "verificationCoverageRatio": 1.0 if comp_sum == ver_sum and comp_sum > 0 else 0.0,
                "allVerified": all_verified,
                "totalVerifyErrors": err_sum,
            }
            summary["workloads"][wl_key][sched] = wl_sched_summary

            agg_lines.append(
                f"| `{wl_key}` ({wl_label}, QD={qd}) | `{sched}` | "
                f"`{wl_sched_summary['throughputMBps']['mean']:.2f} / {wl_sched_summary['throughputMBps']['median']:.2f} / ±{wl_sched_summary['throughputMBps']['stddev']:.2f}` | "
                f"`{wl_sched_summary['iops']['mean']:.1f} / {wl_sched_summary['iops']['median']:.1f}` | "
                f"`{wl_sched_summary['requestReadP50Ms']['median']:.3f} / {wl_sched_summary['requestReadP95Ms']['median']:.3f} / {wl_sched_summary['requestReadP99Ms']['median']:.3f}` | "
                f"`{wl_sched_summary['scsiReadP50Ms']['median']:.3f} / {wl_sched_summary['scsiReadP95Ms']['median']:.3f} / {wl_sched_summary['scsiReadP99Ms']['median']:.3f}` | "
                f"`{wl_sched_summary['schedulerWaitP99Ms']['median']:.3f}` | "
                f"`{wl_sched_summary['cpuUtilizationPercent']['median']:.2f}% / {max(rss_list):.2f}` | "
                f"`{sum(el_list):.2f}s / {ver_sum}/{comp_sum} (100.0% / {err_sum})` |"
            )

    out_json = args.output
    if out_json is None and saw_canonical_input:
        out_json = raw_dir / "sustained_read_summary.json"
    if out_json is not None:
        out_json.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    print("=== AGGREGATE TABLE ===")
    print("\n".join(agg_lines))
    print("\n=== PER-ROUND TABLE ===")
    print("\n".join(md_lines))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
