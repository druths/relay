"""Deepgram Flux: streaming STT with end-of-turn detection built in.

One `FluxTurn` per user utterance. The phone opens it when its local
VAD hears speech (sending a short pre-roll first), streams 16 kHz PCM
while the user talks, and Flux decides when they have finished — from
what was said, not just how long it has been quiet. The turn closes at
Flux's `EndOfTurn`, so silence between turns is never streamed.
"""

from __future__ import annotations

import asyncio
import json
import logging
import time
from urllib.parse import urlencode

import websockets

from app.config import settings
from app.services.stt.base import StreamingSTTResult, StreamingSTTTurn

logger = logging.getLogger(__name__)

FLUX_URL = "wss://api.deepgram.com/v2/listen"
FLUX_MODEL = "flux-general-en"
SAMPLE_RATES = {8000, 16000, 24000, 44100, 48000}

DEFAULT_EOT_THRESHOLD = 0.7
DEFAULT_EOT_TIMEOUT_MS = 3000
# A turn that never ends (stuck client, no speech Flux recognises) is cut
# off here and finished with whatever was heard.
MAX_TURN_SECONDS = 120
# After asking Flux to finish, how long to wait for it to close.
FINISH_TIMEOUT = 5.0


def flux_key(platform_key: str | None) -> str | None:
    """Flux shares the Deepgram key used for TTS."""
    return platform_key or settings.deepgram_api_key or None


def _ms(start: float | None, end: float | None) -> int | None:
    if start is None or end is None:
        return None
    return round((end - start) * 1000)


class FluxTurn(StreamingSTTTurn):
    def __init__(
        self,
        api_key: str,
        sample_rate: int = 16000,
        eot_threshold: float | None = None,
        eot_timeout_ms: int | None = None,
    ):
        self._api_key = api_key
        self.sample_rate = sample_rate if sample_rate in SAMPLE_RATES else 16000
        self.eot_threshold = min(1.0, max(0.5, eot_threshold or DEFAULT_EOT_THRESHOLD))
        self.eot_timeout_ms = int(min(60000, max(500, eot_timeout_ms or DEFAULT_EOT_TIMEOUT_MS)))
        self._audio: asyncio.Queue[bytes | None] = asyncio.Queue()
        self._ended = False
        self._audio_bytes = 0

        self._t_open = time.monotonic()
        self._t_connected: float | None = None
        self._t_start_of_turn: float | None = None
        self._t_end: float | None = None

    @property
    def ended(self) -> bool:
        return self._ended

    def feed(self, chunk: bytes) -> None:
        if not self._ended:
            self._audio.put_nowait(chunk)

    def stop(self) -> None:
        if not self._ended:
            self._audio.put_nowait(None)

    async def run(self) -> StreamingSTTResult:
        params = {
            "model": FLUX_MODEL,
            "encoding": "linear16",
            "sample_rate": self.sample_rate,
            "eot_threshold": self.eot_threshold,
            "eot_timeout_ms": self.eot_timeout_ms,
        }
        url = f"{FLUX_URL}?{urlencode(params)}"
        transcript = ""
        trigger = "closed"
        endpoint_delay_ms: int | None = None
        sender: asyncio.Task | None = None
        try:
            async with asyncio.timeout(MAX_TURN_SECONDS):
                ws = await websockets.connect(
                    url, additional_headers={"Authorization": f"Token {self._api_key}"},
                    open_timeout=10,
                )
                self._t_connected = time.monotonic()
                try:
                    sender = asyncio.create_task(self._send_audio(ws))
                    async for raw in ws:
                        if isinstance(raw, bytes):
                            continue
                        msg = json.loads(raw)
                        mtype = msg.get("type")
                        if mtype == "Error":
                            raise RuntimeError(f"Flux error {msg.get('code')}: {msg.get('description')}")
                        if mtype == "Warning":
                            logger.info("[flux] warning %s: %s", msg.get("code"), msg.get("description"))
                            continue
                        if mtype != "TurnInfo":
                            continue
                        event = msg.get("event")
                        transcript = msg.get("transcript") or transcript
                        if event == "StartOfTurn" and self._t_start_of_turn is None:
                            self._t_start_of_turn = time.monotonic()
                        elif event == "EndOfTurn":
                            self._t_end = time.monotonic()
                            trigger = msg.get("trigger") or "model"
                            endpoint_delay_ms = _endpoint_delay_ms(msg)
                            break
                finally:
                    self._ended = True
                    if sender:
                        sender.cancel()
                    try:
                        await ws.send(json.dumps({"type": "CloseStream"}))
                    except Exception:
                        pass
                    await ws.close()
        except TimeoutError:
            self._ended = True
            if self._t_connected is None:
                logger.warning("[flux] connect timed out")
                return StreamingSTTResult("", "error", self._timings(None))
            logger.warning("[flux] turn hit the %ds cap; using what was heard", MAX_TURN_SECONDS)
            trigger = "max_duration"
        except asyncio.CancelledError:
            self._ended = True
            raise
        except Exception as exc:
            self._ended = True
            logger.warning("[flux] stream failed: %r", exc)
            return StreamingSTTResult(transcript.strip(), "error", self._timings(endpoint_delay_ms))
        if self._t_end is None:
            self._t_end = time.monotonic()
        return StreamingSTTResult(transcript.strip(), trigger, self._timings(endpoint_delay_ms))

    async def _send_audio(self, ws) -> None:
        try:
            while (chunk := await self._audio.get()) is not None:
                self._audio_bytes += len(chunk)
                await ws.send(chunk)
            # Client stopped: end any turn in progress, then close. Flux
            # handles these in order, so the ForceEndTurn's EndOfTurn
            # arrives before the connection closes.
            await ws.send(json.dumps({"type": "ForceEndTurn"}))
            await ws.send(json.dumps({"type": "CloseStream"}))
            # Flux closes once it has worked through the audio; don't
            # wait on it forever.
            await asyncio.sleep(FINISH_TIMEOUT)
            await ws.close()
        except websockets.ConnectionClosed:
            pass

    def _timings(self, endpoint_delay_ms: int | None) -> dict[str, int | None]:
        return {
            "connect_ms": _ms(self._t_open, self._t_connected),
            "open_to_speech_ms": _ms(self._t_open, self._t_start_of_turn),
            "open_to_end_ms": _ms(self._t_open, self._t_end),
            # Flux's own wait: audio time from the last word to its decision.
            "endpoint_delay_ms": endpoint_delay_ms,
            "audio_ms": round(self._audio_bytes / (2 * self.sample_rate) * 1000),
        }


def _endpoint_delay_ms(msg: dict) -> int | None:
    """Audio time between the end of the last word and the end of the
    window Flux had heard when it called the turn."""
    try:
        words = msg.get("words") or []
        last_end = float(words[-1]["end"]) if words and words[-1].get("end") is not None else None
        window_end = float(msg["audio_window_end"])
    except (KeyError, TypeError, ValueError):
        return None
    if last_end is None:
        return None
    return max(0, round((window_end - last_end) * 1000))
