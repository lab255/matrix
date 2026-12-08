# Matrix wire protocol, version 1 (session generation 2: post-quantum)

This describes what travels between a Matrix server and its clients. The Swift implementation in
`Sources/MatrixProtocol`, `Sources/MatrixCrypto` and `Sources/MatrixTransport` is the reference;
`web/matrix.js` is a second implementation tested against it.

## Layers

| Layer | What it is |
|---|---|
| Transport | One WebSocket connection (`ws://` or `wss://`). Every message is binary. |
| Session | A post-quantum handshake (ML-KEM-1024 + P-384, ML-DSA-87), then encrypted records. Authenticates both ends and hides content from any relay. |
| Channels | Records carry a channel number; messages on different channels interleave. |
| Messages | JSON on the control channel, compact binary on the input and video channels. |

Nothing above the transport depends on WebSocket. Another transport only has to deliver an ordered,
reliable sequence of binary messages of up to 65535 bytes.

## Session: post-quantum handshake

Generation 2 of the session replaces generation 1 (`Noise_XX_25519_AESGCM_SHA256`) entirely, and
the two do not interoperate: a peer of the other generation fails the handshake. It was made in
response to the December 2026 advisories (NSA "Immediate Actions to Push Toward Post-Quantum",
CSA PP-26-4956, and others), which no longer approve 256-bit elliptic curves such as X25519 and
ask for CNSA 2.0 algorithms. ML-KEM-1024, ML-DSA-87, AES-256 and SHA-384 are the CNSA 2.0
algorithms. P-384 is CNSA 1.0, kept alongside ML-KEM as a hybrid, so the session stays secret as long
as either ML-KEM-1024 or P-384 holds.

| | |
|---|---|
| Protocol name | `Matrix2_XX_MLKEM1024+P384_MLDSA87_AESGCM_SHA384` (47 bytes, zero-padded to 48 as the initial hash) |
| Prologue | the ASCII bytes `matrix/2` |
| Key exchange | ephemeral ML-KEM-1024 (FIPS 203) and ephemeral P-384 ECDH |
| Identity | ML-DSA-87 (FIPS 204) per device, signing the transcript |
| Hash, KDF | SHA-384; Noise's HKDF over HMAC-SHA-384 |
| Cipher | AES-256-GCM (the first 32 bytes of each 48-byte HKDF output are the key) |

The state machine is Noise's (`h`, `ck`, MixHash, MixKey, EncryptAndHash, DecryptAndHash, Split;
Noise specification revision 34, sections 5.1 and 5.2) with SHA-384 as the hash. The client is
the initiator. The three messages:

```
-> ekem, eec
<- kemct, eec, [kem + ecdh], {id}, {sig}
-> {id}, {sig}
```

- `ekem`: the initiator's ephemeral ML-KEM-1024 encapsulation key, 1568 bytes. MixHash.
- `eec`: a P-384 ephemeral public key, uncompressed (X9.63, 97 bytes). MixHash.
- `kemct`: the responder's encapsulation to `ekem`, 1568 bytes. MixHash.
- `[kem + ecdh]`: MixKey(ML-KEM shared secret ‖ P-384 shared secret), 32 + 48 bytes. The
  responder does it after sending its `eec`; the initiator after reading it.
- `{id}`: EncryptAndHash(the sender's ML-DSA-87 public key, 2592 bytes).
- `{sig}`: EncryptAndHash(ML-DSA-87 signature, 4627 bytes) over the handshake hash `h` as it is
  right after `{id}`, with the context string `matrix handshake: responder` (message 2) or
  `matrix handshake: initiator` (message 3). The reader checks the signature against the `{id}` it
  just decrypted, and ends the session if it does not verify.
- Each message ends with EncryptAndHash(payload); payloads are empty. With empty payloads the
  messages are 1665, 8932 and 7267 bytes. A handshake message of more than 16384 bytes ends the connection.

Each signature covers the whole transcript up to the signer's identity: both ephemeral keys, the
KEM ciphertext, and (in message 3) the responder's identity and signature. An attacker in the
middle has a different transcript on each side and cannot carry a signature across; the AEAD tags
under the derived key confirm that both ends hold the same shared secret.

After the third message, Split gives one key per direction, and each WebSocket message is one
transport message: AES-256-GCM, 12-byte nonce of four zero bytes followed by a 64-bit big-endian
counter starting at 0, empty associated data, 16-byte tag appended. A message that fails to
decrypt ends the session.

Implementations: `Sources/MatrixCrypto/Handshake.swift` (CryptoKit, macOS 26 or later) and
`web/matrix.js` (WebCrypto for P-384, AES-GCM and SHA-384; a vendored bundle of
`@noble/post-quantum` 0.7.1 for ML-KEM-1024 and ML-DSA-87). `scripts/vendor-pq` rebuilds the bundle
with `npm ci` from the lockfile in `scripts/vendor-pq.d`, and records its SHA-256 beside it
(`web/vendor/noble-post-quantum.js.sha256`); `scripts/vendor-pq --check` confirms that a fresh build is
identical, and `scripts/interop` checks the file against the recorded hash. ML-KEM encapsulation and
ML-DSA signing are randomised, so there are no fixed test vectors; `scripts/interop` runs the
JavaScript client against the Swift server.

### Identity and pairing

Each device has a long-lived ML-DSA-87 identity, stored as its 32-byte seed. It is known by its
**key ID**, the SHA-384 hash of its public key (48 bytes, 96 hex digits): that is what links,
Bonjour advertisements (`pk` in the TXT record), the server's paired list and the viewer's saved
Macs hold, and what a client pins. Identity files hold the 4 bytes `MXI2` followed by the seed; a
generation-1 file (a 32-byte X25519 key) is kept as `<name>.gen1` and replaced by a new identity, so
every device pairs again after the update, and a server drops generation-1 entries from its paired
list. A file that is neither is an error: a device never quietly becomes another. The
server's key ID and a one-time pairing token are given to a new client out of band, as a link:

```
matrix://HOST:PORT?pk=<server key ID, 96 hex digits>&token=<32 hex digits>
```

- `&tls=1` is added when the server's WebSocket listener uses TLS (`wss://`). The certificate
  does not need to be trusted; the server is authenticated by `pk`.
- The browser form of the link is `http(s)://HOST:PORT/#pk=…&token=…&ws=<WebSocket port>`. The
  fragment never leaves the browser, and the page removes it from the address bar once read.
- The client must check that the key ID of the identity the server presents in the handshake equals `pk`,
  and end the session before sending anything if it does not. This is what stops an attacker in
  the middle from learning the token.
- The client sends the token in `hello`. The server then records the client's key ID as
  paired (its key ID), under the tenant the token was issued for. Tokens work once and expire after ten minutes.
- On later connections the client presents the same identity and needs no token.
- An unpaired client without a valid token gets `error` with code `unauthorized` and is disconnected.
- Through a relay the client must already hold `pk`: a relay could answer as any server, so a
  server's key is never learnt (trusted on first use) over one.
- Pairing by code (no link) is passkey entry, as in Bluetooth: the code is the value (below 10^6,
  so below 2^20) of the six digits, proved one bit per round (`pair.commit`, `pair.bit`,
  `pair.open`). Each commitment is bound to the session's handshake hash and both key IDs. A
  device in the middle runs a separate session with each end, so it cannot pass the client's proof
  on: it has to commit to each bit before the server reveals it, and a wrong guess ends the attempt
  and takes the code down. Whether the client opens or stops still tells it one bit per attempt,
  so its chance per code is at most 21/2^20 (about 1 in 50,000). Each failure is visible to the
  person (the viewer reports possible interception) and counts towards the server's back-off.
  Typing the same code into a second attempt would leak more, so a client refuses any code it has
  already been given in the last half hour; an honest server never shows the same code twice. A
  server allows 30 seconds for all 20 rounds once they start. The exchange uses SHA-384 alone, so
  it holds against a quantum computer; classical PAKEs such as CPace rest on elliptic curves. A
  pairing link (which carries `pk`) is stronger still and is preferred where it can be passed on.
- A client that reached a server by a key it cannot trust (from Bonjour, or learnt in the
  handshake after an address was typed) sets `proveServer` in `hello`. The server then shows a
  code even if the client is paired already, and a paired client that proves it is admitted under
  its existing record. Such a client treats a `welcome` that was not preceded by the whole
  exchange as an impostor (`unverified_server`). A server that cannot show a code refuses it.
- The `name` and `kind` in `hello` are the client's own claims. The server shows and logs them
  with control, formatting and line-breaking characters removed, cut to 80 and 16 characters.

## Records and channels

The plaintext of every transport message is a record:

```
channel u8 | flags u8 | payload (0..65517 bytes)
```

- `flags` bit 0 is `FIN`. A message is the concatenation of the payloads of consecutive records
  on one channel, ending with the record that has `FIN` set.
- A sender finishes one message on a channel before starting the next on that channel, but may
  interleave records of other channels.
- Receivers reject messages larger than 32 MiB.

| Channel | Number | Content |
|---|---|---|
| control | 0 | One JSON object per message |
| input | 1 | One binary input event per message |
| video | 2 | One encoded frame per message |
| clipboard | 3 | Reserved |
| audio | 4 | One Opus packet per message |

All multi-byte integers in binary messages are big-endian.

## Control messages

Each is a JSON object with a string field `t` naming the type; the other fields sit beside it.
Unknown fields must be ignored. `tid` is a small integer the server assigns to each target for
the life of the connection.

### Client to server

| `t` | Fields | Meaning |
|---|---|---|
| `hello` | `v` (1), `name`, `kind` (`native`, `web`, `probe`), `pairToken`?, `pairRequest`?, `proveServer`? | Must be the first message. An unpaired client without a token may set `pairRequest: true`: the server then shows a random 6-digit code on its screen (system CSPRNG, new for each request, known only to the server) and answers `pair.prompt`; nothing else is accepted (or answered) until the client has proved it holds the code, over this session, with the passkey exchange below. A second request from the same client takes over the one on show, unless the exchange had started (then the code is spent and both are refused with `unauthorized`); one from another client meanwhile is `busy`. Every request that ends without a pairing (wrong code, cancelled, expired, or the client leaving) takes the code down and makes the next new request, from any client, wait: 2 s, 10 s, 1 min, 5 min, 15 min, then 1 h each time; until then requests get `error` `rate_limited`. A pairing resets it, as does a day without failures. The limit is server-wide because keys and addresses cost an attacker nothing. |
| `pair.prompt` | `server` | Server to client: type in the code shown on `server`'s screen. |
| `pair.commit` | `round`, `c` (hex) | Client to server, round `i` of 20: `c` = SHA-384(`matrix pair passkey v1` ‖ `h` ‖ client key ID ‖ server key ID ‖ `i` (1 byte) ‖ bit `i` of the typed code (1 byte) ‖ `n`), with `n` 32 fresh random bytes and `h` the handshake hash of this session. |
| `pair.bit` | `round`, `bit` | Server to client: bit `round` of the code on its screen, sent only after that round's commitment. |
| `pair.open` | `round`, `n` (hex) | Client to server: opens the commitment, sent only if the server's bit equals the client's. The server recomputes `c`; a mismatch (or any message out of order) is `error` `bad_code` and spends the code. After round 19 the client is paired and gets `welcome`. A client whose bit differs stops and sends nothing more. |
| `subscribe` | `tid`, `codecs` (most preferred first) | Start video for a target. Replaces any earlier subscription to it. |
| `unsubscribe` | `tid` | Stop video. Answered with `stream.end`. |
| `keyframe` | `tid` | Ask for a keyframe (rate limited by the server). |
| `control.request` | `tid`, `force` | Ask to become the controller. `force` takes control from another client. |
| `control.release` | `tid` | Give up control. |
| `paste` | `tid`, `text`, `dryRun` | Type text on the target. A dry run only reports what cannot be typed. |
| `paste.cancel` | `tid` | Stop a paste in progress. |
| `clipboard.set` | `tid`, `text` | Put text on the target's clipboard through the target-side daemon. Fails with `no_daemon` when the target object's `daemon` is false. |
| `power` | `tid`, `action` | Press the target's power button (`press`), hold it until the machine switches off (`hold`), or press reset (`reset`). Needs control; fails with `no_power` when the target object's `power` is false. |
| `audio.subscribe` | `tid` | Start audio for a target (independent of video). Fails with `no_audio` when the target object's `audio` is false. |
| `audio.unsubscribe` | `tid` | Stop audio. Answered with `audio.end`. |
| `video.ack` | `stream`, `seq` | Sent for every frame as it is received. The server measures how far behind the client is from these, and adapts bitrate and frame rate to it. |
| `ping` | `id`, `ts` | Answered with `pong`. |

### Server to client

| `t` | Fields | Meaning |
|---|---|---|
| `welcome` | `v`, `server`, `clientId`, `tenant`, `targets` | Sent once after a valid `hello`. |
| `target` | a target object | A target changed (signal, HID state, controller). |
| `stream` | `tid`, `stream`, `codec`, `width`, `height`, `fps` | Video for `tid` follows on the video channel with this stream number. |
| `stream.end` | `tid` | No more video for `tid`. |
| `audio` | `tid`, `stream`, `codec` (`opus`), `sampleRate` (48000), `channels` (2) | Audio for `tid` follows on the audio channel with this stream number. |
| `audio.end` | `tid` | No more audio for `tid`. |
| `control` | `tid`, `holder`?, `you` | Who holds control now. Sent to every client that can see the target. |
| `paste.result` | `tid`, `typed`, `unmappable`, `dryRun`, `cancelled` | Outcome of a paste. |
| `leds` | `tid`, `leds` | Target keyboard LEDs: 1 Num Lock, 2 Caps Lock, 4 Scroll Lock. |
| `clipboard` | `tid`, `text` | Text copied on the target, from the target-side daemon. Sent only to a client that held control of the target continuously from the text's first byte to its end; otherwise (nobody in control, or any change of controller during the text, including release and retake) the whole text is discarded and never sent later. |
| `pong` | `id`, `ts` (echo), `st` | `st` is the server clock in microseconds, the clock used by video timestamps. |
| `error` | `code`, `message` | Codes: `unauthorized`, `version`, `expected_hello`, `bad_message`, `rate_limited`, `bad_code`, `no_target`, `no_signal`, `no_codec`, `no_control`, `hid_unavailable`, `no_daemon`, `no_audio`, `no_power`, `layout`, `busy`, `too_large`, `server_error`, `unexpected`. |

A target object: `tid`, `id`, `name`, `video`? (`width`, `height`, `fps`; absent without a signal),
`hid`, `hidReady`, `controller`? (a `clientId`), `layout`, `daemon` (the clipboard daemon has been heard from), `audio` (the target has sound), `power` (its power and reset buttons can be pressed).

Codecs: `hevc422` (HEVC Main 4:2:2 10), `hevc` (HEVC Main 4:2:0), `h264` (H.264 High 4:2:0).

## Video frames

```
stream u16 | seq u32 | ptsMicros u64 | flags u8 | reserved u8 | Annex B access unit
```

- `flags` bit 0: keyframe. Keyframes begin with their parameter sets (VPS, SPS, PPS for HEVC; SPS,
  PPS for H.264).
- `flags` bit 1: discontinuity. Frames before this one were not sent to this client; it is always a keyframe.
- `seq` counts frames produced for the stream. A gap means the server skipped frames for this
  client, and the next frame it sends carries the discontinuity flag.
- `ptsMicros` is the capture time on the server's monotonic clock. There is no frame reordering:
  decode and show frames in arrival order, as soon as they arrive.
- The first frame after `stream` is a keyframe.

### Still and quiet pictures

Frames identical to the one before are not sent once the picture has been still for half a
second, so an idle screen costs no bandwidth; clients should keep showing the last frame, and
must not treat silence on the video channel as a fault (`target` updates report a lost signal).
While only a small part of the picture changes, the server also lowers the bitrate.

### Congestion

The server times each frame from sending to its `video.ack`. Delay beyond the path's usual round
trip means frames are queueing somewhere, and the server responds in steps:

1. It lowers the stream's bitrate to just under the rate the client is actually receiving at, and
   raises it again in small steps once the delay has stayed low.
2. If the picture cannot be compressed that far, it encodes fewer frames per second.
3. If the path's limit stays very low (under about 2.8 Mbit/s), it sends the picture at half the
   width and height, announced by a new `stream` message with the new size, and tries the full
   size again after the path has been clear for a while.
4. If the client still falls more than 0.4 s behind, it stops sending to that client until the
   client has caught up, then resumes with a keyframe (flagged as a discontinuity).

A stream starts at a moderate bitrate and climbs to the configured one within about a second on
a path that keeps up. Clients that never acknowledge are judged by the server's own send backlog.
Viewers of one codec share an encoder, so its bitrate follows the slowest of them. A single
viewer that is far slower than all the others is instead moved to an encoder of its own: it
receives a new `stream` message for the same target with a new stream number, and must switch to
it (the first frame is a keyframe). Clients must therefore accept `stream` at any time, with a different size as well.

The server accepts control messages up to 1 MiB and input messages up to 64 bytes from clients,
and nothing on the other channels; `paste` text is limited to 256 kB. Until a client has been
admitted (`welcome`), control messages are limited to 4096 bytes, a first message that cannot be
decoded ends the connection, and the server keeps only a bounded number of such connections (32 by default),
closing the oldest to make room for a new one; one that has not been admitted within 10 seconds
is closed anyway (a pairing request waits for its code for 3 minutes).

## Audio packets

```
stream u16 | seq u32 | ptsMicros u64 | reserved u16 | Opus packet
```

Each packet is 20 ms of 48 kHz stereo, with no container. Play packets as they arrive behind a
small cushion (40 ms is enough on a good path); when more than about 120 ms is waiting, drop
packets to stay in step with the picture. A gap in `seq` means the server skipped packets for a
client that was behind. Audio is not acknowledged.

## Input events

Only the controller's input is acted on; anything else is dropped without an error.

```
type u8 | tid u16 | fields
```

| Type | Name | Fields |
|---|---|---|
| 1 | key down | `usage u16`: USB HID keyboard-page usage, modifiers included (0xE0 to 0xE7) |
| 2 | key up | `usage u16` |
| 3 | pointer, absolute | `x u16`, `y u16`: 0 to 32767 across the target's screen |
| 4 | pointer, relative | `dx i16`, `dy i16` |
| 5 | buttons | `mask u8`: full state; bit 0 left, 1 right, 2 middle, 3 back, 4 forward |
| 6 | wheel | `dy i16`, `dx i16`: 1/120ths of a detent; positive is up and right |
| 7 | consumer key | `usage u16` (consumer page), `down u8` |
| 8 | release all | none |

Keys are physical positions, so the client never needs to know the target's layout. Text entry
that depends on the layout goes through `paste`, which the server maps using the target's
configured layout.

When control of a target changes hands, the server releases every key and button on it first.

A client whose record on the server says `"access": "view"` can watch and listen but not take
control: `control.request`, `paste`, `clipboard.set` and `power` are answered with `error`
`no_control`, and its input is dropped like anyone's who is not the controller.

## Future: relays and account identity

Neither is implemented. This is where they are meant to go, and the code has a seam for each.

**Relays as an ordinary way to reach a Mac.** A relay stays what it is now: an untrusted pipe
that joins two WebSockets and sees ciphertext only. Nothing in the session changes. What
changes is the viewer, which today saves one kind of address per Mac. `Route` (`MatrixClient`) is
either `direct(host, port, tls)` or `relay(host, port, tls, room)`, and a saved Mac yields a list of
routes tried in order with the same pinned key, so whichever answers is that Mac or fails the
handshake. A Mac will then be saved with its relay beside its addresses (direct first, relay as
the fallback), and the server will advertise its relay to admitted clients (a field in `welcome`)
so that a viewer paired at home can find it from elsewhere. Rules that already hold and must keep
holding: a relayed route is only used with the key pinned; the relay's TLS certificate is
verified (it is a public server) while a direct route's is not; the room name is derived from
the server key (`RelayRoom`), so it is not a secret and gives no access; the host's relay secret
only limits who may park in a room, and is only sent under TLS.

**Identity from an account (account.able.online).** Today a client is admitted because its
key ID is in the server's paired list, and gets onto that list with a pairing link or a code.
The server asks a list of `ClientAuthenticator`s who a client is, given the key it proved in the
handshake and its `hello`; the paired list (`PairedKeys`) is the only one. The account service
adds a second: after signing in, each device gets a short-lived certificate from the service,
a signature over (account id, device key ID, expiry, access), and a server signed in to the same
account knows the account's signing key. The client puts the certificate in `hello` (a new
optional field, ignored by older servers, which fall back to pairing); the authenticator checks
the signature, the expiry and that the certified key is the one the handshake proved, and
returns a client record without anything being written to the paired list. Devices of one
account then trust each other without a code, and the certificate's access level maps onto the
same `view`/`control` decision in `Authorizer`. Authenticators are asked again whenever trust is
reloaded, which is how an expired or revoked certificate ends a running session. The other
direction, the viewer trusting a Mac it has never seen, works the same way with a certificate for
the server's key in `welcome`, checked against the key pinned from the handshake before the Mac
is saved; without an account, the passkey exchange of a pairing by code is what binds the two
keys. The account service never sees session keys or traffic, and a
server keeps working with its paired list when the service cannot be reached.
