"""Session logic without a GPU: `uv run --no-sync python -m unittest discover -s tests` (from server/)."""

import itertools
import unittest

import numpy as np

from memoir_asr.frames import StepResult
from memoir_asr.protocol import HEADER, ProtocolError, parse_audio_frame, validate_start
from memoir_asr.session import Session

FRAME = 8960  # 560 ms model frame


def pcm(n: int, value: int = 1000) -> bytes:
    return np.full(n, value, dtype="<i2").tobytes()


def session(sources=("me",)) -> Session:
    ids = itertools.count(1)
    return Session("m1", list(sources), FRAME, lambda: next(ids))


class IngestTest(unittest.TestCase):
    def test_frames_are_cut_at_model_size(self):
        s = session()
        for i in range(0, 2 * FRAME, 1600):
            s.ingest("me", i, pcm(1600))
        first = s.ready_frames()
        self.assertEqual(len(first), 1)
        self.assertTrue(first[0].is_first)
        self.assertEqual(first[0].length, FRAME)
        self.assertAlmostEqual(float(first[0].samples[0]), 1000 / 32768, places=6)
        second = s.ready_frames()
        self.assertFalse(second[0].is_first)
        self.assertEqual(s.ready_frames(), [])

    def test_gap_is_filled_with_silence_and_overlap_dropped(self):
        s = session()
        s.ingest("me", 0, pcm(1600))
        s.ingest("me", 3200, pcm(1600))  # 1600-sample gap
        s.ingest("me", 4000, pcm(1600))  # 800 samples overlap
        self.assertEqual(s.sources["me"].next_offset, 5600)
        self.assertEqual(len(s.sources["me"].pcm), 2 * 5600)
        self.assertEqual(bytes(s.sources["me"].pcm[3200:6400]), bytes(3200))

    def test_last_frame_has_audio_and_padding(self):
        s = session()
        s.ingest("me", 0, pcm(1000))
        (last,) = s.final_frames()
        self.assertTrue(last.is_last and last.is_first)
        self.assertEqual(last.length, 4000)  # ≥ 0.25 s of audio (silence counts) and < a full frame
        self.assertEqual(last.samples.shape, (FRAME,))
        self.assertEqual(float(last.samples[1000]), 0.0)
        self.assertEqual(s.final_frames(), [])  # already ended

    def test_last_frame_keeps_long_tail_and_padding(self):
        s = session()
        s.ingest("me", 0, pcm(FRAME - 10))
        (last,) = s.final_frames()
        self.assertEqual(last.length, FRAME - 10)

    def test_last_frame_when_audio_divides_evenly(self):
        s = session()
        s.ingest("me", 0, pcm(FRAME))
        s.ready_frames()
        (last,) = s.final_frames()  # nothing left: a silent last frame still flushes the tail
        self.assertEqual((last.is_last, last.length, float(abs(last.samples).max())), (True, 4000, 0.0))


class MessageTest(unittest.TestCase):
    def step(self, s, partial="", final="", start=None, end=None):
        return s.handle([StepResult(1, partial, final, start, end)])

    def test_partial_then_final(self):
        s = session()
        self.assertEqual(self.step(s, partial="hello")[0]["text"], "hello")
        self.assertEqual(self.step(s, partial="hello"), [])  # unchanged → nothing
        msgs = self.step(s, final="Hello there", start=0.1, end=1.2)
        self.assertEqual([m["type"] for m in msgs], ["final", "partial"])
        self.assertEqual((msgs[0]["seg"], msgs[0]["t0"], msgs[0]["t1"]), (0, 0.1, 1.2))
        self.assertEqual(msgs[1]["seg"], 1)

    def test_late_punctuation_moves_to_previous_final(self):
        s = session()
        self.step(s, final="Can we confirm the budget", start=0.0, end=2.0)
        msgs = self.step(s, partial="? Alice will")
        self.assertEqual(msgs[0], {**msgs[0], "type": "final", "seg": 0, "text": "Can we confirm the budget?"})
        self.assertEqual(msgs[1]["text"], "Alice will")
        self.assertEqual(self.step(s, partial="? Alice will follow")[0]["text"], "Alice will follow")  # no re-amend

    def test_punctuation_only_final_is_dropped(self):
        s = session()
        self.step(s, final="See you Tuesday", start=0.0, end=1.0)
        msgs = self.step(s, final=".")
        finals = [m for m in msgs if m["type"] == "final"]
        self.assertEqual(finals, [{**finals[0], "seg": 0, "text": "See you Tuesday."}])
        self.assertEqual(s.sources["me"].seg, 1)

    def test_flush_promotes_open_partial(self):
        s = session()
        self.step(s, partial="unfinished thought")
        (msg,) = s.flush_partials()
        self.assertEqual((msg["type"], msg["seg"], msg["text"]), ("final", 0, "unfinished thought"))


class HealthTest(unittest.TestCase):
    """A stream that hears speech and says nothing is reset (the 2026-12-03 call lost Them after 30 min)."""

    def feed(self, s, seconds, value=3000, source="me", results=None):
        """Feed `seconds` of audio frame by frame; the model answers each step with `results(stream_id)`."""
        out = []
        start = s.sources[source].next_offset
        for i in range(round(seconds * 16000 / FRAME)):
            s.ingest(source, start + i * FRAME, pcm(FRAME, value))
            while frames := s.ready_frames():
                out.extend(frames)
                for f in frames:
                    r = results(f) if results else None
                    if r is not None:
                        s.handle([r])
        return out

    def test_loud_audio_without_text_resets_the_stream(self):
        s = session()
        frames = self.feed(s, 40)
        closing = [f for f in frames if f.is_last]
        self.assertEqual(len(closing), 1)
        self.assertEqual(closing[0].stream_id, 1)
        after = frames[next(i for i, f in enumerate(frames) if f is closing[0]) + 1]
        self.assertEqual((after.stream_id, after.is_first, after.is_last), (2, True, False))
        self.assertEqual(s.sources["me"].resets, 1)
        self.assertEqual(s.sources["me"].stall_limit, 60.0)  # backs off: music isn't speech

    def test_text_keeps_the_stream(self):
        s = session()
        n = itertools.count()
        self.feed(s, 120, results=lambda f: StepResult(f.stream_id, f"word {next(n) // 5}", "", None, None))
        self.assertEqual(s.sources["me"].resets, 0)

    def test_quiet_audio_never_resets(self):
        s = session()
        self.feed(s, 120, value=10)  # about −70 dBFS: a quiet line, not speech
        self.assertEqual(s.sources["me"].resets, 0)

    def test_new_stream_times_are_in_call_time(self):
        s = session()
        frames = self.feed(s, 40)
        base = s._by_stream[2][1]
        self.assertGreater(base, 29)
        msgs = s.handle([StepResult(2, "", "Back again", 1.0, 2.0)])
        final = next(m for m in msgs if m["type"] == "final")
        self.assertEqual((final["t0"], final["t1"]), (round(base + 1.0, 2), round(base + 2.0, 2)))
        self.assertTrue(any(f.stream_id == 2 for f in frames))

    def test_reset_stream_keeps_its_open_partial(self):
        s = session()
        s.handle([StepResult(1, "half a sentence", "", None, None)])
        s.sources["me"].loud_without_text = 0
        s.sources["me"].reset_pending = True
        (closing,) = s.ready_frames()
        self.assertTrue(closing.is_last)
        msgs = s.handle([StepResult(1, "half a sentence", "", None, None)])
        finals = [m for m in msgs if m["type"] == "final"]
        self.assertEqual([m["text"] for m in finals], ["half a sentence"])
        self.assertNotIn(1, s._by_stream)  # the old stream is forgotten

    def test_stats_and_gaps_are_logged(self):
        s = session(("me", "them"))
        with self.assertLogs("memoir_asr.session", level="INFO") as logs:
            s.ingest("them", 0, pcm(1600))
            s.ingest("them", 5 * 16000, pcm(1600))  # 5 s hole
            for i in range(0, 61 * 16000, 16000):
                s.ingest("me", i, pcm(16000))
        text = "\n".join(logs.output)
        self.assertIn("them: 4.9 s of no audio", text)
        self.assertIn("them @60s: received 0.2 s (gaps 4.9 s, 54.9 s behind)", text)
        self.assertIn("behind", text)
        self.assertIn("me @60s: received 60.0 s", text)


    def test_a_source_at_the_wrong_rate_is_warned_about(self):
        # 2026-12-03: Them came at 30 s per minute (24 kHz AirPods read as 48 kHz) while Me was on time.
        s = session(("me", "them"))
        with self.assertLogs("memoir_asr.session", level="INFO") as logs:
            for i in range(61):
                s.ingest("me", i * 16000, pcm(16000))
                s.ingest("them", i * 8000, pcm(8000))
        warnings = [r for r in logs.records if r.levelname == "WARNING"]
        self.assertEqual(len(warnings), 1)
        self.assertRegex(warnings[0].getMessage(), r"them is falling behind: 29\.5 s of audio for 60 s of call \(49%\)")

    def test_sources_on_time_are_not_warned_about(self):
        s = session(("me", "them"))
        with self.assertLogs("memoir_asr.session", level="INFO") as logs:
            for i in range(121):
                s.ingest("me", i * 16000, pcm(16000))
                s.ingest("them", i * 16000 + 4000, pcm(16000))  # a quarter second apart is fine
        self.assertFalse([r for r in logs.records if r.levelname == "WARNING"])


class ProtocolTest(unittest.TestCase):
    def test_frame_header(self):
        source, offset, data = parse_audio_frame(HEADER.pack(1, 12345) + pcm(4))
        self.assertEqual((source, offset, len(data)), ("them", 12345, 8))
        with self.assertRaises(ProtocolError):
            parse_audio_frame(b"\x00" * 5)

    def test_start_validation(self):
        self.assertEqual(validate_start({"type": "start", "meeting_id": "a1"})["sources"], ["me"])
        with self.assertRaises(ProtocolError):
            validate_start({"type": "start", "meeting_id": "../x"})


if __name__ == "__main__":
    unittest.main()
