// KeyboardEvent.code (physical key position) to USB HID keyboard-page usage.
const map = {
  Escape: 0x29, Backquote: 0x35, Minus: 0x2d, Equal: 0x2e, Backspace: 0x2a, Tab: 0x2b, BracketLeft: 0x2f, BracketRight: 0x30,
  Backslash: 0x31, CapsLock: 0x39, Semicolon: 0x33, Quote: 0x34, Enter: 0x28, Comma: 0x36, Period: 0x37, Slash: 0x38, Space: 0x2c,
  IntlBackslash: 0x64, IntlRo: 0x87, IntlYen: 0x89, ContextMenu: 0x65,
  ControlLeft: 0xe0, ShiftLeft: 0xe1, AltLeft: 0xe2, MetaLeft: 0xe3, ControlRight: 0xe4, ShiftRight: 0xe5, AltRight: 0xe6, MetaRight: 0xe7,
  PrintScreen: 0x46, ScrollLock: 0x47, Pause: 0x48, Insert: 0x49, Home: 0x4a, PageUp: 0x4b, Delete: 0x4c, End: 0x4d, PageDown: 0x4e,
  ArrowRight: 0x4f, ArrowLeft: 0x50, ArrowDown: 0x51, ArrowUp: 0x52,
  NumLock: 0x53, NumpadDivide: 0x54, NumpadMultiply: 0x55, NumpadSubtract: 0x56, NumpadAdd: 0x57, NumpadEnter: 0x58,
  Numpad1: 0x59, Numpad2: 0x5a, Numpad3: 0x5b, Numpad4: 0x5c, Numpad5: 0x5d, Numpad6: 0x5e, Numpad7: 0x5f, Numpad8: 0x60, Numpad9: 0x61,
  Numpad0: 0x62, NumpadDecimal: 0x63, NumpadEqual: 0x67,
};
for (let i = 0; i < 26; i++) map['Key' + String.fromCharCode(65 + i)] = 0x04 + i;
for (let i = 1; i <= 9; i++) map['Digit' + i] = 0x1d + i;
map.Digit0 = 0x27;
for (let i = 1; i <= 12; i++) map['F' + i] = 0x39 + i;
for (let i = 13; i <= 24; i++) map['F' + i] = 0x68 + (i - 13);

export const codeToUsage = (code) => map[code] ?? 0;
export const Usage = { ctrl: 0xe0, shift: 0xe1, alt: 0xe2, gui: 0xe3, tab: 0x2b, del: 0x4c, esc: 0x29, space: 0x2c, printScreen: 0x46, f4: 0x3d };
