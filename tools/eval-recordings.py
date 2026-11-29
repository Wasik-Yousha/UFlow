"""Measure UFlow on your own dictations.

With Settings -> Dictionary -> "Keep recordings to improve accuracy" on, each
dictation's audio is saved; "Correct text…" on a history entry records what
you actually said. This runs every corrected recording through the current
build, in the mode it was dictated in, and scores it against your correction.

  python3 -I tools/eval-recordings.py <debug UFlow binary> [store dir]

The binary is a Debug build (it has --transcribe), e.g.
  build/.../Debug/UFlow.app/Contents/MacOS/UFlow
Store dir defaults to ~/Library/Application Support/UFlow.
Scores: CER (characters) and WER (words), punctuation ignored, so they
measure what was heard, not how it was punctuated.
"""
import json, os, subprocess, sys, unicodedata
from collections import defaultdict

binary = sys.argv[1]
store = sys.argv[2] if len(sys.argv) > 2 else os.path.expanduser("~/Library/Application Support/UFlow")
records = json.load(open(os.path.join(store, "transcripts.json")))
cases = [r for r in records if r.get("audioFile") and r.get("correctedText")
         and os.path.exists(os.path.join(store, "recordings", r["audioFile"]))]
if not cases:
    sys.exit("No corrected recordings yet: turn on \"Keep recordings\", dictate, then \"Correct text…\" on entries.")

def words(t):
    return "".join(" " if unicodedata.category(c).startswith("P") else c for c in t.lower()).split()
def ed(a, b):
    d = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        p = d[:]; d[0] = i
        for j in range(1, len(b) + 1): d[j] = min(p[j] + 1, d[j-1] + 1, p[j-1] + (a[i-1] != b[j-1]))
    return d[-1]

by_mode = defaultdict(list)
for r in cases: by_mode[r.get("mode") or "auto"].append(r)
rows = []
for mode, rs in by_mode.items():
    paths = [os.path.join(store, "recordings", r["audioFile"]) for r in rs]
    out = subprocess.run([binary, "--transcribe", mode, *paths], capture_output=True, text=True, timeout=3600).stdout
    got = {l.split("\t")[0]: l.split("\t")[2] for l in out.splitlines() if l.count("\t") == 2}
    for r, p in zip(rs, paths):
        hyp = got.get(p, "")
        ref_w, hyp_w = words(r["correctedText"]), words(hyp)
        ref_c, hyp_c = " ".join(ref_w), " ".join(hyp_w)
        rows.append((mode, ed(ref_c, hyp_c), len(ref_c), ed(ref_w, hyp_w), len(ref_w), r["correctedText"], hyp))

total = lambda i, j: sum(x[i] for x in rows) / max(sum(x[j] for x in rows), 1)
print(f"{len(rows)} corrected recordings · CER {total(1, 2):.1%} · WER {total(3, 4):.1%}")
for mode in by_mode:
    m = [x for x in rows if x[0] == mode]
    print(f"  {mode:12s} {len(m):3d}  CER {sum(x[1] for x in m)/max(sum(x[2] for x in m),1):.1%}")
print("\nWorst five:")
for x in sorted(rows, key=lambda x: x[1] / max(x[2], 1), reverse=True)[:5]:
    print(f"  CER {x[1]/max(x[2],1):.0%} [{x[0]}]\n    said: {x[5]}\n    got:  {x[6]}")
