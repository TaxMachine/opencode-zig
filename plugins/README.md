# Plugins (WASM guests)

The three plugins run as separate WebAssembly modules
(decisions-governor.wasm, context-mode.wasm, goal.wasm), built from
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

If a guest is missing, fails to load, or errors, routing falls back to
the previous behaviour (base model, no elision) rather than failing the
session. Oversized governor inputs are truncated by the host before
dispatch; the guest is the only implementation of the transforms.
