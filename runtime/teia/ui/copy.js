// Copying text, and the button that says it did.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { Svg } from "./theme.js";

// True when the text got to the clipboard.
export async function copyText(text) {
  try { await navigator.clipboard.writeText(String(text)); return true; } catch { return false; }
}

// With an icon, or with the word when there is no label to say what it copies.
export function CopyButton({ text, label, cls }) {
  const [state, setState] = useState(""), timer = useRef();
  useEffect(() => () => clearTimeout(timer.current), []);
  const copy = async () => {
    setState(await copyText(text) ? "Copied" : "Not copied");
    clearTimeout(timer.current);
    timer.current = setTimeout(() => setState(""), 1800);
  };
  return html`<button type="button" class=${cls + (state ? " told" : "")} title=${label} aria-label=${state || label} onClick=${copy}>
    ${label && html`<${Svg} name=${state === "Copied" ? "check" : "copy"} size=${14} />`}${state || !label && "Copy"}
  </button>`;
}
