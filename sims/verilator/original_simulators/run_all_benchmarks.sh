#!/usr/bin/env bash
# =============================================================================
# run_all_benchmarks.sh
#
# For each simulator in original_simulators/:
#   1. Copy that simulator's gemmini_params.h into the gemmini-rocc-tests include dir
#   2. Rebuild all benchmark binaries using build_single.sh
#   3. Run each binary on the simulator
#   4. Produce a per-simulator CSV with wall-clock runtime + internal cycle counts
#   5. Produce a full log of all output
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

# Benchmarks to run: (subdir, target_name)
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

# Discover simulator directories (skip logs/ and files)
SIM_DIRS=()
for d in "$SCRIPT_DIR"/*/; do
    dirname="$(basename "$d")"
    # Skip the logs directory
    if [[ "$dirname" == "logs" ]]; then
        continue
    fi
    # Only include dirs that contain a simulator binary
    if ls "$d"/*_simulator 1>/dev/null 2>&1; then
        SIM_DIRS+=("$d")
    fi
done

if [[ ${#SIM_DIRS[@]} -eq 0 ]]; then
    echo "ERROR: No simulator directories found in $SCRIPT_DIR"
    exit 1
fi

echo "=============================================="
echo " Gemmini Benchmark Runner"
echo "=============================================="
echo "Found ${#SIM_DIRS[@]} simulator(s):"
for d in "${SIM_DIRS[@]}"; do
    echo "  - $(basename "$d")"
done
echo "Benchmarks per simulator: ${#BAREMETAL_BENCHMARKS[@]}"
echo "=============================================="
echo ""

OVERALL_START=$(date +%s)

for SIM_DIR in "${SIM_DIRS[@]}"; do
    SIM_NAME="$(basename "$SIM_DIR")"
    SIM_BINARY="$(ls "$SIM_DIR"/*_simulator 2>/dev/null | head -1)"

    echo "======================================================"
    echo " Simulator: $SIM_NAME"
    echo "======================================================"

    if [[ ! -x "$SIM_BINARY" ]]; then
        echo "WARNING: Simulator binary not found or not executable: $SIM_BINARY"
        echo "Skipping $SIM_NAME..."
        continue
    fi

    # Paths for this simulator's outputs
    LOG_FILE="$SIM_DIR/${SIM_NAME}_benchmark.log"
    CSV_FILE="$SIM_DIR/${SIM_NAME}_results.csv"

    # ---- Step 1: Copy gemmini_params.h ----
    PARAMS_SRC="$SIM_DIR/gemmini_params.h"
    if [[ ! -f "$PARAMS_SRC" ]]; then
        echo "WARNING: No gemmini_params.h in $SIM_DIR, skipping..."
        continue
    fi

    echo "Copying gemmini_params.h from $SIM_NAME to include directory..."
    cp "$PARAMS_SRC" "$INCLUDE_DIR/gemmini_params.h"

    # ---- Initialize log file (overwrite on each run) ----
    {
        echo "=============================================="
        echo " Benchmark Log: $SIM_NAME"
        echo " Date: $(date)"
        echo "=============================================="
        echo ""
    } > "$LOG_FILE"

    # ---- Step 2: Clean and rebuild all binaries ----
    echo "Rebuilding binaries for $SIM_NAME configuration..."

    # Clean old build artifacts to force recompilation with new params
    for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
        subdir=$(echo "$entry" | awk '{print $1}')
        target=$(echo "$entry" | awk '{print $2}')
        rm -f "$BUILD_DIR/$subdir/${target}-baremetal"
    done

    # Build all binaries
    for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
        subdir=$(echo "$entry" | awk '{print $1}')
        target=$(echo "$entry" | awk '{print $2}')
        echo "  Building ${subdir}/${target}-baremetal ..."
        if ! "$BUILD_SINGLE" "$subdir" "${target}-baremetal" >> "$LOG_FILE" 2>&1; then
            echo "  ERROR: Build failed for ${target}-baremetal. Check log: $LOG_FILE"
        fi
    done

    echo "Build complete for $SIM_NAME."

    # ---- Step 3: Initialize CSV ----
    echo "simulator,benchmark,subdir,exit_code,wall_clock_seconds,internal_cycles" > "$CSV_FILE"

    # ---- Step 4: Run each benchmark ----
    echo "Running benchmarks on $SIM_NAME..."
    echo "" >> "$LOG_FILE"
    echo "========================================" >> "$LOG_FILE"
    echo " BENCHMARK RUNS — $SIM_NAME" >> "$LOG_FILE"
    echo " Started: $(date)" >> "$LOG_FILE"
    echo "========================================" >> "$LOG_FILE"

    for entry in "${BAREMETAL_BENCHMARKS[@]}"; do
        subdir=$(echo "$entry" | awk '{print $1}')
        target=$(echo "$entry" | awk '{print $2}')
        binary_path="$BUILD_DIR/$subdir/${target}-baremetal"

        echo ""
        echo "  Running: ${target}-baremetal on $SIM_NAME"

        if [[ ! -f "$binary_path" ]]; then
            echo "  SKIP: Binary not found at $binary_path"
            echo "$SIM_NAME,$target,$subdir,MISSING,0,0" >> "$CSV_FILE"
            continue
        fi

        # Separator in log
        echo "" >> "$LOG_FILE"
        echo "----------------------------------------------" >> "$LOG_FILE"
        echo "Benchmark: ${target}-baremetal" >> "$LOG_FILE"
        echo "Binary: $binary_path" >> "$LOG_FILE"
        echo "Start time: $(date)" >> "$LOG_FILE"
        echo "----------------------------------------------" >> "$LOG_FILE"

        # Run with wall-clock timing
        wall_start=$(date +%s.%N)

        set +e
        sim_output=$("$SIM_BINARY" "$binary_path" 2>&1)
        exit_code=$?
        set -e

        wall_end=$(date +%s.%N)
        wall_elapsed=$(echo "$wall_end - $wall_start" | bc)

        # Write output to log
        echo "$sim_output" >> "$LOG_FILE"
        echo "" >> "$LOG_FILE"
        echo "Exit code: $exit_code" >> "$LOG_FILE"
        echo "Wall-clock time: ${wall_elapsed}s" >> "$LOG_FILE"

        # Extract internal cycle count from output
        # bench_gemm tests print: CSV,<name>,I,J,K,ops,min_cyc,avg_cyc,max_cyc,...
        # mlp tests print: Overall cycles taken: <N>
        internal_cycles="N/A"

        # Try bench_gemm CSV format: CSV,name,I,J,K,ops,min_cyc,avg_cyc,max_cyc,...
        # avg_cyc is field 8
        csv_line=$(echo "$sim_output" | grep "^CSV," | tail -1) || true
        if [[ -n "$csv_line" ]]; then
            internal_cycles=$(echo "$csv_line" | cut -d',' -f8)
        fi

        # Try MLP "Overall cycles taken" format
        if [[ "$internal_cycles" == "N/A" ]]; then
            overall_line=$(echo "$sim_output" | grep "Overall cycles taken:" | tail -1) || true
            if [[ -n "$overall_line" ]]; then
                internal_cycles=$(echo "$overall_line" | grep -oP '\d+' | tail -1)
            fi
        fi

        echo "  Exit code: $exit_code | Wall: ${wall_elapsed}s | Cycles: $internal_cycles"

        # Append to CSV
        echo "$SIM_NAME,$target,$subdir,$exit_code,$wall_elapsed,$internal_cycles" >> "$CSV_FILE"
    done

    echo ""
    echo "Results saved to: $CSV_FILE"
    echo "Full log saved to: $LOG_FILE"
    echo ""
done

OVERALL_END=$(date +%s)
OVERALL_ELAPSED=$((OVERALL_END - OVERALL_START))
echo "=============================================="
echo " All benchmarks complete!"
echo " Total elapsed: ${OVERALL_ELAPSED}s"
echo "=============================================="
