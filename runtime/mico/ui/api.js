// Access to the mico server that served this page.

// The fragment, which the browser never sends to a server, brings the token (mico ui) or a code
// that gets it once (mico open), and the project to show.
const start = new URLSearchParams(location.hash.slice(1).replace(/^(?=[0-9a-f]+(&|$))/, "token="));
history.replaceState(null, "", location.pathname);
if (start.get("token")) sessionStorage.setItem("token", start.get("token"));
if (start.get("code")) {
  const res = await fetch("/api/token", { method: "POST", headers: { "x-mico-code": start.get("code") } }).catch(() => null);
  if (res && res.ok) sessionStorage.setItem("token", (await res.json()).token);
}
if (start.get("project")) {
  sessionStorage.setItem("project", start.get("project"));
  sessionStorage.removeItem("chat");
}
addEventListener("hashchange", () => location.reload());

// With a body, POSTs it. Refusals become errors with the server's explanation.
export async function api(path, body) {
  const headers = { "x-mico-token": sessionStorage.getItem("token") || "" };
  if (body) headers["content-type"] = "application/json";
  let res;
  try {
    res = await fetch(path, body ? { method: "POST", headers, body: JSON.stringify(body) } : { headers });
  } catch {
    throw new Error("disconnected: is mico ui still running?");
  }
  if (res.status === 403) throw new Error("access denied: use mico open, or the address printed by mico ui");
  if (res.status === 413) throw new Error("the message is too long");
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || "mico ui answered " + res.status);
  return data;
}
