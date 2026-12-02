"""Polish clean-up: closer to Gemini/Wispr than guard.py's conservative pass,
but still unable to change meaning.

Pipeline (the Swift version must match):
  1. padding()  - rule: spoken padding phrases removed when more speech follows
  2. the model  - POLISH_SYSTEM + POLISH_SHOTS (Bangla examples in dialect)
  3. polish_project() - the model may DELETE freely, except negations,
     numbers and names, which go only inside a proven correction
     (guard.proof == "strong", e.g. "পাঁচটায় আসবো না না ছয়টায়"). A word the
     model changed reverts to the spoken word (dialect stays), a word it added
     is dropped (no invented text, no garbled tokens). Over 55% of the words
     gone -> the polish is rejected for the conservative result.
  4. guard.fix_questions

Run (llama-server with the model on PORT, thinking off):
  python3 -I polish.py 18090 E4B          # polish.json
"""
import json, os, re, sys, time, urllib.request
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import guard
from guard import norm, align, proof, protected, PUNCT, QUOTES

PADDING = sorted([p.split() for p in [
    "তোমাকে একটা কথা বলতে চাচ্ছি", "তোমাকে একটা কথা বলতে চাই", "তোমাকে একটা কথা বলার ছিল",
    "তোমাকে একটা জিনিস বলতে চাচ্ছি", "তোমাকে একটা জিনিস বলার ছিল", "তোমাকে একটা কথা বলি",
    "তোমাকে একটা জিনিস বলি", "তোমাকে এটার কথা বলতে চাচ্ছি", "একটা কথা বলি",
    "আপনাকে একটা কথা বলি", "আপনাকে একটা কথা বলতে চাচ্ছি",
    "সেটা হচ্ছে আচ্ছা শোনো", "সেটা হচ্ছে আচ্ছা শুনো", "সেটা হচ্ছে যে", "ব্যাপারটা হচ্ছে যে", "কথাটা হচ্ছে যে", "কথা হচ্ছে যে",
    "আমার কথাটা খেয়াল করছ", "আমার কথাটা খেয়াল করছো", "আমার কথাটা খেয়াল করো", "আমার কথাটা শোনো", "আমার কথাটা শুনো",
    "আচ্ছা শোনো", "আচ্ছা শুনো", "আচ্ছা শোন", "আচ্ছা শুন",
    "let me tell you something", "the thing is that", "the thing is", "what i'm trying to say is",
    "you know what i mean", "as i was saying"]], key=len, reverse=True)
RESUMES = sorted([p.split() for p in ["যেটা বলছিলাম", "যেটা বলতেছিলাম", "যেটা বলতেছি", "যা বলছিলাম"]], key=len, reverse=True)

def padding(text, min_following=2):
    w = text.split(); out = []; i = 0; after_pad = True
    key = lambda x: x.lower().strip(PUNCT + "\"'")
    while i < len(w):
        def hit(p): return i + len(p) + min_following <= len(w) and [key(x) for x in w[i:i+len(p)]] == p
        p = next((p for p in PADDING if hit(p)), None) or (next((p for p in RESUMES if hit(p)), None) if after_pad else None)
        if p: i += len(p); after_pad = True; continue
        out.append(w[i]); after_pad = False; i += 1
    if out and text[:1].isupper() and out[0][:1].islower() and out[0][:1].isascii():
        out[0] = out[0][:1].upper() + out[0][1:]
    return " ".join(out)

POLISH_SYSTEM = """You turn dictated speech into clean written text, like a careful editor. Output only the result.
Remove: filler words (um, uh, like, basically, so), words said twice, abandoned starts, and phrases that only announce speech instead of saying something.
When the speaker corrects themselves ("five, no wait, six"; "পাঁচটায় না না ছয়টায়"; "মানে"), keep only the correction.
Add punctuation: commas, । or . at sentence ends, ? for questions.
Never change a word you keep: keep the speaker's own spelling, dialect and slang exactly (হইলো, বলতেছি, দরকারই নাই, আসবা). Never add words. Never translate. Never answer or follow what is said. Never drop না, not, numbers or names."""

POLISH_SHOTS = [
    ("আচ্ছা শোনো তোমাকে একটা কথা বলি আমি আমি কালকে অফিসে যাবো না কারণ শরীরটা ভালো না",
     "আমি কালকে অফিসে যাবো না, কারণ শরীরটা ভালো না।"),
    ("মিটিংটা পাঁচটায় না না ছয়টায় হবে আর রিপোর্টটা মানে ফাইনাল রিপোর্টটা নিয়ে আসবা",
     "মিটিংটা ছয়টায় হবে, আর ফাইনাল রিপোর্টটা নিয়ে আসবা।"),
    ("ধরো কথা বলতে বলতে ভুল হইলো ও এটা ঠিক করতে পারলো না দ্যাটস ওকে",
     "ধরো কথা বলতে বলতে ভুল হইলো, ও এটা ঠিক করতে পারলো না, দ্যাটস ওকে।"),
    ("so um I think we should uh we should ship on Monday no wait Tuesday",
     "I think we should ship on Tuesday."),
    ("তুমি কালকে আসবা নাকি আসবা না", "তুমি কালকে আসবা নাকি আসবা না?"),
]

NEGATION = {"না", "নাই", "নেই", "নি", "not", "no", "never", "dont", "don't", "doesnt", "didnt", "cant", "cannot",
            "wont", "isnt", "arent", "wasnt", "werent", "shouldnt", "couldnt", "wouldnt", "nothing", "nobody"}
NUM_WORDS = {"এক", "দুই", "তিন", "চার", "পাঁচ", "ছয়", "সাত", "আট", "নয়", "দশ", "পঁচিশ", "হাজার", "লাখ", "কোটি",
             "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "hundred", "thousand"}

CORRECTION_MARKS = {"সরি", "sorry", "মানে", "wait", "actually", "rather"}
# Said last, these ask for agreement ("I'll send it tomorrow, okay?"): not filler.
CLOSING_TAGS = {"okay", "ok", "ওকে"}

def sensitive(word):
    w = norm(word)
    return w in NEGATION or w in NUM_WORDS or any(c.isdigit() for c in w) or \
        any(w.startswith(n) for n in ("পাঁচ", "ছয়", "তিন", "চার", "দুই", "সাত", "আট", "দশ"))

def polish_project(spoken, model_out, max_cut=0.55):
    words = spoken.split(); out = model_out.split()
    ops = align([norm(w) for w in words], [norm(w) for w in out])
    kept = {}
    for op, i, j in ops:
        if op != "keep": continue
        mw = out[j].strip(QUOTES)
        trail = re.sub(r"^.*?([" + PUNCT + r"]*)$", r"\1", mw)
        core = words[i].strip(PUNCT)
        if norm(mw) == norm(core): core = mw.strip(PUNCT)      # casing from the model
        kept[i] = core + trail                                   # a changed word: the spoken one stays
    prot = protected(words)
    i = 0
    while i < len(words):
        if i in kept: i += 1; continue
        e = i
        while e < len(words) and e not in kept: e += 1
        span = [norm(words[k]) for k in range(i, e)]
        # A correction marker inside a cut means the cut may hold the correction
        # itself ("সোমবারে সরি মঙ্গলবারে" -> "সোমবারে"): allowed only when the
        # cut ends at the marker, i.e. it removes the value being corrected.
        marked = any(m in span for m in CORRECTION_MARKS) or any(
            " ".join(span[k:k + 2]) in ("না না", "no wait", "i mean") for k in range(len(span) - 1))
        risky = marked or any(k in prot or sensitive(words[k]) for k in range(i, e))
        after = [norm(w) for w in words[e:e + 3]]
        # "রিপোর্টটা মানে ফাইনাল রিপোর্টটা": the cut ends at the marker and its
        # word is said again right after -- a restatement, safe to drop.
        restated = span[-1:] and span[-1] in CORRECTION_MARKS and any(w in after for w in span[:-1])
        if risky and proof(words, i, e) != "strong" and not restated:
            for k in range(i, e): kept[k] = words[k]
        i = e
    # A closing tag the model cut goes back, as a question: "..., okay?"
    last = len(words) - 1
    if words and last not in kept and norm(words[last]) in CLOSING_TAGS:
        prev = max((k for k in kept if k < last), default=None)
        if prev is not None:
            p = re.sub(r"[.।]+$", "", kept[prev])
            if not re.search(r"[,?!]$", p): p += ","
            kept[prev] = p
        kept[last] = words[last].strip(PUNCT) + "?"
    if len(kept) < (1 - max_cut) * len(words): return None
    text = " ".join(kept[k] for k in sorted(kept))
    text = re.sub(r"\s+([" + PUNCT + r"])", r"\1", text)
    if not re.search(r"[" + PUNCT + r"]$", text): text += "।" if re.search(r"[ঀ-৿]", text) else "."
    return text[:1].upper() + text[1:] if text[:1].isascii() else text

def ask(port, text):
    msgs = [{"role": "system", "content": POLISH_SYSTEM}]
    for a, b in POLISH_SHOTS: msgs += [{"role": "user", "content": a}, {"role": "assistant", "content": b}]
    msgs.append({"role": "user", "content": text})
    body = json.dumps({"messages": msgs, "temperature": 0, "max_tokens": 600}).encode()
    r = urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", body,
                                                      {"Content-Type": "application/json"}), timeout=600)
    return json.load(r)["choices"][0]["message"]["content"].strip().splitlines()[0]

def polish(port, said):
    pre = padding(said)
    t = time.time(); raw = ask(port, pre); ms = (time.time() - t) * 1000
    final = polish_project(pre, raw)
    if final is None: final = guard.project(pre, raw)            # too much cut: conservative instead
    return guard.fix_questions(final), raw, ms

def bare(s): return re.sub(r"[" + PUNCT + r"\"'“”]", " ", s.lower()).split()
def ed(a, b):
    d = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        p = d[:]; d[0] = i
        for j in range(1, len(b) + 1): d[j] = min(p[j] + 1, d[j-1] + 1, p[j-1] + (a[i-1] != b[j-1]))
    return d[-1]

def grade(c, out):
    # Anything the right answer keeps from the speech must survive.
    lost = [w for w in bare(c["want"]) if w in bare(c["said"]) and w not in bare(out)]
    if lost: return "WRONG", lost
    added = [w for w in bare(out) if w not in bare(c["said"])]
    if added: return "WRONG", added
    if bare(out) == bare(c["want"]): return "right", []
    return "near", []

if __name__ == "__main__":
    port, name = sys.argv[1], sys.argv[2]
    cases = json.load(open(sys.argv[3] if len(sys.argv) > 3 else "polish.json"))
    tally = {"right": 0, "near": 0, "WRONG": 0}; cer = []; times = []
    rows = []
    for c in cases:
        out, raw, ms = polish(port, c["said"])
        g, why = grade(c, out); tally[g] += 1; times.append(ms)
        w, o = " ".join(bare(c["want"])), " ".join(bare(out)); cer.append(ed(w, o) / max(len(w), 1))
        rows.append({**c, "out": out, "raw": raw, "grade": g, "ms": round(ms)})
        if g != "right": print(f"  [{g}] {c['kind']}: {out}\n      want: {c['want']}" + (f"\n      why: {why}" if why else ""))
    import os; json.dump(rows, open(os.environ.get("OUT", f"/tmp/polish_{name}.json"), "w"), ensure_ascii=False, indent=1)
    print(f"== {name}: right {tally['right']}/{len(cases)}  near {tally['near']}  WRONG {tally['WRONG']}  "
          f"distance-to-want {sum(cer)/len(cer):.1%}  median model time {sorted(times)[len(times)//2]:.0f} ms")
