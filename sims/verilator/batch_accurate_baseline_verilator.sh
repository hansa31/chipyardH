#!/bin/bash
# ===========================================================================
# Accurate Baseline Verilator Simulator Builder — 8 configs
# ===========================================================================
# Builds full verilator simulators (no approximate multipliers) for:
#
#   INT8 × INT32  (accurate Chisel multiply, useVerilog=false)
#     int8mul_int32accum_2x2_WS   — meshRows=2,meshCols=2, WS dataflow
#     int8mul_int32accum_2x2_OS   — meshRows=2,meshCols=2, OS dataflow
#     int8mul_int32accum_4x4_WS   — meshRows=4,meshCols=4, WS dataflow
#     int8mul_int32accum_4x4_OS   — meshRows=4,meshCols=4, OS dataflow
#
#   FP16 × FP32  (accurate HardFloat, useHardfloat=true)
#     fp16mul_fp32accum_2x2_WS    — meshRows=2,meshCols=2, WS dataflow
#     fp16mul_fp32accum_2x2_OS    — meshRows=2,meshCols=2, OS dataflow
#     fp16mul_fp32accum_4x4_WS    — meshRows=4,meshCols=4, WS dataflow
#     fp16mul_fp32accum_4x4_OS    — meshRows=4,meshCols=4, OS dataflow
#
# Source files modified (backed up, restored on exit):
#   CustomConfigs.scala  — adds OS config vals + switches customConfig
#   SimpleMul.scala      — sets useVerilog=false (accurate Chisel multiply)
#   SimpleFloatMul.scala — sets useHardfloat=true (accurate HardFloat)
#
# Output:
#   Local:  sims/verilator/baseline_simulators/{label}/
#   SSD:    /media/hansa/SanDisk1TBH/chipyard_baseline_verilator/batch_TIMESTAMP/
#   CSV:    sims/verilator/baseline_simulators/build_timing.csv
#
# Usage:
#   ./batch_accurate_baseline_verilator.sh            # build all 8
#   ./batch_accurate_baseline_verilator.sh --dry-run  # show plan, no build
# ===========================================================================

set -euo pipefail

# === Paths =================================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketConfigHansa"
SIM_DIR="${CHIPYARD_ROOT}/sims/verilator"
GEN_SRC_DIR="${SIM_DIR}/generated-src/chipyard.harness.TestHarness.${CONFIG}"
SIM_BINARY="${SIM_DIR}/simulator-chipyard.harness-${CONFIG}"

CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
SIMPLE_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomIntMultiplier/SimpleMul.scala"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"

OUTPUT_DIR="${SIM_DIR}/baseline_simulators"
LOG_DIR="${OUTPUT_DIR}/logs"
TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === Arguments =============================================================
DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) echo "Usage: $0 [--dry-run]"; exit 0 ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

# === Logging ===============================================================
mkdir -p "$OUTPUT_DIR" "$LOG_DIR"
LOG_FILE="${LOG_DIR}/batch_accurate_baseline_verilator.log"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# === Cleanup trap ===========================================================
cleanup() {
  log "Restoring original source files..."
  for bak in \
    "${CUSTOM_CONFIGS}.orig.bak" \
    "${SIMPLE_MUL}.orig.bak" \
    "${SIMPLE_FLOAT_MUL}.orig.bak"; do
    local orig="${bak%.orig.bak}"
    [[ -f "$bak" ]] && { cp "$bak" "$orig"; rm "$bak"; }
  done
  log "Restore complete."
}
trap cleanup EXIT SIGINT SIGTERM

# === Backup originals ======================================================
cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
cp "$SIMPLE_MUL"       "${SIMPLE_MUL}.orig.bak"
cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
log "Backed up CustomConfigs.scala, SimpleMul.scala, SimpleFloatMul.scala"

# === Inject OS config variants into CustomConfigs.scala ====================
# Appends 4 OS-dataflow copies of the existing WS configs, inserted before
# the closing } of the GemminiCustomConfigs object.
log "Injecting OS config variants into CustomConfigs.scala..."
python3 - "$CUSTOM_CONFIGS" << 'PYEOF'
import sys
path = sys.argv[1]
content = open(path).read()
new_vals = """
  // ===== OS DATAFLOW VARIANTS (injected by batch_accurate_baseline_verilator.sh) =====
  val smallGemminiV_4x4_OS     = smallGemminiV.copy(dataflow = Dataflow.OS)
  val smallGemminiV_2x2_OS     = smallGemminiV_2x2.copy(dataflow = Dataflow.OS)
  val smallFP16GemminiV_4x4_OS = smallFP16GemminiV.copy(dataflow = Dataflow.OS)
  val smallFP16GemminiV_2x2_OS = smallFP16GemminiV_2x2.copy(dataflow = Dataflow.OS)

"""
# Insert before the last closing brace of the object
last_brace = content.rfind('}')
content = content[:last_brace] + new_vals + content[last_brace:]
open(path, 'w').write(content)
print("  Injected 4 OS config vals.")
PYEOF
log "Done injecting OS config variants."

# === Patch multiplier mode for accurate baselines ==========================
# INT8: disable Verilog BlackBox → Chisel native 8×8 signed multiply (exact)
sed -i 's/val useVerilog  = .*/val useVerilog  = false/' "$SIMPLE_MUL"
grep -q 'val useVerilog  = false' "$SIMPLE_MUL" || {
  log "ERROR: Failed to set useVerilog=false in SimpleMul.scala"; exit 1
}
log "Patched SimpleMul.scala: useVerilog=false (accurate Chisel multiply)"

# FP16: enable HardFloat → accurate IEEE 754 floating-point
sed -i 's/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = true/' "$SIMPLE_FLOAT_MUL"
grep -q 'val useHardfloat: Boolean = true' "$SIMPLE_FLOAT_MUL" || {
  log "ERROR: Failed to set useHardfloat=true in SimpleFloatMul.scala"; exit 1
}
log "Patched SimpleFloatMul.scala: useHardfloat=true (accurate HardFloat)"

# === Environment ===========================================================
if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing Chipyard environment..."
  set +u; source "${CHIPYARD_ROOT}/env.sh"; set -u
fi

# === Init timing CSV =======================================================
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "label,config_name,status,start_time,end_time,elapsed_seconds" > "$TIMING_CSV"
fi

# === 8 build configs =======================================================
# Each entry: CONFIG_NAME OUTPUT_LABEL
BUILDS=(
  "smallGemminiV_2x2        int8mul_int32accum_2x2_WS"
  "smallGemminiV_2x2_OS     int8mul_int32accum_2x2_OS"
  "smallGemminiV            int8mul_int32accum_4x4_WS"
  "smallGemminiV_4x4_OS     int8mul_int32accum_4x4_OS"
  "smallFP16GemminiV_2x2    fp16mul_fp32accum_2x2_WS"
  "smallFP16GemminiV_2x2_OS fp16mul_fp32accum_2x2_OS"
  "smallFP16GemminiV        fp16mul_fp32accum_4x4_WS"
  "smallFP16GemminiV_4x4_OS fp16mul_fp32accum_4x4_OS"
)

SUCCEEDED=0; FAILED=0

for ENTRY in "${BUILDS[@]}"; do
  CFG_NAME=$(echo "$ENTRY" | awk '{print $1}')
  LABEL=$(echo    "$ENTRY" | awk '{print $2}')
  OUT_SUBDIR="${OUTPUT_DIR}/${LABEL}"
  BUILD_LOG="${LOG_DIR}/${LABEL}.log"

  log ""
  log "====== [${LABEL}] config=${CFG_NAME} ======"

  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Would patch customConfig=${CFG_NAME}, run make, copy to ${OUT_SUBDIR}"
    continue
  fi

  # ---- Patch customConfig for this build ----
  sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = '"${CFG_NAME}"'/' "$CUSTOM_CONFIGS"
  grep -q "val customConfig = ${CFG_NAME}" "$CUSTOM_CONFIGS" || {
    log "  ERROR: customConfig patch failed for ${CFG_NAME}. Skipping."
    FAILED=$((FAILED + 1)); continue
  }
  log "  Patched customConfig = ${CFG_NAME}"

  # ---- Clean & Build ----
  BUILD_START=$(date +%s)
  log "  Cleaning previous build..."
  (cd "$SIM_DIR" && make clean CONFIG="$CONFIG") >> "$BUILD_LOG" 2>&1 || true

  log "  Building simulator (make CONFIG=${CONFIG} -j$(nproc))..."
  set +e
  (cd "$SIM_DIR" && make CONFIG="$CONFIG" -j$(nproc)) >> "$BUILD_LOG" 2>&1
  BUILD_RC=$?
  set -e
  BUILD_END=$(date +%s)
  ELAPSED=$((BUILD_END - BUILD_START))

  START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
  END_FMT=$(date   -d "@$BUILD_END"   '+%Y-%m-%d %H:%M:%S')

  if [[ $BUILD_RC -eq 0 ]]; then
    log "  Build SUCCEEDED (${ELAPSED}s)"
    echo "${LABEL},${CFG_NAME},SUCCESS,${START_FMT},${END_FMT},${ELAPSED}" >> "$TIMING_CSV"

    mkdir -p "$OUT_SUBDIR"

    # Copy simulator binary
    if [[ -f "$SIM_BINARY" ]]; then
      cp "$SIM_BINARY" "${OUT_SUBDIR}/simulator"
      log "  Copied simulator binary → ${OUT_SUBDIR}/simulator"
    else
      log "  WARNING: simulator binary not found at ${SIM_BINARY}"
    fi

    # Copy gen-collateral for reference
    GC="${GEN_SRC_DIR}/gen-collateral"
    if [[ -d "$GC" ]]; then
      cp -r "$GC" "${OUT_SUBDIR}/gen-collateral"
      log "  Copied gen-collateral → ${OUT_SUBDIR}/gen-collateral/"
    fi

    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log "  Build FAILED (${ELAPSED}s). See: $BUILD_LOG"
    log "  Last 60 lines:"
    tail -60 "$BUILD_LOG" | while IFS= read -r line; do log "    $line"; done
    echo "${LABEL},${CFG_NAME},FAILED,${START_FMT},${END_FMT},${ELAPSED}" >> "$TIMING_CSV"
    FAILED=$((FAILED + 1))
  fi

done

# === SSD Backup =============================================================
if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_baseline_verilator/batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  log ""
  log "Copying to SSD: $SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup complete."
elif [[ "$DRY_RUN" == false ]]; then
  log "SSD not mounted at $SSD_MOUNT — skipping backup."
fi

# === Summary ================================================================
log ""
log "================================================================"
log "DONE: ${SUCCEEDED} succeeded, ${FAILED} failed"
log "  Output:  $OUTPUT_DIR"
log "  Timing:  $TIMING_CSV"
log "================================================================"
