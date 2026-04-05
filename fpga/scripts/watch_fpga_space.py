#!/usr/bin/env python3
"""
watch_fpga_space.py — event-driven approx_* directory mover

Watches the fpga/ directory via Linux inotify (no sleep, no polling).
When the number of approx_* subdirectories exceeds THRESHOLD (3),
the oldest MIN_MOVE (2) are moved to SSD_DEST to free space.

Usage:
  python3 fpga/scripts/watch_fpga_space.py &
  python3 fpga/scripts/watch_fpga_space.py          # foreground
"""

import os
import sys
import struct
import ctypes
import ctypes.util
import shutil
import logging
from pathlib import Path

# ── Configuration ──────────────────────────────────────────────────────────────
WATCH_DIR  = Path("/home/hansa/Desktop/GemminiChipyard/chipyard/fpga")
SSD_DEST   = Path("/media/hansa/SanDisk1TBH/InPC")
THRESHOLD  = 3    # move when count EXCEEDS this
MIN_MOVE   = 2    # how many oldest dirs to move each time
DIR_PREFIX = "approx_"
# ──────────────────────────────────────────────────────────────────────────────

# inotify flags
IN_CREATE     = 0x00000100
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO   = 0x00000080
IN_DELETE     = 0x00000200
IN_ISDIR      = 0x40000000

# inotify event struct: int wd, uint32 mask, uint32 cookie, uint32 len, char name[len]
_HDR_FMT  = "iIII"
_HDR_SIZE = struct.calcsize(_HDR_FMT)   # 16 bytes

logging.basicConfig(
    level=logging.INFO,
    format="[%(asctime)s] %(levelname)s %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
log = logging.getLogger("fpga-watcher")


def _sorted_approx_dirs() -> list[Path]:
    """Return approx_* subdirs sorted oldest-mtime first."""
    dirs = [
        p for p in WATCH_DIR.iterdir()
        if p.is_dir() and p.name.startswith(DIR_PREFIX)
    ]
    dirs.sort(key=lambda p: p.stat().st_mtime)
    return dirs


def check_and_move(trigger: str = ""):
    """If approx_* count > THRESHOLD, move the MIN_MOVE oldest to SSD_DEST."""
    dirs = _sorted_approx_dirs()
    count = len(dirs)
    if count <= THRESHOLD:
        log.info(
            "check: %d %s* dir(s) (≤ threshold=%d) — nothing to move.%s",
            count, DIR_PREFIX, THRESHOLD,
            f" (triggered by {trigger})" if trigger else "",
        )
        return

    to_move = dirs[:MIN_MOVE]
    log.warning(
        "check: %d %s* dirs found (> threshold=%d) — moving %d oldest to %s",
        count, DIR_PREFIX, THRESHOLD, len(to_move), SSD_DEST,
    )

    SSD_DEST.mkdir(parents=True, exist_ok=True)

    for src in to_move:
        dst = SSD_DEST / src.name
        if dst.exists():
            # Avoid name collision: append a counter
            base = src.name
            n = 1
            while dst.exists():
                dst = SSD_DEST / f"{base}_{n}"
                n += 1
        log.info("  mv %s → %s", src, dst)
        shutil.move(str(src), str(dst))
        log.info("  done: %s", dst.name)


def main():
    if not WATCH_DIR.is_dir():
        log.error("WATCH_DIR does not exist: %s", WATCH_DIR)
        sys.exit(1)

    libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)

    fd = libc.inotify_init()
    if fd < 0:
        err = ctypes.get_errno()
        log.error("inotify_init() failed: errno=%d", err)
        sys.exit(1)

    # Watch for directory creation and moves-into fpga/
    mask = IN_CREATE | IN_MOVED_TO | IN_MOVED_FROM | IN_DELETE
    wd = libc.inotify_add_watch(fd, str(WATCH_DIR).encode(), mask)
    if wd < 0:
        err = ctypes.get_errno()
        log.error("inotify_add_watch() failed: errno=%d", err)
        sys.exit(1)

    log.info("Watching %s for %s* directories", WATCH_DIR, DIR_PREFIX)
    log.info("  Threshold: %d  |  Move count: %d  |  Dest: %s",
             THRESHOLD, MIN_MOVE, SSD_DEST)

    # Run an initial check immediately (in case dirs already exceed threshold)
    check_and_move("startup")

    log.info("Event loop started — waiting for filesystem events (no sleep)...")

    while True:
        try:
            raw = os.read(fd, 4096)
        except KeyboardInterrupt:
            log.info("Interrupted. Exiting.")
            break

        offset = 0
        while offset < len(raw):
            if offset + _HDR_SIZE > len(raw):
                break
            wd_, mask_, cookie_, name_len = struct.unpack_from(_HDR_FMT, raw, offset)
            name_bytes = raw[offset + _HDR_SIZE : offset + _HDR_SIZE + name_len]
            name = name_bytes.rstrip(b"\x00").decode(errors="replace")
            offset += _HDR_SIZE + name_len

            if not name.startswith(DIR_PREFIX):
                continue   # ignore non-approx_ events

            if mask_ & IN_ISDIR:
                evt_str = "created-dir"
            elif mask_ & IN_CREATE:
                evt_str = "created-file"
            elif mask_ & IN_MOVED_TO:
                evt_str = "moved-in"
            elif mask_ & IN_MOVED_FROM:
                evt_str = "moved-out"
            elif mask_ & IN_DELETE:
                evt_str = "deleted"
            else:
                continue

            log.info("event: %s '%s'", evt_str, name)
            check_and_move(f"{evt_str}: {name}")

    os.close(fd)


if __name__ == "__main__":
    main()
