#!/usr/bin/env python3
"""Summarises SlimePlay stream records (see scripts/pull-logs.sh and Sources/Core/SessionLog.swift).

    scripts/session-report.py logs/<device>            every stream, newest last, then what to look at
    scripts/session-report.py logs/<device> --last 5   only the newest five
    scripts/session-report.py one-record.jsonl -v      one stream, with its ten-second lines and warnings
"""
import collections
import glob
import json
import os
import sys


def load(path):
    lines = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for raw in f:
            try:
                lines.append(json.loads(raw))
            except ValueError:
                pass  # a line cut short when the app was closed
    if not lines or lines[0].get("e") != "start":
        return None
    start = lines[0]
    stats = [l for l in lines if l.get("e") == "stats"]
    end = next((l for l in reversed(lines) if l.get("e") == "end"), None)
    if end is None:
        # The app was closed mid-stream: rebuild the totals from the ten-second lines
        seconds = int(lines[-1].get("t", 0))
        n = max(len(stats), 1)
        end = {
            "seconds": seconds, "unfinished": True,
            "fps": sum(s.get("fps", 0) for s in stats) / n, "fpsMin": min([s.get("fpsMin", 0) for s in stats] or [0]),
            "mbps": sum(s.get("mbps", 0) for s in stats) / n, "lost": sum(s.get("lost", 0) for s in stats),
            "rttMax": max([s.get("rttMax", 0) for s in stats] or [0]),
            "audioGaps": sum(s.get("audioGaps", 0) for s in stats),
            "audioTrimMs": sum(s.get("audioTrimMs", 0) for s in stats),
        }
    return {"path": path, "start": start, "end": end, "stats": stats, "lines": lines}


def flags(session):
    end = session["end"]
    minutes = max(end.get("seconds", 0) / 60, 0.5)
    out = []
    if end.get("problem"):
        out.append("dropped")
    if end.get("unfinished"):
        out.append("unfinished")
    if end.get("audioGaps", 0) / minutes >= 2:
        out.append("audio gaps")
    if end.get("audioTrimMs", 0) / minutes >= 300:
        out.append("audio trimmed")
    if end.get("lost", 0) / minutes >= 30:
        out.append("lost frames")
    if end.get("rttMax", 0) >= 60:
        out.append("slow network")
    return out


def length(seconds):
    return f"{seconds // 60}m{seconds % 60:02d}s" if seconds >= 60 else f"{seconds}s"


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("-")]
    verbose = "-v" in sys.argv
    last = None
    if "--last" in sys.argv:
        last = int(sys.argv[sys.argv.index("--last") + 1])
        args = [a for a in args if a != str(last)]
    if not args:
        sys.exit(__doc__)
    paths = []
    for arg in args:
        paths += sorted(glob.glob(os.path.join(arg, "*.jsonl"))) if os.path.isdir(arg) else [arg]
    sessions = [s for s in map(load, paths) if s]
    sessions.sort(key=lambda s: s["start"].get("date", ""))
    if last:
        sessions = sessions[-last:]
    if not sessions:
        sys.exit("No stream records found.")

    print(f"{'when (UTC)':<17}{'kind':<6}{'length':>8}{'fps':>7}{'low':>5}{'Mbps':>7}{'lost':>6}{'rtt':>5}{'gaps':>6}{'trim':>7}  notes")
    for s in sessions:
        start, end = s["start"], s["end"]
        notes = ", ".join(flags(s))
        print(f"{start.get('date', '')[:16].replace('T', ' '):<17}{start.get('kind', ''):<6}"
              f"{length(int(end.get('seconds', 0))):>8}{end.get('fps', 0):>7.1f}{int(end.get('fpsMin', 0)):>5}"
              f"{end.get('mbps', 0):>7.1f}{int(end.get('lost', 0)):>6}{end.get('rttMax', 0):>5.0f}"
              f"{int(end.get('audioGaps', 0)):>6}{int(end.get('audioTrimMs', 0)):>6}ms  {notes}")
        if end.get("problem"):
            print(f"{'':17}ended: {end['problem']}")

    # Per kind of stream: is it getting better? Compares the newest streams with the ones before them.
    print()
    by_kind = collections.defaultdict(list)
    for s in sessions:
        if s["end"].get("seconds", 0) >= 30:
            by_kind[s["start"].get("kind", "?")].append(s)
    for kind, group in sorted(by_kind.items()):
        def per_minute(items, key):
            minutes = sum(i["end"].get("seconds", 0) for i in items) / 60
            return sum(i["end"].get(key, 0) for i in items) / minutes if minutes else 0
        recent, earlier = group[-5:], group[:-5]
        line = (f"{kind}: {len(group)} streams · newest {len(recent)}: {per_minute(recent, 'audioGaps'):.1f} audio gaps/min, "
                f"{per_minute(recent, 'lost'):.1f} lost frames/min, "
                f"{sum(1 for i in recent if i['end'].get('problem'))} dropped")
        if earlier:
            line += (f" · before that: {per_minute(earlier, 'audioGaps'):.1f} gaps/min, "
                     f"{per_minute(earlier, 'lost'):.1f} lost/min, {sum(1 for i in earlier if i['end'].get('problem'))} dropped")
        print(line)

    # The warnings seen most, with numbers blanked so the same message counts once
    import re
    counts = collections.Counter()
    for s in sessions:
        for l in s["lines"]:
            if l.get("e") == "core":
                counts[re.sub(r"\d+", "#", l.get("m", ""))[:110]] += 1
    if counts:
        print("\nMost common warnings:")
        for message, count in counts.most_common(8):
            print(f"{count:>6}×  {message}")

    if verbose:
        for s in sessions:
            print(f"\n== {s['path']}")
            for l in s["lines"]:
                rest = {k: v for k, v in l.items() if k not in ("t", "e")}
                text = rest.pop("m", None)
                detail = text if text is not None and not rest else json.dumps(rest, separators=(", ", ": "))
                print(f"{l.get('t', 0):>8.1f}  {l.get('e', ''):<10} {detail}")


if __name__ == "__main__":
    main()
