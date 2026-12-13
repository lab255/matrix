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
    takesRate = (welcome.features ?? []).includes('view.rate');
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
  target = t; controlling = false; controlEpoch++; stream = null; display = null;
  for (const id of ['control', 'paste', 'keys', 'lock', 'fullscreen']) $(id).hidden = false;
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
  const wanted = document.hasFocus() ? null : LOOKING_FPS;
  if (wanted === askedRate) return;
  askedRate = wanted;
  session?.sendControl({ t: 'view.rate', tid: target.tid, maxFps: wanted });
}
window.addEventListener('focus', updateRate);
window.addEventListener('blur', updateRate);

/** Ask for the picture of the display chosen (the target's first, unless another was picked). */
function subscribe() {
  if (paused) return;                               // asked for again when the page is shown
  const m = { t: 'subscribe', tid: target.tid, codecs: lastCodecs };
  if (display !== null) m.display = display;
  session?.sendControl(m);
  askedRate = undefined;                            // a fresh subscription: say again what it is worth
  updateRate();
}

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
  const menu = (cls, on) => { for (const li of document.querySelectorAll(`#keys .${cls}`)) li.hidden = !on; };
  menu('power', t.power); menu('cycling', !!t.powerStep && !t.viewOnly); menu('wake', !!t.wake); menu('record', !!t.canRecord);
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
      break;
    case 'control':
      if (target && m.tid === target.tid) { if (controlling !== m.you) controlEpoch++; controlling = m.you; updateButtons(); }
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
      toast(`${m.message}`);
      if (m.code === 'no_audio') stopAudio();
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
  if (decoder && decoder.state !== 'closed') decoder.close();
  needKeyframe = true;
  const mine = new VideoDecoder({
    output: paint,
    error: (e) => {
      if (decoder !== mine) return;                 // an old decoder failing late is of no interest
      console.warn('video decoder failed', e);
      newDecoder();
      if (target) session?.sendControl({ t: 'keyframe', tid: target.tid });
    },
  });
  decoder = mine;
  if (stream) decoder.configure({ codec: CODECS[stream.codec], optimizeForLatency: true });
}

function resetDecoder() {
  if (!decoder || decoder.state === 'closed') { newDecoder(); return; }
  if (!stream) return;
  if (decoder.state === 'configured') decoder.reset();
  decoder.configure({ codec: CODECS[stream.codec], optimizeForLatency: true });
}

function onVideo(f) {
  if (!decoder || !stream || f.stream !== stream.stream || decoder.state !== 'configured') return;
  if (needKeyframe && !f.keyframe) return;
  needKeyframe = false;
  // If decoding falls behind, skip ahead: drop what is queued and restart from a fresh keyframe.
  if (decoder.decodeQueueSize > 4) { needKeyframe = true; resetDecoder(); session.sendControl({ t: 'keyframe', tid: target.tid }); return; }
  decoder.decode(new EncodedVideoChunk({ type: f.keyframe ? 'key' : 'delta', timestamp: f.ptsMicros, data: f.data }));
}

function paint(frame) {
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
  setStatus(`${target.name}: ${stream.codec} ${stream.width}×${stream.height}, ${framesShown} fps ${ms}`);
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
function releaseAll() { held.clear(); buttonsDown = 0; if (target) send(Input.releaseAll(target.tid)); }

function updateButtons() {
  const b = $('control');
  b.textContent = controlling ? 'Release control' : 'Take control';
  b.classList.toggle('active', controlling);
  canvas.classList.toggle('controlling', controlling);
}
$('control').onclick = () => {
  if (!target) return;
  if (controlling) { releaseAll(); session.sendControl({ t: 'control.release', tid: target.tid }); }
  else session.sendControl({ t: 'control.request', tid: target.tid, force: true });
  canvas.focus();
};

canvas.addEventListener('keydown', (e) => {
  if (!controlling) return;
  e.preventDefault();
  const usage = codeToUsage(e.code);
  if (!usage || e.repeat) return;
  held.add(usage); send(Input.keyDown(target.tid, usage));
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
for (const b of document.querySelectorAll('#keys button[data-power]')) {
  b.onclick = () => {
    const action = b.dataset.power;
    $('keys').open = false;
    // Waking sends nothing to the machine's keyboard, so it needs no control of it.
    if (action === 'wake') { session.sendControl({ t: 'power', tid: target.tid, action }); toast(`Wake sent to ${target.name}`); return; }
    if (powerQuestions[action] && !confirm(`${powerQuestions[action]}?\n\n${target.name} will lose whatever it has not saved.`)) return;
    if (!controlling) session.sendControl({ t: 'control.request', tid: target.tid, force: true });
    // The server runs a power cycle to its end by itself, and only once the person has said yes.
    session.sendControl(action === 'cycle' ? { t: 'power', tid: target.tid, action, confirm: true } : { t: 'power', tid: target.tid, action });
  };
}
$('record').onclick = () => {
  $('keys').open = false;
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
  if (!controlling) session.sendControl({ t: 'control.request', tid: target.tid, force: true });
  session.sendControl({ t: 'clipboard.set', tid: target.tid, text });
  toast(`Sent ${text.length} characters to the target's clipboard`);
};

// ---- paste by typing ----

$('paste').onclick = async () => {
  let text = '';
  try { text = await navigator.clipboard.readText(); } catch { /* permission denied: let the user paste into the box */ }
  $('pasteText').value = text;
  $('pasteNote').textContent = `The text is typed key by key using the target's ${target.layout.toUpperCase()} keyboard layout.`;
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
  if (!controlling) session.sendControl({ t: 'control.request', tid: target.tid, force: true });
  session.sendControl({ t: 'paste', tid: target.tid, text, dryRun: false });
}

start();
