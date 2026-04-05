#!/bin/bash
# ===========================================================================
# Master runner: runs all 5 approximate multiplier batch bitstream scripts
# sequentially for Gemmini on Genesys2.
#
# Configs covered (in order):
#   1. BF16 mul × FP32 accum  — 37 unsigned 8×8 multipliers
#   2. FP8 E4M3 mul × FP16 accum — 37 unsigned 8×8 multipliers
#   3. FP12(5,7) mul × FP32 accum — 37 unsigned 8×8 multipliers
#   4. INT6 mul × INT32 accum  — 13 signed 8×8 multipliers
#   5. INT6 mul × INT16 accum  — 13 signed 8×8 multipliers
#
# If a config script fails (e.g. Vivado error, timing failure), this runner
# logs the error and continues to the next config. Individual per-multiplier
# failures within a script are handled by the scripts themselves.
#
# Usage:
#   ./run_all_approx_configs.sh                   # run all configs
#   ./run_all_approx_configs.sh --dry-run         # dry-run all (no Vivado)
#   ./run_all_approx_configs.sh --force           # rebuild all existing
#   ./run_all_approx_configs.sh mul8u_1JJQ        # pass a single multiplier
#                                                  # (only runs if name matches)
#
# All arguments are passed through to each individual config script.
# Scripts silently skip multipliers whose names don't match their prefix.
# ===========================================================================

# NOTE: Do NOT use set -e here — we want to continue on failure of any config.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MASTER_LOG="${SCRIPT_DIR}/../fpga_master_run_$(date +%Y%m%d_%H%M%S).log"

CONFIGS=(
  "batch_approx_bf16mul_fp32accum_int8u_bitstream.sh"
  "batch_approx_fp8mul_fp16accum_int8u_bitstream.sh"
  "batch_approx_fp12mul_fp32accum_int8u_bitstream.sh"
  "batch_approx_int6mul_int32accum_int8s_bitstream.sh"
  "batch_approx_int6mul_int16accum_int8s_bitstream.sh"
)

log_master() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] [MASTER] $*" | tee -a "$MASTER_LOG"
}

log_master "======================================================================"
log_master "Master Approximate Config Runner — all 5 datatype configs"
log_master "  Script dir: $SCRIPT_DIR"
log_master "  Args:       $*"
log_master "  Log:        $MASTER_LOG"
log_master "======================================================================"

TOTAL=${#CONFIGS[@]}
SUCCEEDED=0
FAILED=0

for i in "${!CONFIGS[@]}"; do
  SCRIPT="${CONFIGS[$i]}"
  IDX=$((i + 1))
  SCRIPT_PATH="${SCRIPT_DIR}/${SCRIPT}"

  log_master "----------------------------------------------------------------------"
  log_master "[$IDX/$TOTAL] Starting: $SCRIPT"

  if [[ ! -f "$SCRIPT_PATH" ]]; then
    log_master "  ERROR: Script not found: $SCRIPT_PATH — skipping"
    FAILED=$((FAILED + 1))
    continue
  fi

  START_TS=$(date +%s)
  bash "$SCRIPT_PATH" "$@"
  RC=$?
  END_TS=$(date +%s)
  ELAPSED_MIN=$(( (END_TS - START_TS) / 60 ))

  if [[ $RC -eq 0 ]]; then
    log_master "[$IDX/$TOTAL] SUCCEEDED: $SCRIPT (${ELAPSED_MIN} min)"
    SUCCEEDED=$((SUCCEEDED + 1))
  else
    log_master "[$IDX/$TOTAL] FAILED (rc=$RC): $SCRIPT (${ELAPSED_MIN} min) — continuing to next config"
    FAILED=$((FAILED + 1))
  fi
done

log_master "======================================================================"
log_master "MASTER RUN COMPLETE"
log_master "  Total configs:    $TOTAL"
log_master "  Succeeded:        $SUCCEEDED"
log_master "  Failed/skipped:   $FAILED"
log_master "  Master log:       $MASTER_LOG"
log_master "======================================================================"

if [[ $FAILED -gt 0 ]]; then
  echo ""
  echo "WARNING: $FAILED config(s) failed. See $MASTER_LOG for details."
  exit 1
fi
