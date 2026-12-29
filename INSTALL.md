# memoir — Install

How to install and run memoir:
- the **ASR server** `memoir-asr` on the DGX Spark `spark-0e81` — Nemotron Speech Streaming EN 0.6B
  on NeMo's streaming pipeline, in a rootless `uv` environment (Plan A in [`DESIGN.md`](./DESIGN.md)
  §5.2);
- the **Mac command-line client** `memoir` — streams the mic and/or the Mac's audio to the server,
  prints the live transcript and records each call in its own folder; and
- the **Mac app** `Memoir.app` — the same, from the menu bar, with a floating transcript overlay.

Everything runs as my user — **no sudo, no Docker**. The CLI and the app share one core (`MemoirKit`)
and one settings file (`~/.config/memoir/config.toml`).

**Status:** server installed, MVP verified end to end on 2026-10-17; the app builds and signs
(2026-10-18) — see [Verified](#verified).

## Requirements

| Requirement | Needed | On `spark-0e81` (checked 2026-10-17) |
|---|---|---|
| Hardware | NVIDIA DGX Spark (GB10, aarch64) | ✅ |
| OS | Linux | ✅ Ubuntu 24.04.4 |
| NVIDIA driver | supports CUDA 13.0 | ✅ 580.173.02 — **pinned, don't upgrade** (590.x blocked) |
| Python | 3.12 **with headers** | uv-managed CPython 3.12.13 (the system 3.12.3 has no headers — install log #4) |
| `uv` | any recent | ✅ 0.11.29 at `~/.local/bin/uv` |
| C compiler | `gcc` (Triton builds a small helper at first GPU kernel launch) | ✅ gcc 13.3 |
| `libsndfile` | for `soundfile` | ✅ system library present |
| Disk | ~8 GB (5.2 GB venv + 2.4 GB model) | ✅ 3.2 TB free |
| Network | PyPI, `download.pytorch.org`, Hugging Face, `python-build-standalone` | ✅ |
| GPU memory | ~5 GB | ✅ ~62 GB free next to qmx's ~39 GB |

**Not needed:** `sudo`, Docker, `ffmpeg` / `sox` (we feed raw PCM, not audio files).

On the **Mac**: Xcode 26 (Swift 6.2), macOS 14+, the same LAN as the Spark.

### Python packages ([`server/pyproject.toml`](./server/pyproject.toml), locked in `server/uv.lock`)

| Package | Version | Note |
|---|---|---|
| `torch` | 2.11.0+cu130 | **from `https://download.pytorch.org/whl/cu130` only** — PyPI's aarch64 torch can be CPU-only |
| `nemo-toolkit[asr]` | 3.0.0 | NeMo speech stack incl. the streaming pipeline; pulls lightning, lhotse, transformers, … (171 packages) |
| `silero-vad` | 6.2.3 | installed for later; the MVP uses the pipeline's own end-of-utterance detector |
| `fastapi`, `uvicorn[standard]` | 0.143.3, 0.54.0 | WebSocket server |

`server/pyproject.toml` pins `python-preference = "only-managed"` (uv's own CPython, which ships its
headers) and locks the project to Linux aarch64 (the cu130 index has no macOS wheels).

### Model

`nvidia/nemotron-speech-streaming-en-0.6b` at revision **`ebe59e5`** — the `.nemo` file (2.47 GB),
downloaded on first use into **memoir's own cache, `~/.cache/memoir/huggingface`** (install log #2).
NVIDIA Open Model License.

## Server (spark-0e81)

### 1. Get the code

```bash
git clone https://github.com/the-dsvolk/memoir.git ~/GitHub/the-dsvolk/memoir
cd ~/GitHub/the-dsvolk/memoir && git checkout feat/mvp-mic   # until it's merged to main
```

### 2. Create the environment (~70 s the first time)

```bash
cd ~/GitHub/the-dsvolk/memoir/server
~/.local/bin/uv sync --frozen
```

uv downloads its managed CPython if needed. After this, run everything with **`uv run --no-sync`**
(install log #1). If an older `.venv` was built on the system Python, recreate it:
`rm -rf .venv && ~/.local/bin/uv sync --frozen`.

### 3. Check torch sees the GPU and NeMo imports

```bash
~/.local/bin/uv run --no-sync python -c "import torch; print(torch.__version__, torch.version.cuda, torch.cuda.is_available())"
WANDB_MODE=disabled ~/.local/bin/uv run --no-sync python -c "import nemo; import nemo.collections.asr; print('nemo', nemo.__version__)"
```

Expect `2.11.0+cu130 13.0 True` and `nemo 3.0.0` (the NeMo import takes ~10 s).

### 4. Smoke test: download the model and transcribe a file

Make a 16 kHz mono WAV on the Mac and copy it over (`*.wav` is git-ignored):

```bash
say -o hello.wav --data-format=LEI16@16000 "Hello, this is a memoir transcription test."
scp hello.wav spark-0e81.local:GitHub/the-dsvolk/memoir/server/
```

On the Spark:

```bash
cd ~/GitHub/the-dsvolk/memoir/server
~/.local/bin/uv run --no-sync python tools/smoke_test.py hello.wav
```

Expect `loaded … | sample rate 16000 | att_context_size [70, 6]` and the sentence printed back. NeMo
prints a long model config and a few warnings about training/validation data — harmless.

### 5. Create the bearer token

```bash
mkdir -p ~/.config/memoir && chmod 700 ~/.config/memoir
( umask 077; openssl rand -hex 32 > ~/.config/memoir/token )
```

The server reads `MEMOIR_TOKEN` or this file; clients send it as `Authorization: Bearer <token>`.

### 6. Run the server

For development, as a transient user service (survives logout; gone after a reboot):

```bash
export XDG_RUNTIME_DIR=/run/user/$(id -u)     # needed for systemctl --user over SSH
systemd-run --user --unit=memoir-asr-dev \
  --working-directory=$HOME/GitHub/the-dsvolk/memoir/server --setenv=PYTHONUNBUFFERED=1 \
  $HOME/.local/bin/uv run --no-sync python -m memoir_asr
journalctl --user -u memoir-asr-dev -f          # wait for "Uvicorn running on http://0.0.0.0:8770"
systemctl --user stop memoir-asr-dev            # stop it
```

Or in the foreground: `cd server && ~/.local/bin/uv run --no-sync python -m memoir_asr`. Start-up takes
~40 s (model load + one warm-up step). The log starts with the version — `memoir-asr 0.2.0 (wire
protocol 1)`, from `git describe` in the checkout, so `git fetch --tags` / `git pull` before restarting —
then shows `engine ready: nvidia/nemotron-speech-streaming-en-0.6b@ebe59e5, 8960-sample frames (0.56 s)`.
The permanent `systemd --user` unit is in `DESIGN.md` §9 (M4).

Settings (environment): `MEMOIR_HOST` (0.0.0.0), `MEMOIR_PORT` (8770), `MEMOIR_TOKEN` /
`MEMOIR_TOKEN_FILE`, `MEMOIR_MODEL`, `MEMOIR_MODEL_REVISION`, `MEMOIR_CHUNK_MS` (80 / 160 / **560** /
1120), `MEMOIR_DATA_DIR` (`~/.memoir`). Transcripts go to `~/.memoir/meetings/<date>/<HHMM>-<id>.jsonl`
(mode 0600).

### 7. Check it end to end on the Spark

```bash
cd ~/GitHub/the-dsvolk/memoir/server
~/.local/bin/uv run --no-sync python tools/replay.py meeting.wav     # streams in real time
~/.local/bin/uv run --no-sync python -m unittest discover -s tests   # 10 session/protocol tests
```

`replay.py` prints the live transcript and latency: *after chunk end* (the server's own delay) and
*after chunk start* (the worst case for a word).

## Mac client

### 1. Build and install

```bash
scripts/build-cli.sh              # builds it with the version stamped in; prints → <path>/memoir
(cd mac/MemoirKit && swift test)  # 67 tests
mkdir -p ~/.local/bin
cp "$(cd mac/MemoirKit && swift build -c release --show-bin-path)/memoir" ~/.local/bin/memoir
memoir --version                  # memoir 0.2.0+17 (bbe7235) — build, commit, date, wire protocol
```

`scripts/build-cli.sh` is `swift build -c release` plus the version from git embedded in the binary
(DESIGN.md §9.1); a plain `swift build` works the same but says `memoir dev`. Where the binary lands
depends on the Swift version — `.build/release/memoir` up to Swift 6.1, `.build/out/Products/Release/memoir`
with Swift 6.4 — so take the path from `--show-bin-path` (or the `→` line) rather than hard-coding it.

The copy in `~/.local/bin` (on PATH) is what `memoir` runs everywhere else in this doc. It **doesn't
update itself**: rebuild and copy it again whenever `mac/MemoirKit` changes — see
[Updating this Mac](#updating-this-mac).

### 2. Copy the token from the Spark

```bash
mkdir -p ~/.config/memoir && chmod 700 ~/.config/memoir
scp spark-0e81.local:.config/memoir/token ~/.config/memoir/token && chmod 600 ~/.config/memoir/token
```

### 3. Listen

```bash
memoir listen --name "Weekly sync"                           # microphone; Ctrl-C to stop
memoir listen --source system                                # what the Mac plays (YouTube, a call, …) as "Them"
memoir listen --source mic+system \
    --name "Weekly sync" --prep "Attendees: Alice, Bob"      # both, labelled Me: / Them: — use headphones
memoir listen --prep-file agenda.md                          # prep from a file (attendees, agenda, docs…)
memoir listen --save-audio                                   # also keep the audio, one WAV per source
memoir listen --input meeting.wav --no-record                # stream a file in real time, no call folder
```

Every call is recorded in its own folder — `~/memoir/2026-10-18_weekly-sync/` with `transcript.txt`,
`transcript.jsonl`, `prep.md` (material for the call), `notes.md` (notes during it), `meeting.json`
(and `me.wav` / `them.wav` with `--save-audio`) — written as the call goes (DESIGN.md §4.7). A name already used that day gets `_2`. `--out DIR`
changes the save folder for one run; the default comes from `~/.config/memoir/config.toml` (shared with
the app):

```toml
save_dir   = "~/memoir"
save_audio = false
server     = "ws://spark-0e81.local:8770/v1/stream"
token_file = "~/.config/memoir/token"
```

Partial text updates in place (dim, on stderr); finished sentences print to stdout as
`[mm:ss] text` (with two sources `[mm:ss] Me: …` / `[mm:ss] Them: …`).

Permissions, asked on first use **for your terminal app** (Terminal, iTerm, …):
- **Microphone** (`mic`) — Privacy & Security › Microphone.
- **System Audio Recording** (`system`) — Privacy & Security › Screen & System Audio Recording ›
  *System Audio Recording Only*. There's no API to check it: when it's denied the tap just delivers
  silence, so `memoir` prints a hint after 5 s of silence. A grant only takes effect after the terminal
  app restarts.

`--source system` taps **everything the Mac plays** except memoir itself (a Core Audio process tap,
macOS 14.4+), before the speakers — speakers or headphones don't matter, and notification sounds come
along too. Tapping a single app (Zoom, Teams, a browser) comes with M2.

## Mac app (Memoir.app)

### 1. Requirements

- **Xcode 26** and **XcodeGen** (`brew install xcodegen`) — `mac/MemoirApp/project.yml` is the source;
  the `.xcodeproj` is generated and not committed.
- A **code-signing identity named "Memoire Dev"** in the login keychain — a stable identity keeps the
  app's Microphone / System Audio Recording grants across rebuilds. To make one: Keychain Access ›
  Certificate Assistant › Create a Certificate…, name `Memoire Dev`, *Self Signed Root*, *Code Signing*.
- The token in `~/.config/memoir/token` (Mac client step 2).

### 2. Build and run

```bash
cd mac/MemoirApp
xcodegen generate
xcodebuild -project Memoir.xcodeproj -scheme Memoir -configuration Debug -derivedDataPath build build
rm -rf /Applications/Memoir.app && ditto build/Build/Products/Debug/Memoir.app /Applications/Memoir.app
open -a /Applications/Memoir.app
```

Run it from `/Applications`, not from the build folder: a rebuild replaces the binary under a running
app (and can get it killed mid-call). The copy keeps its "Memoire Dev" signature, so the Microphone /
System Audio grants carry over. To update it later, see [Updating this Mac](#updating-this-mac).

The app lives in the **menu bar** (a waveform icon; a red dot while recording) — no Dock icon.

### 3. Use it

- **New Call…** (⌘N in the menu): the call's **name**, what to **listen to** (microphone + this Mac's
  audio for calls, microphone only in person, or the Mac's audio only) and **prep** — attendees,
  agenda, past notes, docs; the editor grows with the window. It shows the folder it will save to.
  **Start**.
- The **overlay** floats above full-screen apps: status (`connecting…` / `live` / `saving…` /
  `error`), the call's name (edit it and press Enter to rename — the folder follows), the elapsed time,
  the live transcript (grey while still changing), and on the right a **Notes | Prep** pane with a
  multi-line editor (⌘↩ adds; an entry is stamped with the meeting time when you start typing):
  **Notes** for your notes during the call (`notes.md`), **Prep** to add material as the call goes —
  someone joined, a doc was pasted — appended with its time to `prep.md`. **Stop** ends the call; the
  overlay then shows the after-the-call steps (next section).
- **After the call** (in New Call): a checkbox per step of your pipeline — e.g. **Summary** and
  **Google Doc** — and **Keep local only**. After **Stop** the overlay shows `✓ Saved · ◌ Summary 0:42 ·
  ○ Google Doc`, then **Open Summary**, **Open Google Doc** and **Copy Link**; a notification says when
  it's ready (click it to open the doc). The **⋯** menu runs a step again, shows its log or opens the
  folder. **Recent Calls** in the menu bar does the same for earlier calls.
- **Resizing the overlay:** drag its edges; drag the divider between the transcript and **Notes | Prep**
  to share the width, and the divider above the typing area to make it taller. Move the overlay by its
  top bar or margins.
- **Settings…** (⌘,): **Transcript window** — the font and size for transcript and notes, and the
  **background** (translucent like now, Dark, Black, Light, White or any colour, with opacity; the text
  turns light or dark to match); **Calls** — save folder, save audio, server, written to
  `~/.config/memoir/config.toml`, which the CLI reads too; **After the call** — the pipeline; **Version** —
  this build and the server's, with **Copy** for bug reports.
- **About Memoir** (menu bar): the version (`0.2.0`, or `0.2.0+3 (3005f27)` between releases), build
  number, commit, build date and the memoir-asr version from the last call. The build stamps it from git
  automatically (DESIGN.md §9.1).

On first use macOS asks **for Memoir itself** (separately from your terminal): **Microphone**,
**System Audio Recording** (Privacy & Security › Screen & System Audio Recording › *System Audio
Recording Only*; restart Memoir after granting) and **Local Network**.

## Updating this Mac

The CLI and the app are **separate copies** of the same code (`~/.local/bin/memoir` and
`/Applications/Memoir.app`); nothing updates them, and rebuilding one doesn't touch the other. Update
both **after every merge that touches `mac/`**, not only on releases — otherwise they drift (on
2026-12-28 the app was at build 59 while the CLI was still at build 55, missing the mic self-heal).

Do it **between calls**: quit Memoir first and check that nothing is recording (`pgrep -fl memoir`).

```bash
cd ~/Git/the-dsvolk/memoir
git switch main && git pull --ff-only

# CLI — keeps the old binary as memoir.bak-YYYYMMDD
scripts/build-cli.sh
(cd mac/MemoirKit && swift test)
cp -p ~/.local/bin/memoir ~/.local/bin/memoir.bak-$(date +%Y%m%d)
cp "$(cd mac/MemoirKit && swift build -c release --show-bin-path)/memoir" ~/.local/bin/memoir

# App (Mac app step 2, with Memoir quit)
osascript -e 'quit app "Memoir"'
(cd mac/MemoirApp && xcodegen generate &&
 xcodebuild -project Memoir.xcodeproj -scheme Memoir -configuration Debug -derivedDataPath build build)
rm -rf /Applications/Memoir.app && ditto mac/MemoirApp/build/Build/Products/Debug/Memoir.app /Applications/Memoir.app
open -a /Applications/Memoir.app
```

Check they match — the same build number and commit:

```bash
memoir --version | head -2
defaults read /Applications/Memoir.app/Contents/Info.plist CFBundleVersion   # or About Memoir
```

What else a merge can need:
- **Pipeline steps** (`mac/steps/*.py`) run straight from this checkout (`pipeline.toml` points at
  `~/Git/the-dsvolk/memoir/mac/steps/…`), so the `git pull` is enough. New settings in
  `mac/pipeline.example.toml` have to be copied into `~/.config/memoir/pipeline.toml` by hand.
- **Server** (`server/`): on the Spark, `git pull` and restart memoir-asr (Server step 6) — between
  calls; it takes ~40 s to load the model and cuts off a live call.

## After the call (pipeline)

Steps that run **on the Mac** once a call is saved — by Memoir.app when you stop, by `memoir listen`
after Ctrl-C, or any time with `memoir process` (DESIGN.md §4.8). They're listed in
`~/.config/memoir/pipeline.toml`; the example sets up two:

| Step | Runs | Makes |
|---|---|---|
| **Summary** | `mac/steps/summary_qwen.py <call>` — Qwen (`judge`, Qwen4-35B-A3B since 2026-12-28) on the Spark, two passes: a draft, then a check of every decision, action item and confirmed note against the transcript. Local: nothing leaves your network, no key needed. About 15 min for a 45-min call | `summary.md` in the call folder: summary, decisions, action items, your notes expanded; the draft, checks and timings in `<call>/pipeline/summary/` |
| **Google Doc** | `~/.claude/skills/md-to-gdoc/create_gdoc.sh <call>/summary.md "<name> — <date>"` | a new Google Doc in My Drive; its link is shown in the app |

### 1. Set it up

```bash
cp mac/pipeline.example.toml ~/.config/memoir/pipeline.toml
# Then set MEMOIR_ME_NAME (who "Me" is) and MEMOIR_LLM_URL in the Summary step's env.
# Check the Spark's Qwen answers (at home; away, through a tunnel to its port 8000):
curl -s http://spark-0e81.local:8000/v1/models
```

The Summary step uses macOS's own `/usr/bin/python3` (standard library only). The example also has the
older Cursor-agent Summary (commented out): faster and it researches follow-up notes, but it sends the call
to Cursor and needs `CURSOR_API_KEY` in the Keychain
(`security add-generic-password -a "$USER" -s cursor-api-key -w`).

Each step runs through **your login shell** (`bash -l` here), so it sees the same PATH as Terminal
(`uv`, `gcloud`, …) even though the app isn't started from one. Secrets come from the Keychain via
`security find-generic-password -a "$USER" -s <service> -w` — the same command you'd use by hand.

### 2. Check it

With the installed CLI (Mac client step 1):

```bash
memoir process ~/memoir/2026-10-18_weekly-sync --list   # steps, what's been done, links
memoir process ~/memoir/2026-10-18_weekly-sync           # the steps chosen for that call (else the defaults)
memoir process ~/memoir/2026-10-18_weekly-sync --step gdoc   # one step again (plus what it needs)
```

Progress goes to stderr, the links to stdout; `-v` shows each step's output live; Ctrl-C cancels.
Every step logs to `<call>/pipeline/<step>.log`, and `<call>/pipeline/state.json` records how it went.
A step counts as done only if it exits 0 **and** wrote its `outputs` during that run (an old
`summary.md` doesn't count). Calls shorter than `min_finals` lines (5) aren't processed automatically.

`memoir listen` records the choice too: `--steps summary,gdoc`, `--keep-local`, or `--no-process`.

## Privacy

NeMo pulls `wandb` and NVIDIA's `nv-one-logger` telemetry packages. Checked on import: **OneLogger is
disabled with no exporters** ("No exporters were provided. This means that no telemetry data will be
collected."). `wandb` stays off with `WANDB_MODE=disabled` — the server and smoke test set it. Audio
and transcripts stay on the LAN; the server needs the bearer token.

**The pipeline is different:** steps marked `remote = true` send the call off the Mac — the Cursor
Summary sends the transcript, prep and notes to Cursor (and its model provider), Google Doc puts the
summary in your Drive. The local Summary (`remote = false`) sends them only to the Spark's Qwen, on your
network. Untick them, or tick **Keep local only** (`--keep-local`), for calls that must stay local;
running a remote step on such a call later asks first (`--allow-remote` in the CLI).

## Verified

2026-10-17, server on `spark-0e81` with qmx's services running:

| Check | Result |
|---|---|
| `uv sync --frozen` | 171 packages in 71 s; `.venv` is 5.2 GB; rebuild on managed Python 1.2 s from cache |
| torch | `2.11.0+cu130`, CUDA 13.0, sees the **NVIDIA GB10** |
| NeMo | 3.0.0 imports in ~10 s; telemetry off |
| Model load | 32.6 s on the first run, including the 2.47 GB download |
| Smoke test | `hello.wav` and `meeting.wav` word-perfect; 14.6 s of audio in 0.71 s; peak GPU memory 4.99 GB |
| Server start | ~40 s to `engine ready` (560 ms frames) |
| Streaming (replay on the Spark and `memoir listen --input` from the Mac) | partials word by word; finals `[00:00] … forty two thousand dollars?` and `[00:10] Alice will follow up with the vendor on Tuesday.` — word-perfect, correct punctuation |
| Latency (partials) | **0.02–0.03 s after a 560 ms chunk ends**, 0.56–0.62 s after it starts → a word shows up in ~0.3 s typically, ≤ 0.65 s worst |
| Tests | 10 server tests (unittest), 6 Swift tests — all pass |
| **Live microphone** (Yeti Stereo USB mic → `memoir listen` → server) | works first time; same latency (0.03 s after a chunk ends, 0.62 s after it starts); text right apart from a first name misheard and one sentence split at a mid-sentence pause |
| **System audio** (`--source system`, a YouTube trailer playing in the browser) | works first time: the terminal app got System Audio Recording permission on this managed Mac — no app bundle needed; tap on the LG ULTRAWIDE output at 48 kHz stereo; same latency (0.03 s / 0.62 s). Clear lines transcribed well; fast cross-talk over music lost punctuation and merged into long segments |
| Soak: 7.4 min in real time (30 × `meeting.wav`) | every repeat word-correct; the server kept pace — `upto` 446.4 s when stopped at 446 s, no backlog (stopped early to free the server for the live test) |
| **Memoir.app** (2026-10-18) | builds with XcodeGen + `xcodebuild`, no warnings; signed with "Memoire Dev", hardened runtime, `audio-input` entitlement; Info.plist carries the Microphone / System Audio / Local Network texts directly. **Not yet run on a real call.** |
| Shared core + CLI (2026-10-18) | 13 Swift tests (call folder, `_2` on clashes, rename, config round-trip, transcript model, …) pass |
| **Pipeline** (2026-10-18) | 27 Swift tests pass (TOML reader, config checks, runner: outputs, links, stale outputs, skipped needs, re-runs, timeout, cancel stops the whole process group, leftovers outside it stopped, one runner per call). Dry run of `memoir process` from an **empty environment** (as an app gets): Keychain key loaded, `uv` and `gcloud` found through `bash -l`, `cursor_sdk` imports in the CursorSDKExample folder, the printed link kept. **From the app** (Recent Calls › youtube test 2 › Run All Again): Summary 35 s, Google Doc 9 s, link shown, notification. |
| **Echo gate** (2026-10-19) | 5 Swift tests with synthetic speech: a −34 dB leak 30 ms or 300 ms (Bluetooth) behind Them is silenced; my voice over Them passes (≥ 95 % of its energy); nothing playing → the mic is untouched; cross-talk all call long can't teach it to mute me (leak capped at −25 dB). **Real calls** (2026-10-19, headphones + Yeti): Me lines that are near-copies of a Them line went from 7–58 per call (four calls before) to **0** (two calls after); Me words that were really the call from 6–60 % to 0–6 %. A few short leaks still pass in a long call when the learned leak sits at its floor (−60 dB); my own words not checked against saved audio yet. |
| **Versions** (2026-10-25) | `v0.2.0` tagged on `main` (3005f27). `scripts/version.sh` → 0.2.0, build 42; the app's built Info.plist stamped (version, build, commit, date) before code signing, signature valid; `scripts/build-cli.sh` → `memoir --version` = `memoir 0.2.0 (3005f27, modified)` on a dirty tree, plain `swift build` → `memoir dev`; server `version.py` → same string; protocol checks on both sides. 36 Swift tests + 4 server tests (`python3 -m unittest discover -s tests -p test_version.py`). Deployed on spark-0e81 (`memoir-asr 0.2.0+3 (052e515)`). |
| **Reconnecting** (2026-10-26) | 6 Swift tests: the timeline and audio history, and 4 against a fake memoir-asr on 127.0.0.1 — a drop mid-call (re-sent from the end of the last finished line, the whole call transcribed with no gap or overlap, segment numbers unique, the unfinished line cleared), a `busy` server waited out, `unauthorized` gives up, Stop with no server still ends; stable over 6 runs. **Live** against memoir-asr on the Spark through an SSH tunnel killed mid-stream for 3 s: "connection lost … reconnecting", "reconnected after 4 s", all six sentences of a 22 s clip transcribed (one word repeated at the seam). Not yet seen in the app on a real call. |
| **Microphone choice + silent-mic warning** (2026-11-20, MacBook Air, lid closed, Swift 6.1 CLT) | 49 Swift tests pass (7 new: the silence watch — warns once after 30 s of zeros, clears on sound, ignores a quiet room's noise floor and short dropouts, counts silent seconds; finding a mic by UID or name; Settings keeps `config.toml`'s comments). Measured: the built-in mic with the lid closed sends **100 % exact zeros**; the C920 −37 dBFS RMS in a quiet room. **Live** `memoir listen --source mic` against memoir-asr: `--mic "MacBook Air Microphone"` → "no sound from MacBook Air Microphone for 30 s …" at 30 s and "sent only silence for 37 s of 37 s"; `--mic "HD Pro Webcam C920"` → no warning over 35 s; a mic that isn't connected → "… isn't connected — using Dmitry's AirPods Max instead". Memoir.app's sources type-check against the new MemoirKit; **the app itself not built here** (no Xcode on the Air). |

Synthetic test audio (`say`) proves the pipeline; the live-mic run shows it works on a real voice.
Accuracy on real calls (and the other side's audio) comes with the call tap (M2).

## Install log

Problems hit while installing, and their fixes (newest last).

1. **`uv run` reinstalls `nvidia-cusparselt-cu13` every time** (2026-10-17). Every sync printed
   "Uninstalled 1 package / Installed 1 package"; `uv sync --dry-run -vv` showed
   `Platform tags mismatch for nvidia-cusparselt-cu13==0.8.0`. Cause: NVIDIA's wheel is *named*
   `…-py3-none-manylinux2014_aarch64.whl` but its `WHEEL` metadata says
   `Tag: py3-none-manylinux2014_sbsa`, which uv doesn't recognise as a platform tag. Harmless (it
   reinstalls from cache in ~7 ms). **Fix:** sync once with `uv sync --frozen`, then always run with
   `uv run --no-sync` — including the systemd unit.
2. **`PermissionError` writing `~/.cache/huggingface/hub`** (2026-10-17). That directory and its
   contents are owned by **root**, left by Docker runs (vLLM / Nemotron-120B) that mounted it. No sudo
   to `chown` it. **Fix:** memoir uses its own cache, `HF_HOME=~/.cache/memoir/huggingface` — the
   default in the server and `tools/smoke_test.py`.
3. **`PermissionError` writing `~/.triton/cache`** (2026-10-17). Also root-owned, from the same Docker
   runs (as are `~/.cache/flashinfer` and `~/.cache/vllm`, which memoir doesn't use). **Fix:**
   `TRITON_CACHE_DIR=~/.cache/memoir/triton`, defaulted in the server and the smoke test.
4. **Triton's runtime build fails: `gcc … cuda_utils.c` → `CalledProcessError`** (2026-10-17). The
   first Triton kernel launch compiles a small C helper against the Python headers, and the system
   Python 3.12.3 has none (no `python3.12-dev`, no sudo to install it). The kernel came from NeMo's
   **per-stream context biasing**, on in NeMo's default streaming config. **Fix:** (a) biasing off —
   no custom vocabulary yet; (b) `python-preference = "only-managed"`, so the venv runs on uv's own
   CPython 3.12.13, which ships `Python.h` — Triton's driver then builds fine
   (`rm -rf .venv && uv sync --frozen`).
5. **The last sentence lost its closing punctuation** (2026-10-17). NeMo's `return_tail_result` emits
   the words in the *right padding* of a stream's last frame — often just the final "." — and the
   pipeline skips a last frame with almost no audio. When the audio happened to divide evenly into
   560 ms frames, the last frame had 1 valid sample, so the period never came. **Fix:** the last frame
   always has ≥ 0.25 s of audio (silence counts) **and** some padding (`server/memoir_asr/session.py`).
6. **"The Internet connection appears to be offline" while the LAN works** (2026-10-18). `memoir`
   failed to connect (`NSURLErrorDomain -1009`) even by IP, while `ssh`, `curl` and `nc` reached the
   Spark fine. Cause: macOS **Local Network privacy** — Apple's own tools are exempt, a third-party
   binary needs the *responsible app* (the terminal, or the app itself) to have Local Network access;
   a background process that can't show the prompt is silently denied, and `URLSession` reports it as
   "offline". **Fix:** allow the app under Privacy & Security › Local Network and restart it. memoir
   now says so instead of "offline". For **Memoir.app**, macOS lists it under Local Network only once it
   has asked, and the prompt can appear after the first failed attempt — so the app retries for ~20 s
   ("waiting for network…"); after clicking **Allow** it connected (2026-10-18). **Fallback** if a
   corporate filter blocks LAN access outright (this Mac also runs Cisco Secure Client's socket filter
   and CrowdStrike): an SSH tunnel — `ssh -N -L 127.0.0.1:8770:127.0.0.1:8770 spark-0e81.local` — with
   the server set to `ws://127.0.0.1:8770/v1/stream`; loopback isn't subject to Local Network privacy,
   and the audio is encrypted on the way (tested: the tunnel reached the server).
7. **Memoir.app crashed at launch — "Library not loaded: @rpath/Memoir.debug.dylib … different Team
   IDs"** (2026-10-18). Xcode 16+ splits Debug builds into a stub plus `Memoir.debug.dylib` (for SwiftUI
   previews); with hardened runtime, macOS only loads libraries signed by the app's Team ID, and a
   self-signed "Memoire Dev" identity has none. **Fix:** `ENABLE_DEBUG_DYLIB: NO` in `project.yml` —
   one binary, nothing to validate (better than turning library validation off).
8. **Every Summary run left a `cursor-sdk-bridge` (node) running** (2026-10-18) — 66–196 MB each, eight
   by the time it was noticed (seven from running `main.py` by hand). `cursor-sdk` 1.0.38 starts its
   bridge through a shell wrapper (`bin/cursor-sdk-bridge`) that runs `"$DIR/node" …` **without
   `exec`**; at exit the SDK sends SIGTERM to the wrapper, and node is orphaned. It also escapes the
   step's process group, because `uv run` gives Python a group of its own. **Fix (memoir):** the runner
   notes everything a step starts while it runs (descendants of its first process, 4× a second, with
   start times) and, when the step ends — done, failed, cancelled or timed out — stops whatever is still
   running, plus anything in those processes' groups. Running `main.py` by hand still leaks; the SDK
   fix is `exec "$DIR/node" …` in its wrapper.
9. **"Run All Again" from Recent Calls seemed to do nothing** (2026-10-18) — it ran (Summary 35 s,
   then the Google Doc), but nothing was on screen: the overlay only showed the call recorded in that
   session. **Fix:** running steps on any call opens the overlay on that call (its transcript and the
   progress row); the menu-bar icon turns into an hourglass while processing; Recent Calls › Show Call.
10. **Other people showed up as "Me" — with headphones on** (2026-10-19). The Yeti (a sensitive
    condenser mic) picked up the call leaking from the headphones, so Me had garbled copies of Them's
    sentences in the same seconds. The meeting app's "Noise removal" doesn't help: it only cleans what
    that app sends, and it removes noise, not voices; Apple's voice processing only cancels audio the
    app itself plays. **Fix:** the echo gate (DESIGN.md §4.3) — memoir uses its own system-audio stream
    as the reference and silences mic blocks that are only the leak. `memoir listen` prints what it did
    at the end; `meeting.json` has `echo_gate`. **Check it:** Microphone + this Mac's audio, play a
    video with speech in the headphones, stay quiet → no Me lines; talk over it → your words as Me.
11. **Calls died with "lost the server: … Software caused connection abort"** (2026-10-26) — 4 and 30
    minutes in. Not Wi-Fi (`LQM: good`) and not the server (it only saw the socket go). Memoir's network
    log at the second: `Connected Path: unsatisfied (Local network prohibited)`. Cause: **Jamf
    re-installs Self Service+ about every 32 minutes**; each time macOS re-applies all network policy
    (Tailscale, Cisco Secure Client, Local Network privacy) and Memoir's allowance is briefly removed
    (`nehelper: Removing UUIDs for (io.github.the-dsvolk.memoir)`), which aborts its live connection; it's
    back within 0.25–4 s. To see it: `log show --predicate 'process == "Memoir" AND subsystem ==
    "com.apple.network"'` around the drop, and `process == "nehelper"` for the "apps installed
    notification". **Fix:** reconnecting (DESIGN.md §6) — the call goes on through a drop. Worth telling IT
    too: a Jamf policy re-installing the same app every half hour is usually a broken install retrying.
12. **A call with no Me at all** (2026-11-20, 40-minute call). `meeting.json` had `echo_gate.leak_db = -60`
    (the floor: the mic never heard the call, even through the speakers) and `mic_s` ≈ the call's length,
    with zero `me` lines. Cause: the MacBook was **docked with the lid closed** (`ioreg -r -k
    AppleClamshellState -d 4` → `Yes`). A Bluetooth headset had disconnected earlier, so the default input
    fell back to the built-in mic, which sends exact zeros with the lid shut; the call app (Chrome) used
    the C920 webcam's mic. **Fix:** Settings › Calls › Microphone → the webcam (or headset); memoir now
    warns after 30 s of a silent mic and records `mic` in `meeting.json` (DESIGN.md §4.2).
