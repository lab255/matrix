# Matrix relay

Lets clients reach a Matrix server that accepts no inbound connections (behind NAT, on another
network). The server dials out to the relay and parks idle WebSocket connections there; the relay
joins each arriving client to one of them and forwards messages verbatim in both directions.

The relay cannot read or alter the traffic it forwards: client and server run their usual
encrypted session through it, and the client still pins the server's key from the pairing link. A
relay operator can see who connects and how much they send, and can disconnect them.

**The browser client is different.** A relay with the `ASSETS` binding also serves the browser
client, and whoever serves a web page decides what code it runs: the operator of the relay (or
anyone who controls its Cloudflare account or deploys) could serve a page that reads the picture
and the keyboard, or takes the browser's identity key. The native viewer and agents are not
affected. Use the browser client through a relay only if you run the relay yourself, or serve the
client from the Matrix server (its `web:` link). The page sends a Content-Security-Policy that
lets only its own scripts run and keeps other sites from framing it.

Only the server a room belongs to can park in it: with every connection it parks, the server sends
its public key and a signature by it (see `host-proof.mjs`), and the relay checks that the room is
named after that key. Others cannot take a server's clients by parking in its room.

| File | What |
|---|---|
| `worker.js`, `wrangler.toml` | Cloudflare Worker with one Durable Object per server ("room"). Also serves the browser client, so it is on https. |
| `local-relay.mjs` | The same behaviour as a small Node program, for testing without Cloudflare. |

## Protocol

```
wss://RELAY/v1/host/<room>      server; Matrix-Host-Key and Matrix-Host-Proof headers (host-proof.mjs),
                                and "Authorization: Bearer <secret>" if the relay has a secret
wss://RELAY/v1/client/<room>    client
```

`<room>` is the first 16 bytes of SHA-256 of the server's static public key, in hex. A client is
paired with one parked host connection, or refused (503) if none is parked. On pairing the relay
sends the host the text message `paired`; everything else is forwarded verbatim. The server keeps three
parked and replaces each as soon as it is used; clients retry briefly if refused.

## Deploy to Cloudflare

```
cd relay
npm install
npx wrangler deploy
npx wrangler secret put HOST_SECRET        # optional: only your servers may use the relay at all
```

Then start the server with the relay's address:

```
matrix-server --relay wss://matrix-relay.<your-subdomain>.workers.dev --relay-secret <secret>
```

It prints `relay pair:` and `relay web:` links alongside the direct ones.

State: `scripts/relaycheck` passes against `local-relay.mjs`, and `scripts/relaycheck worker`
passes against `worker.js` running in Cloudflare's local runtime (`wrangler dev`). It has not been
deployed to Cloudflare itself.

## Limits

The local relay disconnects a pair when more than 8 MB is waiting for a slow peer. The Worker has
no such check (Workers do not expose a socket's send backlog); it relies on the server's own
congestion control, which keeps the amount in flight small for clients that acknowledge frames.

## Cost and latency

Every video frame crosses the relay as one or more WebSocket messages, about 60 to 130 per second
per viewer at 1080p60 and 20 Mbit/s. That counts against Workers and Durable Objects usage, and the
path adds the round trip to the nearest Cloudflare location. Prefer a direct or VPN connection
when one is possible, and lower the server's `bitrate` for relayed use. WebSocket is TCP, so a
lossy path shows up as stalls; a datagram transport would be the next step for that.
