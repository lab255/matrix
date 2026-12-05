#ifndef MATRIX_DESCRIPTORS_H
#define MATRIX_DESCRIPTORS_H

#include <avr/pgmspace.h>
#include <LUFA/Drivers/USB/USB.h>

/* pid.codes test identifiers. Replace with your own before distributing hardware. */
#define MATRIX_VID 0x1209
#define MATRIX_PID 0x0001

enum { INTERFACE_ID_Keyboard = 0, INTERFACE_ID_Pointer = 1, INTERFACE_ID_Vendor = 2 };

#define KEYBOARD_IN_EPADDR (ENDPOINT_DIR_IN | 1)
#define POINTER_IN_EPADDR  (ENDPOINT_DIR_IN | 2)
#define VENDOR_IN_EPADDR   (ENDPOINT_DIR_IN | 3)
#define VENDOR_OUT_EPADDR  (ENDPOINT_DIR_OUT | 4)

#define KEYBOARD_EPSIZE 8
#define POINTER_EPSIZE 8
#define VENDOR_EPSIZE 64

/* Report IDs on the pointer interface. The payloads match the serial protocol's report payloads. */
#define REPORT_ID_MOUSE_ABS 1
#define REPORT_ID_MOUSE_REL 2
#define REPORT_ID_CONSUMER  3

typedef struct {
    USB_Descriptor_Configuration_Header_t Config;
    USB_Descriptor_Interface_t Keyboard_Interface;
    USB_HID_Descriptor_HID_t Keyboard_HID;
    USB_Descriptor_Endpoint_t Keyboard_IN;
    USB_Descriptor_Interface_t Pointer_Interface;
    USB_HID_Descriptor_HID_t Pointer_HID;
    USB_Descriptor_Endpoint_t Pointer_IN;
    USB_Descriptor_Interface_t Vendor_Interface;
    USB_HID_Descriptor_HID_t Vendor_HID;
    USB_Descriptor_Endpoint_t Vendor_IN;
    USB_Descriptor_Endpoint_t Vendor_OUT;
} USB_Descriptor_Configuration_t;

enum { STRING_ID_Language = 0, STRING_ID_Manufacturer = 1, STRING_ID_Product = 2 };

uint16_t CALLBACK_USB_GetDescriptor(const uint16_t wValue, const uint16_t wIndex, const void **const DescriptorAddress)
    ATTR_WARN_UNUSED_RESULT ATTR_NON_NULL_PTR_ARG(3);

#endif
