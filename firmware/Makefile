# Native build of the firmware core and its tests. The AVR build lives in firmware/avr.
CC ?= cc
CFLAGS ?= -std=c99 -Wall -Wextra -Wpedantic -Wconversion -Werror -O1 -g -fsanitize=address,undefined
BUILD ?= build

test: $(BUILD)/test_core
	$(BUILD)/test_core vectors/uart.txt

$(BUILD)/test_core: core/mx_proto.c core/mx_proto.h core/test_core.c
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) -Icore core/mx_proto.c core/test_core.c -o $@

clean:
	rm -rf $(BUILD)

.PHONY: test clean
