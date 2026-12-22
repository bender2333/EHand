#!/usr/bin/env python3
"""Read-only UART recorder for /dev/ttyUSB1.

Opens the port read-only, configures raw 9600 8N1, flushes stale input,
records every raw byte for 8 s of continuous capture into ./raw.bin
(refuses to overwrite an existing file), always restores the original
termios settings, then prints the byte count plus a short hex preview.

Exit status: 0 = bytes were captured, 1 = nothing captured / I/O failure
(data or termios restore), 2 = raw.bin already exists (nothing touched).
"""
import os
import select
import sys
import time

import termios

PORT = "/dev/ttyUSB1"
DURATION = 8.0
OUT = "raw.bin"
PREVIEW = 32


def open_port(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
    old = None
    try:
        old = termios.tcgetattr(fd)
        t = termios.tcgetattr(fd)
        t[0] = t[1] = 0                                      # iflag/oflag: raw
        t[2] = termios.CS8 | termios.CREAD | termios.CLOCAL  # 8 bits, read
        t[3] = 0                                             # no echo/canon
        t[4] = t[5] = termios.B9600                          # ispeed/ospeed
        t[6][termios.VMIN] = 0
        t[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, t)
        termios.tcflush(fd, termios.TCIFLUSH)                # drop stale input
    except Exception:
        if old is not None:
            try:
                termios.tcsetattr(fd, termios.TCSANOW, old)
            except Exception:
                pass
        os.close(fd)
        raise
    return fd, old


def capture(fd, out_fd, duration):
    deadline = time.monotonic() + duration
    total = 0
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            break
        try:
            r, _, _ = select.select([fd], [], [], rem)
        except InterruptedError:
            continue
        if not r:
            break
        try:
            chunk = os.read(fd, 4096)
        except BlockingIOError:
            continue
        if not chunk:
            break
        view = memoryview(chunk)
        while view:
            n = os.write(out_fd, view)
            view = view[n:]
        total += len(chunk)
    return total


def main():
    # Refuse before touching the port; O_EXCL makes check-and-create atomic.
    try:
        out_fd = os.open(OUT, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError:
        print("REFUSE: %s already exists" % OUT, file=sys.stderr)
        return 2
    except OSError as e:
        print("FAIL: cannot create %s: %s" % (OUT, e), file=sys.stderr)
        return 1

    fd = None
    old = None
    total = 0
    rc = 1
    try:
        fd, old = open_port(PORT)
        total = capture(fd, out_fd, DURATION)
        rc = 0 if total > 0 else 1
    except Exception as e:
        print("FAIL: %s" % e, file=sys.stderr)
    finally:
        if fd is not None and old is not None:
            try:
                termios.tcsetattr(fd, termios.TCSANOW, old)
            except Exception as e:
                print("FAIL: termios restore: %s" % e, file=sys.stderr)
                rc = 1
        if fd is not None:
            os.close(fd)
        os.close(out_fd)

    if total == 0:
        print("FAIL: 0 bytes received in %.1f s" % DURATION, file=sys.stderr)
        return 1
    if rc != 0:
        return rc

    with open(OUT, "rb") as f:
        head = f.read(PREVIEW)
    print("port=%s duration=%.1fs bytes=%d file=%s"
          % (PORT, DURATION, total, OUT))
    print("hex[0:%d]=%s%s" % (len(head), head.hex().upper(),
                              " ..." if total > len(head) else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
