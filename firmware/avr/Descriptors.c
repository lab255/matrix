/* USB descriptors: a composite device with three HID interfaces.
 *   0  boot-protocol keyboard (works in firmware setup screens)
 *   1  absolute pointer, relative mouse and consumer keys, distinguished by report ID
 *   2  vendor-defined 64-byte reports, the channel to the optional target-side daemon
 */
#include "Descriptors.h"

const USB_Descriptor_HIDReport_Datatype_t PROGMEM KeyboardReport[] = {
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,                         /* Generic Desktop, Keyboard, Application */
    0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, /*   modifiers: 8 bits */
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x08, 0x81, 0x01,                         /*   reserved byte */
    0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, /*   LEDs: 5 bits out */
    0x91, 0x02,
    0x95, 0x01, 0x75, 0x03, 0x91, 0x01,                         /*   LED padding */
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x26, 0xFF, 0x00,       /*   six key slots */
    0x05, 0x07, 0x19, 0x00, 0x2A, 0xFF, 0x00, 0x81, 0x00,
    0xC0,
};

const USB_Descriptor_HIDReport_Datatype_t PROGMEM PointerReport[] = {
    /* Report 1: absolute pointer. buttons, X, Y (0..32767), wheel, pan */
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, REPORT_ID_MOUSE_ABS, 0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x03, 0x81, 0x01,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x00, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
    0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
    0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
    0xC0, 0xC0,
    /* Report 2: relative mouse. buttons, dx, dy, wheel, pan */
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, REPORT_ID_MOUSE_REL, 0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x05, 0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x03, 0x81, 0x01,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x03, 0x81, 0x06,
    0x05, 0x0C, 0x0A, 0x38, 0x02, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
    0xC0, 0xC0,
    /* Report 3: one consumer-page usage, 0 when released */
    0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x85, REPORT_ID_CONSUMER,
    0x15, 0x00, 0x26, 0xFF, 0x03, 0x19, 0x00, 0x2A, 0xFF, 0x03, 0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
    0xC0,
};

const USB_Descriptor_HIDReport_Datatype_t PROGMEM VendorReport[] = {
    0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01,                   /* vendor page 0xFF00, usage 1 */
    0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08,
    0x95, VENDOR_EPSIZE, 0x09, 0x02, 0x81, 0x02,                /*   64 bytes in: length, then data */
    0x95, VENDOR_EPSIZE, 0x09, 0x03, 0x91, 0x02,                /*   64 bytes out: length, then data */
    0xC0,
};

const USB_Descriptor_Device_t PROGMEM DeviceDescriptor = {
    .Header = { .Size = sizeof(USB_Descriptor_Device_t), .Type = DTYPE_Device },
    .USBSpecification = VERSION_BCD(1, 1, 0),
    .Class = USB_CSCP_NoDeviceClass, .SubClass = USB_CSCP_NoDeviceSubclass, .Protocol = USB_CSCP_NoDeviceProtocol,
    .Endpoint0Size = FIXED_CONTROL_ENDPOINT_SIZE,
    .VendorID = MATRIX_VID, .ProductID = MATRIX_PID, .ReleaseNumber = VERSION_BCD(0, 1, 0),
    .ManufacturerStrIndex = STRING_ID_Manufacturer, .ProductStrIndex = STRING_ID_Product, .SerialNumStrIndex = NO_DESCRIPTOR,
    .NumberOfConfigurations = FIXED_NUM_CONFIGURATIONS,
};

#define HID_INTERFACE(number, endpoints, subclass, protocol) { \
    .Header = { .Size = sizeof(USB_Descriptor_Interface_t), .Type = DTYPE_Interface }, \
    .InterfaceNumber = (number), .AlternateSetting = 0, .TotalEndpoints = (endpoints), \
    .Class = HID_CSCP_HIDClass, .SubClass = (subclass), .Protocol = (protocol), .InterfaceStrIndex = NO_DESCRIPTOR }
#define HID_CLASS(report) { \
    .Header = { .Size = sizeof(USB_HID_Descriptor_HID_t), .Type = HID_DTYPE_HID }, \
    .HIDSpec = VERSION_BCD(1, 1, 1), .CountryCode = 0, .TotalReportDescriptors = 1, \
    .HIDReportType = HID_DTYPE_Report, .HIDReportLength = sizeof(report) }
#define INTERRUPT_ENDPOINT(address, size) { \
    .Header = { .Size = sizeof(USB_Descriptor_Endpoint_t), .Type = DTYPE_Endpoint }, \
    .EndpointAddress = (address), .Attributes = (EP_TYPE_INTERRUPT | ENDPOINT_ATTR_NO_SYNC | ENDPOINT_USAGE_DATA), \
    .EndpointSize = (size), .PollingIntervalMS = 1 }

const USB_Descriptor_Configuration_t PROGMEM ConfigurationDescriptor = {
    .Config = {
        .Header = { .Size = sizeof(USB_Descriptor_Configuration_Header_t), .Type = DTYPE_Configuration },
        .TotalConfigurationSize = sizeof(USB_Descriptor_Configuration_t),
        .TotalInterfaces = 3, .ConfigurationNumber = 1, .ConfigurationStrIndex = NO_DESCRIPTOR,
        .ConfigAttributes = (USB_CONFIG_ATTR_RESERVED | USB_CONFIG_ATTR_REMOTEWAKEUP),
        .MaxPowerConsumption = USB_CONFIG_POWER_MA(100),
    },
    .Keyboard_Interface = HID_INTERFACE(INTERFACE_ID_Keyboard, 1, HID_CSCP_BootSubclass, HID_CSCP_KeyboardBootProtocol),
    .Keyboard_HID = HID_CLASS(KeyboardReport),
    .Keyboard_IN = INTERRUPT_ENDPOINT(KEYBOARD_IN_EPADDR, KEYBOARD_EPSIZE),
    .Pointer_Interface = HID_INTERFACE(INTERFACE_ID_Pointer, 1, HID_CSCP_NonBootSubclass, HID_CSCP_NonBootProtocol),
    .Pointer_HID = HID_CLASS(PointerReport),
    .Pointer_IN = INTERRUPT_ENDPOINT(POINTER_IN_EPADDR, POINTER_EPSIZE),
    .Vendor_Interface = HID_INTERFACE(INTERFACE_ID_Vendor, 2, HID_CSCP_NonBootSubclass, HID_CSCP_NonBootProtocol),
    .Vendor_HID = HID_CLASS(VendorReport),
    .Vendor_IN = INTERRUPT_ENDPOINT(VENDOR_IN_EPADDR, VENDOR_EPSIZE),
    .Vendor_OUT = INTERRUPT_ENDPOINT(VENDOR_OUT_EPADDR, VENDOR_EPSIZE),
};

const USB_Descriptor_String_t PROGMEM LanguageString = USB_STRING_DESCRIPTOR_ARRAY(LANGUAGE_ID_ENG);
const USB_Descriptor_String_t PROGMEM ManufacturerString = USB_STRING_DESCRIPTOR(L"Matrix");
const USB_Descriptor_String_t PROGMEM ProductString = USB_STRING_DESCRIPTOR(L"Matrix HID Bridge");

uint16_t CALLBACK_USB_GetDescriptor(const uint16_t wValue, const uint16_t wIndex, const void **const DescriptorAddress) {
    const uint8_t type = (wValue >> 8), number = (wValue & 0xFF);
    const void *address = NULL;
    uint16_t size = NO_DESCRIPTOR;
    switch (type) {
    case DTYPE_Device: address = &DeviceDescriptor; size = sizeof(USB_Descriptor_Device_t); break;
    case DTYPE_Configuration: address = &ConfigurationDescriptor; size = sizeof(USB_Descriptor_Configuration_t); break;
    case DTYPE_String:
        switch (number) {
        case STRING_ID_Language: address = &LanguageString; size = pgm_read_byte(&LanguageString.Header.Size); break;
        case STRING_ID_Manufacturer: address = &ManufacturerString; size = pgm_read_byte(&ManufacturerString.Header.Size); break;
        case STRING_ID_Product: address = &ProductString; size = pgm_read_byte(&ProductString.Header.Size); break;
        }
        break;
    case HID_DTYPE_HID:
        switch (wIndex) {
        case INTERFACE_ID_Keyboard: address = &ConfigurationDescriptor.Keyboard_HID; break;
        case INTERFACE_ID_Pointer: address = &ConfigurationDescriptor.Pointer_HID; break;
        case INTERFACE_ID_Vendor: address = &ConfigurationDescriptor.Vendor_HID; break;
        }
        if (address) size = sizeof(USB_HID_Descriptor_HID_t);
        break;
    case HID_DTYPE_Report:
        switch (wIndex) {
        case INTERFACE_ID_Keyboard: address = &KeyboardReport; size = sizeof(KeyboardReport); break;
        case INTERFACE_ID_Pointer: address = &PointerReport; size = sizeof(PointerReport); break;
        case INTERFACE_ID_Vendor: address = &VendorReport; size = sizeof(VendorReport); break;
        }
        break;
    }
    *DescriptorAddress = address;
    return size;
}
