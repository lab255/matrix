// Smoke test of the real page in headless Chromium. Usage: node browser.mjs '<web pairing link>'
// Chromium builds without proprietary codecs cannot decode HEVC or H.264, so the picture itself is
// only checked when the browser reports a usable decoder.
import assert from 'node:assert/strict';
import { readdirSync, existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { chromium } from 'playwright-core';

const link = process.argv[2];
const cache = `${homedir()}/Library/Caches/ms-playwright`;
const shells = readdirSync(cache).filter((d) => d.startsWith('chromium_headless_shell-')).sort().reverse()
  .map((d) => `${cache}/${d}/chrome-headless-shell-mac-arm64/chrome-headless-shell`).filter(existsSync);
if (!shells.length) { console.log('skip - no cached headless Chromium'); process.exit(0); }

const browser = await chromium.launch({ executablePath: shells[0] });
const context = await browser.newContext({ permissions: ['clipboard-read', 'clipboard-write'] });
const page = await context.newPage();
const problems = [];
page.on('pageerror', (e) => problems.push(`pageerror: ${e.message}`));
page.on('console', (m) => { if (m.type() === 'error') problems.push(`console: ${m.text()}`); });
const ok = (name) => console.log(`ok - ${name}`);
const status = () => page.locator('#status').textContent();

await page.goto(link);
await page.waitForFunction(() => /Test pattern/.test(document.getElementById('status').textContent), null, { timeout: 10000 });
ok('pairs and shows the target');
assert.equal(new URL(page.url()).hash, '', 'the pairing token must be removed from the address bar');
ok('the pairing token is removed from the URL');

const codecs = await page.evaluate(async () => {
  const out = {};
  for (const [n, c] of Object.entries({ hevc422: 'hev1.4.10.L123.B0', hevc: 'hev1.1.6.L123.B0', h264: 'avc1.64002A' })) {
    try { out[n] = (await VideoDecoder.isConfigSupported({ codec: c })).supported; } catch { out[n] = false; }
  }
  return out;
});
console.log(`# decoders in this browser: ${JSON.stringify(codecs)}`);
if (Object.values(codecs).some(Boolean)) {
  await page.waitForFunction(() => /fps/.test(document.getElementById('status').textContent) && !/ 0 fps/.test(document.getElementById('status').textContent), null, { timeout: 10000 });
  const lit = await page.evaluate(() => {
    const c = document.getElementById('screen'), d = c.getContext('2d').getImageData(c.width / 4, c.height / 4, 64, 64).data;
    return d.some((v, i) => i % 4 !== 3 && v > 40);
  });
  assert.ok(lit, 'the canvas should show the stream');
  ok(`video is decoded and painted (${await status()})`);
} else {
  assert.match(await status(), /cannot decode/);
  ok('explains that this browser has no decoder, and keeps input available');
}

await page.click('#control');
await page.waitForFunction(() => document.getElementById('control').textContent === 'Release control');
ok('takes control');

await page.click('#audio');
await page.waitForFunction(() => window.matrixAudioStats.played >= 25, null, { timeout: 10000 });
const audio = await page.evaluate(() => window.matrixAudioStats);
ok(`sound is decoded and scheduled (${audio.packets} packets, ${audio.played} played, ${audio.dropped} dropped)`);
await page.click('#audio');
const stopped = await page.evaluate(() => window.matrixAudioStats.packets);
await page.waitForTimeout(400);
assert.ok((await page.evaluate(() => window.matrixAudioStats.packets)) - stopped <= 3, 'audio packets kept arriving after sound was turned off');
ok('sound stops when turned off');

await page.focus('#screen');
await page.keyboard.press('KeyA');
await page.keyboard.down('ShiftLeft'); await page.keyboard.press('Digit1'); await page.keyboard.up('ShiftLeft');
await page.mouse.move(300, 300); await page.mouse.down(); await page.mouse.up();
await page.mouse.wheel(0, 240);
await page.click('#keys summary'); await page.click('#keys button[data-keys="ctrl,alt,del"]');
ok('keyboard, pointer, wheel and key-combination menu run without errors');

// The server is told what the keys stand for, and which layout the target has.
const layout = page.locator('#layout');
await page.click('#keys summary');
await page.waitForSelector('#layout', { state: 'visible' });
await layout.selectOption('de');
await page.waitForFunction(() => document.getElementById('layout').value === 'de');
await page.focus('#screen'); await page.keyboard.press('KeyZ');
await page.click('#keys summary');
assert.equal(await layout.inputValue(), 'de');
await layout.selectOption('');
ok("the target's keyboard layout can be chosen");

// Picture quality: the simple choices, and each part by itself.
await page.click('#picture summary');
await page.waitForSelector('#preset', { state: 'visible' });
assert.equal(await page.inputValue('#preset'), 'automatic');
assert.match(await page.textContent('#height option'), /^Full size \(\d+ × \d+\)$/);
await page.selectOption('#preset', 'low');
assert.deepEqual(await page.evaluate(() => ['height', 'bitrate', 'fps'].map((id) => document.getElementById(id).value)), ['720', '4000000', '30']);
if (Object.values(codecs).some(Boolean)) {
  await page.waitForFunction(() => /1280×720,/.test(document.getElementById('status').textContent), null, { timeout: 10000 });
  ok('low data: the server sends a smaller picture');
}
await page.selectOption('#bitrate', '10000000');
assert.equal(await page.inputValue('#preset'), 'custom');
assert.deepEqual(await page.evaluate(() => JSON.parse(localStorage.getItem('matrix.quality'))), { height: 720, bitrate: 10000000, fps: 30 });
assert.ok(await page.isHidden('#mode'), 'a test pattern has no resolution to set');
await page.selectOption('#preset', 'automatic');
if (Object.values(codecs).some(Boolean)) await page.waitForFunction(() => /1920×1080,/.test(document.getElementById('status').textContent), null, { timeout: 10000 });
await page.click('#picture summary');
ok('picture quality: simple choices, each part by itself, and remembered');

await page.evaluate(() => navigator.clipboard.writeText('typed from the browser ✓'));
await page.click('#paste');
await page.waitForSelector('#pasteDialog[open]');
assert.equal(await page.inputValue('#pasteText'), 'typed from the browser ✓');
page.once('dialog', async (d) => { assert.match(d.message(), /1 character\(s\) cannot be typed[\s\S]*✓/); await d.accept(); });
await page.click('#pasteGo');
await page.waitForFunction(() => /Typed 23 characters/.test(document.getElementById('toast').textContent), null, { timeout: 10000 });
ok('paste: warns about the untypable character, then types the rest');

// Escape must cancel the dialog, also after an earlier paste went ahead (the dialog remembers its last answer).
await page.evaluate(() => navigator.clipboard.writeText('a password, say'));
await page.click('#paste');
await page.waitForSelector('#pasteDialog[open]');
await page.keyboard.press('Escape');
await page.waitForFunction(() => !document.getElementById('pasteDialog').open);
await page.waitForTimeout(400);
assert.equal(await page.evaluate(() => window.matrixPasteRequests), 1, 'Escape in the paste dialog typed the text');
ok('Escape in the paste dialog cancels it');

await page.click('#control');
await page.waitForFunction(() => document.getElementById('control').textContent === 'Take control');
ok('releases control');

// Recording is the server's doing; the page starts and stops it, and shows it for as long as it runs.
assert.ok(await page.isHidden('#rec'));
await page.click('#machine summary'); await page.click('#record');
await page.waitForSelector('#rec', { state: 'visible' });
await page.click('#machine summary');
assert.equal(await page.textContent('#record'), 'Stop recording');
await page.click('#record');
await page.waitForSelector('#rec', { state: 'hidden' });
ok('recording: starts and stops from the menu, and is shown while it runs');

await page.reload();
await page.waitForFunction(() => /Test pattern/.test(document.getElementById('status').textContent), null, { timeout: 10000 });
ok('reconnects after a reload using the stored pairing');

await browser.close();
assert.deepEqual(problems, [], 'the page logged errors');
ok('no page errors');
