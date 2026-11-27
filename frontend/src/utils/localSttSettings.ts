/**
 * Per-device VAD settings for STT. These used to live in the server's
 * `platform_settings`, but each client has different mic
 * characteristics (laptop built-in vs USB headset vs iPhone
 * close-field), so one shared value is always a compromise. Now
 * stored in `localStorage`, local to this browser profile.
 *
 * One-time migration: new installs with no local value yet pull from
 * the server's `/v1/platform/settings` response, persist locally, and
 * never consult the server for these keys again. After every client
 * has migrated we can drop them from the GET response too.
 */

export const DEFAULT_SILENCE_THRESHOLD_DB = -35;
export const DEFAULT_SILENCE_TIMEOUT_MS = 500;
export const DEFAULT_MIN_DURATION_MS = 400;
export const DEFAULT_ATTACK_DEBOUNCE_MS = 300;

const KEYS = {
  silenceThresholdDb: "relay_stt_silence_threshold_db",
  silenceTimeoutMs: "relay_stt_silence_timeout_ms",
  minDurationMs: "relay_stt_min_duration_ms",
  attackDebounceMs: "relay_stt_attack_debounce_ms",
} as const;

function _readNumber(key: string): number | null {
  try {
    const raw = localStorage.getItem(key);
    if (raw === null) return null;
    const n = Number(raw);
    return Number.isFinite(n) ? n : null;
  } catch {
    return null;
  }
}

function _writeNumber(key: string, value: number) {
  try {
    localStorage.setItem(key, String(value));
  } catch {
    /* private window / quota — fall through */
  }
}

/** Per-device STT provider override, mirroring the
 *  `stt_local_provider` key iOS uses:
 *  - `"whisper"`: transcribe mic segments locally via
 *    `useWhisperLocal` and send text_input instead of audio_input.
 *  - `"deepgram-flux"`: stream each utterance from speech onset
 *    through the server to Deepgram Flux, which decides when the
 *    turn is over (see `useLiveMic` streaming mode). */
const _LOCAL_PROVIDER_KEY = "stt_local_provider";

export type LocalSttProvider = "whisper" | "deepgram-flux" | null;

export function getLocalSttProvider(): LocalSttProvider {
  try {
    const v = localStorage.getItem(_LOCAL_PROVIDER_KEY);
    return v === "whisper" || v === "deepgram-flux" ? v : null;
  } catch {
    return null;
  }
}

// Deepgram Flux end-of-turn tuning. Plain defaults — no server value
// to migrate from.
export const DEFAULT_FLUX_EOT_THRESHOLD = 0.7;
export const DEFAULT_FLUX_EOT_TIMEOUT_MS = 3000;
const _FLUX_EOT_THRESHOLD_KEY = "relay_stt_flux_eot_threshold";
const _FLUX_EOT_TIMEOUT_KEY = "relay_stt_flux_eot_timeout_ms";

export const FluxSttSettings = {
  /** How sure Flux must be that you've finished (0.5–1.0). Higher
   *  waits longer before answering, and interrupts less. */
  getEotThreshold: (): number => _readNumber(_FLUX_EOT_THRESHOLD_KEY) ?? DEFAULT_FLUX_EOT_THRESHOLD,
  /** Silence after which Flux ends the turn regardless. */
  getEotTimeoutMs: (): number => _readNumber(_FLUX_EOT_TIMEOUT_KEY) ?? DEFAULT_FLUX_EOT_TIMEOUT_MS,
  setEotThreshold: (v: number) => _writeNumber(_FLUX_EOT_THRESHOLD_KEY, v),
  setEotTimeoutMs: (v: number) => _writeNumber(_FLUX_EOT_TIMEOUT_KEY, v),
};

export function setLocalSttProvider(v: LocalSttProvider): void {
  try {
    if (v === null) localStorage.removeItem(_LOCAL_PROVIDER_KEY);
    else localStorage.setItem(_LOCAL_PROVIDER_KEY, v);
  } catch {
    /* private window — ignore */
  }
}

export const LocalSttSettings = {
  getSilenceThresholdDb: (): number | null => _readNumber(KEYS.silenceThresholdDb),
  getSilenceTimeoutMs: (): number | null => _readNumber(KEYS.silenceTimeoutMs),
  getMinDurationMs: (): number | null => _readNumber(KEYS.minDurationMs),
  getAttackDebounceMs: (): number | null => _readNumber(KEYS.attackDebounceMs),

  setSilenceThresholdDb: (v: number) => _writeNumber(KEYS.silenceThresholdDb, v),
  setSilenceTimeoutMs: (v: number) => _writeNumber(KEYS.silenceTimeoutMs, v),
  setMinDurationMs: (v: number) => _writeNumber(KEYS.minDurationMs, v),
  setAttackDebounceMs: (v: number) => _writeNumber(KEYS.attackDebounceMs, v),

  /** Resolve an effective value: use the local stored value if
   *  present, otherwise seed from a server-provided value by writing
   *  it locally and returning it. Falls back to the hard-coded
   *  default if the server didn't supply one either. */
  resolveSilenceThresholdDb(serverFallback: number | undefined): number {
    const existing = _readNumber(KEYS.silenceThresholdDb);
    if (existing !== null) return existing;
    const v = serverFallback ?? DEFAULT_SILENCE_THRESHOLD_DB;
    _writeNumber(KEYS.silenceThresholdDb, v);
    return v;
  },
  resolveSilenceTimeoutMs(serverFallback: number | undefined): number {
    const existing = _readNumber(KEYS.silenceTimeoutMs);
    if (existing !== null) return existing;
    const v = serverFallback ?? DEFAULT_SILENCE_TIMEOUT_MS;
    _writeNumber(KEYS.silenceTimeoutMs, v);
    return v;
  },
  resolveMinDurationMs(serverFallback: number | undefined): number {
    const existing = _readNumber(KEYS.minDurationMs);
    if (existing !== null) return existing;
    const v = serverFallback ?? DEFAULT_MIN_DURATION_MS;
    _writeNumber(KEYS.minDurationMs, v);
    return v;
  },
  resolveAttackDebounceMs(serverFallback: number | undefined): number {
    const existing = _readNumber(KEYS.attackDebounceMs);
    if (existing !== null) return existing;
    const v = serverFallback ?? DEFAULT_ATTACK_DEBOUNCE_MS;
    _writeNumber(KEYS.attackDebounceMs, v);
    return v;
  },
};
