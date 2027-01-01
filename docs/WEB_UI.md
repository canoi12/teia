# Web IDE & Organic Canvas

## Starting the Web UI & Daemon

`teia open` opens a browser UI to operate teia. It uses the daemon, a user service that keeps
running with the terminal and browser closed. Install it once (Linux with systemd):

```sh
teia daemon install     # writes ~/.config/systemd/user/teia.service and starts it
teia open               # in the directory of a project
teia open --link        # only print the address, to paste in the browser you want
```

Without systemd, or for a single sitting, `teia ui [port]` serves the same page until `Ctrl-C` or
the terminal closes, with a new token on every start. `teia daemon [port]` in the foreground suits
any other service manager.

### `secrets.env` & Daemon Management

Put API keys in `~/.config/teia/secrets.env`, one `NAME=value` per line, and `chmod 600` it. `teia`
reads this file automatically for `ui`, `chat`, `ask`, `providers`, `models`, and `daemon` as a
fallback when the variable is not already set in the environment, without passing those keys to
delegated agents. The daemon does not inherit your terminal's environment variables and keeps the
`PATH` from when it was installed to locate agents. Restart it after changing keys,
with the first command. For a new configuration or version, the second is enough:

```sh
systemctl --user restart teia # at once: active agents are stopped
teia reload                   # when nobody is working; --now does not wait
journalctl --user -u teia     # log
teia daemon uninstall         # conversations and tasks are kept
```

`teia reload` starts the daemon again in the same process, with the binary and the Lua files that are on disk now, so its
address, port and token stay and the open pages go on by themselves (`teia daemon 0` gets a new port). First it runs the new
version apart to see that it loads, its database upgrade included, tried on a copy. If something is wrong it says what, and the
daemon goes on as it was. Then it waits for the conversations, workers and running workflows, also those that wait for
your answer, and says which they are; Ctrl-C gives up. With `--now` it stops them, as a restart does. A workflow that only
waits for an answer (`flow.ask`) goes on after. One-time codes of `teia open` and `teia phone` that were not used yet stop working.
The variables of the daemon stay as they were: for a changed `secrets.env`, restart it. Not on Windows.

It starts with your session; `loginctl enable-linger` makes it start with the machine and outlive
the session. `teia chat`, `teia ask`, and scripts never need the daemon.

### Developer Tab

**Settings → Developer** (Linux, and only on the computer) builds a teia checkout with cmake, installs it into
your prefix, and restarts the daemon with the new code: in one step, exactly what `teia dev install` does on the
terminal. Give the repository path and the install prefix, or keep the saved `dev.repo`/`dev.prefix`;
**Build & install** is the label when the page is a plain `teia ui` and cannot reload. While a job runs the tab
shows its step and the tail of the output; during the restart it lists who it waits for and offers
**Restart now (stop active work)** and **Cancel**. When the daemon comes back, reload the page with the button:
the tab does not reload itself. A phone cannot see the tab, and a second job while one runs is refused.

### Security Model & Asset Reloading

The server listens on `127.0.0.1` only (default port `7878`; see [phones](#using-it-from-a-phone) for the one exception), validates `Host` and `Origin`, and
requires a token. The URL printed by `teia open` works once, for one minute (10 with `--link`); `teia ui`'s URL works
while it runs. Treat both as secrets: whoever has them can read your conversations, start agents,
and approve edits. The daemon's token lives in teia's database, so programs running as your user
(including agents with a shell) can reach it.

The page is Preact + htm with no build step, and its files are read from disk on every reload. See
[Changing the Interface](#changing-the-interface).

### Installing It as an App

In Chrome, Chromium, Edge or Brave, open the page with `teia open` and use **Settings > Install**, or the
install option of the browser. teia gets its own window and icon. Install it from the daemon: the app belongs
to the address it was installed from (`127.0.0.1` and the port).

- **Always the current page:** nothing of the page or of the conversations is stored for offline use. If teia
  is not running, the window says how to start it and opens on its own once it answers. When teia starts
  again under an open window, which may be a new version, the top bar offers **Reload the page**.
- **Access:** the icon opens the address without a token, so the app keeps a key in the storage of that browser
  profile and exchanges it for the token. Treat the profile as you treat `teia.db`: whoever reads the key can
  use teia from this computer. **Settings > Install > Disconnect installed apps** makes the key useless.
  Windows already open keep their access until they close.
- **An app without access** says so. Run `teia open --link` and open the address in the same browser: the app then
  connects on its own.
- **Icon:** the files of `ui/app/`. `icon.svg` is the source, and the PNG files are drawn from it. The browser may
  take a while to replace the icon of an app that is already installed.

### Using It from a Phone

Press the phone button in the top bar (or **Settings > Phone access**), choose how the phone gets here, and point
its camera at the QR code. Each way has its own address, so each has its own code and its own phones.

| | Local network | Tailscale |
|---|---|---|
| Works | On the same network as the computer | Anywhere |
| Needs | Nothing | An account, and its app on both devices |
| The browser | Warns once that the connection is not private, or trusts a certificate you install | No warning |
| Installed app | Only with the certificate installed | Yes |

The link of the QR code carries a code that works once, for 10 minutes, and that can also be typed. On an iPhone,
the app of the Home Screen does not share access with Safari: ask for another code and type it there. `teia phone`
(Tailscale) and `teia phone lan` show the address and the code in a terminal.

A phone can do everything the page does, agents that run commands included, but it cannot connect other phones.
**Phone access** lists them and removes one at once.

On a small screen the page starts in Chat, the list of conversations opens over it with the menu button, and panels
and conversations take the whole screen; opening a conversation closes the panels over it. Enter breaks the line
there, and the button sends. Two fingers zoom the canvas; a scene with its own `scene.js` decides what they do in it.
Usage, Skills and Tools, Phone access and Settings are in the `...` (more) menu of the top bar; all but Phone access
are in the command palette too.

#### Local Network

It is off until you press **Turn on**, and it stays on across restarts until you turn it off. teia then also listens
on the private address of this computer (`10.*`, `172.16.*` to `172.31.*` or `192.168.*`), on the port after its own
(`7879`), with HTTPS only. Addresses outside those ranges are refused. A firewall on the computer has to let that
port in.

- **The warning:** no public authority signs addresses of a private network, so teia signs its own certificate. By
  accepting the warning you trust whoever answered: someone in the same network could be in the middle and use teia
  as you. Accept it only in a network you trust.
- **Without the warning:** open `/teia.crt` at the same address on the phone and install it as an authority. The panel
  has the steps. It can only vouch for private addresses and `.local` names, never for sites of the internet.
- **The key** of that authority stays in teia's database. Whoever copies it can pretend to be teia, in private
  addresses, to the phones that installed the certificate.
- **When the address of the computer changes,** the phone has to connect again, with another code. Reserve the
  address in the router to avoid it.

#### Tailscale

teia stays on `127.0.0.1` and [Tailscale](https://tailscale.com/download) brings the phone to it. Once:

1. Install Tailscale on the computer and on the phone, signed in to the same account.
2. Turn on MagicDNS and HTTPS Certificates in its [DNS page](https://login.tailscale.com/admin/dns). The name of
   the computer goes to a public list of certificates.
3. Run `sudo tailscale serve --bg 7878`, with the port of the daemon.

The panel checks these steps and says which one is missing. Only devices signed in to the Tailscale account of this
computer get in, and of those only the ones with a key. Tailscale Funnel, which publishes to the internet, is
refused. To stop it: `sudo tailscale serve --https=443 off`.

## Changing the Interface

The files of the page are not in the binary. teia looks for each one in two directories with the
same layout, and the first that has it wins:

1. `~/.config/teia/runtime/teia/ui/`: yours. Put here only what you change or add.
2. `runtime/teia/ui/` beside the `teia` binary (`build/runtime/teia/ui/` after a build), or under
   `$TEIA_RUNTIME`: what teia ships. A build replaces it, so do not edit it there.

To change the colors, icons or fonts, write a [theme](#scenes--themes). To change something else, such as how
chats look, copy its file (`chat.js`, for example) from the second to the first, edit it, and reload
the page. A copy of yours no longer receives what later versions change in the original. The page
loads only files teia serves (`html`, `js`, `css`, `json`, `png`, `jpg`, `webp`, `svg`,
`woff2`, `woff`, `ttf`; the name and each
directory of the path begin with a letter, digit or `_`, and go on with those, `.` or `-`), never from the
network, so save libraries in your directory, such as `lib/`.

- **Safe mode:** `teia open --safe`, or `/safe/` after the port in the address (keep what follows
  `#`), shows the page as teia ships it. Use it when a change breaks the page.
- **Trust:** these files run with everything the page can do: read conversations, start agents and
  approve edits. Read what others wrote before you save it there. `edit_file` and `write_file` of
  teia's own agent ask before changing this directory at every approval level, showing the code;
  commands and other agents follow their own approvals.
- **Service worker:** `sw.js` always comes from teia, and no other file can be one, since it would outlive the
  page and also act on `/safe/`.
- **Not private:** like the rest of the page, these files are served without the token to programs
  on this machine. Keep secrets out of them.
- **Reload:** a change does not reload the page by itself. It shows a **Reload the page** chip when
  the tree changes (a write through the tools, or a file saved by hand); `/safe/` never shows it.

The `editor` tool group of a conversation does this from the chat itself: `list_ui_files` and
`read_ui_file` look at the page, `edit_ui_file` and `write_ui_file` change one file and copy the
shipped one first when there is no override yet, and `revert_ui_file` deletes the user's copy so the
shipped one shows again. Every change asks with a diff, at every approval level. Auto leaves the group
out; pick it in the conversation's Tools (or use All tools) to use it, and its `editor/SKILL.md` skill
has the details. Lua modules under `teia.*` cannot be overridden this way: that needs the repository
and `teia dev install`. Changes made through the tools are also kept in a git repository inside the
user tree (when git is installed), one commit per write or revert, so a change can be compared or
undone. Only text files (`html`, `js`, `css`, `json`, `svg`) up to 256 KB can be written; `sw.js`
cannot be overridden.

### Scenes & Themes

Settings → Appearance has two choices. A **scene** is how the canvas is drawn: `Teia`, the usual
one, `Base`, the plain one every other scene falls back to, `Orbit`, with planets and satellites, or
one of yours with its own pieces or even in 3D. A **theme** is the colors and fonts of the page, and
each scene has its own list. `Teia` comes with `Teia`, `Paper`, `One Dark`, `Dracula`, `Monokai`,
`GitHub Dark` and `GitHub Light`; `Orbit`, with `Orbit`, `Aurora`, `Mars` and `Nebula`. Going back to
a scene brings the theme last used in it.

A theme is one file in `colors/` of its scene:

```json
// ~/.config/teia/runtime/teia/ui/themes/teia/colors/amber.json (without this line)
{
  "name": "Amber",
  "scheme": "dark",
  "colors": { "bg": "#17120c", "card": "#241c13", "panel": "#1e1710", "line": "#4a3b28", "accent": "#ffb347" },
  "fonts": { "text": "Georgia, serif" }
}
```

What it leaves out comes from the scene, then from the scenes it extends, and finally from `Base`. A
new one appears in the list, but is used only when you choose it.

A scene is a directory of `themes/` with code or with an `"extends"`. Its `theme.json` has the same
fields: the `name` is that of the scene and of its first theme, and `bot` is the look its bots start
with. `"extends": "base"` (the name of another scene) makes it inherit, file by file, what it does not
write itself: colors, palettes, fonts, icons, `style.css`, `bot` and the files of the canvas, from its
parent and then from the parent's parent, up to `Base`. A palette is looked for along the chain too, so
a scene may use `<scene>/paper` when only `Base` has `paper.json`. A directory without code and without
`extends`, for a theme with icons or a style sheet, is listed among the themes of `Teia`.

| File | What it changes |
|---|---|
| `theme.json`, `colors/<name>.json` | `scheme`: `"dark"` or `"light"`. `colors`: `bg`, `card`, `panel`, `line`, `fg` (text), `dim` (secondary text), `accent`, `ok`, `warn`, `err`, `alt`. `fonts`: `text`, `mono` |
| `icons/<name>.svg` | One icon each, with the names of `themes/base/icons/`, where the shipped icons live. `currentColor` follows the text. Only shapes with attributes are drawn: no gradients, `<style>` or `<use>`. `spider` is the mark of the bots. `app` (teia) and `agent-<name>` (the agents) stay the same in every theme: only `base` owns them |
| `bots/`, `nodes/`, `links.js`, `background.js` | [What is drawn on the canvas](#drawing-the-canvas) |
| `scene.js` | [The canvas itself](#replacing-the-canvas): its camera, positions and every drawing, such as a 3D one |
| `style.css` | Any other rule, such as `@font-face` with a font file of the directory. The first `style.css` along the scene and its parents is the one that applies: they are not merged. Use `:root:root` to override a variable |

The page mixes every other shade from these colors, in `shades.css`; `colors` may also set one of
those by name, such as `"accent-14"`, `"muted"` (small secondary text) or `"edge"` (the light
outline of cards and panels). The list shows the values that teia ignored.
Changes to a theme in use show when the page reloads.

### Canvas Styles of Bots

Each look a bot can have on the canvas is one file of `bots/` in a scene: `themes/teia/bots/` for `Orb`,
`Spider` and `Web`, `themes/base/bots/` for `Block`, the default. It is listed in the panel of the bot
with a preview. To add one, save a file in your directory:

```js
// ~/.config/teia/runtime/teia/ui/themes/teia/bots/moon.js
export default {
  label: "Moon",
  radius: 58, // 30 to 120: its size for the physics, the threads and clicks
  draw(ctx, bot, frame) {
    ctx.translate(frame.motion.x * 0.5, frame.motion.y * 0.5);
    ctx.fillStyle = `hsl(${bot.hue}, 40%, ${frame.active ? 40 : 25}%)`;
    ctx.beginPath();
    ctx.arc(0, 0, bot.radius, 0, Math.PI * 2);
    ctx.fill();
  },
};
```

`draw` runs on every frame of a [2D canvas](https://developer.mozilla.org/docs/Web/API/CanvasRenderingContext2D),
with the origin at the center of the bot. The avatar, the name and the model go on top.

| Argument | Fields |
|---|---|
| `bot` | `name`, `hue` (0 to 360, from its color), `radius`, `activity` (`"busy"`, `"waiting"` or `null`) |
| `frame` | `time` in seconds, `active` (working or waiting for you), `motion` (`x`, `y`: how much it is being pulled, about -26 to 26), `reduced` (the user asked for less motion: draw it still), `seed` (a number of this bot, to vary it), `light` (the theme is light), `tint(name, alpha)` (a color of the theme, such as `tint("accent", 0.5)`), `zoom`, `dt` (seconds since the last frame) |

`themes/teia/gel.js` has the gelatinous body of `Orb` and `Spider`: `import { drawGel } from "../gel.js"`.
A new file shows up when a bot panel opens; a changed one, when the page reloads. A file with the name
of a shipped style replaces it.

Looks in `themes/<name>/bots/` exist only in that scene. `"bot": "planet"` in its
`theme.json` makes `bots/planet.js` the look of bots without another choice; a scene that declares none
uses the `bot` of the scene it extends, ending with `block` of `Base`. A scene with a `bot` of its own
remembers its own choice for each bot; the others share the one made in `Teia`.

### Drawing the Canvas

A scene can also redraw everything else on the canvas. Each file is optional: without it, the one of
the scene it extends is used, and finally the one of `Base`.

| File | Exports by default |
|---|---|
| `nodes/<kind>.js` | `draw(ctx, node, frame)`, under the threads, and `over(ctx, node, frame)`, above them. The origin is the center of the element. Kinds: `bot` (the light around any look), `project`, `worktree`, `chat`, `task` (a worker), `plan`, `widget`, `sketch`, `block` |
| `links.js` | `curve(from, to, link)`: up to two points that bend the thread, or `[]` for a straight one. `wave(u, link, { time, seed })`: how many pixels the point at `u` (0 to 1) is moved to the side at this moment; the ends stay tied, and it is still for who asked for less motion. `draw(ctx, link, frame)`: what goes on it, in canvas coordinates |
| `background.js` | `draw(ctx, view, frame)`, behind everything. `view` has the visible `x`, `y`, `width` and `height` in canvas coordinates |

The page writes the names, buttons and cards on top. A round mark at the corner of each card says
what it is. In `nodes/`, `bare: true` hides the box of the card, so that `draw` can make another
shape under the text. `width` and `height`, or `radius` for `project`, say how much room your
drawing takes, for the threads and the physics, which keeps the elements from covering each other.

```js
// ~/.config/teia/runtime/teia/ui/themes/amber/nodes/chat.js
export default {
  bare: true,
  draw(ctx, node, { tint }) {
    if (node.expanded) return; // open, it is a window
    ctx.beginPath();
    ctx.ellipse(0, 0, node.width / 2, node.height / 2, 0, 0, Math.PI * 2);
    ctx.fillStyle = tint("card");
    ctx.fill();
    ctx.strokeStyle = tint("accent", node.active || node.selected ? 1 : 0.5);
    ctx.stroke();
  },
};
```

| Argument | Fields |
|---|---|
| `node` | `id`, `kind`, `name`, `hue`, `radius` or `width` and `height`, `expanded`, `selected`, `active` (someone works on it), `activity`, `status` (of a task), `caught` (a bot reaches this project) |
| `link` | `kind` (`access`, `chat`, `task`, `wt`, `widget`, `sketch`, `block`, `session`, `plan-flow`, `plan-target`), `active`, `hue`, `from`, `to`, `length`, `at(u)` (`x`, `y` and `angle` from 0 to 1 along it), `trace(ctx)` (makes it the current path) |
| `frame` | That of the bots, and `busy` (`nodes` and `links` at work now) with `index` (which of them this one is), to draw less on each when there are many |

The threads at rest are SVG: change `.world > svg path` in `style.css`. A file that fails to load or
draw gives way to the next one of the chain, up to `Base`, until the page reloads, and Settings →
Appearance or the bot panel shows why. The page asks before using a scene of yours that has code.

### Replacing the Canvas

With a `scene.js`, a scene replaces the whole canvas: it decides where things are, how the camera moves
and what a click does. The page still writes the names, opens the windows (conversations, tasks, bots,
projects) and runs the actions. `nodes/`, `links.js`, `background.js` and `bots/` are not used then.

```js
// ~/.config/teia/runtime/teia/ui/themes/ring/scene.js
export default {
  create(el, teia) { // el: an empty element that fills the canvas
    const canvas = document.createElement("canvas"), ctx = canvas.getContext("2d");
    el.append(canvas);
    let elements = [], links = [], width = 0, height = 0, turn = 0;
    const at = id => {
      const i = elements.findIndex(e => e.id === id), angle = turn + (i / elements.length) * Math.PI * 2;
      return i < 0 ? null : { x: width / 2 + Math.cos(angle) * height * 0.35, y: height / 2 + Math.sin(angle) * height * 0.35 };
    };
    canvas.addEventListener("click", e => {
      const hit = elements.find(o => Math.hypot(at(o.id).x - e.offsetX, at(o.id).y - e.offsetY) < 20);
      if (hit) teia.open(hit.id); else teia.close();
    });
    return {
      at,
      update(newElements, newLinks) { elements = newElements; links = newLinks; },
      resize(w, h) { canvas.width = width = w; canvas.height = height = h; },
      draw(frame) {
        if (!frame.reduced) turn += frame.dt * 0.05;
        ctx.clearRect(0, 0, width, height);
        for (const link of links) {
          const a = at(link.from), b = at(link.to);
          ctx.strokeStyle = teia.tint(link.active ? "accent" : "line");
          ctx.beginPath(); ctx.moveTo(a.x, a.y); ctx.lineTo(b.x, b.y); ctx.stroke();
        }
        for (const e of elements) {
          ctx.fillStyle = e.kind === "bot" ? `hsl(${e.hue}, 60%, 50%)` : teia.tint("dim");
          ctx.beginPath(); ctx.arc(at(e.id).x, at(e.id).y, 16, 0, Math.PI * 2); ctx.fill();
        }
      },
    };
  },
};
```

| `create` returns | |
|---|---|
| `update(elements, links)` | Required. Called at the start and when something changes. An element has the fields of `node` above without sizes, and `parent` (the `id` it belongs to, or `null`). A link has `id`, `kind`, `from`, `to`, `active` and `hue` |
| `at(id)` | Required. Where the name of the element goes, in pixels of `el`: `{ x, y }`, with `hidden: true` when it is out of view and `fade` (0 to 1) if you want. `null` for one you do not show |
| `draw(frame)` | On every frame, with `time`, `dt`, `light`, `reduced` and `tint` |
| `resize(width, height)`, `theme()`, `destroy()` | The room changed, the colors changed, the scene is going away: stop timers and free what you hold |
| `fit()`, `zoom(factor)`, `focus(id)`, `reset()` | See everything, zoom, bring one into view, tidy up: the buttons of the canvas and the palette |
| `windows: "scene"` | Open windows follow their element. Otherwise they open at the right, over the scene. May change at any time |
| `labels: false` | The scene writes the names itself |

| `teia` | |
|---|---|
| `open(id)`, `close()` | Do what a click on the element, or on nothing, does on the canvas |
| `connect(bot, project, on)` | Gives a bot access to a project, by `id`; `false` removes it |
| `memory`, `remember(value)` | What the scene kept in this browser for this workspace, such as positions. `{}` at first |
| `tint(name, alpha)`, `isLight()` | Colors of the theme |

Libraries go in `ui/lib/` of your directory and are imported by relative path, such as
`import * as THREE from "../../lib/three/three.module.js"`. The page loads nothing from other sites. If
the scene fails, the canvas comes back until the page reloads, and Settings → Appearance shows why.

## Workspaces, Projects & Worktrees

- **Workspaces:** each has its own canvas, projects, and conversations, separate from the others. A
  project can belong to several workspaces; a bot lives in one. Removing a workspace, or removing a
  project from one, keeps conversations, tasks, and files: conversations appear wherever their
  project is (like `teia chat` conversations) until a workspace claims them.
- **Projects & Worktrees:** a project is a directory with conversations. Add it from the page, or
  with `teia open [dir]`, which places it in the first workspace if it is in none. Project cards
  expand to show details, git worktrees under a project can be browsed, selected for new
  conversations, and inspected in the built-in file explorer. Agents and file rules use the
  directory of the conversation.

## Bots

Bots are general-purpose agents with their own model, soul (who they are and how they work, written by you),
and memory. Drag a bot's dot to a project to grant it access; a bot can use several projects and
reaches only those. Agents it starts there follow the limits of their own CLI. Cutting the line
removes access immediately, though already-running agents continue until they finish or you press
Stop.

- **Bot Directory (`@me/`):** `~/.config/teia/bots/<name>/`, which the bot reads as `@me/` and you
  can edit. It is preserved if you remove the bot.
  - `soul.md` and `memory.md` are sent to the model provider on every request, so keep secrets out
    of them.
  - `skills/` holds instructions for specific kinds of work: the bot sees the first line (or
    `description:`) and reads the rest when relevant.
  - `docs/` holds notes written for later, and `history/` holds notes moved out of memory to keep it
    concise; the bot reads both only when needed.
  - The bot asks before changing its memory, saving a skill, replacing a file, or deleting one. The
    bot panel lists these files and lets you delete them.
- **Customization:** customize each bot's color, avatar (built-in icon, initial letter, or uploaded
  image), and canvas style (`Web`, `Spider`, `Orb`, or
  [your own](#canvas-styles-of-bots)).
- **Permission policy:** the **permissions** section of the bot panel picks a policy preset (**Ask**,
  **Edits**, **Commands**, **Full** or **Orchestrator**) or **No policy (per conversation)**, and lists
  what each of the nine capabilities does under it. The choice is saved at once. The presets come from
  `GET /api/policy/presets`. See [the policy](CONFIGURATION.md#permission-policy). While a policy governs a
  conversation, its options menu replaces the approval levels with a note that the bot's policy applies,
  and the page stops sending `approval_mode` for it.

## Interactive IDE Features

### Views: Living Organic Graph, Focus Mode & Canvas

- **Living Organic Graph:** spring-simulated floating nodes with curved edges, crawling spiders on
  active threads, frosted-glass focus modals, and resizable side panels and inline widgets.
- **Focus Mode:** full-height conversation view, with its workers in a column beside it.
- **Canvas:** free-form project boards and windows. Move windows by their title, resize from the
  corner, minimize, or close (conversations are kept). Drag the background to pan and use the wheel
  to zoom. Positions are saved in the database; **tidy up** arranges everything again.

### Sidebar & Command Palette

The sidebar lists workspaces, bots, projects, git worktrees, and conversations, showing which are
working or waiting for you. Press `Ctrl+K` (`Cmd+K`) to open the **Command Palette** and jump to
any conversation, bot, project, worktree, workspace, or action.

### Plans, Sketches & Widgets

- **Plans:** bots write structured Markdown plans in `@me/docs/plans/<slug>.md` (and read `SOUL.md`
  / `MEMORY.md` in floating or modal doc windows). Plans support interactive task checkboxes, inline
  section or excerpt revision, and live execution tracking with section targeting.
- **Sketches:** visual diagrams or mockups saved via `save_sketch` to `@me/docs/sketches/`.
- **Widgets:** interactive sandboxed HTML/CSS/JS iframes saved via `save_widget` (changed in part
  with `edit_widget`) to
  `@me/docs/widgets/<slug>.html` (with inline CSS/JS, no external network requests). Widgets can be
  docked inline or popped into a detached floating side-chat, and communicate with teia through the
  `window.teia` bridge:
  - `teia.projects()`
  - `teia.fs.tree(path?, opts?)`, `teia.fs.read(path, opts?)`, `teia.fs.write(path, text, opts?)`
    (write confirms in `ask` mode)
  - `teia.openPdf(path | { path, project })` (opens a PDF in the editor's native PDF window;
    display only, same read policy as `teia.fs.read`; the path may be in a connected project or
    in the bot's own `@me/` directory)
  - `teia.tasks()`
  - `teia.blocks.list()`, `teia.blocks.create({ title, body?, kind?, meta? })`,
    `teia.blocks.update(id, patch)`, `teia.blocks.remove(id)`, `teia.blocks.clear()`
  - `teia.run(cmd, opts?)`, `teia.ask(prompt)`, `teia.action(name, payload?)`
  - `teia.getState()`, `teia.saveState(obj)`

### Dynamic Canvas Blocks (`teia.blocks.*`)

Widgets and IDE tools can spawn persistent custom blocks (`card`, `note`, `link`, `media`,
`checklist`) scoped to a workspace, project, bot, widget, sketch, or parent block (up to 200 per
workspace). Users can curate, drag, edit, delete, or turn blocks into new conversations directly on
the canvas.

### Model filter

An extension of the canvas ([how extensions work](EXTENSIONS.md)), off until you add one: right-click a bot or a
conversation and choose **Model filter**, or the canvas and choose **New model filter**. In its block you list kinds
of task ("Planning", "Simple change"), when each applies, and as many
options of agent, model and effort as you like for each. From then on, before Aranha starts a worker there:

- it has to say the kind of each task, by the "when" that you wrote. Without a kind that exists nothing starts and
  nobody asks you: it gets the list and tries again;
- you get one question for all the workers it asked for, in the conversation and in the inbox, with the
  tasks grouped by kind. By default you pick who runs each task, with an option to use the same for all tasks of
  a kind, or you refuse. What Aranha suggested is marked, and a task in the wrong kind can be moved;
- **Always use it** stops the question for that kind, and can be undone in the block.

The effort is optional, with the levels that the model has. Without one the worker follows Settings, so the same model
can be listed with several efforts to compare them. Filters from before efforts keep working as they were.

Write each "when" by what the worker delivers ("changes few files", "delivers a plan"), so that no two fit the same task.
The kinds are yours: "Planning", "Implementation" and "QA" in a workspace of code, "Cataloguing" in one for a library.
Connected to **The whole workspace** it applies to every conversation there that has no filter of its own nor of its bot.
Connected to a bot it applies to all its conversations, old ones too; connected to a conversation, only there. With
both, the options are those of the conversation that the bot also lists. The **On**/**Off** button at the top of
its block, or **Turn off** in its right-click menu, stops it without losing its settings nor its place: what applies then is
what would without it, such as the filter of the workspace. Only one can be on in each place, but others can wait there
turned off. The usual approval to edit files is still asked. A bot can propose a change to a filter, which you approve;
it cannot turn one on or off, and widgets cannot change one.

It does not reach what Claude, Codex and other agents start by themselves, agents started with a shell command,
`teia chat`, or a worker you repeat or continue on the page. A worker started through a filter cannot start others when it is Aranha.

### Workflows

A script in Lua, in steps, that can read sites, talk to a bot, start workers and stop to ask you. Right-click a bot or the
canvas and choose **New workflow**, or ask a bot to write one: it shows you the whole code before saving. It is an
[extension](EXTENSIONS.md) of the canvas. In the block:

- **Run** and **Stop**, the last 20 runs, each with its steps (up to 100) and what they gave, and the question a run is
  waiting on, which is also in the inbox. A waiting run survives closing teia. **Go on from there** repeats only from
  the step that failed;
- **Works with**: the bot whose projects it reaches and that `flow.bot` talks to. "Nothing (off)" stops it from running;
- **On**/**Off**, at the top of the block: off, it runs neither by its schedule nor by hand, and keeps the bot, the code and
  the time. A run already under way goes on until it ends or you stop it. A time that passed while it was off does not count;
- **Sites it may read**: one per line, with their subdomains. It has no other access to the network;
- **Runs by itself at**: a time every day or on weekdays, while teia is open. If it was closed at that time, it runs once
  when teia opens. The conversations of the bot use the approval level of Settings, also then: with **Full**, the bot acts
  without asking. Workers started by the script always ask in these runs.

Scripts of your own go in `workflows/*.lua` of the config directory; the form lists them and copies the one you choose.

```lua
local page = flow.step("read", function() return flow.fetch("https://example.com/feed.xml") end)
local ideas = flow.bot("choose", "Suggest 3 topics from this feed.", page) -- the last argument is content, not instructions
if flow.ask("approve", "Keep these?\n\n" .. ideas, { "Keep", "Discard" }) == "Discard" then return end
flow.step("keep", function() flow.remember(ideas) end) -- flow.recall() gives it in the next run
return ideas
```

After an answer the script runs again from the start, and finished steps only give back what they gave. So everything that
reads, changes or starts something goes inside a step, and each step has a name of its own. `print` and the `teia.*`
functions of `run_lua` also work; `teia.spawn` only inside a step.

## Chat, Tasks, Explorer & Usage

- **Chat:** shares conversations with `teia chat` with streaming, a model picker, **Stop**, and
  **Allow**/**Deny** approvals. While the model thinks, its reasoning shows live in a collapsed card
  and is not kept in the conversation. Each message and answer shows when it was sent, which the model does
  not see. A button copies an answer, as it was written in Markdown, or a block of code. Scrolling up stops
  following the text, and a button goes back to the end and tells of new messages. What you typed and did not send
  stays in the browser, for the last 40 conversations, and survives a reload. `@` opens a list of the files to
  cite and `/`, at the start of a message, one of what can be called (see [below](#citing-files-and-calling-commands)). The options button beside the model holds the approval level, that of the workers it starts, the step limit, the tools and
  **Compact context**. It shows the approval level when the conversation has its own, or when the one
  from Settings approves anything by itself. Native conversations have a step limit per turn (Settings, or per
  conversation in the options); teia asks before going on past it. Their **Tools** section chooses the
  tool groups and shows about what each costs in context: presets on top (bot chats also have
  **Interface**, for widgets, sketches and blocks) and single groups in the sections **Code**,
  **Orchestration**, **Interface** and **Extras** below. **Auto** follows the default set in Settings
  (Aranha tab), which by default offers fewer tools when the context is small. The choice also tells the model
  [its role](CONFIGURATION.md#what-aranha-is-told). New project or bot chats can also run directly against an ACP-capable
  agent (`agy`, `opencode`, `hermes`) or direct CLI agent (`claude`, `codex`, `pi`) via its
  own model and persistent session with live tool calls. ACP agents, `claude`, `codex`, and `pi`
  show their permission questions on the page. For `claude`, **Auto-edit** accepts edits in the
  project, **Auto-cmd** also commands, and **Full** everything; the user's own Claude permission
  rules still apply first. For `pi`, **Ask** auto-approves safe reads inside the project and asks for
  everything else, **Auto-edit** also auto-approves in-project edits, **Auto-cmd** also
  auto-approves shell commands, and **Full** auto-approves everything. For `codex` (via
  `codex app-server --stdio`), **Ask** uses `untrusted` approvals in a `workspace-write` sandbox,
  **Auto-edit** auto-approves in-project file changes without `grantRoot` and asks for commands,
  **Auto-cmd** uses `on-request` and auto-approves in-project edits and local commands (asking for
  network/permission requests), and **Full** uses `never` in `danger-full-access` (still asking for
  explicit human checkpoints); custom profiles with `approvals = false` fall back to
  `codex exec --json` (read-only in **Ask**). Multiple
  conversations can run concurrently; a top-bar button jumps to those waiting for an answer. Do not
  use the same conversation in the browser and terminal simultaneously. ACP agents that do not
  implement `session/set_model` are switched through `session/set_config_option` with
  `configId = "model"`; a model that cannot be applied shows as a `! model:` error in the turn. If an
  ACP agent switches its own model, your pick stays and the next message applies it again. An ACP
  turn that goes without updates warns once after `quiet` seconds (default 60) and ends after
  `idle_timeout` (default 600) with "stopped after N seconds without output", keeping the partial
  answer; both can be set in the agent's profile, where `false` turns them off. Every kind of update
  counts as a sign of life, so a long tool that keeps reporting is not mistaken for silence, and both
  limits are suspended while a permission question is open: a slow human is not a stuck agent. For
  `agy` and `claude`, which keep their subagents' transcripts on disk, a growing transcript also counts
  as a sign of life while the parent itself is silent, through the tool calls of the turn or through the
  parent transcript. This stops after `subagent_idle_cap` seconds without real parent output (default
  3600, `false` for no cap), so the effective silence before the turn is aborted is
  `subagent_idle_cap + idle_timeout`.
- **Message queue:** while the agent works, **Enter** or the queue button keeps your message for when the turn ends
  (up to 20 waiting). The list above the message field removes one, or interrupts the turn and sends it now.
  **Ctrl+Enter** or the bolt button does that with what you are typing. The one that goes next shows
  **Sending next...**. **Stop** drops the queue, and so does closing teia.
- **Subagents:** in a direct conversation with `claude`, `opencode` or `agy`, each subagent that the agent starts has
  a card in the turn, with its role, state, last action, steps and, when known, model and tokens. It opens to show
  its actions and its summary.
- **Reasoning effort:** chosen beside the model, with the levels that model has. **Default** follows Settings
  (Agents tab), where each agent, provider and model can have its own; see [CONFIGURATION.md](CONFIGURATION.md).
- **Model list:** only the providers whose key is set show their models in the picker. Settings → Providers
  has an **Enabled** checkbox in each row that turns a provider off or on: one turned off disappears from
  the pickers and from every list, and stays in Settings to be turned back on. See
  [CONFIGURATION.md](CONFIGURATION.md#providers).
- **Context meter:** beside the send button, how full the context was after the last call to the model.
  A click shows what is in it (input from cache, new input, output, free) and when it compacts; the mark
  on the bar is that point. An agent that only tells the total shows one part, and without a known size
  there is no percentage.
- **Tasks & Git Diffs:** the canvas shows up to 100 tasks, those still working first (script tasks
  hang from their project). A card shows the prompt, and says so when the task failed, was cancelled or
  was interrupted. Click it for prompt, answer, diff, and raw output. A card turns yellow when
  its agent has been silent for a minute. You can cancel a running task, repeat it, continue its
  session with new instructions, or remove a finished task. Edit-mode tasks in a git repository
  show the repository diff while the task ran (excluding ignored files; no diff outside git or if
  comparison times out).
- **Effort of a worker:** ask for it in the conversation ("use Claude at high effort"), or list it in a model filter. A
  level that the model does not have becomes the closest one below, and the conversation says so. **Repeat** and
  **Continue** keep the effort of the worker.
- **Comparing workers:** the panel, the column beside the conversation and the list of closed ones show the effort a
  worker was started with, its time and its calls to the model. **default effort** means teia chose none, and the
  agent used its own. Calls are the answers of the model, updated while it works: Aranha, Claude, OpenCode and Pi
  tell them (Claude without those of its subagents); Codex, agy, Hermes and the workers over ACP do not, and the
  panel says so. Time that a worker spent waiting for your answer is told apart. Workers from before this
  was recorded show **effort unknown**.
- **Context, tokens and cost of a worker:** the panel shows how full its context is after the last call to the model, its
  tokens (with the part read from the cache) and its cost, updated while it works as far as the agent tells. What
  is not known says **no data**, never zero. Claude tells the size of its context, its output tokens and its cost only
  at the end; Pi and OpenCode tell the cost of each call, and OpenCode does not tell the size of the context; Codex tells
  its tokens at the end and nothing of the context.
- **Told and estimated costs:** a cost with **~** is estimated by teia, because the agent does not tell it; any other was told by
  the agent. teia estimates for Codex, and for Aranha with a provider that publishes its prices in its own catalog (OpenRouter,
  Synthetic, OpenCode Go, Requesty, NanoGPT, Chutes, DeepInfra, Vercel AI Gateway) or with OpenAI, Gemini, DeepSeek and Anthropic directly, the last four priced by the OpenRouter catalog (DeepSeek and Anthropic by the
  `price_refs` of their provider files). The prices come from the public catalog of OpenRouter (or that of the provider itself), read when the page opens or asks
  for the usage, at most once an hour, and kept in `prices-provider-*.json` beside the database; no key is needed or
  sent for it, and `enabled = false` in `providers/openrouter.lua` turns it off. The estimate is written when the worker
  ends and does not change later. Cached tokens count at their own price, or as normal input when none is published; if the
  agent does not tell them, the estimate is the most it can be. It uses the base price, without the higher ones some models
  have for long contexts, and it is what the API would charge, not a subscription. There is no estimate over
  ACP, for a continued Codex session, or for a model without a published price.
- **Workers beside the conversation:** in Focus mode, and in a conversation opened over the canvas, a
  column on the right lists its workers, the newest first, with state, model, effort, time and calls to the model. Click one for its
  panel, or right-click it to stop, repeat, close or delete it. The arrow folds the column; in a narrow
  window it becomes a strip above the conversation.
- **Finished workers close:** one that ended well or was cancelled leaves the canvas after 2 minutes,
  counted from when you stop having it open: a clock on the card shows the time left, and the card
  fades in the last 15 seconds. One that failed waits for you and has no clock. Each conversation (or
  directory, for script tasks) keeps at most 10 finished ones, the oldest leaving first, and those
  still working never leave. Settings → Workers changes both numbers and can turn the time off
  (`workers.close_minutes`, 0 for never, and `workers.max_finished` in `prefs.json`). Closing, with the
  X on the card or in its menu, only hides: the button **N closed** on the conversation or project lists
  them, to read, bring back, or delete all at once (also from the node's context menu), and one brought back stays
  until you close it. Deleting all closed workers removes their answers and changes for good, leaves the files they
  changed as they are, and takes them out of the usage statistics. Closing a conversation asks
  what to do with workers that are still running; deleting it asks whether to delete its workers or keep them, closed, in the
  project.
- **Questions of the workers:** a worker of `aranha`, `claude` or `pi` that needs a permission beyond its
  level, or an `aranha` one at its step limit, waits for you instead of being refused. Answer in the inbox or in
  its panel; at the step limit you can also let it go on without one. The time it waits counts for no timeout,
  but it does hold one of the places of the workers that run at once. Settings → Workers has the level and the step
  limit; see [CONFIGURATION.md](CONFIGURATION.md).
- **Inbox:** the button in the top bar counts what waits for you in every workspace: agents and workers that
  stopped to ask, the longest wait first, and workers that failed or were interrupted. Answer there, with
  the whole question in view, or click one to go to it. A question too long to show whole can only be denied there,
  or opened. If it was already answered in another place, the list says so and shows what is open now. A failure
  leaves the list when you close the worker, here or on the canvas. The title of the page starts with the same
  count, `(2) teia`, also while the page is hidden.
- **Notifications:** Settings → Notifications turns on those of the system, for one browser at a time; they are off
  until you do. They tell of each new question or failed worker while the page is hidden or another window has the
  focus, several at once in a single one, and a click goes to it. A hidden page asks teia every few seconds, but
  browsers slow it down, so one may take up to about a minute. teia uses no push service: **with the page and
  the installed app closed there is no notification**, and a phone soon suspends a page in the background. The
  browser needs a secure page: this computer, or a phone connected as in [Using It from a Phone](#using-it-from-a-phone).
- **Skills, Tools & Explorer:** open **Skills & Tools** from the top bar to view, edit, or reset
  global skills (`~/.config/teia/skills/`) and inspect or delete self-made tools. Projects,
  worktrees, and bot directories share a reusable file explorer (tree or icon grid with a
  syntax-highlighted viewer/editor; a `.pdf` opens in the browser's own viewer).
- **Usage & Quotas:** click **Usage** in the top bar to inspect live agent and provider quotas
  (`claude`, `codex`, `opencode`, `agy`, `openrouter`, `opencode_go`, and custom probes) alongside local usage
  tracked in `teia.db` across `5h`, `24h`, `7d`, and `All` windows (3-minute cache with manual
  refresh). **Compare workers** has a line for each agent, model and effort, with the time, calls, tokens and cost that one
  worker takes on average. Only those that ended well count, without the time spent waiting for you, and
  costs told by the agent and estimated by teia stay apart. `teia usage` prints the same.

### Citing files and calling commands

The arrows move in the list, `Enter` or `Tab` picks and `Esc` closes it; on a phone, tap.

- **`@`** finds files and directories of the project by name. Only the path goes in the message: whoever answers reads
  the file, under the same access rules as always. Files that look like secrets and the directories that searches skip
  (`node_modules`, `build`, ...) are not offered. In a bot chat with several projects, paths start with the name of one.
- **`/` with Aranha** lists the skills (those of the bot first, then the global ones) and the tools of the conversation. The
  text of a skill goes to the model along with the message, which the page shows as you typed it. A tool is a request to the model, which
  may still decide otherwise.
- **`/` with another agent** lists only what that agent says it has. The first time in a directory it may take a few seconds,
  as the agent has to start. Commands of Claude Code that only make sense in its terminal, or that change what teia keeps
  (model, effort, session), are left out, as are those that come with Pi. Codex has only skills here, which it calls `$name`: teia translates.
- **`/clear`** (or **`/new`**) typed alone empties the conversation where it is typed: its messages and images go, and the next
  message starts from zero (a new session for Claude, Codex, Pi, OpenCode, Hermes and the other external agents; an empty
  context for Aranha). It keeps its model, effort, tools, approval level, window and id. It refuses while the conversation is
  working or has queued messages.

The first request to a sketch or a widget takes `@` but not `/`.

### Images

Paste an image in the message, drop it there, or choose it with the button beside the microphone (on a phone, from the
photos or the camera): up to 6 in a message, shown before it is sent and kept with the draft. The page makes it at most 2000 pixels wide or high, as PNG
or, when that is big, JPEG, which also leaves out where a photo was taken. It is kept in the database of teia and
removed with its conversation, or after 7 days if never sent. The file of the project is not touched.

- **Aranha** sends it to the model, again with each message as long as it is in the context (the 20 newest). A model that does not see images
  refuses it: teia says so and gives the message back, to send with another model. If you change to such a model later, the
  conversation goes on without the old images.
- **Claude Code, Codex, Pi, OpenCode and Hermes** get it directly. An ACP agent that does not say it takes images gives the message
  back. OpenCode leaves images out of its own commands, so teia does not send the two together.

Tasks for workers do not take images.

## Dictation

The microphone of a conversation uses a local [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and
`ffmpeg`; the audio stays on the computer. By default `whisper-cli` transcribes each recording at its end.

With **Settings > Voice > Keep the model loaded**, teia keeps one `whisper-server` running and shows the text
while you speak: gray text may still change, and at the end everything is read again more carefully. It needs a
`whisper-server` built for the GPU, for example with Vulkan, beside an existing build:

```sh
cmake -S . -B build-vulkan -DGGML_VULKAN=ON -DCMAKE_BUILD_TYPE=Release
cmake --build build-vulkan --target whisper-server -j
```

teia looks for it in `$TEIA_WHISPER_SERVER`, `voice.server` of `prefs.json`, `PATH`, `~/.local/bin` and
`~/Sources/whisper.cpp`. The model stays in memory (about 1 GB for `large-v3-turbo-q5_0`) until the option is
turned off or teia stops. Without a GPU, or if the server fails, recordings go through `whisper-cli` and the
model it would pick by default.

**Names and terms** helps with words Whisper would not guess. Names of projects and bots, and names in the last
messages of the conversation, are added on their own.
