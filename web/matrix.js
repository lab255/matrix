// Matrix protocol client for browsers and Node (22+). WebSocket and WebCrypto, plus a vendored
// copy of @noble/post-quantum for ML-KEM-1024 and ML-DSA-87, which WebCrypto does not have yet.
// Implements docs/protocol.md: the generation-2 (post-quantum) handshake, records, control/input/video messages.
import { ml_kem1024, ml_dsa87 } from './vendor/noble-post-quantum.js';

const subtle = globalThis.crypto.subtle;
const te = new TextEncoder(), td = new TextDecoder();
const PROLOGUE = te.encode('matrix/2');
const PROTOCOL_NAME = te.encode('Matrix2_XX_MLKEM1024+P384_MLDSA87_AESGCM_SHA384');
const HASH_LEN = 48;
const KEM_PUBLIC = 1568, KEM_CIPHERTEXT = 1568, EC_PUBLIC = 97, ID_LEN = 2592, SIG_LEN = 4627, TAG = 16;
const RESPONDER_CONTEXT = te.encode('matrix handshake: responder');
const INITIATOR_CONTEXT = te.encode('matrix handshake: initiator');
export const KEY_ID_LENGTH = 48;
export const MAX_PAYLOAD = 65535 - 16 - 2;
/** Largest message reassembled from records, as in the native client. */
export const MAX_MESSAGE = 32 * 1024 * 1024;
const KEY_ID_HEX = /^[0-9a-f]{96}$/i;
export const Channel = { control: 0, input: 1, video: 2, clipboard: 3, audio: 4 };

export const hex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
export const unhex = (s) => Uint8Array.from(s.match(/../g) ?? [], (h) => parseInt(h, 16));
const concat = (...parts) => {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0; for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
};
const equal = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);

// ---- handshake ----

export async function sha384(data) { return new Uint8Array(await subtle.digest('SHA-384', data)); }
async function hmac(key, data) {
  const k = await subtle.importKey('raw', key, { name: 'HMAC', hash: 'SHA-384' }, false, ['sign']);
  return new Uint8Array(await subtle.sign('HMAC', k, data));
}
async function hkdf2(ck, ikm) {
  const temp = await hmac(ck, ikm);
  const o1 = await hmac(temp, Uint8Array.of(1));
  const o2 = await hmac(temp, concat(o1, Uint8Array.of(2)));
  return [o1, o2];
}

/** One direction of a session: AES-256-GCM with a counter nonce. */
class Cipher {
  constructor(keyBytes) { this.keyBytes = keyBytes.subarray(0, 32); this.n = 0; this.key = null; }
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

/**
 * A device's long-term identity: an ML-DSA-87 key, derived from a 32-byte seed. The seed is what
 * is stored (`toJSON`); `keyID` (SHA-384 of the public key) is the name servers know it by.
 */
export class Identity {
  constructor(seed, keys, keyID) { this.seed = seed; this.publicKey = keys.publicKey; this.secretKey = keys.secretKey; this.keyID = keyID; }
  static async fromSeed(seed) {
    if (seed.length !== 32) throw new Error('an identity seed is 32 bytes');
    const keys = ml_dsa87.keygen(seed);
    return new Identity(seed, keys, await sha384(keys.publicKey));
  }
  static generate() { return Identity.fromSeed(globalThis.crypto.getRandomValues(new Uint8Array(32))); }
  /** Stored form. A generation-1 (X25519 JWK) identity is not accepted: generate a new one. */
  toJSON() { return { v: 2, seed: hex(this.seed) }; }
  static async fromJSON(o) {
    if (o?.v !== 2 || typeof o.seed !== 'string') throw new Error('not a generation-2 identity');
    return Identity.fromSeed(unhex(o.seed));
  }
  sign(data, context) { return ml_dsa87.sign(data, this.secretKey, { context }); }
}

/**
 * Initiator side of the handshake (see Sources/MatrixCrypto/Handshake.swift):
 *   -> ekem, eec
 *   <- kemct, eec, [kem + ecdh], {id}, {sig}
 *   -> {id}, {sig}
 */
export class HandshakeInitiator {
  constructor(identity, { prologue = PROLOGUE } = {}) {
    this.s = identity; this.prologue = prologue;
    this.cipher = null; this.remoteKeyID = null; this.remotePublicKey = null;
  }
  async init() {
    this.h = PROTOCOL_NAME.length <= HASH_LEN ? concat(PROTOCOL_NAME, new Uint8Array(HASH_LEN - PROTOCOL_NAME.length)) : await sha384(PROTOCOL_NAME);
    this.ck = this.h;
    await this.mixHash(this.prologue);
  }
  async mixHash(data) { this.h = await sha384(concat(this.h, data)); }
  async mixKey(ikm) { const [ck, k] = await hkdf2(this.ck, ikm); this.ck = ck; this.cipher = new Cipher(k); }
  async encryptAndHash(p) {
    const c = this.cipher ? await this.cipher.encrypt(p, this.h) : p;
    await this.mixHash(c); return c;
  }
  async decryptAndHash(c) {
    const p = this.cipher ? await this.cipher.decrypt(c, this.h) : c;
    await this.mixHash(c); return p;
  }
  /** -> ekem, eec */
  async message1() {
    await this.init();
    this.kem = ml_kem1024.keygen();
    this.ec = await subtle.generateKey({ name: 'ECDH', namedCurve: 'P-384' }, false, ['deriveBits']);
    const ecPub = new Uint8Array(await subtle.exportKey('raw', this.ec.publicKey));
    await this.mixHash(this.kem.publicKey);
    await this.mixHash(ecPub);
    return concat(this.kem.publicKey, ecPub, await this.encryptAndHash(new Uint8Array()));
  }
  /** <- kemct, eec, [kem + ecdh], {id}, {sig} */
  async read2(msg) {
    const idEnd = KEM_CIPHERTEXT + EC_PUBLIC + ID_LEN + TAG, sigEnd = idEnd + SIG_LEN + TAG;
    if (msg.length < sigEnd + TAG) throw new Error('handshake message 2 is too short (is the server an older Matrix?)');
    const ct = msg.subarray(0, KEM_CIPHERTEXT), ep = msg.subarray(KEM_CIPHERTEXT, KEM_CIPHERTEXT + EC_PUBLIC);
    if (ep[0] !== 4) throw new Error('handshake message 2 has a malformed P-384 key');      // uncompressed points only, as CryptoKit sends
    await this.mixHash(ct);
    await this.mixHash(ep);
    const kemSecret = ml_kem1024.decapsulate(ct, this.kem.secretKey);
    const re = await subtle.importKey('raw', ep, { name: 'ECDH', namedCurve: 'P-384' }, false, []);
    const ecSecret = new Uint8Array(await subtle.deriveBits({ name: 'ECDH', public: re }, this.ec.privateKey, 384));
    await this.mixKey(concat(kemSecret, ecSecret));
    this.kem = null; this.ec = null;
    const id = await this.decryptAndHash(msg.subarray(KEM_CIPHERTEXT + EC_PUBLIC, idEnd));
    const signed = this.h;
    const sig = await this.decryptAndHash(msg.subarray(idEnd, sigEnd));
    if (!ml_dsa87.verify(sig, signed, id, { context: RESPONDER_CONTEXT })) throw new Error('the server\'s handshake signature does not verify');
    this.remotePublicKey = id;
    this.remoteKeyID = await sha384(id);
    return this.decryptAndHash(msg.subarray(sigEnd));
  }
  /** -> {id}, {sig} */
  async message3() {
    const id = await this.encryptAndHash(this.s.publicKey);
    const sig = await this.encryptAndHash(this.s.sign(this.h, INITIATOR_CONTEXT));
    const payload = await this.encryptAndHash(new Uint8Array());
    const [k1, k2] = await hkdf2(this.ck, new Uint8Array());
    this.send = new Cipher(k1); this.recv = new Cipher(k2);
    return concat(id, sig, payload);
  }
}

// ---- messages ----

/** A pairing link always names the server's key: without it, whoever answers would be trusted. */
export function parseLink(link) {
  const u = new URL(link.replace(/^matrix:/, 'http:'));
  const q = u.hash.length > 1 ? new URLSearchParams(u.hash.slice(1)) : u.searchParams;
  const serverKey = q.get('pk') ?? '';
  if (!KEY_ID_HEX.test(serverKey)) throw new Error('the link has no valid server key (pk)');
  return { host: u.hostname, port: Number(u.port), path: u.pathname || '/', serverKey, token: q.get('token') ?? '', tls: q.get('tls') === '1' };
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
  /** A key going down and the characters it stands for here (code points; 0 for none). Only for servers with the feature `input.keychar`. */
  keyChar: (tid, usage, char, base, dead) => ev(9, tid, 11, (v) => { v.setUint16(3, usage); v.setUint32(5, char); v.setUint32(9, base); v.setUint8(13, dead ? 1 : 0); }),
};

// ---- session ----

/**
 * One connection to a Matrix server.
 *   const s = new MatrixSession({ url, identity, serverKey, pairToken, name, kind });
 *   s.onControl = (msg) => ...; s.onVideo = (frame) => ...; s.onClose = (reason) => ...;
 *   const welcome = await s.connect();
 */
export class MatrixSession {
  /**
   * `serverKey` (96 hex digits, the server's key ID) is required. `allowUnpinned: true` accepts any
   * server instead, for a direct connection on a trusted network with no pairing token: a token or
   * a relay must never be handed to a server whose key was not checked.
   */
  constructor({ url, identity, serverKey, pairToken = null, name = 'web', kind = 'web', allowUnpinned = false, WebSocketImpl = globalThis.WebSocket }) {
    if (serverKey) {
      if (!KEY_ID_HEX.test(serverKey)) throw new Error('serverKey must be the server key ID, 96 hex digits');
    } else if (!allowUnpinned || pairToken || /\/v1\/client\//.test(new URL(url).pathname)) {
      throw new Error('a session needs the server key (serverKey) to pin');
    }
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
      const hs = new HandshakeInitiator(this.identity);
      let step = 0;
      ws.onopen = () => { this.inbox = this.inbox.then(async () => ws.send(await hs.message1())).catch((e) => this.fail(e)); };
      ws.onmessage = (event) => {
        const data = new Uint8Array(event.data);
        this.inbox = this.inbox.then(async () => {
          if (this.closed) return;
          if (step === 0) {
            step = 1;
            await hs.read2(data);
            // Pin the server key before revealing anything, including this device's identity and the pairing token.
            if (this.serverKey && !equal(hs.remoteKeyID, unhex(this.serverKey.toLowerCase()))) throw new Error('server key does not match the pinned key');
            this.remoteKeyID = hs.remoteKeyID;
            ws.send(await hs.message3());
            this.sendCipher = hs.send; this.recvCipher = hs.recv;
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
      parts.size = (parts.size ?? 0) + payload.length;
      if (parts.size > MAX_MESSAGE) { this.partial.delete(channel); throw new Error('message too large'); }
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
