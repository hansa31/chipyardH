#!/usr/bin/env bash
# =============================================================================
# Re-apply local changes to UPSTREAM submodules that we don't own a fork of.
# Run once after ./build-setup.sh on a fresh clone.  Safe to re-run.
#
#   source env.sh
#   ./migration/apply-local-patches.sh               # apply patches only
#   ./migration/apply-local-patches.sh --rebuild-pk  # apply + rebuild/install pk into $RISCV
#
# Patches:
#   toolchains/riscv-tools/riscv-pk  <- patches/riscv-pk/*.patch
#       pk: stub SYS_futex, map SYS_gettid to getpid (needed by some Gemmini
#       benchmarks running under the proxy kernel).
#
# build-setup.sh builds pk in step 3 *before* you get a chance to patch it,
# so pk must be rebuilt afterwards (--rebuild-pk) for the patch to take effect.
# =============================================================================
set -euo pipefail

CY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PATCH_DIR="$CY/migration/patches"

apply_dir() { # apply_dir <submodule path> <patch dir>
  local sub="$1" pdir="$2"
  if [[ ! -e "$CY/$sub/.git" ]]; then
    echo "==> $sub not initialized; initializing at the recorded commit"
    git -C "$CY" submodule update --init "$sub"
  fi
  for p in "$pdir"/*.patch; do
    [[ -e "$p" ]] || continue
    if git -C "$CY/$sub" apply --reverse --check "$p" 2>/dev/null; then
      echo "==> [skip]  $(basename "$p") already applied in $sub"
    elif git -C "$CY/$sub" apply --check "$p" 2>/dev/null; then
      git -C "$CY/$sub" apply "$p"
      echo "==> [apply] $(basename "$p") -> $sub"
    else
      echo "!! $(basename "$p") does not apply cleanly to $sub @ $(git -C "$CY/$sub" rev-parse --short HEAD)" >&2
      echo "   Inspect with: git -C $sub apply --check -v $p" >&2
      exit 1
    fi
  done
}

apply_dir toolchains/riscv-tools/riscv-pk "$PATCH_DIR/riscv-pk"

if [[ "${1:-}" == "--rebuild-pk" ]]; then
  : "${RISCV:?RISCV is not set - run 'source env.sh' first}"
  # Same configure flags as scripts/build-toolchain-extra.sh uses for pk
  echo "==> Rebuilding riscv-pk into $RISCV"
  cd "$CY/toolchains/riscv-tools/riscv-pk"
  rm -rf build && mkdir build && cd build
  CC= CXX= ../configure --prefix="$RISCV" --host=riscv64-unknown-elf --with-arch=rv64gc_zifencei
  CC= CXX= make -j"$(nproc)"
  make install
  echo "==> pk installed: $RISCV/riscv64-unknown-elf/bin/pk"
fi
