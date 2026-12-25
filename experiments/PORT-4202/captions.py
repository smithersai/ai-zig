"""Offline caption adapter: one ordered provider session, many reader cursors."""
import json
from pathlib import Path
import sqlite3

FRAME = 64 * 1024
PAGE = 128


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"


def hypothesis(raw):
    if len(raw) > FRAME:
        raise ValueError("frame too large")
    obj = json.loads(raw)
    kind = obj.get("type") if isinstance(obj, dict) else None
    if kind == "connected":
        return kind, None
    if kind not in ("partial", "final"):
        raise ValueError("unexpected frame type")
    start, end = obj.get("ts"), obj.get("end_ts")
    if not all(type(x) in (int, float) and 0 <= x <= 10**9 for x in (start, end)) or start > end:
        raise ValueError("invalid time range")
    parts = obj.get("elements")
    if not isinstance(parts, list) or not all(
        isinstance(p, dict) and isinstance(p.get("value"), str) for p in parts
    ):
        raise ValueError("invalid elements")
    text = "".join(p["value"] for p in parts)
    text.encode("utf-8")  # Reject unpaired surrogates before writing.
    if kind == "final" and not text.strip():
        raise ValueError("empty final")
    return kind, (start, end, text)


class Journal:
    """SQLite commits are the publication boundary for final cues."""
    def __init__(self, path, *, create=False):
        path = Path(path)
        self.writer = create
        self.connected = False
        self.draft = None
        if create:
            path.touch(exist_ok=False)
        target = path if create else path.resolve().as_uri() + "?mode=ro"
        self.db = sqlite3.connect(target, uri=not create)
        if create:
            self.db.executescript("""
                PRAGMA synchronous=FULL;
                CREATE TABLE cues(seq INTEGER PRIMARY KEY, start REAL, end REAL, text TEXT);
                CREATE TABLE lifecycle(state TEXT NOT NULL);
                INSERT INTO lifecycle VALUES ('open');
            """)
        self.open = create

    def __enter__(self):
        return self

    def __exit__(self, *error):
        self.db.close()

    def accept(self, raw):
        if not self.open:
            raise ValueError("session is not writable")
        kind, cue = hypothesis(raw)
        if kind == "connected":
            if self.connected:
                raise ValueError("unexpected second handshake")
            self.connected = True
        elif not self.connected:
            raise ValueError("missing handshake")
        elif kind == "partial":
            self.draft = cue if cue[2] else None
        else:
            with self.db:
                seq = self.db.execute(
                    "INSERT INTO cues(start,end,text) VALUES(?,?,?)", cue
                ).lastrowid
            self.draft = None
            return (seq, *cue)
        return None

    def finish(self, *, drained):
        if not self.open or (drained and not self.connected):
            raise ValueError("invalid finish")
        with self.db:
            self.db.execute("UPDATE lifecycle SET state=?",
                            ("complete" if drained else "incomplete",))
        self.open = False
        self.draft = None

    @property
    def state(self):
        state, = self.db.execute("SELECT state FROM lifecycle").fetchone()
        return "incomplete" if state == "open" and not self.writer else state

    def pages(self, after):
        """Call while ingest is paused; no cross-page concurrent snapshot promise."""
        high, = self.db.execute("SELECT COALESCE(MAX(seq),0) FROM cues").fetchone()
        if type(after) is not int or not 0 <= after <= high:
            raise ValueError("invalid cursor")
        while after < high:
            rows = self.db.execute(
                "SELECT seq,start,end,text FROM cues WHERE seq>? AND seq<=? ORDER BY seq LIMIT ?",
                (after, high, PAGE),
            ).fetchall()
            after = rows[-1][0]
            yield encode(rows)


class Replica:
    def __init__(self, checkpoint=()):
        self.rows = list(checkpoint)

    @property
    def cursor(self):
        return len(self.rows)

    def apply_page(self, wire):
        previous = self.cursor
        added = []
        for raw in json.loads(wire):
            row = tuple(raw)
            seq = row[0]
            if seq <= previous:
                if seq < 1 or self.rows[seq - 1] != row:
                    raise ValueError("conflicting replay")
            elif seq == previous + len(added) + 1:
                added.append(row)
            else:
                raise ValueError("gap in replay")
        self.rows.extend(added)
