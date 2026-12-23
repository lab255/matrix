// Interoperability test: this JavaScript client against a running Swift matrix-server.
// Usage: node web/test/interop.mjs '<pairing link>'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { MatrixSession, Identity, Input, parseLink, hex, sha384, KEY_ID_LENGTH } from '../matrix.js';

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

await step('identities round-trip through storage and are named by SHA-384 of the ML-DSA-87 key', async () => {
  const id = await Identity.generate();
  const back = await Identity.fromJSON(JSON.parse(JSON.stringify(id.toJSON())));
  assert.equal(hex(back.keyID), hex(id.keyID));
  assert.equal(id.keyID.length, KEY_ID_LENGTH);
  assert.equal(hex(id.keyID), hex(await sha384(id.publicKey)));
  await assert.rejects(Identity.fromJSON({ kty: 'OKP', crv: 'X25519' }), /generation-2/);   // a generation-1 identity
});

await step('the vendored post-quantum bundle is the one recorded', async () => {
  const dir = new URL('../vendor/', import.meta.url);
  const recorded = readFileSync(new URL('noble-post-quantum.js.sha256', dir), 'utf8').split(/\s/)[0];
  assert.equal(createHash('sha256').update(readFileSync(new URL('noble-post-quantum.js', dir))).digest('hex'), recorded);
});

await step('a session always pins a valid server key', async () => {
  const identity = await Identity.generate();
  assert.throws(() => parseLink(`matrix://${host}:${port}?token=x`), /server key/);
  assert.throws(() => parseLink(`matrix://${host}:${port}?pk=${'ab'.repeat(32)}`), /server key/);       // a generation-1 key
  assert.throws(() => new MatrixSession({ url, identity }), /server key/);
  assert.throws(() => new MatrixSession({ url, identity, serverKey: 'zz' }), /96 hex/);
  assert.throws(() => new MatrixSession({ url, identity, allowUnpinned: true, pairToken: 't' }), /server key/);   // never a token to an unchecked server
  assert.throws(() => new MatrixSession({ url: `ws://${host}:${port}/v1/client/room`, identity, allowUnpinned: true }), /server key/);
  // Explicit, direct, no token: allowed. (When this test itself runs through a relay, `url` is a relay's, and it is not.)
  if (!path.startsWith('/v1/client/')) new MatrixSession({ url, identity, allowUnpinned: true });
});

await step('a wrong pinned server key is rejected before hello', async () => {
  const s = new MatrixSession({ url, identity: await Identity.generate(), serverKey: '00'.repeat(KEY_ID_LENGTH), pairToken: token });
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
  for (const f of ['input.keychar', 'layout.set', 'app.rules', 'view.quality', 'display.mode']) assert.ok(welcome.features.includes(f), f);
  assert.equal(hex(session.remoteKeyID), serverKey);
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

await step('targets list their displays, and a display can be asked for by id', async () => {
  const t = welcome.targets[0];
  assert.equal(t.displays.length, 1);
  assert.deepEqual(t.displays[0].video, t.video);
  assert.equal(t.recording, false);
  const before = control.length;
  session.sendControl({ t: 'subscribe', tid, codecs: ['h264'], display: t.displays[0].id });
  await until(() => control.slice(before).some((m) => m.t === 'stream' && m.display === t.displays[0].id), 'a stream for the display');
  const ended = control.filter((m) => m.t === 'stream.end').length;
  session.sendControl({ t: 'unsubscribe', tid });
  await until(() => control.filter((m) => m.t === 'stream.end').length > ended, 'stream.end');
});

await step('a smaller picture can be asked for, before and while watching', async () => {
  const streams = () => control.filter((m) => m.t === 'stream'), before = streams().length, video = welcome.targets[0].video;
  session.sendControl({ t: 'view.quality', tid, height: 540 });
  session.sendControl({ t: 'subscribe', tid, codecs: ['hevc', 'h264'] });
  const small = await until(() => streams()[before], 'a stream');
  assert.equal(small.height, 540);
  assert.ok(!small.reduced, 'a size asked for is not a reduced one');
  session.sendControl({ t: 'view.quality', tid });
  const full = await until(() => streams().slice(before + 1).at(-1), 'a stream at full size');
  assert.deepEqual([full.width, full.height], [video.width, video.height]);
  const ended = control.filter((m) => m.t === 'stream.end').length;
  session.sendControl({ t: 'unsubscribe', tid });
  await until(() => control.filter((m) => m.t === 'stream.end').length > ended, 'stream.end');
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
    Input.mouseButtons(tid, 0), Input.wheel(tid, -120, 0), Input.mouseRel(tid, -3, 4), Input.consumer(tid, 0xe9, true), Input.keyChar(tid, 0x1c, 0x7a, 0x7a, false), Input.keyUp(tid, 0x1c), Input.releaseAll(tid)]) session.sendInput(e);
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
