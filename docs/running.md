# Running Matrix

## Build

Requires macOS 14 or later on Apple silicon and the Xcode Command Line Tools.

```
scripts/spm build -c release     # binaries in .build/out/Products/Release
scripts/bundle                   # dist/Matrix.app: the viewer, and the server with --serve
```

`scripts/spm` is `swift build`/`swift test` with caches kept inside the repository.

## Quickest way to see it

```
scripts/demo none                  # bundled server with the built-in test pattern, plus the viewer
scripts/demo examples/hd60.json    # the same with the capture card (macOS will ask for camera access)
```

## Server

```
matrix-server [--config file.json] [--state-dir ~/.matrix/server] [--port 7341] [--http-port n]
              [--host name-or-address] [--web-dir web] [--tls-p12 file --tls-password pw]
              [--relay wss://relay.example [--relay-secret s]] [--tenant name] [--bitrate n]
              [--screen [--display n]] [--log file] [--calm]
matrix-server --list-devices | --list-clients | --unpair <key prefix or name>
```

Without `--config` it serves one synthetic target (a busy test pattern, or a desktop-like one
with `--calm`) with a test tone and a simulated HID bridge.

On start it prints two one-time links, valid for ten minutes:

- `pair:` for the native viewer and the probe (`matrix://host:port?pk=…&token=…`)
- `web:` for a browser (`http(s)://host:port/#pk=…&token=…&ws=…`)

Each link pairs one client. For more links without restarting, send the server `SIGUSR1`
(`kill -USR1 <pid>`; the pid is printed at start). `--host` only changes the name printed in the links.
Started with `--log` (as `scripts/install-host` and the app do), the server does not put the links
in its log, which gets read and shared: it writes them to `pairing-links` in its state directory,
readable only by you, and replaces that file each time.

Paired clients are remembered in `clients.json` in the state directory, next to the server's
identity key:

```
matrix-server --list-clients
matrix-server --unpair <start of the key, or the client's name>
kill -HUP <pid>          # a running server re-reads the list and disconnects the unpaired client
```

The state directory is kept to its owner (mode 0700; the key, `clients.json`, `status.json` and a
`--log` file 0600): the key is the server's identity, the list says who may control this machine,
and the log carries pairing links. To let a paired client watch without controlling, add
`"access": "view"` to its entry in `clients.json` and send the server `SIGHUP`.

### Sharing a Mac's own screen

A Mac can also serve itself, without a capture card or HID bridge: a target with
`"source": { "kind": "screen" }` streams one of its displays (`"device"`: `"main"`, a display index
`"0"`, `"1"`, …, or `"id:<n>"` for the display whose CGDirectDisplayID is n), and `"serial": "local"`
sends the viewer's keyboard and pointer to it as macOS input events. (A bare number that is not an
index is still taken as a CGDirectDisplayID, as it always was. Identifiers are often small numbers
themselves, so `"id:1"` is the way to say display 1 and not the second display.) `"device": "all"` stands for every display connected when the server starts,
each offered as a display of the one target, named as macOS names it; viewers pick which to
watch, and the pointer goes to the one the controller is watching. `install-host` writes that, and
`--serve --screen` does the same without a configuration file (`--display n` for one display
only). A display plugged in later is offered after the server restarts.

```
scripts/bundle
scripts/install-host            # puts Matrix.app in Applications, starts it at login, prints pairing links
scripts/install-host pair       # fresh links later
```

macOS asks for Screen & System Audio Recording and Accessibility for Matrix on first start; the
server picks both up once granted. Until then viewers see no signal and input is unavailable.
Media keys are not sent to the local Mac.

`install-host` also starts Matrix in the menu bar at login (`Matrix --tray`, LaunchAgent
`online.able.matrix.mac.tray`; `MATRIX_NO_TRAY=1` skips it). The icon shows whether sharing is on, watched or
controlled, or needs attention; its menu lists who is connected, copies this Mac's addresses or a
fresh pairing link, connects to saved servers, and opens **Sharing…** (Matrix > Sharing…, ⌘I, or the
button at the foot of the window's sidebar). Sharing is about this Mac as others reach it, in four tabs:

- **Overview**: a switch that turns sharing on and off, who is connected, what is shared and on which keyboard layout.
- **Devices**: who is paired, whether each may control or only watch, Remove; this Mac's addresses,
  and pairing links.
- **App Rules**: which apps may be used from elsewhere (see [App rules](#app-rules)).
- **Agents**: how to connect an AI agent (see [Agents](#agents-mcp)).

Turned off (there, or with **Turn Sharing Off** in the menu bar menu), sharing stays off after a
restart, an update or opening Matrix, until it is turned on again; pairings and settings are kept.
Quitting the service by hand does not do that: launchd starts it again. Without the app, and until
the next login: `launchctl bootout gui/$(id -u)/online.able.matrix.mac.server`.

The permissions checklist (**Share This Mac…**) opens from Overview, and by itself while something
is missing. The server writes what the Sharing window shows to `~/.matrix/server/status.json` every second.

The window, the menu bar icon and the sharing service are one app, and Matrix keeps them on the same
copy and the same release. If Matrix is in `/Applications`, the service runs it from there; without
one, `install-host` puts it in `~/Applications`. When Matrix is replaced (by an update, or by a newer one
dragged over it), the service starts again as the new release, as soon as nobody is watching this
Mac. Opening a newer copy than the service runs moves the service to it, and the older copy goes to
the Trash; opening an older copy opens the newer one. A copy signed by someone else (your own
build, then a release) is a different app to macOS, which asks for the permissions once more.

### Capture cards

macOS grants camera access (which covers capture cards) to app bundles, not to bare command-line
tools started from another app. Use the bundle:

```
scripts/bundle
open -n dist/Matrix.app --args --serve --config "$PWD/examples/hd60.json" --log ~/.matrix/server.log
tail -f ~/.matrix/server.log
```

Allow camera access when macOS asks (and microphone access, if a target has capture audio).
Until then the server runs normally and capture-card targets simply report "no signal"; they
start by themselves once access is granted. `--list-devices` prints the capture devices and formats
macOS sees. The bundle is signed ad hoc by default, so macOS asks again after every rebuild; set
`SIGN_IDENTITY` when running `scripts/bundle` to use a stable signing identity.

Give each capture card its own USB 3 port: uncompressed 1080p60 is about 2 Gbit/s.

### Configuration file

```json
{
  "name": "matrix",
  "port": 7341,
  "bitrate": 20000000,
  "typingInterval": 0.008,
  "tls": { "p12": "~/.matrix/tls.p12", "password": "matrix" },
  "targets": [
    {
      "id": "desk",
      "name": "Desk PC",
      "tenant": "default",
      "source": { "kind": "uvc", "device": "HD60", "format": "yuvs" },
      "serial": "/dev/cu.usbserial-0001",
      "layout": "us"
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `source.kind` | `uvc` (capture card), `test` (synthetic pattern) or `file` (raw capture replay) |
| `source.device` | For `uvc`: part of the device name, or its unique ID. Omit for the first card. |
| `source.format` | Pixel format: `yuvs` (4:2:2, sharper coloured text) or `420v`. Omit to prefer 4:2:2. |
| `source.width`, `height`, `fps` | Optional constraints for `uvc`; size of the pattern for `test` |
| `source.path` | For `file`: a recording made by `spikes/loopback --record` |
| `sources` | In place of `source`, for a target with several displays: a list of sources, one per display (see below). Each may have an `id` (default its position: `"0"`, `"1"`, …), a `name` shown in viewers (default `Display 1`, …) and a `pointer` region. |
| `serial` | Serial device of the HID bridge, `"sim"` for the built-in simulator, or `null` for view-only |
| `layout` | Keyboard layout the target is set to: a name or file (see [Keyboard layouts](#keyboard-layouts)). Ignored for `"serial": "local"`, which reads the Mac's own. |
| `audio` | Sound to offer with the target: `{ "kind": "capture", "device": "HD60" }` for a capture card's HDMI audio (macOS asks for microphone access), or `{ "kind": "tone" }` for a test tone. Omit for none. |
| `power` | `true` when the bridge's power and reset lines are wired to the target's front-panel header (see below). Enables the power buttons in the clients. |
| `wakeMAC` | The target's network hardware address, `aa:bb:cc:dd:ee:ff`, for Wake-on-LAN. Enables Wake in the clients. |
| `wakeBroadcast` | Where to send the wake packet, for example `192.168.1.255`. Default: the broadcast address of every network the server is on. |
| `record` | `true` to record the target's picture for as long as the server runs (see Recording). |
| `recording` | Top level: `{ "enabled": false, "dir": "…", "maxAgeDays": 30, "maxGB": 20, "minFreeGB": 5, "segmentMinutes": 10, "keyframeSeconds": 10 }`, all optional (see Recording). |
| `tenant` | Targets are only visible to clients paired for the same tenant. Default `default`. |
| `typingInterval` | Seconds between keyboard reports during a paste. Raise it if a target drops characters. |

`examples/full.json` shows several targets, tenants, TLS, a relay, two displays, Wake-on-LAN and
recording together. The links a
server prints pair clients into the `default` tenant; start it with `--tenant <name>` to issue
links for another one.

### Several displays

A machine with two video outputs gets one capture card per output, as two sources of one target:

```json
{
  "id": "workstation",
  "name": "Workstation",
  "sources": [
    { "kind": "uvc", "device": "HD60", "id": "left", "name": "Left monitor" },
    { "kind": "uvc", "device": "Cam Link", "id": "right", "name": "Right monitor" }
  ],
  "serial": "/dev/cu.usbserial-0001"
}
```

Viewers show one display at a time and switch between them. Only displays somebody is watching
are captured and encoded. `"source": { … }` remains the way to write a target with one display.

The HID bridge is one absolute pointing device, and the target's operating system decides what it
covers. Usually that is the primary display: the pointer then follows the picture exactly on that
display, and on the others relative pointer mode ("Capture pointer") is the way to work. If the
target maps the device across its whole desktop instead, say which part each display is, in
fractions of the desktop's width and height, and the pointer follows on all of them:

```json
"sources": [
  { "kind": "uvc", "device": "HD60", "pointer": { "x": 0, "y": 0, "width": 0.5, "height": 1 } },
  { "kind": "uvc", "device": "Cam Link", "pointer": { "x": 0.5, "y": 0, "width": 0.5, "height": 1 } }
]
```

Give every display a region or none. When it starts, the server prints a `note:` for a target
with several displays behind a bridge where some or all have no region, since the pointer then
lands where it is aimed on one display at most.

### Wake-on-LAN and power cycle

With `"wakeMAC": "aa:bb:cc:dd:ee:ff"` on a target, clients with control access can wake it: the
server broadcasts the Wake-on-LAN packet (UDP ports 9 and 7) on each of its networks. The target
must be on the same network segment as the server, wired, with Wake-on-LAN enabled in its firmware
and operating system. If the server has several networks and only one should carry the packet,
set `"wakeBroadcast"` to that network's broadcast address.

With `"power": true` (the bridge wired to the front-panel header, see HID bridge below), clients
also offer a power cycle: the power button held for 6 s, a 4 s pause, then a short press. The
server times the steps itself, so it finishes even if the viewer that started it goes away. It
can be stopped before the machine is switched on again, and **the machine then stays off**: the
hold that switches it off cannot be taken back once it has begun, so stopping a cycle only skips
the press that would start the machine again. While the bridge is holding a button, a shorter
press of the same button is refused: it would let the button go early (the hold of Force Off cut
to a quarter of a second, say, and the machine left running). Power actions and wakes are written
to the server's log with the name of the client that asked.

A target that is the server's own Mac (a `"screen"` source) can always be woken, with no
`wakeMAC`: the server declares user activity to macOS, as a person at the Mac or Apple Remote
Desktop would, which turns a sleeping display on. Input posted by software does not do this, and
while a display is dark macOS sends no picture of it that could be told from a still screen. A
screen saver that is already showing is the other way round: declaring user activity leaves it up,
and so does a moved pointer, but a key press ends it. So when it wakes the displays the server also
presses Shift if, and only if, a screen saver is on screen (this needs the Accessibility
permission the server already uses for input). The server wakes the displays by itself when a viewer starts
watching and when the person in control types or moves the pointer (at most once a second). A
recording alone never wakes them. After a wake, a display that could not be captured while it
was dark is tried again within half a second, then at growing intervals, rather than on the
slower schedule kept for a capture card that has gone away; viewers see "Waking…" until its
picture moves again.

### Recording

The server can record what a target shows, as MP4 files of the same encoded video the viewers
get (no sound). A target with `"record": true` is recorded for as long as the server runs, viewers
or not, and cannot be stopped by clients. Clients can start and stop recordings themselves only
where you allow it: `"recording": { "enabled": true }` in the configuration (or `--client-recording`
on the command line) lets every client with control access record the targets it can see. It is
off by default, because a recording keeps everything a screen showed, on your disk. Every viewer
of a target that is being recorded is shown that it is.

Files go to `recordings/` in the state directory (`~/.matrix/server/recordings`), or to
`recording.dir`, named `<target>_<display>_<UTC time>.mp4` (with `_2`, `_3`, … for a second file in
the same second). A recording continues in a new file every `segmentMinutes` (10), and whenever
the picture changes size.

**Retention.** The oldest files are deleted once they are older than `maxAgeDays` (30), or once
the recordings of one target together exceed `maxGB` (20); 0 turns a limit off. `maxGB` is each
target's own budget: recording one target never deletes another's files, so a recording somebody
starts cannot push out those of a target that is always recorded, nor one tenant's those of
another. Allow for `maxGB` times the number of targets that get recorded. Only files with the
names above are counted or deleted. Anything else in the directory, other `.mp4` files included,
is left alone, so `recording.dir` may be a folder that holds other things.

**A full disk.** Nothing is recorded while the volume has less than `minFreeGB` (5) free, or less
than 5% on a volume too small for that to be fair; 0 turns the check off. A recording in progress
stops when the disk gets that full, and so does one whose files cannot be written five times in a
row. The reason is written to the log, and everyone watching the target is told that the recording
has stopped and why. A target with `"record": true` is recorded again when there is room: the
server looks again after a minute, then less and less often, up to once an hour.

The recording shares the stream of whoever is watching, so it has their picture quality: if
several viewers are on slow connections and the server lowers the stream's bitrate or size for
them, the recording is lower too (a single slow viewer is moved to a stream of its own instead).
With nobody watching it is recorded at full quality.

Treat recordings as sensitive. They show everything that was on the screen, including passwords
typed or pasted into a field that displays them. Text sent with paste or the clipboard is never
written to a recording or to the log, only its effect on the picture. The files are **not
encrypted** by Matrix: the directory is created with mode 0700 and each file 0600, so other
accounts on the server cannot read them, and FileVault protects them when the Mac is off. Anyone
who can read the server account's files can read them; if `recording.dir` points to an external
or network volume, make sure that volume is encrypted and honours permissions. A `recording.dir`
that already exists keeps the permissions it has (it may be shared on purpose); if other accounts
can get into it the server says so in its log, and `chmod 700` closes it. The files in it are
0600 either way.

### Browsers and TLS

Browsers only provide WebCrypto and WebCodecs on `https://` pages or on `localhost`, so for
browsers on other machines the server needs a certificate:

```
scripts/make-cert ~/.matrix/tls.p12 my-mac.local 192.168.1.20
matrix-server --tls-p12 ~/.matrix/tls.p12 --tls-password matrix --host my-mac.local
```

A self-signed certificate makes each browser show a warning once. For none, use a certificate
issued for a real name, for example one from `tailscale cert`, converted with
`openssl pkcs12 -export -inkey key.pem -in cert.pem -out tls.p12`.

TLS here only satisfies the browser. Authentication and encryption are done by the Noise session
inside it, so the native viewer does not check the certificate; it checks the server key from the
pairing link.

### Relay

To reach a server that cannot accept inbound connections, run a relay (see [relay/README.md](../relay/README.md))
and start the server with `--relay wss://… [--relay-secret …]`, or the `relay` block in the
configuration file: `"relay": { "url": "wss://…", "secret": "…" }`. The server prints additional
`relay pair:` and `relay web:` links. The relay only forwards ciphertext, and the server proves
to it that it holds the room's key, so no one else can park there. The `relay web:` page is served
by the relay, though, which trusts its operator with the browser client (see relay/README.md). The secret is only sent
to a `wss://` relay (or one on this machine); over plain `ws://` the server leaves it out and says so in its log.

### Keyboard layouts

A keyboard sends key positions, so what a key gives depends on the target's layout. Viewers and
browsers therefore say which character each key stands for on the keyboard in front of the person,
and the server finds it on the target's: Z is Z and @ is @, whatever is set at either end, and ⌘Z
goes to the key with the same letter. A character the target has no key for goes by position.

- A Mac that shares its own screen reads its layout from macOS, and follows when it is switched.
- Any other target cannot tell: USB keyboards are never told the layout. Set `layout` in the
  configuration, or choose it under Target > Keyboard Layout in the viewer (Keyboard in the
  browser). The choice is kept in `~/.matrix/server/layouts.json` and holds for every client.
- While nobody has said, keys go by position, and a viewer whose keyboard is not a US one says so.

Settings > Keyboard > Press the key in the same place (in the browser, Keyboard > Press the key in
the same place) goes back to positions, for games.

Typing the clipboard and agents' typing use the same layout. macOS's own layouts are named
`mac:German`, `mac:French`, `mac:SwissGerman` and so on, for a Mac behind a HID bridge.
Built in: `us`, `uk`, `uk-windows`, `de`, `fr` (Windows behaviour) and `fr-linux`. These are the
PC layouts; `us` also matches Macs. Where Windows and Linux put different characters on a key,
the plain name has only what they agree on and the suffixed variant adds the rest. The tables are
cross-checked against the X keyboard configuration database (`scripts/check-layouts.py`). For anything else, set `layout` to the path of a JSON file:

```json
{ "name": "my-layout", "extends": "us",
  "keys": { "é": [ { "usage": 52 }, { "usage": 8 } ],
            "€": [ { "usage": 34, "mods": ["altgr"] } ] } }
```

Each character lists the key presses that produce it, in order, so a dead key followed by a
letter is two entries. `usage` is the USB HID keyboard usage of the physical key; `mods` may
contain `shift`, `ctrl`, `alt`, `altgr` and `gui`.

## Viewer

**Post-quantum update.** Since the December 2026 release, Matrix sessions use a post-quantum
handshake (ML-KEM-1024 + P-384, ML-DSA-87 identities; see `docs/protocol.md`), and need macOS 26
or later. It does not talk to older versions: update every Mac, then pair each viewer again (a
link, or a code). Each Mac makes a new identity on first start, and drops the pairings made with
the old one; Home marks Macs saved before the update with "Pair again: security update", and
choosing one asks for a code and replaces the old entry.


Open Matrix.app. Its window has a sidebar: **Home**, your favourites (each one stays listed
whether it is open or not), and the other Macs open now; **Sharing** and **Settings** stay at its foot.
Home lists **Favourites** (starred), **Recent** (every other Mac this one has paired with; they
connect without a code, and are kept in `~/.matrix/viewer/servers.json`) and **On This Network**
(Bonjour, `_matrix._tcp`, not paired yet). Star a Mac to make it a favourite, or take the star
away; Forget This Mac in a saved Mac's context menu takes it off the list (Undo, at the bottom of
Home, puts it back for a few seconds afterwards). That
Mac still knows this one, so connecting to it by address later needs no code: to stop that, unpair
this Mac in that Mac's Matrix > Sharing… > Devices. Pairing with a new Mac takes a 6-digit code shown on that Mac,
once, typed into the six boxes Home shows (a pasted code fills them, and the sixth digit sends it).
A saved Mac remembers every address it was reached at (its `.local` name, a
VPN address), and the viewer tries the one Bonjour sees right now first, then the others.

While a Mac is being connected to, Home's banner and that Mac's row say how it is going, and
Cancel gives it up. A failure stays there with Try Again. A warning with a red shield (the code
did not match, or the Mac that answered could not prove it is the one showing the code) means
something on the network may be impersonating that Mac or intercepting the connection: do not
pair on that network. A Mac that fails or drops while you are looking at another is reported
where you are; Home is only brought forward when no Mac is on show.

Every row on Home can be reached with Tab and pressed with Return or Space. In the sidebar the
arrow keys only move the selection: Return (or Tab) on an open Mac sends the keyboard into its
picture, and a favourite that is not open shows a page with a Connect button (Return, or a double
click on its row, connects). Tab from the list (from any row but an open Mac's) reaches
Settings at the foot of the sidebar, which Return or Space opens; VoiceOver reads it as the
button "Settings".

Several Macs can be open, and controlled, at once. Each one gets a row in the sidebar (its target,
whether you are in control, and a mark: a green disc in control, an eye viewing, orange arrows
reconnecting, a red triangle no signal, a red cross disconnected; under it small signal bars for
the connection, and a red dot while its screen is being recorded); click a row to switch to it.
Choosing a Mac that is already open switches to it. The
keyboard and pointer go to the Mac on show, and so do the Control, Power and Target menus and the
toolbar; each keeps control of its own Mac while another is on show. ⌘` and ⇧⌘` (Window > Next Mac,
Previous Mac) move between them, and like ⌘Q and ⇧⌘V they stay with the viewer instead of going to
the target. Other Command shortcuts go to the target while it has the keyboard; on Home, or after
the ⌃⌥⌘ escape, ⌘0 is Home, ⌘1…⌘9 the open Macs in sidebar order, ⌘W disconnects the Mac on show (⇧⌘W closes the
window and every Mac in it), ⌃⌘S shows or hides the sidebar and ⌘K goes to the address field.

In full screen the sidebar hides and tabs for Home and the open Macs take its place, each with its
Mac's signal bars and a red dot while it is recorded. **Settings**
(the button at the foot of the sidebar, or Matrix > Settings…, ⌘,; saved in `~/.matrix/viewer/settings.json`) chooses whether those tabs run along the top, the
bottom, or not at all; how keys are sent where keyboards differ (above); whether macOS's own shortcuts go to the target (below); whether a newly opened Mac goes into the main window's sidebar or a window
of its own; whether the Macs open when Matrix quits are opened again at the next launch
(`~/.matrix/viewer/open.json`); whether quitting asks first; and where screenshots are saved. ⌘Q stays with the viewer even
while a target has the keyboard, so with Macs open it asks before disconnecting them, and offers
to send ⌘Q to the target instead. The menu bar icon lists the open Macs, to bring one forward or
disconnect it, and its Also Connect to lists the saved ones. Servers across a VPN do not appear on
their own: type their address once on Home.
A pairing link still works, pasted into Home's address field or given on the
command line:

```
Matrix.app/Contents/MacOS/Matrix --link '<pair link>'    # pair with a link
Matrix.app/Contents/MacOS/Matrix                         # later runs reuse the pairing in ~/.matrix/viewer
```

Servers advertise unless started with `--no-advertise`, and show the pairing prompt unless
started with `--no-pairing-prompt` (then only links pair).

- Click the picture to take control. The click that gives the picture the keyboard (or brings the
  window forward) is not passed on to the target.
- Messages appear over the picture. Along the bottom, for a few seconds: view only, in control,
  control taken by another viewer, keyboard and pointer on this Mac or on the target, the target's
  clipboard copied to this Mac, no sound. They stay up while they are true for a captured pointer
  (with the way out) and for a paste being typed. In the middle: waiting for the picture, no
  signal, and reconnecting. VoiceOver reads them out. They sit in the black bars beside the
  picture where the window leaves room for them; where the picture fills the window, the ones
  that stay up fade while the pointer is near them, so that they never hide the target's menu
  bar or Dock from the hand that is reaching for it.
- If the connection drops, the last picture is dimmed and Matrix reconnects by itself, after 2, 4,
  8 and then every 15 seconds; Try Now does not wait, and Disconnect gives up. A Mac that refuses
  for good keeps its place, with the reason and Try Again over its picture.
- View > Scale to Fit shows the whole picture; Actual Size shows one picture pixel per screen pixel.
  Where that is larger than the window, hold the pointer against an edge to scroll the picture
  (or, with the keyboard on this Mac, scroll it). Resize Window to Fit makes the window fit the
  picture exactly. The choice is remembered for each Mac.
- Control > Type Clipboard on Target (⇧⌘V) types your clipboard's text using the target's layout,
  after telling you which characters that layout cannot produce, and asking first for more than
  2,000 characters. Esc (or Control > Stop Typing) stops it part of the way.
- Control > Send Keys has the key combinations macOS keeps for itself (Ctrl+Alt+Delete, Alt+Tab,
  the GUI key, Print Screen) and the keys firmware asks for during start-up (Esc, Delete, F2, F12).
  They need control of the target.
- The shortcuts macOS keeps for itself (⌘Tab, ⌘Space, Mission Control and the Spaces keys, the
  screenshot keys, Force Quit) go to the target while it has the keyboard and you are in control,
  and are this Mac's again as soon as it does not: after the ⌃⌥⌘ escape, on Home, in another window
  or app, or once control is given up. No permission is needed (where Accessibility has been
  granted, an event tap catches anything the window server would still keep). Control > Send
  System Shortcuts to Target, or the same in Settings, turns this off.
- Control > Capture Pointer switches to relative mouse movement, for targets that ignore absolute
  pointing devices (many firmware setup screens). The escape (below) releases it.
- **The escape: press ⌃⌥⌘ (Control+Option+Command) together and let go, with no other key.** It is
  never sent to the target as a shortcut, whatever else is on (captured pointer, system shortcuts,
  full screen): everything held on the target is released, a captured pointer is let go, and the
  keyboard and pointer stay on this Mac (⌘W, ⌘K and the rest work locally) until you click the
  picture again. Control of the target is kept. ⌃⌥⌘ with another key (⌃⌥⌘D, say) still goes to the
  target as that shortcut.
- Control > Play Target Audio turns the target's sound on (it is off until asked for; `--audio` starts with it on).
- Command is sent as the GUI (Windows) key and Option as Alt.
- All keys and buttons are released on the target when the window loses focus.

**The toolbar** acts on the Mac on show, and every item in it is also in the menu bar. What a
target does not have is not shown for it. From the left:

| Item | What it does | Menu |
|---|---|---|
| **+** | Home, with the address field ready | Matrix > Connect to a Mac… (⌘K) |
| **Target** | The Mac's other targets, where it has several | Target |
| **Display** | The target's other displays, where it has several: two or three side by side, more in a pop-up. The choice is kept for as long as the Mac stays open. | Target > Displays (⌥⌘1…⌥⌘9) |
| **Recording** | A red dot and "Recording" while the server records the screen on show; the window's subtitle says so too | |
| **Signal bars** | Connection quality (below); click for the figures | View > Connection Quality (⌥⌘I) |
| **Hand** | Take Control, or Release Control once you have it (the hand is then filled, in the accent colour). While another viewer has control it reads Take Over (Take Control from Another Viewer… in the menu), and asks before it takes control from them. Dimmed for a view-only client. | Control > Take Control (⇧⌘C) |
| **Clipboard** | Type Clipboard on Target | Control (⇧⌘V) |
| **Keyboard** | Send Keys | Control > Send Keys |
| **Speaker** | Sound on or off: crossed out while off | Control > Play Target Audio (⇧⌘A) |
| **Record** | Start or stop a recording on the server (see Recording), where the server allows this client to | Control > Start Recording (⇧⌘R) |
| **Camera** | Save Screenshot, Copy Screenshot, Copy Text from Screen | View (⇧⌘S, ⌃⇧⌘S, ⇧⌘T) |
| **Power** | The power menu (below), where the target has power buttons or can be woken, and this client may use them | Power |
| **Full Screen** | Enter or leave full screen. Unlike ⌃⌘F, it works while the target has the keyboard. | View > Enter Full Screen (⌃⌘F) |

View > Customize Toolbar… rearranges it. Apart from ⇧⌘V, these shortcuts are the viewer's only
while the keyboard is on this Mac (on Home, or after the ⌃⌥⌘ escape): while a target has the
keyboard they are that target's, so ⇧⌘S there is still its Save As. The toolbar and the menus
work either way.

- **Connection quality.** The bars are green and full while the picture arrives within 60 ms
  (median, from the target's screen to this one) and no frame went missing in the last ten
  seconds; orange and part filled up to 150 ms or three missing frames; red beyond. The popover
  lists the latency (median and 95th percentile), frame rate, resolution, codec, bitrate as
  received, missed frames and decode errors, and follows the stream while it is open.
- **Recording.** While the screen on show is being recorded, whoever started it, a red dot with
  "Recording" stays in the toolbar and at the top of the window (above the picture where there
  is room, and otherwise over it, fading while the pointer is near), the window's subtitle begins
  with "Recording", and a dot marks the Mac in the sidebar and the full-screen tabs. A message
  (read out by VoiceOver) says when a recording starts or stops, and when the server had to stop
  one (a full disk, say) it says why. With several displays, Record acts on the display on show.
  Record is offered only where the server lets this client record (see Recording).
- **Power.** Wake, first in the menu and apart from the rest, sends the Wake-on-LAN packet, or,
  for the server's own Mac, wakes its displays; it harms nothing and does not ask. Where a
  target that can be woken shows no signal, the message over the picture has a Wake button too,
  and while the server wakes it the message reads "Waking…" until the picture is back. Press Power Button is a short press: on a target that shows no
  picture it starts or wakes the machine at once, and on one that shows a picture, where it
  would begin a shutdown, it asks first. Force Off (the button held for six seconds), Reset and
  Power Cycle cut the machine's power, so each always asks, in a sheet where Return does nothing
  and Esc cancels. The buttons belong to whoever is in control, so using them takes control; if
  another viewer has it, the sheet says that it will be taken from them, and nothing is ever
  taken without that question. A power cycle shows its steps along the bottom of the picture, to
  everyone watching. While the machine is still to be switched on again the message has Leave
  Off, as does Power > Stop Power Cycle and Leave Off: stopping a cycle does not undo it, the
  machine stays off until someone presses its power button. Once the last press has begun there
  is nothing left to stop.
- **Control.** Nothing takes control from another viewer without asking. Typing the clipboard or
  sending keys while someone else is in control says so, with Take Control… beside it. A client
  the server lets look only (`"access": "view"` in its `clients.json`) has no Record or Power
  items, and its Hand is dimmed.
- **Screenshots.** Save Screenshot writes the picture as a PNG, at the size it has on the target,
  to the Desktop (or the folder chosen in Settings), named like `Studio Mac Build server
  2026-12-09 at 10.15.30.png`; the message that follows has Show in Finder. Copy Screenshot puts
  it on the clipboard instead. The still is of the moment after you ask: the viewer has the
  server send a complete frame and decodes it afresh.
- **Copy Text from Screen.** Drag a rectangle over the picture, or press Return for all of it;
  Esc cancels. The text found goes to this Mac's clipboard, a line per line on the screen. It is
  read as it stands, without spelling correction, so that code, paths and firmware settings come
  out as written. The first use after starting Matrix can take a while (macOS loads its text
  recognition); small text reads best at View > Actual Size. Nothing reaches the target while
  the selection is up.


### Picture quality

On a slow connection the picture gets fewer bits, then fewer frames, then a smaller size, and all
of it comes back when the connection does: usually within half a minute. The window's subtitle
says "(reduced)" meanwhile. **View > Picture Quality**, or the popover under the signal bars,
says what matters most:

| Choice | What it does |
|---|---|
| Automatic | Full size, reduced while the connection is slow. |
| Sharpest | Always full size. A slow connection drops frames instead. |
| Smoothest | Up to 720 lines. |
| Low Data | Up to 720 lines, 30 frames and 4 Mbit a second. |

Under Advanced (submenus in the menu bar) the most to use can be set for each by itself: the
resolution, the data rate and the frame rate, and whether to keep the resolution on a slow
connection. **Try Full Quality Now** does not wait for the picture to come back by itself. The
choice is kept with each Mac. In the browser client all of this is in the Picture menu, kept in
that browser. Servers older than this have no such choice, and the menu says so.

### Display resolution

**Target > Display Resolution** (and the popover, and the browser's Picture menu) sets the shared
Mac's own display to another resolution while you view it: one from the list, or **Match This
Window**, which picks the one nearest to the window's size and follows it when it is resized. This
changes the real display, so anyone at that Mac sees it too. It goes back to its own when you
leave, or when Matrix there ends. While someone else is in control the choice is theirs. It is
there for a Mac that shares its own screen, not for a capture card, and not for view-only devices.
Match This Window is kept with the Mac; a resolution from the list lasts until you disconnect.

If the resolution is changed at the shared Mac itself, the picture follows at once.

### Pictures out of sight

A picture nobody can see is not streamed. When an open Mac is not the one on show in its window,
or its window is minimised, hidden or wholly covered, or this Mac's screens are asleep, the viewer
gives up its video stream after three seconds and asks for it again the moment the picture can be
seen; the last picture stays up meanwhile. The server stops capturing and encoding a display once
nobody is watching it, so a Mac left open in the background costs neither end anything. Control and
sound are kept. The browser client does the same for a tab in the background.
(`--keep-streaming`, and the `--exit-after` test hook, keep every picture running.)

### Fewer frames for a picture only looked at

A picture that is on show but not being worked in (another app or window has the keyboard) is
asked for at 30 frames a second, and gets every frame again as soon as its window is in front. In
this Mac's Low Power Mode the viewer asks for 30 in front and 15 behind. The browser client asks
for 30 while its window does not have focus, and agents (`matrix-mcp`) ask for 15, as they only take
stills. The server encodes each stream at the most any of its viewers wants (a recording wants
every frame) and slows capture to match where the source allows it (screen sharing does). In the
server's own Low Power Mode nobody gets more than 30. Clients only ask servers that offer
`view.rate` in their welcome, so old servers and new clients work together.

## Probe

```
matrix-probe --link '<pair link>' [--codec hevc422,hevc,h264] [--seconds 5] [--target tid]
             [--paste text] [--audio] [--snapshot file.png] [--no-decode] [--json]
```

Connects, decodes, and prints frame rate, bitrate and capture-to-decode latency. `--audio` also
checks the sound, and `--snapshot` saves the picture as it stands about a second in. Latency figures
are only meaningful when the probe runs on the same machine as the server.

## Agents (MCP)

`matrix-mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server on standard input
and output. It lets an AI agent (Claude Code, Claude Desktop, or any MCP client) pair with Matrix
servers and use the machines behind them as a person at a viewer would: look at the screen, move
and click the pointer, type and press keys. It is a client like the viewer, and needs nothing on
the target. Sharing > Agents in the app has the commands below, filled in for this Mac, to copy.

```
claude mcp add matrix -- /Applications/Matrix.app/Contents/MacOS/matrix-mcp     # or .build/…/matrix-mcp
matrix-mcp [--state-dir ~/.matrix/agent] [--name "name the servers show"]
```

**Authentication.** The agent has its own key, kept with the servers it has paired with in
`~/.matrix/agent` (mode 0700; whoever can read it can drive every machine paired with it). It pairs
the way a viewer does, once per server, either:

- with a pairing link the person gives it (Sharing > Devices, or the server's `pair:` line), through
  `pair_machine` with `link`; or
- by address (`discover_machines` finds servers on the network): `pair_machine` with `host`, after
  which the server shows a six-digit code on its screen, which the person reads out to the agent for
  `submit_pairing_code`. The code exchange also proves the agent reached the right machine.

Servers list the agent among their clients with the kind `agent`, and `--unpair` (or Remove in
Sharing > Devices) takes its access away like any other client's.

**Tools.** `list_machines`, `discover_machines`, `pair_machine`, `submit_pairing_code`, `screenshot`,
`click`, `move_pointer`, `drag`, `scroll`, `type_text` (typed by the server in the target's keyboard
layout), `press_keys` (`"ctrl+alt+delete"`, `"cmd+space"`, `"ctrl+a backspace"`), `wake_machine` and
`release_machine`. Each action takes `screenshot: true` to return the screen once it has settled.

**Coordinates.** Screenshots are sent at the size Claude reads them at without shrinking them (at
most 1568 pixels on the long edge and 1568 visual tokens: 1920×1080 becomes 1456×819), and x and y
in the pointer tools are pixels of the latest screenshot of that target and display.
`resolution: "high"` (2576 pixels, 4784 tokens) suits models that read high-resolution images, and
`"full"` sends the screen's own size.

**Sharing.** The agent does not take the keyboard and pointer from someone using them unless the
call says `take_control: true`. It gives them back after two minutes without use, and gives up the
video stream after twenty seconds without one, so that an agent that is thinking costs the server
no capture or encoding.

**What it may use.** The app rules below apply to every action. Where a person has to agree, the
tool waits up to 45 seconds for the answer; if none comes, or it is no, the tool says so and does
nothing. `list_machines` shows the app on screen and the rule for it, where the server knows.

## App rules

The server looks at which app is in use before it passes on typing, clicks and scrolling, and
allows it, asks on its own screen first, or blocks it. There is one answer for **agents** and one
for **people**. Out of the box people are not restricted; agents have to ask for Terminal, iTerm,
Script Editor and System Settings, may not use password managers, Keychain Access or macOS's
password prompts, and may use everything else.

Set them in Sharing > App Rules, or in `~/.matrix/server/apps.json` (`kill -HUP` makes a running
server read it again; so does a change in the app):

```json
{ "agents": "allow", "people": "allow",
  "unknownAgents": "allow", "unknownPeople": "allow", "approvalMinutes": 30,
  "rules": [
    { "app": "com.apple.Terminal", "name": "Terminal", "agents": "ask" },
    { "app": "com.1password.*", "name": "1Password", "agents": "block", "people": "ask" } ] }
```

| Field | Meaning |
|---|---|
| `agents`, `people` | For apps no rule names: `allow`, `ask` or `block`. In a rule, leaving one out means this answer. |
| `unknownAgents`, `unknownPeople` | For targets whose app Matrix cannot tell. |
| `rules[].app` | A bundle identifier, one ending in `*` for all that begin that way, or the app's name. Where several rules match, the strictest holds. |
| `approvalMinutes` | How long a yes lasts, for one device and one app. It also ends when the server restarts. |

The question on the server's screen offers Don't Allow, Allow for a while, and Always Allow (which
adds a rule). Agents cannot answer it: they may not use Matrix or its alerts, and nothing an agent
sends gets through while a question is up. With `--no-approval-prompt` nobody is asked, and `ask`
means no. If `apps.json` cannot be read, agents have to ask for everything until it can.

What the rules do not do:

- They hold back input, not the picture. Whoever is connected sees the whole screen.
- The app is known only on a Mac that shares its own screen (it needs the Accessibility permission
  sharing already has). A machine behind a capture card is always "not known".
- Whether a client is an agent is what it says of itself. Sharing > Devices can put any device
  under the rules for agents. The rules stop mistakes and well-behaved programs, not a paired
  client that lies; do not pair what you do not trust.

## HID bridge

Hardware: an ATmega32U4 board (Arduino Leonardo or Micro, Pro Micro, Teensy 2.0) and a 3.3 V or
5 V USB-TTL serial adapter matching the board's logic level.

| Board | Adapter |
|---|---|
| RX (D0) | TX |
| TX (D1) | RX |
| GND | GND |

Optionally, for power control: pin D4 drives the power button and D5 the reset button, each
through an optocoupler (pin, 330 Ω resistor, optocoupler LED, GND; the optocoupler's transistor
across the motherboard's `PWR_SW` or `RESET_SW` header pins, in parallel with the case button).
The pins are active high and idle low.

The board's USB port goes to the target and powers the board; leave the adapter's VCC pin
unconnected. The adapter's USB port goes to the server, and its device path (for example
`/dev/cu.usbserial-0001`) is the target's `serial` setting. See [hid-uart.md](hid-uart.md) for
the protocol and `firmware/` for the firmware.
