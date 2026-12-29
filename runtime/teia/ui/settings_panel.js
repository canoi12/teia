// Settings side panel: the list of tabs and what they share. Each tab is a component, in settings_*.js.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg, loadTheme } from "./theme.js";
import { REMOTE, api } from "./api.js";
import { CopyPath } from "./canvas.js";
import { InstallPane } from "./installed.js";
import { NotificationsPane } from "./notify.js";
import { PhoneIcon, PhonePane } from "./phone.js";
import { AgentIcon } from "./picker.js";
import { PluginsPane } from "./settings_plugins.js";
import { AgentsPane, AranhaPane } from "./settings_agents.js";
import { AppearancePane } from "./settings_appearance.js";
import { PermissionsPane, WorkersPane } from "./settings_permissions.js";
import { ProvidersPane } from "./settings_providers.js";
import { VoicePane } from "./settings_voice.js";

export const SettingsIcon = () => html`<${Svg} name="settings" size=${16} />`;

const RefreshIcon = () => html`<${Svg} name="refresh" size=${14} />`;

const ShieldIcon = () => html`<${Svg} name="permissions" size=${16} />`;

const MicIcon = () => html`<${Svg} name="mic" size=${16} />`;

const AppearanceIcon = () => html`<${Svg} name="appearance" size=${16} />`;

const ProvidersIcon = () => html`<${Svg} name="provider" size=${16} />`;

const AgentsIcon = () => html`<${Svg} name="agents" size=${16} />`;

const McpIcon = () => html`<${Svg} name="mcp" size=${16} />`;

const AranhaTabIcon = () => html`<${AgentIcon} agent="aranha" size=${16} />`;

const InstallIcon = () => html`<${Svg} name="app" size=${16} />`;

const PluginsIcon = () => html`<${Svg} name="widget" size=${16} />`;

const BellIcon = () => html`<${Svg} name="bell" size=${16} />`;

const WorkersIcon = () => html`<${Svg} name="agent" size=${16} />`;

function McpPane({ title, data }) {
  const mcp = (data && data.mcp) || {}, mcpGroups = mcp.groups || [], mcpDefaultGroups = mcp.default_groups || [];
  const mcpCmd = `${mcp.command || "teia"} mcp${mcpDefaultGroups.length ? " --groups " + mcpDefaultGroups.join(",") : ""}`;
  return html`<div class="settings-section settings-section-list">
    <div class="settings-section-head">
      <h3>${title}</h3>
      <span class="settings-pill orchestrate">${mcp.transport || "stdio"}</span>
    </div>

    <${CopyPath} path=${mcpCmd} />
      <code title=${mcpCmd}>${mcpCmd}</code>
      <button type="button" class="settings-copy-btn" onClick=${copyMcpCommand}>${copied ? "Copied" : "Copy"}</button>
    </div>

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
  </div>`;
}

const TABS = [
  { id: "permissions", title: "Permissions", Icon: ShieldIcon, Pane: PermissionsPane },
  { id: "workers", title: "Workers", Icon: WorkersIcon, Pane: WorkersPane },
  { id: "notifications", title: "Notifications", Icon: BellIcon, Pane: NotificationsPane },
  { id: "appearance", title: "Appearance", Icon: AppearanceIcon, Pane: AppearancePane },
  { id: "voice", name: "Voice", title: "Voice (Speech-to-Text)", Icon: MicIcon, Pane: VoicePane },
  { id: "providers", title: "Providers", Icon: ProvidersIcon, Pane: ProvidersPane },
  { id: "agents", title: "Agents", Icon: AgentsIcon, Pane: AgentsPane },
  { id: "aranha", name: "Aranha", title: "Aranha (Native Tools)", Icon: AranhaTabIcon, Pane: AranhaPane },
  { id: "mcp", title: "MCP Server", Icon: McpIcon, Pane: McpPane },
  { id: "plugins", title: "Plugins", Icon: PluginsIcon, Pane: PluginsPane },
  ...(REMOTE ? [] : [{ id: "phone", title: "Phone access", Icon: () => html`<${PhoneIcon} size=${16} />`, Pane: PhonePane }]),
  { id: "install", name: "Install", title: "Install as an App", Icon: InstallIcon, Pane: InstallPane },
];

export function SettingsPanel({ onClose, onSaved }) {
  const [tab, setTab] = useState("permissions");
  const [data, setData] = useState(null);
  const [loading, setLoading] = useState(true);
  const [err, setErr] = useState("");
  const [drafts, setDrafts] = useState({}); // by tab, what was edited there and not saved
  const reqSeq = useRef(0);

  const load = async () => {
    const seq = ++reqSeq.current;
    setLoading(true);
    setErr("");
    try {
      const res = await api("/api/settings");
      if (reqSeq.current !== seq) return;
      setData(res);
      setDrafts({});
    } catch (e) {
      if (reqSeq.current === seq) setErr(e.message || "Failed to load settings");
    } finally {
      if (reqSeq.current === seq) setLoading(false);
    }
  };
  useEffect(() => { load(); }, []);

  // A pane may save something that is not the settings (a plugin approval): then no new data arrives,
  // so refresh the settings for the other panes.
  const store = res => { if (res !== undefined) setData(res); else load(); if (onSaved) onSaved(); };
  const { Pane, title } = TABS.find(t => t.id === tab) || TABS[0];

  return html`<aside class="wide settings-panel">
    <h2>
      <span>Settings</span>
      <span class="explorer-head-actions">
        <button type="button" class="icon" title="Refresh" aria-label="Refresh" disabled=${loading} onClick=${() => { load(); if (tab === "appearance") loadTheme(); }}><${RefreshIcon} /></button>
        <button type="button" class="icon" aria-label="Close" onClick=${onClose}>×</button>
      </span>
    </h2>

    ${err && html`<div class="settings-err">${err}</div>`}

    <div class="settings-body">
    <div class="settings-nav" role="tablist" aria-orientation="vertical" aria-label="Settings categories">
      ${TABS.map(t => html`<button key=${t.id} type="button" role="tab"
        aria-selected=${tab === t.id}
        aria-label=${t.title}
        title=${t.title}
        class=${tab === t.id ? "settings-tab active" : "settings-tab"}
        onClick=${() => { setTab(t.id); setErr(""); }}>
        <${t.Icon} />
        <span>${t.name || t.title}</span>
      </button>`)}
    </div>

    <div key=${tab} class="settings-pane" role="tabpanel" aria-label=${title}>
      <${Pane} title=${title} data=${data} draft=${drafts[tab]} onDraft=${draft => setDrafts(all => ({ ...all, [tab]: draft }))}
        onError=${setErr} onSaved=${store} />
    </div>
    </div>
  </aside>`;
}
