# Matrix: plan and overnight backlog

Matrix is a low-latency IP-KVM. A Mac captures a target's HDMI output, encodes it with the hardware
HEVC encoder, and streams it to native macOS and browser clients. Input goes back to the target
through an ATmega32U4 acting as a USB HID device. An optional daemon on the target sends its
clipboard out.

## Where things stand (2026-11-22)

Everything that can be built and checked without a person or hardware is built and passes
`scripts/check`. What needs you, in the order that unblocks the most:

1. **Allow camera access again** for "MatrixSpike" and "Matrix Server" (the server also asks for
   the microphone, for HDMI audio). MatrixSpike was allowed on 2026-11-17, but both apps were
   rebuilt on 2026-11-22 to fix a crash (see Findings), and an ad-hoc signed app loses its grant
   when rebuilt. The prompts appear when `scripts/capture-matrix` and `scripts/demo` are run.
2. **See the capture card through the whole system:** `scripts/demo` (server with
   `examples/hd60.json`, plus the viewer). The picture is the Mac's own HDMI output, so expect a
   hall of mirrors if the viewer sits on that display. Then try the `web:` link from
   `~/.matrix/server.log` in Safari and Chrome: HEVC in browsers has not been seen by anyone yet.
3. **Real-capture numbers:** `scripts/capture-matrix`, then read `spikes/out/results.txt`. This is
   the Phase 0 measurement that has been blocked all night, including the screen-to-capture delay.
4. **Firmware:** `brew tap osx-cross/avr && brew install avr-gcc avrdude`, then
   `make -C firmware/avr` (LUFA is already in `firmware/third_party`, which is not under version
   control). The AVR shell has only been parsed, never compiled or run.
5. **Decide about git.** Nothing has been committed; the directory is not a repository yet.

Things created outside this directory: `~/.matrix/` (server and viewer state from trying the
bundled apps: identity keys, paired clients, a log).

## Decisions (agreed with Eliot, 2026-11-16)

- **Clients:** native macOS and browser, both required.
- **Network:** LAN/VPN first. Must stay extensible to a Cloudflare Worker relay, so:
  - v1 transport is WebSocket (TLS) for both clients. Protocol is defined as logical channels
    (control, input, video, clipboard) independent of transport; QUIC/WebTransport/WebRTC can be
    added later as bindings.
  - Authentication and encryption live at the session layer (Noise handshake, static keys pinned
    at pairing), so a relay only sees ciphertext. Server must be able to dial out as well as listen.
- **Video:** HEVC by default, codec negotiated per viewer with H.264 fallback. Real-time mode, no
  frame reordering, IDR on demand only. Prefer 4:2:2 when the encoder accepts it. Annex B with
  in-band parameter sets on keyframes.
- **HID:** 32U4's USB faces the target; server talks to it over UART via a USB-TTL adapter.
  Composite device: boot keyboard, absolute mouse, relative mouse, consumer keys, vendor HID
  interface (for the daemon). COBS framing + CRC. Firmware releases all keys if heartbeats stop
  and reports LED state back.
- **Clipboard:** "outbound" means out of the target; needs the daemon (Rust), talking over the
  vendor HID interface. Paste-by-typing is required and runs on the server: per-target layout
  tables mapping a character to a sequence of chords (modifiers, AltGr, dead keys). Unmappable
  characters are reported before typing, never guessed.
- **Targets and tenancy:** multiple targets per server. A target is one capture device plus one
  serial port. Single implicit tenant in v1, but every record carries a tenant ID and all
  authorization goes through one check. Many viewers, one controller per target, explicit takeover.
- **Hardware on hand:** Elgato Game Capture HD60 S+ (UVC; 1920x1080@60 as `420v` NV12 and `yuvs`
  YUY2 4:2:2), a no-brand USB3 card (untested), ATmega32U4 board.

## How to build and run

- `scripts/spm build` / `scripts/t` (tests, compact output) / `scripts/t --filter MatrixHIDTests`.
  SwiftPM must run outside the agent sandbox. Tests use Swift Testing (no XCTest without Xcode).
- `matrix-server [--config file.json] [--state-dir dir] [--port n]` prints a one-time pairing link.
  With no config it serves a 1080p60 test pattern with a simulated HID bridge.
- `matrix-probe --link '<pairing link>' [--codec hevc422] [--seconds 5] [--paste text] [--json]`.
- Modules: `MatrixProtocol` (wire formats), `MatrixCrypto` (Noise XX), `MatrixTransport`
  (WebSocket + Noise + channels), `MatrixMedia` (sources, encoder, decoder), `MatrixHID` (serial
  protocol, reports, typing, controller, simulator), `MatrixServerCore`, `MatrixClient`.

## Constraints for unattended work on this machine

- Inside the agent sandbox: Swift/clang builds, SwiftPM, localhost sockets, and package registries
  (when the host is declared) all work.
- Outside the sandbox only: the hardware video encoder/decoder, and launching apps.
- Camera: bb.app has no camera entitlement, so nothing launched as a child of bb can capture.
  `spikes/MatrixSpike.app` is a separate bundle (id `dev.matrix.spike`) launched with `open`; it
  needs one "Allow" click on the macOS camera prompt. It is ad-hoc signed, so do not rebuild it
  after the grant or the grant is lost. Run it as:
  `open -W -n --stdout <file> --stderr <file> spikes/MatrixSpike.app --args <loopback args>`
- No Xcode, only Command Line Tools: use SwiftPM and hand-assembled app bundles. No `avr-gcc`
  installed: firmware logic is written as portable C and tested natively with clang; the AVR
  build waits for a toolchain.
- No git commits unless Eliot asks.
- Design every component so its tests run without the capture card: frame sources are
  `UVCSource`, `FileSource` (raw corpus in `spikes/corpus/`), and `TestPatternSource`.

## Backlog

Work top to bottom. Tick an item only when its check passes. Record measurements and surprises
under "Findings".

### Phase 0: spikes
- [x] Enumerate the HD60 S+ and its formats.
- [ ] Capture/encode/decode matrix on the real card (blocked on the camera prompt). Variants:
      HEVC Main 4:2:0; with low-latency rate control; Main 4:2:2 10 from `yuvs`; H.264
      low-latency; flash test (`--flash`); record a corpus for both formats (`--record`).
- [x] Same encoder matrix on synthetic frames (no camera needed), to learn which settings the
      encoder accepts. Tool: `spikes/encmatrix.swift`, output in `spikes/out/encmatrix.txt`.

### Phase 1: protocol and LAN path
- [x] `docs/protocol.md`: channels, message framing, handshake, video frame header, input
      messages, target addressing, version negotiation. (Vectors: the published Noise vector in
      `Tests/MatrixCryptoTests/Resources`, plus the JavaScript interop test.)
- [x] SwiftPM package with `MatrixProtocol` (framing and message codecs, pure Swift, tested).
- [x] `MatrixMedia`: frame sources, VideoToolbox encoder and decoder wrappers, keyframe on demand.
      (`UVCSource` is written but untested until the camera grant exists.)
- [x] Noise handshake and pairing (pinned static keys), tested against published Noise vectors.
      Pairing is a one-time token carried in `hello`; the client pins the server key from the link.
- [x] `matrix-server`: WebSocket listener, target registry, per-target shared encoder, viewer
      sessions, backpressure frame dropping, control arbitration.
- [x] `matrix-probe`: headless client that connects, decodes, and reports latency and drops.
      Check: server with `TestPatternSource` plus probe over localhost, end to end.
- [x] Native macOS viewer app (decode, display, keyboard/mouse capture with HID usages).
      Verified by statistics only (frames enqueued, renderer status); nobody has looked at the picture yet.

### Phase 1b: HID path
- [x] UART protocol spec (COBS, CRC, report types, heartbeat, LED state, flow control): `docs/hid-uart.md`.
- [x] Portable C firmware core with native unit tests; Swift encoder for the same protocol,
      checked against shared test vectors (`scripts/vectors`).
- [ ] LUFA firmware shell (needs AVR toolchain and the board).

### Phase 2: browser client
- [x] HTTPS serving from the server, browser client, WebCodecs decode, H.264 fallback,
      special-keys menu. Written as plain ES modules instead of TypeScript (no build step), and
      decoding on the main thread for now. Tested in headless Chromium (H.264 only there); the HEVC
      paths need a look in Safari and Chrome.

### Phase 3: paste and clipboard
- [x] Typing engine: layout table format, US, UK and German (dead keys) layouts, chord
      sequencing, unmappable-character preview, pacing, Caps Lock compensation.
- [ ] Vendor HID channel and Rust daemon.

### Done ahead of plan (2026-11-17)
- [x] Signal-loss detection: targets that stop producing frames are reported to clients and recover.
- [x] Cloudflare relay: `relay/worker.js` (Durable Object per server) and `relay/local-relay.mjs`;
      server dial-out with a pool of parked connections; `scripts/relaycheck [worker]`.
- [x] Optional TLS on both listeners, `scripts/make-cert`, built-in web server.
- [x] French layouts and JSON layout files.
- [x] Rust clipboard daemon (`daemon/`): framing tested, HID and clipboard access not run on a bridge.
- [x] AVR firmware shell (`firmware/avr`): written, not compiled (no AVR toolchain here).
- [x] App bundles (`scripts/bundle`) so the server can be granted camera access.

- [x] Congestion control: per-frame acknowledgements, bitrate set from measured delivery rate,
      frame-rate fallback, pause-and-resume for viewers far behind. `scripts/slowcheck [mbps] [s] [--calm]`.
- [x] Idle screens: frames identical to the previous one are not encoded (after half a second of
      stillness), and bitrate follows how much of the picture is changing.
- [x] Clipboard into the target through the daemon (`clipboard.set`), server client administration
      (`--list-clients`, `--unpair`, SIGHUP), viewer pointer capture, system-shortcut forwarding and full screen.
- [x] A viewer far slower than the others on the same codec is moved to a private encoder (at most
      two per target), so it no longer sets everyone's quality.
- [x] A source that goes quiet is rebuilt every few seconds, so an unplugged capture card or a target
      that changed resolution recovers by itself; viewers get new streams when the size changed.
- [x] Audio: Opus at 48 kHz stereo on its own channel, from a capture device or a test tone, played
      by the viewer (off by default) and the browser client. Tested with the tone; capture-card
      audio needs the microphone permission and has not been heard.
- [x] Power control: the bridge pulses the target's power and reset buttons through two pins
      (`power` message, bounded pulses that always end by themselves). Core tested; needs wiring to try.
- [x] Smaller pictures for streams whose path stays very slow, stepping back up as it clears (the
      encoder scales the frames itself). A viewer on a private encoder rejoins the shared one.
- [x] Picture quality chosen by each viewer, and the shared Mac's display resolution, from a list or
      matching the window. Setting the resolution has only been tried with a stand-in display.
- [x] Keyboard layouts cross-checked against the X keyboard configuration database
      (`scripts/check-layouts.py`): every single-key character of all built-in layouts agrees. The
      check moved the Windows-only parts of the UK layout into `uk-windows`.
- [x] Seven independent code reviews (Swift core; web, relay, firmware, viewer, daemon; the
      congestion, relay-pool and viewer code written afterwards; audio and source recovery;
      resolution switching and device start-up; the restructured start-up path and client audio;
      then both clients as a whole): 73 findings, all addressed except Worker-side backpressure
      (documented in `relay/README.md`). The later reviews found the server's source lifecycle and
      both clients' reconnect handling sound.
- [x] `scripts/check` runs every automated check; `scripts/capture-matrix` and `scripts/demo` are
      ready for when camera access exists.
- [x] `firmware/avr` parses against the real LUFA and avr-libc headers (`firmware/avr/syntax-check.sh`),
      and its HID report descriptors are checked by `firmware/avr/check_descriptors.py`.

### Needs a person or hardware
- [ ] Click "Allow" on the camera prompts (MatrixSpike, then Matrix Server; the server also asks for
      the microphone, for HDMI audio). Then run `scripts/capture-matrix` for the Phase 0 numbers on
      the real card, and `scripts/demo` to see the card through the server and viewer.
- [ ] Look at the native viewer and at the browser client in Safari and Chrome (HEVC paths).
- [ ] Install `avr-gcc` and LUFA, build `firmware/avr`, flash a board, test in a BIOS.
- [ ] Run `matrix-clipd` on a target with the bridge attached.
- [ ] Deploy the relay to Cloudflare if wanted.

### Later
Keyframe size cap (the first keyframe is 300 to 450 kB, about a second's worth on a 5 Mbit/s
path), decoding in a worker in the browser, a datagram transport (QUIC or WebTransport),
multi-tenant administration, iOS client.

## Findings

- 2026-11-16: HD60 S+ is plain UVC on macOS 27, no driver. Only 1080p60 advertised with the Mac's
  own HDMI output as the source.
- 2026-11-16: hardware HEVC session creation fails with -12908 inside the sandbox and succeeds
  outside it.
- 2026-11-16, encoder matrix on synthetic 1080p60 desktop-like frames, Apple M4, 20 Mbps target:
  - Standard rate control with `RealTime` and no reordering already emits one frame per input,
    in order, with no added frame delay. HEVC Main: encode p50 3.4 ms, decode p50 0.8 ms.
  - HEVC Main 4:2:2 10 is accepted by the hardware encoder and decodes as 4:2:2 (`p422`).
    Encode p50 3.7 to 4.7 ms. Fastest and steadiest with 10-bit biplanar input (`x422`); `yuvs`
    input works but has worse tail latency (p95 16 ms), so convert before encoding.
  - `EnableLowLatencyRateControl` is slower (p50 6.4 ms), rejects
    `PrioritizeEncodingSpeedOverQuality` (-12900), and silently downgrades a 4:2:2 profile request
    to 4:2:0. Do not use it for the 4:2:2 path; default to standard rate control.
  - H.264 High works either way (encode p50 5.3 to 6.8 ms).
  - Keyframes are about 600 KB against a 12 to 27 KB typical frame, a 25x to 50x spike. The
    transport must fragment them and the server should avoid them (on-demand only) and look at
    capping their size.
  - First frame of each session takes 20 to 100 ms (encoder warm-up); keep sessions alive.
- 2026-11-16: end to end on localhost, 1080p60 test pattern, release build, Noise-encrypted
  WebSocket: capture to decoded p50 6.1 ms / p95 13 ms (HEVC 4:2:2), 5.2 / 11.7 ms (HEVC 4:2:0),
  6.3 / 9.7 ms (H.264). No sequence gaps or decode errors. The only outlier is the first frame
  (100 to 150 ms, encoder start plus keyframe).
- 2026-11-16: the serial protocol needed a `credit` message (device to host) so that a full
  report queue does not stall the host until the next heartbeat. The firmware must implement it.
- 2026-11-16: SwiftPM cannot build inside the agent sandbox (atomic writes go through the system
  temp directory), so every build and test run is an unsandboxed command.
- 2026-11-17: browser client in headless Chromium decodes the H.264 fallback and paints it;
  that build has no HEVC decoder, so HEVC in browsers is untested. WebCrypto is unavailable on
  plain-http pages off localhost, so browsers on other machines need the server's TLS option.
- 2026-11-17: native viewer shows the 4:2:2 stream through `AVSampleBufferDisplayLayer` with
  capture-to-enqueue p50 about 5 ms on localhost (351 frames, no errors, renderer status "rendering").
- 2026-11-17: relay path, 1080p60 HEVC 4:2:2 through the Worker in Cloudflare's local runtime on
  the same machine: capture to decoded p50 7.7 ms / p95 11.2 ms. Real deployments add the round
  trip to Cloudflare.
- 2026-11-17: a relay with one parked server connection refuses the second of two clients that
  arrive together; the server parks three and clients retry briefly.
- 2026-11-17, congestion control through the local relay throttled to 5 Mbit/s (server set to 20):
  before, 4 fps with over 2 s of delay and no adaptation, because the server's own send backlog
  says nothing about queues further along. With acknowledgement-based control: desktop-like
  picture p50 41 ms, busy pattern 30 fps with p50 250 ms. The first second is still rough (p95
  about 1.3 s) because of the size of the opening keyframe.
- 2026-11-17: the busy test pattern cannot be encoded below about 6.5 Mbit/s at 1080p60 whatever
  bitrate is requested; hence the frame-rate fallback, and `--calm` for a realistic picture.
- 2026-11-17: on a direct connection a stream now starts at 6 Mbit/s and reaches 20 in about
  1.2 s; capture to decoded p50 6.2 ms, p95 8.0 ms at 1080p60 HEVC 4:2:2.
- 2026-11-17, review fixes worth remembering: record reassembly copied the whole buffer per
  fragment (and was reachable before authentication); lost serial acknowledgements leaked HID
  credit until input wedged; input and pastes sent while the bridge was away were replayed when
  it came back; the client sent its static key before checking the server's pinned key; AppKit and
  browsers withhold key-up events while Command is held, leaving keys stuck on the target; the AVR
  USB events called into the protocol core from interrupt context.
- 2026-11-17: the HEVC encoder spends its whole bitrate even when only a cursor blinks (a
  near-static 1080p60 picture still produced 19.8 Mbit/s), and a minimum-quantiser setting barely
  changes that. Skipping unchanged frames takes a still screen to zero, and scaling bitrate by
  the share of the picture that changes takes the near-static case to 4.2 Mbit/s. Change
  detection hashes every sample and costs about 0.5 ms per 1080p frame.
- 2026-11-17: capture pixel format hardly matters for latency with the 4:2:2 encoder: capture to
  decoded p50/p95 of 5.5/8.4 ms from `yuvs`, 5.1/6.3 from 10-bit biplanar, 6.3/7.9 from `420v`.
  No conversion step is needed for the HD60 S+'s `yuvs`.
- 2026-11-17: an attempt to shrink the opening keyframe with VideoToolbox data-rate limits was
  abandoned (the experiment crashed and was not worth the time); it stays under "Later".
- 2026-11-17: a latency figure of 40 ms in the viewer (90 ms with audio) turned out to be the
  measurement: the clock offset came from one ping whose reply was queued behind the opening
  keyframe. Estimating only from the quickest exchanges gives 5.6 ms, with or without audio.
- 2026-11-17: macOS encodes and decodes Opus through `AVAudioConverter`, one 20 ms packet per 960
  samples, and the packets decode directly in the browser's `AudioDecoder`.
- 2026-11-17, third review, worth remembering: with unchanged frames skipped, a viewer waiting for a
  keyframe was stranded once the screen went still; a large clipboard transfer starved the serial
  link of heartbeats for seconds; a relay could not tell a parked connection from one already paired.
- 2026-11-17, fourth review, worth remembering: switching targets left the old target's audio
  subscribed; a restarted source with no picture was announced as "signal is back"; opening and
  closing capture devices on the server's one queue would have stalled every other target, so
  that work now runs on a worker queue; a bitrate cut trusted the delivery rate of a stream that
  was barely sending.
- 2026-11-17: throttled-path results after all fixes (server set to 20 Mbit/s): at 5 Mbit/s a
  desktop-like picture runs at 50 fps with p50 7.6 ms, the busy pattern at 31 fps with p50 115 ms;
  both spend the first second catching up after the opening keyframe. At 2 Mbit/s it was unusable
  at full size (11 fps, seconds behind); with the half-size picture it settles within about four
  seconds at 40 to 46 fps with p50 7 ms.
- 2026-11-17: one-minute soak with two viewers (HEVC 4:2:2 decoding, and H.264) plus audio at
  1080p60: server memory flat at 80 MB, about 15% of one core. The thread sanitizer reports no races
  across the whole test suite.
- 2026-11-17, fifth review, worth remembering: a probe back to the full-size picture could never
  succeed, because the replacement stream inherited a low bitrate that could not rise before it
  was judged "very slow" again; opening a capture device for the first viewer still ran on the
  server's queue, long enough to trip the HID bridge's watchdog on other targets. All device
  start-up now goes through one worker-queue path, and a source that cannot start (no camera
  access yet) is reported as "no signal" and retried.
- 2026-11-17: the xkb cross-check found the UK layout's AltGr vowels and broken bar to be
  Windows-only (Linux has other characters there). US, German and French matched exactly.
- 2026-11-17: at 2 Mbit/s the stream now switches to half size as soon as viewers have been
  paused twice, which breaks the pause-keyframe-pause loop. Most runs settle in about four seconds
  at 40 to 45 fps with p50 8 ms; roughly one run in seven still takes over ten seconds to settle.
- 2026-11-17: the thread sanitizer's one report in the final run was a test changing a server
  setting from its own thread; settings on a running server are now changed through `configure`.
- 2026-11-17: sixty short viewer sessions in a row (three codecs, with audio) left the server at
  82 MB with a stable thread count: no leak of sessions, encoders or audio sources.
- 2026-11-17, seventh review (the two clients as a whole), worth remembering: in the browser,
  Escape in the paste dialog still typed the text if an earlier paste had gone ahead (a dialog
  keeps its last return value); switching target left the old target under this client's control
  and its last picture on screen under the new target's name; the viewer retried for ever with a
  spent pairing link, and forgot the relay path of a server it had paired with through a relay.
- 2026-11-17, final slow-path figures through the throttled local relay (server set to 20 Mbit/s,
  eight runs): 5 Mbit/s keeps the full 1080p picture at 36 to 52 fps with p50 8 to 28 ms; 3 and
  2 Mbit/s settle at half size, 39 to 44 fps, p50 about 8 ms. In every case the first one to four
  seconds are spent catching up after the opening keyframe.
- 2026-11-22: the first run on the real card (MatrixSpike, 2026-11-17, after camera access was
  allowed) crashed at once: the HD60 S+ advertises 60.00024 fps, and asking AVFoundation for a
  frame duration of 1/60 s raises an Objective-C exception. The server's `UVCSource` did the same
  and would have crashed the whole server. Both now use the duration from the device's own
  frame-rate range. No frame has been captured from the card yet.
- 2026-11-22: `aSourceThatCannotStartYetIsRetriedUntilItCan` failed about one run in five: it
  checked for the "picture is back" message the moment frames arrived, but the server sends it at
  its next periodic check. The test now waits for it.
