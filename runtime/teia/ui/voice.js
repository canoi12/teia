// Local voice-to-text microphone button using MediaRecorder and chunked upload.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";
import { api } from "./api.js";

const RAW_CHUNK_BYTES = 110 * 1024;
const POLL_MS = 250;
const MIME_CANDIDATES = [
  "audio/webm;codecs=opus",
  "audio/webm",
  "audio/ogg;codecs=opus",
  "audio/ogg",
];

let statusCache = null;
let statusPromise = null;
const statusListeners = new Set();

function loadStatus() {
  if (statusCache) return Promise.resolve(statusCache);
  if (!statusPromise) {
    statusPromise = api("/api/voice/status")
      .then(s => { statusCache = s; return s; })
      .catch(e => {
        statusPromise = null;
        return { available: false, reason: e.message || "voice status failed" };
      });
  }
  return statusPromise;
}

export function invalidateVoiceStatus() {
  statusCache = null;
  statusPromise = null;
  if (statusListeners.size === 0) return;
  loadStatus().then(s => {
    for (const fn of statusListeners) fn(s);
  });
}

const hasMedia = () => Boolean(
  typeof navigator !== "undefined"
  && navigator.mediaDevices
  && navigator.mediaDevices.getUserMedia
  && typeof window !== "undefined"
  && window.MediaRecorder
);

function pickMime() {
  if (typeof MediaRecorder.isTypeSupported !== "function") return "";
  return MIME_CANDIDATES.find(m => MediaRecorder.isTypeSupported(m)) || "";
}

function fmtTimer(sec) {
  const m = Math.floor(sec / 60);
  const s = sec % 60;
  return `${m}:${String(s).padStart(2, "0")}`;
}

function bytesToBase64(bytes) {
  let bin = "";
  const step = 0x8000;
  for (let i = 0; i < bytes.length; i += step) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
  }
  return btoa(bin);
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

const MicIcon = () => html`<${Svg} name="mic" size=${15} />`;

const StopRecIcon = () => html`<${Svg} name="stop-recording" size=${12} />`;

const BusyIcon = () => html`<${Svg} name="busy" size=${15} />`;

// onLive gets { settled, partial } while the person speaks, if the model is kept loaded, and null at the end.
export function VoiceButton({ chat, onTranscript, onLive, onError, disabled }) {
  const [status, setStatus] = useState(statusCache);
  const [phase, setPhase] = useState("idle");
  const [elapsed, setElapsed] = useState(0);
  const mounted = useRef(true);
  const cancelled = useRef(false);
  const recorderRef = useRef(null);
  const streamRef = useRef(null);
  const chunksRef = useRef([]);
  const timerRef = useRef(null);
  const mediaOk = hasMedia();
  const live = useRef(onLive);
  live.current = onLive;
  const showLive = text => { if (mounted.current && live.current) live.current(text); };

  const stopTracks = () => {
    const stream = streamRef.current;
    if (stream) {
      stream.getTracks().forEach(t => t.stop());
      streamRef.current = null;
    }
  };

  useEffect(() => {
    mounted.current = true;
    cancelled.current = false;
    const onStatus = s => { if (mounted.current) setStatus(s); };
    if (mediaOk) {
      statusListeners.add(onStatus);
      loadStatus().then(onStatus);
    }
    return () => {
      statusListeners.delete(onStatus);
      mounted.current = false;
      cancelled.current = true;
      clearInterval(timerRef.current);
      if (recorderRef.current && recorderRef.current.state !== "inactive") {
        try { recorderRef.current.stop(); } catch {}
      }
      stopTracks();
    };
  }, []);

  const upload = async (id, blob) => {
    const buf = new Uint8Array(await blob.arrayBuffer());
    for (let off = 0; off < buf.length; off += RAW_CHUNK_BYTES) {
      if (cancelled.current) return;
      await api("/api/voice/chunk", { id, data: bytesToBase64(buf.subarray(off, off + RAW_CHUNK_BYTES)) });
    }
  };

  // Sends the recording while it is made. `sent` ends with the id of the job, or null if it broke.
  const startStream = mime => {
    const stream = { over: false };
    stream.sent = api("/api/voice/start", { mime, chat }).then(r => {
      if (r.live) follow(r.id, stream);
      return r.id;
    }).catch(() => null);
    stream.push = blob => {
      stream.sent = stream.sent.then(id => id && upload(id, blob).then(() => id)).catch(() => null);
    };
    return stream;
  };
  const follow = async (id, stream) => {
    while (!stream.over && !cancelled.current) {
      try {
        const job = await api(`/api/voice/jobs/${id}`);
        if (!stream.over) showLive({ settled: job.settled || "", partial: job.partial || "" });
      } catch { return; }
      await sleep(POLL_MS);
    }
  };

  const transcribe = async (stream, blob, mime) => {
    let id = await stream.sent;
    if (cancelled.current) return;
    if (!id) {
      id = (await api("/api/voice/start", { mime: blob.type || mime || "", chat })).id;
      await upload(id, blob);
    }
    if (cancelled.current) return;
    await api("/api/voice/finish", { id });
    while (!cancelled.current) {
      await sleep(POLL_MS);
      if (cancelled.current) return;
      const job = await api(`/api/voice/jobs/${id}`);
      if (job.status === "done") {
        const text = (job.text || "").trim();
        if (text && onTranscript) onTranscript(text);
        return;
      }
      if (job.status === "error") {
        throw new Error(job.error || "Transcription failed");
      }
    }
  };

  const startRecording = async () => {
    if (onError) onError("");
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch (err) {
      if (mounted.current && onError) onError((err && err.message) || "Microphone access denied");
      return;
    }
    if (!mounted.current) {
      stream.getTracks().forEach(t => t.stop());
      return;
    }
    const mime = pickMime();
    let rec;
    try {
      const opts = mime ? { mimeType: mime, audioBitsPerSecond: 32000 } : { audioBitsPerSecond: 32000 };
      rec = new MediaRecorder(stream, opts);
    } catch (err) {
      stream.getTracks().forEach(t => t.stop());
      if (mounted.current && onError) onError((err && err.message) || "Cannot start audio recorder");
      return;
    }
    chunksRef.current = [];
    streamRef.current = stream;
    recorderRef.current = rec;
    cancelled.current = false;
    const sending = startStream(rec.mimeType || mime || "audio/webm");
    rec.ondataavailable = e => {
      if (!e.data || !e.data.size) return;
      chunksRef.current.push(e.data);
      sending.push(e.data);
    };
    rec.onerror = e => {
      clearInterval(timerRef.current);
      stopTracks();
      recorderRef.current = null;
      sending.over = true;
      showLive(null);
      if (mounted.current) {
        setPhase("idle");
        if (onError) onError((e.error && e.error.message) || "Recording failed");
      }
    };
    rec.onstop = async () => {
      clearInterval(timerRef.current);
      stopTracks();
      recorderRef.current = null;
      if (!mounted.current || cancelled.current) return;
      const blob = new Blob(chunksRef.current, { type: rec.mimeType || mime || "audio/webm" });
      chunksRef.current = [];
      if (!blob.size) {
        sending.over = true;
        showLive(null);
        setPhase("idle");
        return;
      }
      setPhase("transcribing");
      try {
        await transcribe(sending, blob, rec.mimeType || mime);
      } catch (err) {
        if (mounted.current && onError) onError((err && err.message) || "Voice transcription failed");
      } finally {
        sending.over = true;
        showLive(null);
        if (mounted.current) setPhase("idle");
      }
    };
    const startedAt = Date.now();
    setElapsed(0);
    setPhase("recording");
    timerRef.current = setInterval(() => {
      if (mounted.current) setElapsed(Math.floor((Date.now() - startedAt) / 1000));
    }, 250);
    rec.start(500);
  };

  const stopRecording = () => {
    clearInterval(timerRef.current);
    if (recorderRef.current && recorderRef.current.state !== "inactive") {
      recorderRef.current.stop();
    } else {
      stopTracks();
      setPhase("idle");
    }
  };

  const available = mediaOk && Boolean(status && status.available);
  let title = "Voice input";
  if (!mediaOk) title = "Voice input unavailable (MediaRecorder not supported)";
  else if (!status) title = "Checking local Whisper availability...";
  else if (!status.available) title = "Voice input unavailable: " + (status.reason || "Whisper not configured");
  else if (phase === "recording") title = "Stop recording";
  else if (phase === "transcribing") title = "Transcribing...";
  else title = `Voice input (Whisper: ${status.model_name || "local"})`;

  const btnDisabled = phase === "transcribing" || (phase === "idle" && (!available || disabled));
  const cls = "voice-btn" + (phase === "recording" ? " recording" : phase === "transcribing" ? " busy" : "");

  return html`<button type="button" class=${cls} aria-label=${phase === "recording" ? "Stop recording" : phase === "transcribing" ? "Transcribing" : "Voice input"}
    title=${title} disabled=${btnDisabled}
    onClick=${() => { if (phase === "recording") stopRecording(); else if (phase === "idle") startRecording(); }}>
    ${phase === "recording"
      ? html`<${StopRecIcon} /><span class="voice-timer">${fmtTimer(elapsed)}</span>`
      : phase === "transcribing"
      ? html`<${BusyIcon} />`
      : html`<${MicIcon} />`}
  </button>`;
}
