// Interoperability test: this JavaScript client against a running Swift matrix-server.
// Usage: node web/test/interop.mjs '<pairing link>'
import assert from 'node:assert/strict';
import { MatrixSession, Identity, NoiseInitiator, Input, parseLink, hex, unhex } from '../matrix.js';
import { readFileSync } from 'node:fs';

const link = process.argv[2];
if (!link) { console.error('usage: node interop.mjs <pairing link>'); process.exit(2); }
const { host, port, path, serverKey, token, tls } = parseLink(link);
const url = `${tls ? 'wss' : 'ws'}://${host}:${port}${path}`;
const results = [];
const step = async (name, fn) => { await fn(); results.push(name); console.log(`ok - ${name}`); };
const until = async (cond, what, ms = 8000) => {
  const end = Date.now() + ms;
  while (Date.now() < end) { const v = cond(); if (v) return v; await new Promise((r) => setTimeout(r, 10)); }
  throw new Error(`timed out waiting for ${what}`);
};

await step('noise handshake matches the published test vector', async () => {
  const v = JSON.parse(readFileSync(new URL('../../Tests/MatrixCryptoTests/Resources/noise_xx_vector.json', import.meta.url)));
  // X25519 public keys for the vector's private keys come from the vector's own ciphertexts (message 1 is e.pub).
  const ePub = unhex(v.messages[0].ciphertext).subarray(0, 32);
  const e = await Identity.fromRaw(unhex(v.init_ephemeral), ePub);
  // The initiator static public key is not in the vector; derive it by importing a PKCS8 key.
  const pkcs8 = new Uint8Array([...unhex('302e020100300506032b656e04220420'), ...unhex(v.init_static)]);
  const sPriv = await crypto.subtle.importKey('pkcs8', pkcs8, { name: 'X25519' }, true, ['deriveBits']);
  const s = await Identity.fromJwk(await crypto.subtle.exportKey('jwk', sPriv));
  const n = new NoiseInitiator(s, { ephemeral: e, prologue: unhex(v.init_prologue) });
  const m1 = await n.message1();
  assert.equal(hex(m1), hex(unhex(v.messages[0].ciphertext).subarray(0, 32)));   // the vector adds a payload after e
  // Rebuild message 1 with the vector's payload to keep the transcript identical.
  const n2 = new NoiseInitiator(s, { ephemeral: e, prologue: unhex(v.init_prologue) });
  await n2.init(); n2.e = e; await n2.mixHash(e.publicKey);
  const p1 = await n2.encryptAndHash(unhex(v.messages[0].payload));
  assert.equal(hex(new Uint8Array([...e.publicKey, ...p1])), v.messages[0].ciphertext);
  const payload2 = await n2.read2(unhex(v.messages[1].ciphertext));
  assert.equal(hex(payload2), v.messages[1].payload);
  const sEnc = await n2.encryptAndHash(s.publicKey);
  await n2.mixKey(await s.dh(n2.re));
  const p3 = await n2.encryptAndHash(unhex(v.messages[2].payload));
  assert.equal(hex(new Uint8Array([...sEnc, ...p3])), v.messages[2].ciphertext);
});

await step('a wrong pinned server key is rejected before hello', async () => {
  const s = new MatrixSession({ url, identity: await Identity.generate(), serverKey: '00'.repeat(32), pairToken: token });
  await assert.rejects(s.connect(), /pinned/);
});

await step('an unpaired client is refused', async () => {
  const s = new MatrixSession({ url, identity: await Identity.generate(), serverKey });
  await assert.rejects(s.connect(), /unauthorized/);
});

const identity = await Identity.generate();
const control = [], frames = [];
const session = new MatrixSession({ url, identity, serverKey, pairToken: token, name: 'interop', kind: 'web' });
session.onControl = (m) => control.push(m);
session.onVideo = (f) => frames.push(f);
let welcome;
await step('pairs with the one-time token and receives welcome', async () => {
  welcome = await session.connect();
  assert.equal(welcome.v, 1);
  assert.ok(welcome.targets.length >= 1);
  assert.equal(hex(session.remoteStatic), serverKey);
});
const tid = welcome.targets[0].tid;

await step('receives contiguous video starting with a keyframe', async () => {
  session.sendControl({ t: 'subscribe', tid, codecs: ['hevc', 'h264'] });
  await until(() => frames.length >= 60, '60 video frames');
  const info = control.find((m) => m.t === 'stream');
  assert.equal(info.codec, 'hevc');
  assert.ok(frames[0].keyframe && frames[0].discontinuity);
  assert.deepEqual([...frames[0].data.subarray(0, 4)], [0, 0, 0, 1]);          // Annex B start code
  assert.ok(frames[0].data.length > 65535, 'the keyframe should span several records');
  for (let i = 1; i < frames.length; i++) {
    assert.equal(frames[i].seq, frames[i - 1].seq + 1);
    assert.ok(frames[i].ptsMicros > frames[i - 1].ptsMicros);
    assert.equal(frames[i].stream, info.stream);
  }
  session.sendControl({ t: 'unsubscribe', tid });
  await until(() => control.some((m) => m.t === 'stream.end'), 'stream.end');
});

await step('receives Opus audio packets when subscribed', async () => {
  const packets = [];
  session.onAudio = (p) => packets.push(p);
  session.sendControl({ t: 'audio.subscribe', tid });
  await until(() => packets.length >= 40, '40 audio packets');
  const info = control.find((m) => m.t === 'audio');
  assert.equal(info.codec, 'opus'); assert.equal(info.sampleRate, 48000);
  for (let i = 1; i < packets.length; i++) assert.equal(packets[i].seq, packets[i - 1].seq + 1);
  assert.ok(packets.every((p) => p.stream === info.stream && p.data.length > 10 && p.data.length < 1300));
  session.sendControl({ t: 'audio.unsubscribe', tid });
  await until(() => control.some((m) => m.t === 'audio.end'), 'audio.end');
});

await step('ping is answered with the server clock', async () => {
  session.sendControl({ t: 'ping', id: 7, ts: 123.5 });
  const pong = await until(() => control.find((m) => m.t === 'pong'), 'pong');
  assert.equal(pong.id, 7); assert.equal(pong.ts, 123.5); assert.ok(pong.st > 0);
});

await step('takes control, sends input, pastes text', async () => {
  session.sendControl({ t: 'control.request', tid, force: true });
  await until(() => control.find((m) => m.t === 'control' && m.you), 'control grant');
  for (const e of [Input.keyDown(tid, 0x04), Input.keyUp(tid, 0x04), Input.mouseAbs(tid, 16000, 16000), Input.mouseButtons(tid, 1),
    Input.mouseButtons(tid, 0), Input.wheel(tid, -120, 0), Input.mouseRel(tid, -3, 4), Input.consumer(tid, 0xe9, true), Input.releaseAll(tid)]) session.sendInput(e);
  session.sendControl({ t: 'paste', tid, text: 'naïve café 😀', dryRun: true });
  const dry = await until(() => control.find((m) => m.t === 'paste.result' && m.dryRun), 'dry-run result');
  assert.deepEqual(dry.unmappable, ['ï', 'é', '😀']);                          // US layout has no dead keys
  session.sendControl({ t: 'paste', tid, text: 'Typed by JavaScript!\n', dryRun: false });
  const real = await until(() => control.find((m) => m.t === 'paste.result' && !m.dryRun), 'paste result');
  assert.equal(real.typed, 21); assert.equal(real.cancelled, false);
  assert.ok(!control.some((m) => m.t === 'error'), JSON.stringify(control.filter((m) => m.t === 'error')));
});

await step('a paired identity reconnects without a token', async () => {
  session.close();
  const again = new MatrixSession({ url, identity, serverKey });
  const w = await again.connect();
  assert.equal(w.targets[0].tid, tid);
  again.close();
});

console.log(`\n${results.length} checks passed`);
process.exit(0);
