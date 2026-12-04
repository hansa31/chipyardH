#!/bin/bash
# ===========================================================================
# Batch Original FP16 × FP32 Verilator Simulator Build
# ===========================================================================
# Builds Verilator simulators for all combinations of:
#   - Multiplier type: original (exact) hardfloat FP16 multiplier
#   - Accumulator:     FP32  (Float expWidth=8, sigWidth=24)
#   - DIM:             2×2, 4×4  (meshRows = meshColumns = DIM, tileRows = tileColumns = 1)
#   - Dataflow:        WS (Weight Stationary), OS (Output Stationary)
#
# Total combinations: 4
#   FP16xFP32_2x2_WS  FP16xFP32_2x2_OS  FP16xFP32_4x4_WS  FP16xFP32_4x4_OS
#
# FP16 format: Float(expWidth=5, sigWidth=11)
# FP32 format: Float(expWidth=8, sigWidth=24)
#
# Uses the hardfloat multiplier path (useHardfloat=true).
# SimpleFloatMul.scala is patched to force hardfloat and restored on exit.
# CustomConfigs.scala is patched per combination and restored on exit.
#
# Usage:
#   ./batch_original_fp16_fp32_verilator.sh              # build all (skip already built)
#   ./batch_original_fp16_fp32_verilator.sh --force      # rebuild everything
#   ./batch_original_fp16_fp32_verilator.sh --dry-run    # patch configs only, no build
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
echo "Chipyard root: $CHIPYARD_ROOT"
CONFIG="GemminiRocketConfigHansa"

CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
VERILATOR_DIR="${CHIPYARD_ROOT}/sims/verilator"
OUTPUT_DIR="${VERILATOR_DIR}/original_fp16_fp32_simulators"
LOG_DIR="${OUTPUT_DIR}/logs"
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# Dimensions and dataflows to sweep
DIMS=(2 4)
DATAFLOWS=(WS OS)

# === Parse arguments ========================================================
FORCE=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)    FORCE=true;   shift ;;
    --dry-run)  DRY_RUN=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run]"
      echo "  --force     Rebuild even if simulator already exists"
      echo "  --dry-run   Patch configs only; do not build"
      exit 0 ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

# === Helper functions =======================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_original_fp16_fp32.log"
}

# Replaces the active (uncommented) 'val customConfig = ...' line in
# CustomConfigs.scala with a new inline defaultFpConfig.copy(...) expression.
patch_custom_config() {
  local new_val="$1"
  python3 - << __PYEOF__
import re
cfg_file = "${CUSTOM_CONFIGS}"
new_line = "  val customConfig = ${new_val}"
with open(cfg_file) as f:
    content = f.read()
content = re.sub(
    r"^(\s*)val customConfig = .*",
    new_line,
    content,
    flags=re.MULTILINE
)
with open(cfg_file, "w") as f:
    f.write(content)
__PYEOF__
}

# Forces SimpleFloatMul.scala to use the hardfloat multiplier path.
# Unconditionally sets all four flags to their original defaults regardless
# of any previous approximate-multiplier script runs that may not have
# restored the file properly.
patch_simple_float_mul_hardfloat() {
  python3 - << __PYEOF__
import re
filepath = "${SIMPLE_FLOAT_MUL}"
with open(filepath) as f:
    content = f.read()
# Force to hardfloat / original defaults
content = re.sub(r"val useHardfloat: Boolean = \w+",      "val useHardfloat: Boolean = true",  content)
content = re.sub(r"val useIntVerilog: Boolean = \w+",     "val useIntVerilog: Boolean = false", content)
content = re.sub(r"val useVerilogMantissa: Boolean = \w+","val useVerilogMantissa: Boolean = false", content)
content = re.sub(r"val useMBM: Boolean = \w+",            "val useMBM: Boolean = false",        content)
with open(filepath, "w") as f:
    f.write(content)
__PYEOF__
}

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
  if [[ -f "${CUSTOM_CONFIGS}.orig.bak" ]]; then
    cp "${CUSTOM_CONFIGS}.orig.bak" "$CUSTOM_CONFIGS"
    rm -f "${CUSTOM_CONFIGS}.orig.bak"
    log "CustomConfigs.scala restored."
  fi
  if [[ -f "${SIMPLE_FLOAT_MUL}.orig.bak" ]]; then
    cp "${SIMPLE_FLOAT_MUL}.orig.bak" "$SIMPLE_FLOAT_MUL"
    rm -f "${SIMPLE_FLOAT_MUL}.orig.bak"
    log "SimpleFloatMul.scala restored."
  fi
}

trap cleanup EXIT SIGINT SIGTERM

# === Pre-flight checks ======================================================

[[ -f "$CUSTOM_CONFIGS" ]]   || { echo "ERROR: CustomConfigs.scala not found at $CUSTOM_CONFIGS"; exit 1; }
[[ -f "$SIMPLE_FLOAT_MUL" ]] || { echo "ERROR: SimpleFloatMul.scala not found at $SIMPLE_FLOAT_MUL"; exit 1; }

# Verify defaultFpConfig is available in the file
grep -q 'defaultFpConfig' "$CUSTOM_CONFIGS" || {
  echo "ERROR: 'defaultFpConfig' not found in CustomConfigs.scala."
  echo "       Ensure GemminiFPConfigs.defaultFPConfig is accessible."
  exit 1
}

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

# CSV timing file
TIMING_CSV="${OUTPUT_DIR}/verilator_build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "config_name,dim,dataflow,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

TOTAL=$(( ${#DIMS[@]} * ${#DATAFLOWS[@]} ))

log "================================================================"
log "Batch Original FP16×FP32 Verilator Build"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG"
log "  FP format:     FP16 input (expWidth=5, sigWidth=11)"
log "                 FP32 accum (expWidth=8, sigWidth=24)"
log "  Mul path:      hardfloat (useHardfloat=true)"
log "  Dims:          ${DIMS[*]}"
log "  Dataflows:     ${DATAFLOWS[*]}"
log "  Combinations:  $TOTAL"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "  Output:        $OUTPUT_DIR"
log "  Timing CSV:    $TIMING_CSV"
log "================================================================"

# Check disk space
AVAIL_GB=$(df --output=avail -BG "$VERILATOR_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 10 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Recommend at least 10GB."
fi

# === Backup originals =======================================================

cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
log "Backed up CustomConfigs.scala and SimpleFloatMul.scala"

# === One-time: patch SimpleFloatMul.scala to hardfloat path =================
# This is done once before the loop; all combinations share the same
# multiplier path (hardfloat). Only the Gemmini array config changes per run.

patch_simple_float_mul_hardfloat
log "Patched SimpleFloatMul.scala: useHardfloat=true, useIntVerilog=false, useVerilogMantissa=false, useMBM=false"

# Sanity-check the patch
grep -q 'val useHardfloat: Boolean = true' "$SIMPLE_FLOAT_MUL" || {
  log "ERROR: Failed to set useHardfloat=true in SimpleFloatMul.scala"
  exit 1
}

# === Environment setup ======================================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing environment..."
  cd "$CHIPYARD_ROOT"
  set +u
  source env.sh
  set -u
  command -v verilator >/dev/null 2>&1 || { log "ERROR: verilator not in PATH"; exit 1; }
  log "Verilator: $(verilator --version)"
fi

# === Main build loop ========================================================

SUCCEEDED=0
FAILED=0
SKIPPED=0
IDX=0

for DIM in "${DIMS[@]}"; do
  for DF in "${DATAFLOWS[@]}"; do
    IDX=$((IDX + 1))
    NAME="FP16xFP32_${DIM}x${DIM}_${DF}"
    BUILD_LOG="${LOG_DIR}/${NAME}_verilator.log"
    SIM_BINARY="${VERILATOR_DIR}/simulator-chipyard.harness-${CONFIG}"

    log "========== [$IDX/$TOTAL] ${NAME} =========="

    # Skip if already built
    if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${NAME}_simulator" ]]; then
      log "  Simulator already exists. Skipping. (--force to rebuild)"
      SKIPPED=$((SKIPPED + 1))
      continue
    fi

    # Build the inline Scala copy expression for this combination.
    # Uses defaultFpConfig with FP16 input types and FP32 accumulation.
    # tile_latency=2 matches the existing smallFP16GemminiV baseline.
    SCALA_COPY="defaultFpConfig.copy(\
inputType = Float(5, 11), \
weightType = Float(5, 11), \
accType = Float(8, 24), \
spatialArrayInputType = Float(5, 11), \
spatialArrayWeightType = Float(5, 11), \
spatialArrayOutputType = Float(8, 24), \
meshRows = ${DIM}, \
meshColumns = ${DIM}, \
tileRows = 1, \
tileColumns = 1, \
dataflow = Dataflow.${DF}, \
tile_latency = 2, \
has_training_convs = false, \
has_max_pool = false)"

    patch_custom_config "$SCALA_COPY"
    log "  Patched CustomConfigs.scala → $NAME"

    # Verify patch
    if ! grep -q "val customConfig = defaultFpConfig.copy" "$CUSTOM_CONFIGS"; then
      log "  ERROR: Failed to patch CustomConfigs.scala for $NAME. Skipping."
      FAILED=$((FAILED + 1))
      continue
    fi

    # Dry-run: show config and skip build
    if [[ "$DRY_RUN" == true ]]; then
      log "  [DRY-RUN] Config patched. Skipping build."
      grep "val customConfig" "$CUSTOM_CONFIGS"
      SUCCEEDED=$((SUCCEEDED + 1))
      continue
    fi

    # Build
    BUILD_START=$(date +%s)

    cd "$VERILATOR_DIR"
    log "  Cleaning previous build..."
    make clean >> "$BUILD_LOG" 2>&1 || true

    log "  Building verilator simulator ($(nproc) threads)..."
    set +e
    make CONFIG="$CONFIG" -j$(nproc) >> "$BUILD_LOG" 2>&1
    BUILD_RC=$?
    set -e

    BUILD_END=$(date +%s)
    ELAPSED_SEC=$((BUILD_END - BUILD_START))
    ELAPSED_MIN=$((ELAPSED_SEC / 60))
    START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
    END_FMT=$(date -d "@$BUILD_END" '+%Y-%m-%d %H:%M:%S')

    if [[ $BUILD_RC -eq 0 ]]; then
      log "  Build SUCCEEDED (${ELAPSED_MIN} min, ${ELAPSED_SEC} sec)"
      echo "${NAME},${DIM},${DF},SUCCESS,${START_FMT},${END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

      # Copy simulator binary with combination name
      if [[ -f "$SIM_BINARY" ]]; then
        cp "$SIM_BINARY" "${OUTPUT_DIR}/${NAME}_simulator"
        SIM_SIZE=$(du -h "${OUTPUT_DIR}/${NAME}_simulator" | cut -f1)
        log "  Saved: ${OUTPUT_DIR}/${NAME}_simulator (${SIM_SIZE})"
      else
        FOUND_SIM=$(ls -1 "${VERILATOR_DIR}/simulator-"*"${CONFIG}"* 2>/dev/null | head -1)
        if [[ -n "$FOUND_SIM" ]]; then
          cp "$FOUND_SIM" "${OUTPUT_DIR}/${NAME}_simulator"
          log "  Saved (found): ${OUTPUT_DIR}/${NAME}_simulator"
        else
          log "  WARNING: Build reported success but simulator binary not found at $SIM_BINARY"
          echo "${NAME},${DIM},${DF},BINARY_MISSING,${START_FMT},${END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
          FAILED=$((FAILED + 1))
          continue
        fi
      fi
      SUCCEEDED=$((SUCCEEDED + 1))

    else
      log "  Build FAILED (${ELAPSED_MIN} min, ${ELAPSED_SEC} sec). See: $BUILD_LOG"
      echo "${NAME},${DIM},${DF},FAILED,${START_FMT},${END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
      log "  --- Last 40 lines of build log ---"
      tail -40 "$BUILD_LOG" | tee -a "${LOG_DIR}/batch_original_fp16_fp32.log"
      log "  --- End of build log tail ---"
      FAILED=$((FAILED + 1))
    fi

  done
done

# === SSD backup =============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TS=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_verilator_builds/original_fp16_fp32_${TS}"
  mkdir -p "$SSD_DEST"
  cp "$TIMING_CSV"               "$SSD_DEST/" 2>/dev/null || true
  cp -r "$LOG_DIR"               "$SSD_DEST/" 2>/dev/null || true
  cp "${OUTPUT_DIR}/"*_simulator "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup: $SSD_DEST"
elif [[ "$DRY_RUN" == false ]]; then
  log "WARNING: SSD not mounted at $SSD_MOUNT — skipping backup."
fi

# === Summary ================================================================

log "================================================================"
log "BATCH ORIGINAL FP16×FP32 VERILATOR BUILD COMPLETE"
log "  Total:     $TOTAL"
log "  Succeeded: $SUCCEEDED"
log "  Failed:    $FAILED"
log "  Skipped:   $SKIPPED"
log "  Output:    $OUTPUT_DIR"
log "  Timing:    $TIMING_CSV"
log "================================================================"

if [[ "$DRY_RUN" == false ]]; then
  echo ""
  echo "Simulators:"
  ls -lh "${OUTPUT_DIR}/"*_simulator 2>/dev/null || echo "  (none)"
  echo ""
  echo "Timing results:"
  column -t -s',' "$TIMING_CSV" 2>/dev/null || cat "$TIMING_CSV"
  echo ""
  echo "To run a simulator:"
  echo "  ${OUTPUT_DIR}/FP16xFP32_4x4_WS_simulator <path-to-binary.riscv>"
fi
