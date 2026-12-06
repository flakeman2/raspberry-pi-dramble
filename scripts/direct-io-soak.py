#!/usr/bin/env python3
"""Read a block device with O_DIRECT and report throughput.

Written for the kube5 drive bring-up. `dd iflag=direct` on Ubuntu 26.04's
uutils coreutils (0.10.0) returns "IO error: Invalid input" when several
direct reads run at once, so run one of these per drive instead:

    for d in sda sdb sdc sdd sde; do
      sudo ./direct-io-soak.py /dev/$d 2 > /tmp/soak-$d.log 2>&1 &
    done
    wait; cat /tmp/soak-*.log

The buffer is an anonymous mmap, which is page-aligned and therefore a valid
O_DIRECT buffer; a plain bytearray is not guaranteed to be.

Usage:
    direct-io-soak.py DEVICE GIB

DEVICE is opened read-only, so this never writes to a drive. Pass a whole
block device (e.g. /dev/sda), not a mounted partition.
"""

import mmap
import os
import sys
import time


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write("usage: %s DEVICE GIB\n" % sys.argv[0])
        return 2

    path = sys.argv[1]
    target = int(float(sys.argv[2]) * (1 << 30))

    buf = mmap.mmap(-1, 8 << 20)  # page-aligned -> valid O_DIRECT buffer
    fd = os.open(path, os.O_RDONLY | os.O_DIRECT)
    start = time.time()
    total = 0
    try:
        while total < target:
            n = os.preadv(fd, [buf], total)
            if n <= 0:
                raise OSError("short read at %d" % total)
            total += n
    finally:
        os.close(fd)

    elapsed = time.time() - start
    print(
        "%s: %.0f MB in %.1fs = %.1f MB/s"
        % (path, total / 1e6, elapsed, total / elapsed / 1e6)
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
