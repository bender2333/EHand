import contextlib, io, json, os, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import check

MAGIC = 0x45484E32
REPLY, BAD = 0x123456, 0xABCDEF
GOOD = [(0, 1, 2, 0x101), (9, 3, 4, 0x102), (10, 0xEF4018, 0, 0x103), (11, 7, 8, 0x104), (0, 0x654321, 0x111111, 0x105)]


def row(n, reply, bad, token, acc):
    return dict(
        cmd=[reply, bad, n, token],
        rx=dict(magic=MAGIC, status=token << 16 | 0x60B, bitmap=1 << (n - 1) if n else 0,
                obs9=bad if n == 9 else reply, obs10=bad if n == 10 else reply,
                obs11=bad if n == 11 else reply, reply=reply, bad=bad, accepted=acc))


def rows(seq):
    return [row(n, r, b, t, i) for i, (n, r, b, t) in enumerate(seq, 1)]


class TestCheck(unittest.TestCase):
    def run_check(self, records):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            if isinstance(records, str):
                f = tempfile.NamedTemporaryFile('w', suffix='.jsonl', delete=False, encoding='utf-8')
                with f:
                    f.write(records)
            else:
                f = tempfile.NamedTemporaryFile('w', suffix='.jsonl', delete=False, encoding='utf-8')
                with f:
                    for item in records:
                        f.write(json.dumps(item) + '\n')
            try:
                return check.main(['check.py', f.name]), err.getvalue()
            finally:
                os.unlink(f.name)

    def test_valid(self):
        self.assertEqual(self.run_check(rows(GOOD))[0], 0)

    def test_valid_ef4018_target(self):
        seq = [(0, 0xef4018, 0, 0x201), (9, 0xef4018, 7, 0x202), (10, 0xef4018, 0, 0x203),
               (11, 0xef4018, 9, 0x204), (0, 0xef4018, 0, 0x205)]
        self.assertEqual(self.run_check(rows(seq))[0], 0)

    def test_single_field_variations(self):
        cases = [
            ('magic', 'magic', 0x45484E33),
            ('status', 'status', 0x60B),
            ('bitmap', 'bitmap', 0x7),
        ]
        for _, key, val in cases + [('obs', 'obs9', 0x123), ('obs', 'obs10', 0x123), ('obs', 'obs11', 0x123),
                                    ('accepted', 'accepted', 99), ('reply_echo', 'reply', 1), ('bad_echo', 'bad', 2)]:
            recs = rows(GOOD)
            recs[2]['rx'][key] = val
            self.assertNotEqual(self.run_check(recs)[0], 0, key)

    def test_bad_cmd_fields(self):
        for n, r, b, t in [(8, REPLY, BAD, 0x200), (0, REPLY, REPLY, 0x201), (0, 1 << 24, BAD, 0x202),
                           (0, REPLY, BAD, 0)]:
            recs = rows(GOOD)
            recs[2]['cmd'] = [r, b, n, t]
            recs[2]['rx'].update(reply=r, bad=b, status=t << 16 | 0x60B,
                                 bitmap=1 << (n - 1) if n else 0,
                                 obs9=b if n == 9 else r, obs10=b if n == 10 else r,
                                 obs11=b if n == 11 else r)
            self.assertNotEqual(self.run_check(recs)[0], 0, (n, r, b, t))

    def test_stale_accepted(self):
        recs = rows(GOOD)
        recs[3]['rx']['accepted'] = 3
        self.assertNotEqual(self.run_check(recs)[0], 0)

    def test_missing_injection(self):
        recs = rows([GOOD[0], GOOD[1], GOOD[3], GOOD[4]])
        self.assertNotEqual(self.run_check(recs)[0], 0)

    def test_missing_target_ef4018(self):
        seq = [(0, 0xef4018, 0, 0x301), (9, 3, 4, 0x302), (10, 5, 6, 0x303), (11, 8, 7, 0x305), (0, 7, 8, 0x304)]
        self.assertNotEqual(self.run_check(rows(seq))[0], 0)

    def test_duplicate_token(self):
        seq = list(GOOD)
        seq[1] = (9, 3, 4, seq[0][3])
        self.assertNotEqual(self.run_check(rows(seq))[0], 0)

    def test_bad_frame_unrecovered(self):
        recs = rows(GOOD)
        recs[2]['rx']['obs11'] = 0
        self.assertNotEqual(self.run_check(recs)[0], 0)

    def test_bad_frame_and_bad_json(self):
        self.assertNotEqual(self.run_check('not json\n')[0], 0)

    def test_empty(self):
        self.assertNotEqual(self.run_check('')[0], 0)

    def test_first_last_n(self):
        seq = list(GOOD)
        seq[0] = (9, 1, 2, 0x101)
        self.assertNotEqual(self.run_check(rows(seq))[0], 0)
        seq = list(GOOD)
        seq[-1] = (10, 0x654321, 0x111111, 0x105)
        self.assertNotEqual(self.run_check(rows(seq))[0], 0)


if __name__ == '__main__':
    unittest.main()
