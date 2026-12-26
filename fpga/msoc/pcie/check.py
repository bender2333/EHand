#!/usr/bin/env python3
"""校验实板 jsonl 记录；出错时报告行号、原因并以非零码退出。"""

import json
import sys

MAGIC = 0x45484E32
CMD_KEYS = ("reply", "bad", "n", "token")
RX_KEYS = ("magic", "status", "bitmap", "obs9", "obs10", "obs11",
           "reply", "bad", "accepted")
POSITIONS = (0, 9, 10, 11)


def is_int(value):
    return type(value) is int


def parse_row(line):
    """解析一行，返回 (cmd, rx)；失败抛 ValueError(原因)。"""
    try:
        row = json.loads(line)
    except json.JSONDecodeError as exc:
        raise ValueError(f"非法 JSON: {exc}")
    if not isinstance(row, dict) or set(row) != {"cmd", "rx"}:
        raise ValueError("行必须且只能包含 cmd、rx 两个字段")
    cmd, rx = row["cmd"], row["rx"]
    if not isinstance(cmd, list) or len(cmd) != len(CMD_KEYS):
        raise ValueError("cmd 必须是 4 元数组")
    if not isinstance(rx, dict) or set(rx) != set(RX_KEYS):
        raise ValueError(f"rx 字段必须为 {', '.join(RX_KEYS)}")
    if not all(is_int(v) for v in [*cmd, *(rx[k] for k in RX_KEYS)]):
        raise ValueError("所有值必须是十进制整数")
    return dict(zip(CMD_KEYS, cmd)), rx


def frame_values(reply, bad, n):
    """11 帧序列中 9..11 帧实际值：注入帧为 bad，其余为 reply。"""
    return [bad if pos == n else reply for pos in (9, 10, 11)]


def check_row(lineno, cmd, rx, count, tokens):
    """按规则校验单条记录，返回 n；失败抛 ValueError(原因)。"""
    reply, bad, n, token = (cmd[k] for k in CMD_KEYS)
    if not 0 <= reply < 1 << 24 or not 0 <= bad < 1 << 24:
        raise ValueError("reply/bad 必须是 24 位值")
    if reply == bad:
        raise ValueError("reply 与 bad 必须不同")
    for key in ("reply", "bad"):
        if rx[key] != cmd[key]:
            raise ValueError(f"{key} 回读不一致: 写入 {cmd[key]}, 回读 {rx[key]}")
    if n not in POSITIONS:
        raise ValueError(f"n 必须为 0/9/10/11，实际 {n}")
    if not 0 < token < 1 << 16:
        raise ValueError(f"token 不是非零 16 位值: {token}")
    if token in tokens:
        raise ValueError(f"token {token} 重复，与第 {tokens[token]} 行相同")
    tokens[token] = lineno
    if rx["magic"] != MAGIC:
        raise ValueError(f"magic 应为 0x{MAGIC:08X}，实际 0x{rx['magic']:08X}")
    want_status = (token << 16) | 0x60B
    if rx["status"] != want_status:
        raise ValueError(f"status 应为 {want_status}，实际 {rx['status']}")
    want_bitmap = 1 << (n - 1) if n else 0
    if rx["bitmap"] != want_bitmap:
        raise ValueError(f"bitmap 应为 {want_bitmap}，实际 {rx['bitmap']}")
    for pos, want in zip((9, 10, 11), frame_values(reply, bad, n)):
        if rx[f"obs{pos}"] != want:
            raise ValueError(f"obs{pos} 应为 {want}，实际 {rx[f'obs{pos}']}")
    if rx["accepted"] != count:
        raise ValueError(f"accepted 应递增为 {count}，实际 {rx['accepted']}")
    return n


def main(argv):
    if len(argv) != 2:
        print(f"用法: {argv[0]} <记录.jsonl>", file=sys.stderr)
        return 2
    count = 0
    base = None
    tokens = {}
    seen = set()
    first_n = last_n = None
    target_ok = False
    try:
        with open(argv[1], encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                if not line.strip():
                    print(f"第 {lineno} 行: 空行", file=sys.stderr)
                    return 1
                try:
                    cmd, rx = parse_row(line)
                    if not 0 <= rx["accepted"] <= 0xffffffff:
                        raise ValueError("accepted 超出 32 位")
                    if base is None:
                        base = rx["accepted"]
                    n = check_row(lineno, cmd, rx, (base + count) % 2**32, tokens)
                except ValueError as exc:
                    print(f"第 {lineno} 行: {exc}", file=sys.stderr)
                    return 1
                seen.add(n)
                first_n = n if first_n is None else first_n
                last_n = n
                if n == 10 and frame_values(cmd["reply"], cmd["bad"], n) == [
                        0xef4018, 0, 0xef4018]:
                    target_ok = True
                count += 1
    except (OSError, UnicodeDecodeError) as exc:
        print(f"无法读取 {argv[1]}: {exc}", file=sys.stderr)
        return 1
    problems = []
    if count == 0:
        problems.append((0, "没有记录"))
    else:
        if first_n != 0:
            problems.append((1, "首条记录的 n 必须为 0"))
        if last_n != 0:
            problems.append((count, "末条记录的 n 必须为 0"))
        missing = sorted(set(POSITIONS) - seen)
        if missing:
            problems.append((0, f"缺少注入位置 n={missing}"))
        if not target_ok:
            problems.append((0, "缺少 EF4018->000000->EF4018 第10帧注入"))
    for lineno, reason in problems:
        who = f"第 {lineno} 行" if lineno else "文件"
        print(f"{who}: {reason}", file=sys.stderr)
    if problems:
        return 1
    print(f"通过: {count} 条记录")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
