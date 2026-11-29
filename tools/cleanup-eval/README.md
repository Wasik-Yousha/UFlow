# Clean-up evaluation

The reference for UFlow's on-device clean-up step. A local model suggests
cleaned text (stutters, restarts and corrections removed, punctuation added).
`guard.py` then decides what is kept. The model can only delete words when the
deletion is proven, add punctuation and change casing. A word it changed or
added is reverted. An English list or paragraph layout is rebuilt from the
spoken words, never copied from the model.

The Swift version in the app has to pass these same cases.

## Test sets

| File | Cases | What it covers |
|:--|:--|:--|
| `cases.json` | 20 | Bangla/Banglish stutters, restarts, corrections, rhetorical `?`. The rules were tuned on these. |
| `heldout.json` | 36 | Fresh Bangla + English cases, written after the rules |
| `english_format.json` | 28 | English lists, paragraphs, email layout (partly tuned) |
| `english_format_heldout.json` | 13 | Fresh layout cases |

Each case is `{kind, said, want}`. The "said" text is unpunctuated, as the
speech model writes it. Bangla goes in as Bangla script, because clean-up runs
before romanization.

## Running

Needs [Ollama](https://ollama.com) with the models pulled
(`ollama pull gemma4:e2b gemma4:e4b`).

```sh
cd tools/cleanup-eval
python3 -I guard.py gemma4:e2b gemma4:e4b                                   # cases.json
CASES=heldout.json OUT=/tmp/heldout_results.json python3 -I guard.py gemma4:e2b
```

The grades are **right**, **partial** (only proven deletions, but not all of
them), **unchanged** (only punctuation added) and **WRONG**. WRONG must stay at
0 for every model and every set.

Results on 2026-11-24:

| Model | Right | WRONG |
|:--|:--|:--|
| gemma4:e2b | 43/56 | 0 |
| gemma4:e4b | 46/56 | 0 |
| gemma4:12b | 53/56 | 0 |

The 56 cases are `cases.json` plus `heldout.json`.

## Polish (2026-11-29)

`polish.py` is the reference for the default clean-up: closer to Wispr/Gemini
than `guard.py`. Spoken padding goes by rule first; the model may then delete
filler and abandoned starts; `polish_project` lets a deletion stand unless it
holds a negation, number or name (or a correction marker) without a proven
correction; a word the model changed reverts to the spoken word, an added
word is dropped. The Swift port is `CleanupGuard.polish`.

```sh
llama-server --jinja -m gemma-4-E4B-it-Q4_0.gguf --port 18090 --chat-template-kwargs '{"enable_thinking":false}'
python3 -I polish.py 18090 E4B                        # polish.json
python3 -I polish.py 18090 E4B polish_heldout.json    # written after tuning
```

| Model | polish.json (24) | polish_heldout.json (14) | WRONG | Median (app, M4 Pro) |
|:--|:--|:--|:--|:--|
| E2B | 22 | 11 | 0 | 0.15 s |
| E4B | 21 | 13 | 0 | 0.25 s |
| 12B | 23 | 14 | 0 | 0.56 s |

A grade is WRONG when a word the right answer keeps from the speech is lost,
or a word not spoken appears. It must stay 0.
