# Matrix

A low-latency IP-KVM built around the hardware HEVC encoder in Apple silicon Macs.

A Mac with an HDMI capture card streams a target machine's screen to native macOS and browser
clients, and sends their keyboard and pointer input back through a small USB microcontroller that
the target sees as an ordinary keyboard and mouse. Nothing needs to be installed on the target;
an optional daemon there adds clipboard sync out of the target.

```
target HDMI out ──> capture card ──> Matrix server (Mac) ══ encrypted WebSocket ══> viewer / browser
target USB      <── ATmega32U4 <── UART <── USB-TTL adapter <── Matrix server
```

## Status

Working and tested end to end with a synthetic video source and a simulated HID bridge:

- **Server:** multiple targets, pairing, shared encoders per codec (HEVC 4:2:2, HEVC 4:2:0, H.264),
  control hand-over, paste-by-typing with keyboard layouts, optional TLS, built-in web server,
  relay dial-out, client administration; several displays per target, Wake-on-LAN and a
  server-run power cycle, and recording of sessions to MP4 with retention limits.
- **Video behaviour:** about 6 ms from capture to decoded frame on a local connection at 1080p60;
  nothing is sent while the screen is still; bitrate and frame rate follow what each path can
  carry, and so does the size, and all three come back when the path does; each viewer can choose
  its picture's quality, resolution and data rate; a viewer far slower than the others gets its own stream; lost signal and resolution
  changes recover by themselves.
- **Clients:** native macOS viewer and browser client (WebCodecs), both with keyboard, absolute and
  relative pointer, special key combinations, clipboard in both directions, sound, and the
  target's power and reset buttons; the shared Mac's display can be set to match the window.
- **Audio:** the target's sound as Opus, from a capture card's HDMI audio or a test tone.
- **Agents:** `matrix-mcp`, an MCP server through which an AI agent pairs with Matrix servers and
  takes screenshots, clicks, types and presses keys on their targets (see docs/running.md, "Agents").
- **App rules:** on a Mac that shares its own screen, the server checks which app is in use and
  allows, asks or blocks, separately for agents and people (docs/running.md, "App rules").
- **Keyboards that differ:** what the person's keyboard types is what the target gets, whichever
  layouts the two are set to.
- **Energy:** pictures nobody can see (a Mac in the background, a minimised window or hidden tab,
  a sleeping screen) stop streaming, so the server stops capturing; an idle server wakes about
  once a second. A picture that is shown but not in front gets 30 frames a second, agents 15,
  and Low Power Mode on either end lowers the rate again.
- **Relay:** a Cloudflare Worker and a local equivalent; the relay only sees ciphertext (but it serves the browser client's code to those who use it there: see relay/README.md).
- **Firmware and daemon:** HID bridge protocol core in portable C, checked byte for byte against
  the Swift implementation; AVR shell and Rust clipboard daemon written around them.

Not yet verified on hardware, because it needs a person or a device:

- capture from a real card inside the server, picture and sound (needs the macOS camera and
  microphone permissions to be granted),
- power and reset control (needs two optocouplers wired to the target's front-panel header),
- the AVR firmware on a board (parsed against LUFA, never compiled for AVR or run),
- the clipboard daemon against a real bridge,
- what the native viewer and Safari/Chrome actually show (only checked by statistics and in headless Chromium with H.264).

See [PLAN.md](PLAN.md) for the backlog, measurements and what was learned along the way.

## Quick start (no hardware)

```
scripts/spm build -c release
.build/out/Products/Release/matrix-server            # prints a "pair:" link and a "web:" link
.build/out/Products/Release/MatrixViewer --link '<pair link>'
```

The server's default configuration is a 1080p60 test pattern with a simulated HID bridge. Open
the `web:` link in a browser on the same machine for the browser client.

More in [docs/running.md](docs/running.md): capture cards, TLS for browsers, configuration,
wiring the HID bridge.

## Layout

| Path | What |
|---|---|
| `Sources/MatrixProtocol` | Wire formats: records, control messages, video frames, input events |
| `Sources/MatrixCrypto` | Noise XX handshake and transport ciphers |
| `Sources/MatrixTransport` | WebSocket + Noise + channel multiplexing (`PeerLink`), optional TLS |
| `Sources/MatrixMedia` | Frame sources (capture card, file replay, test pattern), encoder, decoder |
| `Sources/MatrixHID` | Serial protocol, HID reports, keyboard layouts, typing engine, controller, simulator |
| `Sources/MatrixServerCore`, `Sources/matrix-server` | The server |
| `Sources/MatrixClient`, `Sources/MatrixViewer`, `Sources/matrix-probe` | Client library, macOS viewer, headless test client |
| `Sources/MatrixRemote`, `Sources/MatrixPlayback`, `ios/` | iPhone and iPad app: sessions, touch and typing; showing video and playing sound (shared with the Mac viewer); the app itself ([docs/ios.md](docs/ios.md)) |
| `Sources/MatrixAgent`, `Sources/matrix-mcp` | MCP server that lets an AI agent pair with servers and use their targets' screens, keyboards and pointers |
| `web/` | Browser client (plain ES modules, no build step) |
| `firmware/` | HID bridge firmware: portable core, AVR shell, conformance vectors |
| `daemon/` | Target-side clipboard daemon (Rust) |
| `relay/` | Relay: Cloudflare Worker and local equivalent |
| `docs/` | Protocol specifications and operating notes |
| `spikes/` | Throwaway measurement tools from the first experiments |

## Releases

Signed builds for macOS and Windows and the update feed come from GitHub Actions on a `vX.Y.Z` tag;
[docs/release.md](docs/release.md) covers cutting a release, dry runs, secrets, staged rollout and rollback.

## Tests

```
scripts/check          # everything below, one line per check
scripts/t              # Swift unit and end-to-end tests
scripts/interop        # JavaScript client against the Swift server
scripts/webcheck       # web server and TLS
scripts/browsercheck   # the web page in headless Chromium (needs `npm install` in web/test)
scripts/relaycheck     # relay path with the local relay; `scripts/relaycheck worker` uses the real Worker locally
scripts/slowcheck      # congestion control over a throttled path; RECOVER=12 lifts the limit after 12 s
scripts/vectors        # regenerate serial-protocol vectors and replay them against the C firmware core
scripts/ios test       # the iPhone and iPad app in the simulator (needs Xcode and xcodegen)
firmware/avr/syntax-check.sh && python3 firmware/avr/check_descriptors.py   # AVR shell, without an AVR compiler
(cd daemon && cargo test)
```
