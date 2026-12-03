# Laws

Properties stated in Elixir and checked by Lean's kernel through
[`lynx`](https://hex.pm/packages/lynx), plus the reason most of `lib/` cannot be
stated this way yet.

## Running

```bash
mix laws                        # MIX_ENV=laws, deps.get, then the laws
LYNX_DEBUG=lean mix laws        # per-module verification time
```

Every group writes its translated Lean to `tmp/<TestModule>/<group>/` when a
proof fails, and always under `LYNX_DEBUG=lean`. `LYNX_CACHE=0` disables the
verification cache.

`lynx` is a dep of the `:laws` env only, and laws live outside `test_paths`, so
`mix test`, `mix ci`, and CI are unchanged: no Lean build, no `elan` on a
runner. The dep must stay `{:lynx, "~> 0.2", only: :laws}` — adding
`runtime: false` stops the GenServer that checks laws and crashes the first law
file compiled.

`mix laws` goes through `sh -c` because `mix cmd` does not parse a
`VAR=value` prefix, and `cli: [preferred_envs: ...]` applies to tasks rather
than aliases.

## Verified

| Law | Property | Status |
| --- | --- | --- |
| `absent_name(name)` | `Dispatch.module/2` on a map with no entry answers `nil` for every name | kernel-checked |
| `declared_owner(owner)` | an entry's owner module reaches the caller unchanged, `nil` included | kernel-checked |

Both live in `laws/dispatch_laws_test.exs`; `laws/support/support.ex` holds the
`%Dispatch.Tool{}` builders they share.

## Writing a proof

- `~LEAN` holds the tactics *after* `: by`, so a proof does not start with `by`.
- Reference a translated function by its qualified name, as it appears in the
  generated `.lean`: `AgentCall.Dispatch.«module/2»`. `«AgentCall.Dispatch.module/2»`
  is a single opaque identifier and silently simplifies nothing.
- Read `tmp/<TestModule>/<group>/Elixir/.../*.lean` before writing a tactic. The
  generated `:ensures` function and the `laws.lean` theorem statement are the
  goal; the translated definitions name what to `simp` with.
- Use `Map.get/2`, not `x.field`. Field access compiles to a path that reaches
  `Kernel.inspect/1`, which the translation rejects (blocker 1).
- A law whose `requires:` returns false raises `ArgumentError` when called from
  an ordinary test, so a vacuity pin only asserts values inside its domain.

## Blockers

These are properties of `lynx 0.2.0` on Elixir 1.20.5/OTP 29, found while
stating the laws this project wanted. Each has a minimal reproducer.

### 1. `:erlang.atom_to_list/1` is not modelled

Any reachable `inspect/1` fails at translation time:

```text
** (CompileError) lib/macro.ex:2624: unsupported built-in function :erlang.atom_to_list/1
```

Reproducer: a law whose `expects:` is `struct(LlmCall.Usage, %{})` inspected by
`Map.get/2`, or any `x.field` access. `Kernel.struct/2`, `Inspect.Atom`, and
`:io_lib.format/2` all end there.

### 2. The `inspect` graph is a module cycle that cutoffs cannot break

Cutting the BIF moves the failure to:

```text
cyclic module call to Kernel.inspect/1
  (Kernel -> :elixir_erl_pass -> :elixir_aliases -> Macro -> Access
   -> Exception -> ErlangError -> Kernel)
```

`cutoff` replaces a function body, but the cycle is detected when the call is
translated, so no per-MFA cutoff breaks it. Git HEAD adds `cutoff_impls/2` for
protocols and still has no module-level cutoff, so upgrading does not help.

### 3. `Enumerable` costs twelve cutoffs and a termination proof

`Enum` translates only when every non-`List`/`Map` implementation is cut off,
one MFA at a time, and one of them belongs to `llm_call`:

```elixir
cutoff &Enumerable.Date.Range.reduce/3
cutoff &Enumerable.File.Stream.reduce/3
cutoff &Enumerable.Function.reduce/3
cutoff &Enumerable.GenEvent.Stream.reduce/3
cutoff &Enumerable.HashDict.reduce/3
cutoff &Enumerable.HashSet.reduce/3
cutoff &Enumerable.IO.Stream.reduce/3
cutoff &Enumerable.LlmCall.Dialect.OpenAI.Responses.Connection.Stream.reduce/3
cutoff &Enumerable.LlmCall.Stream.reduce/3
cutoff &Enumerable.MapSet.reduce/3
cutoff &Enumerable.Range.reduce/3
cutoff &Enumerable.Stream.reduce/3
```

`Enum.all?/2` then still needs a termination declaration for
`Enum.predicate_range/5` (`termination_suffix` with `partial_fixpoint`, or a
measure).

### What that leaves

Because `inspect/1` and `struct/2` are on almost every path, these targets are
out of reach today, and their laws are not written:

| Target | Reaches |
| --- | --- |
| `AgentCall.Usage.add/2` | `struct/2` |
| `AgentCall.Options.run/1`, `resume/1`, `checkpoint/1` | `struct/2` and `inspect/2` |
| `AgentCall.Context.fit/3` | `inspect/1` in every rejection message |
| `AgentCall.Dispatch.render/3`, `render_value/2` | `inspect/1` |
| `AgentCall.Dispatch.map/1` | `inspect/1` in its error clauses |
| `AgentCall.Loop`, `Stream`, `Checkpoint` | sockets, `term_to_binary`, `zlib` |

`Dispatch.module/2` is the one lookup with a clean graph, which is why it is the
one verified. `Dispatch.input_tools/1` and `rebind/2` would need the
`Enumerable` cutoffs and termination work above for a property that the ExUnit
suite already pins, so they were left out rather than half-done.

## Upstream

Worth filing on `josevalim/lynx` as one issue with two reproducers: the missing
`:erlang.atom_to_list/1`, and the `Kernel ⇄ Exception` cycle that survives
`cutoff &:erlang.atom_to_list/1`. Until both are addressed, a library whose
error messages interpolate `inspect/1` cannot be verified at all, which is most
of `lib/` here.
