#!/bin/bash
# ===========================================================================
# Batch MBM + Exact Float Bitstream Generation for Gemmini on Genesys2
# ===========================================================================
# Builds 6 FPGA bitstreams — 3 float precisions × 2 multiplier types:
#
#   MBM (Mitchell's approximate multiplier):
#     1. FP8_E4M3_MBM   — Float(4,4) mul × Float(5,11) accum  (k=4)
#     2. BF16_MBM        — Float(8,8) mul × Float(8,24) accum  (k=8)
#     3. FP16_MBM        — Float(5,11) mul × Float(8,24) accum (k=11)
#
#   Exact (hardfloat MulAddRecFN):
#     4. FP8_E4M3_exact  — Float(4,4) mul × Float(5,11) accum
#     5. BF16_exact      — Float(8,8) mul × Float(8,24) accum
#     6. FP16_exact      — Float(5,11) mul × Float(8,24) accum
#
# All builds use GemminiRocketGENESYS2Config @ 30 MHz.
# The script patches CustomConfigs.scala and SimpleFloatMul.scala per build,
# and restores originals on exit.
#
# Usage:
#   ./batch_mbm_float_bitstream.sh                 # build all (skip already built)
#   ./batch_mbm_float_bitstream.sh --force          # rebuild everything
#   ./batch_mbm_float_bitstream.sh --dry-run        # show patches only, no build
#   ./batch_mbm_float_bitstream.sh FP16_MBM         # build a single config
#   ./batch_mbm_float_bitstream.sh BF16_exact       # build a single config
# ===========================================================================

set -euo pipefail

# === Configuration =========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIG="GemminiRocketGENESYS2Config"
PBUS_CLK=35000000  # matches WithFPGAFrequency(35)

# Key paths
SIMPLE_FLOAT_MUL="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomFloatMultiplier/SimpleFloatMul.scala"
CUSTOM_CONFIGS="${CHIPYARD_ROOT}/generators/gemmini/src/main/scala/gemmini/CustomConfigs.scala"
FPGA_DIR="${CHIPYARD_ROOT}/fpga"
OUTPUT_DIR="${CHIPYARD_ROOT}/fpga/mbm_float_bitstreams"
LOG_DIR="${OUTPUT_DIR}/logs"
GENERATED_DIR="${FPGA_DIR}/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.${CONFIG}"

# SSD backup mount point
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === Build Configuration Table =============================================
# Each entry: "NAME|GEMMINI_CONFIG|USE_HARDFLOAT|USE_MBM|EXP_WIDTH|SIG_WIDTH|K"
#
# For exact (hardfloat) builds, expWidth/sigWidth/k are still set for
# consistency but are ignored by Arithmetic.scala when useHardfloat=true.
BUILD_CONFIGS=(
  "FP8_E4M3_MBM|smallFP8E4M3GemminiV|false|true|4|4|4"
  "BF16_MBM|smallBF16GemminiV|false|true|8|8|8"
  "FP16_MBM|smallFP16GemminiV|false|true|5|11|11"
  "FP8_E4M3_exact|smallFP8E4M3GemminiV|true|false|4|4|4"
  "BF16_exact|smallBF16GemminiV|true|false|8|8|8"
  "FP16_exact|smallFP16GemminiV|true|false|5|11|11"
)

# === Parse arguments ========================================================
FORCE=false
DRY_RUN=false
SINGLE_BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)   FORCE=true; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [CONFIG_NAME]"
      echo "  --force        Rebuild even if bitstream already exists"
      echo "  --dry-run      Show patches only, do not build"
      echo "  CONFIG_NAME    Build only this config (e.g. FP16_MBM, BF16_exact)"
      echo ""
      echo "Available configs:"
      for entry in "${BUILD_CONFIGS[@]}"; do
        IFS='|' read -r name gemmini_cfg hardfloat mbm exp sig k <<< "$entry"
        if [[ "$hardfloat" == "true" ]]; then
          printf "  %-20s  %s  (exact hardfloat)\n" "$name" "$gemmini_cfg"
        else
          printf "  %-20s  %s  (MBM k=%s)\n" "$name" "$gemmini_cfg" "$k"
        fi
      done
      exit 0
      ;;
    *)
      # Treat as a single build name
      SINGLE_BUILD="$1"; shift ;;
  esac
done

# Filter to single build if specified
if [[ -n "$SINGLE_BUILD" ]]; then
  FOUND=false
  for entry in "${BUILD_CONFIGS[@]}"; do
    IFS='|' read -r name _ _ _ _ _ _ <<< "$entry"
    if [[ "$name" == "$SINGLE_BUILD" ]]; then
      BUILD_CONFIGS=("$entry")
      FOUND=true
      break
    fi
  done
  if [[ "$FOUND" == false ]]; then
    echo "ERROR: Unknown config '$SINGLE_BUILD'"
    echo "Valid configs: $(for e in "${BUILD_CONFIGS[@]}"; do IFS='|' read -r n _ <<< "$e"; echo -n "$n "; done)"
    exit 1
  fi
fi

# === Helper functions =======================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_mbm_float_build.log"
}

# Patch SimpleFloatMul.scala with the given flag/parameter values
patch_simple_float_mul() {
  local use_hardfloat="$1"
  local use_mbm="$2"
  local exp_width="$3"
  local sig_width="$4"
  local k_val="$5"

  sed -i "s/val useHardfloat: Boolean = .*/val useHardfloat: Boolean = ${use_hardfloat}/" "$SIMPLE_FLOAT_MUL"
  sed -i "s/val useMBM: Boolean = .*/val useMBM: Boolean = ${use_mbm}/" "$SIMPLE_FLOAT_MUL"
  # Disable other multiplier paths when not needed
  sed -i "s/val useIntVerilog: Boolean = .*/val useIntVerilog: Boolean = false/" "$SIMPLE_FLOAT_MUL"
  sed -i "s/val useVerilogMantissa: Boolean = .*/val useVerilogMantissa: Boolean = false/" "$SIMPLE_FLOAT_MUL"
  # Set format parameters
  sed -i "s/val expWidth: Int = .*/val expWidth: Int = ${exp_width}/" "$SIMPLE_FLOAT_MUL"
  sed -i "s/val sigWidth: Int = .*/val sigWidth: Int = ${sig_width}/" "$SIMPLE_FLOAT_MUL"
  sed -i "s/val k: Int = .*/val k: Int = ${k_val}/" "$SIMPLE_FLOAT_MUL"
}

# Patch CustomConfigs.scala to use the given Gemmini config
patch_custom_configs() {
  local gemmini_cfg="$1"
  sed -i "s/val customConfig = .*/val customConfig = ${gemmini_cfg}/" "$CUSTOM_CONFIGS"
}

# Verify patches were applied correctly
verify_patches() {
  local name="$1"
  local gemmini_cfg="$2"
  local use_hardfloat="$3"
  local use_mbm="$4"
  local exp_width="$5"
  local sig_width="$6"
  local k_val="$7"

  local ok=true

  grep -q "val customConfig = ${gemmini_cfg}" "$CUSTOM_CONFIGS" || {
    log "  ERROR: customConfig patch failed for $name"; ok=false; }
  grep -q "val useHardfloat: Boolean = ${use_hardfloat}" "$SIMPLE_FLOAT_MUL" || {
    log "  ERROR: useHardfloat patch failed for $name"; ok=false; }
  grep -q "val useMBM: Boolean = ${use_mbm}" "$SIMPLE_FLOAT_MUL" || {
    log "  ERROR: useMBM patch failed for $name"; ok=false; }
  grep -q "val expWidth: Int = ${exp_width}" "$SIMPLE_FLOAT_MUL" || {
    log "  ERROR: expWidth patch failed for $name"; ok=false; }
  grep -q "val sigWidth: Int = ${sig_width}" "$SIMPLE_FLOAT_MUL" || {
    log "  ERROR: sigWidth patch failed for $name"; ok=false; }
  grep -q "val k: Int = ${k_val}" "$SIMPLE_FLOAT_MUL" || {
    log "  ERROR: k patch failed for $name"; ok=false; }

  [[ "$ok" == true ]]
}

# === Cleanup trap ===========================================================

cleanup() {
  log "Restoring original files..."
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

[[ -f "$SIMPLE_FLOAT_MUL" ]] || { echo "ERROR: SimpleFloatMul.scala not found at $SIMPLE_FLOAT_MUL"; exit 1; }
[[ -f "$CUSTOM_CONFIGS" ]]   || { echo "ERROR: CustomConfigs.scala not found at $CUSTOM_CONFIGS"; exit 1; }

# Verify all referenced Gemmini configs exist in CustomConfigs.scala
for entry in "${BUILD_CONFIGS[@]}"; do
  IFS='|' read -r name gemmini_cfg _ _ _ _ _ <<< "$entry"
  grep -q "$gemmini_cfg" "$CUSTOM_CONFIGS" || {
    echo "ERROR: '$gemmini_cfg' not found in $CUSTOM_CONFIGS (needed for $name)"
    exit 1
  }
done

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

# CSV timing file
TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "config_name,gemmini_config,multiplier_type,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "Batch MBM + Exact Float Bitstream Generation"
log "  Chipyard root: $CHIPYARD_ROOT"
log "  FPGA config:   $CONFIG @ 35 MHz"
log "  Builds:        ${#BUILD_CONFIGS[@]} configurations"
log "  Force:         $FORCE"
log "  Dry run:       $DRY_RUN"
log ""
log "  Build list:"
for entry in "${BUILD_CONFIGS[@]}"; do
  IFS='|' read -r name gemmini_cfg hardfloat mbm exp sig k <<< "$entry"
  if [[ "$hardfloat" == "true" ]]; then
    log "    $name  →  $gemmini_cfg  (exact hardfloat)"
  else
    log "    $name  →  $gemmini_cfg  (MBM exp=$exp sig=$sig k=$k)"
  fi
done
log "================================================================"

# Check disk space
AVAIL_GB=$(df --output=avail -BG "$FPGA_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 30 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. Recommend at least 30GB for ${#BUILD_CONFIGS[@]} builds."
fi

# === Backup originals =======================================================

cp "$SIMPLE_FLOAT_MUL" "${SIMPLE_FLOAT_MUL}.orig.bak"
cp "$CUSTOM_CONFIGS"   "${CUSTOM_CONFIGS}.orig.bak"
log "Backed up SimpleFloatMul.scala and CustomConfigs.scala"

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

# === Prepare SSD destination (once, before build loop) ======================

SSD_DEST=""
if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_fpga_builds/mbm_float_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST" "${SSD_DEST}/logs" "${SSD_DEST}/reports"
  log "SSD destination: $SSD_DEST"
  log "  Each bitstream will be copied here immediately after build."
elif [[ "$DRY_RUN" == false ]]; then
  log "WARNING: SSD not mounted at $SSD_MOUNT — bitstreams will only be in $OUTPUT_DIR"
fi

# === Main build loop ========================================================

TOTAL=${#BUILD_CONFIGS[@]}
SUCCEEDED=0
FAILED=0
SKIPPED=0

for i in "${!BUILD_CONFIGS[@]}"; do
  IFS='|' read -r NAME GEMMINI_CFG USE_HARDFLOAT USE_MBM EXP_WIDTH SIG_WIDTH K_VAL <<< "${BUILD_CONFIGS[$i]}"
  BUILD_IDX=$((i + 1))
  BUILD_LOG="${LOG_DIR}/${NAME}_build.log"

  if [[ "$USE_HARDFLOAT" == "true" ]]; then
    MUL_TYPE="exact"
  else
    MUL_TYPE="MBM"
  fi

  log "========== [$BUILD_IDX/$TOTAL] ${NAME} =========="
  log "  Gemmini config:  $GEMMINI_CFG"
  log "  Multiplier type: $MUL_TYPE"
  if [[ "$MUL_TYPE" == "MBM" ]]; then
    log "  MBM params:      expWidth=$EXP_WIDTH, sigWidth=$SIG_WIDTH, k=$K_VAL"
  fi

  # Skip if already built (resume support)
  if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${NAME}.bit" ]]; then
    log "  Bitstream already exists. Skipping. (Use --force to rebuild)"
    SKIPPED=$((SKIPPED + 1))
    continue
  fi

  # === Patch source files ===
  log "  Patching CustomConfigs.scala: customConfig → $GEMMINI_CFG"
  patch_custom_configs "$GEMMINI_CFG"

  log "  Patching SimpleFloatMul.scala: useHardfloat=$USE_HARDFLOAT useMBM=$USE_MBM exp=$EXP_WIDTH sig=$SIG_WIDTH k=$K_VAL"
  patch_simple_float_mul "$USE_HARDFLOAT" "$USE_MBM" "$EXP_WIDTH" "$SIG_WIDTH" "$K_VAL"

  # Verify patches
  if ! verify_patches "$NAME" "$GEMMINI_CFG" "$USE_HARDFLOAT" "$USE_MBM" "$EXP_WIDTH" "$SIG_WIDTH" "$K_VAL"; then
    log "  ERROR: Patch verification failed. Skipping $NAME."
    FAILED=$((FAILED + 1))
    continue
  fi
  log "  Patches verified OK"

  # Dry-run: show patches and skip build
  if [[ "$DRY_RUN" == true ]]; then
    log "  [DRY-RUN] Patches applied. Skipping build."
    echo "--- CustomConfigs.scala (customConfig line) ---"
    grep 'val customConfig = ' "$CUSTOM_CONFIGS"
    echo "--- SimpleFloatMul.scala (key lines) ---"
    grep -E 'val (useHardfloat|useMBM|useIntVerilog|useVerilogMantissa|expWidth|sigWidth|k):' "$SIMPLE_FLOAT_MUL"
    echo "--- end ---"
    echo ""
    SUCCEEDED=$((SUCCEEDED + 1))
    continue
  fi

  # === Run the actual build ===
  BUILD_START=$(date +%s)

  cd "$FPGA_DIR"
  log "  Cleaning previous build..."
  make clean >> "$BUILD_LOG" 2>&1 || true

  log "  Starting bitstream build for $NAME..."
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
    echo "${NAME},${GEMMINI_CFG},${MUL_TYPE},SUCCESS,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

    # Copy bitstream
    BIT_FILE="${GENERATED_DIR}/obj/GENESYS2FPGATestHarness.bit"
    if [[ -f "$BIT_FILE" ]]; then
      cp "$BIT_FILE" "${OUTPUT_DIR}/${NAME}.bit"
      log "  Bitstream: ${OUTPUT_DIR}/${NAME}.bit"
    else
      # Fallback: grab first .bit file found
      FIRST_BIT=$(find "${GENERATED_DIR}/obj/" -maxdepth 1 -name '*.bit' -print -quit 2>/dev/null)
      if [[ -n "$FIRST_BIT" ]]; then
        cp "$FIRST_BIT" "${OUTPUT_DIR}/${NAME}.bit"
        log "  Bitstream: ${OUTPUT_DIR}/${NAME}.bit (from $(basename "$FIRST_BIT"))"
      else
        log "  WARNING: Build succeeded but .bit file not found"
        FAILED=$((FAILED + 1))
        continue
      fi
    fi

    # Copy Vivado reports (multiple files → directory is fine)
    mkdir -p "${OUTPUT_DIR}/reports/${NAME}"
    cp "${GENERATED_DIR}/obj/"*.rpt "${OUTPUT_DIR}/reports/${NAME}/" 2>/dev/null || true
    cp "${GENERATED_DIR}/obj/"*.log "${OUTPUT_DIR}/reports/${NAME}/" 2>/dev/null || true
    if ls "${OUTPUT_DIR}/reports/${NAME}/"*.rpt 1>/dev/null 2>&1; then
      log "  Reports: ${OUTPUT_DIR}/reports/${NAME}/"
    fi

    # Copy DTS (single file expected, use find to be safe)
    FIRST_DTS=$(find "${GENERATED_DIR}/" -maxdepth 1 -name '*.dts' -print -quit 2>/dev/null)
    if [[ -n "$FIRST_DTS" ]]; then
      cp "$FIRST_DTS" "${OUTPUT_DIR}/${NAME}.dts"
    fi

    # Compile DTB if dtc is available
    if command -v dtc >/dev/null 2>&1 && [[ -f "${OUTPUT_DIR}/${NAME}.dts" ]]; then
      dtc -I dts -O dtb -o "${OUTPUT_DIR}/${NAME}.dtb" "${OUTPUT_DIR}/${NAME}.dts" 2>/dev/null || true
    fi

    # Copy DCP (design checkpoint — may be multiple; grab the first one)
    FIRST_DCP=$(find "${GENERATED_DIR}/obj/" -maxdepth 1 -name '*.dcp' -print -quit 2>/dev/null)
    if [[ -n "$FIRST_DCP" ]]; then
      cp "$FIRST_DCP" "${OUTPUT_DIR}/${NAME}.dcp"
      log "  DCP: ${OUTPUT_DIR}/${NAME}.dcp"
      cp "$FIRST_DCP" "${OUTPUT_DIR}/reports/${NAME}/${NAME}.dcp"
    fi

    # === Immediate SSD backup for this build ===
    if [[ -n "$SSD_DEST" ]]; then
      cp "${OUTPUT_DIR}/${NAME}.bit" "${SSD_DEST}/${NAME}.bit"
      [[ -f "${OUTPUT_DIR}/${NAME}.dts" ]] && cp "${OUTPUT_DIR}/${NAME}.dts" "${SSD_DEST}/${NAME}.dts"
      [[ -f "${OUTPUT_DIR}/${NAME}.dtb" ]] && cp "${OUTPUT_DIR}/${NAME}.dtb" "${SSD_DEST}/${NAME}.dtb"
      [[ -f "${OUTPUT_DIR}/${NAME}.dcp" ]] && cp "${OUTPUT_DIR}/${NAME}.dcp" "${SSD_DEST}/${NAME}.dcp"
      if [[ -d "${OUTPUT_DIR}/reports/${NAME}" ]]; then
        cp -r "${OUTPUT_DIR}/reports/${NAME}" "${SSD_DEST}/reports/${NAME}"
      fi
      cp "$TIMING_CSV" "${SSD_DEST}/build_timing.csv" 2>/dev/null || true
      cp "${LOG_DIR}/${NAME}_build.log" "${SSD_DEST}/logs/" 2>/dev/null || true
      log "  >>> SSD: ${SSD_DEST}/${NAME}.bit — READY to program FPGA"
    fi

    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log "  Build FAILED (${ELAPSED_MIN} min). See: $BUILD_LOG"
    echo "${NAME},${GEMMINI_CFG},${MUL_TYPE},FAILED,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
    FAILED=$((FAILED + 1))
  fi
done

# === Final SSD sync (timing CSV + batch log) ================================

if [[ "$DRY_RUN" == false && -n "$SSD_DEST" ]]; then
  cp "$TIMING_CSV" "${SSD_DEST}/build_timing.csv" 2>/dev/null || true
  cp "${LOG_DIR}/batch_mbm_float_build.log" "${SSD_DEST}/logs/" 2>/dev/null || true
  log "SSD final sync complete: $SSD_DEST"
fi

# === Summary ================================================================

log "================================================================"
log "BATCH MBM + EXACT FLOAT BUILD COMPLETE"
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
  echo "To verify builds produced different bitstreams:"
  echo "  md5sum ${OUTPUT_DIR}/*.bit"
fi
