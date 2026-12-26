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
  person (the viewer reports possible interception) and counts towards the server's back-off,
  which applies to every client: keys and addresses cost an attacker nothing. A request that ends
  before any bit was revealed (withdrawn, cancelled on the server, or left to expire) taught its
  sender nothing about any code, so it only makes further requests from the same source wait;
  otherwise anyone could shut pairing off for everyone by asking and walking away. The person at
  the server can also ignore requests for 15 minutes from the prompt.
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
| `hello` | `v` (1), `name`, `kind` (`native`, `iphone`, `ipad`, `web`, `probe`, `agent`), `pairToken`?, `pairRequest`?, `proveServer`? | Must be the first message. An unpaired client without a token may set `pairRequest: true`: the server then shows a random 6-digit code on its screen (system CSPRNG, new for each request, known only to the server) and answers `pair.prompt`; nothing else is accepted (or answered) until the client has proved it holds the code, over this session, with the passkey exchange below. A second request from the same client takes over the one on show, unless the exchange had started (then the code is spent and both are refused with `unauthorized`); one from another client meanwhile is `busy`. Every request that ends without a pairing (wrong code, cancelled, expired, or the client leaving) takes the code down and makes the next new request, from any client, wait: 2 s, 10 s, 1 min, 5 min, 15 min, then 1 h each time; until then requests get `error` `rate_limited`. A pairing resets it, as does a day without failures. The limit is server-wide because keys and addresses cost an attacker nothing. |
| `pair.prompt` | `server` | Server to client: type in the code shown on `server`'s screen. |
| `pair.commit` | `round`, `c` (hex) | Client to server, round `i` of 20: `c` = SHA-384(`matrix pair passkey v1` ‖ `h` ‖ client key ID ‖ server key ID ‖ `i` (1 byte) ‖ bit `i` of the typed code (1 byte) ‖ `n`), with `n` 32 fresh random bytes and `h` the handshake hash of this session. |
| `pair.bit` | `round`, `bit` | Server to client: bit `round` of the code on its screen, sent only after that round's commitment. |
| `pair.open` | `round`, `n` (hex) | Client to server: opens the commitment, sent only if the server's bit equals the client's. The server recomputes `c`; a mismatch (or any message out of order) is `error` `bad_code` and spends the code. After round 19 the client is paired and gets `welcome`. A client whose bit differs stops and sends nothing more. |
| `subscribe` | `tid`, `codecs` (most preferred first), `display`? | Start video for one display of a target: the one whose `id` is `display`, or the first without it. Replaces any earlier subscription to the target, so switching displays is subscribing again. An unknown `display` is `error` `no_display` and changes nothing. |
| `unsubscribe` | `tid` | Stop video. Answered with `stream.end`. |
| `keyframe` | `tid` | Ask for a keyframe (rate limited by the server). |
| `control.request` | `tid`, `force` | Ask to become the controller. `force` takes control from another client. |
| `control.release` | `tid` | Give up control. |
| `paste` | `tid`, `text`, `dryRun` | Type text on the target. A dry run only reports what cannot be typed. |
| `paste.cancel` | `tid` | Stop a paste in progress. |
| `clipboard.set` | `tid`, `text` | Put text on the target's clipboard through the target-side daemon. Fails with `no_daemon` when the target object's `daemon` is false. |
| `power` | `tid`, `action`, `confirm`? | Press the target's power button (`press`), hold it until the machine switches off (`hold`), press reset (`reset`), switch it off and on again (`cycle`, which needs `confirm: true`), stop a cycle that is running (`cancel`), or send a Wake-on-LAN packet (`wake`). See [Power and wake](#power-and-wake). |
| `record` | `tid`, `on`, `display`? | Start or stop recording the target's picture on the server: one display, or all of them without `display`. Needs control access. See [Recording](#recording). |
| `audio.subscribe` | `tid` | Start audio for a target (independent of video). Fails with `no_audio` when the target object's `audio` is false. |
| `audio.unsubscribe` | `tid` | Stop audio. Answered with `audio.end`. |
| `video.ack` | `stream`, `seq` | Sent for every frame as it is received. The server measures how far behind the client is from these, and adapts bitrate and frame rate to it. |
| `view.quality` | `tid`, `width`?, `height`?, `bitrate`?, `fixedSize`? | How good a picture this client wants. Only for servers with the feature `view.quality`. See [Picture quality](#picture-quality). |
| `display.mode` | `tid`, `display`?, `mode`? (`width`, `height`, `hidpi`?) | Set a display of the target to one of its `modes`, or without `mode` back to its own. Only for servers with the feature `display.mode`. See [Display resolution](#display-resolution). |
| `ping` | `id`, `ts` | Answered with `pong`. |
| `access.check` | `tid`, `x`?, `y`? | May I type (without `x` and `y`), or click at that pointer position, now? Answered with `access.state`. If a person has to agree, asking this is what asks them. Only for servers with the feature `app.rules`. See [App rules](#app-rules). |
| `layout.set` | `tid`, `layout`? | The keyboard layout the target's system is set to: one of `welcome.layouts`, or none to go back to the server's configuration. Refused with `error` `layout` for a target that reads its own. Only for servers with the feature `layout.set`. |

### Server to client

| `t` | Fields | Meaning |
|---|---|---|
| `welcome` | `v`, `server`, `clientId`, `tenant`, `targets`, `features`?, `layouts`? | Sent once after a valid `hello`. `features` names the optional messages and events this server takes (`view.rate`, `input.keychar`, `app.rules`, `layout.set`, `view.quality`, `display.mode`); a client sends them to no other. `layouts` are the names `layout.set` accepts. A target whose video source the server is still opening is listed without `video`; a `target` message follows when it is known. |
| `target` | a target object | A target changed (signal, HID state, a power cycle's progress, recording). Sent to every client that can see the target. |
| `stream` | `tid`, `stream`, `codec`, `width`, `height`, `fps`, `display`?, `reduced`? | Video for `tid` follows on the video channel with this stream number. `display` is the `id` of the display it shows. `reduced`: the picture is smaller than the client wants, because its path is slow. |
| `stream.end` | `tid` | No more video for `tid`. |
| `audio` | `tid`, `stream`, `codec` (`opus`), `sampleRate` (48000), `channels` (2) | Audio for `tid` follows on the audio channel with this stream number. |
| `audio.end` | `tid` | No more audio for `tid`. |
| `control` | `tid`, `holder`?, `you` | Who holds control now. Sent to every client that can see the target. |
| `paste.result` | `tid`, `typed`, `unmappable`, `dryRun`, `cancelled` | Outcome of a paste. |
| `leds` | `tid`, `leds` | Target keyboard LEDs: 1 Num Lock, 2 Caps Lock, 4 Scroll Lock. |
| `clipboard` | `tid`, `text` | Text copied on the target, from the target-side daemon. Sent only to a client that held control of the target continuously from the text's first byte to its end; otherwise (nobody in control, or any change of controller during the text, including release and retake) the whole text is discarded and never sent later. Clients offer it (with a preview) rather than writing it to their own clipboard: software on the target is not trusted to change what the person copied on their own computer. |
| `access.state` | `tid`, `decision` (`allow`, `ask`, `block`), `app`?, `reason`? | The answer to `access.check`. After `ask` a person has been asked, and another `access.state` follows with their answer. |
| `pong` | `id`, `ts` (echo), `st` | `st` is the server clock in microseconds, the clock used by video timestamps. |
| `error` | `code`, `message` | Codes: `unauthorized`, `version`, `expected_hello`, `bad_message`, `rate_limited`, `bad_code`, `no_target`, `no_signal`, `no_codec`, `no_control`, `hid_unavailable`, `no_daemon`, `no_audio`, `no_power`, `no_wake`, `confirm`, `no_display`, `no_recording`, `recording_stopped`, `layout`, `display_mode`, `app_blocked`, `app_approval`, `busy`, `too_large`, `server_error`, `unexpected`. |

A target object: `tid`, `id`, `name`, `video`? (`width`, `height`, `fps`; absent without a signal),
`hid`, `hidReady`, `controller`? (a `clientId`), `layout`, `daemon` (the clipboard daemon has been heard from), `audio` (the target has sound), `power` (its power and reset buttons can be pressed).

These fields were added later. A server that predates them leaves them out, and a client must
treat an absent one as "no" (or, for `displays`, as one display described by `video`):

| Field | Meaning |
|---|---|
| `wake`? | `power` with `wake` will work: the server knows the target's network address, or the target is the server's own Mac. |
| `waking`? | The server has just woken the server Mac's own displays (asked to, or because a viewer started watching or the controller used the keyboard or pointer) and is waiting for a picture that has changed since. Absent once there is one, or after 8 s. |
| `powerStep`? | A power cycle is running: `off` (the button is held), `wait`, or `on` (the button is pressed again). Absent when none is. |
| `displays`? | The target's displays, in order: each `id`, `name`, `video`? (as above; absent without a signal), `recording`? and, where its resolution can be set, `modes`, `mode` and `modeChosen`? (see [Display resolution](#display-resolution)). `video` of the target is the first display's. |
| `canRecord`? | `record` will work for this client: the server lets clients start and stop recordings, the target is not one it always records, and the client may do more than watch. |
| `recording`? | At least one display of the target is being recorded. |
| `layoutSource`? | How the server knows `layout`: `detected` (read from the target's own system; `layout` is then the name shown there), `configured`, `chosen` (with `layout.set`), or `assumed` (nobody has said). |
| `app`? | The app on the target's screen: `id`? (bundle identifier), `name` and `rule` (`allow`, `ask`, `block`) for this client. Sent where the rules restrict the client. |
| `viewOnly`? | This client may only watch the target (see [Input events](#input-events)). Absent for a client that may control it. |

`app`, `canRecord` and `viewOnly` describe the client the message is sent to, so two clients can be sent
different target objects for the same target.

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
   raises it again once the delay has stayed low: quickly up to nine tenths of the rate that last
   gave trouble, then in growing steps.
2. If the picture cannot be compressed that far, it encodes fewer frames per second.
3. If the path is too slow for the picture's size, it sends the picture smaller: at 3/4, 1/2 or
   about 1/3 of its width and height. Each change is announced by a new `stream` message with the
   new size and `reduced`. The size goes up again, a step at a time, when the bitrate the path
   allows is enough for it; a size that did not hold is tried again later and later, up to two
   minutes apart.
4. If the client still falls more than 0.4 s behind, it stops sending to that client until the
   client has caught up, then resumes with a keyframe (flagged as a discontinuity).

A stream starts at a moderate bitrate and climbs to the configured one within about a second on
a path that keeps up. Clients that never acknowledge are judged by the server's own send backlog.
Viewers of one codec share an encoder, so its bitrate follows the slowest of them. A single
viewer that is far slower than all the others is instead moved to an encoder of its own: it
receives a new `stream` message for the same target with a new stream number, and must switch to
it (the first frame is a keyframe). Once its path has kept up for 15 s it goes back to the shared one. Clients must therefore accept `stream` at any time, with a different size as well.

### Picture quality

`view.quality` says how good a picture a client wants of a target: at most `width` and `height`
pixels (the display's picture is scaled down to fit, never up), at most `bitrate` bits per second,
and with `fixedSize` no smaller size on a slow path, only fewer frames. Everything absent is
automatic. It holds for the connection, may be sent before `subscribe`, and while watching is
answered with a new `stream`. `reduced` in a `stream` message means smaller than this. Sending the
same quality again has the server forget what it has learnt about the path and try the best at
once. The frame rate is asked for with `view.rate`.

Viewers wanting the same quality share an encoder. The server keeps a bounded number of encoders
for qualities other than automatic.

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
| 3 | pointer, absolute | `x u16`, `y u16`: 0 to 32767 across the display the controller is subscribed to (the first, if none) |
| 4 | pointer, relative | `dx i16`, `dy i16` |
| 5 | buttons | `mask u8`: full state; bit 0 left, 1 right, 2 middle, 3 back, 4 forward |
| 6 | wheel | `dy i16`, `dx i16`: 1/120ths of a detent; positive is up and right |
| 7 | consumer key | `usage u16` (consumer page), `down u8` |
| 8 | release all | none |
| 9 | key down, with its character | `usage u16`, `char u32`, `base u32`, `flags u8` (bit 0: a dead key). Only for servers with the feature `input.keychar`. |

Types 1 and 2 are physical positions: what a key gives depends on the target's layout. With type 9
the client also says what the key stands for on its own keyboard, and the server presses whatever
gives the same on the target. `char` is the code point with the modifiers held (0 for none) and
`base` the one without any (0 if not known). A dead key has its accent in `char` and flag bit 0;
the key after it carries the composed character. The key goes up with type 2 and the usage it went
down with, which the server matches to the key it pressed. With Ctrl or GUI held the key with the
same letter is pressed (⌘Z is undo at both ends); where the target's layout is `assumed`, or has no
such character, the position is used as it is. Modifiers are sent as types 1 and 2. Text of any
length goes through `paste`, mapped with the same layout.

When control of a target changes hands, the server releases every key and button on it first.

A client whose record on the server says `"access": "view"` can watch and listen but not take
control: `control.request`, `paste`, `clipboard.set`, `power` (every action, `wake` included) and
`record` are answered with `error` `no_control`, and its input is dropped like anyone's who is
not the controller. The server tells such a client so, with `viewOnly` in each target object it
is sent (and `canRecord` false), so that it need not offer what would be refused.

## App rules

A server may hold back input depending on the app it would reach (docs/running.md, "App rules").
It checks the input itself, whatever the client does: typing against the app in front, clicks and
scrolling against the app under the pointer. Input that is not allowed is dropped, with `error`
`app_blocked`, or `app_approval` when a person at the server has been asked and has not answered;
the errors are limited to one every few seconds, not one per event. Pointer movement, modifiers
by themselves and everything being let go of always pass, so that nothing is left held down.
`paste` is refused the same way, and stops if an app that is not allowed comes to the front.

A client that acts by itself sends `access.check` first and waits for `allow`.

A client's `kind` decides which rules it is under. It is the client's own claim: the rules guard
against mistakes, not against a paired client that lies. `agent`, once claimed, stays with the
client's key until the owner changes it.

## Displays

A target has one display or several: the screens of a Mac that shares itself, or one capture
card for each video output of another machine. The target object lists them, and a client watches
one at a time. Each display has its own source and its own encoders, which run only while
somebody watches it (or it is being recorded), so displays nobody looks at cost nothing.

`subscribe` without `display` shows the first, which is all a client that knows nothing of
displays ever asks for; such a client keeps working unchanged.

### Display resolution

A display that can be set to other resolutions lists them as `modes` (each `width` and `height` in
points, `hidpi` when a point is drawn with more than one pixel), with the present one as `mode`.
This is so for a Mac that shares its own screen, and only in what is sent to clients that may
control it. `display.mode` sets one. It changes the real display, for whoever sits at it too, so
it is refused with `no_control` while another client is in control, and to clients of kind
`agent`; `display_mode` says it could not be done. `modeChosen` is present while a client's choice
is in force. The display goes back to its own resolution when that client has stopped watching it
for 10 seconds, and when the server ends.

A resolution changed at the Mac itself is picked up within a moment, and announced like any
other change of size.

An absolute pointer position is relative to the display the controller is subscribed to. What
the server does with it depends on how the target is driven:

- **A Mac sharing its own screen** (`"serial": "local"`): the position is placed within that
  display's bounds on the desktop, so the pointer lands where it was aimed on any display.
- **A HID bridge**: the bridge is a single absolute pointing device, and the target's operating
  system decides what area it covers: usually the primary display alone, on some systems the whole
  desktop. The server cannot know which. By default a position is passed through unchanged, which
  is right for the display that area corresponds to (the primary one, as a rule) and wrong for the
  others; use relative pointer mode there. Where the device does cover the whole desktop, the
  configuration can say which part of it each display is (`pointer` on the source, see
  running.md), and positions are then scaled into that part.

Relative movement, buttons, the wheel and keys are not tied to a display.

## Power and wake

`power` acts on the machine itself, so every action needs control access (`"access": "view"`
clients get `no_control`). Beyond that:

| Action | Needs | What happens |
|---|---|---|
| `press`, `hold`, `reset` | to be the controller; `power` true | One pulse on the bridge's power or reset line (250 ms, 6 s, 250 ms). Clients choose the action, never the duration. Refused with `busy` while a longer press of the same button is still under way. |
| `cycle` | to be the controller; `power` true; `confirm: true` | Off and on again: the power button is held for 6 s, left alone for 4 s, then pressed for 250 ms. |
| `cancel` | to be the controller | Stops a running cycle before its next step. |
| `wake` | control access; `wake` true | A Wake-on-LAN magic packet for the target's configured hardware address: UDP to ports 9 and 7, broadcast on each of the server's local networks (or to the configured broadcast address). For the server's own Mac (a `screen` source), its displays are woken by declaring user activity to macOS; `no_wake` if macOS refuses. |

A power cycle is timed by the server, not the client: once started it runs to the end even if
the client that asked for it disconnects or loses control, so a dropped connection cannot leave
the machine switched off. Its progress is `powerStep` in the target object, sent to everyone
watching. While one runs, `press`, `hold`, `reset` and `cycle` are refused with `busy`. `cancel`
stops it where it is, and **leaves the machine switched off** unless the cycle had already reached
`on`: during `off` the hold already under way still completes (the bridge ends a pulse by itself
and cannot be told to stop one), but the machine is not switched on again; during `wait` nothing
more is pressed. A client offering `cancel` must say so, not merely "cancel".

The bridge starts a line's timer afresh with every pulse, so a short press sent during a longer
one would end it early: a `press` during a `hold` would let the button go after 250 ms, and the
machine being forced off would stay on. The server therefore refuses, with `busy`, any press that
would end before the one under way on the same line does, also after a cycle was cancelled during
`off`. A press that lasts at least as long is accepted and simply keeps the button down. Power and
reset are separate lines and do not affect each other.

`cycle` without `confirm: true` is refused with `error`
`confirm`: the flag says a person was asked, and keeps a client from switching a machine off by
sending one wrong word.

`wake` needs control access but not control itself. The button presses are tied to the
controller because they interrupt whoever is working on the machine. A wake packet cannot do
that: it does nothing to a machine that is running, and a machine that is asleep or off has
nobody at its keyboard and often no working HID bridge to take control of. It is still more than
watching (it changes the machine's state and puts traffic on the server's network), so view-only
clients may not send it, and the server sends at most one per target per second. `wake` when the
target object's `wake` is false, or when the packet cannot be sent, is `error` `no_wake`.

The server logs every power action and wake with the client's id and name.

## Recording

The server can record a display's video to files on its own disk. The frames written are the
encoded frames viewers are sent (nothing is encoded twice), in fragmented MP4. Sound is not
recorded. A recording never contains control messages: text sent with `paste` or `clipboard.set`,
and pairing codes, are neither recorded nor logged. It does contain everything shown on screen,
which can include passwords as they are typed or pasted into a visible field.

`record` starts and stops it and needs control access, like `power`; it does not need control
itself, so someone supervising can record a session another client is driving. Clients may record
only where the server's configuration says so (`"recording": { "enabled": true }`; the default is
that they may not). It is refused with `no_recording` when it does not (`canRecord` false), when
asked to stop a target the configuration says is always recorded, or when the disk the recordings
go to is nearly full.

A recording ends by itself when that disk runs low (less than `recording.minFreeGB` free, 5 GB by
default, or 5% of a volume smaller than that allows) or when writing fails five times in a row.
The server then sends `error` `recording_stopped`, with the reason in `message`, to every client
that can see the target, as well as the `target` message that says it is no longer recorded: a
recording that stopped unnoticed is worse than none. A target the configuration says is always
recorded is recorded again when the disk allows.

Everyone who can see a target is told that it is being recorded, whoever started it: `recording`
in the target object (and on each display) changes, a `target` message goes to every client, and
clients connecting later see it in `welcome`. A client must show it for as long as it is true.

While a display is recorded its stream gets a keyframe at regular intervals (10 s by default),
so that the file can be searched and split; viewers of that display receive those keyframes too.
A recorder that lost frames asks for one more to resume from. After failures in a row it waits
before asking, 1 s and then twice as long each time up to a minute, so that a disk in trouble does
not turn into a run of keyframes for everyone watching.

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
