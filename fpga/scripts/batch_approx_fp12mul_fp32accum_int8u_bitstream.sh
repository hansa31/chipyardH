#!/bin/bash
# ===========================================================================
# Batch Approximate FP12-mul × FP32-accum Bitstream Generation (INT8u path)
# for Gemmini on Genesys2
# ===========================================================================
# Float format : FP12 input/weight  (expWidth=5, sigWidth=7)
#              × FP32 accumulation  (expWidth=8, sigWidth=24)
# Multiplier   : INT8u unsigned 8×8 → VerilogFloatMantissaMul BlackBox
#                (useVerilogMantissa=true, SIGSZ=7 — zero-extension of MSB)
# Gemmini cfg  : smallFP12FP24GemminiV  (DIM=16: 4×4 mesh × 4×4 tiles, WS)
#                NOTE: despite the config name, accumulator is FP32 (Float(8,24))
#
# Iterates over ALL 37 unique EvoApproxLib INT8u unsigned 8×8 approximate
# multipliers (deduplicated across all 5 Pareto-front sets: pwr_mae, pwr_mre,
# pwr_mse, pwr_wce, pwr_ep). Ordered approximately best→worst by MAE.
#
# FP12 sigWidth=7 mantissa: 7-bit inputs zero-extended to 8 bits (MSB=0),
# output bits [13:0] form the 14-bit product (O[15:14]==2'b00 guaranteed).
# Requires DIM=16 (tileRows=4, tileColumns=4) for valid I_TILE_BYTE_WIDTH.
# sp_capacity=48KB (not 64KB): sp_bank_entries=48*8192/768=512=2^9 ✓
#
# Usage:
#   ./batch_approx_fp12mul_fp32accum_int8u_bitstream.sh              # build all
#   ./batch_approx_fp12mul_fp32accum_int8u_bitstream.sh --force      # rebuild
#   ./batch_approx_fp12mul_fp32accum_int8u_bitstream.sh --dry-run    # wrappers only
#   ./batch_approx_fp12mul_fp32accum_int8u_bitstream.sh mul8u_1JJQ   # one multiplier
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketGENESYS2Config"
PBUS_CLK=35000000  # matches WithFPGAFrequency(35)

# Key paths
FLOAT_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogFloatMantissaMul.v"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
FPGA_DIR="${CHIPYARD_ROOT}/fpga"
OUTPUT_DIR="${CHIPYARD_ROOT}/fpga/approx_fp12mul_fp32accum_int8u_bitstreams"
LOG_DIR="${OUTPUT_DIR}/logs"
GENERATED_DIR="${FPGA_DIR}/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.${CONFIG}"

# Pareto directories (8×8 unsigned — used as 7×7 via zero-extension)
PARETO_BASE="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/8x8_unsigned"
PARETO_DIRS=(
  "${PARETO_BASE}/pareto_pwr_mae"
  "${PARETO_BASE}/pareto_pwr_mre"
  "${PARETO_BASE}/pareto_pwr_mse"
  "${PARETO_BASE}/pareto_pwr_wce"
  "${PARETO_BASE}/pareto_pwr_ep"
)

# All 37 unique INT8u unsigned 8×8 multipliers (deduplicated from all 5 Pareto sets)
# Used as 7-bit mantissa multipliers for FP12 (sigWidth=7) via zero-extension
MULTIPLIERS=(
  # ---- From pareto_pwr_mae (best MAE Pareto front) ----
  mul8u_1JJQ   # exact baseline  MAE%=0.00%
  mul8u_4X5    # low error       MAE%=0.0014%
  mul8u_DG8
  mul8u_L93
  mul8u_GTR
  mul8u_17MJ
  mul8u_ZB3
  mul8u_18UH
  mul8u_TD3    # high error      MAE%=24.81%
  # ---- From pareto_pwr_mre (new designs not in mae) ----
  mul8u_R36
  mul8u_2NDH
  mul8u_12YX
  mul8u_ZDF
  mul8u_XFM
  # ---- From pareto_pwr_mse (new designs not in mae/mre) ----
  mul8u_17R6
  mul8u_1SX
  mul8u_19XF
  mul8u_1A0M
  mul8u_27Y
  mul8u_C67
  mul8u_LK8
  mul8u_NLX
  # ---- From pareto_pwr_wce (new designs not in above) ----
  mul8u_0AB
  mul8u_17C8
  mul8u_17MN
  mul8u_197B
  mul8u_2V0
  mul8u_R92
  mul8u_T83
  # ---- From pareto_pwr_ep (new designs not in above) ----
  mul8u_12KA
  mul8u_1DMU
  mul8u_4TF
  mul8u_874
  mul8u_8U3
  mul8u_BG1
  mul8u_GJM
  mul8u_Z9D
)

# SSD backup mount point
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === Parse arguments ========================================================
FORCE=false
DRY_RUN=false
SINGLE_MUL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)   FORCE=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    mul8u_*)   SINGLE_MUL="$1"; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [mul8u_XXXX]"
      echo "  --force       Rebuild even if bitstream already exists"
      echo "  --dry-run     Generate wrappers only, do not build"
      echo "  mul8u_XXXX    Build only this specific multiplier"
      exit 0
      ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

if [[ -n "$SINGLE_MUL" ]]; then
  MULTIPLIERS=("$SINGLE_MUL")
fi

# === Helper functions =======================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_fp12mul_fp32accum_int8u_build.log"
}

find_approx_mul_file() {
  local mul_name="$1"
  for dir in "${PARETO_DIRS[@]}"; do
    local candidate="${dir}/${mul_name}.v"
    if [[ -f "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

generate_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"

  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogFloatMantissaMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_approx_fp12mul_fp32accum_int8u_bitstream.sh
//   on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// FP12 (expWidth=5, sigWidth=7) mantissa multiplication:
//   - The mul8u (8×8→16) multiplier is used as a 7×7→14 multiplier.
//   - 7-bit significand inputs are zero-extended to 8 bits (MSB forced 0).
//   - Output bits [13:0] form the 14-bit unsigned product (O[15:14]==2'b00
//     because both input MSBs are zero, so no information is lost).
// ============================================================================

// ==== Approximate multiplier definition ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogFloatMantissaMul wrapper (matches Chisel BlackBox interface) ====
// Unsigned 7-bit × 7-bit → 14-bit product for FP12 (sigWidth=7) mantissa mul.
// Implemented via an 8×8-unsigned EvoApproxLib module with zero-extended MSB.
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

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
  if [[ -f "${FLOAT_MUL_SRC}.orig.bak" ]]; then
    cp "${FLOAT_MUL_SRC}.orig.bak" "$FLOAT_MUL_SRC"
    rm "${FLOAT_MUL_SRC}.orig.bak"
  fi
  if [[ -f "${SIMPLE_FLOAT_MUL}.orig.bak" ]]; then
    cp "${SIMPLE_FLOAT_MUL}.orig.bak" "$SIMPLE_FLOAT_MUL"
    rm "${SIMPLE_FLOAT_MUL}.orig.bak"
  fi
  if [[ -f "${CUSTOM_CONFIGS}.orig.bak" ]]; then
    cp "${CUSTOM_CONFIGS}.orig.bak" "$CUSTOM_CONFIGS"
    rm "${CUSTOM_CONFIGS}.orig.bak"
  fi
  log "Original files restored."
}

trap cleanup EXIT SIGINT SIGTERM

# === Pre-flight checks ======================================================

[[ -f "$FLOAT_MUL_SRC" ]]     || { echo "ERROR: VerilogFloatMantissaMul.v not found at $FLOAT_MUL_SRC"; exit 1; }
[[ -f "$SIMPLE_FLOAT_MUL" ]]  || { echo "ERROR: SimpleFloatMul.scala not found at $SIMPLE_FLOAT_MUL"; exit 1; }
[[ -f "$CUSTOM_CONFIGS" ]]    || { echo "ERROR: CustomConfigs.scala not found at $CUSTOM_CONFIGS"; exit 1; }
[[ -d "$PARETO_BASE" ]]       || { echo "ERROR: 8x8_unsigned directory not found at $PARETO_BASE"; exit 1; }

grep -q 'smallFP12FP24GemminiV' "$CUSTOM_CONFIGS" || {
  echo "ERROR: 'smallFP12FP24GemminiV' not defined in CustomConfigs.scala"
  exit 1
}

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "multiplier,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "Batch FP12-mul × FP32-accum Bitstream Generation (INT8u path)"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG (customConfig=smallFP12FP24GemminiV)"
log "  FP mul:        FP12 (expWidth=5, sigWidth=7)"
log "  FP accum:      FP32 (expWidth=8, sigWidth=24)"
log "  Mul path:      VerilogFloatMantissaMul (SIGSZ=7, zero-ext 8×8 BB)"
log "  Zero-ext:      7-bit sig → A[7]=B[7]=0, result[13:0] used"
log "  Mesh:          DIM=16 (4×4 mesh × 4×4 tiles)"
log "  Multipliers:   ${#MULTIPLIERS[@]} INT8u unsigned"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "================================================================"

AVAIL_GB=$(df --output=avail -BG "$FPGA_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 20 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Recommend at least 20GB for builds."
fi

# === Backup originals =======================================================

cp "$FLOAT_MUL_SRC"    "${FLOAT_MUL_SRC}.orig.bak"
cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
log "Backed up VerilogFloatMantissaMul.v, SimpleFloatMul.scala, CustomConfigs.scala"

# === One-time: patch SimpleFloatMul.scala ===================================
# FP12: useHardfloat=false, useVerilogMantissa=true, sigWidth=7, expWidth=5

if grep -q 'val useHardfloat: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useHardfloat: Boolean = true/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useHardfloat = false"
elif grep -q 'val useHardfloat: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useHardfloat = false"
else
  log "ERROR: Could not find 'val useHardfloat: Boolean' in SimpleFloatMul.scala"; exit 1
fi

if grep -q 'val useVerilogMantissa: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useVerilogMantissa: Boolean = false/val useVerilogMantissa: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useVerilogMantissa = true"
elif grep -q 'val useVerilogMantissa: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useVerilogMantissa = true"
else
  log "ERROR: Could not find 'val useVerilogMantissa: Boolean' in SimpleFloatMul.scala"; exit 1
fi

# Safety: ensure useIntVerilog is false (VerilogMantissa path, not IntVerilog)
if grep -q 'val useIntVerilog: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useIntVerilog: Boolean = true/val useIntVerilog: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useIntVerilog = false"
fi

# Set expWidth=5, sigWidth=7 for FP12 (Float(5,7): exp=5, sig=7)
sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\15/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: expWidth = 5"

sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\17/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: sigWidth = 7"

sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\17/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: k = 7"

# === One-time: patch CustomConfigs.scala ====================================
# Anchor to avoid mangling commented-out alternatives

log "Patching CustomConfigs.scala: customConfig → smallFP12FP24GemminiV"
sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = smallFP12FP24GemminiV/' "$CUSTOM_CONFIGS"
grep -q 'val customConfig = smallFP12FP24GemminiV' "$CUSTOM_CONFIGS" || {
  log "ERROR: Failed to set customConfig to smallFP12FP24GemminiV"; exit 1
}
log "Patched CustomConfigs.scala: customConfig = smallFP12FP24GemminiV"

# === Environment setup (skip for dry-run) ===================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing environment..."
  cd "$CHIPYARD_ROOT"
  set +u; source env.sh; set -u

  if [[ -f /tools/Xilinx/Vivado/2021.2/settings64.sh ]]; then
    source /tools/Xilinx/Vivado/2021.2/settings64.sh
  else
    log "WARNING: Vivado settings64.sh not found at expected path"
    command -v vivado >/dev/null 2>&1 || { log "ERROR: vivado not in PATH"; exit 1; }
  fi

  log "Building sdboot (one-time)..."
  cd "${CHIPYARD_ROOT}/fpga/src/main/resources/genesys2/sdboot"
  make clean && make PBUS_CLK=$PBUS_CLK
  log "sdboot build complete."
fi

# === Main build loop ========================================================

TOTAL=${#MULTIPLIERS[@]}
SUCCEEDED=0; FAILED=0; SKIPPED=0

for i in "${!MULTIPLIERS[@]}"; do
  MUL_NAME="${MULTIPLIERS[$i]}"
  MUL_IDX=$((i + 1))
  BUILD_LOG="${LOG_DIR}/${MUL_NAME}_build.log"

  log "========== [$MUL_IDX/$TOTAL] ${MUL_NAME} =========="

  if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${MUL_NAME}.bit" ]]; then
    log "  Bitstream already exists. Skipping. (Use --force to rebuild)"
    SKIPPED=$((SKIPPED + 1)); continue
  fi

  APPROX_SRC=$(find_approx_mul_file "$MUL_NAME") || {
    log "  ERROR: Could not find ${MUL_NAME}.v in any Pareto directory. Skipping."
    SKIPPED=$((SKIPPED + 1)); continue
  }
  log "  Source: $APPROX_SRC"

  generate_wrapper "$MUL_NAME" "$APPROX_SRC" "$FLOAT_MUL_SRC"
  log "  Generated VerilogFloatMantissaMul.v (SIGSZ=7, zero-ext 8×8)"

  if command -v iverilog >/dev/null 2>&1; then
    iverilog -t null "$FLOAT_MUL_SRC" 2>/dev/null \
      && log "  Verilog syntax check: OK" \
      || log "  WARNING: Verilog syntax check failed for $MUL_NAME"
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Wrapper generated. Skipping build."
    echo "--- Generated VerilogFloatMantissaMul.v for ${MUL_NAME} ---"
    cat "$FLOAT_MUL_SRC"
    echo "--- end ---"
    SUCCEEDED=$((SUCCEEDED + 1)); continue
  fi

  BUILD_START=$(date +%s)
  cd "$FPGA_DIR"
  log "  Cleaning previous build..."
  make clean >> "$BUILD_LOG" 2>&1 || true

  log "  Starting bitstream build..."
  set +e
  make SUB_PROJECT=genesys2 CONFIG="$CONFIG" bitstream -j$(nproc) >> "$BUILD_LOG" 2>&1
  BUILD_RC=$?
  set -e

  BUILD_END=$(date +%s)
  ELAPSED_SEC=$((BUILD_END - BUILD_START))
  ELAPSED_MIN=$((ELAPSED_SEC / 60))
  BUILD_START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
  BUILD_END_FMT=$(date -d "@$BUILD_END" '+%Y-%m-%d %H:%M:%S')

  if [[ $BUILD_RC -eq 0 ]]; then
    log "  Build SUCCEEDED (${ELAPSED_MIN} min)"
    echo "${MUL_NAME},SUCCESS,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

    BIT_FILE="${GENERATED_DIR}/obj/GENESYS2FPGATestHarness.bit"
    if [[ -f "$BIT_FILE" ]]; then
      cp "$BIT_FILE" "${OUTPUT_DIR}/${MUL_NAME}.bit"
    elif ls "${GENERATED_DIR}/obj/"*.bit 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/obj/"*.bit "${OUTPUT_DIR}/${MUL_NAME}.bit"
    else
      log "  WARNING: Build succeeded but .bit file not found"
      FAILED=$((FAILED + 1)); continue
    fi
    log "  Bitstream: ${OUTPUT_DIR}/${MUL_NAME}.bit"

    mkdir -p "${OUTPUT_DIR}/reports/${MUL_NAME}"
    ls "${GENERATED_DIR}/obj/"*.rpt 1>/dev/null 2>&1 && \
      cp "${GENERATED_DIR}/obj/"*.rpt "${OUTPUT_DIR}/reports/${MUL_NAME}/" && \
      log "  Reports: ${OUTPUT_DIR}/reports/${MUL_NAME}/"
    ls "${GENERATED_DIR}/obj/"*.log 1>/dev/null 2>&1 && \
      cp "${GENERATED_DIR}/obj/"*.log "${OUTPUT_DIR}/reports/${MUL_NAME}/"

    ls "${GENERATED_DIR}/"*.dts 1>/dev/null 2>&1 && \
      cp "${GENERATED_DIR}/"*.dts "${OUTPUT_DIR}/${MUL_NAME}.dts"
    command -v dtc >/dev/null 2>&1 && [[ -f "${OUTPUT_DIR}/${MUL_NAME}.dts" ]] && \
      dtc -I dts -O dtb -o "${OUTPUT_DIR}/${MUL_NAME}.dtb" "${OUTPUT_DIR}/${MUL_NAME}.dts" 2>/dev/null || true

    if [[ -f "${GENERATED_DIR}/obj/post_route.dcp" ]]; then
      cp "${GENERATED_DIR}/obj/post_route.dcp" "${OUTPUT_DIR}/${MUL_NAME}.dcp"
      cp "${GENERATED_DIR}/obj/post_route.dcp" "${OUTPUT_DIR}/reports/${MUL_NAME}/${MUL_NAME}.dcp"
      log "  DCP: ${OUTPUT_DIR}/${MUL_NAME}.dcp"
    fi

    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log "  Build FAILED (${ELAPSED_MIN} min). See: $BUILD_LOG"
    echo "${MUL_NAME},FAILED,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
    FAILED=$((FAILED + 1))
  fi
done

# === SSD backup =============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_fpga_builds/fp12mul_fp32accum_int8u_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup: $SSD_DEST"
fi

# === Summary ================================================================

log "================================================================"
log "BATCH FP12-MUL × FP32-ACCUM (INT8u) BUILD COMPLETE"
log "  Total:     $TOTAL"
log "  Succeeded: $SUCCEEDED"
log "  Failed:    $FAILED"
log "  Skipped:   $SKIPPED"
log "  Output:    $OUTPUT_DIR"
log "  Timing:    $TIMING_CSV"
log "================================================================"

if [[ "$DRY_RUN" == false ]]; then
  echo ""
  echo "Bitstreams:"
  ls -lh "$OUTPUT_DIR"/*.bit 2>/dev/null || echo "  (none)"
  echo ""
  echo "DCPs:"
  ls -lh "$OUTPUT_DIR"/*.dcp 2>/dev/null || echo "  (none)"
  echo ""
  echo "Timing results:"
  column -t -s',' "$TIMING_CSV" 2>/dev/null || cat "$TIMING_CSV"
fi
