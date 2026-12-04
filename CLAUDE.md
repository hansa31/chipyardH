# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A fork of **Chipyard v1.13.0** that serves as the SoC integration layer for **AxSCOPE**, an approximate-computing evaluation platform. It does three things on top of upstream Chipyard:

1. Ports the Chipyard FPGA flow to the **Digilent Genesys2** board (Kintex-7 XC7K325T), which Chipyard does not officially support.
2. Uses a forked **Gemmini** with a pluggable multiplier framework, so approximate INT and FP multipliers (EvoApproxLib, Mitchell/MBM) can be dropped into the systolic array.
3. Adds shell/Tcl/expect automation to batch-build one bitstream per approximate multiplier, then program the FPGA, boot Linux and run DNN inference benchmarks with no one at the board.

The work spans three nested git repos, each on its own branch of the user's forks:

| Path | Remote | Branch |
|---|---|---|
| `.` (chipyard) | this repo | `genesys2-fpga` |
| `generators/gemmini` | `hansa31/gemminiH` | `newV` |
| `generators/gemmini/software/gemmini-rocc-tests` | `hansa31/gemmini-rocc-testsH` | `newGemS` |

A change to Gemmini or its benchmarks has to be committed inside that submodule before the parent's submodule pointer is bumped. Other submodules (boom, shuttle, firesim, riscv-tools, ...) are upstream and have no fork. Don't commit their working-tree changes. The one local edit to riscv-pk lives as a patch in `migration/patches/`.

**Moving to the FPGA server (FireSim + VCU118):** `migration/README.md` is the reference. It lists every branch and what it holds, all tool versions on the source machine, server bring-up steps, what is deliberately not in git, and the VCU118/FireSim specifics. Run `migration/capture-env.sh` and diff the output against `migration/source-machine-snapshot.txt` to spot version drift.

## Environment

```bash
source env.sh                                   # conda env + RISCV toolchain (required for everything)
source /tools/Xilinx/Vivado/2021.2/settings64.sh  # bitstream BUILDS (generate_bitstream.sh, batch_approx_*.sh)
source /tools/Xilinx/Vivado/2024.1/settings64.sh  # FPGA PROGRAMMING / batch inference (program_fpga.sh, batch_inference*.sh)
```

The scripts use two Vivado versions on purpose: build scripts source 2021.2 and programming/benchmark scripts source 2024.1. `fpga/README.md` lists only 2024.1, but the scripts are authoritative. Only 2021.2 was installed on the original workstation. FireSim's `xilinx_vcu118` platform needs **Vivado 2023.1**.

## Common commands

### Genesys2 bitstream

```bash
# 1. Build the zero-stage bootloader FIRST. PBUS_CLK is in Hz and must match WithFPGAFrequency(MHz).
make -C fpga/src/main/resources/genesys2/sdboot clean
make -C fpga/src/main/resources/genesys2/sdboot PBUS_CLK=35000000

# 2. Elaborate + synthesize + implement (30 min to 2+ h)
cd fpga && make clean && make CONFIG=GemminiRocketGENESYS2Config bitstream -j$(nproc)
# Output: fpga/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.<CONFIG>/obj/*.bit (+ *.dts one level up)
```

- `SUB_PROJECT` defaults to `genesys2` in `fpga/Makefile`. For VCU118 run `make SUB_PROJECT=vcu118 CONFIG=RocketVCU118Config bitstream`. Unlike Genesys2, the **VCU118 sdboot takes `PBUS_CLK` in MHz and is built automatically at elaboration**, so don't pre-build it. Do run `make -C fpga/src/main/resources/vcu118/sdboot clean` after a clock change. No Gemmini+VCU118 config exists yet.
- `fpga/scripts/generate_bitstream.sh` wraps steps 1–2 and copies the `.bit`/`.dts`/`.dtb` into `fpga/bitstream_copy/` and `fpga/dts_copy/`. Its `chipyard_root`, `CONFIG` and `PBUS_CLK` are hardcoded at the top of the script.
- `make debug-bitstream` runs implementation from an existing `post_synth.dcp` using `fpga/scripts/run_impl_bitstream.tcl`.
- `make synth-only` is currently broken. It sources `fpga-shells/xilinx/common/tcl/synth-report.tcl`, which doesn't exist. The script that exists is `synth-only.tcl`.

### Batch approximate-multiplier bitstreams (`fpga/scripts/batch_approx_*.sh`)

Each script sweeps a list of EvoApprox multipliers for one datatype combination (INT8, INT6/INT4 truncation, FP16, BF16, FP8-E4M3, FP12, MBM, ...). All of them accept the same flags:

```bash
./fpga/scripts/batch_approx_bitstream.sh --dry-run          # generate Verilog wrappers only, no Vivado (fast sanity check)
./fpga/scripts/batch_approx_bitstream.sh mul8s_1KVM         # build one multiplier
./fpga/scripts/batch_approx_bitstream.sh --force            # rebuild even if the .bit exists (default resumes/skips)
./fpga/scripts/run_all_approx_configs.sh [--dry-run]        # run 5 datatype scripts back to back, continue on failure
```

Each script writes to `fpga/approx_*_bitstreams/`: `.bit`/`.dts`/`.dtb`/`.dcp`, `reports/<mul>/`, `logs/`, and `build_timing.csv`. Per-datatype details are in `fpga/scripts/README_batch_approx.md`.

### Program the board and run benchmarks on it

```bash
bash fpga/scripts/program_fpga.sh          # program via Vivado
bash fpga/scripts/connect_serial.sh        # picocom /dev/ttyUSB0 @115200 (exit: Ctrl-A Ctrl-X)
bash fpga/scripts/batch_inference.sh       # for each .bit in BATCH_DIR (edit in script): program → boot → run benchmarks
```

Run the batch inference scripts as your normal user, **not** with `sudo`. Under root, Vivado breaks and the user isn't in the `dialout` group. Known timeout, timestamp-collision and double-programming problems with the inference flow are written up in `fpga/scripts/BATCH_INFERENCE_NOTES.md`.

### RTL simulation (Verilator)

```bash
cd sims/verilator
make CONFIG=GemminiRocketConfigHansa -j$(nproc)                       # builds simulator-chipyard.harness-<CONFIG>
make CONFIG=GemminiRocketConfigHansa run-binary BINARY=<path/to/test-baremetal>
```

`GemminiRocketConfigHansa` and `GemminiRocketConfigHansaFP` are defined in `generators/chipyard/src/main/scala/config/RoCCAcceleratorConfigs.scala`. The `batch_*_verilator.sh` scripts in `sims/verilator/` are local and untracked.

### Gemmini software / benchmarks

```bash
cd generators/gemmini/software/gemmini-rocc-tests
./build.sh                                          # all targets (baremetal + linux if riscv64-unknown-linux-gnu-gcc present)
./build_single.sh imagenet resnet50_cifar10_stream-linux   # one target: <subdir> <target>
```

Binaries go to `build/`. Linux binaries run on the FPGA from the SD card under `/Test/` (the layout is in `BATCH_INFERENCE_NOTES.md`).

## Architecture

### Config composition (Genesys2)

`fpga/src/main/scala/genesys2/Configs.scala` defines every Genesys2 config with the standard CDE `++` stacking:

- `WithGENESYS2Tweaks` is the board base: clocking, the four harness binders (UART, SPI-SD, DDR, JTAG), peripherals at `0x6400_0000`, TL backing memory, debug module removed, serial-TL removed, and a BootROM replaced by sdboot.
- `WithFPGAFrequency(MHz)` sets every bus frequency plus the harness clock. The frequency is chosen for **timing closure**: 80 MHz for plain Rocket, 30–35 MHz for Gemmini configs. Lower it when timing fails.
- Gemmini configs add `gemmini.GemminiCustomConfig(...)` and `WithSystemBusWidth(128)` on top of `chipyard.RocketConfig`. Gemmini's DMA needs the 128-bit bus.

`GENESYS2FPGATestHarness` (`TestHarness.scala`) places sifive `fpga-shells` overlays (clock/PLL, UART, SDIO-over-SPI, DDR3 MIG, JTAG on FMC_J2 when PMOD is SDIO). `HarnessBinders.scala` connects ChipTop ports to those overlays.

**`fpga/fpga-shells` is vendored as plain files, not a submodule.** It is upstream `chipsalliance/rocket-chip-fpga-shells@2d36b0ab` plus the Genesys2 shell (`xilinx/genesys2/`, `src/main/scala/shell/xilinx/GENESYS2NewShell.scala`, `.../genesys2mig/`). The whole `chipyard_fpga` sbt project depends on it, so every board fails to compile if the Genesys2 classes are missing. Edit it like any other tracked code. Older branches (`mbm`, `main`, `zcu102-dev`) still have it as a gitlink, so checking them out removes the vendored files from the working tree until you switch back.

### Boot flow

At elaboration, `BootROMLocated` in `WithSystemModifications` runs `make -C fpga/src/main/resources/genesys2/sdboot ... bin` and embeds `build/sdboot.bin` in the BootROM. sdboot (actually compiled from `head_nodtb.S` and `sd_speedup.c`) copies the next stage from the SD card into DRAM. OpenSBI/u-boot/BusyBox Linux come from separate companion repos.

**sdboot frequency trap:** the elaboration-time `make` passes `PBUS_CLK` in **MHz**, but the C code uses `TL_CLK` as **Hz** (`F_CLK / 300000UL`). That call only works because `sdboot.bin` already exists from the manual Hz build, so make treats it as up to date. Two consequences:
- If `sdboot/build/` is missing at elaboration time, the bootrom is built with the wrong clock and UART/SD won't work.
- Changing the frequency without running `make clean` in sdboot silently reuses a stale bootloader. `PBUS_CLK` is not a make dependency.

### Gemmini multiplier plug-in (in `generators/gemmini`)

Both multiplier hooks sit at the PE `mac` in `Arithmetic.scala`, so `Mesh`/`Tile`/`PE` never change:

```
PE → Arithmetic.mac
  ├─ SInt  → SimpleMul (CustomIntMultiplier/SimpleMul.scala: useVerilog, mulPrecision)
  │            └─ VerilogMulBlackBox → src/main/resources/vsrc/VerilogMul.v
  └─ Float → SimpleFloatMulConfig (CustomFloatMultiplier/SimpleFloatMul.scala)
               useHardfloat → exact MulAddRecFN
               else useMBM → MBMFloatMul | useIntVerilog → IntVerilogFloatMul (VerilogUnsignedMul{8,12,16}.v)
                    | useVerilogMantissa → Int11uFloatMul (VerilogFloatMantissaMul.v) | DummyFloatMul
```

- Array shape and datatypes come from `CustomConfigs.scala`. `GemminiCustomConfig()` with no argument uses `GemminiCustomConfigs.customConfig`, a single global `val`. Changing it changes `GemminiRocketGENESYS2Config`, `...Config2`, `GemminiRocketConfigHansa` and every other config that passes no explicit array config.
- EvoApproxLib netlists live in `src/main/resources/vsrc/{8x8,11x11,12x12,16x16}_{signed,unsigned}/pareto_pwr_{ep,mae,mre,mse,wce}/`. Their error metrics are tabulated in `vsrc/README.md`.
- **HW/SW coupling:** elaborating Gemmini overwrites `software/gemmini-rocc-tests/include/gemmini_params.h` (DIM, `elem_t`, `acc_t`, scratchpad sizes, and so on). Rebuild the benchmarks after changing the hardware config, or the binaries won't match the bitstream.

### How the batch scripts work

The batch scripts work by **editing source files in place**. Depending on the datatype, they regenerate `VerilogMul.v` or `VerilogFloatMantissaMul.v` and `sed`-patch `SimpleFloatMul.scala` and the `customConfig` line in `CustomConfigs.scala`. Before editing, each script backs up the file as `*.orig.bak`, and a `trap` on EXIT/SIGINT/SIGTERM restores it. As a result:
- The committed `VerilogMul.v` is an auto-generated wrapper left over from the last batch run. Its header comment names the multiplier and the script that generated it.
- If a run was killed hard (SIGKILL, power loss), look for leftover `*.orig.bak` files and restore them before building anything else.
- Don't edit those source files while a batch build is running.

## Conventions and pitfalls

- **Config class names must not contain underscores.** Chipyard's legacy config resolver splits `CONFIG` on `_`, which is why the names look like `GemminiRocketGENESYS2Config8x8INT8acc`.
- Many scripts hardcode paths for this machine: `/home/hansa/Desktop/GemminiChipyard/chipyard`, `/tools/Xilinx/...`, and an optional SSD backup at `/media/hansa/SanDisk1TBH`, used only when it is mounted.
- The repo root and `fpga/` contain large generated artifacts: `.bit` files of ~11 MB (tracked on purpose), `.dcp` checkpoints of ~180 MB, and Vivado debris. `*.dcp`, Vivado `*.jou`/`*.log`/`*.str` and `.Xil/` are gitignored. **Never commit a `.dcp` or any file over 100 MB**, because GitHub rejects the whole push. Stage files explicitly rather than with `git add -A`.
- `sims/verilator/.gitignore` ignores everything (`*`) and then whitelists specific files. When you add a new script there, add a `!/name` line, or the script silently stays untracked.
- Upstream Chipyard docs (`docs/`, readthedocs) still apply to everything outside the Genesys2 and Gemmini changes described above.
