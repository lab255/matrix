// Matrix relay for Cloudflare Workers.
//
// A relay lets clients reach a Matrix server that accepts no inbound connections. The server
// ("host") parks an idle WebSocket in a room named after its public key; each client that joins
// the room is paired with one parked host socket, and every message is then forwarded verbatim in
// both directions. All content is end-to-end encrypted by the Noise session between client and
// server, so the relay only ever sees ciphertext.
//
//   wss://<relay>/v1/host/<room>      opened by the server (optionally with "Authorization: Bearer <HOST_SECRET>")
//   wss://<relay>/v1/client/<room>    opened by a client
//   anything else                     the browser client's static files, if the ASSETS binding is configured
//
// local-relay.mjs implements the same behaviour for testing without Cloudflare.

const ROUTE = /^\/v1\/(host|client)\/([0-9a-f]{32})$/;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const m = url.pathname.match(ROUTE);
    if (!m) return env.ASSETS ? env.ASSETS.fetch(request) : new Response('not found\n', { status: 404 });
    if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') return new Response('expected a WebSocket\n', { status: 426 });
    if (m[1] === 'host' && env.HOST_SECRET && request.headers.get('Authorization') !== `Bearer ${env.HOST_SECRET}`) {
      return new Response('forbidden\n', { status: 403 });
    }
    return env.ROOMS.get(env.ROOMS.idFromName(m[2])).fetch(request);
  },
};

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
