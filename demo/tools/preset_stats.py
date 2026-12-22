#!/usr/bin/env python3
"""Derive data-driven preset deltas from EqDemo --analysis-csv samples.

Usage:
    python3 tools/preset_stats.py samples.csv [more.csv ...]

Reads the CSV written by `EqDemo --analysis-csv PATH` (columns: time, artist, title,
genre, rms_dbfs, rel0..9, dev0..9, corr0..9). Groups the samples by preset (using the
same coarse genre → preset mapping as Sources/EqDemo/Presets.swift) and computes, for
each preset, the median deviation per band. The suggested delta is the median deviation
clipped to ±3 dB and mean-removed (the preset compensates the genre's typical bias
relative to the measured target).

Prints a summary per preset plus a Swift snippet for `Presets.all`.
"""
import csv
import math
import statistics
import sys

BANDS = 10
PRESET_ORDER = ["flat", "pop", "rock", "edm", "hiphop", "jazz", "classical", "rnb", "vocal"]


def map_genre(genre: str):
    """Same coarse mapping as Presets.forGenre (returns preset key or None)."""
    g = (genre or "").strip().lower()
    if not g:
        return None
    zh = [
        (["嘻哈", "说唱", "饶舌"], "hiphop"),
        (["摇滚", "金属", "朋克"], "rock"),
        (["电子", "电音", "舞曲", "浩室", "铁克诺"], "edm"),
        (["爵士", "蓝调"], "jazz"),
        (["古典", "歌剧", "管弦"], "classical"),
        (["节奏布鲁斯", "灵魂乐"], "rnb"),
        (["人声", "播客", "有声书", "演讲"], "vocal"),
        (["流行", "国语", "华语", "粤语", "民谣", "原声", "乡村"], "pop"),
    ]
    for keys, name in zh:
        if any(k in g for k in keys):
            return name
    if "hip" in g or "rap" in g:
        return "hiphop"
    if "rock" in g or "metal" in g or "punk" in g:
        return "rock"
    if any(k in g for k in ("electro", "dance", "edm", "house", "techno", "trance")):
        return "edm"
    if "jazz" in g or "blues" in g:
        return "jazz"
    if "classical" in g or "opera" in g or "orchestra" in g:
        return "classical"
    if "rnb" in g or "r&b" in g or "soul" in g:
        return "rnb"
    if any(k in g for k in ("vocal", "podcast", "audiobook", "speech")):
        return "vocal"
    if "pop" in g:
        return "pop"
    return None


def main(paths):
    samples = {k: [] for k in PRESET_ORDER}
    skipped = 0
    for path in paths:
        with open(path, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            if not reader.fieldnames or "dev0" not in reader.fieldnames:
                print(f"skip {path}: no dev0 column")
                continue
            for row in reader:
                preset = map_genre(row.get("genre", ""))
                if preset is None:
                    skipped += 1
                    continue
                try:
                    dev = [float(row[f"dev{i}"]) for i in range(BANDS)]
                except (KeyError, ValueError):
                    skipped += 1
                    continue
                samples[preset].append(dev)

    print(f"{'preset':10} {'n':>4}  median dev[10]                                              suggested delta[10]")
    for key in PRESET_ORDER:
        rows = samples[key]
        if not rows:
            print(f"{key:10} {0:4}  (no data)")
            continue
        med = [statistics.median(r[i] for r in rows) for i in range(BANDS)]
        delta = [max(-3.0, min(3.0, -m)) for m in med]
        mean = sum(delta) / BANDS
        delta = [d - mean for d in delta]
        print(f"{key:10} {len(rows):4}  " + " ".join(f"{m:+5.1f}" for m in med)
              + "   " + " ".join(f"{d:+5.1f}" for d in delta))
    if skipped:
        print(f"({skipped} rows skipped: unknown genre or bad row)")

    print("\nSwift snippet (apply where the preset has enough samples):")
    for key in PRESET_ORDER:
        rows = samples[key]
        if not rows:
            continue
        med = [statistics.median(r[i] for r in rows) for i in range(BANDS)]
        delta = [max(-3.0, min(3.0, -m)) for m in med]
        mean = sum(delta) / BANDS
        delta = [round(d - mean, 1) for d in delta]
        print(f'"{key}": EQPreset(name: "{key}", gains: {delta}, preamp: 0),')


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    main(sys.argv[1:])
