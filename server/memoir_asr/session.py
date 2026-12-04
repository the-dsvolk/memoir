"""One meeting on one WebSocket: turns network audio into model frames and model output into messages.

It also watches each source's health (DESIGN.md §5.3 #6): what arrives, how loud it is and whether the
model turns it into text. A model stream that takes in speech-level audio for `STALL_S` seconds and
says nothing is reset — ended and started again at the same point of the call — and every
`STATS_EVERY_S` seconds of call a line per source goes to the log, so a dropout shows where it happened
(no audio from the Mac, digital silence, or audio the model ignored).
"""

import logging
import math
import re
from dataclasses import dataclass, field

import numpy as np

from .frames import StepResult, StreamFrame
from .protocol import SAMPLE_RATE

log = logging.getLogger(__name__)

# The model often emits a sentence's closing punctuation one step after its end-of-utterance cut,
# so it shows up at the start of the next segment ("? Alice will …"). It belongs to the previous final.
LEADING_PUNCT = re.compile(r"^[\s.,!?;:…]+")

LOUD_DBFS = -45.0  # a frame at least this loud (RMS) carries speech or music, not a quiet line
STALL_S = 30.0  # loud audio with no text at all for this long → reset that source's model stream
MAX_STALL_S = 240.0  # the limit doubles after each reset (music isn't speech), up to this
STATS_EVERY_S = 60.0  # call seconds between health lines in the log
BEHIND_RATIO = 0.95  # a source that brings less than this share of the call's time in a window is warned about
GAP_LOG_S = 1.0  # a hole in a source's audio this long is logged


def dbfs(sumsq: float, n: int) -> float:
    """RMS level of `n` samples in [-1, 1] with sum of squares `sumsq`, in dBFS (floor −120)."""
    if n <= 0 or sumsq <= 0:
        return -120.0
    return max(-120.0, 10 * math.log10(sumsq / n))


@dataclass
class Window:
    """One source's numbers since the last health line."""

    received: int = 0  # samples that came over the network
    gap: int = 0  # samples of silence filled in for holes
    fed: int = 0  # samples sent to the model
    loud: int = 0  # of those, in loud frames
    sumsq: float = 0.0
    partials: int = 0
    finals: int = 0


@dataclass
class Source:
    name: str
    stream_id: int
    pcm: bytearray = field(default_factory=bytearray)  # s16le samples not yet sent to the model
    next_offset: int = 0  # sample offset the next network frame should start at
    fed: int = 0  # samples sent to the model so far
    started: bool = False
    ended: bool = False
    seg: int = 0
    partial: str = ""
    last_final_end: float = 0.0
    last_final: dict | None = None  # the previous final message, which late punctuation may amend
    # Health
    loud_without_text: float = 0.0  # seconds of loud audio fed since the model last produced text
    stall_limit: float = STALL_S
    reset_pending: bool = False
    resets: int = 0
    finals: int = 0
    received: int = 0
    gaps: int = 0
    window: Window = field(default_factory=Window)


class Session:
    def __init__(self, meeting_id: str, sources: list[str], frame_samples: int, new_stream_id) -> None:
        self.meeting_id = meeting_id
        self.frame_samples = frame_samples
        self.new_stream_id = new_stream_id
        self.sources = {name: Source(name, new_stream_id()) for name in sources}
        # stream id → (source, call time in s at which that model stream started)
        self._by_stream = {s.stream_id: (s, 0.0) for s in self.sources.values()}
        self._closing: set[int] = set()  # streams ended by a reset whose last result hasn't come back
        self._next_stats = STATS_EVERY_S
        self._last_stats_clock = 0.0

    def ingest(self, source: str, sample_offset: int, pcm: bytes) -> None:
        """Add a network frame: silence fills gaps, overlap with audio already received is dropped."""
        src = self.sources.get(source)
        if src is None or src.ended:
            return
        if sample_offset > src.next_offset:
            gap = sample_offset - src.next_offset
            if gap >= GAP_LOG_S * SAMPLE_RATE:
                log.info("meeting %s %s: %.1f s of no audio at %.1f s, filled with silence", self.meeting_id,
                         src.name, gap / SAMPLE_RATE, src.next_offset / SAMPLE_RATE)
            src.pcm.extend(bytes(2 * gap))
            src.next_offset = sample_offset
            src.gaps += gap
            src.window.gap += gap
        skip = src.next_offset - sample_offset
        if skip * 2 >= len(pcm):
            return
        src.pcm.extend(pcm[2 * skip:])
        added = len(pcm) // 2 - skip
        src.next_offset += added
        src.received += added
        src.window.received += added
        self._maybe_log_stats()

    def ready_frames(self) -> list[StreamFrame]:
        """At most one full model frame per source — or, for a stalled source, the frame ending its stream."""
        frames = []
        nbytes = 2 * self.frame_samples
        for src in self.sources.values():
            if src.reset_pending:
                frames.append(self._close_stream(src))
            elif len(src.pcm) >= nbytes:
                frames.append(self._frame(src, bytes(src.pcm[:nbytes]), is_last=False))
                del src.pcm[:nbytes]
        return frames

    def final_frames(self) -> list[StreamFrame]:
        """The last, zero-padded frame of every source that ever sent audio — ends its model stream."""
        frames = []
        for src in self.sources.values():
            if src.ended or (not src.started and not src.pcm):
                continue
            rest = bytes(src.pcm[: 2 * self.frame_samples])
            src.pcm.clear()
            frames.append(self._frame(src, rest, is_last=True))
            src.ended = True
        return frames

    def handle(self, results: list[StepResult]) -> list[dict]:
        """Model output → `final` / `partial` messages, in that order per source.

        A `final` re-sent with an earlier `seg` replaces that segment (late punctuation moved back).
        """
        messages = []
        for r in results:
            entry = self._by_stream.get(r.stream_id)
            if entry is None:
                continue
            src, base = entry
            upto = round(src.fed / SAMPLE_RATE, 3)
            final = self._carry_punctuation(src, r.final, upto, messages)
            if final:
                t0 = base + r.final_start if r.final_start is not None else src.last_final_end
                t1 = base + r.final_end if r.final_end is not None else upto
                self._emit_final(src, final, t0, t1, upto, messages)
            partial = self._carry_punctuation(src, r.partial, upto, messages)  # after this step's final
            if r.final or partial != src.partial:
                if r.final or partial:
                    src.loud_without_text = 0.0  # the model is talking: the stream works
                    src.stall_limit = STALL_S
                src.partial = partial
                src.window.partials += 1
                messages.append({"type": "partial", "source": src.name, "seg": src.seg,
                                 "t0": round(src.last_final_end, 2), "text": partial, "upto": upto})
            if r.stream_id in self._closing:  # a reset stream's last word: keep what it left open
                self._closing.discard(r.stream_id)
                del self._by_stream[r.stream_id]
                if src.partial:
                    self._emit_final(src, src.partial, src.last_final_end, upto, upto, messages)
        return messages

    def flush_partials(self) -> list[dict]:
        """At stream end, promote any text the end-of-utterance detector never closed to a final."""
        messages = []
        for src in self.sources.values():
            if src.partial:
                upto = round(src.fed / SAMPLE_RATE, 3)
                self._emit_final(src, src.partial, src.last_final_end, upto, upto, messages)
                src.partial = ""
        return messages

    def summary(self) -> list[str]:
        """One line per source for the end of the meeting."""
        lines = []
        for src in self.sources.values():
            lines.append(f"meeting {self.meeting_id} {src.name}: {src.received / SAMPLE_RATE:.1f} s received, "
                         f"{src.gaps / SAMPLE_RATE:.1f} s of gaps filled, {src.fed / SAMPLE_RATE:.1f} s to the model, "
                         f"{src.finals} finals, {src.resets} stream resets")
        return lines

    def _emit_final(self, src: Source, text: str, t0: float, t1: float, upto: float, messages: list) -> None:
        msg = {"type": "final", "source": src.name, "seg": src.seg,
               "t0": round(t0, 2), "t1": round(t1, 2), "text": text, "upto": upto}
        messages.append(msg)
        src.seg += 1
        src.last_final_end = t1
        src.last_final = msg
        src.partial = ""
        src.finals += 1
        src.window.finals += 1

    @staticmethod
    def _carry_punctuation(src: Source, text: str, upto: float, messages: list) -> str:
        """Strip leading punctuation; if the previous final lacks it, amend that final once."""
        match = LEADING_PUNCT.match(text)
        if not match:
            return text
        punct = match.group().strip()
        prev = src.last_final
        if punct and prev is not None and not prev["text"].endswith(punct):
            prev = {**prev, "text": prev["text"].rstrip() + punct, "upto": upto}
            src.last_final = prev
            messages.append(prev)
        return text[match.end():]

    def _min_last_length(self) -> int:
        # The tail flush (return_tail_result) emits words from the frame's right padding — usually the
        # closing punctuation — so a last frame needs padding; but with almost no valid audio the
        # pipeline skips the step. So: at least 0.25 s of audio (silence counts), never the whole frame
        # (INSTALL.md #5).
        return min(SAMPLE_RATE // 4, self.frame_samples // 2)

    def _frame(self, src: Source, pcm: bytes, is_last: bool) -> StreamFrame:
        valid = len(pcm) // 2
        samples = np.zeros(self.frame_samples, dtype=np.float32)
        samples[:valid] = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
        length = self.frame_samples
        if is_last:
            length = min(self.frame_samples - 1, max(valid, self._min_last_length()))
        frame = StreamFrame(src.stream_id, samples, is_first=not src.started, is_last=is_last, length=length)
        src.started = True
        src.fed += valid
        if valid and not is_last:
            self._watch(src, samples[:valid])
        return frame

    def _watch(self, src: Source, samples: np.ndarray) -> None:
        """Levels for the health line; a stream that hears speech and says nothing gets reset."""
        sumsq = float(np.dot(samples, samples))
        n = len(samples)
        src.window.fed += n
        src.window.sumsq += sumsq
        if dbfs(sumsq, n) < LOUD_DBFS:
            return
        src.window.loud += n
        src.loud_without_text += n / SAMPLE_RATE
        if src.loud_without_text >= src.stall_limit:
            log.warning("meeting %s %s: %.0f s of audio at speech level and no text from the model — resetting "
                        "its stream at %.1f s", self.meeting_id, src.name, src.loud_without_text,
                        src.fed / SAMPLE_RATE)
            src.reset_pending = True
            src.loud_without_text = 0.0
            src.stall_limit = min(2 * src.stall_limit, MAX_STALL_S)

    def _close_stream(self, src: Source) -> StreamFrame:
        """Ends the source's model stream with a short silent last frame; its audio goes on in a new one."""
        old = src.stream_id
        length = self._min_last_length()
        frame = StreamFrame(old, np.zeros(self.frame_samples, dtype=np.float32), is_first=False, is_last=True,
                            length=length)
        self._closing.add(old)
        src.stream_id = self.new_stream_id()
        self._by_stream[src.stream_id] = (src, src.fed / SAMPLE_RATE)
        src.started = False
        src.reset_pending = False
        src.resets += 1
        return frame

    def _maybe_log_stats(self) -> None:
        clock = max(s.next_offset for s in self.sources.values()) / SAMPLE_RATE
        if clock < self._next_stats:
            return
        self._next_stats = (clock // STATS_EVERY_S + 1) * STATS_EVERY_S
        span = clock - self._last_stats_clock
        self._last_stats_clock = clock
        for src in self.sources.values():
            w = src.window
            behind = clock - src.next_offset / SAMPLE_RATE
            loud = 100 * w.loud / w.fed if w.fed else 0
            log.info("meeting %s %s @%.0fs: received %.1f s (gaps %.1f s, %.1f s behind), level %.0f dBFS, "
                     "loud %.0f%%, %d partials, %d finals, %d resets", self.meeting_id, src.name, clock,
                     w.received / SAMPLE_RATE, w.gap / SAMPLE_RATE, behind, dbfs(w.sumsq, w.fed), loud,
                     w.partials, w.finals, src.resets)
            # The Mac fills its own holes with silence, so a live source that brings less than the call's
            # time has stopped sending or is read at the wrong sample rate (44.1 kHz read as 48 → 92 %,
            # 24 kHz AirPods in a call → 50 %; 2026-12-03).
            brought = (w.received + w.gap) / SAMPLE_RATE
            if not src.ended and span >= STATS_EVERY_S / 2 and brought < BEHIND_RATIO * span:
                log.warning("meeting %s %s is falling behind: %.1f s of audio for %.0f s of call (%.0f%%) — "
                            "stopped sending, or read at the wrong sample rate on the Mac", self.meeting_id,
                            src.name, brought, span, 100 * brought / span)
            src.window = Window()
