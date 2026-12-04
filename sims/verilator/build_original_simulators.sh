#!/bin/bash
# ===========================================================================
# Build Original Verilator Simulators with Full Artifact Archiving
# ===========================================================================
# Builds 4 combinations (WS dataflow only):
#   1) INT8x32_2x2_WS   (smallGemminiV_2x2)
#   2) INT8x32_4x4_WS   (smallGemminiV)
#   3) FP16xFP32_2x2_WS (smallFP16GemminiV_2x2)
#   4) FP16xFP32_4x4_WS (smallFP16GemminiV)
#
# For each build, archives into a per-config subdirectory:
#   - Simulator binary
#   - gemmini_params.h  (C header generated during Chisel elaboration)
#   - generated-src/    (all generated RTL: Verilog, FIRRTL, etc.)
#
# Usage:
#   ./build_original_simulators.sh              # build all (skip already built)
#   ./build_original_simulators.sh --force      # rebuild everything
#   ./build_original_simulators.sh --dry-run    # patch configs only, no build
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketConfigHansa"

CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
VERILATOR_DIR="${CHIPYARD_ROOT}/sims/verilator"
OUTPUT_DIR="${VERILATOR_DIR}/original_simulators"
LOG_DIR="${OUTPUT_DIR}/logs"
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# Artifact paths
GEMMINI_PARAMS_H="${CHIPYARD_ROOT}/generators/gemmini/software/gemmini-rocc-tests/include/gemmini_params.h"
GENERATED_SRC_DIR="${VERILATOR_DIR}/generated-src"
LONG_NAME="chipyard.harness.TestHarness.${CONFIG}"

# 4 configs to build: NAME | SCALA_CONFIG_NAME | IS_FP (yes/no)
CONFIGS=(
  "INT8x32_2x2_WS|smallGemminiV_2x2|no"
  "INT8x32_4x4_WS|smallGemminiV|no"
  "FP16xFP32_2x2_WS|smallFP16GemminiV_2x2|yes"
  "FP16xFP32_4x4_WS|smallFP16GemminiV|yes"
)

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
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/build_original.log"
}

# Replaces the active 'val customConfig = ...' line with a named config
patch_custom_config() {
  local config_val="$1"
  sed -i '/^[[:space:]]*\/\//!s/val customConfig = .*/val customConfig = '"${config_val}"'/' "$CUSTOM_CONFIGS"
}

patch_simple_float_mul() {
  local use_hardfloat="$1"
  python3 - << __PYEOF__
import re
filepath = "${SIMPLE_FLOAT_MUL}"
with open(filepath) as f:
    content = f.read()
content = re.sub(r"val useHardfloat: Boolean = \w+",      "val useHardfloat: Boolean = ${use_hardfloat}",  content)
content = re.sub(r"val useIntVerilog: Boolean = \w+",     "val useIntVerilog: Boolean = false", content)
content = re.sub(r"val useVerilogMantissa: Boolean = \w+","val useVerilogMantissa: Boolean = false", content)
content = re.sub(r"val useMBM: Boolean = \w+",            "val useMBM: Boolean = false",             content)
with open(filepath, "w") as f:
    f.write(content)
__PYEOF__
}

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
  for f in "$CUSTOM_CONFIGS" "$SIMPLE_FLOAT_MUL"; do
    if [[ -f "${f}.orig.bak" ]]; then
      cp "${f}.orig.bak" "$f"
      rm -f "${f}.orig.bak"
    fi
  done
  log "Original files restored."
}

trap cleanup EXIT SIGINT SIGTERM

# === Pre-flight checks ======================================================

[[ -f "$CUSTOM_CONFIGS" ]]   || { echo "ERROR: CustomConfigs.scala not found"; exit 1; }
[[ -f "$SIMPLE_FLOAT_MUL" ]] || { echo "ERROR: SimpleFloatMul.scala not found"; exit 1; }

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "config_name,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

TOTAL=${#CONFIGS[@]}

log "================================================================"
log "Build Original Simulators (${TOTAL} configs, WS dataflow)"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  Config:        $CONFIG"
log "  Builds:        INT8x32 2x2/4x4, FP16xFP32 2x2/4x4 (all WS)"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log "  Output:        $OUTPUT_DIR"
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

for i in "${!CONFIGS[@]}"; do
  IFS='|' read -r NAME CONFIG_VAL IS_FP <<< "${CONFIGS[$i]}"
  IDX=$((i + 1))
  BUILD_LOG="${LOG_DIR}/${NAME}_verilator.log"
  SIM_BINARY="${VERILATOR_DIR}/simulator-chipyard.harness-${CONFIG}"
  CFG_OUTPUT_DIR="${OUTPUT_DIR}/${NAME}"

  log "========== [$IDX/$TOTAL] ${NAME} =========="

  # Skip if already built
  if [[ "$FORCE" == false && -f "${CFG_OUTPUT_DIR}/${NAME}_simulator" ]]; then
    log "  Already built. Skipping. (--force to rebuild)"
    SKIPPED=$((SKIPPED + 1))
    continue
  fi

  # Patch CustomConfigs.scala with named config
  patch_custom_config "$CONFIG_VAL"
  if ! grep -q "val customConfig = ${CONFIG_VAL}" "$CUSTOM_CONFIGS"; then
    log "  ERROR: Failed to patch CustomConfigs.scala → ${CONFIG_VAL}"
    FAILED=$((FAILED + 1))
    continue
  fi
  log "  Patched CustomConfigs.scala → val customConfig = ${CONFIG_VAL}"

  # Patch SimpleFloatMul.scala
  if [[ "$IS_FP" == "yes" ]]; then
    patch_simple_float_mul "true"
    log "  Patched SimpleFloatMul.scala → useHardfloat=true (FP path)"
  else
    patch_simple_float_mul "false"
    log "  SimpleFloatMul.scala → defaults (INT path)"
  fi

  # Dry-run: show config and skip build
  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Config patched. Skipping build."
    grep "val customConfig" "$CUSTOM_CONFIGS" | head -1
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
    echo "${NAME},SUCCESS,${START_FMT},${END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

    # Create per-config output directory
    mkdir -p "$CFG_OUTPUT_DIR"

    # 1. Simulator binary
    if [[ -f "$SIM_BINARY" ]]; then
      cp "$SIM_BINARY" "${CFG_OUTPUT_DIR}/${NAME}_simulator"
      SIM_SIZE=$(du -h "$SIM_BINARY" | cut -f1)
      log "  Simulator: ${CFG_OUTPUT_DIR}/${NAME}_simulator (${SIM_SIZE})"
    else
      FOUND_SIM=$(ls -1 "${VERILATOR_DIR}/simulator-"*"${CONFIG}"* 2>/dev/null | head -1)
      if [[ -n "$FOUND_SIM" ]]; then
        cp "$FOUND_SIM" "${CFG_OUTPUT_DIR}/${NAME}_simulator"
        log "  Simulator (found): ${CFG_OUTPUT_DIR}/${NAME}_simulator"
      else
        log "  WARNING: Simulator binary not found"
        FAILED=$((FAILED + 1))
        continue
      fi
    fi

    # 2. gemmini_params.h
    if [[ -f "$GEMMINI_PARAMS_H" ]]; then
      cp "$GEMMINI_PARAMS_H" "${CFG_OUTPUT_DIR}/gemmini_params.h"
      log "  gemmini_params.h archived"
    else
      log "  WARNING: gemmini_params.h not found"
    fi

    # 3. generated-src
    GEN_SRC_BUILD="${GENERATED_SRC_DIR}/${LONG_NAME}"
    if [[ -d "$GEN_SRC_BUILD" ]]; then
      cp -r "$GEN_SRC_BUILD" "${CFG_OUTPUT_DIR}/generated-src"
      GEN_SRC_SIZE=$(du -sh "$GEN_SRC_BUILD" | cut -f1)
      log "  generated-src archived (${GEN_SRC_SIZE})"
    else
      log "  WARNING: generated-src not found at $GEN_SRC_BUILD"
    fi

    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log "  Build FAILED (${ELAPSED_MIN} min, ${ELAPSED_SEC} sec). See: $BUILD_LOG"
    echo "${NAME},FAILED,${START_FMT},${END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
    log "  --- Last 40 lines of build log ---"
    tail -40 "$BUILD_LOG" | tee -a "${LOG_DIR}/build_original.log"
    log "  --- End of build log tail ---"
    FAILED=$((FAILED + 1))
  fi
done

# === SSD backup =============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TS=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_verilator_builds/original_simulators_${TS}"
  mkdir -p "$SSD_DEST"
  cp "$TIMING_CSV" "$SSD_DEST/" 2>/dev/null || true
  cp -r "$LOG_DIR" "$SSD_DEST/" 2>/dev/null || true
  for cfg_dir in "${OUTPUT_DIR}"/INT8* "${OUTPUT_DIR}"/FP16*; do
    [[ -d "$cfg_dir" ]] && cp -r "$cfg_dir" "$SSD_DEST/" 2>/dev/null || true
  done
  log "SSD backup: $SSD_DEST"
elif [[ "$DRY_RUN" == false ]]; then
  log "WARNING: SSD not mounted at $SSD_MOUNT — skipping backup."
fi

# === Summary ================================================================

log "================================================================"
log "BUILD COMPLETE"
log "  Total:     $TOTAL"
log "  Succeeded: $SUCCEEDED"
log "  Failed:    $FAILED"
log "  Skipped:   $SKIPPED"
log "  Output:    $OUTPUT_DIR"
log "================================================================"

if [[ "$DRY_RUN" == false ]]; then
  echo ""
  echo "Per-config artifacts:"
  for cfg_dir in "${OUTPUT_DIR}"/INT8* "${OUTPUT_DIR}"/FP16*; do
    if [[ -d "$cfg_dir" ]]; then
      cfg_base=$(basename "$cfg_dir")
      echo "  ${cfg_base}/"
      [[ -f "${cfg_dir}/${cfg_base}_simulator" ]] && echo "    simulator:      ${cfg_dir}/${cfg_base}_simulator"
      [[ -f "${cfg_dir}/gemmini_params.h" ]]      && echo "    gemmini_params: ${cfg_dir}/gemmini_params.h"
      [[ -d "${cfg_dir}/generated-src" ]]          && echo "    generated-src:  ${cfg_dir}/generated-src/"
    fi
  done
  echo ""
  echo "Timing:"
  column -t -s',' "$TIMING_CSV" 2>/dev/null || cat "$TIMING_CSV"
fi
