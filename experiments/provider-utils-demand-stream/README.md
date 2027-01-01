# Demand-driven provider response replay

From this directory run **python3 -B run.py all** (Python 3.9+, standard
library only). Use test, demo, or bench to run one part. It needs no network.
The payloads are synthetic chat deltas, with a split UTF-8 character, text,
split JSON tool arguments, a finish reason and a sentinel. The demo assembles
a tool proposal; it does not execute a tool.

| Mode | Contract |
| --- | --- |
| today | Source-level model of the pinned OpenAI chunk parser and non-cancelling default HTTP body loop. This is not the Zig binary. |
| push+ | Same synchronous push shape with persistent SSE framing, byte limits and cooperative callback stop; also benchmarked in a four-worker pool. Not PR #12 running. |
| pull | Caller owns independent cursors and chooses when each advances. A poll scans at most its work quantum and returns at most one event; wait means register for readiness, not spin. |

The push improvement already fixes fragmentation and allows early stop, so
neither is unique to pull. Pull additionally lets a single worker park a
cursor and revisit it independently, without waiting inside a callback or
restarting the request. Both improved variants use the same incremental
framer and the same chat reducer. The framer bounds line and data lengths
separately; the cursor keeps at most one unread body block, not an event queue.
The bound is on logical framing buffers, not allocator RSS or application
text/tool accumulation.

The panel uses 16 ready in-memory streams; four longer jobs are submitted
first. P95 is the nearest rank across 16 first decoded text events, then
the median across seven runs. Total is wall time to drain and decode the
panel, not time to generate a token. The four-worker row uses Python
threads and is not a Zig concurrency or HTTP/TLS measurement. The cancel
check counts replay-reader bytes inclusive of read-ahead, not billable tokens.

Scope deliberately excludes full SSE metadata/reconnect, HTTP, TLS, provider
schema coverage and live cancellation. The replay source's not-ready signal
stands in for transport readiness; a real adapter must implement readiness
and cancellation on the request and keep borrowed storage valid until use.
