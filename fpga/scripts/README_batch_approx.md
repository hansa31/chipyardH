# Batch Approximate Multiplier Build Scripts

Scripts to build FPGA bitstreams for approximate multiplier configurations of
Gemmini on the Genesys2 board.

---

## Script Summary

| Script | Mul format | Accum format | Multiplier library | Config |
|--------|-----------|--------------|-------------------|--------|
| `batch_approx_bitstream.sh` | INT8 signed | INT32 | 8×8 signed (13 muls) | `smallGemminiV` |
| `batch_approx_float_bitstream.sh` | FP16 (exp=5, mant=10) | FP32 (exp=8, mant=23) | 11×11 unsigned (5 muls) | `smallFP16GemminiV` |
| `batch_approx_fp12mul_fp24accum_float_bitstream.sh` | FP12 (exp=5, mant=6) | FP24 (exp=7, mant=16) | 8×8 unsigned as 7×7 (5 muls) | `smallFP12FP24GemminiV` |

---

## 1. INT8 Multipliers — `batch_approx_bitstream.sh`

Builds Vivado bitstreams using `GemminiRocketGENESYS2Config` with INT8 signed
multiply and INT32 accumulate (`smallGemminiV` config, 4×4 mesh WS).

### Multipliers

13 unique multipliers from `generators/gemmini/src/main/resources/vsrc/8x8_signed/`:

| Name | MAE% | EP% | Notes |
|------|------|-----|-------|
| mul8s_1KV6 | 0.00 | 0.00 | Exact (baseline) |
| mul8s_1KV8 | 0.0031 | 23.38 | |
| mul8s_1KV9 | 0.0076 | 46.09 | |
| mul8s_1KVA | 0.012 | 46.48 | |
| mul8s_1KVM | 0.049 | 49.80 | |
| mul8s_1KVP | 0.0015 | 12.11 | |
| mul8s_1KVQ | 0.024 | 49.61 | |
| mul8s_1KX5 | 0.098 | 73.05 | |
| mul8s_1KXF | 0.20 | 74.51 | |
| mul8s_1L12 | 0.00 | 0.00 | Exact (same as 1KV6) |
| mul8s_1L2J | 0.00012 | 1.17 | |
| mul8s_1L2L | 0.0015 | 12.11 | |
| mul8s_1L2N | 0.0031 | 23.44 | |

### Usage

```bash
# Dry-run (test wrapper generation, no build)
./fpga/scripts/batch_approx_bitstream.sh --dry-run

# Build all 13 bitstreams
./fpga/scripts/batch_approx_bitstream.sh

# Build one specific multiplier
./fpga/scripts/batch_approx_bitstream.sh mul8s_1KVM

# Force rebuild (ignore existing outputs)
./fpga/scripts/batch_approx_bitstream.sh --force
```

**Output:** `fpga/approx_bitstreams/`
```
approx_bitstreams/
  build_timing.csv              # start/end/elapsed per multiplier
  mul8s_1KV6.bit                # FPGA bitstream
  mul8s_1KV6.dts                # device tree source
  mul8s_1KV6.dtb                # compiled device tree blob
  mul8s_1KV6.dcp                # Vivado design checkpoint
  reports/mul8s_1KV6/*.rpt      # Vivado timing/utilization/power reports
  reports/mul8s_1KV6/*.log
  reports/mul8s_1KV6/mul8s_1KV6.dcp  # DCP also in reports folder
  logs/batch_build.log          # master log
  logs/mul8s_1KV6_build.log     # per-multiplier build log
```

---

## 2. FP16 Multipliers — `batch_approx_float_bitstream.sh`

Builds Vivado bitstreams using `GemminiRocketGENESYS2Config` with FP16
multiply (exp=5, mant=10, sigWidth=11) and FP32 accumulate (`smallFP16GemminiV`
config, 4×4 mesh WS). Uses INT11u unsigned EvoApproxLib multipliers as the
mantissa multiplier inside the FP16 unit.

### Multipliers

5 INT11u unsigned multipliers at equally-spaced positions (1,3,5,7,9 of 11)
from `generators/gemmini/src/main/resources/vsrc/11x11_unsigned/`:

| Name | Position | MAE% | Notes |
|------|----------|------|-------|
| mul11u_003 | 1 | 0.00 | Exact (baseline) |
| mul11u_00K | 3 | 0.018 | Low error |
| mul11u_01Z | 5 | — | Mid error |
| mul11u_041 | 7 | — | Mid-high error |
| mul11u_067 | 9 | — | High error |

### Usage

```bash
# Dry-run
./fpga/scripts/batch_approx_float_bitstream.sh --dry-run

# Build all 5 bitstreams
./fpga/scripts/batch_approx_float_bitstream.sh

# Build one specific multiplier
./fpga/scripts/batch_approx_float_bitstream.sh mul11u_003

# Force rebuild
./fpga/scripts/batch_approx_float_bitstream.sh --force
```

**Output:** `fpga/approx_float_bitstreams/`
```
approx_float_bitstreams/
  build_timing.csv
  mul11u_003.bit
  mul11u_003.dts
  mul11u_003.dtb
  mul11u_003.dcp                      # Vivado design checkpoint
  reports/mul11u_003/*.rpt
  reports/mul11u_003/*.log
  reports/mul11u_003/mul11u_003.dcp   # DCP also in reports folder
  logs/batch_float_build.log
  logs/mul11u_003_build.log
```

---

## 3. FP12-mul / FP24-accum — `batch_approx_fp12mul_fp24accum_float_bitstream.sh`

Builds Vivado bitstreams using `GemminiRocketGENESYS2Config` with FP12
multiply (exp=5, mant=6, sigWidth=7) and FP24 accumulate (exp=7, mant=16,
sigWidth=17) (`smallFP12FP24GemminiV` config, 4×4 mesh WS).

Because no 7×7 unsigned EvoApproxLib library exists, the script uses 8×8
unsigned multipliers as 7×7 mantissa multipliers: the 7-bit significand
inputs are zero-extended to 8 bits (MSB forced to 0), and the lower 14 bits of
the 16-bit output are taken as the product. This is exact because both input
MSBs are 0, so output bits [15:14] are always 0.

**Prerequisite:** `smallFP12FP24GemminiV` must be defined in
`generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala` before
running this script.

### Multipliers

5 INT8u unsigned multipliers at equally-spaced positions (1,3,5,7,9 of 9)
from `generators/gemmini/src/main/resources/vsrc/8x8_unsigned/`, sorted by
MAE%:

| Name | Position | MAE% | Notes |
|------|----------|------|-------|
| mul8u_1JJQ | 1 | 0.00 | Exact (baseline) |
| mul8u_4X5  | 3 | 0.0014 | Low error |
| mul8u_GTR  | 5 | 0.045 | Mid error |
| mul8u_18UH | 7 | 1.18 | Mid-high error |
| mul8u_TD3  | 9 | 24.81 | High error |

### Usage

```bash
# Dry-run (test wrapper generation, no build)
./fpga/scripts/batch_approx_fp12mul_fp24accum_float_bitstream.sh --dry-run

# Build all 5 bitstreams
./fpga/scripts/batch_approx_fp12mul_fp24accum_float_bitstream.sh

# Build one specific multiplier
./fpga/scripts/batch_approx_fp12mul_fp24accum_float_bitstream.sh mul8u_GTR

# Force rebuild (ignore existing outputs)
./fpga/scripts/batch_approx_fp12mul_fp24accum_float_bitstream.sh --force
```

**Output:** `fpga/approx_fp12mul_fp24accum_bitstreams/`
```
approx_fp12mul_fp24accum_bitstreams/
  build_timing.csv
  mul8u_1JJQ.bit
  mul8u_1JJQ.dts
  mul8u_1JJQ.dtb
  mul8u_1JJQ.dcp                       # Vivado design checkpoint
  reports/mul8u_1JJQ/*.rpt
  reports/mul8u_1JJQ/*.log
  reports/mul8u_1JJQ/mul8u_1JJQ.dcp   # DCP also in reports folder
  logs/batch_fp12mul_fp24accum_build.log
  logs/mul8u_1JJQ_build.log
```

### What the script patches (and restores on exit)

| File | Change |
|------|--------|
| `VerilogFloatMantissaMul.v` | Replaced per-multiplier with SIGSZ=7 zero-ext wrapper |
| `SimpleFloatMul.scala` | `useHardfloat=false`, `useVerilogMantissa=true`, `sigWidth=7`, `k=7` |
| `CustomConfigs.scala` | `customConfig = smallFP12FP24GemminiV` |

All three files are backed up before the run (`.orig.bak`) and restored
automatically on exit, including Ctrl+C.

---

## How It Works (all scripts)

1. Backs up source files
2. Patches the Scala/Verilog sources for the chosen multiplier format
3. For each multiplier:
   - Searches Pareto directories for the multiplier `.v` file
   - Generates a combined wrapper that embeds the approximate multiplier
     and a top-level module matching the Chisel BlackBox interface
   - Runs the Vivado build (`make bitstream`)
   - Saves the `.bit`, `.dts`, `.dtb`, `.dcp`, and Vivado reports
4. Restores original files on exit (including Ctrl+C interrupt)

## Features

- **Resume support**: Skips already-built multipliers (use `--force` to override)
- **Timing CSV**: Records start time, end time, and elapsed seconds for each build
- **DCP saving**: Vivado design checkpoint (`.dcp`) saved in two locations: next to
  the `.bit` file for quick access, and inside `reports/<name>/` alongside the
  timing/utilization reports
- **SSD backup**: Auto-copies results to `/media/hansa/SanDisk1TBH` if mounted
- **Interrupt-safe**: `trap` handler restores originals on SIGINT/SIGTERM
- **Syntax check**: Validates generated Verilog with `iverilog` if available
- **Robust config patching**: Float scripts replace the active `customConfig` via
  wildcard `sed` — works correctly even after an interrupted previous run

## Verification

```bash
# Check that all bitstreams are different
md5sum fpga/approx_bitstreams/*.bit
md5sum fpga/approx_float_bitstreams/*.bit
md5sum fpga/approx_fp12mul_fp24accum_bitstreams/*.bit

# View timing results
column -t -s',' fpga/approx_bitstreams/build_timing.csv
column -t -s',' fpga/approx_float_bitstreams/build_timing.csv
column -t -s',' fpga/approx_fp12mul_fp24accum_bitstreams/build_timing.csv
```
