#!/usr/bin/env bash
# Build this project in the ds3-arm Docker toolchain image.
# Image is defined at tools/docker/Dockerfile:  docker build -t ds3-arm tools/docker
#
# Run from Git Bash, from anywhere. Arguments are passed through to make; see
# the head of the Makefile for the targets and variables.
#   ./build.sh -j12                           # stock bootloader, intdfu-2000ms
#   ./build.sh -j12 BOOT_OPT=-Os LIB_OPT=-Os  # the same at -Os throughout
#   ./build.sh -j12 variants                  # all four release variants
#   ./build.sh -j12 payload                   # the test application
#   ./build.sh clean                          # remove build/
set -euo pipefail

cd "$(dirname "$0")"

IMAGE=ds3-arm
# Docker on Windows needs a native path for -v; pwd -W gives one (MSYS/Git Bash).
REPO_W="$(pwd -W)"

# libDaisy is a submodule of the DaisyBootloader submodule, and has six of its
# own (HAL driver, CMSIS, CMSIS-DSP, USB device lib, ...). Their absence shows
# up only as a confusing "No rule to make target .../stm32h7xx_hal.o".
if [ ! -f libs/DaisyBootloader/libDaisy/Drivers/STM32H7xx_HAL_Driver/Src/stm32h7xx_hal.c ]; then
    echo "build.sh: the nested submodules are not checked out." >&2
    echo "build.sh: run:  git submodule update --init --recursive" >&2
    exit 1
fi

MSYS_NO_PATHCONV=1 docker run --rm -v "$REPO_W":/w -w /w "$IMAGE" make "$@"
