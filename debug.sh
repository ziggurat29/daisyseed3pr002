#!/usr/bin/env bash
# Debug on real hardware: openocd on the host, gdb inside the ds3-arm container.
#
# Why the split? Docker Desktop on Windows cannot pass the ST-LINK's USB device
# into a container, so openocd -- which owns that USB -- runs on the host. gdb
# only speaks the GDB remote protocol over TCP, so it runs in the container,
# where the ELF's debug paths (relative to /w) resolve with no
# `set substitute-path`, because that is where it was compiled.
#
#   ./debug.sh                 attach to the running target and halt it.
#                              Does not flash and does not reset.
#   ./debug.sh --load          flash the bootloader elf into internal flash,
#                              reset, break at main.
#   ./debug.sh --peek          dump debug/fault status WITHOUT halting, for
#                              diagnosing a wedged board. See below.
#   ./debug.sh -ex "bt"        any further args are passed through to gdb.
#
# Which elf? The bootloader most recently built -- the Makefile records it in
# build/last-boot-elf -- unless ELF says otherwise:
#   ELF=build/boot-<config>/out/<name>.elf ./debug.sh --load
# Either way the choice is printed before anything is done with it, because
# --load REPLACES THE BOOTLOADER ON THE BOARD. To put the stock one back, load
# libs/DaisyBootloader/dist/*.bin with STM32CubeProgrammer; if a test build
# will not even enumerate, hold BOOT through a reset for the ST ROM bootloader,
# which can always rewrite internal flash.
#
# --peek exists because halting is destructive to the evidence. Entering debug
# state CLEARS DHCSR.S_LOCKUP, which is the one bit that separates a genuine
# lockup wedge from an ordinary infinite loop -- and gdb halts the core as part
# of attaching, so --peek deliberately does not involve gdb at all. It also
# means the PC cannot be read from the core (core registers require debug
# state), so the PC is sampled non-intrusively from DWT_PCSR instead.
#
# HAZARD -- PG3 is the BOOT0 RC network and doubles as the BOOT button input.
# Do not use --load with the BOOT button held: the reset it issues would enter
# the ST ROM bootloader rather than the bootloader just flashed.
set -euo pipefail

cd "$(dirname "$0")"

ELF="${ELF-}"
if [ -z "$ELF" ] && [ -f build/last-boot-elf ]; then
    ELF="$(tr -d '\r\n' < build/last-boot-elf)"
fi
IMAGE=ds3-arm
GDB_PORT=3333
LISTENING="127\.0\.0\.1:$GDB_PORT[[:space:]].*LISTENING"

DO_LOAD=0
DO_PEEK=0
case "${1-}" in
    --load) DO_LOAD=1; shift ;;
    --peek) DO_PEEK=1; shift ;;
esac

# openocd is a host-side, machine-local install under local/ (gitignored),
# because it needs the real USB device.
shopt -s nullglob
OCD_DIRS=(local/bin/openocd/*/)
shopt -u nullglob
if [ ${#OCD_DIRS[@]} -eq 0 ]; then
    echo "debug.sh: no openocd install found under local/bin/openocd/" >&2
    exit 1
fi
OCD_HOME="${OCD_DIRS[0]%/}"

if [ "$DO_PEEK" -eq 1 ]; then
    # The ST-LINK is exclusive, so a running server would block this, and
    # reusing that server would mean going through gdb, which halts.
    if netstat -ano | grep -qE "$LISTENING"; then
        echo "debug.sh: openocd is already running and holds the ST-LINK." >&2
        echo "debug.sh: stop it first -- --peek needs its own connection." >&2
        exit 1
    fi

    # No halt, no reset, no gdb anywhere in here. See the note at the top.
    #
    # CAVEAT, measured: openocd's own cortex_m poll detects lockup and HALTS the
    # core to recover it, logging "clearing lockup after double fault" (the
    # string is in the 0.12.0 binary). So on a genuinely locked-up board
    # S_LOCKUP may read back 0 here -- and that LOG LINE is then the positive
    # diagnosis, so do not filter openocd's output when capturing evidence.
    # For an independent read that has no such recovery logic, cross-check with:
    #   STM32_Programmer_CLI -c port=SWD mode=HOTPLUG -r32 0xE000EDF0 4
    # mode=HOTPLUG matters: the default mode=UR resets, destroying the wedge.
    #
    # Deliberately no "poll" command below, for the same reason.
    PEEK=(
        -c "init"
        -c "echo {}"
        -c "echo {--- target state (core left RUNNING) ---}"
        -c "targets"
        -c "echo {}"
        -c "echo {--- DHCSR / DCRSR / DCRDR / DEMCR @ 0xE000EDF0 ---}"
        -c "echo {    DHCSR: S_LOCKUP=bit19  S_SLEEP=bit18  S_HALT=bit17}"
        -c "mdw 0xE000EDF0 4"
        -c "echo {}"
        -c "echo {--- SHCSR CFSR HFSR DFSR MMFAR BFAR AFSR @ 0xE000ED24 ---}"
        -c "echo {    HFSR: FORCED=bit30 VECTTBL=bit1}"
        -c "echo {    CFSR: UFSR<<16 | BFSR<<8 | MMFSR}"
        -c "mdw 0xE000ED24 7"
        -c "echo {}"
        -c "echo {--- ICSR @ 0xE000ED04 (VECTACTIVE = low 9 bits) ---}"
        -c "mdw 0xE000ED04"
        -c "echo {}"
        -c "echo {--- DWT_PCSR x4: PC sampled while the core runs ---}"
        -c "echo {    varying = executing; identical = stuck in a loop;}"
        -c "echo {    0xFFFFFFFF = unavailable (core halted, or DWT disabled)}"
        -c "mdw 0xE000101C"
        -c "mdw 0xE000101C"
        -c "mdw 0xE000101C"
        -c "mdw 0xE000101C"
        -c "echo {}"
        -c "shutdown"
    )

    status=0
    MSYS_NO_PATHCONV=1 "$OCD_HOME/bin/openocd.exe" \
        -s "$OCD_HOME/openocd/scripts" -f debug/openocd.cfg "${PEEK[@]}" \
        || status=$?
    exit "$status"
fi

if [ -z "$ELF" ]; then
    echo "debug.sh: no bootloader has been built. Run ./build.sh first, or set ELF." >&2
    exit 1
fi
if [ ! -f "$ELF" ]; then
    echo "debug.sh: $ELF not found. Run ./build.sh first." >&2
    exit 1
fi
echo "debug.sh: using $ELF"

OCD_PID=
cleanup() {
    if [ -n "$OCD_PID" ]; then
        kill "$OCD_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

if netstat -ano | grep -qE "$LISTENING"; then
    echo "debug.sh: port $GDB_PORT is already served; attaching to that."
else
    echo "debug.sh: starting openocd from $OCD_HOME"
    MSYS_NO_PATHCONV=1 "$OCD_HOME/bin/openocd.exe" \
        -s "$OCD_HOME/openocd/scripts" -f debug/openocd.cfg &
    OCD_PID=$!

    for _ in $(seq 1 50); do
        if netstat -ano | grep -qE "$LISTENING"; then
            break
        fi
        if ! kill -0 "$OCD_PID" 2>/dev/null; then
            echo "debug.sh: openocd exited before it began listening." >&2
            exit 1
        fi
        sleep 0.2
    done

    if ! netstat -ano | grep -qE "$LISTENING"; then
        echo "debug.sh: timed out waiting for openocd on port $GDB_PORT." >&2
        exit 1
    fi
fi

# host.docker.internal, not localhost: openocd is on the host, outside this
# container. It stays bound to the host's 127.0.0.1 -- Docker Desktop's gateway
# proxies into host loopback, so the port is never exposed to the network.
GDB_ARGS=(-q "$ELF" -ex "target extended-remote host.docker.internal:$GDB_PORT")

if [ "$DO_LOAD" -eq 1 ]; then
    GDB_ARGS+=(
        -ex "monitor halt"
        -ex "load"
        -ex "compare-sections"
        -ex "monitor reset halt"
        -ex "tbreak main"
        -ex "continue"
    )
else
    GDB_ARGS+=(-ex "monitor halt")
fi

# gdb needs a TTY when driven interactively, but must not demand one in a pipe.
DOCKER_TTY=(-i)
if [ -t 0 ] && [ -t 1 ]; then
    DOCKER_TTY=(-it)
fi

status=0
MSYS_NO_PATHCONV=1 docker run --rm "${DOCKER_TTY[@]}" \
    -v "$(pwd -W)":/w -w /w "$IMAGE" \
    gdb-multiarch "${GDB_ARGS[@]}" "$@" || status=$?

exit "$status"
