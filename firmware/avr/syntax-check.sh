#!/bin/zsh
# Parse the AVR firmware with the host compiler against the real LUFA and avr-libc headers.
# This is not a build: it catches wrong identifiers, types and missing includes when no AVR
# compiler is installed. Expects LUFA and avr-libc sources unpacked in ../third_party.
cd "$(dirname "$0")/.."
tp=third_party
[[ -d $tp/lufa/LUFA && -d $tp/avr-libc/include ]] || { echo "unpack LUFA and avr-libc into firmware/third_party first"; exit 2; }
gen=$tp/generated; mkdir -p $gen/avr
# Headers avr-libc generates at configure time.
[[ -f $gen/avr/version.h ]] || print '#ifndef _AVR_VERSION_H_\n#define _AVR_VERSION_H_\n#define __AVR_LIBC_VERSION__ 20201UL\n#endif' > $gen/avr/version.h
mkdir -p $gen/util
[[ -f $gen/util/delay.h ]] || sed -e 's/@HAS_DELAY_CYCLES@/0/' $tp/avr-libc/include/util/delay.h.in > $gen/util/delay.h
# These two use AVR inline assembly, which the host compiler cannot parse; declare what is needed instead.
print '#ifndef _AVR_POWER_H_\n#define _AVR_POWER_H_\ntypedef enum { clock_div_1 = 0 } clock_div_t;\nstatic inline void clock_prescale_set(clock_div_t x) { (void)x; }\n#endif' > $gen/avr/power.h
print '#ifndef _AVR_WDT_H_\n#define _AVR_WDT_H_\n#define WDTO_500MS 5\n#define WDTO_250MS 4\n#define WDTO_2S 7\nstatic inline void wdt_enable(unsigned char v) { (void)v; }\nstatic inline void wdt_disable(void) { }\nstatic inline void wdt_reset(void) { }\n#endif' > $gen/avr/wdt.h
for f in main.c Descriptors.c; do
  cc -fsyntax-only -std=gnu99 -nostdinc -isystem "$(cc -print-resource-dir)/include" -isystem $gen -isystem $tp/avr-libc/include \
     -D__AVR__ -D__AVR_ATmega32U4__ -D__AVR_ARCH__=5 -DF_CPU=16000000UL -DF_USB=16000000UL -DARCH=ARCH_AVR8 -DBOARD=BOARD_NONE \
     -DUSE_LUFA_CONFIG_HEADER -Iavr/Config -Icore -Iavr -I$tp/lufa \
     -Wall -Wno-unknown-attributes -Wno-ignored-attributes -Wno-unknown-pragmas -Wno-int-to-pointer-cast -Wno-pointer-to-int-cast \
     -Wno-incompatible-library-redeclaration -Wno-builtin-requires-header -Wno-unused-function -Wno-main-return-type -ferror-limit=40 \
     avr/$f 2>&1
done
