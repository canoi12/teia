// MCP tab of Settings: client MCP servers (stdio and Streamable HTTP) and teia's own MCP server.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { REMOTE, api } from "./api.js";
import { CopyPath } from "./canvas.js";
import { forgetToolCosts } from "./chat.js";

const STATUS_PILLS = {
  connected: "settings-pill ok",
  error: "settings-pill muted",
  disabled: "settings-pill muted",
  idle: "settings-pill muted",
};

const EMPTY_FORM = { id: "", transport: "stdio", command: "", argsText: "", url: "", enabled: true };

export function McpPane({ title, data, onError, onSaved }) {
  const [servers, setServers] = useState(null);
  const [discovered, setDiscovered] = useState(null);
  const [busy, setBusy] = useState("");
  const [formOpen, setFormOpen] = useState(false);
  const [editingId, setEditingId] = useState("");
  const [form, setForm] = useState(EMPTY_FORM);
  const [confirmRemove, setConfirmRemove] = useState("");
  const seq = useRef(0);

  const reportError = (msg) => { if (onError) onError(msg); };

  const load = async () => {
    const mine = ++seq.current;
    const discoveredReq = api("/api/mcp/discovered").catch(() => []);
    try {
      const [r, d] = await Promise.all([api("/api/mcp/servers"), discoveredReq]);
      if (seq.current === mine) {
        setServers(Array.isArray(r.servers) ? r.servers : []);
        const list = Array.isArray(d) ? d : Array.isArray(d?.servers) ? d.servers : Array.isArray(d?.discovered) ? d.discovered : [];
        setDiscovered(list);
      }
    } catch (e) {
      if (seq.current === mine) {
        setServers([]);
        const d = await discoveredReq;
        const list = Array.isArray(d) ? d : Array.isArray(d?.servers) ? d.servers : Array.isArray(d?.discovered) ? d.discovered : [];
        setDiscovered(list);
        reportError(e.message || "Failed to load MCP servers");
      }
    }
  };

  useEffect(() => { load(); }, [data]);

  const openAdd = () => {
    if (formOpen && !editingId) { setFormOpen(false); return; }
    setEditingId("");
    setForm(EMPTY_FORM);
    setConfirmRemove("");
    setFormOpen(true);
    reportError("");
  };

  const openEdit = (s) => {
    setEditingId(s.id);
    setForm({
      id: s.id || "",
      transport: s.transport === "http" ? "http" : "stdio",
      command: s.command || "",
      argsText: Array.isArray(s.args) ? s.args.join("\n") : "",
      url: s.url || "",
      enabled: s.enabled !== false,
    });
    setConfirmRemove("");
    setFormOpen(true);
    reportError("");
  };

  const cancelForm = () => {
    setFormOpen(false);
    setEditingId("");
    setForm(EMPTY_FORM);
  };

  const saveServer = async (e) => {
    e.preventDefault();
    const id = (editingId || form.id).trim();
    const transport = form.transport === "http" ? "http" : "stdio";
    if (!/^[a-z0-9_-]+$/.test(id)) {
      reportError("Server id must use lowercase letters, digits, '-' or '_'.");
      return;
    }
    let payload;
    if (transport === "http") {
      const url = form.url.trim();
      if (!url) {
        reportError("URL is required.");
        return;
      }
      payload = { id, transport: "http", url, enabled: form.enabled };
    } else {
      const command = form.command.trim();
      if (!command) {
        reportError("Command is required.");
        return;
      }
      const args = form.argsText.split(/\r?\n/).map(line => line.trim()).filter(Boolean);
      payload = { id, transport: "stdio", command, args, enabled: form.enabled };
    }
    setBusy(id);
    reportError("");
    try {
      await api("/api/mcp/servers", payload);
      forgetToolCosts();
      if (onSaved) onSaved();
      cancelForm();
      await load();
    } catch (err) {
      reportError(err.message || "Failed to save MCP server");
    } finally {
      setBusy("");
    }
  };

  const importDiscovered = async (d) => {
    const id = d.id;
    const transport = d.transport === "http" ? "http" : "stdio";
    setBusy(id);
    reportError("");
    try {
      await api("/api/mcp/servers", {
        id,
        transport,
        ...(transport === "http" ? { url: d.url } : { command: d.command, args: d.args || [] }),
        enabled: true,
      });
      forgetToolCosts();
      if (onSaved) onSaved();
      await load();
    } catch (err) {
      reportError(err.message || "Failed to import MCP server");
    } finally {
      setBusy("");
    }
  };

  const act = async (id, action, body) => {
    setBusy(id);
    setConfirmRemove("");
    reportError("");
    try {
      await api(`/api/mcp/servers/${encodeURIComponent(id)}/${action}`, body || {});
      forgetToolCosts();
      if (onSaved) onSaved();
      await load();
    } catch (err) {
      reportError(err.message || `Failed to ${action} MCP server`);
    } finally {
      setBusy("");
    }
  };

  const mcp = (data && data.mcp) || {};
  const mcpGroups = mcp.groups || [];
  const mcpDefaultGroups = mcp.default_groups || [];
  const mcpCmd = `${mcp.command || "teia"} mcp${mcpDefaultGroups.length ? " --groups " + mcpDefaultGroups.join(",") : ""}`;

  return html`<div class="settings-form">
    <div class="settings-section">
      <div class="settings-section-head">
        <h3>MCP Servers</h3>
        ${!REMOTE && html`<button type="button" class="explorer-btn" disabled=${!!busy} onClick=${openAdd}>
          ${formOpen && !editingId ? "Close" : "+ Add server"}
        </button>`}
      </div>

      ${formOpen && !REMOTE && html`<form class="settings-section" onSubmit=${saveServer}>
        <label class="settings-field">
          <span>Server ID</span>
          <input type="text" value=${form.id} disabled=${!!editingId || !!busy} placeholder="filesystem"
            onInput=${e => setForm({ ...form, id: e.currentTarget.value })} />
          <small class="settings-hint">Lowercase letters, digits, <code>-</code> or <code>_</code>. Registers tool group <code>${"mcp_" + (form.id.trim() || "<id>")}</code>.</small>
        </label>
        <label class="settings-field">
          <span>Transport</span>
          <select value=${form.transport} disabled=${!!busy}
            onChange=${e => setForm({ ...form, transport: e.currentTarget.value })}>
            <option value="stdio">stdio</option>
            <option value="http">http</option>
          </select>
        </label>
        ${form.transport === "http"
          ? html`<label class="settings-field">
            <span>URL</span>
            <input type="text" value=${form.url} disabled=${!!busy} placeholder="https://example.com/mcp"
              onInput=${e => setForm({ ...form, url: e.currentTarget.value })} />
          </label>`
          : html`<label class="settings-field">
            <span>Command</span>
            <input type="text" value=${form.command} disabled=${!!busy} placeholder="npx"
              onInput=${e => setForm({ ...form, command: e.currentTarget.value })} />
          </label>
          <label class="settings-field">
            <span>Args (one per line)</span>
            <textarea rows="3" value=${form.argsText} disabled=${!!busy}
              placeholder=${"-y\n@modelcontextprotocol/server-filesystem\n/path"}
              onInput=${e => setForm({ ...form, argsText: e.currentTarget.value })}></textarea>
          </label>`}
        <div class="settings-actions">
          <button type="submit" class="explorer-btn primary" disabled=${!!busy}>
            ${busy ? "Saving..." : "Save"}
          </button>
          <button type="button" class="explorer-btn" disabled=${!!busy} onClick=${cancelForm}>Cancel</button>
        </div>
      </form>`}

      ${servers === null
        ? html`<div class="settings-empty">Loading MCP servers...</div>`
        : servers.length === 0
        ? html`<div class="settings-empty">No client MCP servers configured.</div>`
        : html`<div class="settings-list">
          ${servers.map(s => {
            const tools = Array.isArray(s.tools) ? s.tools : [];
            const status = s.status || (s.enabled === false ? "disabled" : "idle");
            const endpoint = s.transport === "http"
              ? (s.url || "")
              : [s.command, ...(Array.isArray(s.args) ? s.args : [])].filter(Boolean).join(" ");
            return html`<div key=${s.id} class="settings-item">
              <div class="settings-item-head">
                <b>${s.id}</b>
                <span class="settings-pill orchestrate">${s.transport || "stdio"}</span>
                <span class=${STATUS_PILLS[status] || "settings-pill muted"}>${status}</span>
                <span class="settings-count settings-item-count">${tools.length} ${tools.length === 1 ? "tool" : "tools"}</span>
              </div>
              ${endpoint && html`<div class="settings-item-url"><code title=${endpoint}>${endpoint}</code></div>`}
              ${s.error && html`<div class="settings-err">${s.error}</div>`}
              ${tools.length > 0 && html`<div class="settings-tool-chips">
                ${tools.map(t => html`<code key=${t.name} class="settings-tool-chip" title=${t.description || t.name}>${t.name}</code>`)}
              </div>`}
              ${!REMOTE && html`<div class="settings-actions">
                <button type="button" class="explorer-btn" disabled=${!!busy || s.enabled === false}
                  onClick=${() => act(s.id, "probe")}>
                  ${status === "connected" ? "Refresh tools" : "Probe"}
                </button>
                <button type="button" class="explorer-btn" disabled=${!!busy}
                  onClick=${() => act(s.id, "toggle", { enabled: s.enabled === false })}>
                  ${s.enabled === false ? "Enable" : "Disable"}
                </button>
                <button type="button" class="explorer-btn" disabled=${!!busy} onClick=${() => openEdit(s)}>
                  Edit
                </button>
                <button type="button" class="explorer-btn" disabled=${!!busy}
                  onClick=${() => {
                    if (confirmRemove === s.id) act(s.id, "remove");
                    else setConfirmRemove(s.id);
                  }}>
                  ${confirmRemove === s.id ? "Confirm remove" : "Remove"}
                </button>
              </div>`}
            </div>`;
          })}
        </div>`}
    </div>

    <div class="settings-section">
      <div class="settings-section-head">
        <h3>Discovered in other agents</h3>
      </div>

      ${discovered === null
        ? html`<div class="settings-empty">Scanning other agent configs...</div>`
        : discovered.length === 0
        ? html`<div class="settings-empty">No MCP servers found in Claude, Gemini, OpenCode, or Codex configs.</div>`
        : html`<div class="settings-list">
          ${discovered.map(d => {
            const preview = d.transport === "http"
              ? (d.url || "")
              : [d.command, ...(Array.isArray(d.args) ? d.args : [])].filter(Boolean).join(" ");
            const inTeia = Array.isArray(servers) && servers.some(s => s.id === d.id);
            return html`<div key=${`${d.source || ""}:${d.id}`} class="settings-item">
              <div class="settings-item-head">
                <b>${d.name || d.id}</b>
                ${d.source && html`<span class="settings-pill muted">${d.source}</span>`}
                <span class="settings-pill orchestrate">${d.transport || "stdio"}</span>
              </div>
              ${preview && html`<div class="settings-item-url"><code title=${preview}>${preview}</code></div>`}
              ${d.has_env && html`<div class="settings-meta">Original config had env/headers (not imported for security; set env vars in your shell).</div>`}
              ${!REMOTE && html`<div class="settings-actions">
                ${inTeia
                  ? html`<span class="settings-pill ok">in teia</span>`
                  : html`<button type="button" class="explorer-btn" disabled=${!!busy} onClick=${() => importDiscovered(d)}>
                    ${busy === d.id ? "Importing..." : "Import to teia"}
                  </button>`}
              </div>`}
            </div>`;
          })}
        </div>`}
    </div>

    <div class="settings-section">
      <div class="settings-section-head">
        <h3>${title === "MCP" ? "teia MCP Server" : title}</h3>
        <span class="settings-pill orchestrate">${mcp.transport || "stdio"}</span>
      </div>

      <${CopyPath} path=${mcpCmd} />

      ${mcpDefaultGroups.length > 0 && html`<div class="settings-mcp-defaults">
        <span class="settings-mcp-label">Default groups:</span>
        ${mcpDefaultGroups.map(g => html`<span key=${g} class="settings-pill ok">${g}</span>`)}
      </div>`}

      ${!data
        ? html`<div class="settings-empty">Loading MCP configuration...</div>`
        : mcpGroups.length === 0
        ? html`<div class="settings-empty">No MCP tool groups registered.</div>`
        : html`<div class="settings-list">
          ${mcpGroups.map(g => {
            const gtools = Array.isArray(g.tools) ? g.tools : [];
            return html`<div key=${g.name} class="settings-item">
              <div class="settings-item-head">
                <b>${g.name}</b>
                <span class=${g.enabled ? "settings-pill ok" : "settings-pill muted"}>
                  ${g.enabled ? "enabled" : "optional"}
                </span>
                <span class="settings-count settings-item-count">${gtools.length} ${gtools.length === 1 ? "tool" : "tools"}</span>
              </div>
              ${gtools.length > 0
                ? html`<div class="settings-tool-chips">
                  ${gtools.map(tn => html`<code key=${tn} class="settings-tool-chip">${tn}</code>`)}
                </div>`
                : html`<div class="settings-item-desc single">No custom user tools loaded.</div>`}
            </div>`;
          })}
        </div>`}
    </div>
  </div>`;
}
