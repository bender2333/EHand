#!/usr/bin/env python3
"""Read-only 20-byte engine report verifier: JSON per frame, PASS/FAIL."""
import argparse
import json
import os
import select
import sys
import time

MAGIC = b"\x45\x48\x01"
FRAME_LEN = 20
OBSERVED = (0xEF4018, 0x000000, 0xEF4018)
CLK_MIN, CLK_MAX = 8700, 8750


def parse_frame(f):
    """Return report dict (with "error" when bad) for one 20-byte frame."""
    seq, flags = f[3], f[4]
    count = f[5]
    bitmap = int.from_bytes(f[6:8], "big")
    obs = [int.from_bytes(f[8 + 3 * i:11 + 3 * i], "big") for i in range(3)]
    clk = int.from_bytes(f[17:19], "big")
    rec = {
        "seq": seq, "flags": flags, "count": count, "bitmap": bitmap,
        "observed": ["%06X" % v for v in obs], "clk": clk,
        "raw_hex": f.hex().upper(),
    }
    x = 0
    for b in f[:19]:
        x ^= b
    if x != f[19]:
        rec["error"] = "xor_mismatch"
    elif flags != 3:
        rec["error"] = "flags=0x%02x" % flags
    elif count != 11:
        rec["error"] = "count=%d" % count
    elif bitmap != 0x0200:
        rec["error"] = "bitmap=0x%04x" % bitmap
    elif tuple(obs) != OBSERVED:
        rec["error"] = "observed=" + "/".join(rec["observed"])
    elif not (CLK_MIN <= clk <= CLK_MAX):
        rec["error"] = "clk=%d" % clk
    return rec


class Verifier:
    def __init__(self, rounds, emit):
        self.rounds, self.emit = rounds, emit
        self.buf = bytearray()
        self.locked = False
        self.last_seq = None
        self.streak = 0

    def feed(self, chunk):
        """Consume bytes; return True once N consecutive good rounds are seen."""
        self.buf += chunk
        while True:
            if not self.locked:
                j = self.buf.find(MAGIC)
                if j == -1:
                    del self.buf[:-2]
                    return False
                if len(self.buf) - j < FRAME_LEN:
                    del self.buf[:j]
                    return False
                rec = parse_frame(bytes(self.buf[j:j + FRAME_LEN]))
                if "error" in rec and rec["error"] == "xor_mismatch":
                    del self.buf[:j + 1]
                    continue
                self.emit(rec)
                if "error" in rec:
                    raise ValueError(rec["error"])
                del self.buf[:j + FRAME_LEN]
                self.locked = True
                self.last_seq = rec["seq"]
                self.streak = 1
                if self.streak >= self.rounds:
                    return True
                continue
            if len(self.buf) < FRAME_LEN:
                return False
            if bytes(self.buf[:3]) != MAGIC:
                raise ValueError("bad_magic")
            rec = parse_frame(bytes(self.buf[:FRAME_LEN]))
            if "error" in rec:
                self.emit(rec)
                raise ValueError(rec["error"])
            if rec["seq"] != (self.last_seq + 1) % 256:
                rec["error"] = "seq_gap"
                self.emit(rec)
                raise ValueError("seq_gap")
            self.emit(rec)
            del self.buf[:FRAME_LEN]
            self.last_seq = rec["seq"]
            self.streak += 1
            if self.streak >= self.rounds:
                return True


class FileSource:
    def __init__(self, path):
        self.f = open(path, "rb")

    def read(self, _deadline):
        data = os.read(self.f.fileno(), 4096)
        return data if data else None

    def close(self):
        self.f.close()


class SerialSource:
    """Raw 9600 8N1, read-only; restores attributes and closes fd."""

    def __init__(self, port):
        import termios
        self.termios = termios
        self.fd = os.open(port, os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
        try:
            self.old = termios.tcgetattr(self.fd)
            t = termios.tcgetattr(self.fd)
            t[0] = t[1] = 0
            t[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            t[3] = 0
            t[4] = t[5] = termios.B9600
            t[6][termios.VMIN] = 0
            t[6][termios.VTIME] = 0
            termios.tcsetattr(self.fd, termios.TCSANOW, t)
            termios.tcflush(self.fd, termios.TCIFLUSH)
        except Exception:
            os.close(self.fd)
            raise

    def read(self, deadline):
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return b""
            try:
                r, _, _ = select.select([self.fd], [], [], min(rem, 0.1))
            except InterruptedError:
                continue
            if r:
                try:
                    return os.read(self.fd, 4096)
                except BlockingIOError:
                    continue

    def close(self):
        try:
            self.termios.tcsetattr(self.fd, self.termios.TCSANOW, self.old)
        finally:
            os.close(self.fd)


def main():
    ap = argparse.ArgumentParser(description="Verify engine UART report frames")
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--port", help="serial device, e.g. /dev/ttyUSB1")
    g.add_argument("--file", help="binary capture to parse")
    ap.add_argument("--timeout", type=float, default=8.0, help="total wait in seconds")
    ap.add_argument("--rounds", type=int, default=3, help="consecutive correct rounds")
    a = ap.parse_args()
    if a.timeout <= 0:
        ap.error("--timeout must be > 0")
    if not 1 <= a.rounds <= 256:
        ap.error("--rounds must be 1..256")

    emit = lambda r: print(json.dumps(r), flush=True)
    v = Verifier(a.rounds, emit)
    ok = False
    src = None
    try:
        src = SerialSource(a.port) if a.port else FileSource(a.file)
        deadline = time.monotonic() + a.timeout
        while True:
            chunk = src.read(deadline)
            if not chunk:
                break
            if chunk and v.feed(chunk):
                ok = True
                break
            if time.monotonic() >= deadline:
                break
    except Exception as e:
        print(json.dumps({"error": str(e)}), flush=True)
        ok = False
    finally:
        if src is not None:
            try:
                src.close()
            except Exception as e:
                print(json.dumps({"error": "close: %s" % e}), flush=True)
                ok = False
    print("PASS" if ok else "FAIL", flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
