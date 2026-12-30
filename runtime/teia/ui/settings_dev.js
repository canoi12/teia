// Developer tab of Settings: build this checkout, install it, and restart the daemon with the new code.
// The job runs in the daemon, so this pane only watches it and never thinks the page updated by itself.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";

const POLL_MS = 1000;
const STEPS = { configure: "Configuring", build: "Building", check: "Checking the new code", install: "Installing", reload: "Restarting the daemon" };
const stepText = s => STEPS[s] || s || "Working";

export function DevPane({ title }) {
  const [dev, setDev] = useState(null);
  const [repo, setRepo] = useState("");
  const [prefix, setPrefix] = useState("");
  const [err, setErr] = useState("");
  const [saved, setSaved] = useState(false);
  const [restarting, setRestarting] = useState(false);
  const [restarted, setRestarted] = useState(false);
  const stepRef = useRef(null);
  const prevRef = useRef(null);
  const sawDrop = useRef(false);
  const seeded = useRef(false);
  const savedTimer = useRef();

  // One poller, mounted with the pane. A disconnect while the daemon execs is "Restarting daemon...",
  // and an answer with no job at all after a reload means it came back with the new one.
  useEffect(() => {
    let stopped = false, timer;
    const tick = async () => {
      try {
        const r = await api("/api/dev");
        if (stopped) return;
        const prev = prevRef.current;
        if (sawDrop.current || (prev && prev.step === "reload" && r.state === "idle")) {
          sawDrop.current = false;
          setRestarting(false);
          setRestarted(true);
        }
        prevRef.current = r;
        stepRef.current = r.step;
        setDev(r);
        setErr("");
      } catch (e) {
        if (stopped) return;
        if (stepRef.current === "reload") { sawDrop.current = true; setRestarting(true); }
        else setErr(e.message);
      }
      if (!stopped) timer = setTimeout(tick, POLL_MS);
    };
    timer = setTimeout(tick, 0);
    return () => { stopped = true; clearTimeout(timer); clearTimeout(savedTimer.current); };
  }, []);

  // The saved repository and prefix seed the fields, once, so typing is not overwritten by a poll.
  useEffect(() => {
    const info = dev && dev.info;
    if (!seeded.current && info) {
      seeded.current = true;
      setRepo(info.repo || "");
      setPrefix(info.prefix || "");
    }
  }, [dev]);

  const busy = Boolean(dev && dev.state === "running");
  const info = (dev && dev.info) || {};
  const reload = (dev && dev.reload) || null;

  const save = async () => {
    setErr("");
    try {
      await api("/api/dev/settings", { repo: repo.trim(), prefix: prefix.trim() });
      setSaved(true);
      clearTimeout(savedTimer.current);
      savedTimer.current = setTimeout(() => setSaved(false), 2500);
    } catch (e) { setErr(e.message); }
  };

  const build = async () => {
    setErr("");
    setRestarted(false);
    try {
      await api("/api/dev/settings", { repo: repo.trim(), prefix: prefix.trim() });
      await api("/api/dev/install", { repo: repo.trim(), prefix: prefix.trim() });
    } catch (e) { setErr(e.message); }
  };

  const restartNow = async () => {
    setErr("");
    try { await api("/api/reload", { now: true }); } catch (e) { setErr(e.message); }
  };

  const cancel = async () => {
    setErr("");
    try { await api("/api/dev/cancel", {}); } catch (e) { setErr(e.message); }
  };

  if (!dev) {
    return html`<div class="settings-section">
      <div class="settings-section-head"><h3>${title}</h3></div>
      <div class="settings-empty">Loading the developer tools...</div>
      ${err && html`<div class="settings-err">${err}</div>`}
    </div>`;
  }

  return html`<div class="settings-section">
    <div class="settings-section-head">
      <h3>${title}</h3>
      <span class=${"settings-status " + (busy ? "loading" : restarted ? "ok" : "")}>
        <span class="settings-status-dot" aria-hidden="true" />
        <span>${restarting ? "Restarting daemon..." : restarted ? "Daemon restarted" : busy ? stepText(dev.step) : "Idle"}</span>
      </span>
    </div>
    <small class="settings-hint">Builds a teia checkout with cmake and installs the binary into your prefix.
      Only the daemon can also restart itself with the new code; a plain <code>teia ui</code> can only build and install.</small>

    ${restarted && html`<div class="settings-list"><div class="settings-item">
      <div class="settings-item-head"><b>The daemon is running the new code.</b></div>
      <div class="settings-item-desc">This page was loaded before it started again. The tab does not reload itself.</div>
      <button type="button" class="explorer-btn primary" onClick=${() => location.reload()}>Reload page</button>
    </div></div>`}

    ${err && html`<div class="settings-err">${err}</div>`}

    <label class="settings-field">
      <span>Repository</span>
      <input type="text" value=${repo} placeholder="a teia checkout with CMakeLists.txt" disabled=${busy}
        onInput=${e => setRepo(e.currentTarget.value)} />
      <small class="settings-hint">The directory built with <code>cmake -S ... -B .../build</code>.</small>
    </label>

    <label class="settings-field">
      <span>Install prefix</span>
      <input type="text" value=${prefix} placeholder=${info.prefix || "~/.local"} disabled=${busy}
        onInput=${e => setPrefix(e.currentTarget.value)} />
      <small class="settings-hint">Where <code>cmake --install</code> puts <code>bin/teia</code>.</small>
    </label>

    <div class="settings-actions">
      <button type="button" class="explorer-btn" disabled=${busy} onClick=${save}>Save</button>
      ${saved && html`<span class="settings-saved" role="status">Saved</span>`}
      <button type="button" class="explorer-btn primary" disabled=${busy} onClick=${build}>
        ${info.can_reload ? "Build & restart" : "Build & install"}
      </button>
    </div>

    ${busy && html`<div class="settings-list"><div class="settings-item">
      ${dev.repo && html`<div class="settings-meta">${"repo " + dev.repo}</div>`}
      ${dev.prefix && html`<div class="settings-meta">${"prefix " + dev.prefix}</div>`}
      <div class="settings-item-head"><b>${stepText(dev.step)}</b></div>
      ${dev.error && html`<div class="settings-err">${dev.error}</div>`}
      ${dev.step === "reload" && html`<div>
        <div class="settings-item-desc">Waiting for whoever is working:</div>
        ${reload && Array.isArray(reload.working) && reload.working.length > 0
          ? html`<div class="settings-list">${reload.working.map((w, i) => html`<div key=${i} class="settings-meta">${w}</div>`)}</div>`
          : html`<div class="settings-meta">Nobody; the daemon should restart now.</div>`}}
        <div class="settings-actions">
          <button type="button" class="explorer-btn" onClick=${restartNow}>Restart now (stop active work)</button>
          <button type="button" class="explorer-btn" onClick=${cancel}>Cancel</button>
        </div>
      </div>`}
      ${dev.step !== "reload" && html`<div class="settings-actions">
        <button type="button" class="explorer-btn" onClick=${cancel}>Cancel</button>
      </div>`}
      <pre class="explorer-code">${dev.log || ""}</pre>
    </div></div>`}

    ${!busy && dev.note && html`<div class="settings-meta">${dev.note}</div>`}
    ${!busy && dev.state === "failed" && html`<div class="settings-err">${dev.error || "the build failed"}</div>`}
  </div>`;
}
