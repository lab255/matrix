// Matrix relay for Cloudflare Workers.
//
// A relay lets clients reach a Matrix server that accepts no inbound connections. The server
// ("host") parks an idle WebSocket in a room named after its public key; each client that joins
// the room is paired with one parked host socket, and every message is then forwarded verbatim in
// both directions. All content is end-to-end encrypted by the Noise session between client and
// server, so the relay only ever sees ciphertext. (The browser client's files, when this Worker
// serves them, are another matter: whoever deploys the relay decides what that page runs.)
//
//   wss://<relay>/v1/host/<room>      opened by the server, proving it holds the room's key (host-proof.mjs),
//                                     and with "Authorization: Bearer <HOST_SECRET>" if the relay has one
//   wss://<relay>/v1/client/<room>    opened by a client
//   anything else                     the browser client's static files, if the ASSETS binding is configured
//
// local-relay.mjs implements the same behaviour for testing without Cloudflare.

// Sent with the browser client's files: only the page's own scripts run, and no other site can frame it.
const PAGE_HEADERS = { 'Content-Security-Policy': "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self' wss: ws:; worker-src 'self' blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'", 'X-Frame-Options': 'DENY', 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer' };

async function asset(request, env) {
  const res = await env.ASSETS.fetch(request);
  const out = new Response(res.body, res);
  for (const [k, v] of Object.entries(PAGE_HEADERS)) out.headers.set(k, v);
  return out;
}

import { verifyHostProof, KEY_HEADER, PROOF_HEADER } from './host-proof.mjs';

const ROUTE = /^\/v1\/(host|client)\/([0-9a-f]{32})$/;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const m = url.pathname.match(ROUTE);
    if (!m) return env.ASSETS ? asset(request, env) : new Response('not found\n', { status: 404 });
    if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') return new Response('expected a WebSocket\n', { status: 426 });
    if (m[1] === 'host') {
      // Only the holder of the server key the room is named after may park in it (host-proof.mjs);
      // HOST_SECRET, when set, further limits this relay to the operator's own servers.
      if (env.HOST_SECRET && !timingSafeEqual(request.headers.get('Authorization') ?? '', `Bearer ${env.HOST_SECRET}`)) {
        return new Response('forbidden\n', { status: 403 });
      }
      const proven = await verifyHostProof({ key: request.headers.get(KEY_HEADER), proof: request.headers.get(PROOF_HEADER), room: m[2], host: url.hostname });
      if (!proven) return new Response('the server did not prove it holds this room\'s key\n', { status: 403 });
    }
    return env.ROOMS.get(env.ROOMS.idFromName(m[2])).fetch(request);
  },
};

function timingSafeEqual(a, b) {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let d = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) d |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return d === 0;
}

/** One room per server. Uses WebSocket hibernation, so parked host sockets cost nothing while idle. */
export class Room {
  constructor(ctx) { this.ctx = ctx; }

  async fetch(request) {
    const role = new URL(request.url).pathname.split('/')[2];
    const [toCaller, socket] = Object.values(new WebSocketPair());
    const id = crypto.randomUUID();
    if (role === 'host') {
      this.ctx.acceptWebSocket(socket, ['host', id]);
      socket.serializeAttachment({ role, id, peer: null });
    } else {
      const host = this.ctx.getWebSockets('host').find((ws) => ws.deserializeAttachment().peer === null);
      if (!host) return new Response('the server is not connected to this relay\n', { status: 503 });
      const hostInfo = host.deserializeAttachment();
      host.serializeAttachment({ ...hostInfo, peer: id });
      host.send('paired');           // lets the server start its handshake deadline and park a replacement
      this.ctx.acceptWebSocket(socket, [id]);
      socket.serializeAttachment({ role, id, peer: hostInfo.id });
    }
    return new Response(null, { status: 101, webSocket: toCaller });
  }

  peerOf(ws) {
    const { peer } = ws.deserializeAttachment() ?? {};
    return peer ? this.ctx.getWebSockets(peer)[0] : undefined;
  }

  webSocketMessage(ws, message) {
    // A parked host has no peer yet and nothing to say; anything it sends is dropped.
    this.peerOf(ws)?.send(message);
  }

  webSocketClose(ws) { this.hangUp(ws); }
  webSocketError(ws) { this.hangUp(ws); }

  hangUp(ws) {
    try { this.peerOf(ws)?.close(1000, 'peer disconnected'); } catch { /* already closed */ }
    try { ws.close(1000, 'closed'); } catch { /* already closed */ }
  }
}
