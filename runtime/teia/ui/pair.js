// The first screen of a phone: the code that `teia phone` shows gets the key of this phone.
import { html, render, useState } from "./vendor/preact.js";
import { REMOTE, enterPhone, hasToken } from "./api.js";

const deviceName = () => (navigator.userAgent.match(/iPhone|iPad|Android/) || ["Browser"])[0];

function Pair({ done }) {
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const submit = async e => {
    e.preventDefault();
    setBusy(true); setError("");
    const status = await enterPhone(code.replace(/\D/g, ""), deviceName());
    if (status === 200) return done();
    setBusy(false);
    setError(status === 403 ? "That code is wrong or no longer works. After a few wrong ones, teia phone has to show another."
      : "The computer is not answering.");
  };
  return html`<form class="pair" onSubmit=${submit}>
    <h1>Connect this phone</h1>
    <label for="pair-code">On the computer, run <code>teia phone</code> and type the code it shows.</label>
    <input id="pair-code" inputmode="numeric" autocomplete="one-time-code" placeholder="0000 0000" value=${code}
      onInput=${e => setCode(e.currentTarget.value)} />
    ${error && html`<span class="problem">${error}</span>`}
    <button type="submit" class="explorer-btn primary" disabled=${busy || code.replace(/\D/g, "").length !== 8}>Connect</button>
  </form>`;
}

export async function pair() {
  if (!REMOTE || hasToken()) return;
  await new Promise(done => render(html`<${Pair} done=${done} />`, document.body));
  render(null, document.body);
}
