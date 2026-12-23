// Local stand-in for the Cloudflare relay (worker.js), with the same pairing behaviour.
// Usage: node local-relay.mjs [port] [--secret s] [--web dir]
import { createServer } from 'node:http';
import { timingSafeEqual } from 'node:crypto';
import { verifyHostProof, KEY_HEADER, PROOF_HEADER } from './host-proof.mjs';
import { readFile } from 'node:fs/promises';
import { extname, join, normalize } from 'node:path';
import { WebSocketServer } from 'ws';

const args = process.argv.slice(2);
const opt = (name) => { const i = args.indexOf(`--${name}`); return i >= 0 ? args[i + 1] : undefined; };
const port = Number(args[0] && !args[0].startsWith('--') ? args[0] : 0);
const secret = opt('secret'), webDir = opt('web');
// --throttle-mbps n: limit server-to-client forwarding, to imitate a slow path when testing.
// --throttle-seconds n: only for so long, counted from the first client, to see quality come back.
const throttle = Number(opt('throttle-mbps') ?? 0) * 1e6 / 8;      // bytes per second, 0 = unlimited
const throttleFor = Number(opt('throttle-seconds') ?? Infinity) * 1000;
let throttleSince = null;
const speed = () => (throttleSince !== null && Date.now() - throttleSince > throttleFor ? 1e9 : throttle);
const ROUTE = /^\/v1\/(host|client)\/([0-9a-f]{32})$/;
// The same headers the Matrix server and the Worker send with the browser client.
const PAGE_HEADERS = { 'Content-Security-Policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self' wss: ws:; worker-src 'self' blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'", 'X-Frame-Options': 'DENY', 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer' };
const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8' };

const parked = new Map();          // room -> idle host sockets
const stats = { hosts: 0, clients: 0, refused: 0, messages: 0, bytes: 0 };

const http = createServer(async (req, res) => {
  const path = normalize(new URL(req.url, 'http://x').pathname);
  if (path === '/stats') { res.writeHead(200, { ...PAGE_HEADERS, 'Content-Type': 'application/json' }).end(JSON.stringify(stats)); return; }
  if (!webDir || path.includes('..') || path.startsWith('/test')) { res.writeHead(404).end('not found\n'); return; }
  try {
    const file = join(webDir, path.endsWith('/') ? path + 'index.html' : path);
    res.writeHead(200, { 'Content-Type': TYPES[extname(file)] ?? 'application/octet-stream', 'Cache-Control': 'no-store' }).end(await readFile(file));
  } catch { res.writeHead(404).end('not found\n'); }
});

const wss = new WebSocketServer({ noServer: true, maxPayload: 1 << 20 });
http.on('upgrade', async (req, socket, head) => {
  const m = new URL(req.url, 'http://x').pathname.match(ROUTE);
  const refuse = (status) => { stats.refused++; socket.end(`HTTP/1.1 ${status}\r\nConnection: close\r\n\r\n`); };
  if (!m) return refuse('404 Not Found');
  const [, role, room] = m;
  if (role === 'host') {
    // As in worker.js: the holder of the room's key, and (with --secret) one of this relay's servers.
    const given = Buffer.from(req.headers.authorization ?? ''), wanted = Buffer.from(`Bearer ${secret}`);
    if (secret && (given.length !== wanted.length || !timingSafeEqual(given, wanted))) return refuse('403 Forbidden');
    const relayHost = req.headers.host ?? '';
    if (!await verifyHostProof({ key: req.headers[KEY_HEADER], proof: req.headers[PROOF_HEADER], room, host: relayHost })) return refuse('403 Forbidden');
  }
  let host = null;
  if (role === 'client') {
    const idle = parked.get(room) ?? [];
    host = idle.shift();
    if (!host) return refuse('503 Service Unavailable');
  }
  wss.handleUpgrade(req, socket, head, (ws) => {
    if (role === 'host') {
      stats.hosts++;
      if (!parked.has(room)) parked.set(room, []);
      parked.get(room).push(ws);
    } else {
      stats.clients++; throttleSince ??= Date.now();
      ws.peer = host; host.peer = ws;
      host.send('paired');           // lets the server start its handshake deadline and park a replacement
    }
    const forward = (data, isBinary) => {
      // Forwarded verbatim; the relay never looks inside.
      if (ws.peer?.readyState !== 1) return;
      // A peer that cannot take data this fast is cut off instead of being buffered for without limit.
      if (ws.peer.bufferedAmount > 8 << 20) { stats.refused++; ws.peer.close(1013, 'too slow'); ws.close(1013, 'peer too slow'); return; }
      stats.messages++; stats.bytes += data.length; ws.peer.send(data, { binary: isBinary });
    };
    if (throttle && role === 'host') {
      // Token bucket. While the queue is long, stop reading from the server so TCP pushes back on it.
      const queue = []; let queued = 0, tokens = throttle / 10, last = Date.now();
      const timer = setInterval(() => {
        const now = Date.now(); tokens = Math.min(Math.max(speed() / 5, 70_000), tokens + speed() * (now - last) / 1000); last = now;
        while (queue.length && queue[0][0].length <= tokens) { const [d, b] = queue.shift(); tokens -= d.length; queued -= d.length; forward(d, b); }
        if (queued < 32_000) ws._socket?.resume();
      }, 5);
      ws.on('close', () => clearInterval(timer));
      ws.on('message', (data, isBinary) => { queue.push([data, isBinary]); queued += data.length; if (queued > 128_000) ws._socket?.pause(); });
    } else {
      ws.on('message', forward);
    }
    const hangUp = () => {
      const idle = parked.get(room);
      if (idle?.includes(ws)) idle.splice(idle.indexOf(ws), 1);
      ws.peer?.close(1000, 'peer disconnected');
    };
    ws.on('close', hangUp); ws.on('error', hangUp);
  });
});

http.listen(port, '127.0.0.1', () => console.log(`relay listening on ${http.address().port}`));
