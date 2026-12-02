<p align="center">
  <img src="YouFlow/Resources/LogoMark.png" width="88" alt="">
</p>

<h1 align="center">UFlow</h1>

Dictation for macOS that looks like a boombox.
Hold Fn,   talk,   let go to STOP. The text lands where your cursor was, instantly.

### Too broke for Wispr Flow? Same. That's the entire origin story.

**Free.** Not free-trial, not free-tier. There is nothing to subscribe to, no account to make, and no server to send your voice to, because there is no server.

**Fast.** The model runs on your Mac, not on somebody's GPU in Virginia. English is transcribed while you're still talking, so the text is already waiting when you stop. No upload, no queue, no spinner.

**[Download UFlow 1.5.5](https://github.com/Wasik-Yousha/UFlow/releases/latest)** · macOS 14+ · Apple Silicon (M1 and later) · your voice never leaves the machine

Install in one line — paste into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/Wasik-Yousha/UFlow/main/scripts/install.sh | bash
```

## New in 1.5.3: one-click updates

When a new version is out, click **Update now** in the main window, the menu bar menu or the notification. UFlow downloads it, checks it's the genuine release, replaces itself and reopens, in a few seconds. No Terminal, no "UFlow Not Opened", and settings and permissions stay. If anything unexpected happens, it opens the installer in Terminal instead.

## New in 1.5.2: smoother on every Mac

- **Mac mini, Mac Studio, Mac Pro:** with no microphone plugged in, UFlow says so and shows the current input in the menu bar, instead of "input format is unavailable".
- **You'll know when there's an update.** UFlow checks every few hours and after your Mac wakes. A new version shows as an orange dot on the menu bar icon, a "ready" strip in the main window and one notification, each with **Update now**.
- **Downloads survive a bad connection.** The Bangla model and the clean-up model resume where they stopped after a drop. With no internet, UFlow says so and continues the Bangla download by itself once you're back online.
- **macOS 14 and 15:** if macOS hasn't downloaded its on-device English yet, UFlow tells you how (turn on Dictation once) instead of "not supported".

## New in 1.5.1: many more hotkeys

Settings → Shortcut: hold Fn, Right Option, Right Command, Control + Option and more, plus Space, any letter, number, F1–F20 or an arrow. Anything not listed: **Record a shortcut…** and press it. Keyboards without an Fn key work.

Settings now opens inside the main window (the gear at the right of the tabs), with only the everyday choices showing (shortcut, language, clean-up, sounds, open at login); the rest is under **More settings**.

## New in 1.5: voice notes, voice shortcuts, and it knows where you're typing

- **One mode for English and Bangla.** Pick *Automatic (English + Bangla)* and just talk: a sentence in English is typed by Apple's English model the moment you let go; anything with Bangla goes to the Bangla model and is typed in Bangla script. No switching.
- **Clean-up that polishes like an editor.** Filler, padding and abandoned starts go, and only your corrections stay ("পাঁচটায় না না ছয়টায় আসবো" → "ছয়টায় আসবো।"). Every word it keeps is exactly the word you said, in your own dialect, and it can never drop না/not, a number or a name. Measured on 38 test cases: 0 wrong outputs on every model (Settings → Clean-up → *Polish like an editor*).
- **Measure it on your own voice.** Optional: keep recordings of your dictations on your Mac, and "Correct text…" any that came out wrong; `tools/eval-recordings.py` scores every change against them.
- **Transcribe voice notes, offline.** Drop a WhatsApp or Telegram voice note (.opus), a Voice Memo (.m4a), an .mp3 or a .wav on the window — or use the waveform button in Transcriptions, *Transcribe Voice Note…* in the menu bar, or Finder's *Open With → UFlow*. Bangla, Banglish or English, up to 15 minutes, through the same models and clean-up as dictation.
- **Voice shortcuts.** Say "my email" and get your address; say "my signature" and get three lines. Dictionary → New entry → *Shortcut*, or `@my email => me@example.com` in dictionary.txt (`\n` for a new line).
- **Formats for the app you're in.** No lists or closing period in code editors and terminals, no line breaks in terminals (so a paste can't run a command), no closing period on one-line chat messages. Dictate into the middle of a sentence and the first word isn't capitalised. Your words never change. Settings → Clean-up → *Format for the app I'm in*.
- **A much better Bangla model.** Bangla mode now runs Indic-Transcribe-Flex (Bodhan AI / AI4Bharat) through CoreML. On a real 55-second Bangladeshi voice note, measured against Gemini's transcript, it gets 95% of characters right — the previous Whisper model got 82%, and lost the second half of long recordings entirely. Greetings, Dhaka colloquial forms and English words ("দ্যাটস ওকে", "প্রম্পট", "রিডান্ডেন্ট") come out right. One-time 1.1 GB download, macOS 15 and later; macOS 14 keeps the Whisper model. *Built with Indic-Transcribe-Flex from Bodhan AI / AI4Bharat.*
- **Long recordings are complete.** Audio is transcribed in pieces cut at pauses, so a long voice note no longer loses its second half.
- **Spoken padding is left out.** "আচ্ছা শোনো, তোমাকে একটা কথা বলি, সেটা হচ্ছে যে…" before what you actually say is dropped (Settings → Clean-up). Only those phrases go; your words are never changed.
- **Long Bangla dictations are faster.** After 10 seconds, Bangla is transcribed at each pause while you keep talking, so letting go only waits for the last few seconds (27 s of Bangla: 1.5 s → 0.7 s).
- **Runs on macOS 14 and 15 too.** English there uses Apple's older on-device recognizer.
- **Fewer phantom words.** A Bangla-mode "Thank you" or "ধন্যবাদ" out of silence is dropped when Whisper itself says nobody spoke.
- **Update check.** Once a day UFlow asks GitHub for the latest version number (nothing else is sent) and says so in the menu bar. Off in Settings → Interface.

## New in 1.4.1: more hotkeys, and hold works with every one

- Hold **Right Option**, **Right Command**, **Right Control**, **Right Shift**, or Control, Option, Command or Shift on either side. Keyboards without an Fn key now work.
- Pair it with a letter, a number, Space or F1–F12.
- Choosing a paired key no longer switches to tap-to-toggle: hold-to-talk is the default for every hotkey.
- A **Test** light in Settings shows when UFlow sees your key.

## New in 1.4: it cleans up after you

**Say it the way you'd say it.** UFlow now removes the stumbles and keeps the rest exactly as you said it:

| You say | UFlow types |
|:--|:--|
| I think, I think we should wait until the client replies | I think we should wait until the client replies. |
| Let's meet at five, no sorry, at six | Let's meet at 6. |
| There are three steps. First, download the app. Second, grant the permissions. Third, hold Fn and speak. | There are 3 steps:<br>1. Download the app.<br>2. Grant the permissions.<br>3. Hold the Fn key and speak. |
| ami ami bolte chachchilam je mane ami kalke ashbo na | ami bolte chachchilam je, mane ami kalke ashbo na. |
| Hey, how are you, kemon acho | Hey, how are you? kemon acho? |

- **It never rewrites you.** A small language model running on your Mac suggests the edit, and UFlow checks every change before typing it. Words can only be removed when they're provably a slip (said twice, or corrected with "no wait", "sorry", "মানে", "না না"…). Punctuation and capitals can be added. Anything else the model changed is put back. On our 97-case test set: zero wrong outputs.
- **Fast.** A clean English sentence is typed as soon as you let go, because the model only runs when there is something to fix.
- **Pick your model in Settings → Clean-up**, one click to download, matched to your Mac:

  | Your Mac | Model | Download |
  |:--|:--|:--|
  | 8 GB | Gemma 4 E2B | 2.8 GB |
  | 16 GB | Gemma 4 E4B | 4.6 GB |
  | 18 GB and up | E4B, or 12B (best for Bangla, slower) | 4.6 / 7.2 GB |

  It loads while you talk, unloads when idle, and steps aside when your Mac is short on memory.

**Bangla in the middle of English stays Bangla.** "I will send the report kalke shokale, okay" no longer loses the Bangla, and an English word inside a Bangla sentence ("ajke client er shathe kotha hoyeche") keeps its English spelling.

**Also new**
- **Your first words are kept.** The mic now starts the moment you press Fn.
- **⌃⌥V pastes your last dictation again**, for when an app swallowed the paste.
- **Learn from my corrections** (off by default): fix a word UFlow misheard right after dictating, and it suggests a dictionary entry.
- **Fewer surprises:**
  - Pasting works in Slack, VS Code and browsers, and on Dvorak.
  - A recording survives AirPods connecting mid-sentence.
  - A stuck Fn key stops itself.
  - Pressing Fn and saying nothing types nothing.

## 🇧🇩 New in 1.2: UFlow speaks Bangla

**Bangla and Banglish dictation, on your Mac, offline, free.** Talk the way you actually talk — English and Bangla in the same sentence — and UFlow types each word in the script you want. As far as I could find, nothing else does this on-device: macOS, Windows and iOS have no Bengali dictation at all.

Say *"My name is Yusha, mane amar nam Yusha"* and pick how it comes out:

| Language mode | UFlow types |
|:--|:--|
| **English + Bangla** | My name is Yousha মানে আমার নাম ইউশা |
| **English + Banglish** | My name is Yousha mane amar nam Yousha |
| **Bangla** | মায় নেম ইজ ইউশা মানে আমার নাম ইউশা |
| **English** | Apple's English model, exactly as before |

- **Switch from the menu bar.** Click the mic icon → *Language*, one click from any app. The recorder bar shows the active mode while you talk.
- **English stays English.** In the English + modes a sentence you say in English is written by Apple's own English model, instantly; in a mixed sentence each English word keeps its English spelling.
- **One-time download.** The first time you pick a Bangla mode UFlow fetches its speech model (539 MB for the English + modes, 640 MB for Bangla), checks it, and works offline from then on.
- **Measured, not guessed.** Pure Bangla: 7.4% word error rate (Google FLEURS). Bangla–English mixed speech: 34.7% (MUCS 2021) — stock Whisper large-v3-turbo scored 65% and 102% on the same clips.
- **Text in under a second** after you let go (median 0.7 s on an M4 Pro); slower Macs switch themselves to a faster decoding mode.

Built on [whisper.cpp](https://github.com/ggml-org/whisper.cpp) with the [Bengali.AI 2023 winning model](https://huggingface.co/bengaliAI/tugstugi_bengaliai-asr_whisper-medium) and its [Bengali-English code-switch fine-tune](https://huggingface.co/kayees/whisper-medium-bn-en-cs) (both Apache-2.0).

<img src="docs/deck.png" width="820" alt="">

## Why it looks like this

Every dictation app is a grey pill in the menu bar. I didn't want another one, so this is shaped like the stereo I grew up with.

The VU needle is real, by the way. It reads your actual mic level, with proper ballistics — fast attack, slow release — so quiet speech still moves it. Getting that to feel right took longer than the transcription did.

## Using it

Hold `Fn` anywhere. A small recorder bar appears at the bottom of the screen:

<img src="docs/hud-dark.png" width="420" alt="">

Say your thing. Let go of `Fn`. The bar goes away and your words get typed into whatever you were using — the email, the terminal, the text field. Not the clipboard. Where the cursor actually was.

That's the default: hold `Fn` alone. To change it, click the gear at the right of the tabs → Shortcut. **Hold** has Fn, Right Option, Right Command, Control, Option, Command, Shift and two-key pairs like Control + Option; **And press** adds Space, a letter, a number, F1–F20 or an arrow. Anything else: **Record a shortcut…** and press it. With a second key you can also choose tap-to-toggle.

**Keyboard without an Fn key?** Most non-Apple keyboards don't send Fn to the Mac. Choose **Right Option** under Hold in Settings (the gear).

If you'd rather see what you're doing, there's a window with the RECORD and STOP keys, and everything you've dictated:

<img src="docs/window-light.png" width="820" alt="">

Recordings started from the window go to the history instead of being typed somewhere, which is what you want when the app itself is focused.

## The dictionary

Here's the thing that actually made this usable for me.

Every dictation tool on earth writes **cloud code** when I say *Claude Code*. Every one. And *Anthropic* comes out as "anthropic", "entropic", or once, memorably, "and tropic".

So there's a dictionary:

<img src="docs/dictionary.png" width="820" alt="">

You can add a word you want it to know (`Anthropic`), or a correction pair (`cloud code` → `Claude Code`). It does both, and it needs both. Feeding words to the speech engine before it listens makes it *lean* toward them, but that's a hint, not a promise. The find-and-replace pass afterwards is the part that actually guarantees anything.

The replace pass is fussier than it looks. `Claude Code` also catches `cloudcode`, `Cloud-Code` and `CloudCode`, because these models love gluing words together. But it will never touch `Cloudflare`, or the plain word `cloud`, because it requires the whole phrase. Longest match wins, one pass only, so rules can't cascade into each other and produce nonsense.

If you try to add an ordinary English word it'll warn you, because a rule for "the" would ruin your day.

When something gets corrected, the history tells you:

> **CORRECTED**  `claude-code → Claude Code ×2`

The dictionary is just a text file. Edit it in the app or in your editor, whichever:

```
~/Library/Application Support/UFlow/dictionary.txt
```

```
Anthropic
Claude Code
cloud code => Claude Code
!clawed code => Claude Code      # leading ! keeps an entry but turns it off
```

Switch back to the app and it re-reads the file.

## Installing it

Easiest way, and it skips the Gatekeeper nonsense entirely:

```sh
curl -fsSL https://raw.githubusercontent.com/Wasik-Yousha/UFlow/main/scripts/install.sh | bash
```

<details>
<summary>Why that's smoother than downloading the .dmg</summary>

<br>

macOS puts a quarantine flag on anything a browser downloads, and Gatekeeper won't open a quarantined app unless Apple has notarized it. Notarizing costs $99/year and I haven't paid it.

`curl` doesn't set that flag. Nothing is being defeated here — you ran the installer yourself — it just avoids a warning that only exists because of how the file arrived.

</details>

### Installing it via an AI coding agent

If you're asking Claude Code, Codex, Antigravity, or a similar agent to install UFlow for you, tell it to just run the one-liner above:

```sh
curl -fsSL https://raw.githubusercontent.com/Wasik-Yousha/UFlow/main/scripts/install.sh | bash
```

That's the whole job — the script checks for macOS 14+, downloads the latest release, verifies its checksum, installs to `/Applications`, and launches it. An agent should not fetch the `.dmg` and drag it into `/Applications` by hand — that path leaves a quarantine flag that only a human clicking "Open Anyway" in System Settings can clear; the script sidesteps it entirely.

Two things happen after that no agent can do on your behalf, because they're OS security prompts, not app UI: **you'll be asked to grant Microphone, Input Monitoring, and Accessibility** the first time UFlow runs. An agent can tell you these are coming and why (see the table below); only you can click Allow.

Once granted, UFlow runs as a background menu-bar app with no Dock icon, and **hold `Fn` to talk** is the default hotkey — nothing else to set up.

If you'd rather use the download button: grab the `.dmg` from [Download UFlow 1.5.5](https://github.com/Wasik-Yousha/UFlow/releases/latest) , drag UFlow to Applications, try to open it, get refused, Click Done.

⚠️ Not "Move to Trash" — Apple styles the destructive button green and makes it the visually obvious one.

Open System Settings → Privacy & Security

Scroll down to Security. There'll be a line saying "UFlow" was blocked to protect your Mac

Click Open Anyway, then authenticate

Launch UFlow again — it opens, and never asks again

Or skip all of that from a terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/Wasik-Yousha/UFlow/main/scripts/install.sh | bash
```
### Verifying the download

Every release ships a `SHA256SUMS` next to the `.dmg`. The installer script checks it
automatically; if you downloaded by hand, check it yourself from the folder the `.dmg`
landed in:

```sh
cd ~/Downloads
shasum -a 256 -c <(curl -fsSL https://github.com/Wasik-Yousha/UFlow/releases/latest/download/SHA256SUMS)
```

`UFlow-1.5.5.dmg: OK` means the file you have is byte-for-byte the one that was built here.
It confirms the download arrived intact — it is not a signature, and it is not a substitute
for notarization. If it ever says `FAILED`, don't install it.

### It'll ask for three permissions

| | Why it needs it |
|:--|:--|
| Microphone | To hear you. |
| Input Monitoring | To notice the hotkey while you're in another app. |
| Accessibility | To type the text where you were working. |

All three are load-bearing. Deny any one and something visibly breaks.

## Building it

No certificate needed:

```sh
git clone https://github.com/Wasik-Yousha/UFlow.git && cd UFlow
xcodebuild -project YouFlow.xcodeproj -scheme YouFlow -configuration Release \
           -derivedDataPath build/DerivedData CODE_SIGN_IDENTITY="-" build
cp -R build/DerivedData/Build/Products/Release/UFlow.app /Applications/
```

Or just open the project in Xcode and hit Run.

`./scripts/make-dmg.sh` packages a disk image. whisper.cpp ships prebuilt in `YouFlow/Vendor`, so there's nothing else to install.

Debug builds also carry a few test switches:

- `--self-check` runs the correction engine, filler filter, romanizer and language merge against the cases that have all bitten me at some point.
- `--transcribe <mode> <file.wav>…` runs audio files through the same models and routing as a live dictation (`english`, `banglish`, `bangla`, `banglaOnly`).
- `--dump-menu` / `--dump-status-menu` print the menus (added because I was convinced Settings had gone missing; it hadn't).

## How it was built

Built with a **DeepSeek harness** driving the **Ox Alpha** model through **[OpenRouter](https://openrouter.ai)**, and debugged with **[Claude Code](https://claude.com/claude-code)**.

<details>
<summary>Where things are</summary>

<br>

```
YouFlow/Sources/
  DesignTokens.swift          every visual value in the app
  DictationApp.swift          entry point, scenes, menus
  AppState.swift              coordinates a dictation session
  SpeechEngine.swift          microphone capture, Apple Speech, language routing
  WhisperEngine.swift         on-device Bangla models (whisper.cpp)
  TranscriptProcessor.swift   dictionary, fillers, Banglish romanizer, English spelling
  Persistence.swift           dictionary, history, settings
  HotkeyManager.swift         global event tap
  ClipboardInjector.swift     getting text into other apps
  HUDPanel.swift              the floating recorder bar
  DeckView.swift              the hardware deck
  MainWindowView.swift        window and tabs
  TranscriptionsView.swift    history
  DictionaryView.swift        the dictionary
  SettingsView.swift          hotkey, model, appearance
```

</details>

## What's not there yet

**English is best on macOS 26.** There it's Apple's `SpeechAnalyzer`, which types while you talk. On macOS 14 and 15 UFlow uses Apple's older on-device recognizer instead (it asks for Speech Recognition permission once): the words appear when you let go, with a little less punctuation, and in the Bangla modes Whisper writes the whole sentence. Your voice still never leaves the Mac.

**Bangla is transcribed when you let go**, not while you talk — there's no streaming Bangla model that runs on a Mac yet. Mixed sentences packed with technical terms ("numpy linalg eigvals") are still the hardest case.

**Not notarized**, see above.

**Apple Silicon only** (M1 and later). Untested on Intel and probably not worth the effort.

---

Light and dark, switchable in Settings independently of the system:

<img src="docs/window-dark.png" width="820" alt="">

---

## License

[Apache License 2.0](LICENSE). Fork it, ship it, sell it — keep the notice and don't use the name to imply endorsement.

Issues and pull requests are welcome. This is a one-person project I maintain around other
work, so expect a slow reply rather than no reply, and don't be surprised if a PR sits for a
couple of weeks. Every merge goes through me. If something is urgent to you, fork it — the
license exists precisely so you never have to wait on me.

---

<sub>Built with a DeepSeek harness driving the Ox Alpha model through OpenRouter · debugged with Claude Code</sub>
