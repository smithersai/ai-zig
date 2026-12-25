"""Original offline fixture tests; no credentials, model backend, or sockets."""
from contextlib import closing
from pathlib import Path
import json
import sqlite3
import tempfile
import unittest

from replay import Case, MODES, Protocol, TextSSE, View, follow, run, verify


class ReplayTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="port4158-test-"))

    def test_every_byte_split_and_multiline(self):
        fixture = Case("decoder", 3)
        raw = b": comment\r\n" + b"".join(fixture.trace())
        raw = raw.replace(b'{"choices": [', b'{"choices":\r\ndata: [', 1)
        for split in range(len(raw) + 1):
            p = TextSSE()
            self.assertEqual(list(p.feed(raw[:split])) + list(p.feed(raw[split:])),
                             fixture.pieces())
            self.assertTrue(p.done)
            self.assertEqual((p.finish, p.usage), ("stop", [11, 3]))

    def test_bad_frames_fail(self):
        fixtures = (
            b"data: [DONE]\n\n",
            b"data: {not json}\n\n",
            b"data: \xff\n\n",
            b"data: " + b"a" * 65536,
            (b"data:" + b"a" * 32769 + b"\n") * 2,
            b"data: " + json.dumps({"choices": [{"index": 0,
                "delta": {"tool_calls": []}}]}).encode() + b"\n\n",
        )
        for fixture in fixtures:
            with self.subTest(head=fixture[:50]), self.assertRaises(Protocol):
                list(TextSSE().feed(fixture))

    def test_identical_and_detach_and_cut(self):
        for case in (Case("steady", 9), Case("drop", 150, detach=2, attach=149),
                     Case("cut", 9, cut=3), Case("cut-after-finish", 9, cut=10),
                     Case("cut-while-away", 9, detach=2, attach=7, cut=5)):
            for mode in MODES:
                with self.subTest(case=case.name, mode=mode):
                    v, m = run(case, mode, self.root / f"{case.name}-{mode}.db")
                    verify(case, mode, v, m)

    def test_reopen_with_checkpoint_and_fresh_observer(self):
        case = Case("reopen", 80, detach=4, attach=76)
        path = self.root / "run.db"
        prior, m = run(case, "journal", path)
        verify(case, "journal", prior, m)
        checkpoint = View()
        for i, text in enumerate(case.pieces()[:5], 1):
            checkpoint.apply(i, "text", text)
        observer = View()
        with closing(sqlite3.connect(path)) as db:
            self.assertEqual(follow(db, checkpoint, page=3), 76)
            self.assertEqual(follow(db, checkpoint), 0)
            self.assertEqual(follow(db, observer, page=5), 81)
        for v in (checkpoint, observer):
            self.assertEqual((v.cursor, v.pieces, v.terminal),
                             (prior.cursor, prior.pieces, prior.terminal))

    def test_reject_duplicate_gap_and_post_terminal(self):
        v = View()
        v.apply(1, "text", "a")
        for seq in (1, 3):
            with self.assertRaises(ValueError):
                v.apply(seq, "text", "b")
        self.assertEqual((v.cursor, v.pieces), (1, ["a"]))
        v.apply(2, "error", "upstream_eof")
        with self.assertRaises(ValueError):
            v.apply(3, "done", ["stop", None])


if __name__ == "__main__":
    unittest.main()
