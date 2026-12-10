# daisyseed3pr002

This is a scaffolding for creating and testing a few PR's for
[DaisyBootloader](https://github.com/daisyaudio/DaisyBootloader), the
bootloader of the Daisy Seed 3.

The PRs themselves are branches of the fork at `libs/DaisyBootloader`, one
branch per PR plus an `integration` branch that carries them all. What lives
here is everything around them: the build, the stimulus and the test gates.


## Clone

This project uses DaisyBootloader as a submodule. That in turn has libDaisy as
a submodule, which has six of its own (ST HAL, CMSIS, CMSIS-DSP, CMSIS-Device,
ST USB device library, googletest). You need all of them:

```sh
git clone --recursive <this repo>
```

Already cloned without `--recursive`? Then `libs/DaisyBootloader` is empty, or
its `libDaisy` is, and the build fails with
`No rule to make target '.../stm32h7xx_hal.o'`. Fix with:

```sh
git submodule update --init --recursive
```

## Build

The `Makefile` here compiles nothing itself. It drives the upstream makefiles
-- the bootloader's and libDaisy's -- with all output redirected under `build/`,
so that the submodule's working tree is never written to and differently built
bootloaders can sit side by side for comparison.

Use the Docker image in `tools/docker`, which avoids installing a toolchain:

```sh
docker build -t ds3-arm tools/docker
./build.sh -j12                           # stock bootloader, as upstream builds it
./build.sh -j12 BOOT_OPT=-Os LIB_OPT=-Os  # the same at -Os throughout
./build.sh -j12 variants                  # all four release variants
./build.sh -j12 payload                   # the test application, SRAM and QSPI
```

Or, with `arm-none-eabi-gcc`, `make` and `patch` on your `PATH`, run `make`
with the same arguments. The head of the `Makefile` lists every target and
variable.

Each bootloader configuration gets a directory named for what went into it,
and each build ends by reporting its size against the 128K of internal flash:

```
build/boot-intdfu-2000ms_app-Os_lib-Os/out/dsy_bootloader_v6_4-intdfu-2000ms.{elf,bin,map}
intdfu-2000ms_app-Os_lib-Os: 98476 bytes, 32596 free of 131072
```

Verified with `arm-none-eabi-gcc` 14.2.1 (Debian `gcc-arm-none-eabi`).

### Test hooks

Some tests need the bootloader to misbehave on request -- a delay injected
ahead of a flash operation, say. Such hooks must never exist on a PR branch,
so they are kept here as patch files and overlaid at build time. The build
works on a staged copy of `bootloader/` and `shared/`, to which `PATCHES` are
applied in order; `BOOT_DEFS` then drives them:

```sh
./build.sh -j12 PATCHES=patches/dfu_delay.patch BOOT_DEFS=-DDFU_TEST_WRITE_DELAY_MS=40 NAME=delay-w40
```

`patches/dfu_delay.patch` delays each flash operation in the bootloader's main
loop by `DFU_TEST_ERASE_DELAY_MS` and/or `DFU_TEST_WRITE_DELAY_MS`. With
neither defined it does nothing.

To make a patch, edit in `libs/DaisyBootloader`, then from there
`git diff > ../../patches/<name>.patch` and revert the edit.

Because of the staging, the source paths in an elf's debug info are those of
the staged copy (`build/boot-<config>/stage/...`), not of the submodule.

## Test gates

`tools/bootgate.py` is the host side: it flashes a bootloader over SWD, sends
the payload through DFU as a user would, reads the bootloader's own event log
(`dfu_log`) back over SWD, and checks that the payload then boots.

```sh
./build.sh -j12 payload                 # once
./build.sh -j12                         # the bootloader to test
python tools/bootgate.py flash          # ...onto the board (replaces what is there)
python tools/bootgate.py run sram -n 5  # reset, download, read log, boot; five times
```

A pass fails if `dfu-util` reports a failed download, if the log holds a
`WriteBusy` or `EraseBusy` event (the bootloader turned a request away because
the previous flash operation had not finished), or if the payload is not then
found running from where it was built to run. Each pass also reports how long
the erases and writes took and how much slack was left before the host's next
request arrived. `python tools/bootgate.py --help` lists the individual steps.

It needs `dfu-util` on `PATH`, under `local/bin/dfu-util/`, or named by
`DFU_UTIL`, as well as the OpenOCD install described below.

`run` downloads without `:leave`, so that the bootloader stays up for its log
to be read. `python tools/bootgate.py download sram --leave` does what a user
would; `dfu-util` then ends with `Error during download get_status`, because
the bootloader resets before answering. That is so on upstream `main` as well,
and the payload has been written and boots.

### The DFU busy fix (`fix/dfu-busy-handshake`)

The bootloader promises the host a fixed wait of 3 ms per write and 200 ms per
erase, and turns the next request away if the flash operation has not finished
by then. On the test board an erase takes about 120 ms and a write 2-5 ms, so
a stock bootloader passes the gate. The delay patch makes the operations
overrun their promise on request, which gives a failure that is the same every
time:

```sh
# the submodule's checked-out branch is what gets built: main, or the fix
git -C libs/DaisyBootloader checkout main
./build.sh -j12 PATCHES=patches/dfu_delay.patch \
           BOOT_DEFS=-DDFU_TEST_WRITE_DELAY_MS=40 NAME=delay-w40
python tools/bootgate.py flash      # the bootloader just built
python tools/bootgate.py run sram -n 5
```

Two `-D` flags go in quotes:
`BOOT_DEFS="-DDFU_TEST_ERASE_DELAY_MS=100 -DDFU_TEST_WRITE_DELAY_MS=10"`.
Give builds of different branches different `NAME`s to keep them side by side.

Measured on a Daisy Seed 3, `intdfu-2000ms`, `dfu-util` 0.11 on Windows, with
the 68,592-byte payload (2 erases, 67 writes):

| Injected delay | `main` | `fix/dfu-busy-handshake` |
|---|---|---|
| none | pass, 2.8 s | pass, 2.8 s |
| erase +100 ms, write +10 ms | fail: `EraseBusy` | pass, 3.8 s |
| write +40 ms | fail: `WriteBusy` | pass, 5.3 s |
| erase +1500 ms, write +200 ms | not run | pass, 19.1 s |

### Building for size (`build/optimize-for-size`)

At `main` the bootloader's own files are built at `-O2` and linked against
whatever is in `libDaisy/build`, which libDaisy builds at `-O3`. The image is
then 126,784 bytes of 131,072. Most of it is the library, so the level the
bootloader's own files are built at hardly matters. Measured on `main`,
`intdfu-2000ms`, with `BOOT_OPT` and `LIB_OPT`:

| Bootloader files | libDaisy | Bytes | Free |
|---|---|---|---|
| `-O2` (stock) | `-O3` (stock) | 126,784 | 4,288 |
| `-O3` | `-O3` | 130,704 | 368 |
| `-Os` | `-O3` | 124,124 | 6,948 |
| `-O2` | `-Os` | 101,128 | 29,944 |
| `-O2` | `-O2` | 112,584 | 18,488 |
| `-Os` | `-Os` | 98,476 | 32,596 |

On the branch, `bootloader/Makefile` sets `-Os` and builds its own libDaisy at
that level into `bootloader/libdaisy/build`, leaving `libDaisy/build` to the
applications. The harness sees that and only tells the bootloader's makefile
where to put its library (`build/lib-own-<opt>`); such a configuration is named
`..._lib-own`, and `LIB_OPT` is refused, since `BOOT_OPT` then covers both.

```sh
git -C libs/DaisyBootloader checkout build/optimize-for-size
./build.sh -j12                      # 98,476 bytes; the same binary as -Os/-Os above
python tools/bootgate.py flash
python tools/bootgate.py run sram -n 5
python tools/bootgate.py run qspi -n 3
```

Results on the same board and host as above. Flash operations take the same
time at every level (erase 121-131 ms, write 3-8 ms), so `-Os` does not move
the margin that the busy fix is about, and the two changes are independent:

| Build | SRAM gate | QSPI gate |
|---|---|---|
| `main`, `-O2` / `-O3` (stock) | 5 of 5 | 3 of 3 |
| `main`, `-O3` / `-O3` | 5 of 5 | 3 of 3 |
| branch | 5 of 5 | 3 of 3 |
| branch, write +40 ms | 0 of 2: `WriteBusy`, as on `main` | not run |
| branch + busy fix | 3 of 3 | 3 of 3 |
| branch + busy fix, write +40 ms | 3 of 3 | 2 of 2 |

The `-O3` row is there because `bootloader/Makefile` used to warn that `-O3`
"causes the jump to fail and makes USB connectivity unreliable"; it does
neither on current code. "Branch + busy fix" is the branch with the fix
overlaid as a patch (`git diff main fix/dfu-busy-handshake`, given in
`PATCHES`).

Also checked on the branch build: download with `:leave` (2 of 2 boot, SRAM
and QSPI), and by hand, that RESET boots the application after the 2 s window
and that BOOT pressed within the window holds the bootloader in DFU. Not
tested: the `extdfu` and 10 ms variants on hardware, `System::ResetToBootloader`,
and loading from SD card or USB drive.

## Flash and debug

Both need host-side tools that are *not* part of this repository, because they
need the real ST-LINK USB device. Docker Desktop on Windows cannot pass USB
through to a container, so only `gdb` runs in the image; it reaches a host
`openocd` over TCP.

- **Flashing:** the bootloader lives in internal flash at 0x08000000, so either
  `./debug.sh --load` or STM32CubeProgrammer (`STM32_Programmer_CLI`) will do.
  The payload goes in the way a user's application would, through the
  bootloader itself with `dfu-util`.
- **Debugging:** an OpenOCD install placed at `local/bin/openocd/<version>/`
  (`local/` is machine-local and gitignored). Then:

```sh
./debug.sh                 # attach to the running target and halt. No reset,
                           # no flashing.
./debug.sh --load          # flash the most recently built bootloader, reset,
                           # break at main
./debug.sh -ex "bt"        # further arguments are passed through to gdb
```

`--load` replaces the bootloader on the board. The stock ones are in
`libs/DaisyBootloader/dist/`. If a test build is so broken that it will not
enumerate, hold BOOT through a reset to get the ST ROM bootloader, which can
always rewrite internal flash.

`debug/openocd.cfg` keeps the gdb port bound to `127.0.0.1`. That is sufficient
for the container to reach it: Docker Desktop's `host.docker.internal` gateway
proxies into the host's loopback, so the port is never exposed to the network.

## Layout

| Path | |
|---|---|
| `Makefile` | drives the upstream makefiles; all output under `build/` |
| `build.sh` | runs `make` in the `ds3-arm` Docker image |
| `debug.sh` | host OpenOCD + containerised gdb |
| `debug/openocd.cfg` | OpenOCD configuration for Seed 3 over ST-LINK SWD |
| `src/payload/` | test application for the bootloader to load |
| `patches/` | test hooks, overlaid at build time; never part of a PR |
| `tools/bootgate.py` | host-side stimulus and gates: flash, DFU download, log readback |
| `tools/docker/` | toolchain image definition |
| `libs/DaisyBootloader` | submodule: the fork the PR branches live in |
| `local/` | machine-local, gitignored: host tool binaries, datasheets, notes |
