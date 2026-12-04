# Migration reference: this Chipyard fork → FPGA server (FireSim + VCU118)

Snapshot taken 2026-12-04 on the source machine (the Genesys2 workstation).
`source-machine-snapshot.txt` in this folder holds the raw versions and submodule commits.

| File | Purpose |
|---|---|
| `capture-env.sh` | Prints tool versions and repo/submodule state. Run it on the server and diff the output against `source-machine-snapshot.txt`. |
| `source-machine-snapshot.txt` | Output of `capture-env.sh` on the source machine. |
| `conda-env-explicit.txt` | Exact conda package URLs of the source `.conda-env` (410 packages). Use it only if the normal lock-file install misbehaves. |
| `apply-local-patches.sh` + `patches/` | Local edits to upstream submodules that have no fork (currently riscv-pk). |

---

## 1. Where everything lives

All three repos are **public** on GitHub. Submodule URLs use HTTPS, so a clone needs no credentials. To push from the server, add an SSH key and `git remote set-url origin git@github.com:hansa31/<repo>.git` in each repo.

### `hansa31/chipyardH` (this repo; Chipyard v1.13.0 base = upstream `69eba860`)

| Branch | What it is |
|---|---|
| **`genesys2-fpga`** | **Main working branch.** Genesys2 port, AxSCOPE batch scripts, vendored fpga-shells, restored VCU118 sdboot, this folder. Use this on the server. |
| `mbm` | Earlier approxmul framework work. It also contains the two local `main` commits ("ROCC updated", "initial commit to my fork"). |
| `zcu102-dev` | Same commit as the local branch `MAC` (ZCU102 support). |
| `wip/stash-main-gemmini-configs` | Former `git stash` on `main`: 9 extra Gemmini configs (FP16/BF16/MBM/INT4/DummyMul) in `RoCCAcceleratorConfigs.scala`. These are **not** in `genesys2-fpga`. |
| `wip/stash-genesys2-generate-bitstream` | Former `git stash` on `genesys2-fpga`: an older SSD-backup variant of `fpga/scripts/generate_bitstream.sh`, superseded by the committed version. |
| `main` (remote) | Plain upstream sync. The local `main` was **not** pushed because it diverged by 539 commits; its 2 unique commits are in `mbm`. |

### `hansa31/gemminiH` (`generators/gemmini`)

| Branch | What it is |
|---|---|
| **`newV`** | Branch recorded by `genesys2-fpga`. Holds the pluggable INT/FP multipliers, EvoApproxLib netlists and AxSCOPE configs. |
| `wip/stash-newV-customconfigs` | Former stash: 17 extra lines in `CustomConfigs.scala`. |
| `dev`, `mathGem` | Older branches. |

### `hansa31/gemmini-rocc-testsH` (`generators/gemmini/software/gemmini-rocc-tests`)

| Branch | What it is |
|---|---|
| **`newGemS`** | Branch recorded by gemmini `newV`. Holds the benchmarks (ResNet-50, MobileNetV2, BERT-Tiny, MLPs, GEMM). |
| `hansaDev` | Older work. |
| `dev-local` | The local `dev` branch. It diverged from `origin/dev`, which is upstream ucb-bar's dev, so it was pushed under this new name. |

### Code that is NOT a fork

- **`fpga/fpga-shells` is vendored** as plain files in this repo, not as a submodule. It is upstream `chipsalliance/rocket-chip-fpga-shells@2d36b0ab` plus the Genesys2 shell (`GENESYS2NewShell.scala`, `genesys2mig`, `xilinx/genesys2/`, and edits to `boards.tcl` and `xilinx/Makefile`). The `chipyard_fpga` sbt project, and therefore **every** FPGA board including VCU118, needs it to compile.
- **riscv-pk** has a small local patch (stub `futex`, `gettid`→`getpid`) in `patches/riscv-pk/`. It applies cleanly to the recorded commit `1a52fa44`.

### Things that are deliberately NOT in git

Copy these by hand if you need them. They are large, generated, or live elsewhere.

| What | Where on the source machine | Notes |
|---|---|---|
| Vivado checkpoints `*.dcp` (165–180 MB each) | `fpga/mbm_float_bitstreams/**`, batch output dirs, SSD `/media/hansa/SanDisk1TBH/chipyard_fpga_builds/` | Above GitHub's 100 MB limit; now gitignored. The `.bit` files *are* committed. |
| Weight headers for the streaming benchmarks (`resnet50_cifar10_params.h`, `mobilenet_cifar10_params.h`, `cifar10_images_224.h`, …) | not present on the source machine either | Regenerate with the extraction scripts in `gemmini-rocc-tests/imagenet/float_weights/` and `transformers/setup_BERT/` (see that repo's README). Gitignored there because of their size. |
| Benchmark datasets (`cifar10_test_10000_resnet50.bin`, `sst2_validation_872*.bin`, labels) | SD card `/Test/imagenet/`, `/Test/transformers/` | Layout is in `fpga/scripts/BATCH_INFERENCE_NOTES.md`. |
| Verilator simulator binaries | `sims/verilator/original_simulators/*/`, `approx_simulators/` | Rebuild with the `sims/verilator/batch_*.sh` scripts (now tracked). |
| Linux boot stack (OpenSBI, u-boot, BusyBox rootfs on the SD card) | separate companion repos | Not part of this repo. |
| Local stashes | still present on the source machine | Already pushed as the `wip/*` branches above. |

---

## 2. Versions on the source machine

| Component | Version | Notes |
|---|---|---|
| OS | Ubuntu 24.04.4 LTS (kernel 7.0), 32 cores, 62 GB RAM | |
| Chipyard base | v1.13.0 (`69eba860`) | |
| Scala / Chisel | Scala 2.13.12, Chisel 6.5.0 (`USE_CHISEL6=1` in `fpga/Makefile`); Chisel 3.6.1 legacy | from `build.sbt` |
| sbt | 1.8.2 (`project/build.properties`), launcher 1.10.2 (conda) | |
| Java | OpenJDK 20.0.2 (conda) | |
| conda / Python | conda 23.9.0, Python 3.10.14 | env lives in `.conda-env/` (~15 GB) |
| RISC-V GCC | 13.2.0 (`riscv-tools` conda pkg 1.0.6, ucb-bar channel), elf + linux-gnu | `$RISCV = .conda-env/riscv-tools` |
| **firtool** | **1.58.0 actually in use** (conda pkg, binary dated 2023-11) | `conda-reqs/circt.json` pins **firtool-1.75.0**. The `install-circt` step never ran on the source machine. A fresh `build-setup.sh` *will* install 1.75.0. Every bitstream on the source machine was built with 1.58.0, so suspect this difference first if elaboration or FIRRTL lowering behaves differently on the server. |
| Verilator | 5.022 (conda) | |
| dtc | 1.6.1 | |
| Vivado (installed) | **2021.2** only (+ Vitis HLS 2021.2) | Used for all Genesys2 bitstream builds (`generate_bitstream.sh`, `batch_approx_*.sh`). |
| Vivado (referenced) | 2024.1 | Hardcoded in `program_fpga.sh`, `batch_inference*.sh`, `batch_benchmark.sh`, `timing_check.sh`, `open_in_vivado.sh`. **Not installed on the source machine**; those scripts ran on another PC. |
| picocom / expect | 3.1 / 5.45.4 | used by the batch inference scripts |
| FireSim | **recorded: 1.20.1-51-g141bff735** | The source checkout was at 1.20.1-65 (stale, from another branch). A fresh clone uses the recorded commit. |
| FireSim VCU118 platform | `platforms/xilinx_vcu118` (garnet-firesim `9265cf4`) | FireSim docs at this version specify **Vivado 2023.1** for VCU118. |

---

## 3. Server bring-up (fresh machine)

```bash
git clone https://github.com/hansa31/chipyardH.git chipyard
cd chipyard
git checkout genesys2-fpga

# Full setup: conda env, submodules (pulls gemminiH + gemmini-rocc-testsH),
# toolchain collateral (spike/pk/tests/libgloss/libgemmini), FireSim, FireMarshal, CIRCT
./build-setup.sh riscv-tools
source env.sh

# Re-apply the riscv-pk patch and reinstall pk (build-setup built it unpatched)
./migration/apply-local-patches.sh --rebuild-pk

# Compare with the source machine
./migration/capture-env.sh > /tmp/server-env.txt
diff migration/source-machine-snapshot.txt /tmp/server-env.txt
```

- `build-setup.sh` builds the conda env from `conda-reqs/conda-lock-reqs/`. If that fails or the resulting tools differ, `conda-env-explicit.txt` gives the exact package URLs of the source env, for comparison or for `conda install --file` of specific packages. Untested as a full replacement for step 1.
- Gemmini HW and SW are coupled. Elaborating any Gemmini config rewrites `generators/gemmini/software/gemmini-rocc-tests/include/gemmini_params.h`, so rebuild the benchmarks (`./build.sh` or `./build_single.sh <subdir> <target>` in gemmini-rocc-tests) after building the hardware.
- Disk used on the source machine: `.conda-env` ~15 GB, `sims/verilator` simulators ~2 GB, `fpga/generated-src` ~1.2 GB for a handful of configs, and each Gemmini Vivado checkpoint ~170 MB. The source machine was down to 17 GB free.

---

## 4. FireSim on the VCU118

- Use the FireSim docs **at the recorded commit** (`sims/firesim/docs/Getting-Started-Guides/On-Premises-FPGA-Getting-Started/`, files `*VCU118*.rst`) for host setup: XDMA driver, `firesim managerinit --platform xilinx_vcu118`, sudo rules, and the bit-builder recipe `sims/firesim/deploy/bit-builder-recipes/xilinx_vcu118.yaml`. Their example HWDB entry is `xilinx_vcu118_firesim_rocket_singlecore_4GB_no_nic`, and the deploy manager is `XilinxVCU118InstanceDeployManager`.
- The FireSim VCU118 flow wants **Vivado 2023.1**. That differs from the 2021.2 used for Genesys2. Several Vivado versions can be installed side by side under `/tools/Xilinx/Vivado/`.
- **AxSCOPE Gemmini in FireSim needs a new target config.** The existing `FireSimGemminiRocketConfig` (`generators/firechip/chip/src/main/scala/TargetConfigs.scala`) wraps upstream's `chipyard.GemminiRocketConfig`, which uses stock `DefaultGemminiConfig`, not `GemminiCustomConfig`. A wrapper around `chipyard.GemminiRocketConfigHansa`, of the form `WithDefaultFireSimBridges ++ WithFireSimConfigTweaks ++ chipyard.GemminiRocketConfigHansa`, would put the custom multipliers in FireSim. *It doesn't exist yet.*

## 5. Chipyard FPGA prototype on the VCU118 (non-FireSim)

```bash
cd fpga
make SUB_PROJECT=vcu118 CONFIG=RocketVCU118Config bitstream -j$(nproc)
# -> fpga/generated-src/chipyard.fpga.vcu118.VCU118FPGATestHarness.RocketVCU118Config/obj/*.bit
```

- **Always pass `SUB_PROJECT=vcu118`.** `fpga/Makefile` defaults to `genesys2`.
- **VCU118 sdboot is built automatically at elaboration and takes `PBUS_CLK` in MHz.** That is correct as-is. Do **not** pre-build it in Hz the way the Genesys2 flow does. Run `make -C fpga/src/main/resources/vcu118/sdboot clean` after changing the clock, because make doesn't track `PBUS_CLK`.
- The VCU118 sdboot sources were missing on `genesys2-fpga` (moved to `genesys2/`) until this migration commit restored them from 1.13.0. They compile with the current toolchain. Nobody has yet built a VCU118 bitstream from this branch.
- The VCU118's XCVU9P is not covered by the free Vivado edition. Check that the server's Vivado licence includes it.
- There is no Gemmini + VCU118 config yet. Follow the Genesys2 pattern in `fpga/src/main/scala/genesys2/Configs.scala`: `gemmini.GemminiCustomConfig ++ chipyard.config.WithSystemBusWidth(128) ++ WithFPGAFrequency(N) ++ WithVCU118Tweaks ++ chipyard.RocketConfig`. Keep class names free of underscores.
- The `fpga/scripts/batch_*` and `generate_bitstream.sh` scripts are **Genesys2-specific**. They hardcode the `GENESYS2FPGATestHarness` output path, the Hz sdboot pre-build, `/tools/Xilinx/Vivado/2021.2`, and the SSD mount. They need adapting before use on VCU118.

## 6. Hardcoded source-machine paths to update on the server

| Path | Used in |
|---|---|
| `/home/hansa/Desktop/GemminiChipyard/chipyard` | `fpga/scripts/generate_bitstream.sh` (`chipyard_root`, shebang comment); generated `VerilogMul.v` header comments (harmless) |
| `/tools/Xilinx/Vivado/2021.2/settings64.sh` | `generate_bitstream.sh`, all `batch_approx_*.sh`, `batch_mbm_float_bitstream.sh` |
| `/tools/Xilinx/Vivado/2024.1/settings64.sh` | `program_fpga.sh`, `batch_inference*.sh`, `batch_benchmark.sh`, `batch_resnet50_only.sh`, `timing_check.sh`, `open_in_vivado.sh` |
| `/media/hansa/SanDisk1TBH` (SSD backup, skipped if not mounted) | `generate_bitstream.sh`, `batch_approx_*.sh` |
| `/dev/ttyUSB0`, Digilent JTAG target | `connect_serial.sh`, `program_bitstream_batch.tcl` (Genesys2-specific) |

Most batch scripts work out `CHIPYARD_ROOT` relative to their own location, so moving the repo doesn't break them.
