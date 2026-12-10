#!/usr/bin/env python3
"""seed-cues.py <caches/VJDeck/waveforms dir> <media file> [--hotcues a,b,..] [--markers a,b] [--range s,e] [--cue x]

Writes VJDeck's pending waveform metadata sidecar (<key>.metadata.json) for a media file,
so hot cues, markers, the playback range and the CUE point are there when the file loads.
Positions are normalized 0-1. Mirrors WaveformCache.contentCacheKey in Sources/Models/WaveformData.swift.
"""
import argparse, hashlib, json, os

CHUNK = 64 * 1024

def cache_key(path):
    size = os.path.getsize(path)
    chunk = min(CHUNK, size)
    middle = size // 2
    offsets = sorted({0, middle - chunk // 2 if middle > chunk // 2 else 0, size - chunk if size > chunk else 0})
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for off in offsets:
            f.seek(off)
            data = f.read(chunk)
            if not data:
                continue
            h.update(f"{off}:{len(data)}|".encode())
            h.update(data)
    return hashlib.sha256(f"v2|{os.path.basename(path)}|{size}|{h.hexdigest()}".encode()).hexdigest()

def floats(s):
    return [None if v in ('', '-') else float(v) for v in s.split(',')] if s else None

ap = argparse.ArgumentParser()
ap.add_argument('dir'); ap.add_argument('media')
ap.add_argument('--hotcues'); ap.add_argument('--markers'); ap.add_argument('--range'); ap.add_argument('--cue', type=float)
ap.add_argument('--print-key', action='store_true')
a = ap.parse_args()
key = cache_key(a.media)
if a.print_key:
    print(key); raise SystemExit
meta = {'hasCuePoint': a.cue is not None, 'hasPlaybackRange': a.range is not None}
if a.cue is not None: meta['cuePoint'] = a.cue
if a.hotcues: meta['hotCues'] = (floats(a.hotcues) + [None] * 8)[:8]
if a.markers: meta['markers'] = floats(a.markers)
if a.range:
    s, e = floats(a.range); meta['playbackRange'] = {'start': s, 'end': e}
os.makedirs(a.dir, exist_ok=True)
with open(os.path.join(a.dir, key + '.metadata.json'), 'w') as f:
    json.dump(meta, f)
print(key)
