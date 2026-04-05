#!/bin/bash
# ===========================================================================
# Batch Approximate FP16-mul × FP32-accum Bitstream Generation (INT12u path)
# for Gemmini on Genesys2
# ===========================================================================
# Renamed/improved version of batch_approx_uint12_fp16_fp32_bitstream.sh.
# Float format : FP16 input/weight  (expWidth=5, sigWidth=11)
#              × FP32 accumulation  (expWidth=8, sigWidth=24)
# Multiplier   : INT12u unsigned 12×12 → VerilogUnsignedMul12 BlackBox
#                (useIntVerilog=true)
# Gemmini cfg  : smallFP16GemminiV  (4×4 mesh, WS dataflow)
#
# FP16 sigWidth=11 is zero-extended to 12 bits on the Chisel side before
# entering this BlackBox; only the lower 2×11=22 product bits are used.
#
# Iterates over 5 EvoApproxLib INT12u unsigned approximate multipliers,
# selected at equally-spaced positions (1,3,5,7,9 of 10 unique designs,
# ranked best→worst accuracy by MAE Pareto-front analysis):
#
#   pos  1: mul12u_332  (exact baseline,   MAE%=0.00%)
#   pos  3: mul12u_2BS  (low error,        MAE%=0.000025%)
#   pos  5: mul12u_2BX  (mid error,        MAE%=0.0011%)
#   pos  7: mul12u_2DA  (mid-high error,   MAE%=0.073%)
#   pos  9: mul12u_2JV  (high error,       MAE%=2.72%)
#
# Each 12×12-unsigned multiplier is used as the mantissa multiplier inside
# FP16 (expWidth=5, sigWidth=11) multiplication, with FP32 (expWidth=8,
# sigWidth=24) accumulation.  FP16 sigWidth=11 is zero-extended to 12 bits
# on the Chisel side; only the lower 2×11=22 product bits are used.
#
# Multiplier path: IntVerilogFloatMul via VerilogUnsignedMul12.v BlackBox
#
# Usage:
#   ./batch_approx_fp16mul_fp32accum_int12u_bitstream.sh              # build all (skip already built)
#   ./batch_approx_fp16mul_fp32accum_int12u_bitstream.sh --force      # rebuild everything
#   ./batch_approx_fp16mul_fp32accum_int12u_bitstream.sh --dry-run    # generate wrappers only, no build
#   ./batch_approx_fp16mul_fp32accum_int12u_bitstream.sh --dry-run mul12u_332  # dry-run one multiplier
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketGENESYS2Config"
PBUS_CLK=35000000  # matches WithFPGAFrequency(35)

# Key paths
UINT12_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogUnsignedMul12.v"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
FPGA_DIR="${CHIPYARD_ROOT}/fpga"
OUTPUT_DIR="${CHIPYARD_ROOT}/fpga/approx_fp16mul_fp32accum_int12u_bitstreams"
LOG_DIR="${OUTPUT_DIR}/logs"
GENERATED_DIR="${FPGA_DIR}/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.${CONFIG}"

# Pareto directories (12×12 unsigned) — search order for find_approx_mul_file
PARETO_BASE="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/12x12_unsigned"
PARETO_DIRS=(
  "${PARETO_BASE}/pareto_pwr_mae"
  "${PARETO_BASE}/pareto_pwr_mre"
  "${PARETO_BASE}/pareto_pwr_mse"
  "${PARETO_BASE}/pareto_pwr_wce"
  "${PARETO_BASE}/pareto_pwr_ep"
)

# 5 INT12u unsigned multipliers at equally-spaced positions (1,3,5,7,9 of 10)
# ordered best → worst accuracy (based on MAE Pareto-front analysis)
MULTIPLIERS=(
  mul12u_332   # pos  1: exact baseline                 MAE%=0.00%
  mul12u_2BS   # pos  3: low error                      MAE%=0.000025%
  mul12u_2BX   # pos  5: mid error                      MAE%=0.0011%
  mul12u_2DA   # pos  7: mid-high error                 MAE%=0.073%
  mul12u_2JV   # pos  9: high error                     MAE%=2.72%
)

# SSD backup mount point
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === Parse arguments ========================================================
FORCE=false
DRY_RUN=false
SINGLE_MUL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)    FORCE=true; shift ;;
    --dry-run)  DRY_RUN=true; shift ;;
    mul12u_*)   SINGLE_MUL="$1"; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [mul12u_XXXX]"
      echo "  --force        Rebuild even if bitstream already exists"
      echo "  --dry-run      Generate wrappers only, do not build"
      echo "  mul12u_XXXX    Build only this specific multiplier"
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
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_fp16mul_fp32accum_int12u_build.log"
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

# Generates a self-contained VerilogUnsignedMul12.v that embeds the selected
# approximate multiplier as the inner circuit.
#
# The source pareto .v file already contains:
#   - The inner mul12u_XXX module definition
#   - PDKGENHAX1 and PDKGENFAX1 primitive definitions (at the bottom)
# We append the outer VerilogUnsignedMul12 wrapper that instantiates it.
generate_uint12_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"

  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogUnsignedMul12 wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_approx_fp16mul_fp32accum_int12u_bitstream.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// Used as the 12×12 unsigned mantissa multiplier in FP16 (sigWidth=11)
// floating-point multiplication via IntVerilogFloatMul (useIntVerilog=true).
// The Chisel side zero-extends both 11-bit significands to 12 bits before
// entering this BlackBox, and extracts only the lower 2×11=22 product bits.
// ============================================================================

// ==== Approximate multiplier definition (includes PDK primitives) ====
$(cat "$approx_src")
// ==== End approximate multiplier definition ====

// ==== VerilogUnsignedMul12 wrapper (matches Chisel BlackBox interface) ====
// FP16 (sigWidth=11) uses 12×12 BB with zero-extension.
// Chisel side zero-extends 11-bit significands to 12 bits before entering.
// Only the lower 2×11=22 product bits are used.
module VerilogUnsignedMul12 (
  input  [11:0] a,
  input  [11:0] b,
  output [23:0] result
);
  ${mul_name} approx_inst (.A(a), .B(b), .O(result));
endmodule
WRAPPER_EOF
}

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
  if [[ -f "${UINT12_MUL_SRC}.orig.bak" ]]; then
    cp "${UINT12_MUL_SRC}.orig.bak" "$UINT12_MUL_SRC"
    rm "${UINT12_MUL_SRC}.orig.bak"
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

[[ -f "$UINT12_MUL_SRC" ]]    || { echo "ERROR: VerilogUnsignedMul12.v not found at $UINT12_MUL_SRC"; exit 1; }
[[ -f "$SIMPLE_FLOAT_MUL" ]]  || { echo "ERROR: SimpleFloatMul.scala not found at $SIMPLE_FLOAT_MUL"; exit 1; }
[[ -f "$CUSTOM_CONFIGS" ]]    || { echo "ERROR: CustomConfigs.scala not found at $CUSTOM_CONFIGS"; exit 1; }
[[ -d "$PARETO_BASE" ]]       || { echo "ERROR: 12x12_unsigned directory not found at $PARETO_BASE"; exit 1; }

# Verify the required Gemmini config exists before starting any builds
grep -q 'smallFP16GemminiV' "$CUSTOM_CONFIGS" || {
  echo "ERROR: 'smallFP16GemminiV' not found in CustomConfigs.scala."
  echo "       Add the config definition before running this script."
  exit 1
}

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

# CSV timing file
TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "multiplier,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "Batch FP16-mul × FP32-accum Bitstream Generation (INT12u path)"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG (customConfig=smallFP16GemminiV)"
log "  FP mul:        FP16 (expWidth=5, sigWidth=11)"
log "  FP accum:      FP32 (expWidth=8, sigWidth=24)"
log "  Mul path:      IntVerilogFloatMul → VerilogUnsignedMul12 (12×12 BB)"
log "  Zero-ext:      sigWidth=11 → padded to 12 bits in Chisel"
log "  Multipliers:   ${#MULTIPLIERS[@]} INT12u unsigned"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "================================================================"

# Check disk space
AVAIL_GB=$(df --output=avail -BG "$FPGA_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 20 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Recommend at least 20GB for builds."
fi

# === Backup originals =======================================================

cp "$UINT12_MUL_SRC"   "${UINT12_MUL_SRC}.orig.bak"
cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
log "Backed up VerilogUnsignedMul12.v, SimpleFloatMul.scala, CustomConfigs.scala"

# === One-time: patch SimpleFloatMul.scala ===================================
# Enable the unsigned integer Verilog-BB path (IntVerilogFloatMul).
# Required flags: useHardfloat=false, useIntVerilog=true
# FP16: expWidth=5, sigWidth=11, k=11

if grep -q 'val useHardfloat: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useHardfloat: Boolean = true/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useHardfloat = false"
elif grep -q 'val useHardfloat: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useHardfloat = false"
else
  log "ERROR: Could not find 'val useHardfloat: Boolean' in SimpleFloatMul.scala"
  exit 1
fi

if grep -q 'val useIntVerilog: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useIntVerilog: Boolean = false/val useIntVerilog: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useIntVerilog = true"
elif grep -q 'val useIntVerilog: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useIntVerilog = true"
else
  log "ERROR: Could not find 'val useIntVerilog: Boolean' in SimpleFloatMul.scala"
  exit 1
fi

# Safety check: ensure useVerilogMantissa is false (Option 3, not Option 4)
if grep -q 'val useVerilogMantissa: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useVerilogMantissa: Boolean = true/val useVerilogMantissa: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useVerilogMantissa = false (forced to Option 3 path)"
fi

# Safety check: ensure useMBM is false
if grep -q 'val useMBM: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useMBM: Boolean = true/val useMBM: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useMBM = false"
fi

# Set expWidth=5 (FP16)
sed -i -E 's/(val expWidth: Int\s*=\s*)[0-9]+/\15/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: expWidth = 5"

# Set sigWidth=11 (FP16; auto-selects 12×12 BB since 11 <= 12)
sed -i -E 's/(val sigWidth: Int\s*=\s*)[0-9]+/\111/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: sigWidth = 11"

# Set k=11
sed -i -E 's/(val k: Int\s*=\s*)[0-9]+/\111/' "$SIMPLE_FLOAT_MUL"
log "Patched SimpleFloatMul.scala: k = 11"

# === One-time: patch CustomConfigs.scala ====================================
# Use anchor to avoid mangling commented-out alternatives

log "Patching CustomConfigs.scala: customConfig → smallFP16GemminiV"
sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = smallFP16GemminiV/' "$CUSTOM_CONFIGS"
grep -q 'val customConfig = smallFP16GemminiV' "$CUSTOM_CONFIGS" || {
  log "ERROR: Failed to set customConfig to smallFP16GemminiV in CustomConfigs.scala"
  exit 1
}
log "Patched CustomConfigs.scala: customConfig = smallFP16GemminiV"

# === Environment setup (skip for dry-run) ===================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing environment..."
  cd "$CHIPYARD_ROOT"
  set +u
  source env.sh
  set -u

  # Source Vivado
  if [[ -f /tools/Xilinx/Vivado/2021.2/settings64.sh ]]; then
    source /tools/Xilinx/Vivado/2021.2/settings64.sh
  else
    log "WARNING: Vivado settings64.sh not found at expected path"
    command -v vivado >/dev/null 2>&1 || { log "ERROR: vivado not in PATH"; exit 1; }
  fi

  # Build sdboot once
  log "Building sdboot (one-time)..."
  cd "${CHIPYARD_ROOT}/fpga/src/main/resources/genesys2/sdboot"
  make clean
  make PBUS_CLK=$PBUS_CLK
  log "sdboot build complete."
fi

# === Main build loop ========================================================

TOTAL=${#MULTIPLIERS[@]}
SUCCEEDED=0
FAILED=0
SKIPPED=0

for i in "${!MULTIPLIERS[@]}"; do
  MUL_NAME="${MULTIPLIERS[$i]}"
  MUL_IDX=$((i + 1))
  BUILD_LOG="${LOG_DIR}/${MUL_NAME}_build.log"

  log "========== [$MUL_IDX/$TOTAL] ${MUL_NAME} =========="

  # Skip if already built (resume support)
  if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${MUL_NAME}.bit" ]]; then
    log "  Bitstream already exists. Skipping. (Use --force to rebuild)"
    SKIPPED=$((SKIPPED + 1))
    continue
  fi

  # Find the approximate multiplier source file
  APPROX_SRC=$(find_approx_mul_file "$MUL_NAME") || {
    log "  ERROR: Could not find ${MUL_NAME}.v in any Pareto directory. Skipping."
    SKIPPED=$((SKIPPED + 1))
    continue
  }
  log "  Source: $APPROX_SRC"

  # Generate the combined VerilogUnsignedMul12.v wrapper
  generate_uint12_wrapper "$MUL_NAME" "$APPROX_SRC" "$UINT12_MUL_SRC"
  log "  Generated VerilogUnsignedMul12.v (12×12 unsigned, FP16 sigWidth=11)"

  # Optionally verify syntax with iverilog
  if command -v iverilog >/dev/null 2>&1; then
    if iverilog -t null "$UINT12_MUL_SRC" 2>/dev/null; then
      log "  Verilog syntax check: OK"
    else
      log "  WARNING: Verilog syntax check failed for $MUL_NAME"
    fi
  fi

  # Dry-run: show wrapper and skip build
  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Wrapper generated. Skipping build."
    echo "--- Generated VerilogUnsignedMul12.v for ${MUL_NAME} ---"
    cat "$UINT12_MUL_SRC"
    echo "--- end ---"
    SUCCEEDED=$((SUCCEEDED + 1))
    continue
  fi

  # Run the actual build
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

    # Copy bitstream
    BIT_FILE="${GENERATED_DIR}/obj/GENESYS2FPGATestHarness.bit"
    if [[ -f "$BIT_FILE" ]]; then
      cp "$BIT_FILE" "${OUTPUT_DIR}/${MUL_NAME}.bit"
      log "  Bitstream: ${OUTPUT_DIR}/${MUL_NAME}.bit"
    elif ls "${GENERATED_DIR}/obj/"*.bit 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/obj/"*.bit "${OUTPUT_DIR}/${MUL_NAME}.bit"
      log "  Bitstream: ${OUTPUT_DIR}/${MUL_NAME}.bit"
    else
      log "  WARNING: Build succeeded but .bit file not found"
      FAILED=$((FAILED + 1))
      continue
    fi

    # Copy Vivado reports
    mkdir -p "${OUTPUT_DIR}/reports/${MUL_NAME}"
    if ls "${GENERATED_DIR}/obj/"*.rpt 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/obj/"*.rpt "${OUTPUT_DIR}/reports/${MUL_NAME}/"
      log "  Reports: ${OUTPUT_DIR}/reports/${MUL_NAME}/"
    fi
    if ls "${GENERATED_DIR}/obj/"*.log 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/obj/"*.log "${OUTPUT_DIR}/reports/${MUL_NAME}/"
    fi

    # Copy DTS
    if ls "${GENERATED_DIR}/"*.dts 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/"*.dts "${OUTPUT_DIR}/${MUL_NAME}.dts"
    fi

    # Compile DTB if dtc is available
    if command -v dtc >/dev/null 2>&1 && [[ -f "${OUTPUT_DIR}/${MUL_NAME}.dts" ]]; then
      dtc -I dts -O dtb -o "${OUTPUT_DIR}/${MUL_NAME}.dtb" "${OUTPUT_DIR}/${MUL_NAME}.dts" 2>/dev/null || true
    fi

    # Copy DCP (design checkpoint) — saved in two locations:
    #   1. Next to .bit for quick access
    #   2. Inside reports subfolder alongside timing/utilization reports
    if ls "${GENERATED_DIR}/obj/"*.dcp 1>/dev/null 2>&1; then
      cp "${GENERATED_DIR}/obj/"*.dcp "${OUTPUT_DIR}/${MUL_NAME}.dcp"
      log "  DCP: ${OUTPUT_DIR}/${MUL_NAME}.dcp"
      cp "${GENERATED_DIR}/obj/"*.dcp "${OUTPUT_DIR}/reports/${MUL_NAME}/${MUL_NAME}.dcp"
      log "  DCP (reports): ${OUTPUT_DIR}/reports/${MUL_NAME}/${MUL_NAME}.dcp"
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
  SSD_DEST="${SSD_MOUNT}/chipyard_fpga_builds/fp16mul_fp32accum_int12u_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup: $SSD_DEST"
fi

# === Summary ================================================================

log "================================================================"
log "BATCH FP16-MUL × FP32-ACCUM (INT12u) BUILD COMPLETE"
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
