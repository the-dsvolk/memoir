# memoir — Design

**Status:** draft v1 · 2026-10-17 · owner: the-dsvolk
**Supersedes:** the first "System Blueprint: Real-Time macOS Meeting Transcription" draft (BlackHole +
Qwen-Audio-Chat). What changed and why is in [Appendix A](#appendix-a--changes-from-the-first-blueprint).

## 1. Goal

While I'm on a video call (Zoom, Microsoft Teams, WebEx) on the Mac — or in an in-person meeting —
show a **live transcript** in a small always-on-top window, labelled **Me** (my microphone) and
**Them** (the call's audio); let me jot **quick notes** that get expanded from the transcript when the
meeting ends; surface **relevant docs from qmx** when someone asks a question; and **keep a record**
of every meeting. The Mac only captures and displays; transcription, notes and retrieval run on the
DGX Spark `spark-0e81` on the home LAN — the same split qmx uses.

**v1 success criteria**

- Partial (in-progress) text on screen **≤ 1.0 s p50** after the words are spoken; final text for an
  utterance **≤ 1.2 s** after the speaker stops.
- A 60-minute call runs without lag building up, and survives switching to AirPods mid-call.
- Every call has a **name** and is saved **on the Mac** in its own folder —
  `~/memoir/2026-10-18_weekly-sync/` (configurable) — with the transcript, my notes and its details;
  the Spark keeps a backup.
- My quick notes are expanded into full notes, anchored to the transcript, within ~2 min of the
  meeting ending (M4).
- When the other side asks a question my qmx knowledge base covers, a hint appears within ~2 s of the
  question ending (M5).

**Non-goals (v1)** — any language other than **English** (decided), translation, full meeting
summaries / action items (only my own notes get expanded), telling apart *multiple* remote or in-room
speakers (planned after v1 with D11), more than one client or one meeting at a time, any cloud service, and use away from the
home LAN (no on-device fallback — decided).

## 2. Settled decisions

| # | Decision | Instead of | Why |
|---|---|---|---|
| D1 | **Inference on `spark-0e81` only** | `spark-0f50`, both | One host to operate; it already runs qmx. `spark-0f50` was powered off on 2026-10-17 (its Nemotron-120B vLLM server had no traffic in 10 days); it's the later fail-over. |
| D2 | **Nemotron Speech Streaming EN 0.6B** (`nvidia/nemotron-speech-streaming-en-0.6b`, pinned) | Qwen3-ASR-1.7B (earlier draft), Qwen-Audio-Chat (first blueprint) | True cache-aware streaming (each 80 ms frame processed once — no lag build-up), English-only like D10, 0.6B, tested on DGX Spark, NVIDIA Open Model License. |
| D3 | **Core Audio process taps** for call audio | BlackHole + Multi-Output Device | No driver; volume keys keep working; follows the call app, not an output device. |
| D4 | **Mic captured separately** → two streams, Me / Them | One mixed Aggregate Device | Speaker labels for free; lets us handle echo/bleed. |
| D5 | **One continuous stream per source; the pipeline's end-of-utterance detector closes segments** | Fixed 1.5 s windows; Silero VAD | The model streams natively (D2); NeMo's streaming pipeline cuts its running text into timed, punctuated finals (Silero not needed in v1). |
| D6 | **Port 8770** on the Spark | 8000 | 8000 is vLLM's default; 8770 sits next to qmx's 8765 and is free. |
| D7 | **In-person mode = mic only**, labelled **Room** | Call apps only | Same pipeline minus the tap; needs no system-audio permission. |
| D8 | **After the call, a pipeline of steps on the Mac** (`~/.config/memoir/pipeline.toml`, §4.8) — a Summary step writes `summary.md` (summary, decisions, action items, my notes expanded): on the personal Mac **Qwen on the Spark, local** (`mac/steps/summary_qwen.py`, *2026-11-16*); on the work Mac a Cursor-SDK agent; optionally `create_gdoc.sh` makes it a Google Doc. Chosen per call in New Call, with **Keep local only** *(revised 2026-10-18, 2026-11-16)* | Notes expanded on the Spark by `qwen3.6:35b-a3b` (the first plan, §5.6); one hard-wired summarizer | The transcript alone is the least useful part. A strong model with my tools and org context (MCP) does the most; a local model keeps the call on my network and still beats the raw transcript; steps are scripts I can swap without rebuilding the app. |
| D9 | **Live assist = qmx retrieval** over its MCP endpoint, with meetings indexed into qmx | A separate RAG stack | qmx already runs embeddings, a reranker and the index on the same Spark. |
| D10 | **English only** — ASR language fixed to English, no auto-detect | Auto-detect / per-meeting language | No language-ID flips on short chunks; English prompts and question heuristics; English-only ASR models become candidates. |
| D11 | **Speaker diarization (for now): `nvidia/diar_streaming_sortformer_4spk-v2.1`** — streaming, on the Them / Room audio, next to Nemotron; words assigned to speakers by time ("Them 1", "Them 2") | Multitalker Parakeet (one ASR per speaker); per-sentence embeddings + clustering | NeMo-native, 117M, up to 4 speakers, ~1 s latency, DER 6.7 % (2-speaker calls) to 16.7 % (AMI) at its low-latency setting; NVIDIA Open Model License. Not implemented yet. |
| D12 | **The Mac folder is the record**: one folder per call, `<save folder>/YYYY-MM-DD_<call-name>/`, save folder `~/memoir` by default (set in the app); the Spark's JSONL is a **backup** | The Spark as source of truth | The transcript lives where I read and search it — and where the after-the-call steps run (§4.8); the Spark copy still feeds qmx indexing. |
| D13 | **Named calls with prep and notes; the CLI on par** — every call has a name, **prep** (material for the call — attendees, agenda, past notes, docs — written in New Call and appended to during the call with timestamps, `prep.md`) and **notes** (mine, during the call, `notes.md`); the app and the CLI share one core (`MemoirKit`: `MeetingSession`, `TranscriptModel`, `MeetingStore`) and one config file | App-only features | Same folder layout and options from both; the CLI stays the tool for testing, recording and scripting. |

## 3. Architecture

```
 Mac — memoir.app (Swift)                          spark-0e81 — memoir-asr (Python + NeMo, uv)
 ─────────────────────────                         ────────────────────────────────────────────────
 Zoom / Teams / WebEx output                        WebSocket :8770  (bearer token)
   └─ Core Audio process tap ──┐                      │
                               ├─ resample → 16 kHz   ├─ per source: stream + Silero VAD (segment ends)
 Microphone (AVAudioEngine) ───┘   mono s16, 100 ms   │
   (in-person mode: mic only)      frames tagged      ├─ ASR worker (one thread, owns the model)
                                   Me / Them / Room ► │    Nemotron Speech Streaming EN 0.6B (cache-aware)
 Quick note (hotkey) ────────────── note JSON ──────► │    → partial every 0.56 s, final at end of speech
                                                      │
 Overlay HUD (NSPanel) ◄──── partial / final JSON ────┤
                       ◄──── assist hint ─────────────┼─ question? → qmx query (MCP :8765, same box)
 Menu bar: start/stop, mode, app + mic pickers        │
                                                      └─ ~/.memoir/meetings/<date>/<id>.jsonl (+ .md)
                                                         backup; qmx indexes the .md
                                                         (summaries: the Mac pipeline, §4.8)
```

| Subsystem | Runs on | Components |
|---|---|---|
| Call-audio capture | Mac | `AudioHardwareCreateProcessTap`, private aggregate device, IOProc → ring buffer |
| Mic capture | Mac | `AVAudioEngine` input node, `AVAudioConverter` |
| Streaming client | Mac | `URLSessionWebSocketTask`, framing, reconnect + 30 s resend buffer |
| UI | Mac | SwiftUI in an AppKit `NSPanel` overlay, `MenuBarExtra` |
| ASR service | Spark | asyncio WebSocket server, Nemotron Speech Streaming EN on NeMo, Silero VAD, transcript store |
| Notes | Mac → Spark | hotkey note entry; expansion at stop via qmx's Ollama (`qwen3.6:35b-a3b`) |
| Live assist | Spark | question detector on finals → qmx `query` → hint card in the overlay |

## 4. Mac client

Native app, Swift 6.2 / Xcode 26, **deployment target macOS 26** (my only Mac runs 26.7; the tap API
itself needs 14.2, and 26 adds tapping by bundle ID). Menu-bar app (`LSUIElement`), not sandboxed.

Two **capture modes**, picked in the menu bar:

| Mode | Sources | Needs |
|---|---|---|
| **Call** | Them (process tap, §4.1) + Me (mic, §4.2) | system-audio + mic permission |
| **In-person** | Room (mic only, §4.2) — everyone in the room on one stream | mic permission |

### 4.1 Call audio — process tap ("Them")

1. **Find the call app's audio processes.** Read `kAudioHardwarePropertyProcessObjectList` (only
   processes currently connected to audio), and for each object read `kAudioProcessPropertyBundleID`,
   `kAudioProcessPropertyPID` and `kAudioProcessPropertyIsRunningOutput`. Match the bundle-ID family:

   | App | Bundle IDs |
   |---|---|
   | Zoom | `us.zoom.xos` |
   | Teams | `com.microsoft.teams2` (classic: `com.microsoft.teams`) |
   | WebEx | `Cisco-Systems.Spark`, `com.cisco.webexmeetingsapp` |

   Call apps play audio from **helper processes**. Teams plays it from its WebView
   `audio.mojom.AudioService` helper, and adding its video-capture helper to a tap stops all
   callbacks — so **tap only family members with `IsRunningOutput == true`**. Zoom and WebEx helpers are
   unverified → confirm during a live call in M2.
2. **Create the tap.** `CATapDescription(stereoMixdownOfProcesses:)` with those process objects,
   `muteBehavior = .unmuted`, `isPrivate = true`. (macOS 26 also offers `bundleIDs` +
   `isProcessRestoreEnabled`; adopt it if M2 shows it covers the helpers.)
3. **Wrap it in a private aggregate device** (sub-device = current output device, tap list = the tap,
   drift compensation on, `TapAutoStart` on — requires the aggregate to be private), then
   `AudioDeviceCreateIOProcIDWithBlock` + `AudioDeviceStart`.
4. **Read the format** — don't hardcode it. Layout (Float32 interleaved stereo) from
   `kAudioTapPropertyFormat`, but the **sample rate from the aggregate device**
   (`kAudioDevicePropertyNominalSampleRate`): the buffers come on its clock, which is the output
   device's. The tap and the aggregate's input stream say 48 kHz whatever the output runs at — measured
   2026-12-03 with a Yeti as output: tap 48000, aggregate input stream 48000, aggregate device 44100.
   Read at 48 kHz, Them came out at 92 % (Yeti, 44.1 kHz) or 50 % (AirPods while a call app uses their
   mic, 24 kHz) of real time: a 14-minute call gave 7 minutes of sped-up transcript. Rebuild when the
   output's rate changes (AirPods switch 48 ↔ 24 kHz in place), and check the rate against the IOProc's
   host times: more than 3 % off after 10 s of steady callbacks → rebuild at the measured rate (snapped
   to a standard one), kept for that output while it reports the same rate. The IOProc block runs on the
   real-time path: it only copies into a lock-free ring buffer; conversion happens on a separate queue.
5. **Retarget, don't rebuild,** when processes come and go: listen on the process-object list and set
   `kAudioTapPropertyDescription` on the live tap. **Rebuild** the aggregate when the default output
   device changes (`kAudioHardwarePropertyDefaultOutputDevice` listener — AirPods).
6. **Fallback:** a global tap excluding memoir's own process (captures all system audio).
7. **Self-healing (built, 2026-12-03).** A call lost Them after 30 minutes while Teams kept playing and
   Core Audio showed the tap running, with nothing logged. Now a watchdog checks the tap every second
   and rebuilds tap + aggregate + converter when: there are no callbacks for 3 s (10 s for a new tap: the
   first buffer of a cold start took 3.9 s); callbacks come but the converter gives no audio; the converter
   was rebuilt 3 times; exact zeros for 20 s **while another process has `IsRunningOutput`** (doubling to
   320 s while it stays silent: a muted call can play pure zeros); the default output changes, the
   aggregate stops being alive, the tap's format or the output's rate changes, or the measured rate
   isn't the one the buffers are read at (step 4). `PCMConverter` rebuilds its
   `AVAudioConverter` after an `.error` or 50 non-empty buffers with no output. Holes (a restart, a stall)
   are filled with silence from the IOProc's host time, so Them stays aligned with Me. A health line goes
   to the unified log every 30 s (`subsystem == "io.github.the-dsvolk.memoir"`, category `system-audio`;
   notice level, so it's kept) and `meeting.json` gets `system_audio {device, audio_s, silent_s, filled_s,
   converter_errors, converter_rebuilds, rate_hz, measured_hz, restarts[{t, reason, ok}]}`. The server
   warns when a live source brings less than 95 % of the call's time in a health window (stopped
   sending, or the wrong rate). The 2026-12-03 Teams call that "lost Them after 30 minutes" ended its
   Them transcript at 1811 s of 3630 s — exactly half: most likely the rate bug of step 4, not a dropout.

### 4.2 Microphone ("Me")

- `AVAudioEngine` input node; choose the device by setting `kAudioOutputUnitProperty_CurrentDevice` on
  `inputNode.audioUnit` before start. **Which device:** `mic` in `config.toml` (app Settings › Calls ›
  Microphone, which stores the device's name; a Core Audio UID works too; CLI `--mic`, `memoir mics` lists
  them); empty = the system default input. A chosen mic that isn't connected falls back to the system
  default, and the app and CLI say so. Why it matters: a MacBook docked with the **lid closed** keeps its
  built-in mic as the default input, and that mic then delivers exact zeros — a 40-minute call on
  2026-11-20 had no Me at all while the call app used the webcam's mic.
- **Always bound to one device — the system default too.** Left alone, the input node runs on Core
  Audio's `CADefaultDeviceAggregate`, the default input *and* the default output together. A change of
  output alone then rebuilds that aggregate (at the new output's rate) and the engine stops itself: on
  2026-12-04 putting on AirPods Max 2½ minutes into a call cost the rest of the call's Me, with the Yeti
  still connected and still the default input. So with no mic chosen, the current default input is bound
  explicitly, and following it is done by the capture (next bullet).
- **Tap in the device's format** (`inputNode.inputFormat(forBus: 0)`, as a standard float format) and
  convert with `AVAudioConverter` (`downmix = true`) to 16 kHz mono. The input node does no format
  conversion — asking `installTap` for 16 kHz directly crashes. After switching devices,
  `outputFormat(forBus: 0)` still describes the default input until the engine starts, and a tap in that
  format gets nothing (a C920 is 2 ch at 16 kHz, the built-in mic 1 ch at 48 kHz).
- **Dead-mic warning (`SilenceWatch`).** A working mic is never digitally silent — even in a quiet room
  its noise floor is −60 dBFS or more (C920: −37 dBFS) — while a dead one (lid closed, muted interface)
  sends exact zeros. So the raw mic, before the echo gate (which silences on purpose), is watched: no
  sample above ±3 (≈ −80 dBFS) for **30 s** → the app shows an orange line in the overlay and posts a
  notification, the CLI prints a warning; both clear when sound comes back. Pauses in speech don't trigger
  it. `meeting.json` records `mic: {device, missing?, silent_s, audio_s, filled_s, restarts?}`.
- **Self-healing, like the call tap (§4.1).** A fresh engine (input node, tap, converter) is built when:
  the engine stops itself and posts `AVAudioEngineConfigurationChange` (0.3 s to settle — a headset
  connecting changes several things at once); the tap stops calling back or the converter gives nothing
  for 3 s (`TapWatchdog`, backing off); the mic goes away or its nominal rate changes; the default input
  changes, if no mic is chosen (or the chosen one is missing); the chosen mic is connected again. A
  configuration change while the engine still runs and its tap calls back is **left alone**: a new
  engine on a device another engine just let go of gets one ~0.1 s after starting, and restarting for it
  restarts forever (measured: every 0.56 s). Holes are filled with silence by the host clock
  (`GapFiller`), so Me stays in step with Them. A failed restart is retried every 2 s. Every restart and
  a health line every 30 s go to the unified log (category `mic`).
- **Start the mic before the call tap** — otherwise AirPods can stay in A2DP and the mic is silent.
- **No voice processing** (`setVoiceProcessingEnabled`): it ducks all other audio, including the call,
  and can cut off another app's mic stream.

### 4.3 Echo / bleed (call mode)

On laptop speakers the mic hears the remote side, so "Me" would transcribe "Them" a second time —
and **headphones don't fully prevent it**: on 2026-10-19 (headphones, Yeti condenser mic) the mic
picked up the call leaking from the headphones, giving a garbled second copy of Them's sentences as
Me ("I I believe that that's the intended *and common*" as Me while Them had "…the intended *end
goal*", same seconds) — near-copies in every call, most in a loud team meeting.

**Echo gate (Mac, `EchoGate`, on by default with mic + system audio).** Apple's voice processing
can't remove this: its echo canceller only knows audio its own app plays, and the call is played by
Meet / Zoom (for other apps' audio Apple's answer is ducking it). memoir has the exact reference
instead — the system audio it captures for Them. Both captures carry the host time of each buffer, so
in 20 ms blocks the gate compares the mic with what played in the last 0.4 s (covers output and
Bluetooth latency): while Them plays, a mic block no louder than the **learned leak** (mic ÷ Them,
75th percentile while Them plays, capped at −25 dB) times 3 plus the room's noise becomes silence. My
voice is 15–30 dB above the leak at the mic, so it passes even over Them; once it's there the gate
stays open 250 ms so the gaps between my syllables aren't cut. Not used in in-person mode (no
reference). `meeting.json` records `echo_gate: {gated_s, mic_s, leak_db}`; a `leak_db` at the cap
means the leak is too strong to separate (turn the headphones or the mic gain down). Setting:
`echo_gate` in `config.toml` (app Settings › Calls; CLI `--no-echo-gate`).

Later, if needed: a real adaptive echo canceller with the same reference (SpeexDSP / WebRTC AEC3),
and the text-level backstop — drop a Me final whose words match a Them final within ±1 s.

### 4.4 Streaming client

- Converts both sources to **PCM s16le, 16 kHz mono, 100 ms frames** (3,200 bytes) and sends them on
  one WebSocket with the header in §6.
- Keeps the **last 30 s per source** for resend; on disconnect, reconnects with exponential backoff
  (0.5 s → 10 s) and resumes from the offsets the server reports in `ready`.
- Server URL `ws://spark-0e81.local:8770/v1/stream`; token in the Keychain.

### 4.5 UI

- **Overlay:** `NSPanel` with `[.nonactivatingPanel, .borderless, .resizable]`, level `.floating`,
  `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]` (stays above full-screen Zoom),
  `isMovableByWindowBackground`. Click-through mode toggles `ignoresMouseEvents`. No `.hudWindow`
  style — the SwiftUI view draws its own translucent background.
- **Transcript model:** segments keyed by `(source, seg)`. A partial **replaces** that segment's text
  (shown dimmed); a final replaces and freezes it. Show the last ~6 lines; Me and Them in different
  colours.
- **Status pill from real state:** `connecting` → `live` (only after the server's `ready`) →
  `reconnecting` / `offline`, plus `no system-audio permission` (§4.6) and `server error`.
- **Menu bar:** **New call…** (asks for the call's name and its **prep** — attendees, agenda, past
  notes, docs — then starts; the overlay's **Notes | Prep** pane takes over during the call),
  stop, mode (call / in-person), call-app picker (auto = whichever is outputting), mic picker,
  click-through, open the save folder, Settings (save folder, save audio). The name can be edited until
  the call stops; its folder is renamed to match (§4.7).
- **Quick notes:** a global hotkey (default ⌃⌥N, via Carbon `RegisterEventHotKey` — no Accessibility
  permission) opens a one-line input in the overlay; Enter sends, Esc cancels. The note is stamped
  with the meeting clock **when the hotkey was pressed** (you type after hearing the point). The panel
  subclass overrides `canBecomeKey`, so it takes typing without activating the app or pulling focus
  from the call. Notes stay pinned in the overlay as bullets.
- **Assist hint:** one card at a time under the transcript — the detected question, then the top qmx
  hit (title, path, snippet). Click copies the path; it auto-hides after 20 s or on Esc.

### 4.6 Permissions, signing, packaging

| Need | How |
|---|---|
| Call audio | `NSAudioCaptureUsageDescription` written **directly in Info.plist** (the `INFOPLIST_KEY_` build setting reportedly drops it — check with `plutil -p`). Shows under Privacy & Security → Screen & System Audio Recording → *System Audio Recording Only*. Prompted on first start of the tap's aggregate device. |
| Microphone | `NSMicrophoneUsageDescription`; hardened runtime + `com.apple.security.device.audio-input`. |
| LAN | `NSLocalNetworkUsageDescription` (macOS 15+ local-network prompt). |
| Stable grants | Sign with a stable Apple Development identity, not ad-hoc — ad-hoc rebuilds lose permission grants. |

There is **no public API to check or request** system-audio permission, and when it's denied every call
succeeds but buffers are all zeros. So: a **silence watchdog** — if the call app reports
`IsRunningOutput` but the tap delivers only zeros for 5 s, rebuild the tap once; if still zero, show
"Allow System Audio Recording, then restart memoir" (grants only apply after a restart).

### 4.7 Local record — one folder per call (D12, D13)

The Mac folder is the record of a call; the Spark keeps a backup (§5.5).

```
~/memoir/                         # save folder: default ~/memoir, set in the app or the config file
  2026-10-18_weekly-sync/         # <YYYY-MM-DD>_<call-name>, created at Start
    transcript.txt                # readable: [mm:ss] Me: … / Them: … — finals, corrections applied
    transcript.jsonl              # raw: every final as received (source, seg, t0, t1, text)
    prep.md                       # material for the call: before it, + timestamped additions during it
    notes.md                      # my notes during the call, with meeting times
    meeting.json                  # name, start / end, sources, model, server, client, post-call choice
    me.wav, them.wav              # only with "save audio" — off by default (~115 MB/hour per source)
    summary.md                    # written after the call by the Summary step (§4.8)
    pipeline/                     # the after-the-call runner's: state.json + one <step>.log per step
```

- **Folder name:** the date the call started, then the call's name made safe for file systems —
  lowercase, spaces → `-`, `/ : \` and leading dots removed, at most 60 characters
  (`Weekly Sync / Q4` → `2026-10-18_weekly-sync-q4`). With no name: `untitled-call-1430`. A name
  already used that day gets `_2`, `_3`, … (open question 13).
- **Written as the call goes**, not at the end: the folder is created at Start, each final is appended
  to `transcript.jsonl` as it arrives (an amended final is appended again with the same `seg`; readers
  keep the last), and `transcript.txt` is regenerated from it — a crash loses nothing already said.
  Renaming the call before Stop renames the folder.
- **Prep and notes are separate files**, because post-processing uses them differently: **prep** is
  grounding (names, spellings, facts, earlier decisions), **notes** are my points to expand and check
  against the transcript (the Summary step, §4.8).
  - **`prep.md`** — free text written in the New Call window ("Before the call"), then **append-only
    during the call**: each addition (someone joined, a doc was pasted) goes under "Added during the
    call" with the meeting time, so post-processing knows when the context changed:

    ```markdown
    # Prep — Weekly sync
    ## Before the call
    Attendees: Alice (PM), Bob (eng)
    Agenda: Q4 plan, vendor budget
    ## Added during the call
    ### 12:34
    Carol joined (finance).
    ```
  - **`notes.md`** — my notes during the call, `- [mm:ss] …`, a multi-line note kept as one item.
  - Both entries are stamped when I *start typing* (I write after hearing the point). Both also go to
    the server — prep in `start` and as `prep` messages, notes as `note` messages — for the Spark backup
    and live features (name hints, D11 speaker naming). Notes are expanded after the call, in
    `summary.md` (§4.8). No structure is required in prep: "Attendees: …" is a convention a later step
    can parse.
- **Permissions:** folders `0700`, files `0600`. Keep the save folder out of iCloud-synced places
  (Desktop and Documents when iCloud Drive syncs them).
- **One core, one config:** `MeetingStore` in `MemoirKit` writes the folder for both the app and the CLI.
  Both read `~/.config/memoir/config.toml`; the app's Settings edit it:

  ```toml
  save_dir   = "~/memoir"
  save_audio = false
  server     = "ws://spark-0e81.local:8770/v1/stream"
  echo_gate  = true
  mic        = ""      # a device name (Settings › Calls › Microphone) or UID; "" = system default
  ```

  Saving from Settings rewrites only these keys' lines; comments and other lines in the file stay.

  The CLI follows the same file, with flags to override:
  `memoir listen --name "Weekly sync" --prep "agenda: …" [--prep-file agenda.md] [--out DIR] [--save-audio]`
  (replacing today's `--title` and `--save FILE.wav`). The CLI takes prep before the call only.

### 4.8 After the call — the pipeline (D8)

When a call is saved, a short **pipeline of steps runs on the Mac** against its folder: **Summary**
(`summary.md` — summary, decisions, action items, my notes expanded and checked against the transcript)
and, optionally, **Google Doc** (`create_gdoc.sh` turns `summary.md` into a doc in My Drive). The steps
are scripts listed in `~/.config/memoir/pipeline.toml`, so they change without rebuilding the app;
Memoir.app and the CLI read the same file.

```toml
min_finals = 5                      # shorter calls aren't processed automatically

[[step]]
id = "summary"
label = "Summary"
run = ["/usr/bin/python3", "-I", "~/Git/the-dsvolk/memoir/mac/steps/summary_qwen.py", "{call}"]
env = { MEMOIR_LLM_URL = "http://127.0.0.1:18000/v1", MEMOIR_ME_NAME = "Dmitry Volkov" }
outputs = ["summary.md"]
remote = false                      # stays on my network: runs on "Keep local only" calls too
default = true                      # ticked in New Call
timeout = 2400

[[step]]
id = "gdoc"
label = "Google Doc"
needs = ["summary"]
run = ["~/.claude/skills/md-to-gdoc/create_gdoc.sh", "{call}/summary.md", "{name} — {date}"]
default = false
```

**The local Summary** (`mac/steps/summary_qwen.py`, standard-library Python 3.9 with its prompts in
`mac/steps/prompts/`) calls `judge` (the Spark's alias for its judge model: Qwen4-35B-A3B since 2026-12-28, Qwen3.8-27B before) on the Spark's vLLM (OpenAI API, port 8000; away from home
through an SSH tunnel to that port, like the one for 8770 — hence `127.0.0.1:18000` below) with thinking at **high** effort (Qwen4 has no medium; `MEMOIR_LLM_EFFORT` is checked against low/high/xhigh) — `xhigh` can
spend its whole token budget thinking and never answer. Two passes:

1. **Summary:** the Summary prompt, adapted for a model with no tools, plus `meeting.json`,
   `transcript.txt`, `prep.md` and `notes.md` inline (`transcript.jsonl` duplicates the text). The
   prompt says who "Me" is (`MEMOIR_ME_NAME`), so I'm listed once. The `Date:` line is computed in the
   script from `meeting.json`, in the Mac's time zone, and put in place of whatever the model writes.
2. **Check** (JSON schema): every decision, action item and note marked confirmed gets a verdict, the
   evidence and the **agreement** — the quote that settles it (the answer or acceptance, not the question
   or proposal; for a task, the owner taking it on). No agreement, no "supported": a decision becomes
   "preferred, not confirmed" or is dropped. It also lists what the draft missed, and returns the
   corrected `summary.md`.

If pass 1 comes back empty or cut off, pass 2 doesn't run (on an empty draft it once wrote a new summary
from scratch); if pass 2 is cut off or unreadable, the step fails too. Either way the step exits non-zero
and an earlier `summary.md` stays. `[mm:ss]` times are stripped in code after each pass. Follow-up notes
("verify …") are expanded from the transcript and marked *Follow-up: not researched (local model, no
tools)*. The draft, the checks, the thinking and the timings go to `<call>/pipeline/summary/`. About
15 minutes for a 45-minute call (~25 tok/s with thinking), against ~2 minutes for the Cursor agent.

Measured against the Cursor agent (Opus) on one work call: figures, owners and no duplicates are right,
and the check pass catches made-up details, but it still promoted a preference or an unanswered question
to a decision, missed about three action items, and listed me twice — the agreement quote and the name
are the fixes for those. Good enough for "Keep local only" calls, not yet a match for Opus with tools.

**Steps.** `run` is an argv (no shell quoting) with `{call}`, `{folder}`, `{name}`, `{date}` filled
in; `cwd` defaults to the call folder; `needs` orders them (a small DAG — loops and unknown names are
rejected when the file is read); `env` and `keychain` add environment variables, the latter read with
`security find-generic-password`, so no secret sits in the file. `remote` (default **true**, the safe
side) marks a step that sends the call elsewhere; `default` ticks it in New Call; `description` (a
sentence) is what Settings › After the call shows for it — numbered in run order, with *after …*,
**Remote** / **Local** and default badges, and the exact command folded away under *Command*.

**Running a step** (`PipelineRunner` in `MemoirKit`):

- Through **my login shell** (`$SHELL -l -c 'exec "$@"'`): an app started by macOS doesn't read
  `~/.bash_profile`, so without this `uv` and `gcloud` aren't on its PATH. Same environment as Terminal,
  no paths hard-coded in memoir.
- In **its own process group**: Cancel and timeouts send SIGTERM to the whole group (then SIGKILL after
  5 s), which also stops what the step started — `uv`'s Python, the agent's helpers.
- Output (stdout + stderr) to `<call>/pipeline/<id>.log`; progress in `<call>/pipeline/state.json`
  (status, times, exit code, message, link). The raw call files are never touched by the runner.
- **Done** means exit 0 **and** every `outputs` file (re)written during this run — a `summary.md` left
  from an earlier run doesn't count. If the last line printed is a link, it's kept as the step's
  result (the Google Doc).
- A step whose need failed is **skipped**; one that already succeeded (outputs still there) is
  **reused** unless forced; if a need has to run again, so does the step after it.
- **One runner per call** (a lock in `pipeline/`), so the app and the CLI never process the same call
  at once; the app runs one call's pipeline at a time and queues the rest.

**In the app.**

- **New Call** has an *After the call* row: a checkbox per step (ticking one ticks what it needs) and
  **Keep local only**, which turns remote steps off. The choice goes into `meeting.json`
  (`postprocess: {steps, keep_local}`).
- There's **one Stop**: stopping is always instant. Processing starts when the call is saved (if it
  has at least `min_finals` lines; otherwise **Process Anyway**).
- Below the transcript: `✓ Saved · ◌ Summary 0:42 · ○ Google Doc`, then **Open Summary**, **Open
  Google Doc**, **Copy Link**, plus a ⋯ menu to run a step again, see its log or open the folder. A
  failure shows its last line with **Show Log** and **Retry**.
- A notification says when it's ready (clicking opens the doc).
- **Recent Calls** in the menu bar does the same for earlier calls. Running a remote step on a "keep
  local" call asks first, and quitting while a step runs asks first too.
- The name stays editable after Stop (the doc title uses it), except while a step works in the folder.

**In the CLI.** `memoir process <call-folder>` runs the steps chosen for the call (else the
defaults), skipping finished ones: `--step ID` (again, with what it needs), `--force`, `--list`,
`--allow-remote`, `-v`; Ctrl-C cancels; links go to stdout. `memoir listen` takes `--steps`,
`--keep-local` and `--no-process`, and runs the pipeline after the call.

**Docs go into a Drive folder** (when Google Doc is on) — `create_gdoc.sh`'s optional 3rd argument (a folder ID or URL), set in
`pipeline.toml`; here the "Memoir" folder.

**Not yet:** a separate pass that walks the transcript in chunks for missed action items (the check
pass still misses some); updating an existing Google Doc on a re-run (the script always makes a new one);
an `enhanced/` folder and provenance (model, prompt version) for each output; steps
that write back to Jira / Slack (they'd need an approval step).

## 5. Spark service — ASR, notes, assist (`spark-0e81`)

### 5.1 Model and engine

- **Model: `nvidia/nemotron-speech-streaming-en-0.6b`**, pinned to revision `ebe59e5` (`main`, updated
  2026-08-05 — the March 2026 checkpoint, which NVIDIA says outperforms the January one kept on branch
  `nemotron-speech-streaming-jan2026`). NVIDIA Open Model License (commercial and non-commercial use).
- **Why this one:** it's NVIDIA's latest **English** streaming ASR. The newest Nemotron ASR overall,
  Nemotron 3.5 ASR Streaming 0.6B (2026-05-15, updated 2026-09-10), is the same design extended to 40
  language-locales, and NVIDIA points English-only use at this model (D10).
- **Architecture:** cache-aware FastConformer encoder (24 layers) + RNN-T decoder, 600M parameters,
  punctuation and capitalisation built in, English only. **True streaming** — it caches attention and
  convolution state, so every 80 ms frame is processed once: per-chunk cost is constant and lag can't
  build up over a long call. Transducers are also far less prone than LLM decoders to invent text on
  silence.
- **Latency is a runtime setting**, `att_context_size = [70, R]` in 80 ms frames (no retraining).
  Average WER on the Hugging Face Open ASR leaderboard sets (without punctuation, from the model card):

  | R | Chunk | Avg WER | AMI (meetings) |
  |---|---|---|---|
  | 0 | 80 ms | 8.43 | 18.29 |
  | 1 | 160 ms | 7.67 | 14.71 |
  | **6** | **560 ms** | **7.07** | **11.88** |
  | 13 | 1.12 s | 6.93 | 11.73 |

  Default **560 ms**: within 0.14 points of the best setting, with partials twice a second. Meeting
  audio (AMI) is the hardest set for every model — M0 measures on our own calls.
- **API** (used by the MVP) — NeMo 3.0's streaming-inference pipeline, `CacheAwareRNNTPipeline` in
  `nemo.collections.asr.inference`. It keeps per-stream feature and encoder caches, runs its own
  end-of-utterance detector, and returns partial and final (punctuated) text each step, for many
  streams at once:

  ```python
  pipeline = PipelineBuilder.build_pipeline(cfg)  # NeMo's cache_aware_rnnt.yaml + memoir's overrides
  pipeline.open_session()
  outs = pipeline.transcribe_step([Frame(samples=chunk, stream_id=sid, is_first=first,
                                         is_last=last, length=valid, options=ASRRequestOptions())])
  # → out.partial_transcript, out.final_transcript, out.final_segments (start / end seconds)
  ```

  Each step takes exactly one 560 ms frame (8,960 samples) per stream. Config overrides: pinned
  `.nemo` path, `att_context_size [70, 6]`, bf16, per-stream biasing off (INSTALL.md #4),
  `return_tail_result` on. Fallbacks: NeMo's lower-level `conformer_stream_step`, or 🤗 Transformers
  ≥ 5.13 (`AutoModelForRNNT` with a generator of per-chunk `input_features`).
- **No timestamps from the stream itself** in v1; segment times come from sample counts (§5.3). RNN-T
  token timestamps (NeMo) or Riva's word offsets are a later add-on. **No custom vocabulary** in v1 —
  the model card doesn't offer it; NeMo's word boosting for transducers is a later experiment.
- **Memory:** measured **4.99 GB peak** on `spark-0e81` with the F32 weights (2.4 GB; bf16 would halve
  them) — next to qmx's ~39 GB on the same unified memory. No vLLM-style up-front reservation to cap.
  Installed and verified 2026-10-17 — see [`INSTALL.md`](./INSTALL.md).
- **Numbers come out as words** ("forty two thousand dollars") — no inverse text normalisation (ITN).
  NeMo's streaming pipeline config (`cache_aware_rnnt.yaml`) adds ITN; open question 10.
- **M0 comparison:** `nvidia/parakeet-unified-en-0.6b` (revision `fe53cd8`, 2026-04-07) — same family
  and NeMo stack, one model for streaming *and* offline. Better WER from 0.24 s to 2.08 s (560 ms: 6.52
  vs 7.09 in its card; offline 5.91) but *buffered* streaming (recomputes left context every chunk —
  irrelevant at two streams), minimum 160 ms, and NVIDIA recommends Nemotron for the lowest latencies.
  Its offline mode is also the natural engine for a later post-meeting accuracy pass.

### 5.2 Install on the Spark (rootless) — proven in M0

Known good on `spark-0e81` (checked 2026-10-17): driver 580.173.02, deliberately pinned (CUDA 13.0
builds work), and **torch 2.11.0+cu130 sees the GB10**. The model card lists DGX Spark among its test
machines. Its NeMo install is `pip install Cython packaging` + `nemo_toolkit[asr]` from NeMo `main`,
plus `apt-get install libsndfile1 ffmpeg`.

- **Plan A — uv venv + NeMo** (qmx-style, no Docker): Python 3.12, torch 2.11.0 from the `cu130` wheel
  index (the build already working on this box), `nemo_toolkit[asr]` pinned to a NeMo commit,
  `silero-vad`, the web server. There's no sudo for apt: `soundfile` wheels bundle libsndfile, and we
  feed raw PCM, so ffmpeg shouldn't be needed — M0 confirms both.
- **Plan B — uv venv + Transformers ≥ 5.13:** no NeMo at all (`AutoModelForRNNT`); lighter, newer code
  path; streaming through the input-feature generator (§5.1), one `generate` thread per source instead
  of batched steps.
- **Plan C — container:** `FROM nvcr.io/nvidia/pytorch:25.10-py3` (CUDA 13.0; shown working on a GB10
  by `cjlapao/qwen3-audio-gb10`), `apt-get install libsndfile1 ffmpeg` inside the image, NeMo installed
  against a constraints file of the image's own `torch` / `torchaudio` / `nvidia-*` / `cuda-*` versions
  (so pip can't swap in CPU-only torch), and a build step that fails if `import nemo.collections.asr`
  fails. Runs with `--gpus all --network host --user %U`.
- Keep memoir isolated from the `pip --user` torch / vLLM in `~/.local` (venvs ignore user
  site-packages).

### 5.3 Per-stream pipeline

For each `(meeting, source)`:

1. **Ingest** frames into a ring buffer by `sample_offset`; fill gaps with silence, drop duplicates.
2. **Stream** — one pipeline stream per source for the whole meeting. Every 560 ms of new audio becomes
   one step (§5.4); the step's `partial_transcript` (text since the last end of utterance) is sent as
   a partial when it changes. Silence is fed too: it keeps the context and costs almost nothing.
3. **Segment ends** — the pipeline's end-of-utterance detector (an 800 ms window) closes a segment;
   its `final_transcript` becomes a **final**, appended to the store, with `t0` / `t1` from the
   pipeline's text segments (seconds since the source's start).
4. **Late punctuation** — the model often emits a sentence's closing punctuation one step after the
   cut, so it would open the next segment ("? Alice will …") or arrive alone ("."). The server strips
   leading punctuation and re-sends the previous final, same `seg`, with it appended.
5. **Stream end** — on `stop` (or a dropped socket) every source gets a last frame with at least
   0.25 s of audio (silence counts) **and** some zero padding: `return_tail_result` emits the words in
   that padding (often the final "."), and a near-empty frame is skipped (INSTALL.md #5). Any partial
   still open then becomes a final.
6. **Stall reset and health (2026-12-03).** A source's stream that takes in 30 s of frames at speech level
   (RMS ≥ −45 dBFS) with no partial or final at all is **reset**. The server ends it with a short silent
   last frame and starts a new pipeline stream for the source at the same point. The new stream's
   timestamps are offset by where it started, its open partial is kept as a final, and the limit doubles
   to 240 s (music isn't speech). Every 60 s of call, the journal gets one line per source: audio received,
   gaps filled, how far it is behind the others, level, % loud, partials, finals and resets. Holes of 1 s or
   more are logged when they're filled, and there's a per-source summary at stop. A failed model step is
   logged and skipped instead of ending the pump.

### 5.4 Concurrency

- **One ASR thread owns the model**; the asyncio WebSocket loop never touches the GPU and never blocks.
- Each 560 ms tick, the thread **batches** every source with a full chunk into one stream step (batch
  1–2; caches are per row). NVIDIA reports ~2,400 parallel 1.12 s streams on one H100, so two streams
  are a trivial load even on a GB10 — M0 records the per-step time.
- No skip-partials logic: if a step ever runs late, chunks queue and `status` reports the lag.
- v1 serves **one meeting at a time**; a second `start` with another `meeting_id` gets `busy`.

### 5.5 Storage

```
~/.memoir/meetings/2026-10-17/1630-weekly-sync-3f9a.jsonl   # backup of the Mac record, appended per final
~/.memoir/meetings/2026-10-17/1630-weekly-sync-3f9a.md      # rendered at stop
```

```json
{"type":"meeting","meeting_id":"3f9a…","title":"Weekly sync","app":"us.zoom.xos",
 "started_at":"2026-10-17T16:30:00-07:00","model":"nvidia/nemotron-speech-streaming-en-0.6b@ebe59e5","chunk_ms":560}
{"type":"final","source":"them","seg":42,"t0":812.48,"t1":817.90,"text":"So the plan for next quarter is to ship the beta."}
{"type":"note","id":"n3","t":815.2,"text":"beta → Q1? ask re staffing"}
{"type":"expanded_note","id":"n3","segs":[41,42,43],"text":"The beta ships next quarter (Q1); staffing for it is still open — follow up."}
```

Files are `0600`. **Raw audio is not stored** unless `MEMOIR_SAVE_AUDIO=true` (then 16 kHz FLAC per
source, for re-transcription and debugging). The **record** is the call's folder on the Mac (§4.7,
D12); this copy is the backup that qmx indexing (§5.7) works from.

### 5.6 Notes expansion (M4)

> **Superseded (2026-10-18)** by the Mac pipeline (§4.8, D8): notes are expanded in `summary.md` by
> the Summary step — since 2026-11-16 a **local** one on the personal Mac (Qwen on the Spark, called
> from the Mac). Kept for the record of the first plan.

- Notes arrive as `note` messages and are appended to the JSONL as they come.
- At `stop`, after the last final is written, the server makes **one call** to `qwen3.6:35b-a3b` on
  qmx's Ollama (`localhost:11434`) with the full transcript (Me / Them / Room labels and times) and all
  notes, asking to expand each note **using only what was said**, and to return the segment ids it
  relied on. Output is schema-constrained JSON (Ollama `format`, `think=false`) — the same pattern
  qmx's consolidation uses.
- A 60-minute call is ~10k words (~13k tokens), so set `num_ctx` explicitly (32k) rather than trusting
  Ollama's default, which can silently truncate. Longer meetings fall back to one call per note, with
  the transcript from 3 min before to 1 min after the note's timestamp.
- Results go to the Spark copy (`expanded_note` in the JSONL, a **Notes** section in the Markdown) and
  back to the client in `notes_ready`, which adds them to the call folder's `notes.md` on the Mac, each
  bullet linking to its transcript times. If the client has already disconnected, they stay on the
  Spark until it fetches them (M4 detail).
- It runs **after** the meeting, so it never competes with live ASR. qmx measured ~10 s warm
  round-trips on this model for its own extraction calls; a full transcript should fit the 2-minute
  target comfortably (to measure in M4).

### 5.7 Live assist (M5)

- **Trigger:** a **final** from Them or Room (not Me — I asked it) that looks like a question: it ends
  in `?` (the model punctuates) or starts with an interrogative (what / how / why / when / where / who
  / which / can / could / do / does / is / are / should / will), and has ≥ 5 words. An LLM classifier
  is the fallback if the heuristic proves too noisy.
- **Lookup:** call qmx's `query` tool on its MCP endpoint (`http://localhost:8765/mcp`, same Spark)
  with the question plus the previous ~30 s of transcript as context, `k = 5`, reranked when qmx's
  reranker is enabled.
- **Show** the top hit only if its score clears a threshold (tuned on real meetings), at most one hint
  per 30 s, and never the same path twice in a meeting.
- **Answers:** v1 shows the retrieved snippet — fast, and it can't hallucinate. Composing a one-line
  answer from the hits with `qwen3.6:35b-a3b` (+5–10 s) is an option behind a setting.
- **Meetings feed qmx:** after each meeting qmx indexes its Markdown (§9), so past meetings become
  searchable — and can answer questions in later ones.
- Assist runs off the ASR thread and never delays partials or finals.

## 6. Wire protocol

`GET ws://spark-0e81.local:8770/v1/stream` with `Authorization: Bearer <token>`.

**Client → server, text frames**

```json
{"type":"start","meeting_id":"3f9a…","title":"Weekly sync","prep":"Attendees: Alice, Bob\nAgenda: Q4 plan",
 "app":"us.zoom.xos","sources":["me","them"],"sample_rate":16000,"encoding":"pcm_s16le",
 "protocol":1,"client_version":"0.3.0"}
{"type":"meta","title":"Weekly sync (Q4)"}
{"type":"prep","t":754.0,"text":"Carol joined (finance)."}
{"type":"note","id":"n3","t":815.2,"text":"beta → Q1? ask re staffing"}
{"type":"stop"}
```

In-person mode sends `"sources":["room"]`. `title` is the call's name and `prep` the prep written
before it; `meta` renames the call, `prep` appends prep during it (§4.7). A note's or prep's `t` is the
meeting clock when typing began. The server keeps `note`, `prep` and `meta` in its backup JSONL.

**Reconnecting (client-side, no server change).** When the connection drops mid-call, capture goes on;
the Mac holds each source's audio (up to 5 min), retries — 0.25, 0.5, 1, 2, 3, then every 5 s, waiting
out `busy` while the server notices the old connection is gone — and on success sends a new `start`
(same `meeting_id`, current title). Each connection is a fresh server session that counts time and
segments from zero, so the Mac:

- **re-sends each source from the end of its last received final** (`t1`): the line in progress when
  it dropped is transcribed again rather than lost — at worst a word is repeated at the seam;
- **shifts** the new connection's `t0` / `t1` / `upto` by where it starts in the call, and its `seg`
  numbers past every one seen so far — so `transcript.jsonl`, the overlay and the pipeline see one call;
- **clears** the dropped connection's unfinished partials (as empty partials);
- **pings** every 5 s (10 s to answer), so a connection that dies silently is noticed too.

It gives up only for errors retrying can't fix (`unauthorized`, protocol mismatch) or after 5 min
without a connection (`.failed`, the record kept); after Stop with no connection it tries 20 s more to
send the rest, then ends normally. `meeting.json` lists each drop in `reconnects` (`t`, `reason`,
`down_s`). Why it was needed: on 2026-10-26 two calls died with "Software caused connection abort" —
macOS re-applies Local Network policy each time Jamf re-installs an app (every ~32 min) and briefly drops
Memoir's allowance (INSTALL.md #11). The server keeps one backup JSONL per connection.

**Versions.** `protocol` is the wire protocol's version — bumped only when messages or frames change
incompatibly, separately from memoir's release version (§9.1). The server refuses a different one with
`{"type":"error","code":"protocol_mismatch","message":"… — update the server"}`, and the client refuses a
`ready` with a different one; a side that doesn't send it (before 0.3) counts as protocol 1.
`client_version` / `server_version` are informational: logged, and kept in the call's `meeting.json`.

**Client → server, binary frames** — 12-byte header + PCM:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | `source` — 0 = me, 1 = them, 2 = room |
| 1 | 3 | reserved, 0 |
| 4 | 8 | `sample_offset` — u64 LE, index of the first sample since meeting start, per source |
| 12 | n | PCM s16le, 16 kHz mono (100 ms = 3,200 bytes) |

**Server → client, text frames**

```json
{"type":"ready","meeting_id":"3f9a…","model":"nvidia/nemotron-speech-streaming-en-0.6b@ebe59e5","resume_from":{"me":0,"them":0},
 "server_version":"0.3.0","protocol":1}
{"type":"partial","source":"them","seg":42,"t0":812.48,"text":"so the plan for next quarter is"}
{"type":"final","source":"them","seg":42,"t0":812.48,"t1":817.90,"text":"So the plan for next quarter is to ship the beta."}
{"type":"status","lag_ms":{"me":120,"them":340}}
{"type":"assist","seg":57,"question":"Do we have numbers on last quarter's churn?",
 "hits":[{"title":"churn-analysis.md","path":"~/kb/…/churn-analysis.md","snippet":"…","score":0.82}]}
{"type":"stopped","path":"meetings/2026-10-17/1630-weekly-sync-3f9a.md"}
{"type":"notes_ready","notes":[{"id":"n3","segs":[41,42,43],"text":"The beta ships next quarter (Q1); staffing is still open."}]}
{"type":"error","code":"unauthorized|busy|bad_frame|engine_down","message":"…"}
```

Partials carry the **whole** current text of the segment (not a delta), so the client just replaces it.
Partials and finals also carry **`upto`** — seconds of that source's audio the model has consumed —
so clients can measure latency. A **`final` re-sent with an earlier `seg` replaces it** (late
punctuation, §5.3); clients key segments by `(source, seg)`.

## 7. Latency budget

| Stage | Budget | Basis |
|---|---|---|
| Tap / mic buffer | ~10–20 ms | aggregate buffer size + safety offset — measure |
| Client framing (100 ms frames) | ≤ 100 ms (avg 50) | design |
| LAN | < 5 ms | |
| Wait for the 560 ms chunk to fill | ≤ 560 ms (avg 280) | `att_context_size = [70, 6]` — the model's whole look-ahead |
| Stream step (both sources batched) | ~10–50 ms (estimate) | 0.6B model, two rows; **GB10 measured in M0** |
| Render | ~16 ms | one frame |

**Partial:** p50 ≈ 0.4–0.5 s, worst ≈ 0.8 s. **Final:** a segment closes after 600 ms of silence, so
≈ 0.7 s after the speaker stops. 1.12 s chunks add ~0.3 s on average for ~0.1 points of WER. These are
targets until M0/M1 put real numbers here.

**Assist hint:** the question's final (≈ 1 s after it ends) + question check + qmx query (~0.1–0.5 s,
to measure) → on screen ≤ 2 s after the question ends.

**Measured (MVP, 2026-10-17, synthetic speech, Mac → `spark-0e81` over the LAN):** a partial arrives
**0.02–0.03 s after its 560 ms chunk completes**, so a word waits 0.03–0.62 s — about 0.3 s typically.
Finals follow the pipeline's 800 ms end-of-utterance window (not yet measured on its own).

## 8. Security and privacy

- **LAN-only**, like qmx — but meeting audio is more sensitive than qmx queries, so a **bearer token is
  required** (32 random bytes; `~/.config/memoir/env` on the Spark, Keychain on the Mac). No TLS in v1;
  TLS or Tailscale before it ever leaves the home LAN.
- Transcripts `0600` — in the call folders on the Mac (folders `0700`, §4.7) and the backup under
  `~/.memoir` on the Spark; raw audio off by default.
- Notes expansion and assist stay on the Spark (local Ollama and qmx), and so does the local Summary
  step (Qwen on the Spark's vLLM) — nothing goes to a cloud service. The Cursor Summary and Google Doc
  steps are `remote = true` (§4.8).
- **Consent is on the user.** Some jurisdictions require every participant's consent to record or
  transcribe a call, and employers may restrict sending work-meeting audio to personal hardware. The
  overlay always shows that transcription is on.

## 9. Deployment

Same pattern as qmx: rootless, `systemd --user` with linger (already enabled on `spark-0e81`), repo
clone at `~/GitHub/the-dsvolk/memoir`.

`~/.config/memoir/env`:

```ini
MEMOIR_HOST=0.0.0.0
MEMOIR_PORT=8770
MEMOIR_TOKEN=<openssl rand -hex 32>
MEMOIR_MODEL=nvidia/nemotron-speech-streaming-en-0.6b
MEMOIR_MODEL_REVISION=ebe59e5a817142986528bbbee5dba8db7b38ed50
MEMOIR_CHUNK_MS=560                # att_context_size [70, 6]; 1120 = [70, 13]
MEMOIR_DATA_DIR=/home/dsvolk/.memoir
HF_HOME=/home/dsvolk/.cache/memoir/huggingface   # ~/.cache/huggingface/hub is root-owned (INSTALL.md #2)
TRITON_CACHE_DIR=/home/dsvolk/.cache/memoir/triton  # ~/.triton/cache too (INSTALL.md #3)
WANDB_MODE=disabled
MEMOIR_SAVE_AUDIO=false
MEMOIR_OLLAMA_URL=http://localhost:11434
MEMOIR_NOTES_MODEL=qwen3.6:35b-a3b
MEMOIR_NOTES_NUM_CTX=32768
MEMOIR_QMX_MCP_URL=http://localhost:8765/mcp
MEMOIR_ASSIST=true
```

`~/.config/systemd/user/memoir-asr.service` (sketch — finalised in M0):

```ini
[Unit]
Description=memoir ASR server (Nemotron Speech Streaming EN)
After=network-online.target ollama.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h/GitHub/the-dsvolk/memoir/server
EnvironmentFile=%h/.config/memoir/env
ExecStart=%h/.local/bin/uv run --no-sync --project %h/GitHub/the-dsvolk/memoir/server python -m memoir_asr
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
```

It runs on the host like qmx (Plans A/B), so Ollama (`localhost:11434`) and qmx (`localhost:8765`) are
plain localhost calls and files under `~/.memoir` are owned by me. Plan C would run the same command
inside the container with `--gpus all --network host --user %U`.

M5 adds `memoir-index.path` (+ `.service`): `PathChanged=%h/.memoir/meetings/.last-stop` — a file the
server touches after writing a meeting's Markdown — runs
`uv run --project %h/GitHub/the-dsvolk/qmx qmx index %h/.memoir/meetings`. (A path unit doesn't watch
subdirectories, hence the trigger file.)

Port map after M1:

| Port | Service |
|---|---|
| 8081 | qmx reranker (llama.cpp) |
| 8765 | qmx MCP |
| **8770** | **memoir-asr** |
| 11434 | Ollama (qmx) |

### 9.1 Versions and releases

**One version for the whole repo** — server, CLI and app ship together — taken from **git tags**
`vX.Y.Z` on `main` (semver, `0.x` while it's personal). Nothing is bumped by hand: a build works out its
version from `git describe`:

| Build | Shows |
|---|---|
| exactly at `v0.2.0` | `0.2.0` |
| 3 commits later | `0.2.0+3 (3005f27)` |
| with uncommitted changes | `0.2.0+3 (3005f27, modified)` |
| no stamp (plain `swift build`) | `dev` |

The build number is the commit count (`git rev-list --count HEAD`) — it only grows, as macOS's
`CFBundleVersion` should. `v0.2.0` (2026-10-25) is the first tag: everything before it.

- **`scripts/version.sh`** is the one place that reads git: version, commits since the tag, commit,
  modified flag, build number, build date; `--plist FILE` writes them into an Info.plist.
- **Memoir.app:** a *Stamp version* build step (after everything else, before code signing) writes them
  into the built app's Info.plist — so Finder's Get Info and crash reports show it too. Shown under
  **About Memoir** (in the menu-bar menu: a menu-bar app has no visible app menu, so the standard About
  item never appears) and as a *Version* row in Settings with **Copy** for bug reports.
- **CLI:** `scripts/build-cli.sh` embeds the same Info.plist in the binary (`__TEXT,__info_plist`, read
  by `Bundle.main` like an app's), so `memoir --version` matches the app. A plain `swift build` /
  `swift test` still works and says `dev` — no generated source files, nothing to keep out of git.
- **Server:** `memoir_asr/version.py` runs `git describe` in its checkout at start (the Spark runs from
  one), logs it and sends it in `ready`.
- **Recorded with the data:** `meeting.json` gets `client_version` and `server_version`, and each step
  in `pipeline/state.json` its `memoir_version` — so a call folder says which build recorded and processed
  it (e.g. before or after the echo gate).
- **Releasing:** add a `## X.Y.Z — date` section to `CHANGELOG.md` in the PR that finishes it; after
  merging, `scripts/release.sh X.Y.Z` on an up-to-date `main` checks it's clean and newer than the last
  tag, tags, pushes the tag and creates the GitHub Release with that section as notes. It commits nothing,
  so nothing is pushed to `main`. Then rebuild the app and CLI, and `git pull` + restart memoir-asr on the
  Spark.

## 10. Repository layout

```
memoir/
  DESIGN.md
  CHANGELOG.md            # one section per release (§9.1)
  scripts/                # version.sh (from git), build-cli.sh (stamped CLI), release.sh (§9.1)
  server/                 # Python — memoir-asr
    pyproject.toml
    Dockerfile            # Plan C only (§5.2)
    memoir_asr/
      __main__.py         # builds the engine, starts the server
      protocol.py         # frame header, JSON messages, protocol version
      version.py          # memoir-asr's version from git (§9.1)
      session.py          # meeting + per-source state, resume
      vad.py              # Silero wrapper, utterance segmentation
      engine.py           # ASR thread, batched NeMo stream steps
      store.py            # JSONL append, Markdown render
      notes.py            # note expansion at stop (Ollama)
      assist.py           # question detector + qmx MCP client
    tools/replay.py       # streams a WAV in real time over the protocol, measures latency
    tests/
  mac/
    MemoirKit/            # Swift package, shared by the CLI and the app (D13)
      Sources/MemoirKit/  # capture, conversion, wire protocol, MeetingSession, TranscriptModel, MeetingStore,
                          # PipelineConfig + PipelineRunner (§4.8), TOML, EchoGate, MemoirVersion (§9.1)
      Sources/memoir/     # the `memoir` CLI: listen, process, --version
      Tests/
    MemoirApp/            # menu-bar app + overlay (M3); XcodeGen project.yml
    pipeline.example.toml # → ~/.config/memoir/pipeline.toml (§4.8)
    steps/                # pipeline steps that ship with memoir (§4.8)
      summary_qwen.py     # the local Summary: Qwen on the Spark, two passes → summary.md
      prompts/            # summary.md (pass 1), verify.md (pass 2)
  deploy/
    memoir-asr.service
    memoir-index.path     # + .service — runs `qmx index` after each meeting
    env.example
```

## 11. Testing

- **Server unit tests:** frame parsing, gap/duplicate handling, VAD segmentation on synthetic audio,
  chunk batching, segment open/close, store/render, question detector, assist threshold / rate limit, note-expansion
  prompt and JSON parsing. Run on the Mac without a GPU (engine, Ollama and qmx mocked).
- **Server integration** (`-m integration`, against the Spark like qmx): `tools/replay.py` plays a
  recorded call plus LibriSpeech samples at real-time speed and reports partial/final latency p50/p95
  and WER against reference text.
- **Mac unit tests:** framer, resampler (48 kHz stereo → 16 kHz mono), transcript model.
- **Pipeline step tests** (`/usr/bin/python3 -m unittest discover -s mac/steps`): the local Summary
  against a fake server — the written summary, the Date line, times stripped, and every failure (empty or
  cut-off pass, unreadable check, server unreachable) leaving an earlier `summary.md` untouched.
- **Manual test plan:** Zoom test call and Teams "make a test call"; AirPods connect/disconnect
  mid-call; system-audio permission denied; Spark unreachable for 20 s then back (resume without gaps);
  60-minute call for lag build-up; an in-person meeting (mic only); notes typed during a call come out
  expanded at stop; a question planted in a test call brings up the expected qmx hint.

## 12. Milestones

| | Milestone | Exit criterion |
|---|---|---|
| **M0** | Spark spike with qmx running: install (Plan A, else B, else C); stream sample WAVs and recorded calls through Nemotron EN at 560 ms and 1.12 s, and parakeet-unified-en at 560 ms | Per-step time, memory and WER (vs a reference transcript) recorded here; model, chunk size and install route picked |
| **M1** | Server: protocol, VAD, partial/final, store, `replay.py`, systemd unit | Replay of a 10-min call: partial p50 ≤ 1.0 s, no lag growth, JSONL + MD written |
| **M2** | Mac capture CLI (no UI): tap + mic → server, transcript printed in Terminal | Live Zoom and Teams calls transcribed for 30 min; AirPods switch survives; helper processes for Zoom/WebEx confirmed |
| **M3** | Mac app: menu bar, overlay, **New call… (name + notes)**, **per-call folder on the Mac** (§4.7), reconnect/resume, permission UX, **in-person mode**, **quick-note hotkey**; the CLI on par (same `MemoirKit` core and config) | Daily-usable on real calls and in-person meetings; every call in `~/memoir/<date>_<name>/` |
| **M4** | Hardening: echo filter, call auto-detect (`IsRunningOutput`), silence watchdog, `INFRA.md` | A week of real meetings without manual fixes |
| **M5** | **Live assist via qmx**: question detector, qmx `query`, hint card; meetings indexed into qmx | Over a week, at least half the hints shown are useful (my judgement); past meetings findable via qmx |

**MVP (2026-10-17, branch `feat/mvp-mic`):** the core of M1 plus a mic-only client — `memoir-asr`
(WebSocket, NeMo streaming pipeline, partials / finals, late-punctuation fix, JSONL store, bearer
token) and the Swift `memoir listen` command (Mac mic → 16 kHz → server, live transcript in the
terminal). Then `--source system` / `mic+system`: a global Core Audio process tap of everything the
Mac plays, as "Them" — verified with a YouTube video; the terminal app got the System Audio Recording
permission on the managed Mac, so the CLI needs no app bundle. Not yet: tapping one app (Zoom /
Teams / browser), the overlay app, notes, assist, resume. Run it: [`INSTALL.md`](./INSTALL.md).

**App v0 (2026-10-18, branch `feat/app`):** the shared core in `MemoirKit` (`MeetingSession`,
`MeetingStore`, `TranscriptModel`, `MemoirConfig`) with the CLI moved onto it (`--name`, `--prep`,
`--prep-file`, `--out`, `--save-audio`), and `Memoir.app` (XcodeGen, `mac/MemoirApp/project.yml`):
menu bar, New Call… (name, sources, prep), the overlay (status pill, editable name, timer, live
transcript, a **Notes | Prep** pane with a multi-line editor), Settings (shared config; one font for
transcript and notes), and the per-call folder of §4.7 with `prep.md` and `notes.md`. Not yet:
device-change handling, the quick-note hotkey, per-app taps. (Reconnecting: §6, 2026-10-26.)

**After the call (2026-10-18, branch `feat/app`):** the pipeline of §4.8 — `pipeline.toml`,
`PipelineRunner`, New Call's *After the call* choices, the progress row under the transcript with
Open / Copy Link, Recent Calls, a notification, and `memoir process`. Steps then: the Cursor-SDK
summary and `create_gdoc.sh`. **Local Summary (2026-11-16, branch `feat/qwen-summary`):** Qwen on the
Spark (§4.8), the default on the personal Mac; Google Doc off there.

**Later:** expanding a note live, during the meeting; LLM-composed
answers in hints by default; word timestamps (the pipeline's word-level output); speaker diarization
with Sortformer (D11), then naming speakers; `spark-0f50` fail-over; ScreenCaptureKit as a capture
fallback.

## 13. Open questions

1. **Nemotron EN or parakeet-unified-en, and 560 ms or 1.12 s chunks?** Decided by M0 on our own
   recorded calls.
2. **Install route** — NeMo venv (A), Transformers venv (B) or container (C), §5.2?
3. ~~Default language~~ — **decided: English only** (D10).
4. **Zoom / WebEx helper processes** — which one actually plays call audio (M2)?
5. ~~Where transcripts live~~ — **decided: the Mac folder is the record, the Spark a backup** (D12).
6. **Headphones-only for v1** acceptable until the M4 echo filter? (Now: headphones + the echo gate,
   §4.3 — to confirm on real calls that it removes the leak without cutting my words.)
7. **Quick-note hotkey** — is ⌃⌥N free in my setup?
8. **Assist** — is the punctuation / interrogative heuristic good enough, or do we need an LLM
   classifier? And query the Spark's shared qmx index (current plan) or the Mac's personal one?
9. **qmx indexing while its server runs** — confirm `qmx index` is safe alongside the resident
   `qmx-mcp` on the same `index.db`.
10. **Numbers as digits?** The model writes "forty two thousand dollars". Add ITN (NeMo's streaming
    pipeline has it) for finals only, both partials and finals, or neither?
11. **Segment cuts mid-sentence** (seen live: "…the design of new" / "system"). Lengthen the
    end-of-utterance window (800 ms → ~1.2 s), or merge a final that has no closing punctuation into
    the next one?
12. **Names** (seen live: a first name misheard). NeMo's phrase boosting can bias towards a list of
    names; it runs a Triton kernel, which works now on uv's managed Python (INSTALL.md #4). Feed it
    from qmx or a per-meeting list?
13. **Call-folder defaults to confirm** (§4.7) — a name already used that day gets `_2`; saving audio
    is off. (Decided: prep in `prep.md`, written in New Call and append-only during the call; notes in
    `notes.md` during the call only.)
14. **Remote steps and policy** (§4.8) — the Cursor Summary sends work-call transcripts to Cursor and
    its model provider; Google Doc puts summaries in Drive. Confirm both are approved uses for meeting
    content. (Decided for the personal Mac, 2026-11-16: the local Summary only, ticked by default;
    Google Doc off.)
15. **Re-runs make a new Google Doc** each time (`create_gdoc.sh` only creates). Update the same doc
    instead (Drive `files.update` with conversion — to verify)? (Decided: docs go into a Drive folder,
    `create_gdoc.sh`'s optional 3rd argument — set in `pipeline.toml`.)

## Appendix A — changes from the first blueprint

| First blueprint | v1 | Reason |
|---|---|---|
| Qwen-Audio-Chat, `AutoModelForCausalLM` | Nemotron Speech Streaming EN 0.6B on NeMo | The draft never passed audio to the model (`raw_samples` unused) and mixed Qwen2-Audio's prompt format with a Qwen-1 model. |
| Fixed 1.5 s windows, 0.3 s overlap | Native cache-aware streaming; VAD closes segments | Windows cut words, duplicated the overlap, and made "< 800 ms" impossible (1.5 s buffering alone). |
| `model.generate()` inside the async handler | Dedicated ASR thread + scheduler | Blocking the event loop stalled the socket and grew an unbounded backlog. |
| BlackHole + Multi-Output / Aggregate Device | Process tap + separate mic | No driver, volume keys work, AirPods switching works, Me/Them labels. |
| `installTap` at 16 kHz on the input node | Tap at hardware format + `AVAudioConverter` | The input node doesn't convert formats — the draft would crash at start. |
| Input = system default device | Explicit tap target + mic device | The draft never actually selected BlackHole. |
| Transcript text replaced on each message | Segments: partial replaces, final appends | The draft only ever showed the last 1.5 s. |
| "LIVE" set as soon as the socket was created | Status from the server's `ready` | Real connection state, plus reconnect/resume. |
| Nothing saved | JSONL + Markdown per meeting | A memoir needs a record. |
| `0.0.0.0:8000`, no auth | `:8770` + bearer token | Avoids vLLM's default port; meeting audio is sensitive. |

An intermediate draft (same day) used **Qwen3-ASR-1.7B on vLLM**. It was replaced by Nemotron after the
English-only decision (D10): Qwen's streaming re-reads the whole utterance on every chunk (so
utterances had to be capped and lag could build), it needed vLLM with a hard memory cap, and its
context biasing was buggy.

## Appendix B — ideas taken from Google AI Edge Foresight

Foresight (Google Labs, Oct 2026) is an offline Mac meeting-notes app: mic + system audio, shorthand
notes expanded from the live transcript, and Q&A over a personal knowledge base (EmbeddingGemma 2 +
Gemma 4). Compared on 2026-10-17:

| Idea | Taken? | Where |
|---|---|---|
| In-person meetings (mic only) | Yes | D7, §4, M3 |
| Shorthand notes expanded from the transcript | Yes | D8, §4.8 (in `summary.md`) |
| Live answers from a personal knowledge base | Yes — via qmx | D9, §5.7, M5 |
| On-device transcription when the Spark is unreachable | **No** — home-LAN only, by decision | §1 non-goals |

## References

- Nemotron Speech Streaming EN 0.6B — https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b ·
  NeMo cache-aware streaming example
  https://github.com/NVIDIA-NeMo/NeMo/blob/main/examples/asr/asr_cache_aware_streaming/speech_to_text_cache_aware_streaming_infer.py
  · streaming pipeline config
  https://github.com/NVIDIA-NeMo/NeMo/blob/main/examples/asr/conf/asr_streaming_inference/cache_aware_rnnt.yaml
- M0 comparison — https://huggingface.co/nvidia/parakeet-unified-en-0.6b · multilingual sibling (not
  used) https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b
- Speaker diarization (D11) — https://huggingface.co/nvidia/diar_streaming_sortformer_4spk-v2.1
- Spark — driver / CUDA ceiling https://forums.developer.nvidia.com/t/379168 · GB10 container recipe
  https://github.com/cjlapao/qwen3-audio-gb10
- Considered and replaced — Qwen3-ASR https://github.com/QwenLM/Qwen3-ASR · its DGX Spark port
  https://github.com/allen2c/Qwen3-ASR
- Core Audio taps — Apple sample
  https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps ·
  AudioCap https://github.com/insidegui/AudioCap · Heard (call-app bundle IDs)
  https://github.com/execsumo/Heard · Teams helper processes
  https://github.com/pasrom/meeting-transcriber/issues/79,
  https://github.com/pasrom/meeting-transcriber/issues/791 · all-zero buffers
  https://developer.apple.com/forums/thread/825780 · audiotee https://github.com/makeusabrew/audiotee
- qmx deployment pattern on the same Spark — `qmx/INFRA.md`
- Google AI Edge Foresight — https://developers.google.com/edge/foresight · coverage
  https://9to5google.com/2026/10/08/google-ai-edge-foresight/
