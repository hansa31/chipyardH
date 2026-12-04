#!/bin/bash
# ===========================================================================
# Batch ASIC Verilog (gen-collateral) Generation for Gemmini
# ===========================================================================
# Generates RTL Verilog (gen-collateral/) via `make verilog` for 70 datapoints:
#   7 configurations × 2 mesh sizes × 5 approximate multipliers
#
# Configurations:
#   INT8  × INT32  (SInt 8-bit multiply, 32-bit accumulate)
#   INT6  × INT32  (6-bit precision via mulPrecision=6, hardware 8-bit wide)
#   INT6  × INT16  (6-bit precision, 16-bit accumulate)
#   FP16  × FP32   (Float(5,11) × Float(8,24), INT11u mantissa BB)
#   BF16  × FP32   (Float(8,8)  × Float(8,24), INT8u BB, exact fit)
#   FP8   × FP16   (Float(4,4)  × Float(5,11), INT8u BB, zero-extended)
#   FP12  × FP32   (Float(5,7)  × Float(8,24), INT8u BB, zero-ext, DIM=16)
#
# Mesh sizes: 4×4 and 2×2  (FP12 "2×2" uses 2×2 mesh × 8×8 tiles = DIM=16)
#
# Approximate multipliers (5 per config, MAE Pareto-front ranked):
#   INT8/INT6  (signed):  mul8s_1KV6 · 1KV8 · 1KV9 · 1KVP · 1L2J
#   FP16       (11-bit u):mul11u_003  · 00K  · 01Z  · 041  · 067
#   BF16/FP8/FP12 (8-bit u): mul8u_1JJQ · 4X5  · GTR  · 18UH · TD3
#
# Uses `make verilog` target — stops after firtool, skips C++ Verilator compile.
# Saves each gen-collateral/ to:
#   LOCAL:  $CHIPYARD_ROOT/sims/verilator/asic_verilog_gen/{label}_{mesh}_{mulname}/
#   SSD:    /media/hansa/SanDisk1TBH/chipyard_asic_verilog/batch_TIMESTAMP/
#
# Usage:
#   ./batch_asic_verilog_gen.sh                           # build all 70
#   ./batch_asic_verilog_gen.sh --force                   # rebuild existing
#   ./batch_asic_verilog_gen.sh --dry-run                 # no build, show what would run
#   ./batch_asic_verilog_gen.sh int8mul_int32accum_4x4    # one profile (5 multipliers)
#   ./batch_asic_verilog_gen.sh int8mul_int32accum_4x4 mul8s_1KV6  # one datapoint
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketConfigHansa"
SIM_DIR="${CHIPYARD_ROOT}/sims/verilator"
GEN_SRC_DIR="${SIM_DIR}/generated-src/chipyard.harness.TestHarness.${CONFIG}"
GEN_COLLATERAL_DIR="${GEN_SRC_DIR}/gen-collateral"

# Key Scala source files (patched per iteration, restored from .orig.bak)
CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
SIMPLE_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomIntMultiplier/SimpleMul.scala"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"

# Verilog BlackBox files (replaced per multiplier, restored from .orig.bak)
VERILOG_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogMul.v"
FLOAT_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogFloatMantissaMul.v"
UINT8_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogUnsignedMul8.v"

# Pareto directories
PARETO_8S="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/8x8_signed"
PARETO_8U="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/8x8_unsigned"
PARETO_11U="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/11x11_unsigned"

# Output and SSD paths
OUTPUT_DIR="${CHIPYARD_ROOT}/sims/verilator/asic_verilog_gen"
LOG_DIR="${OUTPUT_DIR}/logs"
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === 14 Configuration Profiles =============================================
# Format (parallel arrays, same index):
#   PROFILE_LABEL:      output dir prefix (mul_type_accum_type_mesh)
#   PROFILE_CONFIG:     name in CustomConfigs.scala
#   PROFILE_PATCH:      patch type: INT8 | INT6_32 | INT6_16 | FP16 | BF16 | FP8 | FP12

PROFILE_LABELS=(
  "int8mul_int32accum_4x4"
  "int8mul_int32accum_2x2"
  "int6mul_int32accum_4x4"
  "int6mul_int32accum_2x2"
  "int6mul_int16accum_4x4"
  "int6mul_int16accum_2x2"
  "fp16mul_fp32accum_4x4"
  "fp16mul_fp32accum_2x2"
  "bf16mul_fp32accum_4x4"
  "bf16mul_fp32accum_2x2"
  "fp8mul_fp16accum_4x4"
  "fp8mul_fp16accum_2x2"
  "fp12mul_fp32accum_4x4dim16"
  "fp12mul_fp32accum_2x2dim16"
)

PROFILE_CONFIGS=(
  "smallGemminiV"
  "smallGemminiV_2x2"
  "smallINT6INT32GemminiV"
  "smallINT6INT32GemminiV_2x2"
  "smallINT6INT16GemminiV"
  "smallINT6INT16GemminiV_2x2"
  "smallFP16GemminiV"
  "smallFP16GemminiV_2x2"
  "smallBF16GemminiV"
  "smallBF16GemminiV_2x2"
  "smallFP8E4M3GemminiV"
  "smallFP8E4M3GemminiV_2x2"
  "smallFP12FP24GemminiV"
  "smallFP12FP24GemminiV_2x2"
)

PROFILE_PATCHES=(
  "INT8"
  "INT8"
  "INT6_32"
  "INT6_32"
  "INT6_16"
  "INT6_16"
  "FP16"
  "FP16"
  "BF16"
  "BF16"
  "FP8"
  "FP8"
  "FP12"
  "FP12"
)

# === Multiplier Sets =======================================================
# Signed 8×8 (INT8 / INT6 paths) — MAE Pareto-front top-5
MUL8S=(
  mul8s_1KV6   # pos 1: exact baseline   MAE%=0.00%
  mul8s_1KV8   # pos 2: very low error   MAE%=0.0018%
  mul8s_1KV9   # pos 3: low error        MAE%=0.0064%
  mul8s_1KVP   # pos 4: mid-low error    MAE%=0.051%
  mul8s_1L2J   # pos 5: mid error        MAE%=0.081%
)

# Unsigned 11×11 (FP16 path via VerilogFloatMantissaMul SIGSZ=11)
MUL11U=(
  mul11u_003   # pos 1: exact baseline   MAE%=0.00%
  mul11u_00K   # pos 3: low error        MAE%=0.018%
  mul11u_01Z   # pos 5: mid error
  mul11u_041   # pos 7: mid-high error
  mul11u_067   # pos 9: high error
)

# Unsigned 8×8 (BF16 exact-fit / FP8 zero-ext / FP12 zero-ext SIGSZ=7)
MUL8U=(
  mul8u_1JJQ   # pos 1: exact baseline   MAE%=0.00%
  mul8u_4X5    # pos 3: low error        MAE%=0.0014%
  mul8u_GTR    # pos 5: mid error        MAE%=0.045%
  mul8u_18UH   # pos 7: mid-high error   MAE%=1.18%
  mul8u_TD3    # pos 9: high error       MAE%=24.81%
)

# === Parse arguments =======================================================
FORCE=false
DRY_RUN=false
FILTER_LABEL=""
FILTER_MUL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)   FORCE=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [PROFILE_LABEL] [MUL_NAME]"
      echo ""
      echo "  --force          Rebuild even if output already exists"
      echo "  --dry-run        Generate wrappers+patches only, no make"
      echo "  PROFILE_LABEL    Run only this profile (e.g. int8mul_int32accum_4x4)"
      echo "  MUL_NAME         Run only this multiplier within the profile"
      echo ""
      echo "Available profiles:"
      for lbl in "${PROFILE_LABELS[@]}"; do echo "    $lbl"; done
      exit 0
      ;;
    *)
      if [[ -z "$FILTER_LABEL" ]]; then FILTER_LABEL="$1"
      elif [[ -z "$FILTER_MUL" ]]; then FILTER_MUL="$1"
      else echo "Unknown argument: $1"; exit 1
      fi
      shift ;;
  esac
done

# === Helper functions =======================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_asic_verilog_gen.log"
}

find_signed_mul_file() {
  local mul_name="$1"
  for dir in \
    "${PARETO_8S}/pareto_pwr_mae" \
    "${PARETO_8S}/pareto_pwr_mre" \
    "${PARETO_8S}/pareto_pwr_mse" \
    "${PARETO_8S}/pareto_pwr_wce" \
    "${PARETO_8S}/pareto_pwr_ep"; do
    [[ -f "${dir}/${mul_name}.v" ]] && { echo "${dir}/${mul_name}.v"; return 0; }
  done
  return 1
}

find_unsigned8_mul_file() {
  local mul_name="$1"
  for dir in \
    "${PARETO_8U}/pareto_pwr_mae" \
    "${PARETO_8U}/pareto_pwr_mre" \
    "${PARETO_8U}/pareto_pwr_mse" \
    "${PARETO_8U}/pareto_pwr_wce" \
    "${PARETO_8U}/pareto_pwr_ep"; do
    [[ -f "${dir}/${mul_name}.v" ]] && { echo "${dir}/${mul_name}.v"; return 0; }
  done
  return 1
}

find_unsigned11_mul_file() {
  local mul_name="$1"
  for dir in \
    "${PARETO_11U}/pareto_pwr_mae" \
    "${PARETO_11U}/pareto_pwr_mre" \
    "${PARETO_11U}/pareto_pwr_mse" \
    "${PARETO_11U}/pareto_pwr_wce" \
    "${PARETO_11U}/pareto_pwr_ep"; do
    [[ -f "${dir}/${mul_name}.v" ]] && { echo "${dir}/${mul_name}.v"; return 0; }
  done
  return 1
}

# ----- Verilog BB wrapper generators -----

# INT8: straight passthrough, no precision truncation
generate_int8_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"
  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_asic_verilog_gen.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// INT8×INT32: signed 8×8 → 16-bit product, no precision truncation.
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogMul wrapper (matches Chisel BlackBox interface) ====
module VerilogMul #(
  parameter WIDTH     = 8,
  parameter PRECISION = 8
)(
  input  signed [WIDTH-1:0]     a,
  input  signed [WIDTH-1:0]     b,
  output signed [2*WIDTH-1:0]   result
);
  ${mul_name} approx_mul_inst (
    .A(a),
    .B(b),
    .O(result)
  );
endmodule
WRAPPER_EOF
}

# INT6: sign-truncate inputs from 8→6 bits before the 8×8 multiplier
generate_int6_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"
  local precision="$4"   # 6 for INT6
  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_asic_verilog_gen.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// INT6 precision: inputs are sign-truncated from 8 bits to ${precision} bits
// (lower ${precision} bits used, sign-extended back to 8 bits) before the
// 8×8 signed EvoApproxLib multiplier. Controlled by PRECISION parameter.
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogMul wrapper (matches Chisel BlackBox interface) ====
module VerilogMul #(
  parameter WIDTH     = 8,
  parameter PRECISION = ${precision}
)(
  input  signed [WIDTH-1:0]     a,
  input  signed [WIDTH-1:0]     b,
  output signed [2*WIDTH-1:0]   result
);
  // Sign-truncate 8-bit inputs to PRECISION bits, then sign-extend back to 8
  wire [WIDTH-1:0] a_trunc = {{(WIDTH-PRECISION){a[PRECISION-1]}}, a[PRECISION-1:0]};
  wire [WIDTH-1:0] b_trunc = {{(WIDTH-PRECISION){b[PRECISION-1]}}, b[PRECISION-1:0]};
  ${mul_name} approx_mul_inst (
    .A(a_trunc),
    .B(b_trunc),
    .O(result)
  );
endmodule
WRAPPER_EOF
}

# FP16 (SIGSZ=11): unsigned 11×11 mantissa passthrough
generate_fp16_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"
  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogFloatMantissaMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_asic_verilog_gen.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// FP16 (expWidth=5, sigWidth=11) mantissa multiplication via INT11u path.
// Unsigned 11×11→22-bit product for FP16 mantissa multiplication.
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogFloatMantissaMul wrapper (matches Chisel BlackBox interface) ====
module VerilogFloatMantissaMul #(
  parameter SIGSZ = 11  // significand width including hidden bit (FP16 = 11)
)(
  input  [SIGSZ-1:0]    a,
  input  [SIGSZ-1:0]    b,
  output [2*SIGSZ-1:0]  result
);
  ${mul_name} approx_inst (
    .A(a),
    .B(b),
    .O(result)
  );
endmodule
WRAPPER_EOF
}

# BF16 / FP8: unsigned 8×8. BF16 sigWidth=8 exact fit; FP8 sigWidth=4 zero-extended in Chisel.
generate_uint8_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"
  local comment="$4"
  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogUnsignedMul8 wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_asic_verilog_gen.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// ${comment}
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogUnsignedMul8 wrapper (matches Chisel BlackBox interface) ====
module VerilogUnsignedMul8 (
  input  [7:0]  a,
  input  [7:0]  b,
  output [15:0] result
);
  ${mul_name} approx_inst (.A(a), .B(b), .O(result));
endmodule
WRAPPER_EOF
}

# FP12 (SIGSZ=7): unsigned 7×7 mantissa via 8×8 BB with zero-extension
generate_fp12_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"
  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogFloatMantissaMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_asic_verilog_gen.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// FP12 (expWidth=5, sigWidth=7) mantissa multiplication:
//   7-bit significands zero-extended to 8 bits (MSB forced 0), fed to 8×8 BB.
//   Output bits [13:0] form the 14-bit unsigned product (O[15:14]==2'b00
//   because both input MSBs are zero, so no information is lost).
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogFloatMantissaMul wrapper (matches Chisel BlackBox interface) ====
// Unsigned 7×7 → 14-bit product for FP12 (sigWidth=7) mantissa multiply.
// Implemented via an 8×8 EvoApproxLib module with zero-extended MSB.
module VerilogFloatMantissaMul #(
  parameter SIGSZ = 7  // significand width including hidden bit (FP12 = 7)
)(
  input  [SIGSZ-1:0]    a,
  input  [SIGSZ-1:0]    b,
  output [2*SIGSZ-1:0]  result
);
  wire [15:0] full_product;
  ${mul_name} approx_inst (
    .A({1'b0, a}),
    .B({1'b0, b}),
    .O(full_product)
  );
  assign result = full_product[2*SIGSZ-1:0];  // take lower 14 bits
endmodule
WRAPPER_EOF
}

# ----- Scala source patchers (applied once per profile) -----

patch_simple_mul_int8() {
  sed -i 's/val useVerilog  = .*/val useVerilog  = true/' "$SIMPLE_MUL"
  sed -i 's/val mulPrecision = .*/val mulPrecision = 8/' "$SIMPLE_MUL"
  grep -q 'val useVerilog  = true'   "$SIMPLE_MUL" || { log "ERROR: SimpleMul.scala patch (useVerilog=true) failed"; exit 1; }
  grep -q 'val mulPrecision = 8'     "$SIMPLE_MUL" || { log "ERROR: SimpleMul.scala patch (mulPrecision=8) failed"; exit 1; }
  log "  Patched SimpleMul.scala: useVerilog=true, mulPrecision=8"
}

patch_simple_mul_int6() {
  sed -i 's/val useVerilog  = .*/val useVerilog  = true/' "$SIMPLE_MUL"
  sed -i 's/val mulPrecision = .*/val mulPrecision = 6/' "$SIMPLE_MUL"
  grep -q 'val useVerilog  = true'   "$SIMPLE_MUL" || { log "ERROR: SimpleMul.scala patch (useVerilog=true) failed"; exit 1; }
  grep -q 'val mulPrecision = 6'     "$SIMPLE_MUL" || { log "ERROR: SimpleMul.scala patch (mulPrecision=6) failed"; exit 1; }
  log "  Patched SimpleMul.scala: useVerilog=true, mulPrecision=6"
}

patch_simple_float_mul_for_fp16() {
  # FP16: useHardfloat=false, useVerilogMantissa=true, useIntVerilog=false
  # expWidth=5, sigWidth=11, k=11
  sed -i 's/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useVerilogMantissa: Boolean = .*/val useVerilogMantissa: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useIntVerilog: Boolean = .*/val useIntVerilog: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  if grep -q 'val useMBM: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
    sed -i 's/val useMBM: Boolean = true/val useMBM: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  fi
  sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\15/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\111/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\111/' "$SIMPLE_FLOAT_MUL"
  log "  Patched SimpleFloatMul.scala: FP16 (useVerilogMantissa=true, expW=5, sigW=11, k=11)"
}

patch_simple_float_mul_for_bf16() {
  # BF16: useHardfloat=false, useIntVerilog=true, useVerilogMantissa=false
  # expWidth=8, sigWidth=8, k=8
  sed -i 's/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useIntVerilog: Boolean = .*/val useIntVerilog: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useVerilogMantissa: Boolean = .*/val useVerilogMantissa: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  if grep -q 'val useMBM: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
    sed -i 's/val useMBM: Boolean = true/val useMBM: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  fi
  sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\18/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\18/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\18/' "$SIMPLE_FLOAT_MUL"
  log "  Patched SimpleFloatMul.scala: BF16 (useIntVerilog=true, expW=8, sigW=8, k=8)"
}

patch_simple_float_mul_for_fp8() {
  # FP8 E4M3: useHardfloat=false, useIntVerilog=true, useVerilogMantissa=false
  # expWidth=4, sigWidth=4, k=4
  sed -i 's/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useIntVerilog: Boolean = .*/val useIntVerilog: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useVerilogMantissa: Boolean = .*/val useVerilogMantissa: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  if grep -q 'val useMBM: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
    sed -i 's/val useMBM: Boolean = true/val useMBM: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  fi
  sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\14/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\14/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\14/' "$SIMPLE_FLOAT_MUL"
  log "  Patched SimpleFloatMul.scala: FP8 E4M3 (useIntVerilog=true, expW=4, sigW=4, k=4)"
}

patch_simple_float_mul_for_fp12() {
  # FP12: useHardfloat=false, useVerilogMantissa=true, useIntVerilog=false
  # expWidth=5, sigWidth=7, k=7
  sed -i 's/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useVerilogMantissa: Boolean = .*/val useVerilogMantissa: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  sed -i 's/val useIntVerilog: Boolean = .*/val useIntVerilog: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  if grep -q 'val useMBM: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
    sed -i 's/val useMBM: Boolean = true/val useMBM: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  fi
  sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\15/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\17/' "$SIMPLE_FLOAT_MUL"
  sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\17/' "$SIMPLE_FLOAT_MUL"
  log "  Patched SimpleFloatMul.scala: FP12 (useVerilogMantissa=true, expW=5, sigW=7, k=7)"
}

patch_custom_configs() {
  local target_config="$1"
  # Anchored sed: skip commented-out alternatives
  sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = '"${target_config}"'/' "$CUSTOM_CONFIGS"
  grep -q "val customConfig = ${target_config}" "$CUSTOM_CONFIGS" || {
    log "  ERROR: Failed to set customConfig to ${target_config}"; exit 1
  }
  log "  Patched CustomConfigs.scala: customConfig = ${target_config}"
}

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
  for bak in \
    "${CUSTOM_CONFIGS}.orig.bak" \
    "${SIMPLE_MUL}.orig.bak" \
    "${SIMPLE_FLOAT_MUL}.orig.bak" \
    "${VERILOG_MUL_SRC}.orig.bak" \
    "${FLOAT_MUL_SRC}.orig.bak" \
    "${UINT8_MUL_SRC}.orig.bak"; do
    local orig="${bak%.orig.bak}"
    if [[ -f "$bak" ]]; then
      cp "$bak" "$orig"
      rm "$bak"
    fi
  done
  log "Original files restored."
}

trap cleanup EXIT SIGINT SIGTERM

# === Pre-flight checks ======================================================

for path in \
  "$CUSTOM_CONFIGS" \
  "$SIMPLE_MUL" \
  "$SIMPLE_FLOAT_MUL" \
  "$VERILOG_MUL_SRC" \
  "$FLOAT_MUL_SRC" \
  "$UINT8_MUL_SRC" \
  "${PARETO_8S}" \
  "${PARETO_8U}" \
  "${PARETO_11U}"; do
  [[ -e "$path" ]] || { echo "ERROR: required path not found: $path"; exit 1; }
done

# Verify all 14 configs exist in CustomConfigs.scala
for cfg in "${PROFILE_CONFIGS[@]}"; do
  grep -q "val ${cfg}" "$CUSTOM_CONFIGS" || {
    echo "ERROR: '${cfg}' not found in CustomConfigs.scala"
    exit 1
  }
done

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "profile,multiplier,status,start_time,end_time,elapsed_seconds" > "$TIMING_CSV"
fi

# === Backup originals =======================================================

cp "$CUSTOM_CONFIGS"    "${CUSTOM_CONFIGS}.orig.bak"
cp "$SIMPLE_MUL"        "${SIMPLE_MUL}.orig.bak"
cp "$SIMPLE_FLOAT_MUL"  "${SIMPLE_FLOAT_MUL}.orig.bak"
cp "$VERILOG_MUL_SRC"   "${VERILOG_MUL_SRC}.orig.bak"
cp "$FLOAT_MUL_SRC"     "${FLOAT_MUL_SRC}.orig.bak"
cp "$UINT8_MUL_SRC"     "${UINT8_MUL_SRC}.orig.bak"
log "Backed up all patchable source files."

# === Environment setup ======================================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing environment..."
  set +u; source "${CHIPYARD_ROOT}/env.sh"; set -u
fi

# === Summary header =========================================================

NUM_PROFILES=${#PROFILE_LABELS[@]}
TOTAL_BUILDS=$((NUM_PROFILES * 5))

log "================================================================"
log "Batch ASIC Verilog Generation"
log "  Chipyard root:  $CHIPYARD_ROOT"
log "  Sim config:     $CONFIG"
log "  Make target:    verilog (skips C++ Verilator compile)"
log "  Profiles:       $NUM_PROFILES"
log "  Multipliers/profile: 5"
log "  Total builds:   $TOTAL_BUILDS"
log "  Force:          $FORCE"
log "  Dry run:        $DRY_RUN"
log "  Filter profile: ${FILTER_LABEL:-(all)}"
log "  Filter mul:     ${FILTER_MUL:-(all)}"
log "  Output dir:     $OUTPUT_DIR"
log "================================================================"

AVAIL_GB=$(df --output=avail -BG "$SIM_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 50 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Each gen-collateral ~500MB. 70 builds need ~35GB."
fi

# === Main build loop ========================================================

TOTAL=0; SUCCEEDED=0; FAILED=0; SKIPPED=0

for prof_idx in "${!PROFILE_LABELS[@]}"; do
  LABEL="${PROFILE_LABELS[$prof_idx]}"
  CFG_NAME="${PROFILE_CONFIGS[$prof_idx]}"
  PATCH_TYPE="${PROFILE_PATCHES[$prof_idx]}"

  # Filter to selected profile if specified
  if [[ -n "$FILTER_LABEL" && "$LABEL" != "$FILTER_LABEL" ]]; then
    continue
  fi

  # Select multiplier list for this patch type
  case "$PATCH_TYPE" in
    INT8|INT6_32|INT6_16) MULTIPLIERS=("${MUL8S[@]}") ;;
    FP16)                  MULTIPLIERS=("${MUL11U[@]}") ;;
    BF16|FP8|FP12)         MULTIPLIERS=("${MUL8U[@]}") ;;
    *) log "ERROR: Unknown PATCH_TYPE=${PATCH_TYPE}"; exit 1 ;;
  esac

  log ""
  log "====== PROFILE: ${LABEL} (${CFG_NAME}, ${PATCH_TYPE}) ======"

  # ---- Restore Scala source files to clean state before each profile ----
  cp "${CUSTOM_CONFIGS}.orig.bak"   "$CUSTOM_CONFIGS"
  cp "${SIMPLE_MUL}.orig.bak"       "$SIMPLE_MUL"
  cp "${SIMPLE_FLOAT_MUL}.orig.bak" "$SIMPLE_FLOAT_MUL"

  # ---- Patch CustomConfigs.scala for this profile ----
  patch_custom_configs "$CFG_NAME"

  # ---- Patch Scala multiplier config for this profile (once per profile) ----
  case "$PATCH_TYPE" in
    INT8)              patch_simple_mul_int8 ;;
    INT6_32|INT6_16)   patch_simple_mul_int6 ;;
    FP16)              patch_simple_float_mul_for_fp16 ;;
    BF16)              patch_simple_float_mul_for_bf16 ;;
    FP8)               patch_simple_float_mul_for_fp8 ;;
    FP12)              patch_simple_float_mul_for_fp12 ;;
  esac

  # ---- Iterate over multipliers ----
  for MUL_NAME in "${MULTIPLIERS[@]}"; do

    # Filter to selected multiplier if specified
    if [[ -n "$FILTER_MUL" && "$MUL_NAME" != "$FILTER_MUL" ]]; then
      continue
    fi

    TOTAL=$((TOTAL + 1))
    OUT_SUBDIR="${OUTPUT_DIR}/${LABEL}_${MUL_NAME}"
    BUILD_LOG="${LOG_DIR}/${LABEL}_${MUL_NAME}.log"

    log "  -- [${MUL_NAME}] → ${LABEL}_${MUL_NAME}"

    # Skip if already done
    if [[ "$FORCE" == false && -d "${OUT_SUBDIR}/gen-collateral" ]]; then
      log "  Output exists. Skipping. (Use --force to rebuild)"
      SKIPPED=$((SKIPPED + 1))
      continue
    fi

    # ---- Find approximate multiplier source file ----
    case "$PATCH_TYPE" in
      INT8|INT6_32|INT6_16)
        APPROX_SRC=$(find_signed_mul_file "$MUL_NAME") || {
          log "  ERROR: ${MUL_NAME}.v not found in 8x8_signed pareto dirs. Skipping."
          SKIPPED=$((SKIPPED + 1)); continue
        } ;;
      FP16)
        APPROX_SRC=$(find_unsigned11_mul_file "$MUL_NAME") || {
          log "  ERROR: ${MUL_NAME}.v not found in 11x11_unsigned pareto dirs. Skipping."
          SKIPPED=$((SKIPPED + 1)); continue
        } ;;
      BF16|FP8|FP12)
        APPROX_SRC=$(find_unsigned8_mul_file "$MUL_NAME") || {
          log "  ERROR: ${MUL_NAME}.v not found in 8x8_unsigned pareto dirs. Skipping."
          SKIPPED=$((SKIPPED + 1)); continue
        } ;;
    esac
    log "    Source: $APPROX_SRC"

    # ---- Generate Verilog BB wrapper ----
    case "$PATCH_TYPE" in
      INT8)
        generate_int8_wrapper "$MUL_NAME" "$APPROX_SRC" "$VERILOG_MUL_SRC"
        log "    Generated VerilogMul.v (INT8, 8×8 passthrough)"
        ;;
      INT6_32|INT6_16)
        generate_int6_wrapper "$MUL_NAME" "$APPROX_SRC" "$VERILOG_MUL_SRC" 6
        log "    Generated VerilogMul.v (INT6, 8-to-6-bit truncation)"
        ;;
      FP16)
        generate_fp16_wrapper "$MUL_NAME" "$APPROX_SRC" "$FLOAT_MUL_SRC"
        log "    Generated VerilogFloatMantissaMul.v (SIGSZ=11)"
        ;;
      BF16)
        generate_uint8_wrapper "$MUL_NAME" "$APPROX_SRC" "$UINT8_MUL_SRC" \
          "BF16 sigWidth=8 exact fit for 8×8 BB. Used via IntVerilogFloatMul (useIntVerilog=true)."
        log "    Generated VerilogUnsignedMul8.v (BF16, exact fit)"
        ;;
      FP8)
        generate_uint8_wrapper "$MUL_NAME" "$APPROX_SRC" "$UINT8_MUL_SRC" \
          "FP8 E4M3 sigWidth=4, zero-extended to 8 bits in Chisel before entering this BB."
        log "    Generated VerilogUnsignedMul8.v (FP8, zero-extended)"
        ;;
      FP12)
        generate_fp12_wrapper "$MUL_NAME" "$APPROX_SRC" "$FLOAT_MUL_SRC"
        log "    Generated VerilogFloatMantissaMul.v (SIGSZ=7, FP12 zero-ext)"
        ;;
    esac

    # Optional syntax check
    if command -v iverilog >/dev/null 2>&1; then
      local_verilog_file=""
      case "$PATCH_TYPE" in
        INT8|INT6_32|INT6_16) local_verilog_file="$VERILOG_MUL_SRC" ;;
        FP16|FP12)             local_verilog_file="$FLOAT_MUL_SRC" ;;
        BF16|FP8)              local_verilog_file="$UINT8_MUL_SRC" ;;
      esac
      iverilog -t null "$local_verilog_file" 2>/dev/null \
        && log "    Verilog syntax check: OK" \
        || log "    WARNING: Verilog syntax check failed"
    fi

    # ---- Dry run: print and skip build ----
    if [[ "$DRY_RUN" == true ]]; then
      log "    [DRY-RUN] Wrapper generated. Would run: make verilog CONFIG=${CONFIG} -j$(nproc)"
      log "    [DRY-RUN] Would copy gen-collateral → ${OUT_SUBDIR}/"
      SUCCEEDED=$((SUCCEEDED + 1))
      continue
    fi

    # ---- Run make verilog ----
    BUILD_START=$(date +%s)
    log "    Starting: make verilog CONFIG=${CONFIG} ..."
    set +e
    (cd "$SIM_DIR" && make verilog CONFIG="$CONFIG" -j$(nproc)) >> "$BUILD_LOG" 2>&1
    BUILD_RC=$?
    set -e
    BUILD_END=$(date +%s)
    ELAPSED=$((BUILD_END - BUILD_START))
    BUILD_START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
    BUILD_END_FMT=$(date -d "@$BUILD_END" '+%Y-%m-%d %H:%M:%S')

    if [[ $BUILD_RC -eq 0 ]]; then
      log "    Build SUCCEEDED (${ELAPSED}s)"
      echo "${LABEL},${MUL_NAME},SUCCESS,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED}" >> "$TIMING_CSV"

      # Verify gen-collateral exists
      if [[ ! -d "$GEN_COLLATERAL_DIR" ]]; then
        log "    WARNING: gen-collateral dir not found after build"
        FAILED=$((FAILED + 1)); continue
      fi

      # Copy gen-collateral to output
      mkdir -p "$OUT_SUBDIR"
      cp -r "$GEN_COLLATERAL_DIR" "${OUT_SUBDIR}/gen-collateral"
      log "    Saved: ${OUT_SUBDIR}/gen-collateral/"

      # Also copy supporting files for ASIC reference
      [[ -f "${GEN_SRC_DIR}/sim_files.common.f" ]] && \
        cp "${GEN_SRC_DIR}/sim_files.common.f" "${OUT_SUBDIR}/"
      ls "${GEN_SRC_DIR}/"*.mems.conf 1>/dev/null 2>&1 && \
        cp "${GEN_SRC_DIR}/"*.mems.conf "${OUT_SUBDIR}/" || true
      ls "${GEN_SRC_DIR}/"*.anno.json 1>/dev/null 2>&1 && \
        cp "${GEN_SRC_DIR}/"*.anno.json "${OUT_SUBDIR}/" || true

      SUCCEEDED=$((SUCCEEDED + 1))
    else
      log "    Build FAILED (${ELAPSED}s). See: $BUILD_LOG"
      log "    Last 80 lines of build log:"
      tail -80 "$BUILD_LOG" | while IFS= read -r line; do log "      $line"; done
      echo "${LABEL},${MUL_NAME},FAILED,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED}" >> "$TIMING_CSV"
      FAILED=$((FAILED + 1))
    fi

  done  # multiplier loop
done  # profile loop

# === SSD Backup =============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_asic_verilog/batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  log ""
  log "Copying to SSD: $SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup complete: $SSD_DEST"
else
  [[ "$DRY_RUN" == false ]] && log "SSD not mounted at $SSD_MOUNT — skipping backup."
fi

# === Summary ================================================================

log ""
log "================================================================"
log "BATCH ASIC VERILOG GENERATION COMPLETE"
log "  Total attempted: $TOTAL"
log "  Succeeded:       $SUCCEEDED"
log "  Failed:          $FAILED"
log "  Skipped:         $SKIPPED"
log "  Output:          $OUTPUT_DIR"
log "  Timing CSV:      $TIMING_CSV"
log "================================================================"

if [[ "$DRY_RUN" == false && $SUCCEEDED -gt 0 ]]; then
  echo ""
  echo "Output directories (${SUCCEEDED} gen-collateral sets):"
  ls -d "${OUTPUT_DIR}"/*/gen-collateral 2>/dev/null | head -20 || echo "  (none)"
  echo ""
  echo "Timing summary:"
  column -t -s',' "$TIMING_CSV" 2>/dev/null | head -20 || cat "$TIMING_CSV" | head -20
fi
