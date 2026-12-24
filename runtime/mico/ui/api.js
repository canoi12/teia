// Access to the mico server that served this page.

// The token arrives in the fragment, which the browser never sends to a server.
if (location.hash.length > 1) sessionStorage.setItem("token", location.hash.slice(1));
history.replaceState(null, "", location.pathname);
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
  if (res.status === 403) throw new Error("access denied: open the address printed by mico ui");
  if (res.status === 413) throw new Error("the message is too long");
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || "mico ui answered " + res.status);
  return data;
}
