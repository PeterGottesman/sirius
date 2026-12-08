#!/usr/bin/env python3
"""Summarize client timings and S3 diagnostics without copying worker log text."""

import csv
import re
import sys
from bisect import bisect_right
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

QUERY_BOUNDARY = re.compile(r"TS Q(\d+) (begin|end) (\d+\.\d+)")
TIMER = re.compile(r"Run Time \(s\): real ([\d.]+)")
QUERY_ERROR = re.compile(r"(?:\w+ )*Error:")
RETRY = re.compile(r"rest_reactor: retrying .*? after (.*?) \(attempt \d+/\d+\)")
HTTP_STATUS = re.compile(r"HTTP [1-5]\d\d")
KNOWN_ERRORS = {
    "connect timed out", "request timed out", "TLS handshake failed", "connection reset",
    "reused connection closed", "I/O error", "HTTP body length mismatch",
}


def client_timings(path):
    measurements = {}
    query = None
    for line in path.open(errors="replace"):
        if marker := QUERY_BOUNDARY.fullmatch(line.strip()):
            number, event, timestamp = marker.groups()
            query = int(number)
            record = measurements.setdefault(query, {"timers": []})
            record[event] = float(timestamp)
            if event == "end":
                query = None
        elif query is not None:
            if timer := TIMER.match(line):
                measurements[query]["timers"].append(float(timer[1]))
            elif QUERY_ERROR.match(line):
                measurements[query]["error"] = True
    return measurements


def summarize(out):
    measurements = client_timings(out / "private/client.txt")
    with (out / "samples.csv").open() as stream:
        samples = list(csv.DictReader(stream))
    complete = True
    with (out / "queries.csv").open("w", newline="") as stream:
        rows = csv.writer(stream)
        rows.writerow((
            "query", "status", "client_s", "elapsed_s", "sample_span_s",
            "nic_rx_gb", "mean_nic_rx_gb_s", "tcp_retrans_segs",
        ))
        requested = re.findall(r"^\.shell date -u \+'TS Q(\d+) begin", (out / "run.sql").read_text(), re.M)
        for number in map(int, requested):
            record = measurements.get(number, {})
            if not record:
                rows.writerow((number, "not run", "", "", "", "", "", ""))
                complete = False
                continue
            if "end" not in record:
                status = "failed" if record.get("error") else "incomplete"
                rows.writerow((number, status, "", "", "", "", "", ""))
                complete = False
                continue
            begin, end = record["begin"], record["end"]
            window = [sample for sample in samples if begin <= float(sample["epoch"]) <= end]
            has_time = len(record["timers"]) == 2
            status = "complete" if has_time else "missing timer"
            if record.get("error"):
                status = "failed"
            duration = record["timers"][1] if has_time else ""
            complete = complete and status == "complete"
            record_values = [number, status, duration, round(end - begin, 3)]
            if len(window) < 2:
                rows.writerow([*record_values, "", "", "", ""])
                continue
            first, last = window[0], window[-1]
            span = float(last["epoch"]) - float(first["epoch"])
            size = (int(last["nic_rx_bytes"]) - int(first["nic_rx_bytes"])) / 1e9
            retries = int(last["tcp_retrans_segs"]) - int(first["tcp_retrans_segs"])
            rows.writerow([*record_values, round(span, 3), round(size, 3), round(size / span, 3), retries])

    starts = sorted((record["begin"], query) for query, record in measurements.items())
    timestamps = [start for start, _ in starts]
    worker_logs = out / "private/worker-logs"
    with (out / "s3-retries.csv").open("w", newline="") as stream:
        rows = csv.writer(stream)
        rows.writerow(("worker", "query", "reason", "count"))
        for worker in sorted(worker_logs.glob("*")):
            counts = Counter()
            for log in sorted(worker.rglob("*.log")):
                with log.open(errors="replace") as lines:
                    for line in lines:
                        if (match := RETRY.search(line)) is None:
                            continue
                        error = match[1]
                        if error not in KNOWN_ERRORS and not HTTP_STATUS.fullmatch(error):
                            error = "other REST error"
                        query = None
                        try:
                            instant = datetime.fromisoformat(line[1:24]).replace(tzinfo=timezone.utc)
                            timestamp = instant.timestamp()
                            index = bisect_right(timestamps, timestamp) - 1
                            if index >= 0:
                                candidate = starts[index][1]
                                if timestamp <= measurements[candidate].get("end", float("inf")):
                                    query = candidate
                        except ValueError:
                            pass
                        counts[("setup or between queries" if query is None else f"Q{query:02d}", error)] += 1
            if not counts:
                has_logs = any(worker.rglob("*.log"))
                rows.writerow((worker.name, "all", "no retry warnings" if has_logs else "no worker log", 0))
            for (query, error), count in sorted(counts.items()):
                rows.writerow((worker.name, query, error, count))
    return complete


if __name__ == "__main__":
    sys.exit(0 if summarize(Path(sys.argv[1])) else 1)
