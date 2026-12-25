# PORT-4159: DeepSeek replies that survive a lost connection

A prototype chat model for `packages/deepseek`. When a stream is cut, it sends the text received so far back as an assistant prefix and asks only for the rest. The caller sees one uninterrupted `LanguageModelV3` stream. A saved journal lets a reply continue after the application is killed.

Nothing here changes `packages/`. No test contacts DeepSeek.

## Run it

Needs Zig 0.17.1, Python 3 and Linux. Run from the repository root.

```sh
sh experiments/PORT-4159/build.sh /tmp/deepseek-client
python3 experiments/PORT-4159/check.py /tmp/deepseek-client demo
python3 experiments/PORT-4159/check.py /tmp/deepseek-client test
python3 experiments/PORT-4159/check.py /tmp/deepseek-client bench 40   # about 9 minutes
```

`replay_server.py` replays the package's recorded fixtures over local TCP and cuts connections on a fixed schedule. It rejects any prefix that is not exactly what was sent.

To see the package as it is now, which does not compile when imported:

```sh
P=packages
zig build-exe -lc -fno-emit-bin --dep deepseek -Mroot=experiments/PORT-4159/today.zig \
  --dep provider --dep provider-utils -Mdeepseek=$P/deepseek/src/index.zig \
  --dep provider -Mprovider-utils=$P/provider-utils/src/index.zig -Mprovider=$P/provider/src/index.zig
```

## Limits

- The prefix-completion behaviour is modelled from DeepSeek's documented beta feature. It has not been checked against the live service. Continuing from reasoning alone, and combining a prefix with tools, are the least certain cases.
- A server that ignores the prefix is detected only if it repeats the first 32 bytes. With sampling, a restarted reply may differ and go unnoticed, so use this only with an endpoint known to support prefixes.
- A connection that goes silent without closing hangs, because `StdHttpClient` ignores `timeout_ms`.
- Tool calls are delivered whole at the end of the reply. A call that was cut is requested again.
- Usage on a repaired reply is estimated at one token per delta, which held in the three fixtures. The prefix is also sent as input again on each repair.
- Images, files and provider tools return an error.

## Decision: EXPERIMENT

Adopt this for DeepSeek chat if at least 200 deliberate cuts against the live service, split between the chat and reasoning models, give all of:

- at least 99% of continuations accepted, with no repeated or missing text at the join;
- at least 95% of replies completed within five attempts, and at least 10 points more than `restart` on the same schedule;
- answer accuracy within 2 points of uncut replies on the same questions.

If any one fails, use `restart` instead.
