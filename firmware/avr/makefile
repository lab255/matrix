# Matrix HID bridge firmware for ATmega32U4 boards (16 MHz: Arduino Leonardo/Micro, Pro Micro 5V, Teensy 2.0).
#
# Needs avr-gcc with avr-libc, and LUFA (https://github.com/abcminiuser/lufa) checked out at
# ../third_party/lufa or pointed to with LUFA_PATH.
#
#   make                                   build matrix_bridge.hex
#   make avrdude AVRDUDE_PORT=/dev/cu.usbmodemXXXX   flash a Leonardo/Micro/Pro Micro (press reset twice first)
#   make dfu                               flash a board with the Atmel DFU bootloader
#
# For an 8 MHz / 3.3 V Pro Micro: make F_CPU=8000000

MCU          = atmega32u4
ARCH         = AVR8
BOARD        = NONE
F_CPU        = 16000000
F_USB        = $(F_CPU)
OPTIMIZATION = s
TARGET       = matrix_bridge
LUFA_PATH   ?= ../third_party/lufa/LUFA
SRC          = main.c Descriptors.c ../core/mx_proto.c $(LUFA_SRC_USB)
CC_FLAGS     = -DUSE_LUFA_CONFIG_HEADER -IConfig/ -I../core -Wall -Wextra
LD_FLAGS     =
AVRDUDE_PROGRAMMER = avr109
AVRDUDE_FLAGS      = -b 57600 -D

all:

DMBS_LUFA_PATH ?= $(LUFA_PATH)/Build/LUFA
include $(DMBS_LUFA_PATH)/lufa-sources.mk
include $(DMBS_LUFA_PATH)/lufa-gcc.mk

DMBS_PATH ?= $(LUFA_PATH)/Build/DMBS/DMBS
include $(DMBS_PATH)/core.mk
include $(DMBS_PATH)/gcc.mk
include $(DMBS_PATH)/avrdude.mk
include $(DMBS_PATH)/dfu.mk
