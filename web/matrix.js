// Matrix protocol client for browsers and Node (22+). No dependencies: WebSocket and WebCrypto only.
// Implements docs/protocol.md: Noise_XX_25519_AESGCM_SHA256, records, control/input/video messages.

const subtle = globalThis.crypto.subtle;
const te = new TextEncoder(), td = new TextDecoder();
const PROLOGUE = te.encode('matrix/1');
const PROTOCOL_NAME = te.encode('Noise_XX_25519_AESGCM_SHA256');
export const MAX_PAYLOAD = 65535 - 16 - 2;
export const Channel = { control: 0, input: 1, video: 2, clipboard: 3, audio: 4 };

export const hex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
export const unhex = (s) => Uint8Array.from(s.match(/../g) ?? [], (h) => parseInt(h, 16));
const concat = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
};
const equal = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);

// ---- Noise ----

async function sha256(data) { return new Uint8Array(await subtle.digest('SHA-256', data)); }
async function hmac(key, data) {
  const k = await subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await subtle.sign('HMAC', k, data));
}
async function hkdf2(ck, ikm) {
  const temp = await hmac(ck, ikm);
  const o1 = await hmac(temp, Uint8Array.of(1));
  const o2 = await hmac(temp, concat(o1, Uint8Array.of(2)));
  return [o1, o2];
}

class Cipher {
  constructor(keyBytes) { this.keyBytes = keyBytes; this.n = 0; this.key = null; }
  nonce(n) {
    const iv = new Uint8Array(12);
    new DataView(iv.buffer).setBigUint64(4, BigInt(n), false);
    return iv;
  }
  async ready() {
    this.key ??= await subtle.importKey('raw', this.keyBytes, 'AES-GCM', false, ['encrypt', 'decrypt']);
    return this.key;
  }
  // The nonce is taken synchronously so callers can fire several encryptions without awaiting in between.
  encrypt(plaintext, ad = new Uint8Array()) {
    const iv = this.nonce(this.n++);
    return this.ready().then((k) => subtle.encrypt({ name: 'AES-GCM', iv, additionalData: ad }, k, plaintext)).then((c) => new Uint8Array(c));
  }
  decrypt(ciphertext, ad = new Uint8Array()) {
    const iv = this.nonce(this.n++);
    return this.ready().then((k) => subtle.decrypt({ name: 'AES-GCM', iv, additionalData: ad }, k, ciphertext)).then((p) => new Uint8Array(p));
  }
}

/** A long-lived X25519 identity. `jwk` round-trips through JSON for storage. */
export class Identity {
  constructor(privateKey, publicBytes, jwk) { this.privateKey = privateKey; this.publicKey = publicBytes; this.jwk = jwk; }
  static async generate() {
    const kp = await subtle.generateKey({ name: 'X25519' }, true, ['deriveBits']);
    return Identity.fromJwk(await subtle.exportKey('jwk', kp.privateKey));
  }
  static async fromJwk(jwk) {
    const priv = await subtle.importKey('jwk', jwk, { name: 'X25519' }, true, ['deriveBits']);
    const pub = Uint8Array.from(atob(jwk.x.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));
    return new Identity(priv, pub, jwk);
  }
  /** Raw 32-byte private key, as the native tools store it. Used by tests. */
  static async fromRaw(privateBytes, publicBytes) {
    const b64 = (b) => btoa(String.fromCharCode(...b)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    return Identity.fromJwk({ kty: 'OKP', crv: 'X25519', d: b64(privateBytes), x: b64(publicBytes), key_ops: ['deriveBits'], ext: true });
  }
  async dh(remotePublic) {
    const pub = await subtle.importKey('raw', remotePublic, { name: 'X25519' }, false, []);
    return new Uint8Array(await subtle.deriveBits({ name: 'X25519', public: pub }, this.privateKey, 256));
  }
}

/** Initiator side of the XX handshake. */
export class NoiseInitiator {
  constructor(identity, { ephemeral = null, prologue = PROLOGUE } = {}) {
    this.s = identity; this.fixedEphemeral = ephemeral; this.prologue = prologue;
    this.cipher = null; this.remoteStatic = null;
  }
  async init() {
    this.h = concat(PROTOCOL_NAME, new Uint8Array(32 - PROTOCOL_NAME.length));
    this.ck = this.h;
    await this.mixHash(this.prologue);
  }
  async mixHash(data) { this.h = await sha256(concat(this.h, data)); }
  async mixKey(ikm) { const [ck, k] = await hkdf2(this.ck, ikm); this.ck = ck; this.cipher = new Cipher(k); }
  async encryptAndHash(p) {
    const c = this.cipher ? await this.cipher.encrypt(p, this.h) : p;
    await this.mixHash(c); return c;
  }
  async decryptAndHash(c) {
    const p = this.cipher ? await this.cipher.decrypt(c, this.h) : c;
    await this.mixHash(c); return p;
  }
  /** -> e */
  async message1() {
    await this.init();
    this.e = this.fixedEphemeral ?? await Identity.generate();
    await this.mixHash(this.e.publicKey);
    return concat(this.e.publicKey, await this.encryptAndHash(new Uint8Array()));
  }
  /** <- e, ee, s, es */
  async read2(msg) {
    if (msg.length < 32 + 48 + 16) throw new Error('handshake message 2 is too short');
    const re = msg.subarray(0, 32); this.re = re;
    await this.mixHash(re);
    await this.mixKey(await this.e.dh(re));
    this.remoteStatic = await this.decryptAndHash(msg.subarray(32, 80));
    await this.mixKey(await this.e.dh(this.remoteStatic));
    return this.decryptAndHash(msg.subarray(80));
  }
  /** -> s, se */
  async message3() {
    const s = await this.encryptAndHash(this.s.publicKey);
    await this.mixKey(await this.s.dh(this.re));
    const payload = await this.encryptAndHash(new Uint8Array());
    const [k1, k2] = await hkdf2(this.ck, new Uint8Array());
    this.send = new Cipher(k1); this.recv = new Cipher(k2);
    return concat(s, payload);
  }
}

// ---- messages ----

export function parseLink(link) {
  const u = new URL(link.replace(/^matrix:/, 'http:'));
  const q = u.hash.length > 1 ? new URLSearchParams(u.hash.slice(1)) : u.searchParams;
  return { host: u.hostname, port: Number(u.port), path: u.pathname || '/', serverKey: q.get('pk') ?? '', token: q.get('token') ?? '', tls: q.get('tls') === '1' };
}

export function parseVideoFrame(msg) {
  if (msg.length < 16) throw new Error('short video frame');
  const v = new DataView(msg.buffer, msg.byteOffset, msg.byteLength);
  const flags = v.getUint8(14);
  return {
    stream: v.getUint16(0), seq: v.getUint32(2),
    ptsMicros: v.getUint32(6) * 4294967296 + v.getUint32(10),
    keyframe: (flags & 1) !== 0, discontinuity: (flags & 2) !== 0,
    data: msg.subarray(16),
  };
}

/** One Opus packet (20 ms, 48 kHz stereo). */
export function parseAudioPacket(msg) {
  if (msg.length < 16) throw new Error('short audio packet');
  const v = new DataView(msg.buffer, msg.byteOffset, msg.byteLength);
  return { stream: v.getUint16(0), seq: v.getUint32(2), ptsMicros: v.getUint32(6) * 4294967296 + v.getUint32(10), data: msg.subarray(16) };
}

const ev = (type, tid, size, fill) => {
  const b = new Uint8Array(3 + size), v = new DataView(b.buffer);
  v.setUint8(0, type); v.setUint16(1, tid); fill?.(v);
  return b;
};
/** Binary input events. Usages are USB HID usages; see docs/protocol.md. */
export const Input = {
  keyDown: (tid, usage) => ev(1, tid, 2, (v) => v.setUint16(3, usage)),
  keyUp: (tid, usage) => ev(2, tid, 2, (v) => v.setUint16(3, usage)),
  mouseAbs: (tid, x, y) => ev(3, tid, 4, (v) => { v.setUint16(3, x); v.setUint16(5, y); }),
  mouseRel: (tid, dx, dy) => ev(4, tid, 4, (v) => { v.setInt16(3, dx); v.setInt16(5, dy); }),
  mouseButtons: (tid, mask) => ev(5, tid, 1, (v) => v.setUint8(3, mask)),
  wheel: (tid, dy, dx) => ev(6, tid, 4, (v) => { v.setInt16(3, dy); v.setInt16(5, dx); }),
  consumer: (tid, usage, down) => ev(7, tid, 3, (v) => { v.setUint16(3, usage); v.setUint8(5, down ? 1 : 0); }),
  releaseAll: (tid) => ev(8, tid, 0),
};

// ---- session ----

/**
 * One connection to a Matrix server.
 *   const s = new MatrixSession({ url, identity, serverKey, pairToken, name, kind });
 *   s.onControl = (msg) => ...; s.onVideo = (frame) => ...; s.onClose = (reason) => ...;
 *   const welcome = await s.connect();
 */
export class MatrixSession {
  constructor({ url, identity, serverKey, pairToken = null, name = 'web', kind = 'web', WebSocketImpl = globalThis.WebSocket }) {
    Object.assign(this, { url, identity, serverKey, pairToken, name, kind, WebSocketImpl });
    this.onControl = null; this.onVideo = null; this.onAudio = null; this.onClose = null;
    this.partial = new Map();
    this.inbox = Promise.resolve();      // incoming messages are processed strictly in order
    this.outbox = Promise.resolve();     // outgoing records leave in nonce order
    this.closed = false;
  }

  connect() {
    return new Promise((resolve, reject) => {
      this.resolveWelcome = resolve; this.rejectWelcome = reject;
      const ws = new this.WebSocketImpl(this.url);
      ws.binaryType = 'arraybuffer';
      this.ws = ws;
      const noise = new NoiseInitiator(this.identity);
      let step = 0;
      ws.onopen = () => { this.inbox = this.inbox.then(async () => ws.send(await noise.message1())).catch((e) => this.fail(e)); };
      ws.onmessage = (event) => {
        const data = new Uint8Array(event.data);
        this.inbox = this.inbox.then(async () => {
          if (this.closed) return;
          if (step === 0) {
            step = 1;
            await noise.read2(data);
            // Pin the server key before revealing anything, including the pairing token.
            if (this.serverKey && !equal(noise.remoteStatic, unhex(this.serverKey))) throw new Error('server key does not match the pinned key');
            this.remoteStatic = noise.remoteStatic;
            ws.send(await noise.message3());
            this.sendCipher = noise.send; this.recvCipher = noise.recv;
            this.sendControl({ t: 'hello', v: 1, name: this.name, kind: this.kind, ...(this.pairToken ? { pairToken: this.pairToken } : {}) });
            return;
          }
          this.record(await this.recvCipher.decrypt(data));
        }).catch((e) => this.fail(e));
      };
      // Closing goes through the same queue as messages, so an error the server sent just before
      // hanging up (such as "unauthorized") is read first and becomes the reported reason.
      ws.onclose = () => { this.inbox = this.inbox.then(() => this.fail(new Error('connection closed'))); };
      ws.onerror = () => { this.inbox = this.inbox.then(() => this.fail(new Error('connection failed'))); };
    });
  }

  fail(error) {
    if (this.closed) return;
    this.closed = true;
    try { this.ws.close(); } catch { /* already closed */ }
    this.rejectWelcome?.(this.lastError ?? error);
    this.onClose?.((this.lastError ?? error).message);
  }

  close() { this.fail(new Error('closed')); }

  record(rec) {
    if (rec.length < 2) throw new Error('short record');
    const channel = rec[0], fin = (rec[1] & 1) !== 0, payload = rec.subarray(2);
    let message = payload;
    const pending = this.partial.get(channel);
    if (pending || !fin) {
      const parts = pending ?? [];
      parts.push(payload);
      if (!fin) { this.partial.set(channel, parts); return; }
      this.partial.delete(channel);
      message = concat(...parts);
    }
    if (channel === Channel.control) {
      const msg = JSON.parse(td.decode(message));
      if (msg.t === 'welcome') { this.welcome = msg; this.resolveWelcome?.(msg); this.rejectWelcome = null; }
      if (msg.t === 'error' && !this.welcome) this.lastError = new Error(`${msg.code}: ${msg.message}`);
      // A fault in the application's handler must not tear down the session.
      try { this.onControl?.(msg); } catch (e) { console.error(e); }
    } else if (channel === Channel.audio) {
      try { this.onAudio?.(parseAudioPacket(message)); } catch (e) { console.error(e); }
    } else if (channel === Channel.video) {
      const frame = parseVideoFrame(message);
      // Acknowledge on receipt: the server measures how far behind this client is from these.
      this.sendControl({ t: 'video.ack', stream: frame.stream, seq: frame.seq });
      try { this.onVideo?.(frame); } catch (e) { console.error(e); }
    }
  }

  send(channel, message) {
    if (this.closed || !this.sendCipher) return;
    let offset = 0;
    do {
      const end = Math.min(offset + MAX_PAYLOAD, message.length);
      const rec = new Uint8Array(2 + end - offset);
      rec[0] = channel; rec[1] = end === message.length ? 1 : 0;
      rec.set(message.subarray(offset, end), 2);
      const encrypted = this.sendCipher.encrypt(rec);          // nonce assigned now, in call order
      this.outbox = this.outbox.then(async () => { const c = await encrypted; if (!this.closed) this.ws.send(c); }).catch((e) => this.fail(e));
      offset = end;
    } while (offset < message.length);
  }

  sendControl(obj) { this.send(Channel.control, te.encode(JSON.stringify(obj))); }
  sendInput(bytes) { this.send(Channel.input, bytes); }
}
