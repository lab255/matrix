# HID bridge serial protocol, version 1

The link between the server and the microcontroller that appears to the target as a USB keyboard
and mouse. The microcontroller's USB port faces the target; this protocol runs on its UART
(115200 baud, 8N1) through a USB-TTL adapter on the server. Reference implementations:
`Sources/MatrixHID/UART.swift` (host) and `firmware/core/mx_proto.c` (device). Shared test
vectors are in `firmware/vectors/uart.txt`.

## Framing

```
type u8 | seq u8 | payload (0..60 bytes) | crc8
```

The frame is COBS-encoded and followed by a single `0x00` delimiter. `crc8` covers type, seq and
payload: polynomial 0x07, initial value 0, no reflection (check value for `123456789` is 0xF4).
Frames that fail COBS decoding or the CRC are dropped silently. Multi-byte payload fields are
little-endian, as in USB HID reports.

## Host to device

| Type | Name | Payload | Reply |
|---|---|---|---|
| 0x01 | keyboard | `mods u8`, `keys[6]` | ack or nak |
| 0x02 | mouse, absolute | `buttons u8`, `x u16`, `y u16` (0 to 32767), `wheel i8`, `pan i8` | ack or nak |
| 0x03 | mouse, relative | `buttons u8`, `dx i8`, `dy i8`, `wheel i8`, `pan i8` | ack or nak |
| 0x04 | consumer | `usage u16` (0 releases) | ack or nak |
| 0x05 | heartbeat | none | status |
| 0x06 | release all | none | ack |
| 0x07 | vendor out | up to 60 bytes for the target-side daemon | none |
| 0x08 | get info | none | info |
| 0x09 | pulse | `line u8` (0 power, 1 reset), `duration u16` in ms (1 to 10000) | ack, or nak (bad length) for an unknown line or duration |

## Device to host

| Type | Name | Payload |
|---|---|---|
| 0x81 | ack | `free u8`: free slots in the report queue after accepting the frame. `seq` echoes the frame. |
| 0x82 | status | `usbState u8` (0 not configured, 1 configured, 2 suspended), `leds u8`, `bootProtocol u8`, `free u8` |
| 0x83 | info | `protocol u8` (1), `fwMajor u8`, `fwMinor u8`, `queueSize u8` |
| 0x84 | vendor in | up to 60 bytes from the target-side daemon |
| 0x85 | credit | `free u8`: sent when a report leaves the queue and the last free count the host heard was 0 |
| 0x86 | nak | `reason u8`: 1 queue full, 2 bad length, 3 unknown type. `seq` echoes the frame. |

## Behaviour

- **Report queue.** The device queues reports (16 slots) and sends one per USB poll of the
  matching endpoint. Every report is delivered in order; nothing is merged, so a key press and
  its release always both reach the target.
- **Flow control.** The host tracks free slots from `ack`, `credit` and `status` and does not
  send a report when it believes none are free. Because the byte stream is ordered, the host's
  credit after any of those frames is `free` minus the number of report frames it has sent that
  are not yet acknowledged.
- **Watchdog.** If the device receives no valid frame for 1000 ms it releases all keys and
  buttons. The host sends a heartbeat every 250 ms.
- **Release all** empties the queue, then sends an all-released keyboard report and mouse report.
- **Pulse** presses a front-panel button of the target (through an optocoupler) for the given time.
  It always ends by itself, also when the server goes silent, so a button cannot be left held.
- **Status** is also sent unprompted when the LED state or USB state changes.
- **Vendor data** is an opaque byte stream in each direction between the server and the
  target-side daemon, carried over a vendor-defined HID interface. The clipboard daemon sends
  UTF-8 text terminated by a zero byte, and a lone 0x18 byte after reconnecting, which tells the
  server to discard any partly received text.
