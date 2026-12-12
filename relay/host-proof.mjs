// A server parking at a relay proves that it holds the key its room is named after, so nobody else
// can park in that room (and have its clients joined to them). Shared by worker.js and local-relay.mjs.
//
// The server sends two headers with the WebSocket upgrade to /v1/host/<room>:
//   Matrix-Host-Key:    its ML-DSA-87 public key, base64
//   Matrix-Host-Proof:  <unix seconds>.<base64 ML-DSA-87 signature, context "Matrix relay host">
// over "matrix-relay-host-v1\n<relay host name>\n<room>\n<unix seconds>". The relay accepts it when the
// room is the first 16 bytes of SHA-256(SHA-384(key)) (as RelayRoom.name in Swift), the signature
// verifies, the host name is its own and the time is within MAX_SKEW of its clock. Only the relay
// sees the headers (they go out under TLS), and a proof is only good for this relay, room and time.
import { ml_dsa87 } from '../web/vendor/noble-post-quantum.js';

export const KEY_HEADER = 'matrix-host-key';
export const PROOF_HEADER = 'matrix-host-proof';
const CONTEXT = new TextEncoder().encode('Matrix relay host');
const MAX_SKEW = 600;                       // seconds
const PUBLIC_KEY_BYTES = 2592, SIGNATURE_BYTES = 4627;

const fromBase64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const hex = (b) => Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');
/** A host name without its port or IPv6 brackets, lower case: what both sides sign. */
export const bareHost = (host) => String(host ?? '').toLowerCase().replace(/:\d+$/, '').replace(/^\[(.*)\]$/, '$1');

export async function roomOf(publicKey) {
  const id = new Uint8Array(await crypto.subtle.digest('SHA-384', publicKey));
  return hex(new Uint8Array(await crypto.subtle.digest('SHA-256', id)).slice(0, 16));
}

/** Whether the headers prove the right to park in `room` at the relay named `host`. Never throws. */
export async function verifyHostProof({ key, proof, room, host, now = Date.now() / 1000 }) {
  try {
    if (typeof key !== 'string' || typeof proof !== 'string' || key.length > 4096 || proof.length > 7000) return false;
    const m = proof.match(/^(\d{1,12})\.([A-Za-z0-9+/=]+)$/);
    if (!m || Math.abs(now - Number(m[1])) > MAX_SKEW) return false;
    const pk = fromBase64(key), sig = fromBase64(m[2]);
    if (pk.length !== PUBLIC_KEY_BYTES || sig.length !== SIGNATURE_BYTES) return false;
    if (await roomOf(pk) !== room) return false;
    const signed = new TextEncoder().encode(`matrix-relay-host-v1\n${bareHost(host)}\n${room}\n${m[1]}`);
    return ml_dsa87.verify(sig, signed, pk, { context: CONTEXT });
  } catch {
    return false;
  }
}
