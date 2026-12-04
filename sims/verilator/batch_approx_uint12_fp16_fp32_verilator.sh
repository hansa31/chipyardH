#!/bin/bash
# ===========================================================================
# Batch Approximate FP16 Verilator Simulator Build (UINT12 IntVerilog path)
# for Gemmini
# ===========================================================================
# Uses Option 3 from the CustomFloatMultiplier README: useIntVerilog=true.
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
# Gemmini config: smallFP16GemminiV (4×4 mesh, WS dataflow)
# Sim config:     GemminiRocketConfigHansa (uses GemminiCustomConfig →
#                 picks up customConfig = smallFP16GemminiV)
# Multiplier path: IntVerilogFloatMul via VerilogUnsignedMul12.v BlackBox
#
# Usage:
#   ./batch_approx_uint12_fp16_fp32_verilator.sh              # build all (skip already built)
#   ./batch_approx_uint12_fp16_fp32_verilator.sh --force      # rebuild everything
#   ./batch_approx_uint12_fp16_fp32_verilator.sh --dry-run    # generate wrappers only, no build
#   ./batch_approx_uint12_fp16_fp32_verilator.sh --dry-run mul12u_332  # dry-run one multiplier
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
echo "Chipyard root: $CHIPYARD_ROOT"
CONFIG="GemminiRocketConfigHansa"

# Key paths
UINT12_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogUnsignedMul12.v"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
VERILATOR_DIR="${CHIPYARD_ROOT}/sims/verilator"
OUTPUT_DIR="${CHIPYARD_ROOT}/sims/verilator/approx_uint12_fp16_fp32_simulators"
LOG_DIR="${OUTPUT_DIR}/logs"

# Paths for per-multiplier archiving
GEMMINI_PARAMS_H="${CHIPYARD_ROOT}/generators/gemmini/software/gemmini-rocc-tests/include/gemmini_params.h"
GENERATED_SRC_DIR="${VERILATOR_DIR}/generated-src"
LONG_NAME="chipyard.harness.TestHarness.${CONFIG}"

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
      echo "  --force        Rebuild even if simulator already exists"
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
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_uint12_fp16_fp32_verilator.log"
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
// Auto-generated by batch_approx_uint12_fp16_fp32_verilator.sh on $(date '+%Y-%m-%d %H:%M:%S')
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
// Fixed 12×12 unsigned interface.  Zero-extension for narrower sigWidths is
// handled on the Chisel side (Cat(0.U(1.W), sig_x) for FP16 sigWidth=11).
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
TIMING_CSV="${OUTPUT_DIR}/verilator_build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "multiplier,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "Batch Approximate FP16 Verilator Build (UINT12 path)"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG (customConfig=smallFP16GemminiV)"
log "  FP format:     FP16 input/weight (expWidth=5, sigWidth=11)"
log "               x FP32 accumulation (expWidth=8, sigWidth=24)"
log "  Mul path:      IntVerilogFloatMul → VerilogUnsignedMul12 (12×12 BB)"
log "  Zero-ext:      sigWidth=11 → padded to 12 bits in Chisel"
log "  Multipliers:   ${#MULTIPLIERS[@]} INT12u unsigned"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "  Timing CSV:    $TIMING_CSV"
log "================================================================"

# Check disk space
AVAIL_GB=$(df --output=avail -BG "$VERILATOR_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 10 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Recommend at least 10GB for verilator builds."
fi

# === Backup originals =======================================================

cp "$UINT12_MUL_SRC"   "${UINT12_MUL_SRC}.orig.bak"
cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
log "Backed up VerilogUnsignedMul12.v, SimpleFloatMul.scala, CustomConfigs.scala"

# === One-time: patch SimpleFloatMul.scala ===================================
# Enable the unsigned integer Verilog-BB path (IntVerilogFloatMul).
# Required flags: useHardfloat=false, useIntVerilog=true
# (useMBM and useVerilogMantissa remain false — their defaults)
# sigWidth stays 11 (FP16) — auto-selects 12×12 BB since 11 <= 12.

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

# Verify sigWidth is 11 (FP16) — auto-selects 12×12 BB since 11 <= 12
if ! grep -qE 'val sigWidth: Int\s*=\s*11' "$SIMPLE_FLOAT_MUL"; then
  log "WARNING: SimpleFloatMul.scala sigWidth is not 11."
  log "         Expected 11 for FP16 (auto-selects 12×12 BB). Check the file."
fi

# === One-time: patch CustomConfigs.scala ====================================
# Switch active customConfig to smallFP16GemminiV

log "Patching CustomConfigs.scala: customConfig → smallFP16GemminiV"
sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = smallFP16GemminiV/' "$CUSTOM_CONFIGS"
if ! grep -q 'val customConfig = smallFP16GemminiV' "$CUSTOM_CONFIGS"; then
  log "ERROR: Failed to set customConfig to smallFP16GemminiV in CustomConfigs.scala"
  exit 1
fi
log "Patched CustomConfigs.scala: customConfig = smallFP16GemminiV"

# === Environment setup (skip for dry-run) ===================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing environment..."
  cd "$CHIPYARD_ROOT"
  set +u
  source env.sh
  set -u

  # Verify verilator
  command -v verilator >/dev/null 2>&1 || { log "ERROR: verilator not in PATH"; exit 1; }
  log "Verilator version: $(verilator --version)"
fi

# === Main build loop ========================================================

TOTAL=${#MULTIPLIERS[@]}
SUCCEEDED=0
FAILED=0
SKIPPED=0

for i in "${!MULTIPLIERS[@]}"; do
  MUL_NAME="${MULTIPLIERS[$i]}"
  MUL_IDX=$((i + 1))
  BUILD_LOG="${LOG_DIR}/${MUL_NAME}_verilator.log"

  # The simulator binary name produced by chipyard's verilator makefile
  SIM_BINARY="${VERILATOR_DIR}/simulator-chipyard.harness-${CONFIG}"

  log "========== [$MUL_IDX/$TOTAL] ${MUL_NAME} =========="

  # Check if already built (resume support)
  if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${MUL_NAME}/${MUL_NAME}_simulator" ]]; then
    log "  Simulator already exists. Skipping. (Use --force to rebuild)"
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

  cd "$VERILATOR_DIR"
  log "  Cleaning previous build..."
  make clean >> "$BUILD_LOG" 2>&1 || true

  log "  Starting verilator build..."
  set +e
  make CONFIG="$CONFIG" -j$(nproc) >> "$BUILD_LOG" 2>&1
  BUILD_RC=$?
  set -e

  BUILD_END=$(date +%s)
  ELAPSED_SEC=$((BUILD_END - BUILD_START))
  ELAPSED_MIN=$((ELAPSED_SEC / 60))
  BUILD_START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
  BUILD_END_FMT=$(date -d "@$BUILD_END" '+%Y-%m-%d %H:%M:%S')

  if [[ $BUILD_RC -eq 0 ]]; then
    log "  Build SUCCEEDED (${ELAPSED_MIN} min, ${ELAPSED_SEC} sec)"
    echo "${MUL_NAME},SUCCESS,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

    # Per-multiplier output directory
    MUL_OUTPUT_DIR="${OUTPUT_DIR}/${MUL_NAME}"
    mkdir -p "$MUL_OUTPUT_DIR"

    # Copy simulator binary
    if [[ -f "$SIM_BINARY" ]]; then
      cp "$SIM_BINARY" "${MUL_OUTPUT_DIR}/${MUL_NAME}_simulator"
      log "  Simulator: ${MUL_OUTPUT_DIR}/${MUL_NAME}_simulator"
      SIM_SIZE=$(du -h "$SIM_BINARY" | cut -f1)
      log "  Size: $SIM_SIZE"
    else
      log "  WARNING: Build succeeded but simulator binary not found at $SIM_BINARY"
      # Try to find it
      FOUND_SIM=$(ls -1 "${VERILATOR_DIR}/simulator-"*"${CONFIG}"* 2>/dev/null | head -1)
      if [[ -n "$FOUND_SIM" ]]; then
        cp "$FOUND_SIM" "${MUL_OUTPUT_DIR}/${MUL_NAME}_simulator"
        log "  Simulator (found): ${MUL_OUTPUT_DIR}/${MUL_NAME}_simulator"
      else
        FAILED=$((FAILED + 1))
        continue
      fi
    fi

    # Archive gemmini_params.h (generated during elaboration, unique per config)
    if [[ -f "$GEMMINI_PARAMS_H" ]]; then
      cp "$GEMMINI_PARAMS_H" "${MUL_OUTPUT_DIR}/gemmini_params.h"
      log "  gemmini_params.h: ${MUL_OUTPUT_DIR}/gemmini_params.h"
    else
      log "  WARNING: gemmini_params.h not found at $GEMMINI_PARAMS_H"
    fi

    # Archive generated-src (contains generated Verilog, FIRRTL, etc.)
    GEN_SRC_BUILD="${GENERATED_SRC_DIR}/${LONG_NAME}"
    if [[ -d "$GEN_SRC_BUILD" ]]; then
      cp -r "$GEN_SRC_BUILD" "${MUL_OUTPUT_DIR}/generated-src"
      GEN_SRC_SIZE=$(du -sh "$GEN_SRC_BUILD" | cut -f1)
      log "  generated-src: ${MUL_OUTPUT_DIR}/generated-src (${GEN_SRC_SIZE})"
    else
      log "  WARNING: generated-src not found at $GEN_SRC_BUILD"
    fi

    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log "  Build FAILED (${ELAPSED_MIN} min, ${ELAPSED_SEC} sec). See: $BUILD_LOG"
    echo "${MUL_NAME},FAILED,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
    log "  --- Last 80 lines of build log ---"
    tail -80 "$BUILD_LOG"
    log "  --- End of build log tail ---"
    FAILED=$((FAILED + 1))
  fi
done

# === SSD backup =============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_verilator_builds/approx_uint12_fp16_fp32_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  # Copy CSV and logs
  cp "$TIMING_CSV" "$SSD_DEST/" 2>/dev/null || true
  cp -r "$LOG_DIR" "$SSD_DEST/" 2>/dev/null || true
  # Copy per-multiplier directories (simulator + generated-src + gemmini_params.h)
  for mul_dir in "${OUTPUT_DIR}"/mul12u_*; do
    if [[ -d "$mul_dir" ]]; then
      cp -r "$mul_dir" "$SSD_DEST/" 2>/dev/null || true
    fi
  done
  log "SSD backup: $SSD_DEST"
fi

# === Summary ================================================================

log "================================================================"
log "BATCH UINT12 FP16/FP32 VERILATOR BUILD COMPLETE"
log "  Total:     $TOTAL"
log "  Succeeded: $SUCCEEDED"
log "  Failed:    $FAILED"
log "  Skipped:   $SKIPPED"
log "  Output:    $OUTPUT_DIR"
log "  Timing:    $TIMING_CSV"
log "================================================================"

if [[ "$DRY_RUN" == false ]]; then
  echo ""
  echo "Per-multiplier artifacts:"
  for mul_dir in "${OUTPUT_DIR}"/mul12u_*; do
    if [[ -d "$mul_dir" ]]; then
      mul_base=$(basename "$mul_dir")
      echo "  ${mul_base}/"
      [[ -f "${mul_dir}/${mul_base}_simulator" ]] && echo "    simulator:      ${mul_dir}/${mul_base}_simulator"
      [[ -f "${mul_dir}/gemmini_params.h" ]]      && echo "    gemmini_params: ${mul_dir}/gemmini_params.h"
      [[ -d "${mul_dir}/generated-src" ]]          && echo "    generated-src:  ${mul_dir}/generated-src/"
    fi
  done
  echo ""
  echo "Timing results:"
  column -t -s',' "$TIMING_CSV" 2>/dev/null || cat "$TIMING_CSV"
  echo ""
  echo "To run a simulator:"
  echo "  ${OUTPUT_DIR}/mul12u_332/mul12u_332_simulator <path-to-binary.riscv>"
fi
