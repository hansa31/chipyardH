#!/bin/bash
# ===========================================================================
# Batch Approximate Multiplier Bitstream Generation — INT4 / INT6 Truncation
# ===========================================================================
# Sweeps 6 (config × precision) combinations against 5 EvoApprox INT8-signed
# Pareto-optimal multipliers, applying input-truncation wrappers so a single
# 8×8 multiplier core is re-used with reduced input precision.
#
# Gemmini hardware topologies (defined in Configs.scala, 30 MHz):
#   GemminiRocketGENESYS2Config8x8INT8acc    — 8×8   mesh, INT8 accum
#   GemminiRocketGENESYS2Config8x8INT16acc   — 8×8   mesh, INT16 accum
#   GemminiRocketGENESYS2Config16x16INT8acc  — 16×16 mesh, INT8 accum
#   GemminiRocketGENESYS2Config16x16INT16acc — 16×16 mesh, INT16 accum
#
# Build matrix (6 rows × 5 multipliers = 30 bitstreams):
#   8x8_INT8acc  + INT4 truncation:  mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#   8x8_INT8acc  + INT6 truncation:  mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#   8x8_INT16acc + INT6 truncation:  mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#   16x16_INT8acc  + INT4:           mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#   16x16_INT8acc  + INT6:           mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#   16x16_INT16acc + INT6:           mul8s_1KV8 1KV9 1KVA 1KVP 1L2J
#
# Usage:
#   ./batch_approx_int46_bitstream.sh                   # build all (skip existing)
#   ./batch_approx_int46_bitstream.sh --force           # rebuild everything
#   ./batch_approx_int46_bitstream.sh --dry-run         # generate wrappers only
#   ./batch_approx_int46_bitstream.sh --dry-run mul8s_1KV8  # dry-run one multiplier
# ===========================================================================

set -euo pipefail

# === Configuration ==========================================================
CHIPYARD_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PBUS_CLK=30000000   # matches WithFPGAFrequency(30)

# Key paths
VERILOG_MUL_SRC="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/VerilogMul.v"
FPGA_DIR="${CHIPYARD_ROOT}/fpga"
OUTPUT_DIR="${CHIPYARD_ROOT}/fpga/approx_int46_bitstreams"
LOG_DIR="${OUTPUT_DIR}/logs"

# Pareto directories for 8x8_signed (source multiplier cores)
PARETO_BASE="${CHIPYARD_ROOT}/generators/gemmini/src/main/resources/vsrc/8x8_signed"
PARETO_DIRS=(
  "${PARETO_BASE}/pareto_pwr_ep"
  "${PARETO_BASE}/pareto_pwr_mae"
  "${PARETO_BASE}/pareto_pwr_mre"
  "${PARETO_BASE}/pareto_pwr_mse"
  "${PARETO_BASE}/pareto_pwr_wce"
)

# 5 best non-exact INT8 signed multipliers, sorted ascending by MAE%:
#   mul8s_1KV8 → MAE=0.0018%  WCE=0.0076%   (Pareto MAE/MRE/MSE/WCE)
#   mul8s_1KV9 → MAE=0.0064%  WCE=0.026%    (Pareto MAE/MRE/MSE/WCE)
#   mul8s_1KVA → MAE=0.019%   WCE=0.075%    (Pareto MSE/WCE)
#   mul8s_1KVP → MAE=0.051%   WCE=0.21%     (Pareto MAE/EP)
#   mul8s_1L2J → MAE=0.081%   WCE=0.39%     (Pareto MAE/EP/WCE)
MULTIPLIERS=(
  mul8s_1KV8
  mul8s_1KV9
  mul8s_1KVA
  mul8s_1KVP
  mul8s_1L2J
)

# Build matrix: "CONFIG:PRECISION"
# INT8 accum configs accept INT4 and INT6 truncation.
# INT16 accum configs use INT6 truncation (INT6 × INT16 is the meaningful combo).
# NOTE: no underscores in config names — Chipyard's --legacy-configs resolver
#       splits class names on '_' and treats each segment as a separate config.
BUILD_COMBOS=(
  "GemminiRocketGENESYS2Config8x8INT8acc:4"
  "GemminiRocketGENESYS2Config8x8INT8acc:6"
  "GemminiRocketGENESYS2Config8x8INT16acc:6"
  "GemminiRocketGENESYS2Config16x16INT8acc:4"
  "GemminiRocketGENESYS2Config16x16INT8acc:6"
  "GemminiRocketGENESYS2Config16x16INT16acc:6"
)

# SSD backup mount point
SSD_MOUNT="/media/hansa/SanDisk1TBH"

# === Parse arguments =========================================================
FORCE=false
DRY_RUN=false
SINGLE_MUL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)   FORCE=true;   shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    mul8s_*)   SINGLE_MUL="$1"; shift ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run] [mul8s_XXXX]"
      echo "  --force      Rebuild even if bitstream already exists"
      echo "  --dry-run    Generate wrappers only, do not invoke Vivado"
      echo "  mul8s_XXXX   Restrict to a single multiplier across all combos"
      exit 0
      ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

if [[ -n "$SINGLE_MUL" ]]; then
  MULTIPLIERS=("$SINGLE_MUL")
fi

# === Helper functions ========================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${LOG_DIR}/batch_build.log"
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

# Generate VerilogMul.v with optional input truncation.
# PRECISION=8 → full INT8 (passthrough, same as original batch script)
# PRECISION=6 → inputs sign-truncated to 6 bits then sign-extended to 8
# PRECISION=4 → inputs sign-truncated to 4 bits then sign-extended to 8
generate_wrapper() {
  local mul_name="$1"
  local approx_src="$2"
  local precision="$3"
  local output_file="$4"

  # Build the truncation block depending on precision
  local trunc_block
  if [[ "$precision" -eq 8 ]]; then
    trunc_block="  // No truncation — full INT8 inputs passed directly.
  wire signed [7:0] a_in = a;
  wire signed [7:0] b_in = b;"
  else
    trunc_block="  // Truncate to INT${precision}: keep the lower ${precision} bits and sign-extend back to 8 bits.
  // e.g., for PREC=6: a_trunc = a[5:0] then sign-extend bit5 into bits[7:6].
  wire signed [7:0] a_in = {{${precision}{a[${precision}-1]}}, a[${precision}-1:0]};
  wire signed [7:0] b_in = {{${precision}{b[${precision}-1]}}, b[${precision}-1:0]};"
  fi

  # Resolve concrete bit indices for Verilog (no parametric {n{...}} in some older tools)
  local hi=$(( precision - 1 ))
  local ext=$(( 8 - precision ))
  if [[ "$precision" -ne 8 ]]; then
    trunc_block="  // INT${precision} truncation: sign-extend lower ${precision} bits back to 8.
  wire signed [7:0] a_in;
  wire signed [7:0] b_in;
  assign a_in = { {${ext}{a[${hi}]}}, a[${hi}:0] };
  assign b_in = { {${ext}{b[${hi}]}}, b[${hi}:0] };"
  else
    trunc_block="  // No truncation — full INT8 passed directly.
  wire signed [7:0] a_in = a;
  wire signed [7:0] b_in = b;"
  fi

  cat > "$output_file" << WRAPPER_EOF
// ============================================================================
// VerilogMul wrapper — approximate multiplier: ${mul_name}  precision: INT${precision}
// Auto-generated by batch_approx_int46_bitstream.sh on $(date '+%Y-%m-%d %H:%M:%S')
// Source: ${approx_src}
// ============================================================================

// ==== EvoApprox multiplier core ====
$(cat "$approx_src")
// ==== End multiplier core ====

// ==== VerilogMul wrapper (matches Chisel BlackBox interface) ====
module VerilogMul #(
  parameter WIDTH     = 8,
  parameter PRECISION = ${precision}
)(
  input  signed [WIDTH-1:0]   a,
  input  signed [WIDTH-1:0]   b,
  output signed [2*WIDTH-1:0] result
);

${trunc_block}

  ${mul_name} approx_mul_inst (
    .A(a_in),
    .B(b_in),
    .O(result)
  );

endmodule
WRAPPER_EOF
}

# === Cleanup trap ============================================================

cleanup() {
  log "Restoring original VerilogMul.v..."
  if [[ -f "${VERILOG_MUL_SRC}.orig.bak" ]]; then
    cp "${VERILOG_MUL_SRC}.orig.bak" "$VERILOG_MUL_SRC"
    rm "${VERILOG_MUL_SRC}.orig.bak"
    log "Original VerilogMul.v restored."
  fi
}
trap cleanup EXIT SIGINT SIGTERM

# === Pre-flight checks =======================================================

[[ -f "$VERILOG_MUL_SRC" ]] || { echo "ERROR: VerilogMul.v not found at $VERILOG_MUL_SRC"; exit 1; }
[[ -d "$PARETO_BASE" ]]     || { echo "ERROR: 8x8_signed directory not found at $PARETO_BASE"; exit 1; }

mkdir -p "$OUTPUT_DIR" "$LOG_DIR"

TIMING_CSV="${OUTPUT_DIR}/build_timing.csv"
if [[ ! -f "$TIMING_CSV" ]]; then
  echo "config,precision,multiplier,status,start_time,end_time,elapsed_seconds,elapsed_minutes" > "$TIMING_CSV"
fi

log "================================================================"
log "INT4/INT6 Approximate Multiplier Batch Bitstream Generation"
log "  Chipyard root : $CHIPYARD_ROOT"
log "  Build combos  : ${#BUILD_COMBOS[@]}"
log "  Multipliers   : ${#MULTIPLIERS[@]}"
log "  Total builds  : $(( ${#BUILD_COMBOS[@]} * ${#MULTIPLIERS[@]} ))"
log "  Force         : $FORCE"
log "  Dry run       : $DRY_RUN"
log "================================================================"

# Disk-space check
AVAIL_GB=$(df --output=avail -BG "$FPGA_DIR" | tail -1 | tr -d ' G')
if (( AVAIL_GB < 40 )); then
  log "WARNING: Only ${AVAIL_GB}GB available. 30+ builds may need 60+ GB."
fi

# Backup original VerilogMul.v
cp "$VERILOG_MUL_SRC" "${VERILOG_MUL_SRC}.orig.bak"
log "Backed up original VerilogMul.v"

# === Environment setup (skip for dry-run) ====================================

if [[ "$DRY_RUN" == false ]]; then
  log "Sourcing chipyard environment..."
  cd "$CHIPYARD_ROOT"
  set +u
  source env.sh
  set -u

  if [[ -f /tools/Xilinx/Vivado/2021.2/settings64.sh ]]; then
    source /tools/Xilinx/Vivado/2021.2/settings64.sh
  else
    log "WARNING: Vivado settings64.sh not found at expected path"
    command -v vivado >/dev/null 2>&1 || { log "ERROR: vivado not in PATH"; exit 1; }
  fi

  # Build sdboot once (clock-frequency-specific)
  log "Building sdboot for PBUS_CLK=${PBUS_CLK}..."
  cd "${CHIPYARD_ROOT}/fpga/src/main/resources/genesys2/sdboot"
  make clean
  make PBUS_CLK=$PBUS_CLK
  log "sdboot build complete."
fi

# === Main build loop =========================================================

TOTAL=$(( ${#BUILD_COMBOS[@]} * ${#MULTIPLIERS[@]} ))
SUCCEEDED=0
FAILED=0
SKIPPED=0
BUILD_NUM=0

for COMBO in "${BUILD_COMBOS[@]}"; do
  CONFIG="${COMBO%%:*}"
  PRECISION="${COMBO##*:}"

  GENERATED_DIR="${FPGA_DIR}/generated-src/chipyard.fpga.genesys2.GENESYS2FPGATestHarness.${CONFIG}"

  for MUL_NAME in "${MULTIPLIERS[@]}"; do
    BUILD_NUM=$(( BUILD_NUM + 1 ))
    LABEL="${CONFIG}_INT${PRECISION}mul_${MUL_NAME}"
    BUILD_LOG="${LOG_DIR}/${LABEL}_build.log"

    log "========== [$BUILD_NUM/$TOTAL]  $LABEL =========="

    # Skip if already built
    if [[ "$FORCE" == false && -f "${OUTPUT_DIR}/${LABEL}.bit" ]]; then
      log "  Bitstream exists, skipping. (--force to rebuild)"
      SKIPPED=$(( SKIPPED + 1 ))
      continue
    fi

    # Locate the EvoApprox .v source
    APPROX_SRC=$(find_approx_mul_file "$MUL_NAME") || {
      log "  ERROR: ${MUL_NAME}.v not found in any Pareto directory. Skipping."
      SKIPPED=$(( SKIPPED + 1 ))
      continue
    }
    log "  Multiplier source : $APPROX_SRC"
    log "  Precision         : INT${PRECISION}"

    # Generate the combined VerilogMul.v wrapper
    generate_wrapper "$MUL_NAME" "$APPROX_SRC" "$PRECISION" "$VERILOG_MUL_SRC"
    log "  Generated VerilogMul.v"

    # Optional syntax check
    if command -v iverilog >/dev/null 2>&1; then
      if iverilog -t null "$VERILOG_MUL_SRC" 2>/dev/null; then
        log "  Verilog syntax: OK"
      else
        log "  WARNING: Verilog syntax issue — continuing anyway"
      fi
    fi

    if [[ "$DRY_RUN" == true ]]; then
      log "  [DRY-RUN] Wrapper generated. Skipping Vivado build."
      echo "--- VerilogMul.v for ${LABEL} ---"
      cat "$VERILOG_MUL_SRC"
      echo "--- end ---"
      SUCCEEDED=$(( SUCCEEDED + 1 ))
      continue
    fi

    # Run Vivado build
    BUILD_START=$(date +%s)
    cd "$FPGA_DIR"
    log "  Cleaning previous build artifacts..."
    make clean >> "$BUILD_LOG" 2>&1 || true

    log "  Starting Vivado bitstream build..."
    set +e
    make SUB_PROJECT=genesys2 CONFIG="$CONFIG" bitstream -j$(nproc) >> "$BUILD_LOG" 2>&1
    BUILD_RC=$?
    set -e

    BUILD_END=$(date +%s)
    ELAPSED_SEC=$(( BUILD_END - BUILD_START ))
    ELAPSED_MIN=$(( ELAPSED_SEC / 60 ))
    BUILD_START_FMT=$(date -d "@$BUILD_START" '+%Y-%m-%d %H:%M:%S')
    BUILD_END_FMT=$(date -d "@$BUILD_END"   '+%Y-%m-%d %H:%M:%S')

    if [[ $BUILD_RC -eq 0 ]]; then
      log "  Build SUCCEEDED (${ELAPSED_MIN} min)"
      echo "${CONFIG},${PRECISION},${MUL_NAME},SUCCESS,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"

      # --- Copy bitstream ---
      BIT_FILE="${GENERATED_DIR}/obj/GENESYS2FPGATestHarness.bit"
      if [[ ! -f "$BIT_FILE" ]]; then
        # Fallback: look for any .bit
        BIT_FILE=$(ls "${GENERATED_DIR}/obj/"*.bit 2>/dev/null | head -1 || true)
      fi
      if [[ -n "$BIT_FILE" && -f "$BIT_FILE" ]]; then
        cp "$BIT_FILE" "${OUTPUT_DIR}/${LABEL}.bit"
        log "  Bitstream: ${OUTPUT_DIR}/${LABEL}.bit"
      else
        log "  WARNING: .bit file not found after successful build"
        FAILED=$(( FAILED + 1 ))
        continue
      fi

      # --- Copy DCP (design checkpoint) ---
      # primary: post_route is the most useful checkpoint (timing/bitgen-ready)
      if [[ -f "${GENERATED_DIR}/obj/post_route.dcp" ]]; then
        cp "${GENERATED_DIR}/obj/post_route.dcp" "${OUTPUT_DIR}/${LABEL}.dcp"
        log "  DCP: ${OUTPUT_DIR}/${LABEL}.dcp"
      fi

      # --- Copy reports ---
      mkdir -p "${OUTPUT_DIR}/reports/${LABEL}"
      if ls "${GENERATED_DIR}/obj/"*.rpt 1>/dev/null 2>&1; then
        cp "${GENERATED_DIR}/obj/"*.rpt "${OUTPUT_DIR}/reports/${LABEL}/"
      fi
      if ls "${GENERATED_DIR}/obj/"*.log 1>/dev/null 2>&1; then
        cp "${GENERATED_DIR}/obj/"*.log "${OUTPUT_DIR}/reports/${LABEL}/"
      fi
      # all four DCPs (post_synth, post_opt, post_place, post_route) into reports dir
      if ls "${GENERATED_DIR}/obj/"*.dcp 1>/dev/null 2>&1; then
        cp "${GENERATED_DIR}/obj/"*.dcp "${OUTPUT_DIR}/reports/${LABEL}/"
        log "  DCPs (reports): ${OUTPUT_DIR}/reports/${LABEL}/"
      fi

      # --- Copy DTS / compile DTB ---
      if ls "${GENERATED_DIR}/"*.dts 1>/dev/null 2>&1; then
        cp "${GENERATED_DIR}/"*.dts "${OUTPUT_DIR}/${LABEL}.dts"
        if command -v dtc >/dev/null 2>&1; then
          dtc -I dts -O dtb -o "${OUTPUT_DIR}/${LABEL}.dtb" \
              "${OUTPUT_DIR}/${LABEL}.dts" 2>/dev/null || true
        fi
      fi

      SUCCEEDED=$(( SUCCEEDED + 1 ))

    else
      log "  Build FAILED (${ELAPSED_MIN} min). See: $BUILD_LOG"
      echo "${CONFIG},${PRECISION},${MUL_NAME},FAILED,${BUILD_START_FMT},${BUILD_END_FMT},${ELAPSED_SEC},${ELAPSED_MIN}" >> "$TIMING_CSV"
      FAILED=$(( FAILED + 1 ))
    fi

  done  # multipliers
done    # combos

# === SSD backup ==============================================================

if [[ "$DRY_RUN" == false ]] && mountpoint -q "$SSD_MOUNT" 2>/dev/null; then
  TIMESTAMP=$(date +%Y%m%d_%H%M%S)
  SSD_DEST="${SSD_MOUNT}/chipyard_fpga_builds/approx_int46_batch_${TIMESTAMP}"
  mkdir -p "$SSD_DEST"
  cp -r "${OUTPUT_DIR}"/* "$SSD_DEST/" 2>/dev/null || true
  log "SSD backup: $SSD_DEST"
fi

# === Summary =================================================================

log "================================================================"
log "BATCH BUILD COMPLETE"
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
  ls -lh "$OUTPUT_DIR"/*.bit 2>/dev/null || echo "  (none yet)"
  echo ""
  echo "Verify builds are distinct:"
  echo "  md5sum ${OUTPUT_DIR}/*.bit"
fi
