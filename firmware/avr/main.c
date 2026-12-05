/* Matrix HID bridge for the ATmega32U4.
 *
 * USB faces the target (keyboard, pointer, vendor channel). USART1 (pins D0/D1 on Arduino
 * Leonardo, Micro and Pro Micro) faces the server through a USB-TTL adapter. All protocol logic
 * lives in ../core/mx_proto.c, which is tested natively; this file is only glue.
 *
 * NOTE: no AVR toolchain or board was available when this was written. It has been parsed against
 * the real LUFA and avr-libc headers (syntax-check.sh) but never compiled for AVR or run.
 */
#include <avr/interrupt.h>
#include <avr/io.h>
#include <avr/power.h>
#include <avr/wdt.h>
#include <string.h>
#include <util/atomic.h>

#include <LUFA/Drivers/USB/USB.h>

#include "Descriptors.h"
#include "mx_proto.h"

#ifndef MATRIX_BAUD
#define MATRIX_BAUD 115200UL
#endif

static mx_core core;

/* ---- millisecond clock (Timer0, 1 kHz) ---- */

static volatile uint32_t ms_ticks;
ISR(TIMER0_COMPA_vect) { ms_ticks++; }
static uint32_t millis(void) {
    uint32_t v;
    ATOMIC_BLOCK(ATOMIC_RESTORESTATE) { v = ms_ticks; }
    return v;
}

/* ---- UART with interrupt-driven ring buffers ---- */

#define RX_SIZE 128 /* powers of two */
#define TX_SIZE 128
static volatile uint8_t rx_buf[RX_SIZE], rx_head, rx_tail;
static volatile uint8_t tx_buf[TX_SIZE], tx_head, tx_tail;

ISR(USART1_RX_vect) {
    uint8_t b = UDR1, next = (uint8_t)((rx_head + 1) & (RX_SIZE - 1));
    if (next != rx_tail) { rx_buf[rx_head] = b; rx_head = next; } /* on overflow the frame fails its CRC and is dropped */
}

ISR(USART1_UDRE_vect) {
    if (tx_head == tx_tail) { UCSR1B &= (uint8_t)~_BV(UDRIE1); return; }
    UDR1 = tx_buf[tx_tail];
    tx_tail = (uint8_t)((tx_tail + 1) & (TX_SIZE - 1));
}

static void uart_init(void) {
    UCSR1A = _BV(U2X1);
    UBRR1 = (uint16_t)((F_CPU / 4 / MATRIX_BAUD - 1) / 2); /* rounded divisor for double-speed mode */
    UCSR1C = _BV(UCSZ11) | _BV(UCSZ10);                    /* 8N1 */
    UCSR1B = _BV(RXEN1) | _BV(TXEN1) | _BV(RXCIE1);
}

static void uart_write(void *ctx, const uint8_t *data, uint8_t len) {
    (void)ctx;
    for (uint8_t i = 0; i < len; i++) {
        uint8_t next = (uint8_t)((tx_head + 1) & (TX_SIZE - 1));
        while (next == tx_tail) { } /* buffer full: wait for the transmit interrupt to make room */
        tx_buf[tx_head] = data[i];
        tx_head = next;
        UCSR1B |= _BV(UDRIE1);
    }
}

/* ---- vendor channel towards the target-side daemon ---- */

#define VENDOR_SLOTS 4
static uint8_t vendor_q[VENDOR_SLOTS][VENDOR_EPSIZE], vendor_head, vendor_count;

static void vendor_out(void *ctx, const uint8_t *data, uint8_t len) {
    (void)ctx;
    if (vendor_count >= VENDOR_SLOTS || len > VENDOR_EPSIZE - 1) return; /* no daemon reading: drop */
    uint8_t *slot = vendor_q[(uint8_t)(vendor_head + vendor_count) % VENDOR_SLOTS];
    memset(slot, 0, VENDOR_EPSIZE);
    slot[0] = len;
    memcpy(slot + 1, data, len);
    vendor_count++;
}

/* ---- front-panel lines (optional) ----
 *
 * PD4 (Arduino D4) presses the power button, PC6 (Arduino D5) the reset button, each through an
 * optocoupler: pin -> 330 ohm -> opto LED -> GND, opto transistor across the motherboard's
 * PWR_SW / RESET_SW header pins. Active high; the pins idle low, including during reset of the bridge.
 */
static void set_line(void *ctx, uint8_t line, bool active) {
    (void)ctx;
    if (line == MX_LINE_POWER) { if (active) PORTD |= _BV(PD4); else PORTD &= (uint8_t)~_BV(PD4); }
    if (line == MX_LINE_RESET) { if (active) PORTC |= _BV(PC6); else PORTC &= (uint8_t)~_BV(PC6); }
}

/* ---- USB events ----
 *
 * These run in interrupt context (INTERRUPT_CONTROL_ENDPOINT and the general USB interrupt). The
 * protocol core and the UART transmit buffer belong to the main loop, so events only record what
 * happened; the main loop applies it.
 */

#define PENDING_USB_STATE 0x01
#define PENDING_LEDS      0x02
#define PENDING_PROTOCOL  0x04
static volatile uint8_t pending, pending_usb_state, pending_leds, pending_boot;
static volatile uint8_t boot_protocol; /* what GetProtocol reports; mirrors the core's value */

static void note_usb_state(uint8_t state) { pending_usb_state = state; pending |= PENDING_USB_STATE; }

void EVENT_USB_Device_Connect(void) { }
void EVENT_USB_Device_Disconnect(void) { note_usb_state(MX_USB_DETACHED); }
void EVENT_USB_Device_Suspend(void) { note_usb_state(MX_USB_SUSPENDED); }
void EVENT_USB_Device_WakeUp(void) {
    note_usb_state(USB_DeviceState == DEVICE_STATE_Configured ? MX_USB_CONFIGURED : MX_USB_DETACHED);
}

void EVENT_USB_Device_ConfigurationChanged(void) {
    bool ok = true;
    ok &= Endpoint_ConfigureEndpoint(KEYBOARD_IN_EPADDR, EP_TYPE_INTERRUPT, KEYBOARD_EPSIZE, 1);
    ok &= Endpoint_ConfigureEndpoint(POINTER_IN_EPADDR, EP_TYPE_INTERRUPT, POINTER_EPSIZE, 1);
    ok &= Endpoint_ConfigureEndpoint(VENDOR_IN_EPADDR, EP_TYPE_INTERRUPT, VENDOR_EPSIZE, 1);
    ok &= Endpoint_ConfigureEndpoint(VENDOR_OUT_EPADDR, EP_TYPE_INTERRUPT, VENDOR_EPSIZE, 1);
    boot_protocol = 0; pending_boot = 0; pending |= PENDING_PROTOCOL;
    note_usb_state(ok ? MX_USB_CONFIGURED : MX_USB_DETACHED);
}

/* Apply what the USB events recorded. Main loop only. */
static void apply_usb_events(void) {
    uint8_t what, state, leds, boot;
    ATOMIC_BLOCK(ATOMIC_RESTORESTATE) { what = pending; pending = 0; state = pending_usb_state; leds = pending_leds; boot = pending_boot; }
    if (what & PENDING_PROTOCOL) mx_set_boot_protocol(&core, boot != 0);
    if (what & PENDING_USB_STATE) mx_set_usb_state(&core, state);
    if (what & PENDING_LEDS) mx_set_leds(&core, leds);
}

static uint8_t idle_rate;
static uint8_t last_keyboard[8];

void EVENT_USB_Device_ControlRequest(void) {
    const uint8_t type = USB_ControlRequest.bmRequestType;
    const bool to_host = type == (REQDIR_DEVICETOHOST | REQTYPE_CLASS | REQREC_INTERFACE);
    const bool to_device = type == (REQDIR_HOSTTODEVICE | REQTYPE_CLASS | REQREC_INTERFACE);
    const uint8_t interface = (uint8_t)USB_ControlRequest.wIndex;

    switch (USB_ControlRequest.bRequest) {
    case HID_REQ_GetReport:
        if (to_host && interface == INTERFACE_ID_Keyboard) {
            Endpoint_ClearSETUP();
            Endpoint_Write_Control_Stream_LE(last_keyboard, sizeof last_keyboard);
            Endpoint_ClearOUT();
        }
        break;
    case HID_REQ_SetReport:
        if (to_device && interface == INTERFACE_ID_Keyboard) { /* keyboard LEDs */
            Endpoint_ClearSETUP();
            while (!Endpoint_IsOUTReceived()) {
                if (USB_DeviceState == DEVICE_STATE_Unattached) return;
            }
            uint8_t leds = Endpoint_Read_8();
            Endpoint_ClearOUT();
            Endpoint_ClearStatusStage();
            ATOMIC_BLOCK(ATOMIC_RESTORESTATE) { pending_leds = leds; pending |= PENDING_LEDS; }
        }
        break;
    case HID_REQ_GetProtocol:
        if (to_host && interface == INTERFACE_ID_Keyboard) {
            Endpoint_ClearSETUP();
            Endpoint_Write_8(boot_protocol ? 0 : 1);
            Endpoint_ClearIN();
            Endpoint_ClearStatusStage();
        }
        break;
    case HID_REQ_SetProtocol:
        if (to_device && interface == INTERFACE_ID_Keyboard) {
            Endpoint_ClearSETUP();
            Endpoint_ClearStatusStage();
            /* The boot and report layouts are identical here, so this only needs recording. */
            boot_protocol = (USB_ControlRequest.wValue & 0xFF) == 0;
            ATOMIC_BLOCK(ATOMIC_RESTORESTATE) { pending_boot = boot_protocol; pending |= PENDING_PROTOCOL; }
        }
        break;
    case HID_REQ_SetIdle:
        if (to_device) {
            Endpoint_ClearSETUP();
            Endpoint_ClearStatusStage();
            idle_rate = (uint8_t)(USB_ControlRequest.wValue >> 8);
        }
        break;
    case HID_REQ_GetIdle:
        if (to_host) {
            Endpoint_ClearSETUP();
            Endpoint_Write_8(idle_rate);
            Endpoint_ClearIN();
            Endpoint_ClearStatusStage();
        }
        break;
    }
}

/* ---- main loop ---- */

/* How long a report for the pointer endpoint waits when nobody polls that endpoint. Firmware setup
 * screens and boot loaders often poll only the keyboard; without a limit one pointer report at the
 * head of the queue would hold back every key behind it. Pure motion is given up on quickly. A
 * report that changes a button or a consumer key matters more (losing a release leaves it held on
 * a host that is merely slow), so it waits much longer before the queue is allowed to move on. */
#define MOTION_PATIENCE_MS 20
#define STATE_PATIENCE_MS 500

/* Send the report at the head of the queue if its endpoint can take it. Order across interfaces is preserved. */
static void pump_reports(uint32_t now) {
    static uint32_t waiting_since;
    static bool waiting;
    static mx_report waiting_for;
    static uint8_t abs_buttons_sent, rel_buttons_sent;
    mx_report r;
    if (!mx_peek_report(&core, &r)) { waiting = false; return; }
    if (r.kind == MX_KEYBOARD) {
        waiting = false;
        Endpoint_SelectEndpoint(KEYBOARD_IN_EPADDR);
        if (!Endpoint_IsINReady()) return;
        uint8_t report[8] = { r.data[0], 0, r.data[1], r.data[2], r.data[3], r.data[4], r.data[5], r.data[6] };
        ATOMIC_BLOCK(ATOMIC_RESTORESTATE) { memcpy(last_keyboard, report, sizeof report); }
        Endpoint_Write_Stream_LE(report, sizeof report, NULL);
        Endpoint_ClearIN();
    } else {
        Endpoint_SelectEndpoint(POINTER_IN_EPADDR);
        if (!Endpoint_IsINReady()) {
            /* Time each report separately: the head may have changed since the last look (release-all rewrites the queue). */
            if (!waiting || memcmp(&waiting_for, &r, sizeof r) != 0) { waiting = true; waiting_for = r; waiting_since = now; return; }
            bool motion_only = (r.kind == MX_MOUSE_ABS && r.data[0] == abs_buttons_sent) || (r.kind == MX_MOUSE_REL && r.data[0] == rel_buttons_sent);
            if ((uint32_t)(now - waiting_since) < (motion_only ? MOTION_PATIENCE_MS : STATE_PATIENCE_MS)) return;
            /* Nobody is reading the pointer endpoint: discard this report so the queue keeps moving. */
        } else {
            Endpoint_Write_8(r.kind == MX_MOUSE_ABS ? REPORT_ID_MOUSE_ABS : r.kind == MX_MOUSE_REL ? REPORT_ID_MOUSE_REL : REPORT_ID_CONSUMER);
            Endpoint_Write_Stream_LE(r.data, r.len, NULL);
            Endpoint_ClearIN();
            if (r.kind == MX_MOUSE_ABS) abs_buttons_sent = r.data[0];
            if (r.kind == MX_MOUSE_REL) rel_buttons_sent = r.data[0];
        }
        waiting = false;
    }
    mx_pop_report(&core);
}

static void pump_vendor(void) {
    Endpoint_SelectEndpoint(VENDOR_OUT_EPADDR);
    if (Endpoint_IsOUTReceived()) {
        uint8_t buf[VENDOR_EPSIZE] = { 0 };
        uint16_t n = Endpoint_BytesInEndpoint();
        if (n > VENDOR_EPSIZE) n = VENDOR_EPSIZE;
        Endpoint_Read_Stream_LE(buf, n, NULL);
        Endpoint_ClearOUT();
        uint8_t len = buf[0];
        if (len > 0 && len <= MX_MAX_PAYLOAD && len < n) mx_vendor_in(&core, buf + 1, len);
    }
    if (vendor_count) {
        Endpoint_SelectEndpoint(VENDOR_IN_EPADDR);
        if (Endpoint_IsINReady()) {
            Endpoint_Write_Stream_LE(vendor_q[vendor_head], VENDOR_EPSIZE, NULL);
            Endpoint_ClearIN();
            vendor_head = (uint8_t)((vendor_head + 1) % VENDOR_SLOTS);
            vendor_count--;
        }
    }
}

int main(void) {
    MCUSR &= (uint8_t)~_BV(WDRF);
    wdt_disable();
    clock_prescale_set(clock_div_1);

    TCCR0A = _BV(WGM01);                 /* CTC */
    TCCR0B = _BV(CS01) | _BV(CS00);      /* F_CPU / 64 */
    OCR0A = (uint8_t)(F_CPU / 64 / 1000 - 1);
    TIMSK0 = _BV(OCIE0A);

    PORTD &= (uint8_t)~_BV(PD4); DDRD |= _BV(PD4);
    PORTC &= (uint8_t)~_BV(PC6); DDRC |= _BV(PC6);

    const mx_hal hal = { uart_write, vendor_out, set_line, NULL };
    mx_init(&core, &hal);
    uart_init();
    USB_Init();
    wdt_enable(WDTO_500MS);              /* hardware watchdog: a hung loop resets the board, which releases every key */
    sei();

    for (;;) {
        wdt_reset();
        const uint32_t now = millis();
        while (rx_tail != rx_head) {
            uint8_t b = rx_buf[rx_tail];
            rx_tail = (uint8_t)((rx_tail + 1) & (RX_SIZE - 1));
            mx_rx_byte(&core, b, now);
        }
        apply_usb_events();
        mx_tick(&core, now);
        if (USB_DeviceState == DEVICE_STATE_Configured) {
            pump_reports(now);
            pump_vendor();
        }
        USB_USBTask();
    }
}
