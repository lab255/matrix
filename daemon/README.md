# matrix-clipd

Optional daemon for a machine controlled through Matrix. It watches that machine's clipboard and
sends new text out through the Matrix HID bridge's vendor HID interface, so the target needs no
network connection and no driver. The server forwards the text to connected clients. In the other
direction, a client can put text on this machine's clipboard (`clipboard.set`), which carries any
character, unlike typing.

```
cargo build --release
target/release/matrix-clipd            # run in the user's session (it needs clipboard access)
```

Builds for Windows, Linux and macOS. On Linux the user needs permission to open the bridge's
hidraw device, for example with a udev rule:

```
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="0001", TAG+="uaccess"
```

The bridge uses a shared test USB ID (pid.codes 1209:0001), so the daemon also requires the
product name "Matrix HID Bridge", and sends nothing while more than one device matches.

State: the framing is unit tested (`cargo test`). Clipboard polling and HID output have not been
run against a real bridge yet. Text only; clipboards larger than 256 kB are skipped.
