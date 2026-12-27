// The service worker of the installed app. It keeps nothing: every request goes to teia, so the page is
// always the one of the running version. It only answers when a window opens and teia is not there.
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
<h1>teia is not running</h1>
<p>Start it in a terminal, and this window opens on its own:</p>
<p><code>systemctl --user start teia</code></p>
<p>Without the service, use <code>teia ui</code>. To install the service, <code>teia daemon install</code>.</p>
</main>
<script>
  setInterval(() => fetch("/", { cache: "no-store" }).then(r => { if (r.ok) location.reload(); }, () => {}), 2000);
</script>
</body>
</html>`;
const CSP = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'";

addEventListener("install", () => skipWaiting());
addEventListener("fetch", e => {
  if (e.request.mode !== "navigate" || e.request.destination !== "document") return;
  e.respondWith(fetch(e.request).catch(() => new Response(STOPPED, {
    status: 503, headers: { "Content-Type": "text/html; charset=utf-8", "Content-Security-Policy": CSP },
  })));
});
