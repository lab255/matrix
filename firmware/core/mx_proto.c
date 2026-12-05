#include "mx_proto.h"

#include <string.h>

uint8_t mx_crc8(const uint8_t *data, uint8_t len) {
    uint8_t crc = 0;
    for (uint8_t i = 0; i < len; i++) {
        crc ^= data[i];
        for (uint8_t b = 0; b < 8; b++) crc = (crc & 0x80) ? (uint8_t)((crc << 1) ^ 0x07) : (uint8_t)(crc << 1);
    }
    return crc;
}

/* Inputs here are at most 63 bytes, so the 254-byte block rule of COBS never applies. */
uint8_t mx_cobs_encode(const uint8_t *in, uint8_t len, uint8_t *out) {
    uint8_t code_index = 0, code = 1, n = 1;
    for (uint8_t i = 0; i < len; i++) {
        if (in[i] == 0) {
            out[code_index] = code; code_index = n++; code = 1;
        } else {
            out[n++] = in[i]; code++;
        }
    }
    out[code_index] = code;
    return n;
}

int16_t mx_cobs_decode(const uint8_t *in, uint8_t len, uint8_t *out) {
    uint8_t i = 0, n = 0;
    while (i < len) {
        uint8_t code = in[i++];
        if (code == 0 || (uint16_t)i + code - 1 > len) return -1;
        for (uint8_t k = 1; k < code; k++) {
            if (in[i] == 0) return -1;
            out[n++] = in[i++];
        }
        if (code != 0xFF && i < len) out[n++] = 0;
    }
    return n;
}

static uint8_t free_slots(const mx_core *c) { return (uint8_t)(MX_QUEUE_SIZE - c->q_count); }

static void send_frame(mx_core *c, uint8_t type, uint8_t seq, const uint8_t *payload, uint8_t len) {
    uint8_t raw[MX_MAX_PAYLOAD + 3], wire[MX_MAX_PAYLOAD + 6];
    raw[0] = type; raw[1] = seq;
    if (len) memcpy(raw + 2, payload, len);
    raw[len + 2] = mx_crc8(raw, (uint8_t)(len + 2));
    uint8_t n = mx_cobs_encode(raw, (uint8_t)(len + 3), wire);
    wire[n++] = 0;
    if (type == MX_ACK || type == MX_CREDIT) c->advertised = payload[0];
    if (type == MX_STATUS) c->advertised = payload[3];
    c->hal.uart_write(c->hal.ctx, wire, n);
}

static void send_status(mx_core *c, uint8_t seq) {
    uint8_t p[4] = { c->usb_state, c->leds, c->boot_protocol, free_slots(c) };
    send_frame(c, MX_STATUS, seq, p, 4);
}

static void send1(mx_core *c, uint8_t type, uint8_t seq, uint8_t value) { send_frame(c, type, seq, &value, 1); }

static bool push(mx_core *c, uint8_t kind, const uint8_t *data, uint8_t len) {
    if (c->q_count >= MX_QUEUE_SIZE) return false;
    mx_report *r = &c->queue[(uint8_t)(c->q_head + c->q_count) % MX_QUEUE_SIZE];
    r->kind = kind; r->len = len;
    memset(r->data, 0, sizeof r->data);
    if (len) memcpy(r->data, data, len);
    c->q_count++;
    switch (kind) {
    case MX_MOUSE_ABS:
        c->abs_seen = true; c->abs_buttons = data[0];
        c->abs_x[0] = data[1]; c->abs_x[1] = data[2]; c->abs_y[0] = data[3]; c->abs_y[1] = data[4];
        break;
    case MX_CONSUMER: c->consumer_down = (data[0] | data[1]) != 0; break;
    default: break;
    }
    return true;
}

/* Drop everything pending and queue the reports that put the target back to "nothing held". */
static void release_all(mx_core *c) {
    static const uint8_t zeros[7] = { 0 };
    c->q_head = 0; c->q_count = 0;
    push(c, MX_KEYBOARD, zeros, 7);
    push(c, MX_MOUSE_REL, zeros, 5);
    if (c->abs_seen && c->abs_buttons) {
        uint8_t p[7] = { 0, c->abs_x[0], c->abs_x[1], c->abs_y[0], c->abs_y[1], 0, 0 };
        push(c, MX_MOUSE_ABS, p, 7);
    }
    if (c->consumer_down) push(c, MX_CONSUMER, zeros, 2);
}

static void handle_frame(mx_core *c, const uint8_t *raw, uint8_t n, uint32_t now_ms) {
    uint8_t type = raw[0], seq = raw[1], len = (uint8_t)(n - 3);
    const uint8_t *payload = raw + 2;
    c->last_frame_ms = now_ms;
    c->watchdog_fired = false;
    uint8_t want = 0;
    switch (type) {
    case MX_KEYBOARD: case MX_MOUSE_ABS: want = 7; break;
    case MX_MOUSE_REL: want = 5; break;
    case MX_CONSUMER: want = 2; break;
    case MX_HEARTBEAT: send_status(c, seq); return;
    case MX_GET_INFO: {
        uint8_t p[4] = { MX_PROTOCOL_VERSION, MX_FW_MAJOR, MX_FW_MINOR, MX_QUEUE_SIZE };
        send_frame(c, MX_INFO, seq, p, 4);
        return;
    }
    case MX_RELEASE_ALL: release_all(c); send1(c, MX_ACK, seq, free_slots(c)); return;
    case MX_VENDOR_OUT: if (c->hal.vendor_out) c->hal.vendor_out(c->hal.ctx, payload, len); return;
    case MX_PULSE: {
        /* line u8, duration u16 (ms). A pulse always ends by itself; the server cannot leave a button held. */
        uint16_t ms = len == 3 ? (uint16_t)(payload[1] | ((uint16_t)payload[2] << 8)) : 0;
        if (len != 3 || payload[0] >= MX_LINE_COUNT || ms == 0 || ms > MX_MAX_PULSE_MS) { send1(c, MX_NAK, seq, MX_NAK_BAD_LENGTH); return; }
        c->line_active[payload[0]] = true;
        c->line_until[payload[0]] = now_ms + ms;
        if (c->hal.set_line) c->hal.set_line(c->hal.ctx, payload[0], true);
        send1(c, MX_ACK, seq, free_slots(c));
        return;
    }
    default: send1(c, MX_NAK, seq, MX_NAK_UNKNOWN_TYPE); return;
    }
    if (len != want) { send1(c, MX_NAK, seq, MX_NAK_BAD_LENGTH); return; }
    if (!push(c, type, payload, len)) { send1(c, MX_NAK, seq, MX_NAK_QUEUE_FULL); return; }
    send1(c, MX_ACK, seq, free_slots(c));
}

void mx_init(mx_core *c, const mx_hal *hal) {
    memset(c, 0, sizeof *c);
    c->hal = *hal;
}

void mx_rx_byte(mx_core *c, uint8_t byte, uint32_t now_ms) {
    if (byte != 0) {
        if (c->rx_len < sizeof c->rx) c->rx[c->rx_len++] = byte; else c->rx_overflow = true;
        return;
    }
    uint8_t raw[sizeof c->rx];
    int16_t n = -1;
    if (!c->rx_overflow && c->rx_len > 0) n = mx_cobs_decode(c->rx, c->rx_len, raw);
    c->rx_len = 0; c->rx_overflow = false;
    if (n < 3 || n > MX_MAX_PAYLOAD + 3) return;
    if (mx_crc8(raw, (uint8_t)(n - 1)) != raw[n - 1]) return;
    handle_frame(c, raw, (uint8_t)n, now_ms);
}

void mx_tick(mx_core *c, uint32_t now_ms) {
    for (uint8_t line = 0; line < MX_LINE_COUNT; line++) {
        /* Signed difference so the comparison survives the millisecond counter wrapping. */
        if (c->line_active[line] && (int32_t)(now_ms - c->line_until[line]) >= 0) {
            c->line_active[line] = false;
            if (c->hal.set_line) c->hal.set_line(c->hal.ctx, line, false);
        }
    }
    if (c->watchdog_fired || (uint32_t)(now_ms - c->last_frame_ms) <= MX_WATCHDOG_MS) return;
    /* The server went quiet: never leave a key or button held down on the target. */
    c->watchdog_fired = true;
    release_all(c);
}

bool mx_peek_report(const mx_core *c, mx_report *out) {
    if (c->q_count == 0) return false;
    *out = c->queue[c->q_head];
    return true;
}

void mx_pop_report(mx_core *c) {
    if (c->q_count == 0) return;
    c->q_head = (uint8_t)((c->q_head + 1) % MX_QUEUE_SIZE);
    c->q_count--;
    /* The host believes the queue is full; tell it a slot opened rather than making it wait for a heartbeat. */
    if (c->advertised == 0) send1(c, MX_CREDIT, 0, free_slots(c));
}

void mx_set_usb_state(mx_core *c, uint8_t state) {
    if (c->usb_state == state) return;
    c->usb_state = state; send_status(c, 0);
}

void mx_set_leds(mx_core *c, uint8_t leds) {
    if (c->leds == leds) return;
    c->leds = leds; send_status(c, 0);
}

void mx_set_boot_protocol(mx_core *c, bool boot) {
    uint8_t v = boot ? 1 : 0;
    if (c->boot_protocol == v) return;
    c->boot_protocol = v; send_status(c, 0);
}

void mx_vendor_in(mx_core *c, const uint8_t *data, uint8_t len) {
    if (len > MX_MAX_PAYLOAD) len = MX_MAX_PAYLOAD;
    send_frame(c, MX_VENDOR_IN, 0, data, len);
}
