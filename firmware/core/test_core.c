/* Native tests for the firmware core. Build and run with `make -C firmware test`. */
#include "mx_proto.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0, checks = 0;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static uint8_t out_buf[4096], vendor_buf[256];
static size_t out_len, vendor_len;
static void uart_write(void *ctx, const uint8_t *d, uint8_t n) { (void)ctx; memcpy(out_buf + out_len, d, n); out_len += n; }
static void vendor_out(void *ctx, const uint8_t *d, uint8_t n) { (void)ctx; memcpy(vendor_buf + vendor_len, d, n); vendor_len += n; }
static char line_log[256];
static void set_line(void *ctx, uint8_t line, bool active) { (void)ctx; size_t n = strlen(line_log); snprintf(line_log + n, sizeof line_log - n, "%u%c", line, active ? '+' : '-'); }
static const mx_hal hal = { uart_write, vendor_out, set_line, NULL };

static size_t unhex(const char *s, uint8_t *out) {
    size_t n = 0;
    if (s[0] == '-') return 0;
    while (s[0] && s[1] && s[0] != '\n') { unsigned v; sscanf(s, "%2x", &v); out[n++] = (uint8_t)v; s += 2; }
    return n;
}

static void send(mx_core *c, uint8_t type, uint8_t seq, const uint8_t *payload, uint8_t len, uint32_t now) {
    uint8_t raw[64], wire[70];
    raw[0] = type; raw[1] = seq; if (len) memcpy(raw + 2, payload, len);
    raw[len + 2] = mx_crc8(raw, (uint8_t)(len + 2));
    uint8_t n = mx_cobs_encode(raw, (uint8_t)(len + 3), wire);
    wire[n++] = 0;
    for (uint8_t i = 0; i < n; i++) mx_rx_byte(c, wire[i], now);
}

static void test_primitives(void) {
    CHECK(mx_crc8((const uint8_t *)"123456789", 9) == 0xF4, "crc check value");
    uint8_t enc[80], dec[80];
    const uint8_t a[] = { 0x11, 0x22, 0x00, 0x33 };
    uint8_t n = mx_cobs_encode(a, 4, enc);
    CHECK(n == 5 && memcmp(enc, "\x03\x11\x22\x02\x33", 5) == 0, "cobs encode");
    CHECK(mx_cobs_decode(enc, n, dec) == 4 && memcmp(dec, a, 4) == 0, "cobs decode");
    const uint8_t bad1[] = { 0x05, 0x11 }, bad2[] = { 0x02, 0x00 };
    CHECK(mx_cobs_decode(bad1, 2, dec) == -1, "cobs overrun");
    CHECK(mx_cobs_decode(bad2, 2, dec) == -1, "cobs embedded zero");
    for (int len = 0; len <= 63; len++) {
        uint8_t in[63];
        for (int i = 0; i < len; i++) in[i] = (uint8_t)((i * 7 + len) % 5 == 0 ? 0 : i * 31 + len);
        n = mx_cobs_encode(in, (uint8_t)len, enc);
        int zero = 0; for (int i = 0; i < n; i++) zero |= enc[i] == 0;
        CHECK(!zero && mx_cobs_decode(enc, n, dec) == len && memcmp(dec, in, (size_t)len) == 0, "cobs round trip %d", len);
    }
}

static void test_watchdog(void) {
    mx_core c; mx_report r;
    mx_init(&c, &hal); c.usb_state = MX_USB_CONFIGURED;
    const uint8_t key[7] = { 0x02, 0x04, 0, 0, 0, 0, 0 };
    send(&c, MX_KEYBOARD, 1, key, 7, 100);
    CHECK(mx_peek_report(&c, &r) && r.kind == MX_KEYBOARD && r.data[1] == 0x04, "key queued");
    mx_pop_report(&c);
    mx_tick(&c, 1100);
    CHECK(!mx_peek_report(&c, &r), "watchdog must not fire at exactly the limit");
    mx_tick(&c, 1101);
    CHECK(mx_peek_report(&c, &r) && r.kind == MX_KEYBOARD && r.len == 7 && r.data[0] == 0 && r.data[1] == 0, "watchdog releases keys");
    mx_pop_report(&c);
    CHECK(mx_peek_report(&c, &r) && r.kind == MX_MOUSE_REL && r.len == 5 && r.data[0] == 0, "watchdog releases buttons");
    mx_pop_report(&c);
    CHECK(!mx_peek_report(&c, &r), "only the release reports");
    mx_tick(&c, 5000);
    CHECK(!mx_peek_report(&c, &r), "watchdog fires once per silence");
    send(&c, MX_HEARTBEAT, 2, NULL, 0, 6000);
    mx_tick(&c, 6500);
    CHECK(!mx_peek_report(&c, &r), "a heartbeat keeps it quiet");
    mx_tick(&c, 7001);
    CHECK(mx_peek_report(&c, &r), "and it re-arms after traffic");
    /* Timer wrap-around: silence measured across the 32-bit boundary. */
    mx_init(&c, &hal);
    send(&c, MX_HEARTBEAT, 1, NULL, 0, 0xFFFFFF00u);
    mx_tick(&c, 0x00000100u);
    CHECK(!mx_peek_report(&c, &r), "512 ms across the wrap is not a timeout");
    mx_tick(&c, 0x00000400u);
    CHECK(mx_peek_report(&c, &r), "1280 ms across the wrap is");
}

static void test_queue_wraps(void) {
    mx_core c; mx_report r;
    mx_init(&c, &hal); c.usb_state = MX_USB_CONFIGURED;
    for (int i = 0; i < 100; i++) {
        uint8_t key[7] = { 0, (uint8_t)(4 + i % 100), 0, 0, 0, 0, 0 };
        send(&c, MX_KEYBOARD, (uint8_t)i, key, 7, 0);
        if (i % 3 == 2) { for (int k = 0; k < 3; k++) { CHECK(mx_peek_report(&c, &r) && r.data[1] == 4 + (i - 2 + k), "order at %d", i); mx_pop_report(&c); } }
    }
}

static void test_pulses(void) {
    mx_core c; mx_init(&c, &hal); c.usb_state = MX_USB_CONFIGURED;
    line_log[0] = 0; out_len = 0;
    const uint8_t press[3] = { MX_LINE_POWER, 200, 0 };
    send(&c, MX_PULSE, 1, press, 3, 1000);
    CHECK(strcmp(line_log, "0+") == 0, "power line goes active at once (%s)", line_log);
    CHECK(out_len > 0 && out_buf[1] == MX_ACK, "pulse is acknowledged");
    mx_tick(&c, 1199);
    CHECK(strcmp(line_log, "0+") == 0, "still held just before the end");
    mx_tick(&c, 1200);
    CHECK(strcmp(line_log, "0+0-") == 0, "released on time (%s)", line_log);
    mx_tick(&c, 5000);
    CHECK(strcmp(line_log, "0+0-") == 0, "released once");
    /* A longer pulse on one line while a short one runs on the other; a new pulse restarts the timer. */
    line_log[0] = 0;
    const uint8_t hold[3] = { MX_LINE_POWER, 0x70, 0x17 }, reset[3] = { MX_LINE_RESET, 100, 0 };   /* 6000 ms, 100 ms */
    send(&c, MX_PULSE, 2, hold, 3, 10000); send(&c, MX_PULSE, 3, reset, 3, 10000);
    mx_tick(&c, 10100); mx_tick(&c, 15999);
    CHECK(strcmp(line_log, "0+1+1-") == 0, "lines are independent (%s)", line_log);
    mx_tick(&c, 16000);
    CHECK(strcmp(line_log, "0+1+1-0-") == 0, "long hold ends (%s)", line_log);
    /* The pulse ends even if the server goes silent and the watchdog fires. */
    line_log[0] = 0;
    send(&c, MX_PULSE, 4, press, 3, 20000);
    mx_tick(&c, 21500);
    CHECK(strcmp(line_log, "0+0-") == 0, "pulse ends without the server (%s)", line_log);
    /* Rejected: unknown line, zero length, too long, wrong size. Nothing is driven. */
    line_log[0] = 0;
    const uint8_t bad_line[3] = { 2, 100, 0 }, zero[3] = { 0, 0, 0 }, too_long[3] = { 0, 0x11, 0x27 }, shorter[2] = { 0, 100 };
    out_len = 0; send(&c, MX_PULSE, 5, bad_line, 3, 30000); CHECK(out_buf[1] == MX_NAK, "unknown line refused");
    out_len = 0; send(&c, MX_PULSE, 6, zero, 3, 30000); CHECK(out_buf[1] == MX_NAK, "zero duration refused");
    out_len = 0; send(&c, MX_PULSE, 7, too_long, 3, 30000); CHECK(out_buf[1] == MX_NAK, "over-long pulse refused");
    out_len = 0; send(&c, MX_PULSE, 8, shorter, 2, 30000); CHECK(out_buf[1] == MX_NAK, "short payload refused");
    CHECK(line_log[0] == 0, "nothing driven by refused pulses (%s)", line_log);
    /* Across the 32-bit millisecond wrap. */
    send(&c, MX_PULSE, 9, press, 3, 0xFFFFFF80u);
    mx_tick(&c, 0xFFFFFFF0u); CHECK(strcmp(line_log, "0+") == 0, "held across the wrap");
    mx_tick(&c, 0x00000050u); CHECK(strcmp(line_log, "0+0-") == 0, "released after the wrap (%s)", line_log);
}

static void test_vectors(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) { failures++; printf("FAIL cannot open %s\n", path); return; }
    static char line[512];
    static uint8_t a[256], b[256];
    mx_core c; mx_init(&c, &hal); c.usb_state = MX_USB_CONFIGURED;
    int n = 0, frames = 0, steps = 0;
    while (fgets(line, sizeof line, f)) {
        n++;
        char cmd[16], f1[300], f2[300], f3[300], f4[300];
        int fields = sscanf(line, "%15s %299s %299s %299s %299s", cmd, f1, f2, f3, f4);
        if (fields < 1 || cmd[0] == '#') continue;
        if (!strcmp(cmd, "frame")) {
            uint8_t raw[64]; raw[0] = (uint8_t)strtoul(f1, NULL, 16); raw[1] = (uint8_t)strtoul(f2, NULL, 16);
            size_t plen = unhex(f3, raw + 2), wlen = unhex(f4, b);
            raw[plen + 2] = mx_crc8(raw, (uint8_t)(plen + 2));
            uint8_t en = mx_cobs_encode(raw, (uint8_t)(plen + 3), a); a[en++] = 0;
            CHECK(en == wlen && memcmp(a, b, wlen) == 0, "line %d: frame encoding", n);
            uint8_t back[80];
            CHECK(mx_cobs_decode(b, (uint8_t)(wlen - 1), back) == (int16_t)(plen + 3) && memcmp(back, raw, plen + 3) == 0, "line %d: frame decoding", n);
            frames++;
        } else if (!strcmp(cmd, "in")) {
            out_len = vendor_len = 0; line_log[0] = 0;
            size_t len = unhex(f1, a);
            for (size_t i = 0; i < len; i++) mx_rx_byte(&c, a[i], 0);
            steps++;
        } else if (!strcmp(cmd, "out")) {
            size_t len = unhex(f1, a);
            CHECK(len == out_len && memcmp(a, out_buf, len) == 0, "line %d: device output differs (%zu bytes, expected %zu)", n, out_len, len);
            out_len = 0;
        } else if (!strcmp(cmd, "pop")) {
            out_len = 0;
        } else if (!strcmp(cmd, "report")) {
            mx_report r;
            size_t len = unhex(f2, a);
            int ok = mx_peek_report(&c, &r);
            CHECK(ok && r.kind == strtoul(f1, NULL, 16) && r.len == len && memcmp(r.data, a, len) == 0, "line %d: report differs", n);
            if (ok) mx_pop_report(&c);
        } else if (!strcmp(cmd, "vendor")) {
            size_t len = unhex(f1, a);
            CHECK(len == vendor_len && memcmp(a, vendor_buf, len) == 0, "line %d: vendor data differs", n);
        } else if (!strcmp(cmd, "line")) {          /* expected front-panel activity since the previous "in" */
            CHECK(strcmp(line_log, f1[0] == '-' && !f1[1] ? "" : f1) == 0, "line %d: front-panel lines %s, expected %s", n, line_log, f1);
        } else if (!strcmp(cmd, "leds")) {
            out_len = 0; mx_set_leds(&c, (uint8_t)strtoul(f1, NULL, 16));
        } else if (!strcmp(cmd, "vendorin")) {
            out_len = 0; size_t len = unhex(f1, a); mx_vendor_in(&c, a, (uint8_t)len);
        } else {
            failures++; printf("FAIL line %d: unknown command %s\n", n, cmd);
        }
    }
    fclose(f);
    CHECK(frames >= 30 && steps >= 30, "vector file looks truncated (%d frames, %d steps)", frames, steps);
}

int main(int argc, char **argv) {
    test_primitives();
    test_watchdog();
    test_queue_wraps();
    test_pulses();
    test_vectors(argc > 1 ? argv[1] : "vectors/uart.txt");
    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
