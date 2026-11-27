"""Base class for STT providers."""

from __future__ import annotations

from abc import ABC, abstractmethod


class STTProvider(ABC):
    @abstractmethod
    async def transcribe(
        self,
        audio_bytes: bytes,
        format: str = "webm",
        no_speech_threshold: float = 0.5,
    ) -> str:
        """Transcribe audio to text.

        Args:
            audio_bytes: Raw audio file bytes.
            format: Audio format (webm, mp3, wav, etc.).
            no_speech_threshold: Segments with no_speech_prob >= this are filtered.

        Returns:
            Transcribed text string.
        """
        ...


class StreamingSTTTurn(ABC):
    """One user turn transcribed while it is spoken.

    The client opens a turn when it hears speech, `feed`s audio as it
    arrives, and the provider decides when the turn is over. `run` owns
    the provider connection and returns once the turn has ended; cancel
    it to drop the turn. Swappable per vendor (Deepgram Flux today;
    AssemblyAI's streaming API has the same shape).
    """

    @abstractmethod
    def feed(self, chunk: bytes) -> None:
        """Queue raw audio. Never blocks; ignored once the turn has ended."""

    @abstractmethod
    def stop(self) -> None:
        """The client gave up waiting: end the turn with what was heard."""

    @abstractmethod
    async def run(self) -> "StreamingSTTResult":
        """Stream the audio and return once the turn ends."""


class StreamingSTTResult:
    """What a streaming turn produced, plus timings for the voice logs."""

    def __init__(self, text: str, trigger: str, timings: dict[str, int | None]):
        self.text = text
        # Why the turn ended: provider-specific (`model`, `timeout`,
        # `manual`), `closed` if the stream ended without one, `error`.
        self.trigger = trigger
        self.timings = timings
