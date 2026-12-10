#!/usr/bin/env python3
"""Host-side stimulus and gates for the bootloader under test.

Run from anywhere, with the board on the ST-LINK (SWD) and on USB:

  python tools/bootgate.py flash [ELF]      write a bootloader to internal flash
  python tools/bootgate.py reset            reset the board (NRST)
  python tools/bootgate.py download sram    send the payload through DFU
  python tools/bootgate.py log              read dfu_log over SWD and decode it
  python tools/bootgate.py alive sram       is the payload running, and from where
  python tools/bootgate.py run sram         all of the above as one gate
  python tools/bootgate.py decode FILE      decode a dfu_log dump taken earlier

'sram' may be 'qspi' throughout.  ELF defaults to the bootloader most recently
built (build/last-boot-elf); the symbol file beside it says where dfu_log is.

What 'run' does, and why in this order:
  1. reset, so the bootloader is in its grace period and dfu_log is empty
  2. download WITHOUT ':leave', so the bootloader stays put afterwards and its
     log can be read; it is in the bootloader's RAM, and nothing promises it
     survives the jump to the application
  3. read and decode dfu_log; any WriteBusy / EraseBusy event is a failure,
     as is a download that dfu-util itself reports as failed
  4. reset again, wait out the grace period, and check that the payload is
     running from the place it was built for

Host tools, none of them part of this repository:
  openocd    local/bin/openocd/<version>/      (as debug.sh)
  dfu-util   on PATH, or local/bin/dfu-util/, or named by DFU_UTIL

HAZARD: 'flash' REPLACES THE BOOTLOADER ON THE BOARD.  The stock ones are in
libs/DaisyBootloader/dist/.  Do not hold the BOOT button across a reset; that
enters the ST ROM bootloader instead.
"""
import argparse
import glob
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

QSPI_APP_ADDRESS = 0x90040000       # where the bootloader keeps the application
USB_ID = ",0483:df11"               # the Daisy bootloader in DFU mode
DOWNLOAD_TIMEOUT_S = 120            # dfu-util -w would otherwise wait for ever

# DfuLogger is a daisy::FIFO<Event, 512>: buffer pointer, size, in, out, and
# then the storage, which is one element longer than the capacity.
FIFO_HEADER = struct.Struct("<4I")
EVENT = struct.Struct("<5I")        # type, timestamp, start_addr, length, duration
EVENT_TYPES = ["Status", "Read", "Write", "Erase", "WriteBusy", "EraseBusy", "Unknown"]
BUSY_TYPES = ("WriteBusy", "EraseBusy")

SIGNATURES = {"sram": 0x5352414D, "qspi": 0x51535049}   # as src/payload/main.cpp


class GateError(Exception):
    pass


# ---------------------------------------------------------------- locating

def last_boot_elf():
    path = os.path.join(REPO, "build", "last-boot-elf")
    if not os.path.isfile(path):
        raise GateError("no bootloader has been built; run ./build.sh first")
    with open(path, encoding="utf-8") as f:
        return os.path.join(REPO, f.read().strip())


def symbol(elf, name):
    """(address, size) of a symbol, from the .sym file the Makefile writes."""
    sym = os.path.splitext(elf)[0] + ".sym"
    if not os.path.isfile(sym):
        raise GateError(f"{sym} not found; rebuild with ./build.sh")
    with open(sym, encoding="utf-8") as f:
        for line in f:
            parts = line.split()
            # address size type name; symbols without a size have three fields
            if len(parts) == 4 and parts[3] == name:
                return int(parts[0], 16), int(parts[1], 16)
    raise GateError(f"symbol {name} not in {sym}")


def payload_base(kind):
    return os.path.join(REPO, "build", f"payload-{kind}", f"payload-{kind}")


def find_openocd():
    homes = sorted(glob.glob(os.path.join(REPO, "local", "bin", "openocd", "*", "")))
    if not homes:
        raise GateError("no openocd install found under local/bin/openocd/")
    home = homes[0]
    exe = os.path.join(home, "bin", "openocd.exe" if os.name == "nt" else "openocd")
    return os.path.abspath(exe), os.path.abspath(os.path.join(home, "openocd", "scripts"))


def find_dfu_util():
    named = os.environ.get("DFU_UTIL")
    if named:
        return os.path.abspath(named)
    found = shutil.which("dfu-util")
    if found:
        return os.path.abspath(found)
    # the binary distribution has one directory per platform; prefer win64
    exe = "dfu-util.exe" if os.name == "nt" else "dfu-util"
    pattern = os.path.join(REPO, "local", "bin", "dfu-util", "**", exe)
    local = [p for p in glob.glob(pattern, recursive=True) if os.path.isfile(p)]
    if local:
        local.sort(key=lambda p: ("win64" not in p.replace("\\", "/").split("/"), p))
        return os.path.abspath(local[0])
    raise GateError("dfu-util not found: put it on PATH, under local/bin/dfu-util/, "
                    "or name it with DFU_UTIL")


# ----------------------------------------------------------------- openocd

def tcl_path(path):
    return "{" + os.path.abspath(path).replace("\\", "/") + "}"


def openocd(*commands, quiet=True):
    """One openocd session: connect, run the commands, disconnect."""
    exe, scripts = find_openocd()
    args = [exe, "-s", scripts, "-f", os.path.join(REPO, "debug", "openocd.cfg")]
    for c in commands:
        args += ["-c", c]
    done = subprocess.run(args, cwd=REPO, capture_output=True, text=True)
    output = done.stdout + done.stderr
    if done.returncode != 0:
        raise GateError(f"openocd failed ({done.returncode}):\n{output}")
    if not quiet:
        print(output, end="")
    return output


def read_memory(address, length):
    """Read target RAM without halting the core."""
    fd, path = tempfile.mkstemp(suffix=".bin")
    os.close(fd)
    try:
        openocd("init", f"dump_image {tcl_path(path)} 0x{address:08x} {length}", "shutdown")
        with open(path, "rb") as f:
            data = f.read()
    finally:
        os.remove(path)
    if len(data) != length:
        raise GateError(f"read {len(data)} bytes at 0x{address:08x}, wanted {length}")
    return data


def read_u32(address):
    return struct.unpack("<I", read_memory(address, 4))[0]


# ---------------------------------------------------------------- dfu_log

def decode_log(data, address):
    """dfu_log bytes -> list of (type name, timestamp, addr, length, duration)."""
    buffer_ptr, size, head, tail = FIFO_HEADER.unpack_from(data, 0)
    capacity = (len(data) - FIFO_HEADER.size) // EVENT.size
    # A log the bootloader did not write (never initialised, or overwritten by
    # the application after the jump) will not have a sane header.
    if buffer_ptr != address + FIFO_HEADER.size or size != capacity \
            or head >= size or tail >= size:
        raise GateError(
            "dfu_log header is not valid (buffer 0x%08x, size %u, in %u, out %u); "
            "is the bootloader running, and is this its own symbol file?"
            % (buffer_ptr, size, head, tail))
    events = []
    i = tail
    while i != head:
        kind, stamp, addr, length, duration = EVENT.unpack_from(
            data, FIFO_HEADER.size + i * EVENT.size)
        name = EVENT_TYPES[kind] if kind < len(EVENT_TYPES) else f"?{kind}"
        events.append((name, stamp, addr, length, duration))
        i = (i + 1) % size
    return events, size - 1


def report_log(events, capacity, verbose):
    """Print the log; return True if it holds no busy rejection."""
    if verbose:
        print(f"{'#':>4} {'type':<10} {'t ms':>8} {'address':>10} {'length':>7} {'took ms':>8}")
        for n, (name, stamp, addr, length, duration) in enumerate(events):
            print(f"{n:>4} {name:<10} {stamp:>8} 0x{addr:08x} {length:>7} {duration:>8}")

    counts = {}
    for name, *_ in events:
        counts[name] = counts.get(name, 0) + 1
    print(f"dfu_log: {len(events)} of {capacity} events: "
          + ", ".join(f"{n} {k}" for k, n in counts.items()))
    if len(events) >= capacity:
        print("dfu_log: FULL -- later events were dropped, so absence proves nothing")

    # An operation is queued at its timestamp and done 'took' later.  The slack
    # is what was left before the host's next operation arrived; the bootloader
    # rejects that next one if the slack would have been negative.
    operations = sorted((e for e in events if e[0] in ("Write", "Erase")), key=lambda e: e[1])
    for kind in ("Erase", "Write"):
        took = [e[4] for e in operations if e[0] == kind]
        slack = [nxt[1] - (op[1] + op[4])
                 for op, nxt in zip(operations, operations[1:]) if op[0] == kind]
        if took:
            line = f"  {kind:<5} x{len(took)}: took min {min(took)} / max {max(took)} ms"
            if slack:
                line += f"; slack before the next request min {min(slack)} ms"
            print(line)

    busy = [e for e in events if e[0] in BUSY_TYPES]
    for name, stamp, addr, length, _ in busy:
        print(f"  {name} at t={stamp} ms, address 0x{addr:08x}, length {length}")
    return not busy


def fetch_log(elf):
    address, size = symbol(elf, "dfu_log")
    return decode_log(read_memory(address, size), address)


# ---------------------------------------------------------------- commands

def cmd_flash(args):
    elf = os.path.abspath(args.elf) if args.elf else last_boot_elf()
    print(f"flashing {os.path.relpath(elf, REPO)}")
    openocd(f"program {tcl_path(elf)} verify reset exit", quiet=False)
    return True


def cmd_reset(args):
    openocd("init", "reset run", "shutdown")
    return True


def download(kind, leave):
    binary = payload_base(kind) + ".bin"
    if not os.path.isfile(binary):
        raise GateError(f"{binary} not found; run ./build.sh payload")
    where = f"0x{QSPI_APP_ADDRESS:08x}" + (":leave" if leave else "")
    # -w: wait for the device, which is still enumerating just after a reset
    args = [find_dfu_util(), "-w", "-a", "0", "-d", USB_ID, "-s", where, "-D", binary]
    started = time.monotonic()
    try:
        done = subprocess.run(args, cwd=REPO, capture_output=True, text=True,
                              timeout=DOWNLOAD_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        # -w waits for ever.  If dfu-util misses the bootloader's window after
        # the reset, the bootloader boots whatever application is already in
        # flash and the device never appears.
        raise GateError(f"dfu-util gave up after {DOWNLOAD_TIMEOUT_S} s; most "
                        "likely it missed the bootloader's window after the "
                        "reset and the board booted the application already "
                        "in flash")
    took = time.monotonic() - started
    output = (done.stdout + done.stderr).replace("\r", "\n")
    ok = done.returncode == 0
    if not ok:
        # Its last words say why.  Leave out the progress bars, the complaint
        # about the DFU suffix, and the "Cannot open" it prints while waiting
        # (-w) for a device that is still enumerating.
        noise = ("Download\t", "Erase   \t", "Warning: Invalid DFU suffix",
                 "A valid DFU suffix", "Cannot open DFU device")
        said = [line for line in output.splitlines()
                if line.strip() and not line.startswith(noise)]
        print("\n".join("  dfu-util: " + line for line in said[-3:]))
    size = os.path.getsize(binary)
    print(f"download {kind} ({size} bytes): {'ok' if ok else 'FAILED'} in {took:.1f} s")
    return ok


def cmd_download(args):
    return download(args.kind, args.leave)


def cmd_log(args):
    elf = os.path.abspath(args.elf) if args.elf else last_boot_elf()
    events, capacity = fetch_log(elf)
    return report_log(events, capacity, verbose=not args.brief)


def cmd_decode(args):
    with open(args.file, "rb") as f:
        data = f.read()
    events, capacity = decode_log(data, args.address)
    return report_log(events, capacity, verbose=not args.brief)


def alive(kind):
    elf = payload_base(kind) + ".elf"
    signature_at, _ = symbol(elf, "g_nPayloadSignature")
    beats_at, _ = symbol(elf, "g_nPayloadBeats")
    signature = read_u32(signature_at)
    before = read_u32(beats_at)
    time.sleep(2.5)                 # a beat is about a second
    after = read_u32(beats_at)
    ok = signature == SIGNATURES[kind] and after > before
    print(f"payload {kind}: signature 0x{signature:08x} "
          f"(want 0x{SIGNATURES[kind]:08x}), beats {before} -> {after}: "
          f"{'alive' if ok else 'NOT RUNNING'}")
    return ok


def cmd_alive(args):
    return alive(args.kind)


def cmd_run(args):
    elf = os.path.abspath(args.elf) if args.elf else last_boot_elf()
    print(f"bootloader: {os.path.relpath(elf, REPO)}")
    passed = 0
    for n in range(1, args.count + 1):
        print(f"--- pass {n} of {args.count}")
        openocd("init", "reset run", "shutdown")
        ok = download(args.kind, leave=False)
        events, capacity = fetch_log(elf)
        ok = report_log(events, capacity, verbose=args.verbose) and ok
        openocd("init", "reset run", "shutdown")
        time.sleep(args.grace)
        ok = alive(args.kind) and ok
        print(f"--- pass {n}: {'PASS' if ok else 'FAIL'}")
        passed += ok
    print(f"{passed} of {args.count} passed")
    return passed == args.count


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("flash", help="write a bootloader to internal flash")
    p.add_argument("elf", nargs="?")
    p.set_defaults(run=cmd_flash)

    p = sub.add_parser("reset", help="reset the board")
    p.set_defaults(run=cmd_reset)

    p = sub.add_parser("download", help="send the payload through DFU")
    p.add_argument("kind", choices=sorted(SIGNATURES))
    p.add_argument("--leave", action="store_true",
                   help="ask the bootloader to start the payload afterwards")
    p.set_defaults(run=cmd_download)

    p = sub.add_parser("log", help="read and decode dfu_log")
    p.add_argument("--elf", help="bootloader elf on the board (default: last built)")
    p.add_argument("--brief", action="store_true", help="summary only")
    p.set_defaults(run=cmd_log)

    p = sub.add_parser("decode", help="decode a dfu_log dump from a file")
    p.add_argument("file")
    p.add_argument("address", type=lambda s: int(s, 0), help="address it was read from")
    p.add_argument("--brief", action="store_true", help="summary only")
    p.set_defaults(run=cmd_decode)

    p = sub.add_parser("alive", help="check the payload is running")
    p.add_argument("kind", choices=sorted(SIGNATURES))
    p.set_defaults(run=cmd_alive)

    p = sub.add_parser("run", help="the whole gate: reset, download, log, boot")
    p.add_argument("kind", choices=sorted(SIGNATURES))
    p.add_argument("-n", "--count", type=int, default=1, help="number of passes")
    p.add_argument("--elf", help="bootloader elf on the board (default: last built)")
    p.add_argument("--grace", type=float, default=4.0,
                   help="seconds to wait after reset for the payload to start")
    p.add_argument("-v", "--verbose", action="store_true", help="list every log event")
    p.set_defaults(run=cmd_run)

    args = parser.parse_args()
    try:
        ok = args.run(args)
    except GateError as e:
        print(f"bootgate: {e}", file=sys.stderr)
        return 2
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
