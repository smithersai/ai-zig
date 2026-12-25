"""Synthetic speech shared by the mock server and the verifier.

Each spoken word is a sine tone followed by 20 ms of silence, so the words that
really reached the speaker can be read back from the played samples alone.
"""
import array
import math

RATE = 48_000
GAP_MS = 20
SPOKEN = {"15%": ["fifteen", "percent"], "$40": ["forty", "dollars"]}


def spoken_words(text):
    """[(spoken word, index of the source token it finishes, or None)]"""
    out = []
    for i, token in enumerate(text.split()):
        core = token.strip(".,;:!?\"'")
        parts = SPOKEN.get(core) or ([core] if any(c.isalnum() for c in core) else [])
        out += [(w, i if n == len(parts) - 1 else None) for n, w in enumerate(parts)]
    return out


def tone_ms(word):
    return 120 + 40 * len(word)


def frequency(word):
    return 300 + 25 * (sum(word.lower().encode()) % 60)


def word_pcm(word):
    step = 2 * math.pi * frequency(word) / RATE
    n = RATE * tone_ms(word) // 1000
    tone = array.array("h", (round(9000 * math.sin(step * i)) for i in range(n)))
    return tone + array.array("h", bytes(2 * RATE * GAP_MS // 1000))


def decode(pcm):
    """[(frequency, duration ms)] of every tone that was followed by silence."""
    tones, start, i = [], None, 0
    quiet = b"\0\0" * 48
    raw = pcm.tobytes()
    while i < len(pcm):
        silent = raw[2 * i : 2 * i + 96] == quiet
        if start is None and not silent:
            start = i
        elif start is not None and silent:
            seg = pcm[start:i]
            rises = [k for k in range(1, len(seg)) if seg[k - 1] < 0 <= seg[k]]
            hz = (len(rises) - 1) * RATE / (rises[-1] - rises[0]) if len(rises) > 1 else 0
            tones.append((hz, len(seg) * 1000 / RATE))
            start = None
        i += 48 if silent and start is None and raw[2 * i + 96 : 2 * i + 192] == quiet else 1
    return tones
