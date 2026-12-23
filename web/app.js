// Matrix browser client: connects with matrix.js, decodes with WebCodecs, sends keyboard and pointer input.
import { MatrixSession, Identity, Input } from './matrix.js';
import { codeToUsage, Usage } from './keys.js';

const $ = (id) => document.getElementById(id);
const canvas = $('screen'), statusEl = $('status'), message = $('message');
const ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });

const CODECS = {
  hevc422: 'hev1.4.10.L123.B0',     // HEVC Main 4:2:2 10
  hevc: 'hev1.1.6.L123.B0',         // HEVC Main
  h264: 'avc1.64002A',              // H.264 High, level 4.2
};

let display = null;                                // id of the display being shown; null is the target's first
let session = null, target = null, targets = [], stream = null, decoder = null, paired = false, buttonsDown = 0;
let controlling = false, controlEpoch = 0 /* counts every change of control, reconnect and target switch */, needKeyframe = true, clockOffset = null, bestRtt = Infinity;
let framesShown = 0, latencySum = 0, latencyCount = 0, pendingPaste = null, noVideo = false, noSignal = false, lastCodecs = [];
const held = new Set();
let holder = null, me = null;                      // clientId of whoever has control of the target, and our own

/** Show a message instead of the picture. Text only, never parsed as HTML: `body` may hold text from
 *  a server (an error's reason), and a server is not trusted with this page. Spans in backticks are
 *  shown as code. */
function show(title, body) {
  const h = document.createElement('h1'); h.textContent = title;
  const p = document.createElement('p');
  String(body).split('`').forEach((part, i) => {
    if (i % 2) { const c = document.createElement('code'); c.textContent = part; p.append(c); } else p.append(part);
  });
  message.replaceChildren(h, p); message.hidden = false; canvas.hidden = true;
}
function setStatus(text) { statusEl.textContent = text; }
function toast(text, actionLabel, action) {
  const t = $('toast'); t.textContent = text; t.hidden = false;
  if (actionLabel) { const b = document.createElement('button'); b.textContent = actionLabel; b.onclick = () => { action(); t.hidden = true; }; t.append(b); }
  clearTimeout(toast.timer); toast.timer = setTimeout(() => { t.hidden = true; }, 6000);
}

async function supportedCodecs() {
  if (!('VideoDecoder' in window)) return [];
  const out = [];
  for (const [name, codec] of Object.entries(CODECS)) {
    try { if ((await VideoDecoder.isConfigSupported({ codec, optimizeForLatency: true })).supported) out.push(name); } catch { /* unsupported */ }
  }
  return out;
}

async function loadIdentity() {
  // A generation-1 identity (an X25519 JWK) is replaced: servers refuse it, and this browser pairs
  // again. It is kept aside, not dropped. Anything else that does not load is an error: quietly
  // becoming a different device would unpair this browser from everything.
  const saved = localStorage.getItem('matrix.identity');
  if (saved) {
    const o = JSON.parse(saved);
    if (o?.v === 2) return Identity.fromJSON(o);
    if (o?.kty !== 'OKP' || o?.crv !== 'X25519') throw new Error('the identity stored in this browser is not one Matrix knows');
    localStorage.setItem('matrix.identity.gen1', saved);
  }
  const id = await Identity.generate();
  localStorage.setItem('matrix.identity', JSON.stringify(id.toJSON()));
  return id;
}

/** Read pairing details from the URL fragment (first visit) or from storage (later visits). */
function loadServer() {
  const hash = new URLSearchParams(location.hash.slice(1));
  if (hash.get('pk')) {
    const scheme = location.protocol === 'https:' ? 'wss' : 'ws';
    // Through a relay, the page and the WebSocket share the relay's origin and the room names the server.
    // Both come from a link anyone can send, and end up in the URL this page connects to: a room is a
    // hex hash and a port is a number, and anything else is refused rather than passed on.
    const relay = hash.get('relay'), port = hash.get('ws');
    if ((relay !== null && !/^[0-9a-f]{32}$/.test(relay)) || (port !== null && !/^[0-9]{1,5}$/.test(port))) return { server: null, token: null, invalid: true };
    const url = relay ? `${scheme}://${location.host}/v1/client/${relay}`
      : `${scheme}://${location.hostname}:${port || location.port}/`;
    const server = { url, serverKey: hash.get('pk') };
    history.replaceState(null, '', location.pathname);       // keep the token out of the address bar and history
    // Until pairing has succeeded, keep the link's details for this tab so a retry or reload can still pair.
    sessionStorage.setItem('matrix.pending', JSON.stringify({ server, token: hash.get('token') }));
  }
  const pending = sessionStorage.getItem('matrix.pending');
  if (pending) return JSON.parse(pending);
  const saved = localStorage.getItem('matrix.server');
  const server = saved ? JSON.parse(saved) : null;
  // Saved under generation 1 (a 64-digit X25519 key): that server no longer has the key, so pair again.
  if (server && !/^[0-9a-f]{96}$/i.test(server.serverKey ?? '')) { localStorage.removeItem('matrix.server'); return { server: null, token: null }; }
  return { server, token: null };
}

async function start() {
  if (!window.isSecureContext || !crypto.subtle) {
    show('This page needs a secure connection', 'Browsers only allow the cryptography and video decoding Matrix uses on `https://` pages or on `localhost`. Start the server with a TLS certificate and open the `https://` link it prints.');
    setStatus('Not available'); return;
  }
  const { server, token, invalid } = loadServer();
  if (invalid) {
    show('That pairing link is not valid', 'Open the pairing link from `matrix-server` again.');
    setStatus('Not paired'); return;
  }
  if (!server) {
    show('Not paired yet', 'Open the pairing link printed by `matrix-server`. It carries the server\'s key and a one-time token; after the first visit this page remembers the server.');
    setStatus('Not paired'); return;
  }
  const codecs = await supportedCodecs();
  let identity;
  try { identity = await loadIdentity(); } catch (e) {
    console.error(e);
    show('Cannot load this browser\'s identity', 'The key Matrix keeps in this browser\'s storage could not be read. Clear this site\'s data to make a new one, then pair again.');
    setStatus('Identity unreadable'); return;
  }
  connect(server, token, identity, codecs);
}

function connect(server, token, identity, codecs) {
  setStatus('Connecting…');
  try {
    session = new MatrixSession({ url: server.url, identity, serverKey: server.serverKey, pairToken: token, name: navigator.platform || 'browser', kind: 'web' });
  } catch (e) {
    sessionStorage.removeItem('matrix.pending');
    show('That pairing link is not valid', 'Open the pairing link from `matrix-server` again: it must carry the server\'s key.');
    setStatus('Not paired'); return;
  }
  session.onControl = onControl;
  session.onVideo = onVideo;
  session.onAudio = onAudio;
  session.onClose = (reason) => {
    setStatus(`Disconnected: ${reason}`);
    controlling = false; controlEpoch++; updateButtons();
    if (audioCtx) { try { audioDecoder?.close(); } catch { /* closed */ } audioCtx.close(); audioCtx = null; audioDecoder = null; audioStream = null; $('audio').classList.remove('active'); }
    if (/unauthorized|pinned/.test(reason)) {
      sessionStorage.removeItem('matrix.pending');
      show('Cannot connect', `${reason.replaceAll('`', "'")}. Ask for a new pairing link.`); return;
    }
    // The token is only spent once the server has welcomed us; until then a retry still needs it.
    setTimeout(() => connect(server, paired ? null : token, identity, codecs), 2000);
  };
  session.connect().then((welcome) => {
    localStorage.setItem('matrix.server', JSON.stringify(server));
    sessionStorage.removeItem('matrix.pending'); paired = true;
    targets = welcome.targets;
    const features = welcome.features ?? [];
    takesRate = features.includes('view.rate');
    takesCharacters = features.includes('input.keychar');
    layouts = features.includes('layout.set') ? welcome.layouts ?? [] : [];
    takesQuality = features.includes('view.quality'); askedQuality.clear();
    takesMode = features.includes('display.mode');
    me = welcome.clientId;
    const sel = $('targets');
    sel.replaceChildren(...targets.map((t) => new Option(t.name, t.tid)));
    sel.hidden = targets.length < 2;
    sel.onchange = () => select(targets.find((t) => t.tid === Number(sel.value)), codecs);
    if (!targets.length) { show('No targets', 'The server has no targets configured for this client.'); return; }
    // After a reconnect, stay on the target that was being worked on.
    const previous = target && targets.find((t) => t.id === target.id);
    if (previous) sel.value = previous.tid;
    target = null;                                    // the old session's subscriptions went with it
    select(previous ?? targets[0], codecs);
    session.sendControl({ t: 'ping', id: 1, ts: performance.now() * 1000 });
  }).catch(() => { /* onClose reports it */ });
}

function select(t, codecs) {
  if (target) {
    // Leave the old target tidy: nothing held down on it, and free for others to control.
    if (controlling) { releaseAll(); session.sendControl({ t: 'control.release', tid: target.tid }); }
    session.sendControl({ t: 'unsubscribe', tid: target.tid });
  }
  stopAudio();                                      // while `target` still names the one the sound belongs to
  pendingPaste = null;
  // Its last picture goes too: showing one machine while typing into another would be dangerous.
  ctx.fillStyle = '#000'; ctx.fillRect(0, 0, canvas.width, canvas.height);
  holder = t.controller ?? null;
  target = t; controlling = false; controlEpoch++; stream = null; display = null;
  for (const id of ['control', 'paste', 'keys', 'lock']) $(id).hidden = !!t.viewOnly;
  $('fullscreen').hidden = false;
  showTarget(t);
  updateButtons();
  if (!codecs.length) {
    // No usable decoder: keep the (black) screen so keyboard, pointer and paste still work.
    canvas.hidden = false; message.hidden = true; noVideo = true;
    setStatus(`${t.name}: this browser cannot decode HEVC or H.264, so there is no picture; input still works`);
    return;
  }
  noVideo = false; lastCodecs = codecs;
  // A new subscription (another target, or a reconnect): it runs, and pauses again if still hidden.
  clearTimeout(pauseTimer); pauseTimer = null; paused = false;
  subscribe();
  if (document.hidden) schedulePause();
}

// ---- a picture nobody can see is not streamed ----
// A tab in the background (or a minimised window, or a screen that has gone to sleep) would keep
// the server capturing and encoding, and this page decoding, every frame for nothing. A while after
// the page is hidden its stream is given up, and asked for again as soon as it is shown; the last
// picture stays on the canvas meanwhile. The wait keeps a quick look at another tab cheap.
const PAUSE_AFTER_MS = 3000;
let paused = false, pauseTimer = null;
function schedulePause() {
  if (!pauseTimer && !paused) pauseTimer = setTimeout(pauseVideo, PAUSE_AFTER_MS);
}
function pauseVideo() {
  pauseTimer = null;
  if (paused || !document.hidden || !target || noVideo) return;
  paused = true;
  session?.sendControl({ t: 'unsubscribe', tid: target.tid });
  stream = null;                                    // frames still in flight are for a stream that is over
}
function resumeVideo() {
  clearTimeout(pauseTimer); pauseTimer = null;
  if (!paused) return;
  paused = false;
  if (target && !noVideo) subscribe();
}

// ---- a picture only looked at gets fewer frames ----
// While another window has the keyboard the picture is only being looked at, and 30 frames a
// second are plenty for that: the server encodes, the network carries and this page decodes half
// as many. Every frame again as soon as this page is worked in. Servers that say so in their
// welcome take the request; older ones are not asked.
const LOOKING_FPS = 30;
let takesRate = false, askedRate;
function updateRate() {
  if (!takesRate || !target || paused || noVideo) return;
  const most = [document.hasFocus() ? null : LOOKING_FPS, quality.fps].filter(Boolean);
  const wanted = most.length ? Math.min(...most) : null;
  if (wanted === askedRate) return;
  askedRate = wanted;
  session?.sendControl({ t: 'view.rate', tid: target.tid, maxFps: wanted });
}
window.addEventListener('focus', updateRate);
window.addEventListener('blur', updateRate);

/** Ask for the picture of the display chosen (the target's first, unless another was picked). */
function subscribe() {
  if (paused) return;                               // asked for again when the page is shown
  // Quality and resolution first, so that the stream starts as it is wanted.
  if (takesQuality && (presetOf(quality) !== 'automatic' || askedQuality.has(target.tid))) sendQuality();
  applyMode();
  const m = { t: 'subscribe', tid: target.tid, codecs: lastCodecs };
  if (display !== null) m.display = display;
  session?.sendControl(m);
  askedRate = undefined;                            // a fresh subscription: say again what it is worth
  updateRate();
}

// ---- picture quality, and the resolution of the target's own display ----
// Nothing chosen is automatic: full size, less while the connection is slow. The choice is kept in
// this browser, except a resolution picked from the list, which lasts as long as the page.
const PRESETS = {
  automatic: { name: 'Automatic', note: 'Full size, reduced while the connection is slow.', quality: {} },
  sharp: { name: 'Sharpest', note: 'Always full size. A slow connection drops frames instead.', quality: { fixedSize: true } },
  smooth: { name: 'Smoothest', note: 'Up to 720 lines, so that movement keeps up.', quality: { height: 720 } },
  low: { name: 'Low data', note: 'Up to 720 lines, 30 frames and 4 Mbit a second.', quality: { height: 720, bitrate: 4e6, fps: 30 } },
};
const HEIGHTS = [2160, 1440, 1080, 720, 540], BITRATES = [20e6, 10e6, 5e6, 2e6], RATES = [60, 30, 15];
let takesQuality = false, takesMode = false;
const askedQuality = new Set();                    // tids this connection has asked a quality of
let quality = loadQuality();
const modeWishes = new Map();                      // `target/display` → a mode, chosen from the list
let matchWindow = localStorage.getItem('matrix.matchWindow') === 'yes';

function loadQuality() {
  let q = {};
  try { q = JSON.parse(localStorage.getItem('matrix.quality')) ?? {}; } catch { /* not ours */ }
  const number = (v) => (Number.isFinite(v) && v > 0 ? v : undefined);
  return { height: number(q.height), bitrate: number(q.bitrate), fps: number(q.fps), fixedSize: q.fixedSize === true || undefined };
}
const presetOf = (q) => Object.keys(PRESETS).find((k) => ['height', 'bitrate', 'fps', 'fixedSize'].every((f) => PRESETS[k].quality[f] === q[f]));

function sendQuality() {
  askedQuality.add(target.tid);
  const { height, bitrate, fixedSize } = quality;   // what is undefined is left out of the message
  session?.sendControl({ t: 'view.quality', tid: target.tid, height, bitrate, fixedSize });
}
/** Asking again for the quality already in use has the server try the best of it at once. */
function setQuality(q) {
  quality = q;
  localStorage.setItem('matrix.quality', JSON.stringify(q));
  if (target && takesQuality) { sendQuality(); updateRate(); }
  showPicture();
}

const shownDisplay = () => (target?.displays ?? []).find((d) => d.id === display) ?? target?.displays?.[0];
const wishKey = () => `${target.id}/${shownDisplay()?.id}`;
const modeName = (m) => `${m.width} × ${m.height}`;
const sameMode = (a, b) => !!a && !!b && a.width === b.width && a.height === b.height && !a.hidpi === !b.hidpi;
/** The mode whose size and shape are nearest to the space the picture has. */
function nearestMode(modes, width, height) {
  if (!(width > 0 && height > 0)) return undefined;
  const distance = (m) => Math.abs(Math.log(m.width / width)) + Math.abs(Math.log(m.height / height));
  return [...modes].sort((a, b) => distance(a) - distance(b))[0];
}
function applyMode() {
  const d = shownDisplay();
  // Someone else at work there must not have the screen change under them.
  if (!takesMode || !d?.modes?.length || target.viewOnly || paused || (holder && !controlling)) return;
  const space = document.querySelector('main');
  const mode = modeWishes.get(wishKey()) ?? (matchWindow ? nearestMode(d.modes, space.clientWidth, space.clientHeight) : undefined);
  if (mode && !sameMode(mode, d.mode)) session?.sendControl({ t: 'display.mode', tid: target.tid, display: d.id, mode });
}
// A display takes a moment to change: only once the window has settled.
let resizeTimer = null;
new ResizeObserver(() => {
  clearTimeout(resizeTimer);
  if (matchWindow) resizeTimer = setTimeout(() => { if (target && matchWindow && !modeWishes.has(wishKey())) applyMode(); }, 1000);
}).observe(document.querySelector('main'));

/** Fill a list, unless it is being chosen from. */
function fill(id, options, value) {
  const sel = $(id);
  if (document.activeElement === sel && sel.dataset.filled === JSON.stringify(options)) { sel.value = value; return; }
  sel.replaceChildren(...options.map(([name, v]) => new Option(name, v)));
  sel.dataset.filled = JSON.stringify(options); sel.value = value;
}
function showPicture() {
  const d = shownDisplay(), video = d ? d.video : target?.video;
  const modes = takesMode && !target?.viewOnly ? d?.modes ?? [] : [];
  $('picture').hidden = !target || !(takesQuality || modes.length);
  if ($('picture').hidden) return;
  $('reduced').hidden = !stream?.reduced;
  if (stream?.reduced) $('reduced').firstElementChild.textContent = `Reduced to ${stream.width} × ${stream.height} while the connection is slow. It goes back by itself.`;
  const preset = presetOf(quality) ?? 'custom';
  fill('preset', [...Object.entries(PRESETS).map(([k, p]) => [p.name, k]), ...(preset === 'custom' ? [['Custom', 'custom']] : [])], preset);
  $('presetNote').textContent = PRESETS[preset]?.note ?? 'As set below.';
  const listed = (all, chosen, name) => [...new Set([...all, ...(chosen ? [chosen] : [])])].sort((a, b) => b - a).map((v) => [name(v), String(v)]);
  const even = (v) => Math.round(v) & ~1;
  const sized = (h) => { if (!video) return `${h} lines`; const share = Math.min(1, h / video.height); return `${even(video.width * share)} × ${even(video.height * share)}`; };
  fill('height', [[video ? `Full size (${video.width} × ${video.height})` : 'Full size', ''], ...listed(HEIGHTS.filter((h) => !video || h < video.height), quality.height, sized)], String(quality.height ?? ''));
  fill('bitrate', [['Automatic', ''], ...listed(BITRATES, quality.bitrate, (b) => `Up to ${b / 1e6} Mbit/s`)], String(quality.bitrate ?? ''));
  fill('fps', [['Automatic', ''], ...listed(RATES, quality.fps, (f) => `Up to ${f} fps`)], String(quality.fps ?? ''));
  $('keepSize').checked = !!quality.fixedSize;
  for (const li of document.querySelectorAll('#picture .mode')) li.hidden = !modes.length;
  if (modes.length) {
    const wish = modeWishes.get(wishKey());
    const i = wish ? modes.findIndex((m) => sameMode(m, wish)) : -1;
    const sharp = modes.some((m) => m.hidpi);
    fill('mode', [['Its own resolution', ''], ['Match this window', 'match'], ...modes.map((m, n) => [modeName(m) + (sharp && !m.hidpi ? ' (low resolution)' : ''), String(n)])],
      i >= 0 ? String(i) : matchWindow ? 'match' : '');
  }
}
$('preset').onchange = () => { const p = PRESETS[$('preset').value]; if (p) setQuality({ ...p.quality }); };
for (const [id, field] of [['height', 'height'], ['bitrate', 'bitrate'], ['fps', 'fps']]) $(id).onchange = () => setQuality({ ...quality, [field]: Number($(id).value) || undefined });
$('keepSize').onchange = () => setQuality({ ...quality, fixedSize: $('keepSize').checked || undefined });
$('retry').onclick = () => setQuality(quality);
$('mode').onchange = () => {
  const v = $('mode').value, d = shownDisplay();
  if (!d) return;
  matchWindow = v === 'match';
  localStorage.setItem('matrix.matchWindow', matchWindow ? 'yes' : 'no');
  if (v === '' || v === 'match') modeWishes.delete(wishKey()); else modeWishes.set(wishKey(), d.modes[Number(v)]);
  if (holder && !controlling) toast('Someone else is in control: the resolution is theirs to choose');
  else if (v === '') session?.sendControl({ t: 'display.mode', tid: target.tid, display: d.id });
  else applyMode();
};

/** Show what the target offers and what state it is in: its displays, buttons that will work, whether it is recorded. */
function showTarget(t) {
  const displays = t.displays ?? [];
  if (display !== null && !displays.some((d) => d.id === display)) display = null;
  const shown = displays.find((d) => d.id === display) ?? displays[0] ?? t;
  noSignal = !shown.video;
  const sel = $('displays');
  sel.replaceChildren(...displays.map((d) => new Option(d.recording ? `${d.name} ●` : d.name, d.id)));
  if (displays.length) sel.value = shown.id;
  sel.hidden = displays.length < 2;
  $('clip').hidden = !t.daemon;                     // exact clipboard transfer only works with the daemon on the target
  $('audio').hidden = !t.audio;
  const menu = (cls, on) => { for (const li of document.querySelectorAll(`#machine .${cls}`)) li.hidden = !on; };
  const power = !!t.power && !t.viewOnly, wake = !!t.wake && !t.viewOnly, record = !!t.canRecord;
  menu('power', power); menu('cycling', !!t.powerStep && !t.viewOnly); menu('wake', wake); menu('record', record); menu('divide', power && (wake || record));
  $('machine').hidden = !(power || wake || record);
  showLayout(t);
  showPicture();
  $('record').textContent = t.recording ? 'Stop recording' : 'Start recording';
  $('rec').hidden = !t.recording;                   // everyone watching sees it, whoever started it
  if (t.powerStep) setStatus(`${t.name}: power cycle, ${{ off: 'switching off', wait: 'waiting', on: 'switching on' }[t.powerStep] ?? t.powerStep}…`);
  else if (noSignal) setStatus(`${t.name}: no signal`);
}

// Another display of the same target: the same as subscribing again, and its last picture must not linger.
$('displays').onchange = () => {
  display = $('displays').value;
  stream = null;
  ctx.fillStyle = '#000'; ctx.fillRect(0, 0, canvas.width, canvas.height);
  showTarget(target);
  if (!noVideo) subscribe();
};

function onControl(m) {
  switch (m.t) {
    case 'stream':
      if (!target || m.tid !== target.tid) break;
      if (paused) break;                            // the answer to a subscription given up since
      stream = m; needKeyframe = true;
      // Setting the size clears the canvas: only when it changed, so a resumed picture does not blink.
      if (canvas.width !== m.width || canvas.height !== m.height) { canvas.width = m.width; canvas.height = m.height; }
      canvas.hidden = false; message.hidden = true;
      newDecoder();
      showPicture();
      break;
    case 'control':
      if (target && m.tid === target.tid) { holder = m.holder ?? null; if (controlling !== m.you) controlEpoch++; controlling = m.you; updateButtons(); if (m.you) applyMode(); }
      break;
    case 'target': {
      const i = targets.findIndex((t) => t.tid === m.tid);
      if (i >= 0) targets[i] = m;
    }
      if (target && m.tid === target.tid) { target = m; showTarget(m); }
      break;
    case 'pong':
      // Server clock minus local clock, assuming the round trip is symmetric.
      // Only quick exchanges are believed: a reply queued behind a large frame would skew the estimate.
      { const rtt = performance.now() * 1000 - m.ts;
        if (clockOffset === null || rtt <= bestRtt * 1.25) { clockOffset = m.st - (m.ts + rtt / 2); bestRtt = Math.min(bestRtt, rtt); }
        bestRtt *= 1.02; }
      break;
    case 'paste.result':
      onPasteResult(m); break;
    case 'clipboard': {
      if (!controlling || !target || m.tid !== target.tid) break;   // never overwrite the local clipboard from a target we are only watching
      // Offered, not written: the target is not trusted with this computer's clipboard (software on
      // it could swap a command or an address copied here). Copy puts it there.
      const epoch = controlEpoch;
      const preview = m.text.replaceAll('\n', ' ⏎ ').slice(0, 80) + (m.text.length > 80 ? '…' : '');
      toast(`The target copied ${m.text.length} characters: ${preview}`, 'Copy', () => {      // clicked later: control may have moved on since
        if (controlling && epoch === controlEpoch) navigator.clipboard?.writeText(m.text); else setTimeout(() => toast('Not copied: control of that target was lost'));   // after the click hides this toast
      });
      break;
    }
    case 'audio':
      audioStream = m.stream; break;
    case 'error':
      pendingPaste = null;
      toast(m.message.charAt(0).toUpperCase() + m.message.slice(1));
      if (m.code === 'no_audio') stopAudio();
      // Not asked for again by itself: it would fail the same way each time.
      if (m.code === 'display_mode' && target) { modeWishes.delete(wishKey()); showPicture(); }
      // No picture yet (no signal, or the server is waiting for camera access): keep asking.
      if (m.code === 'no_signal' && target) {
        const t = target;
        setTimeout(() => { if (target?.tid === t.tid && !stream) subscribe(); }, 2000);
      }
      break;
  }
}

/** Replace the decoder. After an error a VideoDecoder is closed for good, so recovery always starts a new one. */
function newDecoder() {
  decoding = 0;
  if (decoder && decoder.state !== 'closed') decoder.close();
  needKeyframe = true;
  const mine = new VideoDecoder({
    output: paint,
    error: (e) => {
      if (decoder !== mine) return;                 // an old decoder failing late is of no interest
      console.warn('video decoder failed', e);
      newDecoder();
      askKeyframe();
    },
  });
  decoder = mine;
  if (stream) decoder.configure({ codec: CODECS[stream.codec], optimizeForLatency: true });
}

let decoding = 0;                                  // when the decoder produced its first picture since it was last set up; 0 before
let keyframeAskedAt = 0;
function askKeyframe() {
  keyframeAskedAt = performance.now();
  if (target) session?.sendControl({ t: 'keyframe', tid: target.tid });
}

function resetDecoder() {
  decoding = 0;
  if (!decoder || decoder.state === 'closed') { newDecoder(); return; }
  if (!stream) return;
  if (decoder.state === 'configured') decoder.reset();
  decoder.configure({ codec: CODECS[stream.codec], optimizeForLatency: true });
}

function onVideo(f) {
  if (!decoder || !stream || f.stream !== stream.stream || decoder.state !== 'configured') return;
  if (needKeyframe && !f.keyframe) {
    // Asked for one already, but older servers ignore a request that comes too soon after another.
    if (performance.now() - keyframeAskedAt > 1000) askKeyframe();
    return;
  }
  needKeyframe = false;
  // If decoding falls behind, skip ahead: drop what is queued and restart from a fresh keyframe.
  // One that has yet to produce its first picture is only starting: on a busy computer that takes a
  // moment, and starting it again would take as long again. Then it gets a second to catch up.
  if (decoder.decodeQueueSize > (decoding && performance.now() - decoding > 1000 ? 4 : 60)) { needKeyframe = true; resetDecoder(); askKeyframe(); return; }
  decoder.decode(new EncodedVideoChunk({ type: f.keyframe ? 'key' : 'delta', timestamp: f.ptsMicros, data: f.data }));
}

function paint(frame) {
  decoding ||= performance.now();
  noSignal = false;                                  // a picture is the best evidence there is
  ctx.drawImage(frame, 0, 0, canvas.width, canvas.height);
  if (clockOffset !== null) { latencySum += (performance.now() * 1000 + clockOffset - frame.timestamp) / 1000; latencyCount++; }
  frame.close();
  framesShown++;
}

setInterval(() => {
  if (!target) return;
  session?.sendControl({ t: 'ping', id: 1, ts: performance.now() * 1000 });      // always: it keeps the latency clock honest
  if (paused) { setStatus(`${target.name}: paused while this page is hidden`); return; }
  if (noSignal) { setStatus(`${target.name}: no signal`); return; }
  if (!stream) return;
  const ms = latencyCount ? (latencySum / latencyCount).toFixed(1) + ' ms' : '';
  setStatus(`${target.name}: ${stream.codec} ${stream.width}×${stream.height}${stream.reduced ? ' (reduced)' : ''}, ${framesShown} fps ${ms}`);
  framesShown = 0; latencySum = 0; latencyCount = 0;
}, 1000);

// ---- sound ----

let audioCtx = null, audioDecoder = null, playAt = 0, audioStream = null, catchingUp = false;
const audioStats = { packets: 0, played: 0, dropped: 0 };
window.matrixAudioStats = audioStats;                 // for the smoke test

function stopAudio() {
  if (!audioCtx) return;
  if (target) session?.sendControl({ t: 'audio.unsubscribe', tid: target.tid });
  try { audioDecoder?.close(); } catch { /* already closed */ }
  audioCtx.close(); audioCtx = null; audioDecoder = null; audioStream = null;
  $('audio').classList.remove('active');
}

function startAudio() {
  if (!('AudioDecoder' in window)) { toast('This browser cannot decode the audio'); return; }
  audioCtx = new AudioContext({ sampleRate: 48000, latencyHint: 'interactive' });
  playAt = 0;
  audioDecoder = new AudioDecoder({
    output: (data) => {
      // Schedule each 20 ms block right after the previous one, with a small cushion against jitter.
      const buffer = audioCtx.createBuffer(data.numberOfChannels, data.numberOfFrames, data.sampleRate);
      for (let ch = 0; ch < data.numberOfChannels; ch++) data.copyTo(buffer.getChannelData(ch), { planeIndex: ch, format: 'f32-planar' });
      data.close();
      const now = audioCtx.currentTime;
      if (playAt < now + 0.01) playAt = now + 0.04;                           // starting, or ran dry: re-establish the cushion
      // More than about 120 ms queued means we fell behind. Skip blocks until only the cushion is
      // left, so sound returns to being in step with the picture instead of staying late.
      if (playAt > now + 0.12) catchingUp = true;
      if (catchingUp && playAt <= now + 0.04) catchingUp = false;
      if (catchingUp) { audioStats.dropped++; return; }
      const node = audioCtx.createBufferSource();
      node.buffer = buffer; node.connect(audioCtx.destination); node.start(playAt);
      playAt += buffer.duration; audioStats.played++;
    },
    error: (e) => { console.warn('audio decoder failed', e); stopAudio(); },
  });
  audioDecoder.configure({ codec: 'opus', sampleRate: 48000, numberOfChannels: 2 });
  session.sendControl({ t: 'audio.subscribe', tid: target.tid });
  $('audio').classList.add('active');
}

// Browsers only start audio output from a user action, which is what this click is.
$('audio').onclick = () => { if (audioCtx) stopAudio(); else startAudio(); };

function onAudio(p) {
  if (p.stream !== audioStream) return;             // a stream being torn down may still have packets in flight
  audioStats.packets++;
  if (!audioDecoder || audioDecoder.state !== 'configured') return;
  audioDecoder.decode(new EncodedAudioChunk({ type: 'key', timestamp: p.ptsMicros, data: p.data }));
}

// ---- input ----

const send = (bytes) => { if (controlling && session) session.sendInput(bytes); };
function releaseAll() { held.clear(); buttonsDown = 0; waitingDead = 0; if (target) send(Input.releaseAll(target.tid)); }

function updateButtons() {
  const b = $('control');
  b.textContent = controlling ? 'Release control' : 'Take control';
  b.classList.toggle('active', controlling);
  canvas.classList.toggle('controlling', controlling);
}
/** Ask for control unless it is ours. Someone else's is only taken after asking; false if it is to stay theirs. */
function takeControl() {
  if (controlling) return true;
  const theirs = holder !== null && holder !== me;
  if (theirs && !confirm(`Someone else is controlling ${target.name}. Take control from them?`)) return false;
  session.sendControl({ t: 'control.request', tid: target.tid, force: theirs });
  return true;
}
$('control').onclick = () => {
  if (!target) return;
  if (controlling) { releaseAll(); session.sendControl({ t: 'control.release', tid: target.tid }); }
  else takeControl();
  canvas.focus();
};

// ---- keyboards that differ ----
// A key's place says little when the two keyboards are laid out differently: a German Z is where a
// US target has Y. Servers that can take it are told which character each key stands for here, and
// find it on the target's own layout.
let takesCharacters = false, layouts = [], keyMap = null, waitingDead = 0;
const byPosition = () => $('positions').checked;
$('positions').checked = localStorage.getItem('matrix.keys') === 'positions';
$('positions').onchange = () => { releaseAll(); localStorage.setItem('matrix.keys', byPosition() ? 'positions' : 'characters'); $('keys').open = false; canvas.focus(); };
// What each key gives without Shift; not every browser says.
const readKeyMap = () => navigator.keyboard?.getLayoutMap?.().then((m) => { keyMap = m; }, () => { keyMap = null; });
readKeyMap();
window.addEventListener('focus', readKeyMap);      // the person may have switched layouts elsewhere

const codePoint = (s) => (s && [...s].length === 1 ? s.codePointAt(0) : 0);
/** The events for a key going down. */
function keyEvents(e, usage) {
  const tid = target.tid, plain = Input.keyDown(tid, usage);
  if (!takesCharacters || byPosition() || e.code.startsWith('Numpad') || usage >= 0xe0) return [plain];
  if (e.key === 'Dead') {
    // Which accent it is, only the key map says, and only for the key by itself.
    const accent = e.shiftKey || e.altKey ? 0 : codePoint(keyMap?.get(e.code));
    if (accent) return [Input.keyChar(tid, usage, accent, 0, true)];
    waitingDead = usage;                            // the next key shows whether this browser puts the two together
    return [];
  }
  const char = codePoint(e.key), dead = waitingDead;
  waitingDead = 0;
  const before = dead && e.key.normalize('NFD').length === 1 ? [Input.keyDown(tid, dead), Input.keyUp(tid, dead)] : [];
  if (!char) return [...before, plain];
  const base = codePoint(keyMap?.get(e.code)) || codePoint(e.key.toLowerCase());
  return [...before, Input.keyChar(tid, usage, char, base, false)];
}

const layoutNames = { us: 'US', uk: 'British', 'uk-windows': 'British (Windows)', de: 'German', fr: 'French (Windows)', 'fr-linux': 'French (Linux)' };
const layoutName = (n) => layoutNames[n] ?? (n.startsWith('mac:')
  ? `${n.slice(4).replaceAll('-', ' ').replace(/([a-z])([A-Z])/g, '$1 $2')} (Mac)` : n.split('/').pop());
function showLayout(t) {
  const detected = t.layoutSource === 'detected', sel = $('layout');
  $('layoutRow').hidden = !!t.viewOnly || (!detected && !layouts.length);
  $('positionsRow').hidden = !!t.viewOnly || !takesCharacters;
  if (document.activeElement === sel && !detected) return;                       // not while it is being chosen from
  // The first choice is what holds while nobody has chosen.
  const first = detected ? `${t.layout} (detected)` : t.layoutSource === 'configured' ? `${layoutName(t.layout)} (configured)`
    : t.layoutSource === 'chosen' ? 'Not chosen here' : 'Not known';
  sel.replaceChildren(new Option(first, ''), ...(detected ? [] : layouts.map((n) => new Option(layoutName(n), n))));
  sel.value = t.layoutSource === 'chosen' ? t.layout : '';
  sel.disabled = detected;
}
$('layout').onchange = () => {
  const layout = $('layout').value;
  releaseAll();
  session.sendControl(layout ? { t: 'layout.set', tid: target.tid, layout } : { t: 'layout.set', tid: target.tid });
  $('keys').open = false; canvas.focus();
};

canvas.addEventListener('keydown', (e) => {
  if (!controlling) return;
  e.preventDefault();
  const usage = codeToUsage(e.code);
  if (!usage || e.repeat) return;
  held.add(usage);
  for (const event of keyEvents(e, usage)) send(event);
});
canvas.addEventListener('keyup', (e) => {
  if (!controlling) return;
  e.preventDefault();
  const usage = codeToUsage(e.code);
  if (usage) { held.delete(usage); send(Input.keyUp(target.tid, usage)); }
  // macOS browsers report no keyup for a key released while Command is held. When Command comes
  // up, release every ordinary key still marked as down, or it would repeat on the target.
  if (e.code === 'MetaLeft' || e.code === 'MetaRight') {
    for (const u of [...held]) if (u < 0xe0) { held.delete(u); send(Input.keyUp(target.tid, u)); }
  }
});
canvas.addEventListener('blur', releaseAll);
document.addEventListener('visibilitychange', () => {
  if (document.hidden) { releaseAll(); schedulePause(); } else resumeVideo();
});

function pointer(e) {
  if (document.pointerLockElement === canvas) {
    if (e.movementX || e.movementY) send(Input.mouseRel(target.tid, e.movementX, e.movementY));
    return;
  }
  // The picture is fitted inside the canvas element (object-fit: contain), so map against the picture, not the box.
  const box = canvas.getBoundingClientRect();
  const scale = Math.min(box.width / canvas.width, box.height / canvas.height) || 1;
  const w = canvas.width * scale, h = canvas.height * scale;
  const r = { left: box.left + (box.width - w) / 2, top: box.top + (box.height - h) / 2, width: w, height: h };
  const x = Math.min(Math.max((e.clientX - r.left) / r.width, 0), 1), y = Math.min(Math.max((e.clientY - r.top) / r.height, 0), 1);
  send(Input.mouseAbs(target.tid, Math.round(x * 32767), Math.round(y * 32767)));
}
canvas.addEventListener('mousemove', pointer);
canvas.addEventListener('mousedown', (e) => {
  canvas.focus();
  if (!controlling) return;
  e.preventDefault();
  pointer(e);
  buttonsDown = e.buttons & 0x1f;                                  // same bit order as the protocol
  send(Input.mouseButtons(target.tid, buttonsDown));
});
// Listen on the window: a button released outside the picture must still be released on the target.
window.addEventListener('mouseup', (e) => {
  if (!controlling || !target || buttonsDown === 0) return;
  if (e.target === canvas) pointer(e);
  buttonsDown = e.buttons & 0x1f;
  send(Input.mouseButtons(target.tid, buttonsDown));
});
canvas.addEventListener('contextmenu', (e) => e.preventDefault());
canvas.addEventListener('wheel', (e) => {
  if (!controlling) return;
  e.preventDefault();
  const scale = e.deltaMode === 1 ? 40 : 1.2;                    // lines or pixels to 1/120ths of a detent
  const clamp = (v) => Math.max(-3000, Math.min(3000, Math.round(v)));
  send(Input.wheel(target.tid, clamp(-e.deltaY * scale), clamp(e.deltaX * scale)));
}, { passive: false });

$('lock').onclick = () => { canvas.focus(); canvas.requestPointerLock(); };
// A menu closes when something else is clicked, or by Escape, as menus do.
document.addEventListener('pointerdown', (e) => { for (const d of document.querySelectorAll('details[open]')) if (!d.contains(e.target)) d.open = false; });
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') for (const d of document.querySelectorAll('details[open]')) d.open = false; });

$('fullscreen').onclick = async () => {
  await document.querySelector('main').requestFullscreen();
  // Where supported, this lets shortcuts such as Alt+Tab and the GUI key reach the page instead of the local system.
  navigator.keyboard?.lock?.().catch(() => {});
  canvas.focus();
};

const powerQuestions = {
  hold: 'Hold the power button until the machine switches off',
  reset: 'Press the reset button',
  cycle: 'Switch the machine off with the power button, then on again',
};
for (const b of document.querySelectorAll('#machine button[data-power]')) {
  b.onclick = () => {
    const action = b.dataset.power;
    $('machine').open = false;
    // Waking sends nothing to the machine's keyboard, so it needs no control of it.
    if (action === 'wake') { session.sendControl({ t: 'power', tid: target.tid, action }); toast(`Wake sent to ${target.name}`); return; }
    if (powerQuestions[action] && !confirm(`${powerQuestions[action]}?\n\n${target.name} will lose whatever it has not saved.`)) return;
    if (!takeControl()) return;
    // The server runs a power cycle to its end by itself, and only once the person has said yes.
    session.sendControl(action === 'cycle' ? { t: 'power', tid: target.tid, action, confirm: true } : { t: 'power', tid: target.tid, action });
  };
}
$('record').onclick = () => {
  $('machine').open = false;
  session.sendControl({ t: 'record', tid: target.tid, on: !target.recording });
};

for (const b of document.querySelectorAll('#keys button[data-keys]')) {
  b.onclick = () => {
    const usages = b.dataset.keys.split(',').map((k) => Usage[k]);
    for (const u of usages) send(Input.keyDown(target.tid, u));
    for (const u of usages.reverse()) send(Input.keyUp(target.tid, u));
    $('keys').open = false; canvas.focus();
    if (!controlling) toast('Take control first');
  };
}

// ---- clipboard to the target's clipboard (through the daemon) ----

$('clip').onclick = async () => {
  let text = '';
  try { text = await navigator.clipboard.readText(); } catch { toast('The browser did not allow reading the clipboard'); return; }
  if (!text) { toast('The clipboard has no text'); return; }
  if (!takeControl()) return;
  session.sendControl({ t: 'clipboard.set', tid: target.tid, text });
  toast(`Sent ${text.length} characters to the target's clipboard`);
};

// ---- paste by typing ----

$('paste').onclick = async () => {
  let text = '';
  try { text = await navigator.clipboard.readText(); } catch { /* permission denied: let the user paste into the box */ }
  $('pasteText').value = text;
  $('pasteNote').textContent = `The text is typed key by key using the target's keyboard layout, ${layoutName(target.layout)}.`;
  $('pasteDialog').returnValue = '';                 // Escape leaves it untouched, so it must not still say "go" from last time
  $('pasteDialog').showModal();
};
$('pasteDialog').addEventListener('close', () => {
  const text = $('pasteText').value;
  const go = $('pasteDialog').returnValue === 'go';
  $('pasteDialog').returnValue = '';
  if (!go || !text) return;
  if (pendingPaste) { toast('Still waiting for the previous paste'); return; }      // an answer must match its question
  pendingPaste = { tid: target.tid, text };
  window.matrixPasteRequests = (window.matrixPasteRequests ?? 0) + 1;      // for the smoke test
  session.sendControl({ t: 'paste', tid: target.tid, text, dryRun: true });      // find out what cannot be typed first
});
function onPasteResult(r) {
  if (!r.dryRun) { toast(r.cancelled ? 'Typing stopped' : `Typed ${r.typed} characters`); return; }
  if (!pendingPaste || pendingPaste.tid !== r.tid) return;
  const text = pendingPaste.text; pendingPaste = null;
  if (!target || target.tid !== r.tid) return;       // the target changed meanwhile: do not type it elsewhere
  if (r.unmappable.length && !confirm(`${r.unmappable.length} character(s) cannot be typed with the target's layout and will be skipped:\n\n${r.unmappable.join(' ')}\n\nType the rest?`)) return;
  if (!takeControl()) return;
  session.sendControl({ t: 'paste', tid: target.tid, text, dryRun: false });
}

start();
