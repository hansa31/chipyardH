#!/usr/bin/env bash
# =============================================================================
# Capture the toolchain + repo state of this Chipyard checkout.
#
# Run it on the old machine and on the FPGA server, then diff the two outputs:
#   source env.sh
#   ./migration/capture-env.sh > /tmp/env-$(date +%Y%m%d).txt
#   diff migration/source-machine-snapshot.txt /tmp/env-*.txt
#
# Deliberately prints NO hostnames, IPs, licence info or environment dumps,
# because this repo is public.
# =============================================================================
set -uo pipefail

CY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CY"

v() { # v <label> <command...>  -> first non-empty line of output, or "not found"
  local label="$1"; shift
  local out
  out="$("$@" 2>&1 | grep -v '^\s*$' | head -1)" || true
  [[ -z "$out" || "$out" == *"command not found"* || "$out" == *"No such file"* ]] && out="not found"
  printf "  %-28s %s\n" "$label" "$out"
}

echo "# Chipyard environment snapshot ($(date -u +%Y-%m-%d))"
echo
echo "## Host"
. /etc/os-release 2>/dev/null
printf "  %-28s %s\n" "OS" "${PRETTY_NAME:-unknown}"
printf "  %-28s %s\n" "Kernel" "$(uname -r)"
printf "  %-28s %s\n" "CPU cores" "$(nproc)"
printf "  %-28s %s\n" "RAM (GB)" "$(free -g | awk '/Mem:/{print $2}')"
printf "  %-28s %s\n" "Free disk at repo (GB)" "$(df --output=avail -BG . | tail -1 | tr -d ' G')"

echo
echo "## Repositories (branch @ commit)"
repo() {
  local path="$1"
  [[ -e "$path/.git" ]] || { printf "  %-50s %s\n" "$path" "(not checked out)"; return; }
  printf "  %-50s %s @ %s  [%s]\n" "$path" \
    "$(git -C "$path" branch --show-current 2>/dev/null || echo detached)" \
    "$(git -C "$path" rev-parse --short=10 HEAD)" \
    "$(git -C "$path" remote get-url origin 2>/dev/null)"
}
repo .
repo generators/gemmini
repo generators/gemmini/software/gemmini-rocc-tests
repo generators/gemmini/software/libgemmini

echo
echo "## Submodules: commit RECORDED by this branch (what a fresh clone checks out)"
echo "   prefix '+' = working tree has a different commit checked out; '-' = not initialized"
git submodule status --cached 2>/dev/null | sed 's/^/  /'
mismatch="$(git submodule status 2>/dev/null | grep '^[+U]' | awk '{print $2}' | tr '\n' ' ')"
[[ -n "$mismatch" ]] && echo "  !! checked-out != recorded for: $mismatch   (fix: git submodule update --init <path>)"

echo
echo "## Scala / Chisel (from build.sbt + project/build.properties)"
printf "  %-28s %s\n" "sbt" "$(sed -n 's/^sbt.version=//p' project/build.properties)"
printf "  %-28s %s\n" "Scala" "$(sed -n 's/^val scalaVersionFromChisel = "\(.*\)"/\1/p' build.sbt)"
printf "  %-28s %s\n" "Chisel 6 (default)" "$(sed -n 's/^val chisel6Version = "\(.*\)"/\1/p' build.sbt)"
printf "  %-28s %s\n" "Chisel 3 (legacy)" "$(sed -n 's/^val chisel3Version = "\(.*\)"/\1/p' build.sbt)"

echo
echo "## Toolchain (needs 'source env.sh' first)"
printf "  %-28s %s\n" "RISCV" "${RISCV:-NOT SET (source env.sh)}"
printf "  %-28s %s\n" "CONDA_PREFIX" "${CONDA_PREFIX:-NOT SET}"
v "conda"                      conda --version
v "python"                     python --version
v "java"                       java -version
v "firtool (on PATH)"          sh -c 'command -v firtool'
if command -v conda >/dev/null 2>&1 && [[ -n "${CONDA_PREFIX:-}" ]]; then
  printf "  %-28s %s\n" "firtool (conda pkg)" "$(conda list -p "$CONDA_PREFIX" 2>/dev/null | awk '$1=="firtool"{print $2}')"
  printf "  %-28s %s\n" "firtool binary date" "$(date -r "$(command -v firtool)" +%F 2>/dev/null)"
fi
printf "  %-28s %s\n" "firtool pinned (circt.json)" "$(sed -n 's/.*"version": "\(.*\)".*/\1/p' conda-reqs/circt.json 2>/dev/null)"
v "verilator"                  verilator --version
v "riscv64-unknown-elf-gcc"    riscv64-unknown-elf-gcc --version
v "riscv64-unknown-linux-gnu-gcc" riscv64-unknown-linux-gnu-gcc --version
v "spike"                      sh -c 'command -v spike'
v "dtc"                        dtc --version
v "host gcc"                   gcc --version
v "make"                       make --version
v "git"                        git --version
v "picocom"                    picocom --help
v "expect"                     expect -v

echo
echo "## Xilinx tools installed under /tools/Xilinx"
found=0
for d in /tools/Xilinx/Vivado/* /tools/Xilinx/Vivado_Lab/* /tools/Xilinx/Vitis/* /tools/Xilinx/Vitis_HLS/*; do
  [[ -d "$d" ]] && { printf "  %s\n" "$d"; found=1; }
done
[[ $found == 0 ]] && echo "  none found"
command -v vivado >/dev/null 2>&1 && printf "  %-28s %s\n" "vivado on PATH" "$(vivado -version 2>/dev/null | head -1)"

echo
echo "## FireSim"
if [[ -d sims/firesim/.git || -f sims/firesim/.git ]]; then
  printf "  %-28s %s\n" "firesim (checked out)" "$(git -C sims/firesim describe --tags 2>/dev/null)"
  printf "  %-28s %s\n" "platforms" "$(ls sims/firesim/platforms 2>/dev/null | tr '\n' ' ')"
else
  echo "  sims/firesim not initialized"
fi
