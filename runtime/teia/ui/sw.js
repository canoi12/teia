// The service worker of the installed app. It keeps nothing: every request goes to teia, so the page is
// always the one of the running version. It answers when a window opens and teia is not there, and takes the
// click on a notification to the page (notify.js).
const REMOTE = location.protocol === "https:"; // a phone
const STOPPED = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>teia</title>
<style>
  :root { color-scheme:light dark; font:15px/1.5 system-ui, sans-serif; }
  body { margin:0; min-height:100vh; display:grid; place-content:center; padding:24px; box-sizing:border-box; }
  main { max-width:26em; }
  h1 { font-size:20px; margin:0 0 8px; }
  code { font-family:ui-monospace, monospace; }
</style>
</head>
<body><main>
${REMOTE ? `<h1>The computer is not answering</h1>
<p>Check that it is on, that teia runs there, and that both are on the same network or have Tailscale connected. This window opens on its own.</p>`
  : `<h1>teia is not running</h1>
<p>Start it in a terminal, and this window opens on its own:</p>
<p><code>systemctl --user start teia</code></p>
<p>Without the service, use <code>teia ui</code>. To install the service, <code>teia daemon install</code>.</p>`}
</main>
<script>
  setInterval(() => fetch("/", { cache: "no-store" }).then(r => { if (r.ok) location.reload(); }, () => {}), 2000);
</script>
</body>
</html>`;
const CSP = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'";

addEventListener("install", () => skipWaiting());
const stopped = () => new Response(STOPPED, {
  status: 503, headers: { "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": CSP },
});
addEventListener("fetch", e => {
  if (e.request.mode !== "navigate" || e.request.destination !== "document") return;
  // 502 is Tailscale speaking for a teia that is not there.
  e.respondWith(fetch(e.request).then(r => r.status === 502 ? stopped() : r, stopped));
});
addEventListener("notificationclick", e => {
  e.notification.close();
  e.waitUntil(clients.matchAll({ type: "window", includeUncontrolled: true }).then(all => {
    const pages = all.filter(c => c.frameType !== "nested"), page = pages.find(c => c.visibilityState === "visible") || pages[0];
    if (!page) return clients.openWindow("/");
    page.postMessage({ inbox: e.notification.data });
    return page.focus();
  }));
});
