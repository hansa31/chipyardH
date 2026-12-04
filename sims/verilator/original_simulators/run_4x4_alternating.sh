#!/usr/bin/env bash
# =============================================================================
# run_4x4_alternating.sh
#
# Runs only the 4x4 simulators (INT8x32_4x4_WS and FP16xFP32_4x4_WS),
# alternating INT8 -> FP16 for each benchmark so both configs are exercised
# side by side.
#
# Build phase:
#   1. Copy INT8 gemmini_params.h, build all binaries, stage to INT8_DIR/binaries/
#   2. Copy FP16 gemmini_params.h, build all binaries, stage to FP16_DIR/binaries/
#
# Run phase (per benchmark):
#   3. Run benchmark on INT8 simulator
#   4. Run same benchmark on FP16 simulator
#
# Outputs:
#   - <sim_dir>/<sim_name>_results.csv  — per-simulator CSV (in each sim folder)
#   - <sim_dir>/<sim_name>_benchmark.log — full log (in each sim folder)
#   - original_simulators/4x4_comparison.csv — side-by-side comparison of both
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHIPYARD_DIR="$SCRIPT_DIR/../../.."

# Source chipyard env (activates conda with RISC-V toolchain)
source "$CHIPYARD_DIR/env.sh"
# Add RISC-V bare-metal toolchain to PATH
export PATH="$CHIPYARD_DIR/.conda-env/riscv-tools/bin:$PATH"

GEMMINI_SW_DIR="$CHIPYARD_DIR/generators/gemmini/software/gemmini-rocc-tests"
INCLUDE_DIR="$GEMMINI_SW_DIR/include"
BUILD_SINGLE="$GEMMINI_SW_DIR/build_single.sh"
BUILD_DIR="$GEMMINI_SW_DIR/build"

INT8_DIR="$SCRIPT_DIR/INT8x32_4x4_WS"
FP16_DIR="$SCRIPT_DIR/FP16xFP32_4x4_WS"
INT8_SIM="$INT8_DIR/INT8x32_4x4_WS_simulator"
FP16_SIM="$FP16_DIR/FP16xFP32_4x4_WS_simulator"

COMPARISON_CSV="$SCRIPT_DIR/4x4_comparison.csv"

# Benchmarks: "subdir target_name"
BAREMETAL_BENCHMARKS=(
    "bareMetalC bench_gemm_small"
    "bareMetalC bench_gemm_medium"
    "bareMetalC bench_gemm_large"
    "bareMetalC bench_gemm_bert"
    "bareMetalC bench_gemm_resnet"
    "mlps mlp_bert_ffn"
    "mlps mlp_dlrm_bottom"
    "mlps mlp_dlrm_top"
    "mlps mlp_gpt2_ffn"
    "mlps mlp_lenet300"
)

# ---- Sanity checks ----
for check_dir in "$INT8_DIR" "$FP16_DIR"; do
    if [[ ! -d "$check_dir" ]]; then
        echo "ERROR: Directory not found: $check_dir"
        exit 1
    fi
done
for check_bin in "$INT8_SIM" "$FP16_SIM"; do
    if [[ ! -x "$check_bin" ]]; then
        echo "ERROR: Simulator not found or not executable: $check_bin"
        exit 1
    fi
done

echo "=============================================="
echo " Gemmini 4x4 Alternating Benchmark Runner"
echo "=============================================="
echo " INT8 simulator : $INT8_SIM"
echo " FP16 simulator : $FP16_SIM"
echo " Benchmarks     : ${#BAREMETAL_BENCHMARKS[@]}"
echo " Order          : INT8 -> FP16 per benchmark"
echo "=============================================="
echo ""

OVERALL_START=$(date +%s)

# ============================================================
# Helper: run one benchmark binary on one simulator.
# Usage: run_benchmark <sim_binary> <binary_path> <log_file>
# Sets globals: RUN_EXIT_CODE  RUN_WALL_ELAPSED  RUN_CYCLES
# ============================================================
run_benchmark() {
    local sim_binary="$1"
    local binary_path="$2"
    local log_file="$3"

    {
        echo ""
        echo "----------------------------------------------"
        echo "Binary : $binary_path"
        echo "Start  : $(date)"
        echo "----------------------------------------------"
    } >> "$log_file"

    local wall_start wall_end
    wall_start=$(date +%s.%N)

    set +e
    local sim_output
    sim_output=$("$sim_binary" "$binary_path" 2>&1)
    RUN_EXIT_CODE=$?
    set -e

    wall_end=$(date +%s.%N)
    RUN_WALL_ELAPSED=$(echo "$wall_end - $wall_start" | bc)

    echo "$sim_output" >> "$log_file"
    {
        echo ""
        echo "Exit code      : $RUN_EXIT_CODE"
        echo "Wall-clock time: ${RUN_WALL_ELAPSED}s"
    } >> "$log_file"

    # Extract cycle count
    RUN_CYCLES="N/A"

    # bench_gemm: CSV,name,I,J,K,ops,min_cyc,avg_cyc,...  -> avg_cyc is field 8
    local csv_line
    csv_line=$(echo "$sim_output" | grep "^CSV," | tail -1) || true
    if [[ -n "$csv_line" ]]; then
        RUN_CYCLES=$(echo "$csv_line" | cut -d',' -f8)
    fi

    # mlp: "Overall cycles taken: N"
    if [[ "$RUN_CYCLES" == "N/A" ]]; then
        local overall_line
        overall_line=$(echo "$sim_output" | grep "Overall cycles taken:" | tail -1) || true
        if [[ -n "$overall_line" ]]; then
            RUN_CYCLES=$(echo "$overall_line" | grep -oP '\d+' | tail -1)
        fi
    fi
}

# ============================================================
# PHASE 1 — Build INT8 binaries and stage them
# ============================================================
echo "======================================================"
echo " PHASE 1: Building INT8x32_4x4_WS binaries"
echo "======================================================"

INT8_LOG="$INT8_DIR/INT8x32_4x4_WS_benchmark.log"
{
    echo "=============================================="
    echo " Benchmark Log: INT8x32_4x4_WS"
    echo " Date: $(date)"
    echo "=============================================="
    echo ""
} > "$INT8_LOG"

cp "$INT8_DIR/gemmini_params.h" "$INCLUDE_DIR/gemmini_params.h"
mkdir -p "$INT8_DIR/binaries/bareMetalC" "$INT8_DIR/binaries/mlps"

for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
    subdir=$(echo "$entry" | awk '{print $1}')
    target=$(echo "$entry" | awk '{print $2}')
    rm -f "$BUILD_DIR/$subdir/${target}-baremetal"
    echo "  Building INT8: ${subdir}/${target}-baremetal ..."
    if ! "$BUILD_SINGLE" "$subdir" "${target}-baremetal" >> "$INT8_LOG" 2>&1; then
        echo "  ERROR: Build failed for ${target}-baremetal. Check: $INT8_LOG"
    fi
    # Stage the binary
    if [[ -f "$BUILD_DIR/$subdir/${target}-baremetal" ]]; then
        cp "$BUILD_DIR/$subdir/${target}-baremetal" "$INT8_DIR/binaries/$subdir/${target}-baremetal"
    fi
done
echo "INT8 build complete. Binaries staged to $INT8_DIR/binaries/"
echo ""

# ============================================================
# PHASE 2 — Build FP16 binaries and stage them
# ============================================================
echo "======================================================"
echo " PHASE 2: Building FP16xFP32_4x4_WS binaries"
echo "======================================================"

FP16_LOG="$FP16_DIR/FP16xFP32_4x4_WS_benchmark.log"
{
    echo "=============================================="
    echo " Benchmark Log: FP16xFP32_4x4_WS"
    echo " Date: $(date)"
    echo "=============================================="
    echo ""
} > "$FP16_LOG"

cp "$FP16_DIR/gemmini_params.h" "$INCLUDE_DIR/gemmini_params.h"
mkdir -p "$FP16_DIR/binaries/bareMetalC" "$FP16_DIR/binaries/mlps"

for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
    subdir=$(echo "$entry" | awk '{print $1}')
    target=$(echo "$entry" | awk '{print $2}')
    rm -f "$BUILD_DIR/$subdir/${target}-baremetal"
    echo "  Building FP16: ${subdir}/${target}-baremetal ..."
    if ! "$BUILD_SINGLE" "$subdir" "${target}-baremetal" >> "$FP16_LOG" 2>&1; then
        echo "  ERROR: Build failed for ${target}-baremetal. Check: $FP16_LOG"
    fi
    if [[ -f "$BUILD_DIR/$subdir/${target}-baremetal" ]]; then
        cp "$BUILD_DIR/$subdir/${target}-baremetal" "$FP16_DIR/binaries/$subdir/${target}-baremetal"
    fi
done
echo "FP16 build complete. Binaries staged to $FP16_DIR/binaries/"
echo ""

# ============================================================
# PHASE 3 — Alternating runs: INT8 -> FP16 per benchmark
# ============================================================
echo "======================================================"
echo " PHASE 3: Alternating runs (INT8 then FP16)"
echo "======================================================"

# Per-simulator CSVs
INT8_CSV="$INT8_DIR/INT8x32_4x4_WS_results.csv"
FP16_CSV="$FP16_DIR/FP16xFP32_4x4_WS_results.csv"
echo "simulator,benchmark,subdir,exit_code,wall_clock_seconds,internal_cycles" > "$INT8_CSV"
echo "simulator,benchmark,subdir,exit_code,wall_clock_seconds,internal_cycles" > "$FP16_CSV"

# Comparison CSV (side by side)
echo "benchmark,subdir,int8_exit,int8_wall_seconds,int8_cycles,fp16_exit,fp16_wall_seconds,fp16_cycles" > "$COMPARISON_CSV"

# Run log section headers
{
    echo ""
    echo "========================================"
    echo " BENCHMARK RUNS — INT8x32_4x4_WS"
    echo " Started: $(date)"
    echo "========================================"
} >> "$INT8_LOG"

{
    echo ""
    echo "========================================"
    echo " BENCHMARK RUNS — FP16xFP32_4x4_WS"
    echo " Started: $(date)"
    echo "========================================"
} >> "$FP16_LOG"

for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
    subdir=$(echo "$entry" | awk '{print $1}')
    target=$(echo "$entry" | awk '{print $2}')

    INT8_BIN="$INT8_DIR/binaries/$subdir/${target}-baremetal"
    FP16_BIN="$FP16_DIR/binaries/$subdir/${target}-baremetal"

    echo ""
    echo "  Benchmark: ${target}-baremetal"

    # --- INT8 run ---
    echo "    -> INT8x32_4x4_WS ..."
    if [[ ! -f "$INT8_BIN" ]]; then
        echo "    SKIP INT8: binary not found"
        int8_exit="MISSING"; int8_wall="0"; int8_cycles="N/A"
    else
        run_benchmark "$INT8_SIM" "$INT8_BIN" "$INT8_LOG"
        int8_exit="$RUN_EXIT_CODE"
        int8_wall="$RUN_WALL_ELAPSED"
        int8_cycles="$RUN_CYCLES"
    fi
    echo "       exit=$int8_exit | wall=${int8_wall}s | cycles=$int8_cycles"
    echo "INT8x32_4x4_WS,$target,$subdir,$int8_exit,$int8_wall,$int8_cycles" >> "$INT8_CSV"

    # --- FP16 run ---
    echo "    -> FP16xFP32_4x4_WS ..."
    if [[ ! -f "$FP16_BIN" ]]; then
        echo "    SKIP FP16: binary not found"
        fp16_exit="MISSING"; fp16_wall="0"; fp16_cycles="N/A"
    else
        run_benchmark "$FP16_SIM" "$FP16_BIN" "$FP16_LOG"
        fp16_exit="$RUN_EXIT_CODE"
        fp16_wall="$RUN_WALL_ELAPSED"
        fp16_cycles="$RUN_CYCLES"
    fi
    echo "       exit=$fp16_exit | wall=${fp16_wall}s | cycles=$fp16_cycles"
    echo "FP16xFP32_4x4_WS,$target,$subdir,$fp16_exit,$fp16_wall,$fp16_cycles" >> "$FP16_CSV"

    # --- Combined row ---
    echo "$target,$subdir,$int8_exit,$int8_wall,$int8_cycles,$fp16_exit,$fp16_wall,$fp16_cycles" >> "$COMPARISON_CSV"
done

OVERALL_END=$(date +%s)
OVERALL_ELAPSED=$((OVERALL_END - OVERALL_START))

echo ""
echo "=============================================="
echo " All benchmarks complete!"
echo " Total elapsed: ${OVERALL_ELAPSED}s"
echo ""
echo " Per-simulator CSVs:"
echo "   $INT8_CSV"
echo "   $FP16_CSV"
echo " Comparison CSV:"
echo "   $COMPARISON_CSV"
echo " Logs:"
echo "   $INT8_LOG"
echo "   $FP16_LOG"
echo "=============================================="
