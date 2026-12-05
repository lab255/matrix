// Browser test: target switching and reconnecting. Usage: node reconnect.mjs '<web pairing link>' <server pid file>
// The script restarts nothing itself; scripts/browsercheck restarts the server when this prints "RESTART".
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
const page = await (await browser.newContext()).newPage();
const problems = [];
page.on('pageerror', (e) => problems.push(`pageerror: ${e.message}`));
const ok = (name) => console.log(`ok - ${name}`);
const statusHas = (re, timeout = 10000) => page.waitForFunction((src) => new RegExp(src).test(document.getElementById('status').textContent), re.source, { timeout });

await page.goto(link);
await statusHas(/First: .*fps/);
assert.equal(await page.locator('#targets').isVisible(), true);
ok('two targets are offered and the first is shown');

await page.selectOption('#targets', { label: 'Second' });
await statusHas(/Second: .*[1-9][0-9]* fps/);
ok('switching target shows the second one');
await page.click('#audio');
await page.waitForFunction(() => window.matrixAudioStats.played >= 10);
const before = await page.evaluate(() => window.matrixAudioStats.packets);
await page.selectOption('#targets', { label: 'First' });
await statusHas(/First: .*[1-9][0-9]* fps/);
await page.waitForTimeout(500);
const after = await page.evaluate(() => window.matrixAudioStats.packets);
assert.ok(after - before <= 5, `audio of the target that was left kept arriving (${after - before} packets)`);
assert.equal(await page.evaluate(() => document.getElementById('audio').classList.contains('active')), false);
ok('sound stops with the target it belonged to');

await page.selectOption('#targets', { label: 'Second' });
await statusHas(/Second: .*[1-9][0-9]* fps/);
console.log('RESTART');                                  // the wrapper restarts the server now
await statusHas(/Disconnected/, 15000);
ok('notices the server going away');
await statusHas(/Second: .*[1-9][0-9]* fps/, 20000);
assert.equal(await page.locator('#targets').inputValue(), '2');
ok('after reconnecting it is still on the second target, with video');

await browser.close();
assert.deepEqual(problems, []);
ok('no page errors');
