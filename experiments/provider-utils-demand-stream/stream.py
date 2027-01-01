"""Offline transport and two control flows for the same bounded SSE decoder."""
import re

READ = 8192
LIMIT = 65536
EOL = re.compile(rb"[\r\n]")


class StreamLimit(ValueError):
    pass


class Replay:
    """An in-memory body reader: None = not ready, b'' = EOF."""
    def __init__(self, body, stride=READ):
        assert stride > 0
        self.body, self.stride = body, stride
        self.pos = self.reads = 0
        self.ready = True
        self.closed = False

    def read(self, maximum):
        assert not self.closed and maximum > 0
        self.reads += 1
        if not self.ready:
            return None
        end = min(len(self.body), self.pos + min(maximum, self.stride))
        block = self.body[self.pos:end]
        self.pos = end
        return block

    def close(self):
        self.closed = True


class Framer:
    """Incremental OpenAI-style SSE data framing; no replay/automatic retry."""
    def __init__(self, limit=LIMIT):
        self.limit = limit
        self.line, self.data = bytearray(), bytearray()
        self.after_cr = self.seen_data = False
        self.first = True

    def append(self, target, tail):
        if len(target) + len(tail) > self.limit:
            raise StreamLimit("SSE line or event exceeds limit")
        target.extend(tail)

    def finish_line(self):
        line = bytes(self.line)
        self.line.clear()
        if self.first:
            line = line.removeprefix(b"\xef\xbb\xbf")
            self.first = False
        if not line:
            value = bytes(self.data) if self.seen_data else None
            self.data.clear()
            self.seen_data = False
            return None if value == b"[DONE]" else value
        field, _, value = line.partition(b":")
        if field == b"data":
            if self.seen_data:
                self.append(self.data, b"\n")
            self.append(self.data, value.removeprefix(b" "))
            self.seen_data = True
        return None

    def step(self, block, start, end):
        """Consume through at most one line break, from a nonempty range."""
        if self.after_cr:
            self.after_cr = False
            if block[start] == 10:
                start += 1
        match = EOL.search(block, start, end)
        stop = end if match is None else match.start()
        self.append(self.line, memoryview(block)[start:stop])
        if match is None:
            return end, None
        self.after_cr = block[stop] == 13
        return stop + 1, self.finish_line()


def push(source, receive, legacy=False, limit=LIMIT):
    """One synchronous call. False from receive stops only the improved push."""
    framer = None if legacy else Framer(limit)
    try:
        while True:
            block = source.read(READ)
            if block is None:
                raise BlockingIOError("synchronous body reader must wait")
            if not block:
                return
            if legacy:
                # Independent behavior model of OpenAI's per-chunk LF split.
                for line in block.split(b"\n"):
                    if line.startswith(b"data: ") and line[6:] != b"[DONE]":
                        receive(line[6:])
            else:
                pos = 0
                while pos < len(block):
                    pos, event = framer.step(block, pos, len(block))
                    if event is not None and receive(event) is False:
                        return
    finally:
        source.close()


class Pull:
    """Consumer owns a cursor. One poll scans <= quantum and yields <= one event."""
    def __init__(self, source, quantum=READ, limit=LIMIT):
        if quantum <= 0:
            raise ValueError("positive work quantum required")
        self.source = source
        self.quantum = quantum
        self.framer = Framer(limit)
        self.block = b""
        self.pos = 0
        self.closed = False

    def close(self):
        if not self.closed:
            self.closed = True
            self.source.close()
            self.block = b""
            self.pos = 0
            self.framer = None

    def poll(self):
        if self.closed:
            return "end", None
        remaining = self.quantum
        try:
            while remaining:
                if self.pos == len(self.block):
                    block = self.source.read(min(READ, remaining))
                    if block is None:
                        return "wait", None
                    if not block:
                        self.close()
                        return "end", None
                    self.block, self.pos = block, 0
                start = self.pos
                end = min(len(self.block), start + remaining)
                self.pos, event = self.framer.step(self.block, start, end)
                remaining -= self.pos - start
                if event is not None:
                    return "event", event
            return "yield", None
        except StreamLimit:
            self.close()
            raise
