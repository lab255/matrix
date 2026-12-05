/* Matrix HID bridge: portable protocol core. See docs/hid-uart.md.
 *
 * No dynamic memory, no platform headers. The platform layer (firmware/avr) feeds received UART
 * bytes in, pulls HID reports out when a USB endpoint is ready, and provides a UART write function.
 */
#ifndef MX_PROTO_H
#define MX_PROTO_H

#include <stdbool.h>
#include <stdint.h>

#define MX_PROTOCOL_VERSION 1
#define MX_FW_MAJOR 0
#define MX_FW_MINOR 1
#define MX_QUEUE_SIZE 16
#define MX_MAX_PAYLOAD 60
#define MX_WATCHDOG_MS 1000

enum {
    MX_KEYBOARD = 0x01, MX_MOUSE_ABS = 0x02, MX_MOUSE_REL = 0x03, MX_CONSUMER = 0x04,
    MX_HEARTBEAT = 0x05, MX_RELEASE_ALL = 0x06, MX_VENDOR_OUT = 0x07, MX_GET_INFO = 0x08, MX_PULSE = 0x09,
    MX_ACK = 0x81, MX_STATUS = 0x82, MX_INFO = 0x83, MX_VENDOR_IN = 0x84, MX_CREDIT = 0x85, MX_NAK = 0x86
};
enum { MX_NAK_QUEUE_FULL = 1, MX_NAK_BAD_LENGTH = 2, MX_NAK_UNKNOWN_TYPE = 3 };
/* Lines the bridge can pulse, wired through optocouplers to the target's front-panel header. */
enum { MX_LINE_POWER = 0, MX_LINE_RESET = 1, MX_LINE_COUNT = 2 };
#define MX_MAX_PULSE_MS 10000
enum { MX_USB_DETACHED = 0, MX_USB_CONFIGURED = 1, MX_USB_SUSPENDED = 2 };

/* One HID input report waiting to be sent to the target. `kind` is MX_KEYBOARD..MX_CONSUMER. */
typedef struct {
    uint8_t kind;
    uint8_t len;
    uint8_t data[7];
} mx_report;

typedef struct {
    /* Write bytes to the UART towards the server. */
    void (*uart_write)(void *ctx, const uint8_t *data, uint8_t len);
    /* Deliver bytes from the server to the target-side daemon (vendor HID IN endpoint). May be NULL. */
    void (*vendor_out)(void *ctx, const uint8_t *data, uint8_t len);
    /* Drive a front-panel line: active means "button pressed". May be NULL if nothing is wired. */
    void (*set_line)(void *ctx, uint8_t line, bool active);
    void *ctx;
} mx_hal;

typedef struct {
    mx_hal hal;
    uint8_t rx[72];
    uint8_t rx_len;
    bool rx_overflow;
    mx_report queue[MX_QUEUE_SIZE];
    uint8_t q_head, q_count;
    uint8_t advertised;            /* free count the host last heard */
    uint8_t usb_state, leds, boot_protocol;
    uint32_t last_frame_ms;
    bool watchdog_fired;
    /* What is currently held down on the target, so a release only sends what is needed. */
    bool abs_seen;
    uint8_t abs_buttons, abs_x[2], abs_y[2];
    bool consumer_down;
    /* Front-panel pulses in progress. */
    bool line_active[MX_LINE_COUNT];
    uint32_t line_until[MX_LINE_COUNT];
} mx_core;

void mx_init(mx_core *c, const mx_hal *hal);

/* Feed one byte received from the UART. */
void mx_rx_byte(mx_core *c, uint8_t byte, uint32_t now_ms);

/* Call regularly (every few milliseconds) to run the watchdog. */
void mx_tick(mx_core *c, uint32_t now_ms);

/* The next report to send, if any. It stays queued until mx_pop_report. */
bool mx_peek_report(const mx_core *c, mx_report *out);

/* Call once the USB stack has accepted the report returned by mx_peek_report. */
void mx_pop_report(mx_core *c);

/* State changes reported by the USB stack. Each sends a status frame if the value changed. */
void mx_set_usb_state(mx_core *c, uint8_t state);
void mx_set_leds(mx_core *c, uint8_t leds);
void mx_set_boot_protocol(mx_core *c, bool boot);

/* Bytes from the target-side daemon (vendor HID OUT endpoint), forwarded to the server. len <= 60. */
void mx_vendor_in(mx_core *c, const uint8_t *data, uint8_t len);

/* Exposed for tests. */
uint8_t mx_crc8(const uint8_t *data, uint8_t len);
uint8_t mx_cobs_encode(const uint8_t *in, uint8_t len, uint8_t *out);
int16_t mx_cobs_decode(const uint8_t *in, uint8_t len, uint8_t *out);   /* -1 if malformed */

#endif
