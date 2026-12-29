// Images in messages: pasted, dropped or chosen, made small, sent to teia in pieces, and shown.
import { html, useState, useEffect, useRef } from "./vendor/preact.js";
import { api } from "./api.js";
import { useBack } from "./back.js";
import { Svg } from "./theme.js";

const MAX = 6, SIDE = 2000, PIECE = 180000; // a piece fits in one request; images.lua has the limits
const PNG_BYTES = 1500000; // above it a JPEG does, as for photos
const urls = new Map(); // id -> promise of its data URL
const KEPT = 60;

function keepUrl(id, url) {
  urls.set(id, url);
  if (urls.size > KEPT) urls.delete(urls.keys().next().value);
  return url;
}
function urlOf(id) {
  if (urls.has(id)) return urls.get(id);
  const url = api("/api/images/" + id).then(r => r.url);
  url.catch(() => urls.delete(id));
  return keepUrl(id, url);
}

// Always drawn again: it leaves out what a photo tells of where it was taken, and turns it the right way up.
async function shrink(file) {
  const picture = await createImageBitmap(file).catch(() => { throw new Error("this browser cannot read that image"); });
  const scale = Math.min(1, SIDE / Math.max(picture.width, picture.height));
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.round(picture.width * scale));
  canvas.height = Math.max(1, Math.round(picture.height * scale));
  const pen = canvas.getContext("2d");
  pen.drawImage(picture, 0, 0, canvas.width, canvas.height);
  picture.close();
  if (file.type !== "image/jpeg") {
    const png = canvas.toDataURL("image/png");
    if (png.length <= PNG_BYTES) return png;
  }
  pen.globalCompositeOperation = "destination-over"; // a JPEG has no transparency
  pen.fillStyle = "white";
  pen.fillRect(0, 0, canvas.width, canvas.height);
  return canvas.toDataURL("image/jpeg", 0.85);
}

async function upload(file) {
  const url = await shrink(file);
  const data = url.slice(url.indexOf(",") + 1);
  const { upload: id } = await api("/api/images", {});
  for (let i = 0; ; i += PIECE) {
    const last = i + PIECE >= data.length;
    const r = await api("/api/images/" + id, { data: data.slice(i, i + PIECE), last });
    if (last) { keepUrl(r.id, Promise.resolve(url)); return r.id; }
  }
}

const imagesIn = data => [...(data && data.files || [])].filter(f => f.type.startsWith("image/"));
let seq = 0;

// The images of the message being written: { key, id }, without id while they go to teia. first() and keep(ids) read
// and write the draft.
export function useImages(first, keep, onError) {
  const now = useRef(null), [, draw] = useState(0), [over, setOver] = useState(false), gone = useRef(false);
  if (!now.current) now.current = first().map(id => ({ key: id, id }));
  const keepNow = useRef(); keepNow.current = keep;
  useEffect(() => () => { gone.current = true; }, []);
  const set = list => {
    now.current = list;
    keepNow.current(list.filter(i => i.id).map(i => i.id));
    if (!gone.current) draw(n => n + 1);
  };
  const add = files => {
    const room = MAX - now.current.length;
    if (files.length > room) onError(`Up to ${MAX} images in a message.`);
    const added = files.slice(0, Math.max(0, room)).map(file => ({ key: "new" + ++seq, file }));
    if (!added.length) return;
    set([...now.current, ...added]);
    for (const { key, file } of added) {
      upload(file).then(id => set(now.current.map(i => i.key === key ? { key, id } : i)), e => {
        set(now.current.filter(i => i.key !== key));
        onError("The image was not added: " + e.message);
      });
    }
  };
  return {
    list: now.current, over, add,
    busy: now.current.some(i => !i.id),
    put: ids => set(ids.map(id => ({ key: id, id }))),
    remove: key => set(now.current.filter(i => i.key !== key)),
    paste: e => {
      // A copy from a document brings text and a picture of it: the text is what is meant.
      const files = imagesIn(e.clipboardData);
      if (!files.length || e.clipboardData.getData("text/plain")) return;
      e.preventDefault();
      add(files);
    },
    drop: {
      onDragOver: e => { if ([...e.dataTransfer.items].some(i => i.kind === "file")) { e.preventDefault(); setOver(true); } },
      onDragLeave: e => { if (!e.currentTarget.contains(e.relatedTarget)) setOver(false); },
      onDrop: e => {
        setOver(false);
        if (!e.dataTransfer.files.length) return;
        e.preventDefault();
        const files = imagesIn(e.dataTransfer);
        if (files.length) add(files);
        else onError("Only images can be dropped here; cite a file of the project with @.");
      },
    },
  };
}

function Picture({ id }) {
  const [url, setUrl] = useState("");
  const [lost, setLost] = useState(false);
  useEffect(() => {
    if (!id) return;
    let stopped = false;
    urlOf(id).then(u => { if (!stopped) setUrl(u); }, () => { if (!stopped) setLost(true); });
    return () => { stopped = true; };
  }, [id]);
  return lost ? html`<span class="image-gone">image not available</span>` : url ? html`<img src=${url} alt="" />` : null;
}

export function ImagePicks({ list, onRemove }) {
  if (!list.length) return null;
  return html`<div class="image-picks" role="group" aria-label="Images of the message">
    ${list.map(i => html`<div key=${i.key} class=${"image-thumb" + (i.id ? "" : " waiting")}>
      <${Picture} id=${i.id} />
      <button type="button" class="image-remove" aria-label="Remove image" title="Remove image" onClick=${() => onRemove(i.key)}>×</button>
    </div>`)}
  </div>`;
}

// Those of a message sent; a click opens one over the page.
export function Pictures({ ids }) {
  const [full, setFull] = useState("");
  const dialog = useRef();
  useBack(!!full, () => dialog.current.close());
  useEffect(() => { if (full) dialog.current.showModal(); }, [full]);
  return html`<div class="msg-images">
    ${ids.map(id => html`<button type="button" key=${id} class="image-thumb" aria-label="Open image" onClick=${() => setFull(id)}><${Picture} id=${id} /></button>`)}
    ${full && html`<dialog ref=${dialog} class="image-full" aria-label="Image" onClose=${() => setFull("")}
      onClick=${() => dialog.current.close()} onKeyDown=${e => { if (e.key === "Escape") e.stopPropagation(); }}><${Picture} id=${full} /></dialog>`}
  </div>`;
}

export function AttachButton({ onFiles }) {
  const picker = useRef();
  return html`<button type="button" class="attach-btn" aria-label="Add images" title="Add images (or paste them)" onClick=${() => picker.current.click()}>
      <${Svg} name="image" size=${15} />
    </button>
    <input ref=${picker} type="file" accept="image/*" multiple hidden onChange=${e => { onFiles([...e.target.files]); e.target.value = ""; }} />`;
}
