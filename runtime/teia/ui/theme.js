// The active theme on the page: its icons, its colors for the canvases, its parts (parts.js), and the
// switch between themes.
// The colors reach the style sheets through theme.css, which the server writes (web/ui_files.lua).
import { html, useState, useEffect } from "./vendor/preact.js";
import { api } from "./api.js";
import { loadParts, onParts } from "./parts.js";

export const SAFE = new URL(import.meta.url).pathname.startsWith("/safe/");
let theme = { scene: "teia", active: "teia", scenes: [], icons: {}, parts: {}, bot: null };
const listeners = new Set(), parsed = new Map(), tints = new Map();

export async function loadTheme() {
  try {
    theme = await api("/api/theme" + (SAFE ? "?safe=1" : ""));
  } catch (e) {
    console.error("teia: the theme was not loaded:", e);
  }
  await loadParts(theme.parts, theme.shipped);
  parsed.clear();
  tints.clear();
  document.querySelector("meta[name=theme-color]")?.setAttribute("content", tint("bg")); // the title bar of the installed app
  for (const fn of listeners) fn();
}

export const currentTheme = () => theme;

export function useTheme() {
  const [, tick] = useState(0);
  useEffect(() => {
    const fn = () => tick(n => n + 1);
    listeners.add(fn);
    const off = onParts(fn);
    return () => { listeners.delete(fn); off(); };
  }, []);
  return theme;
}

// The theme last used in a scene, when this browser remembers one that is still there.
const memoryKey = scene => "teia.theme." + scene;
export function themeOf(scene) {
  let last = null;
  try { last = localStorage.getItem(memoryKey(scene.id)); } catch {}
  return scene.themes.some(t => t.id === last) ? last : scene.id;
}

// Saves the choice and shows it without reloading the page.
export async function setTheme(id) {
  await api("/api/settings", { appearance: { theme: id } });
  if (SAFE) return;
  const old = document.getElementById("theme"), link = document.createElement("link");
  link.rel = "stylesheet";
  link.href = "theme.css?" + Date.now();
  await new Promise(done => { link.onload = link.onerror = done; old.after(link); });
  old.remove();
  link.id = "theme";
  await loadTheme();
  try { localStorage.setItem(memoryKey(theme.scene), id); } catch {}
}

// Icons are SVG files of a theme, maybe downloaded: only shapes pass, as elements and never as markup.
const SHAPES = new Set(["g", "path", "circle", "ellipse", "rect", "line", "polyline", "polygon"]);
const LOOKS = /^(d|points|[cxyr]|[cr][xy]|[xy][12]|width|height|transform|opacity|(fill|stroke|clip)(-[a-z]+)*)$/;

function shape(el) {
  const attrs = {};
  for (const a of el.attributes) if (LOOKS.test(a.name)) attrs[a.name] = a.value;
  const children = [...el.children].filter(c => SHAPES.has(c.localName)).map(shape);
  return html`<${el.localName} ...${attrs}>${children}<//>`;
}

function parse(name) {
  const source = theme.icons[name];
  const root = source && new DOMParser().parseFromString(source, "image/svg+xml").documentElement;
  if (!root || root.localName !== "svg") return null;
  const attrs = {};
  for (const a of root.attributes) if (/^(fill|stroke)/.test(a.name)) attrs[a.name] = a.value;
  const size = n => parseFloat(root.getAttribute(n)) || 16;
  return { viewBox: root.getAttribute("viewBox") || `0 0 ${size("width")} ${size("height")}`, attrs,
    children: [...root.children].filter(c => SHAPES.has(c.localName)) };
}

export const hasIcon = name => !!theme.icons[name];

export function Svg({ name, size = 16, style }) {
  if (!parsed.has(name)) parsed.set(name, parse(name));
  const icon = parsed.get(name);
  return html`<svg width=${size} height=${size} viewBox=${icon ? icon.viewBox : "0 0 16 16"} ...${icon ? icon.attrs : {}}
    style=${style} aria-hidden="true">${icon && icon.children.map(shape)}</svg>`;
}

// A color of shades.css for a canvas, which does not know CSS variables.
let probe = null;
export function tint(name, alpha = 1) {
  let rgb = tints.get(name);
  if (!rgb) {
    probe = probe || document.createElement("canvas").getContext("2d", { willReadFrequently: true });
    const el = document.body.appendChild(document.createElement("i"));
    el.style.color = `var(--${name})`;
    probe.fillStyle = getComputedStyle(el).color;
    el.remove();
    probe.fillRect(0, 0, 1, 1);
    rgb = [...probe.getImageData(0, 0, 1, 1).data].slice(0, 3).join(", ");
    tints.set(name, rgb);
  }
  return `rgba(${rgb}, ${+alpha.toFixed(3)})`;
}

export const isLight = () => getComputedStyle(document.documentElement).colorScheme === "light";
