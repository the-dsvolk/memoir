# Changelog

memoir's versions are git tags `vX.Y.Z` on `main` (DESIGN.md §9.1). Builds between releases show as
`0.2.0+3 (3005f27)`. A release's section is written in the PR that prepares it; `scripts/release.sh X.Y.Z`
tags `main` and publishes the section as the GitHub Release notes.

## Unreleased

- **Me survives a headset change.** On 2026-12-04 AirPods Max went on 2½ minutes into a Teams call and
  Me was gone for the remaining 20 minutes (`mic_s` 148.6 of 1403 s), though the Yeti stayed connected
  and stayed the default input. With no mic chosen, the engine's input ran on Core Audio's aggregate of
  the default input *and* output; the new output rebuilt it at another rate, the engine stopped itself,
  and nothing restarted it — nor noticed, since the dead-mic warning only sees audio that arrives
  (DESIGN.md §4.2).
  - The mic is now always bound to one device (the chosen one, else the current default input), so an
    output change can't touch it.
  - It heals itself like Them: a fresh engine when it stops on a configuration change, stalls for 3 s,
    its device goes away or changes rate, the default input changes (if it follows the default) or the
    chosen mic comes back. Holes are filled with silence so Me stays in step with Them. A configuration
    change that leaves the engine running is ignored (a new engine gets one right after starting, and
    restarting for it looped every 0.56 s in testing).
  - `meeting.json` `mic` gets `audio_s`, `filled_s` and `restarts`; the CLI summary lists restarts; the
    unified log gets a `mic` category (restarts, a health line every 30 s).
  - Verified on the Yeti with the engine force-stopped (restart after 3 s, 3.3 s filled) and a real
    stop + configuration change (one restart in under 1 s, no loop); 14.52 s of wall time streamed as
    14.41 s.

- **Them at the right speed.** Them was read at 48 kHz whatever the output device ran at, so it came out
  at 92 % of real time on a Yeti's headphone jack (44.1 kHz, most calls since 2026-11-09) and 50 % on
  AirPods while the call app used their mic (24 kHz: 2026-11-19, 2026-12-03 — a 14-minute call became 7
  minutes of sped-up transcript, and the summary thought the second half was missing). The tap says
  48 kHz, but its buffers come on the aggregate device's clock, which is the output's (DESIGN.md §4.1 #4).
  - **Mac:** the converter takes the aggregate device's rate; the tap is rebuilt when the output's rate
    changes (AirPods switch 48 ↔ 24 kHz without changing device); a meter checks the rate against the
    IO proc's host times and rebuilds at the measured rate if it's more than 3 % off. `meeting.json`
    `system_audio` gets `rate_hz` and `measured_hz`; the health line and the CLI summary show both.
  - **Server:** a warning when a live source brings less than 95 % of the call's time in a health window.
  - The Teams call behind the next entry ended its Them transcript at 1811 s of 3630 s, exactly half: most
    likely this bug rather than a dropout.
- **Them can't go quiet unnoticed.** On 2026-12-03 a Teams call kept only Me after 30 minutes. Teams was
  still playing and Core Audio showed the tap running, but nothing was logged that could say why. All
  three possible causes are now handled, and logged (DESIGN.md §4.1 #7, §5.3 #6):
  - **Tap:** a watchdog rebuilds the system-audio tap when it stops calling back, gives buffers that
    convert to nothing, sends only exact zeros for 20 s while another app is playing, changes format, or
    its output device goes away or stops being the default. Holes are filled with silence, so Them stays
    in step with Me.
  - **Converter:** `PCMConverter` rebuilds itself after an error or a long run of empty output (mic too).
  - **Server:** a source that sends 30 s of speech-level audio and gets no text back has its model stream
    reset at the same point of the call. A failed model step no longer stops transcription.
  - **Logging:** Mac: a health line every 30 s, plus every restart and why, in the unified log (`log show
    --last 2h --predicate 'subsystem == "io.github.the-dsvolk.memoir"'`). `meeting.json` gets
    `system_audio`. The CLI prints a summary at the end. Server: a health line per source every minute
    (received, gaps, behind, level, partials, finals, resets), holes, resets and a summary per source at
    stop.
- **Choose the microphone, and know when it's dead.** A call on 2026-11-20 had no Me at all: the MacBook
  was docked with the lid closed, its built-in mic was still the default input, and with the lid shut it
  records pure silence.
  - **Settings › Calls › Microphone** picks the mic (stored as `mic` in `config.toml`, by name); System
    default stays the default. If the chosen one isn't connected, the system default is used and the
    overlay says so. New Call shows which mic the call will use. CLI: `--mic NAME`, and `memoir mics` lists
    the inputs.
  - **Silent-mic warning:** after 30 s with nothing at all from the mic (not just quiet: a working mic's
    noise floor is far above it), the overlay shows an orange line and macOS posts a notification; the CLI
    prints a warning. `meeting.json` records `mic: {device, missing?, silent_s}`.
  - Saving Settings now keeps comments and other lines in `config.toml` instead of rewriting the file.
  - Builds with the Command Line Tools' Swift 6.1 again (`@preconcurrency import AVFoundation` in
    `PCMConverter.swift`).
- **Local Summary step.** `mac/steps/summary_qwen.py`: Qwen (`qwen3.8-judge`) on the Spark writes
  `summary.md`, so nothing leaves your network and "Keep local only" calls get a summary too
  (`remote = false`). It's now the Summary in `mac/pipeline.example.toml`, with the Cursor agent kept as a
  commented-out alternative. Standard-library Python on macOS's `/usr/bin/python3`; no key needed.
  - **Two passes:** a draft, then a check of every decision, action item and confirmed note against the
    transcript. A decision is kept only if the check quotes the answer or acceptance, not just the question.
  - **Your name:** "Me" is named in the prompt (`MEMOIR_ME_NAME`), so you're listed once.
  - **Safe failures:** if a pass comes back empty or cut off, the step fails and an earlier `summary.md`
    stays; the file is written via a temp file and a rename.
  - **Clean output:** the `Date:` line is computed from `meeting.json`; `[mm:ss]` times are stripped in code;
    follow-up notes are marked "not researched (local model, no tools)".
  - **Extras:** the draft, the checks, the thinking and the timings go to `<call>/pipeline/summary/`.
  - **Speed:** about 15 minutes for a 45-minute call, against ~2 for the Cursor agent.
- **Reconnecting.** A dropped connection no longer ends the call ("lost the server: … Software caused
  connection abort"): Memoir keeps recording, shows *reconnecting…*, reconnects within seconds and re-sends
  the audio from the last finished line, so the transcript has no gap. Gives up only after 5 minutes without
  a connection, or for errors retrying can't fix. Each drop is listed in the call's `meeting.json`
  (`reconnects`). Works for Memoir.app and `memoir listen`; no server change.
- **Versions.** The app, the CLI and the server know their version, from the last tag:
  - **Memoir.app:** About Memoir in the menu bar; a Version row in Settings with **Copy** (for bug reports).
  - **CLI:** `memoir --version`; build it with `scripts/build-cli.sh` to stamp it in (a plain `swift build` says `dev`).
  - **Server:** sends its version in `ready` and logs it at start.
- Each call's `meeting.json` records `client_version` and `server_version`; each pipeline step records the
  `memoir_version` that ran it.
- **Wire protocol version** (`protocol: 1` in `start` / `ready`): a mismatched app and server now fail with
  "update the server" / "update the app" instead of misbehaving. Clients and servers before this don't send
  it and count as protocol 1.
- `scripts/release.sh` and this changelog.

## 0.2.0 — 2026-10-25

The first tagged version: everything up to here.

- **Server** (`memoir-asr` on spark-0e81): Nemotron Speech Streaming EN 0.6B on NeMo's streaming pipeline,
  over a WebSocket; partials and finals with late-punctuation fixes; a JSONL backup per call.
- **CLI** (`memoir listen`): microphone and/or the Mac's audio (Core Audio process tap), as Me / Them;
  `memoir process` for the after-the-call pipeline.
- **Memoir.app:** menu bar, New Call (name, sources, prep), the always-on-top overlay (live transcript,
  Notes | Prep, resizable), Settings (font, background, calls, pipeline), Recent Calls.
- **Call folder** on the Mac (`~/memoir/YYYY-MM-DD_<name>/`) as the record: transcript, prep, notes,
  `meeting.json`, optional audio.
- **After the call:** `~/.config/memoir/pipeline.toml` steps — today a Cursor-agent summary, then a
  Google Doc in a Drive folder — run by the app or `memoir process`.
- **Echo gate:** with mic + system audio, the call leaking from headphones into the mic no longer shows up
  as Me.
