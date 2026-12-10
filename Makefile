# daisyseed3pr002: build harness for PRs against DaisyBootloader.
#
# Build in Docker from Git Bash:   ./build.sh [target] [VAR=value ...]
# or inside the toolchain image:   make       [target] [VAR=value ...]
#
# This file compiles nothing itself. It drives the upstream makefiles
# (libs/DaisyBootloader/bootloader/Makefile and libDaisy's own) with every
# output redirected under build/, so the submodule working tree is never
# written to and several configurations can sit side by side:
#
#   build/lib-<opt>/libdaisy.a          libDaisy, one per optimisation level
#   build/boot-<config>/stage/          copy of bootloader/ + shared/, patched
#   build/boot-<config>/out/*.elf,bin   the bootloader
#   build/payload-{sram,qspi}/          test application the bootloader loads
#
# Targets:
#   boot       (default) one bootloader, as selected by the variables below
#   variants   all four release variants of that configuration
#   payload    the test application, for SRAM and for QSPI
#   lib        just libDaisy at LIB_OPT
#   size       .bin size against the 128K of internal flash
#   dump       readelf/size of the bootloader elf
#   clean      remove build/
#
# Variables:
#   VARIANT    intdfu-2000ms (default) | intdfu-10ms | extdfu-2000ms | extdfu-10ms
#              the same four that upstream's ci/build_release.sh produces
#   BOOT_OPT   optimisation for the bootloader's own files, e.g. -Os.
#              Empty = whatever bootloader/Makefile says (-O2 at 8b279a8)
#   LIB_OPT    optimisation for libDaisy.  Empty = libDaisy's own (-O3).
#              Not for a bootloader that builds its own libDaisy (the
#              build/optimize-for-size branch on): there BOOT_OPT covers both
#   PATCHES    patch files overlaid on the staged copy, in order.  This is how
#              test hooks (injected delays and such) get in without ever
#              existing on a PR branch.  Make one in the submodule with
#              `git diff > ../../patches/foo.patch`, then revert there.
#   BOOT_DEFS  extra -D flags for the bootloader build, e.g. to drive a hook
#   NAME       appended to the config directory name, to keep apart builds
#              that differ only in PATCHES / BOOT_DEFS
#
# Examples:
#   ./build.sh -j12                                  stock, as upstream builds it
#   ./build.sh -j12 BOOT_OPT=-Os LIB_OPT=-Os         the -Os PR
#   ./build.sh -j12 PATCHES=patches/dfu_delay.patch \
#              BOOT_DEFS=-DDFU_TEST_WRITE_DELAY_MS=40 NAME=delay-w40

VARIANT   ?= intdfu-2000ms
BOOT_OPT  ?=
LIB_OPT   ?=
PATCHES   ?=
BOOT_DEFS ?=
NAME      ?=

# Variables given on the command line would otherwise be handed on to every
# sub-make, where they override assignments in the upstream makefiles.  Each
# sub-make below is passed exactly what it should see, and no more.
MAKEOVERRIDES =

BOOTLOADER_DIR = $(CURDIR)/libs/DaisyBootloader
LIBDAISY_DIR   = $(BOOTLOADER_DIR)/libDaisy
BUILD          = $(CURDIR)/build

VARIANTS = intdfu-2000ms intdfu-10ms extdfu-2000ms extdfu-10ms

# as per upstream's ci/build_release.sh
VARIANT_DEFS_intdfu-2000ms = -DDSY_BOOT_TIMEOUT_MS=2000
VARIANT_DEFS_intdfu-10ms   = -DDSY_BOOT_TIMEOUT_MS=10
VARIANT_DEFS_extdfu-2000ms = -DDSY_BOOT_TIMEOUT_MS=2000 -DDSY_DFU_USE_EXT_USB
VARIANT_DEFS_extdfu-10ms   = -DDSY_BOOT_TIMEOUT_MS=10 -DDSY_DFU_USE_EXT_USB

ifeq ($(filter $(VARIANT),$(VARIANTS)),)
$(error Unknown VARIANT "$(VARIANT)"; expected one of: $(VARIANTS))
endif

# -Os -> Os; empty -> stock
opt_tag = $(if $(1),$(patsubst -%,%,$(1)),stock)

LIB_TAG   = $(call opt_tag,$(LIB_OPT))
LIB_OUT   = $(BUILD)/lib-$(LIB_TAG)
LIB_STOCK = $(BUILD)/lib-stock

# From the build/optimize-for-size branch on, bootloader/Makefile builds its
# own libDaisy, at the bootloader's OPT.  Then the library is upstream's
# business: it is only told where to put it, so that a restaged configuration
# does not have to compile it again.  That directory is named for the level it
# is built at, because libDaisy's makefile does not notice a change of flags.
BOOT_OWN_LIB = $(shell grep -c '^LIBDAISY_BUILD' $(BOOTLOADER_DIR)/bootloader/Makefile)

ifneq ($(BOOT_OWN_LIB),0)
ifneq ($(LIB_OPT),)
$(error This bootloader builds its own libDaisy at BOOT_OPT; LIB_OPT has no effect)
endif
BOOT_DEFAULT_OPT = $(shell sed -n 's/^OPT *= *//p' $(BOOTLOADER_DIR)/bootloader/Makefile)
LIB_TAG       = own
BOOT_LIB_ARGS = LIBDAISY_BUILD=$(BUILD)/lib-own-$(call opt_tag,$(or $(BOOT_OPT),$(BOOT_DEFAULT_OPT)))
BOOT_LIB_DEP  =
else
BOOT_LIB_ARGS = LIBDIR=-L$(LIB_OUT)
BOOT_LIB_DEP  = lib
endif

CONFIG   = $(VARIANT)_app-$(call opt_tag,$(BOOT_OPT))_lib-$(LIB_TAG)$(if $(NAME),_$(NAME))
BOOT_DIR = $(BUILD)/boot-$(CONFIG)
STAGE    = $(BOOT_DIR)/stage
BOOT_OUT = $(BOOT_DIR)/out

ALL_DEFS = $(VARIANT_DEFS_$(VARIANT)) $(BOOT_DEFS)

# Name and version are upstream's to change; read them back rather than
# repeat them here.
BOOT_TARGET = $(shell sed -n 's/^VERSION_MAJ=//p' $(BOOTLOADER_DIR)/bootloader/Makefile)_$(shell sed -n 's/^VERSION_MIN=//p' $(BOOTLOADER_DIR)/bootloader/Makefile)
BOOT_BASE   = $(BOOT_OUT)/dsy_bootloader_v$(BOOT_TARGET)-$(VARIANT)

FLASH_SIZE = 131072

# <base>.elf -> <base>.sym: address, size, type, name of every symbol.  The
# host tools find what they read over SWD (dfu_log and such) in here; the map
# file will not do, as it leaves out file-local symbols.  Demangled, so that a
# C++ static is found under the name it has in the source.
symbols = arm-none-eabi-nm -n -S -C $(1).elf > $(1).sym

.PHONY: boot
boot: $(STAGE)/.stamp $(BOOT_LIB_DEP)
	$(MAKE) -C $(STAGE)/bootloader \
	    LIBDAISY_DIR=$(LIBDAISY_DIR) $(BOOT_LIB_ARGS) BUILD_DIR=$(BOOT_OUT) \
	    $(if $(BOOT_OPT),OPT=$(BOOT_OPT)) \
	    TARGET_SUFFIX=-$(VARIANT) EXTRA_C_DEFS="$(ALL_DEFS)"
	@$(call symbols,$(BOOT_BASE))
	@echo "$(patsubst $(CURDIR)/%,%,$(BOOT_BASE)).elf" > $(BUILD)/last-boot-elf
	@$(MAKE) --no-print-directory size $(CONFIG_ARGS)

# what a recursive call needs in order to land on the same configuration
CONFIG_ARGS = VARIANT=$(VARIANT) BOOT_OPT=$(BOOT_OPT) LIB_OPT=$(LIB_OPT) NAME=$(NAME) \
              PATCHES="$(PATCHES)" BOOT_DEFS="$(BOOT_DEFS)"

.PHONY: variants
variants:
	set -e; for v in $(VARIANTS); do \
	    $(MAKE) boot $(CONFIG_ARGS) VARIANT=$$v; \
	done

# Everything that decides what a configuration contains.  Rewritten only when
# it differs, so that it can be a prerequisite of the staging below.
CONFIG_STRING = BOOT_OPT=$(BOOT_OPT) LIB_OPT=$(LIB_OPT) DEFS=$(ALL_DEFS) PATCHES=$(PATCHES)

$(BOOT_DIR)/.config: FORCE
	@mkdir -p $(@D)
	@echo '$(CONFIG_STRING)' | cmp -s - $@ || echo '$(CONFIG_STRING)' > $@

# Stage a copy of the bootloader's sources and overlay the patches.  Redone
# from scratch -- objects included -- whenever a source, a patch or a flag
# changes.  The bootloader's own code is a handful of files, so that costs
# seconds, and it means a stale object can never be linked.
STAGE_SOURCES = $(wildcard $(BOOTLOADER_DIR)/bootloader/* $(BOOTLOADER_DIR)/shared/*)

$(STAGE)/.stamp: $(BOOT_DIR)/.config $(STAGE_SOURCES) $(PATCHES)
	rm -rf $(STAGE) $(BOOT_OUT)
	mkdir -p $(STAGE)
	cp -R --preserve=timestamps $(BOOTLOADER_DIR)/bootloader $(BOOTLOADER_DIR)/shared $(STAGE)/
	rm -rf $(STAGE)/bootloader/build
	@set -e; for p in $(PATCHES); do \
	    echo "applying $$p"; \
	    patch -p1 -d $(STAGE) < $$p; \
	done
	touch $@

# libDaisy tracks its own dependencies, so always ask it; a no-op is quick.
.PHONY: lib
lib:
	$(MAKE) -C $(LIBDAISY_DIR) BUILD_DIR=$(LIB_OUT) $(if $(LIB_OPT),OPT=$(LIB_OPT))

.PHONY: lib-stock
lib-stock:
	$(MAKE) -C $(LIBDAISY_DIR) BUILD_DIR=$(LIB_STOCK)

# The payload is an ordinary libDaisy application; it is the thing loaded, not
# the thing under test, so it always links the stock library.
.PHONY: payload
payload: lib-stock
	$(MAKE) -C src/payload APP_TYPE=BOOT_SRAM TARGET=payload-sram \
	    LIBDAISY_DIR=$(LIBDAISY_DIR) LIBDIR=-L$(LIB_STOCK) BUILD_DIR=$(BUILD)/payload-sram
	$(MAKE) -C src/payload APP_TYPE=BOOT_QSPI TARGET=payload-qspi \
	    LIBDAISY_DIR=$(LIBDAISY_DIR) LIBDIR=-L$(LIB_STOCK) BUILD_DIR=$(BUILD)/payload-qspi
	@$(call symbols,$(BUILD)/payload-sram/payload-sram)
	@$(call symbols,$(BUILD)/payload-qspi/payload-qspi)

.PHONY: size
size:
	@n=$$(stat -c %s $(BOOT_BASE).bin); \
	 echo "$(CONFIG): $$n bytes, $$(( $(FLASH_SIZE) - n )) free of $(FLASH_SIZE)"

.PHONY: dump
dump:
	arm-none-eabi-readelf -h -S $(BOOT_BASE).elf
	arm-none-eabi-size -A $(BOOT_BASE).elf

.PHONY: clean
clean:
	rm -rf $(BUILD)

.PHONY: FORCE
FORCE:
