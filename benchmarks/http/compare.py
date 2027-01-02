# SPDX-License-Identifier: GPL-2.0-or-later
"""Summarize independent rounds. The two-client warm-up is excluded."""
import csv
from pathlib import Path
from statistics import median
import sys


def rounds(folder, seconds):
    samples = [line.split() for line in (folder / "battery.tsv").read_text().splitlines()]
    for line in (folder / "results.tsv").read_text().splitlines():
        key, *data = line.split()
        if key == "begin":
            lang, stamp = data
            size = (folder / ("srv-" + lang)).stat().st_size
            rows = []
        elif key == "VmHWM:":
            if "RssAnon:" in data and "1" == data[-1]:
                peak, anon = int(data[0]), int(data[data.index("RssAnon:") + 1])
            else:
                raise ValueError("unexpected memory sample or worker count")
        elif key == "load" and data[0] != "2":
            clients, duration, count, errors, rate, p50, p95 = data
            if int(errors) or abs(float(duration) - seconds) > .2:
                raise ValueError("invalid round")
        elif key == "end":
            assert data[0] == clients
            rows.append(dict(lang=lang, clients=int(clients), seconds=float(duration),
                             requests=int(count), errors=int(errors), rps=float(rate),
                             p50_us=int(p50), p95_us=int(p95), binary_bytes=size,
                             peak_rss_kib=peak, anonymous_kib=anon))
            if clients == "8":
                temps = [(float(t), float(c), charging) for t, c, charging in samples
                         if int(stamp) <= float(t) <= int(data[1]) + 1]
                if len(temps) < seconds - 1:
                    raise ValueError("missing battery readings")
                for row in rows:
                    row.update(start_c=temps[0][1], end_c=temps[-1][1],
                               max_c=max(x[1] for x in temps),
                               charging="/".join(sorted({x[2] for x in temps})))
                yield rows


def summary(folder, output, mode):
    seconds, order = {
        "primary": (10, "rust blood blood rust blood rust rust blood"),
        "control": (5, "blood rust rust blood rust blood blood rust"),
    }[mode]
    rows = [dict(round=i, **r) for i, pair in enumerate(rounds(folder, seconds), 1) for r in pair]
    if [(r["lang"], r["clients"]) for r in rows] != [
            (lang, c) for lang in order.split() for c in (1, 8)]:
        raise ValueError("incomplete or unexpected run order")
    with output.open("w", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=rows[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    print("Verified requests:", sum(r["requests"] for r in rows))
    for c in [1, 8]:
        for lang in ("rust", "blood"):
            group = [r for r in rows if r["lang"] == lang and r["clients"] == c]
            rates = [r["rps"] for r in group]
            print(lang, c, "rps", round(median(rates), 1), "range", min(rates), max(rates),
                  "p50/p95 us", *(median(r[k] for r in group) for k in ("p50_us", "p95_us")),
                  "peak RSS KiB", max(r["peak_rss_kib"] for r in group))


if __name__ == "__main__":
    summary(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])
