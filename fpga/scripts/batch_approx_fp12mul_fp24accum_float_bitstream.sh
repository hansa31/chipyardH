#!/bin/bash
# ===========================================================================
# Batch Approximate FP12-mul / FP24-accum Bitstream Generation for Gemmini
# on Genesys2
# ===========================================================================
# Iterates over 5 EvoApproxLib INT8u unsigned approximate multipliers,
# selected at equally-spaced positions (1,3,5,7,9 of 9 unique designs,
# ranked best→worst accuracy by MAE Pareto-front analysis):
#
#   pos 1: mul8u_1JJQ  (exact baseline,  MAE%=0.00%)
#   pos 3: mul8u_4X5   (low error,       MAE%=0.0014%)
#   pos 5: mul8u_GTR   (mid error,       MAE%=0.045%)
#   pos 7: mul8u_18UH  (mid-high error,  MAE%=1.18%)
#   pos 9: mul8u_TD3   (high error,      MAE%=24.81%)
#
# Each 8×8-unsigned multiplier is used as a 7×7 mantissa multiplier inside
# FP12 (exp=5, mant=6, sigWidth=7) multiplication. Inputs are zero-extended
# from 7 bits to 8 bits (A[7]=B[7]=0) and O[13:0] is taken as the 14-bit
# product. Accumulation is in FP24 (exp=7, mant=16, sigWidth=17).
#
# Gemmini config: smallFP12FP24GemminiV  (4×4 mesh, WS dataflow)
# NOTE: smallFP12FP24GemminiV must be defined in CustomConfigs.scala before
#       running this script.
#
# Usage:
#   ./batch_approx_fp12mul_fp24accum_float_bitstream.sh              # build all (skip already built)
#   ./batch_approx_fp12mul_fp24accum_float_bitstream.sh --force      # rebuild everything
#   ./batch_approx_fp12mul_fp24accum_float_bitstream.sh --dry-run    # generate wrappers only, no build
#   ./batch_approx_fp12mul_fp24accum_float_bitstream.sh --dry-run mul8u_1JJQ  # dry-run one multiplier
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
OUTPUT_DIR="${CHIPYARD_ROOT}/fpga/approx_fp12mul_fp24accum_bitstreams"
LOG_DIR="${OUTPUT_DIR}/logs"
GENERATED_DIR="${FPGA_DIR}/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.${CONFIG}"

# Pareto directories (search order): all five INT8u unsigned sets
# These 8x8 unsigned multipliers are used as 7x7 via zero-extension of MSB.
PARETO_BASE="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/8x8_unsigned"
PARETO_DIRS=(
  "${PARETO_BASE}/pareto_pwr_mae"
  "${PARETO_BASE}/pareto_pwr_mre"
  "${PARETO_BASE}/pareto_pwr_mse"
  "${PARETO_BASE}/pareto_pwr_wce"
  "${PARETO_BASE}/pareto_pwr_ep"
)

# 5 INT8u unsigned multipliers at equally-spaced positions (1,3,5,7,9 of 9)
# ordered best → worst accuracy (based on MAE Pareto-front analysis).
# Used as 7-bit mantissa multipliers for FP12 (sigWidth=7) via zero-extension.
MULTIPLIERS=(
  mul8u_1JJQ   # pos  1: exact baseline (all metrics zero)         MAE%=0.00%
  mul8u_4X5    # pos  3: low error                                  MAE%=0.0014%
  mul8u_GTR    # pos  5: mid error                                  MAE%=0.045%
  mul8u_18UH   # pos  7: mid-high error                             MAE%=1.18%
  mul8u_TD3    # pos  9: high error                                 MAE%=24.81%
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
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_fp12mul_fp24accum_build.log"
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

generate_float_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local output_file="$3"

  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogFloatMantissaMul wrapper for approximate multiplier: ${mul_name}
// Auto-generated by batch_approx_fp12mul_fp24accum_float_bitstream.sh
//   on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
//
// FP12 (exp=5, mant=6, sigWidth=7) mantissa multiplication:
//   - The mul8u (8×8→16) multiplier is used as a 7×7→14 multiplier.
//   - 7-bit significand inputs are zero-extended to 8 bits (MSB forced 0).
//   - Output bits [13:0] form the 14-bit unsigned product (O[15:14] == 2'b00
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
  input  [SIGSZ-1:0]    a,       // significand of FP operand A (with hidden bit)
  input  [SIGSZ-1:0]    b,       // significand of FP operand B (with hidden bit)
  output [2*SIGSZ-1:0]  result   // 14-bit unsigned product
);
  wire [15:0] full_product;

  // Zero-extend 7-bit inputs to 8 bits so the existing 8×8 EvoApproxLib
  // module can be used as a 7×7 multiplier (A[7]=B[7]=0 guarantees
  // O[15:14] == 2'b00 and the lower 14 bits are exactly the 7×7 product).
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

# Verify the required Gemmini config exists before starting any builds
grep -q 'smallFP12FP24GemminiV' "$CUSTOM_CONFIGS" || {
  echo "ERROR: 'smallFP12FP24GemminiV' not found in CustomConfigs.scala."
  echo "       Please define this config (FP12 inputs, FP24 accumulation)"
  echo "       before running this script."
  exit 1
}

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

# CSV timing file
TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "multiplier,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "Batch Approximate FP12-mul / FP24-accum Bitstream Generation"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG (customConfig=smallFP12FP24GemminiV)"
log "  Mul format:    FP12 input/weight (exp=5, mant=6, sigWidth=7)"
log "  Accum format:  FP24 accumulation (exp=7, mant=16, sigWidth=17)"
log "  Mul impl:      8×8-unsigned mul, zero-extended to 7-bit mantissa"
log "  Multipliers:   ${#MULTIPLIERS[@]} INT8u unsigned"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "================================================================"

# Check disk space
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
# 1. Disable hardfloat path (use custom FP multiplier)
# 2. Enable Verilog BB mantissa multiplier
# 3. Set sigWidth = 7  (FP12: 6-bit mantissa + 1 hidden bit)
# 4. Set k = 7         (Mitchell parameter matches sigWidth)
# expWidth = 5 is unchanged (FP12 shares the same exponent width as FP16)

if grep -q 'val useHardfloat: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useHardfloat: Boolean = true/val useHardfloat: Boolean = false/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useHardfloat = false"
elif grep -q 'val useHardfloat: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useHardfloat = false"
else
  log "ERROR: Could not find 'val useHardfloat: Boolean' in SimpleFloatMul.scala"
  exit 1
fi

if grep -q 'val useVerilogMantissa: Boolean = false' "$SIMPLE_FLOAT_MUL"; then
  sed -i 's/val useVerilogMantissa: Boolean = false/val useVerilogMantissa: Boolean = true/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: useVerilogMantissa = true"
elif grep -q 'val useVerilogMantissa: Boolean = true' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has useVerilogMantissa = true"
else
  log "ERROR: Could not find 'val useVerilogMantissa: Boolean' in SimpleFloatMul.scala"
  exit 1
fi

# Patch sigWidth: 11 → 7  (FP16 sigWidth → FP12 sigWidth)
if grep -qE 'val sigWidth: Int\s*=\s*11' "$SIMPLE_FLOAT_MUL"; then
  sed -i -E 's/(val sigWidth: Int\s*=\s*)11/\17/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: sigWidth = 7"
elif grep -qE 'val sigWidth: Int\s*=\s*7' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has sigWidth = 7"
else
  log "ERROR: Could not find 'val sigWidth: Int' in SimpleFloatMul.scala"
  exit 1
fi

# Patch k: 11 → 7  (Mitchell parameter)
if grep -qE 'val k: Int\s*=\s*11' "$SIMPLE_FLOAT_MUL"; then
  sed -i -E 's/(val k: Int\s*=\s*)11/\17/' "$SIMPLE_FLOAT_MUL"
  log "Patched SimpleFloatMul.scala: k = 7"
elif grep -qE 'val k: Int\s*=\s*7' "$SIMPLE_FLOAT_MUL"; then
  log "SimpleFloatMul.scala already has k = 7"
else
  log "WARNING: Could not find 'val k: Int' in SimpleFloatMul.scala – skipping k patch"
fi

# === One-time: patch CustomConfigs.scala ====================================
# Switch active customConfig to smallFP12FP24GemminiV
# Uses a wildcard sed so it works regardless of which config is currently active
# (important if a previous script run was interrupted before cleanup restored the file).

log "Patching CustomConfigs.scala: customConfig → smallFP12FP24GemminiV"
sed -i 's/val customConfig = .*/val customConfig = smallFP12FP24GemminiV/' "$CUSTOM_CONFIGS"
if ! grep -q 'val customConfig = smallFP12FP24GemminiV' "$CUSTOM_CONFIGS"; then
  log "ERROR: Failed to set customConfig to smallFP12FP24GemminiV in CustomConfigs.scala"
  exit 1
fi
log "Patched CustomConfigs.scala: customConfig = smallFP12FP24GemminiV"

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

  # Generate the combined VerilogFloatMantissaMul.v wrapper
  generate_float_wrapper "$MUL_NAME" "$APPROX_SRC" "$FLOAT_MUL_SRC"
  log "  Generated wrapper VerilogFloatMantissaMul.v (SIGSZ=7, zero-ext 8×8 mul)"

  # Optionally verify syntax with iverilog
  if command -v iverilog >/dev/null 2>&1; then
    if iverilog -t null "$FLOAT_MUL_SRC" 2>/dev/null; then
      log "  Verilog syntax check: OK"
    else
      log "  WARNING: Verilog syntax check failed for $MUL_NAME"
    fi
  fi

  # Dry-run: show wrapper and skip build
  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Wrapper generated. Skipping build."
    echo "--- Generated VerilogFloatMantissaMul.v for ${MUL_NAME} ---"
    cat "$FLOAT_MUL_SRC"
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
  SSD_DEST="${SSD_MOUNT}/chipyard_fpga_builds/approx_fp12mul_fp24accum_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup: $SSD_DEST"
fi

# === Summary ================================================================

log "================================================================"
log "BATCH FP12-MUL / FP24-ACCUM BUILD COMPLETE"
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
  echo "To verify multipliers produced different bitstreams:"
  echo "  md5sum ${OUTPUT_DIR}/*.bit"
fi
