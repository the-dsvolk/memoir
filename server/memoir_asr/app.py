"""WebSocket endpoint `/v1/stream` (DESIGN.md §6) — MVP subset: start / audio / stop, partials and finals.

The asyncio loop only moves bytes and JSON; every model call goes to a single-thread executor, so
the GPU pipeline is used from one thread and the socket never blocks on inference.
"""

import asyncio
import hmac
import json
import logging
from concurrent.futures import ThreadPoolExecutor

from fastapi import FastAPI, WebSocket, WebSocketDisconnect

from .engine import Engine
from .protocol import PROTOCOL, ProtocolError, error, parse_audio_frame, validate_start
from .session import Session
from .settings import Settings
from .store import Store
from .version import VERSION

log = logging.getLogger(__name__)


def create_app(settings: Settings, engine: Engine) -> FastAPI:
    app = FastAPI(title="memoir-asr")
    asr = ThreadPoolExecutor(max_workers=1, thread_name_prefix="asr")
    busy = asyncio.Lock()

    def authorized(ws: WebSocket) -> bool:
        header = ws.headers.get("authorization", "")
        return header.startswith("Bearer ") and hmac.compare_digest(header[7:].strip(), settings.token)

    async def send(ws: WebSocket, msg: dict) -> None:
        await ws.send_text(json.dumps(msg, ensure_ascii=False))

    @app.websocket("/v1/stream")
    async def stream(ws: WebSocket) -> None:
        await ws.accept()
        if not authorized(ws):
            await send(ws, error("unauthorized", "missing or wrong bearer token"))
            await ws.close(code=1008)
            return
        if busy.locked():
            await send(ws, error("busy", "another meeting is being transcribed"))
            await ws.close(code=1013)
            return
        async with busy:
            await run_meeting(ws)

    async def run_meeting(ws: WebSocket) -> None:
        loop = asyncio.get_running_loop()
        try:
            start = validate_start(json.loads(await ws.receive_text()))
        except (ProtocolError, ValueError, WebSocketDisconnect) as e:
            if not isinstance(e, WebSocketDisconnect):
                await send(ws, error(getattr(e, "code", "bad_start"), str(e)))
                await ws.close(code=1002)
            return

        session = Session(start["meeting_id"], start["sources"], engine.frame_samples, engine.new_stream_id)
        store = Store(settings.data_dir, start, engine.model_label)
        log.info("meeting %s started (%s; client %s)", start["meeting_id"], ", ".join(start["sources"]),
                 start.get("client_version", "before 0.3"))
        await send(ws, {"type": "ready", "meeting_id": start["meeting_id"], "model": engine.model_label,
                        "chunk_ms": settings.chunk_ms, "resume_from": {s: 0 for s in start["sources"]},
                        "server_version": VERSION, "protocol": PROTOCOL})

        connected = True
        audio = asyncio.Event()

        async def emit(messages: list[dict]) -> None:
            nonlocal connected
            for msg in messages:
                if msg["type"] == "final":
                    store.append(msg)
                if connected:
                    try:
                        await send(ws, msg)
                    except Exception:  # client went away mid-send
                        connected = False

        async def step(frames) -> None:
            """One model step. A failed step is logged and its frames dropped — it must not end the
            pump, or every source would go quiet for the rest of the call."""
            try:
                results = await loop.run_in_executor(asr, engine.step, frames)
            except Exception:
                log.exception("meeting %s: model step failed (%s) — skipped", start["meeting_id"],
                              ", ".join(f"stream {f.stream_id}{' last' if f.is_last else ''}" for f in frames))
                return
            await emit(session.handle(results))

        async def pump() -> None:
            while True:
                await audio.wait()
                audio.clear()
                while frames := session.ready_frames():
                    await step(frames)

        pump_task = asyncio.create_task(pump())
        try:
            while True:
                msg = await ws.receive()
                if msg["type"] == "websocket.disconnect":
                    connected = False
                    break
                if msg.get("bytes") is not None:
                    try:
                        source, offset, pcm = parse_audio_frame(msg["bytes"])
                    except ProtocolError as e:
                        await send(ws, error("bad_frame", str(e)))
                        continue
                    session.ingest(source, offset, pcm)
                    audio.set()
                elif msg.get("text") is not None:
                    data = json.loads(msg["text"])
                    if data.get("type") == "stop":
                        break
                    if data.get("type") in ("note", "prep", "meta"):  # in-call notes, prep, renames
                        store.append(data)
        except WebSocketDisconnect:
            connected = False
        finally:
            pump_task.cancel()
            try:
                await pump_task
            except asyncio.CancelledError:
                pass
            # Drain what's buffered, then end every model stream (frees its pipeline state).
            while frames := session.ready_frames():
                await step(frames)
            if frames := session.final_frames():
                await step(frames)
            await emit(session.flush_partials())
            store.close()
            for line in session.summary():
                log.info(line)
            log.info("meeting %s stopped -> %s", start["meeting_id"], store.path)
            if connected:
                await send(ws, {"type": "stopped", "path": str(store.path.relative_to(settings.data_dir))})
                await ws.close()

    return app
