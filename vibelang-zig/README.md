# VibeLang Zig pilot for ai-zig

The [manifest](../vibelang-zig.json) describes 6 regions on [the baseline](https://github.com/smithersai/ai-zig/tree/6683c2214067aa2248db4424ffd05c832b4b2a17). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json build.zig | cmp - build.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `build.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 1862 | 1862 |
| Unique declaration files | 379 | 379 |
| Project manifest | 559 | 559 |

The authored input including the manifest uses **924 fewer tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — packageTest, compatibleTest, integration.
- Reference checks — No cross-form links declared.

Cross-check the test-module graph against production imports. Test missing imports and duplicate local bindings while preserving explicit libc settings.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
