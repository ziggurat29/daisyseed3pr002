# The test payload: an application for the bootloader to load and jump to.
# Not built from here; the top-level Makefile's `payload` target drives this
# twice (BOOT_SRAM and BOOT_QSPI) and says where libDaisy and the output are.

TARGET ?= payload

CPP_SOURCES = main.cpp

LIBDAISY_DIR     ?= ../../libs/DaisyBootloader/libDaisy
SYSTEM_FILES_DIR  = $(LIBDAISY_DIR)/core

APP_TYPE ?= BOOT_SRAM

include $(SYSTEM_FILES_DIR)/Makefile
