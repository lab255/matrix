# iPhone and iPad app

Watches and controls Macs shared with Matrix, over the same protocol and pairing as the Mac viewer.
It only connects to other machines; it does not share the iPhone's or iPad's own screen.

## Build

Requires Xcode 26 or later and `brew install xcodegen`. The app runs on iOS and iPadOS 26 or later.

```
scripts/ios generate                       # ios/Matrix.xcodeproj, made from ios/project.yml
scripts/ios build                          # for the simulator
scripts/ios test ["iPhone 17" ...]         # use it in simulators against a test server
```

The project is generated: change `ios/project.yml`, not the project. `scripts/ios test` pairs with a
code, controls, types, turns the device and comes back from the background, and checks what the
server's simulated keyboard and pointer received. Its screenshots go to `.build/ios/screenshots`.

To run it on a device: `scripts/ios generate`, open `ios/Matrix.xcodeproj`, sign in to the team under
Xcode's Settings, Accounts, choose the device and run. The bundle identifier is `online.able.matrix`.

## Connecting

Macs sharing on the same network are listed; the first time, the Mac shows a six-digit code to type
in. An address (`mini.local`, `192.168.1.20:7341`) or a `matrix://` pairing link works too. A link
opened from another app is only used after a yes. The device's key is kept in its keychain, on this
device only: a new or restored device pairs again.

## Touch

| | Like a trackpad (iPhone default) | Point where I touch (iPad default) |
|---|---|---|
| Tap | Click where the pointer is | Click there |
| Two-finger tap | Right click | Right click there |
| Drag | Move the pointer | Move the pointer; when zoomed, move the picture |
| Touch and hold, then drag | Drag | Drag |
| Two-finger drag | Scroll | Scroll |
| Pinch; three-finger drag | Zoom; move the zoomed picture | The same |

The first touch only takes control. If another viewer has it, the app asks before taking over.
A trackpad, mouse or keyboard attached to the device works directly. The bar above the on-screen
keyboard has the keys it lacks: tap a modifier once for the next key, twice to hold it.

In the background the app disconnects and gives up control; it reconnects when it is opened again.

## Not there yet

- 4:2:2 colour: the app asks for HEVC 4:2:0 or H.264.
- Relays, other than through a link that names one, and picking a Mac's display resolution.
- App Store or TestFlight builds in the release workflow. Uploading also needs an answer to
  Apple's encryption export question (the app has its own post-quantum encryption).
