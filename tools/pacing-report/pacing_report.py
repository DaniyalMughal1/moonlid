#!/usr/bin/env python3
"""Moonlid pacing report: capture, encode and send rates from the Mac log alone.

Python 3 standard library only. Reads the Mac app's log (Moonlid's
~/Library/Logs/Moonlid/opendisplay.log or a copy) and summarises the
`videoWork:` lines the sender writes every 10 s, plus the receiver's
`PHONE-STATS` lines the Mac logs, for labelled time ranges. Use it to compare
alpha Auto, new Auto and a fixed 60 for the same workload (static, typing,
scrolling) on the same route, resolution and brightness.

  pacing_report.py LOG --segment "alpha static=21:40:00-21:45:00" --segment ...
  pacing_report.py LOG                      one segment per Auto/fixed run of windows
  pacing_report.py LOG --json               machine-readable
  pacing_report.py --selftest               parse the built-in sample lines

Times are the log's own clock (HH:MM:SS); a range that ends before it starts
runs past midnight. Windows are counted when they end inside the range.

What it reports, per segment (rates are per second of logged window time):
  captured/s  frames ScreenCaptureKit delivered with pixels
  static/s    of those, skipped as a repeat of the picture already sent
  encoded/s   frames submitted to the hardware encoder
  sent/s      encoded frames handed to the connection; sentKbps p50/p90
  pace        share of windows in each Auto state at the moment of logging
  heat        windows per thermal state
  newer fields when the log has them: meaningful/repeating/duplicate frames
  per second, change-detection CPU (probe ms per s) and the capture cap.
  phone       PHONE-STATS: displayed fps, stalls, e2e p50/p95, thermal
Energy and battery are not in the log: measure them separately (see
docs or the procedure that came with this tool). Output holds numbers only,
never window titles, text or pixels.

Exit codes: 0 done, 1 selftest failure, 2 unusable input.
"""

import argparse
import json
import re
import statistics
import sys

LINE_TIME = re.compile(r"^\[(\d\d):(\d\d):(\d\d)(?:\.(\d+))?\]\s+(.*)$")
FIELD = re.compile(r"(\w+)=([^\s]+)")
DAY = 24 * 3600

SAMPLE = """\
[21:37:42.592] videoWork: 10.0s target=30fps reason=requested pace=changing@15fps heat=nominal video=on captured=500 static=0 encoded=168 sent=167 sentFps=16.7 sentKbps=917 encoderKbps=18000
[21:37:52.637] videoWork: 10.0s target=30fps reason=requested pace=changing@15fps heat=nominal video=on captured=550 static=0 encoded=150 sent=151 sentFps=15.0 sentKbps=268 encoderKbps=18000
[21:37:55.000] PHONE-STATS {"fps":15,"stalls":15,"e2e50":15,"e2e95":18,"thermal":1,"mbps":0.3,"capFps":57} | mac enc↓=0 net↓=0 pending=0
[21:38:02.663] videoWork: 10.0s target=30fps reason=requested pace=idle@2fps heat=nominal video=on captured=100 static=3 encoded=20 sent=20 sentFps=2.0 sentKbps=40 encoderKbps=18000 meaningful=0 repeating=97 duplicate=3 probeMs=12.5 captureCap=10
[21:38:12.700] videoWork: 10.0s target=60fps reason=requested pace=fixed heat=serious video=on captured=600 static=0 encoded=600 sent=600 sentFps=60.0 sentKbps=900 encoderKbps=9000
[21:38:15.000] PHONE-STATS {"fps":2,"stalls":0,"e2e50":20,"e2e95":30,"thermal":2} | mac enc↓=0 net↓=0 pending=0
"""


def seconds_of_day(match):
    h, m, s, frac = match.group(1), match.group(2), match.group(3), match.group(4) or "0"
    return int(h) * 3600 + int(m) * 60 + int(s) + float("0." + frac)


def parse_time(text):
    parts = text.strip().split(":")
    if len(parts) != 3 or not all(p.replace(".", "", 1).isdigit() for p in parts):
        raise ValueError("time must be HH:MM:SS, got %r" % text)
    return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])


def number(value):
    try:
        return float(value.rstrip("fps").rstrip("s")) if value.endswith(("fps", "s")) else float(value)
    except ValueError:
        return None


def parse(lines):
    """videoWork windows and PHONE-STATS samples, each with its time of day (seconds)."""
    windows, phone = [], []
    for raw in lines:
        match = LINE_TIME.match(raw.rstrip("\n"))
        if not match:
            continue
        at, body = seconds_of_day(match), match.group(5)
        if body.startswith("videoWork: "):
            fields = dict(FIELD.findall(body))
            span = number(body.split()[1])
            if span is None or span <= 0:
                continue
            window = {"at": at, "seconds": span, "pace": fields.get("pace", "?"), "heat": fields.get("heat", "?"),
                      "target": fields.get("target", "?"), "video": fields.get("video", "?")}
            for key in ("captured", "static", "encoded", "sent", "sentKbps", "encoderKbps", "meaningful",
                        "repeating", "duplicate", "probeMs", "captureCap"):
                if key in fields:
                    window[key] = number(fields[key])
            windows.append(window)
        elif body.startswith("PHONE-STATS "):
            text = body[len("PHONE-STATS "):].split(" | ")[0]
            try:
                stats = json.loads(text)
            except ValueError:
                continue
            if isinstance(stats, dict):
                phone.append({"at": at, **{k: v for k, v in stats.items() if isinstance(v, (int, float))}})
    return windows, phone


def unwrap(items):
    """Times that run past midnight keep increasing."""
    offset, last = 0, None
    for item in items:
        if last is not None and item["at"] + offset < last - 12 * 3600:
            offset += DAY
        item["t"] = item["at"] + offset
        last = item["t"]
    return items


def pace_kind(pace):
    return "fixed" if pace == "fixed" else "auto"


def auto_segments(windows):
    """Consecutive windows with the same kind (Auto or fixed) and target."""
    segments = []
    for w in windows:
        key = (pace_kind(w["pace"]), w["target"])
        if segments and segments[-1]["key"] == key and w["t"] - segments[-1]["end"] <= 30:
            segments[-1]["end"] = w["t"]
        else:
            segments.append({"key": key, "start": w["t"] - w["seconds"], "end": w["t"]})
    return [{"label": "%s %s #%d" % (s["key"][0], s["key"][1], i + 1), "start": s["start"], "end": s["end"]}
            for i, s in enumerate(segments)]


def percentile(values, p):
    if not values:
        return None
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(p * len(ordered)))]


def summarise(label, start, end, windows, phone):
    chosen = [w for w in windows if start < w["t"] <= end]
    samples = [s for s in phone if start < s["t"] <= end]
    span = sum(w["seconds"] for w in chosen)
    out = {"label": label, "windows": len(chosen), "seconds": round(span, 1)}
    if not chosen:
        return out

    def rate(key):
        present = [w for w in chosen if key in w]
        seconds = sum(w["seconds"] for w in present)
        return round(sum(w[key] for w in present) / seconds, 2) if present and seconds > 0 else None

    for key in ("captured", "static", "encoded", "sent", "meaningful", "repeating", "duplicate", "probeMs"):
        out[key + "PerSec"] = rate(key)
    kbps = [w["sentKbps"] for w in chosen if "sentKbps" in w]
    out["sentKbpsP50"] = percentile(kbps, 0.5)
    out["sentKbpsP90"] = percentile(kbps, 0.9)
    out["sentKbpsMean"] = round(sum(w["sentKbps"] * w["seconds"] for w in chosen if "sentKbps" in w) / span, 1)
    caps = sorted({int(w["captureCap"]) for w in chosen if "captureCap" in w})
    out["captureCaps"] = caps or None
    paces, heats = {}, {}
    for w in chosen:
        paces[w["pace"]] = paces.get(w["pace"], 0) + 1
        heats[w["heat"]] = heats.get(w["heat"], 0) + 1
    out["pace"] = {k: round(100.0 * v / len(chosen)) for k, v in sorted(paces.items())}
    out["heat"] = dict(sorted(heats.items()))
    if samples:
        for key in ("fps", "stalls", "e2e50", "e2e95"):
            values = [s[key] for s in samples if key in s]
            out["phone_" + key + "_p50"] = statistics.median(values) if values else None
        thermals = [s["thermal"] for s in samples if "thermal" in s]
        out["phone_thermal_max"] = max(thermals) if thermals else None
    return out


def fmt(value):
    if value is None:
        return "n/a"
    if isinstance(value, float):
        return ("%.2f" % value).rstrip("0").rstrip(".")
    if isinstance(value, dict):
        return ", ".join("%s %s" % (k, v) for k, v in value.items())
    if isinstance(value, list):
        return "/".join(str(v) for v in value)
    return str(value)


COLUMNS = [("segment", "label"), ("windows", "windows"), ("captured/s", "capturedPerSec"),
           ("static/s", "staticPerSec"), ("encoded/s", "encodedPerSec"), ("sent/s", "sentPerSec"),
           ("kbps p50", "sentKbpsP50"), ("kbps p90", "sentKbpsP90"), ("meaningful/s", "meaningfulPerSec"),
           ("repeating/s", "repeatingPerSec"), ("duplicate/s", "duplicatePerSec"), ("probe ms/s", "probeMsPerSec"),
           ("capture cap", "captureCaps"), ("pace %", "pace"), ("heat", "heat"), ("phone fps", "phone_fps_p50"),
           ("phone stalls", "phone_stalls_p50"), ("e2e p50", "phone_e2e50_p50"), ("phone thermal", "phone_thermal_max")]


def markdown(rows):
    lines = ["| " + " | ".join(c[0] for c in COLUMNS) + " |", "|" + " --- |" * len(COLUMNS)]
    for row in rows:
        lines.append("| " + " | ".join(fmt(row.get(key)) for _, key in COLUMNS) + " |")
    lines.append("")
    lines.append("Rates from the Mac log's videoWork windows. Energy and battery: not in the log (unmeasured here).")
    return "\n".join(lines)


def segments_from_args(specs):
    out = []
    for spec in specs:
        if "=" not in spec or "-" not in spec.split("=", 1)[1]:
            raise ValueError("segment must be LABEL=HH:MM:SS-HH:MM:SS, got %r" % spec)
        label, span = spec.split("=", 1)
        start, end = (parse_time(t) for t in span.split("-", 1))
        if end <= start:
            end += DAY
        out.append({"label": label.strip(), "start": start, "end": end})
    return out


def report(lines, specs, as_json=False):
    windows, phone = parse(lines)
    unwrap(windows)
    unwrap(phone)
    if not windows:
        raise ValueError("no videoWork lines in the log")
    segments = segments_from_args(specs) if specs else auto_segments(windows)
    if specs:
        # A range given on the log's clock may sit on the log's second day.
        first = windows[0]["t"]
        for s in segments:
            if s["end"] < first:
                s["start"] += DAY
                s["end"] += DAY
    rows = [summarise(s["label"], s["start"], s["end"], windows, phone) for s in segments]
    return json.dumps(rows, indent=2, sort_keys=True) if as_json else markdown(rows)


def selftest():
    rows = json.loads(report(SAMPLE.splitlines(), [], as_json=True))
    checks = [
        (len(rows), 2, "segments: Auto at 30, fixed at 60"),
        (rows[0]["windows"], 3, "three Auto windows"),
        (rows[0]["capturedPerSec"], 38.33, "captured per second"),
        (rows[0]["encodedPerSec"], 11.27, "encoded per second"),
        (rows[0]["meaningfulPerSec"], 0.0, "new fields only where present"),
        (rows[0]["captureCaps"], [10], "capture cap"),
        (rows[0]["phone_stalls_p50"], 15, "phone stalls"),
        (rows[1]["heat"], {"serious": 1}, "heat"),
    ]
    named = json.loads(report(SAMPLE.splitlines(), ["idle=21:37:55-21:38:05"], as_json=True))
    checks.append((named[0]["pace"], {"idle@2fps": 100}, "a labelled range"))
    failures = [(name, got, want) for got, want, name in checks if got != want]
    for name, got, want in failures:
        print("FAIL %s: got %r want %r" % (name, got, want))
    print("selftest: %d checks, %d failed" % (len(checks), len(failures)))
    return 1 if failures else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("log", nargs="?", help="the Mac app's log file")
    parser.add_argument("--segment", action="append", default=[], help="LABEL=HH:MM:SS-HH:MM:SS (repeatable)")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    if not args.log:
        parser.print_usage(sys.stderr)
        return 2
    try:
        with open(args.log, encoding="utf-8", errors="replace") as handle:
            print(report(handle, args.segment, args.json))
    except (OSError, ValueError) as error:
        print("pacing_report: %s" % error, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
