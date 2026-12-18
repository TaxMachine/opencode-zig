# Plugins (WASM guests)

The plugins run as separate WebAssembly modules
(decisions-governor.wasm, context-mode.wasm, goal.wasm,
skill-evolution.wasm), built from
the Zig sources in this directory and executed by the host runtime in
src/plugins-host/runtime.zig. The host creates a fresh Wasmtime store
per invocation: no imports, no WASI, fuel and memory limits enforced.

## Host / guest split

Guests own the plugin logic; the host owns capabilities a guest cannot
provide (network, database, subprocesses), mirroring the original plugin
host APIs:

- decisions-governor: routing/elision thresholds, title normalization,
  history caps (numeric hook), plus text transforms over the string ABI
  (alloc/invoke2: op 10 builds the text-model prompt, op 11 reshapes
  plain-JSON answers into decision answers, op 20 extracts loose JSON
  from model prose). The host performs the oracle HTTP calls (decision
  chain, fallbacks, cache, budgets) and tool plumbing.
- context-mode: output preview/folding economics (numeric hook over
  the scratch buffer). The host runs sandboxed commands and maintains
  the search index in its database.
- goal: the goal state-machine transition rules (numeric hook). The
  host persists goal state and exposes the goal tools.
- skill-evolution: Hermes-style self-evolving skills. The guest owns
  skill authoring validation, the advisory linter (oversized-body,
  incident-log-shape, references-sprawl), provenance, curator lifecycle
  transitions (active -> stale at 30 days unused -> archived at 90 days,
  never deleted), and creation-nudge decisions. The host gathers skill
  files and provenance, applies the write the guest returns, tracks
  usage, archives by moving files under .archive/, and exposes
  skill_manage / skill_view / skills_list tools. Created skills land in
  the managed skills root ($XDG_CONFIG_HOME/opencode/skills/<name>/);
  existing skills are patched in place wherever they live. The curator
  only touches agent-created skills in the managed root; locked skills
  refuse every write. After 5 tool-using executions the host queues a
  one-shot nudge (op 44) that rides the next prompt, mirroring Hermes'
  creation nudge. Not yet: Hermes' autonomous background-review fork
  drafting skills unattended, and its optional write-approval staging
  gate (writes are free by default here too).

If a guest is missing, fails to load, or errors, routing falls back to
the previous behaviour (base model, no elision) rather than failing the
session. Oversized governor inputs are truncated by the host before
dispatch; the guest is the only implementation of the transforms.

## Writing a plugin

`plugin.zig` is the guest SDK. A plugin is one Zig file in this
directory; `build.sh` picks it up automatically and the host loads it
at startup. Implement the handlers, register them at comptime, and the
host ABI exports (`hook`, `alloc`, `invoke2`) plus the wasm memory
export come from the SDK:

```zig
const plugin = @import("plugin.zig");

fn hook(a: u32, b: u32, c: u32, d: u32) u32 {
    // a == 0xffffffff is the host asking for the text-transform scratch
    // offset (see below); other operations are yours to define.
    if (a == 0xffffffff) return plugin.scratchOffset();
    return 0;
}

fn text(op: u32, s1: []const u8, s2: []const u8) []const u8 {
    const a = plugin.allocator();
    _ = a;
    return switch (op) {
        else => "",
    };
}

comptime {
    _ = plugin.Base(hook, text); // pass null for text when hook-only
}
```

- The numeric hook is what `Module.run` calls; return 0 for unknown
  operations. For the in-place text-transform ABI (`Module.transform`),
  return `plugin.scratchOffset()` for operation `0xffffffff`; the host
  then writes up to 16 KiB into `plugin.scratch` and calls
  `hook(op, len, limit, 0)`, reading `len` UTF-8 bytes back.
- The string ABI (`Module.callText`) calls `text` with both inputs
  already decoded; return the output bytes (they must be valid UTF-8 and
  live in `plugin.allocator()` memory, which the host copies out).
- `plugin.json` provides the envelope helpers the existing plugins use:
  `field`, `text`, `int`, `encode`, `parse`.
- Do not export `hook`, `alloc`, `invoke2` or `memory` yourself;
  `plugin.Base` owns those names.

`goal.zig` is a minimal working example built on the SDK. The other two
plugins predate it and still carry their own ABI boilerplate; converting
them is optional.
