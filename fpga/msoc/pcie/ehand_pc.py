"""Windows/Linux SSH controller for an already armed MSOC SRAM session."""
import argparse
import getpass
import json
import secrets
import sys
from pathlib import Path

import paramiko


def commands():
    rng = secrets.SystemRandom()
    vectors = [(0xef4018, 0, n) for n in (0, 10, 0)]
    for n in (9, 10, 11, 0, 11, 9, 10):
        reply, bad = rng.sample(range(1 << 24), 2)
        vectors.append((reply, bad, n))
    vectors.append((0xef4018, 0, 0))
    for vector, token in zip(vectors, rng.sample(range(1, 65536), len(vectors))):
        yield (*vector, token)


def call(client, password, args=''):
    cmd = 'cd /tmp/ehand-pcie && sudo -Sk -p "" ./msocctl ' + args
    inp, out, err = client.exec_command(cmd, timeout=10)
    inp.write(password + '\n')
    inp.flush()
    inp.channel.shutdown_write()
    msg = out.read().decode().strip()
    errors = err.read().decode(errors='replace').strip()
    if out.channel.recv_exit_status():
        raise RuntimeError((errors + ' ' + msg).replace(password, '[hidden]'))
    return json.loads(msg)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for opt in ['host', 'user', 'known-hosts', 'output']:
        parser.add_argument('--' + opt, required=True)
    parser.add_argument('--password-stdin', action='store_true')
    a = parser.parse_args()
    password = (sys.stdin.readline().rstrip('\r\n') if a.password_stdin
                else getpass.getpass('Board SSH/sudo password: '))
    if not password:
        parser.error('empty password')
    with paramiko.SSHClient() as client:
        client.load_host_keys(a.known_hosts)
        client.connect(a.host, username=a.user, password=password,
                       allow_agent=False, look_for_keys=False, timeout=10)
        if call(client, password) != 0x45484e32:
            raise RuntimeError('unexpected FPGA signature')
        previous = None
        with Path(a.output).open('x', encoding='utf-8') as log:
            for reply, bad, n, token in commands():
                args = f'{reply:06x} {bad:06x} {n} {token:04x}'
                print('TX', args, flush=True)
                rx = call(client, password, args)
                log.write(json.dumps(dict(cmd=[reply, bad, n, token], rx=rx)) + '\n')
                log.flush()
                expected = [bad if i == n else reply for i in (9, 10, 11)]
                obs = [rx[f'obs{i}'] for i in (9, 10, 11)]
                if (rx['magic'] != 0x45484e32 or rx['status'] != (token << 16 | 0x60b)
                        or obs != expected or (rx['reply'], rx['bad']) != (reply, bad)
                        or rx['bitmap'] != (1 << (n-1) if n else 0)
                        or (previous is not None and rx['accepted'] != (previous+1) % 2**32)):
                    raise RuntimeError(rx)
                previous = rx['accepted']
                print('RX', previous, *(f'{v:06x}' for v in obs), flush=True)


if __name__ == '__main__':
    main()
