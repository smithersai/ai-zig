import random
import unittest

from preview import LIMIT, MODES, RowFramer, chunks, events, fixture, replay

ROW = b'{"id":1,"label":"example","cents":-42}'


def observe(parser, ev):
    out = []
    replay(ev, parser, lambda *x: out.append(x))
    return out


def visible(out):
    return [item for kind, item, _ in out if kind == "preview"]


class PreviewTests(unittest.TestCase):
    def test_same_rows_for_every_two_way_byte_split(self):
        data = fixture(3)
        expected = [(i, 'Line "item" \\ { [π🙂] }\n ' + str(i), 87*i - 102)
                    for i in range(3)]
        for k in range(len(data) + 1):
            for name, parser in MODES.items():
                with self.subTest(split=k, mode=name):
                    out = observe(parser, events((data[:k], data[k:])))
                    self.assertEqual(visible(out), expected)
                    self.assertEqual(out[-1][0], "commit")

    def test_seeded_fragmentation(self):
        data = fixture(40)
        rng = random.Random(419)
        oracle = visible(observe(MODES["finish-once"], events((data,))))
        for _ in range(20):
            bounds = [0, *sorted(rng.sample(range(1, len(data)), 50)), len(data)]
            out = observe(RowFramer, events(data[a:b] for a, b in zip(bounds, bounds[1:])))
            self.assertEqual(visible(out), oracle)
            self.assertEqual(out[-1][0], "commit")

    def test_row_before_envelope_and_terminal_commit(self):
        parts = (b'{"rows":[', ROW, b']', b'}')
        for name, parser in MODES.items():
            out = observe(parser, events(parts))
            self.assertEqual(out[0], ("preview", (1, "example", -42),
                                     2 if name == "row-framer" else 4))
            self.assertEqual(out[-1], ("commit", None, 4))
        # A following row and the outer brace have not even been supplied.
        prefix_only = list(events(parts[:2]))[:3]
        self.assertEqual([x[0] for x in observe(RowFramer, prefix_only)],
                         ["preview", "abort"])

    def test_truncation_after_complete_row_revokes_preview(self):
        data = b'{"rows":[' + ROW + b','
        out = observe(RowFramer, events(chunks(data, 1)))
        self.assertEqual([x[0] for x in out], ["preview", "abort"])

    def test_complete_json_cannot_commit_on_failed_or_missing_transport(self):
        ok = list(events([b'{"rows":[' + ROW + b']}']))
        variants = (
            list(events([fixture(1)], success=False)),
            ok[:-1],
            [*ok[:-1], ("on_error", None)],
            [*ok[:-2], ("on_complete", None)],
            [ok[0], ("text_delta", ("other-block", fixture(1))), *ok[2:]],
        )
        for parser in MODES.values():
            for variant in variants:
                self.assertEqual(observe(parser, variant)[-1][0], "abort")

    def test_invalid_json_or_row_never_commits(self):
        cases = (
            b'{"rows":[' + ROW + b',]}',
            b'{"rows":[' + ROW + b']}junk',
            b'{"rows":[' + ROW + b'],"rows":[]}',
            b'{"rows":[{"id":1,"id":2,"label":"dup","cents":0}]}',
            b'{"rows":[{"id":true,"label":"x","cents":0}]}',
            b'{"rows":[{"id":9007199254740992,"label":"x","cents":0}]}',
            b'{"rows":[{"id":0,"label":"\xff","cents":0}]}',
            br'{"rows":[{"id":0,"label":"\ud800","cents":0}]}',
            b'{"rows":[{"id":0,"label":[],"cents":0}]}',
            b'{"rows":[{"id":0,"label":"x","cents":NaN}]}',
            b'{"rows":[]}\xc2\xa0',
        )
        for data in cases:
            for parser in MODES.values():
                with self.subTest(data=data, mode=parser.__name__):
                    self.assertEqual(observe(parser, events(chunks(data, 1)))[-1][0],
                                     "abort")

    def test_envelope_whitespace_empty_and_escaped_unicode(self):
        empty = b' \r{ "rows"  :  [\n]  } \t'
        data = br'{"rows":[{"id":1,"label":"\ud83d\ude42","cents":0}]}'
        for parser in MODES.values():
            self.assertEqual(observe(parser, events(chunks(empty, 1))),
                             [("commit", None, len(empty))])
            out = observe(parser, events(chunks(data, 1)))
            self.assertEqual(visible(out), [(1, "🙂", 0)])
            self.assertEqual(out[-1][0], "commit")

    def test_row_bound_inclusive_without_losing_prior_preview(self):
        stem = b'{"id":0,"label":"'
        tail = b'","cents":0}'
        exact = stem + b'x' * (LIMIT - len(stem) - len(tail)) + tail
        for rest, expected in ((exact, "commit"), (exact.replace(b'xx', b'xxx', 1), "abort")):
            data = b'{"rows":[' + ROW + b',' + rest + b']}'
            for chunk_size in (127, len(data)):
                out = observe(RowFramer, events(chunks(data, chunk_size)))
                self.assertEqual(out[0][1], (1, "example", -42))
                self.assertEqual(out[-1][0], expected)
                self.assertEqual(len(visible(out)), 2 if expected == "commit" else 1)


if __name__ == "__main__":
    unittest.main()
