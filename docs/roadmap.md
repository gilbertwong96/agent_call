# Roadmap

`docs/design.md` is the canonical spec. This page is the plan of record: the
order work lands in, what each slice has to prove, and what is deliberately not
scheduled. It changes more often than the design.

Current release line: `0.1.0` (prepared; not yet published).

## 1. Where this stands

- `0.1.0` is implemented and packaged: `run/3`, `resume/3`, the five public
  types, live events, the caller-owned context policy, streaming, and the
  four-codec replay matrix.
- 92 tests. `mix ci` is green on Elixir 1.20.5/OTP 29 and 1.18.6/OTP 27;
  `mix docs --warnings-as-errors` and `mix hex.build` are green.
- CI is wired; `priv/plts/` is ignored.
- Not published to Hex yet.

## 2. Delivery order for 0.1

Each slice ends with a green gate and a commit, and depends only on the slices
before it.

| # | Slice | Gate |
| --- | --- | --- |
| 1 | **Baseline.** VibeKit `mix ci` (`credo`, `dialyzer`, `spec_lint`, `ex_dna`, `reach`), a fixture HTTP server skeleton, and the CI workflow. Dependencies and the formatter are already in the scaffold. | `mix ci` green on the empty suite. |
| 2 | **Types and options.** `Result` (including `halt_reason`), `Pending` (including `last_usage`), `Error`, `Event` with exactly the fields design §9 pins; `AgentCall.Context` policy types; option validation as `:configuration`, including `on_event:` and `context:`; usage summation that skips `nil`. | Unit tests for validation, the structs' shapes, and nil-preserving totals. |
| 3 | **Single-turn loop.** Dispatch map from `ToolCall.describe/2`; `complete/3`; assistant turn plus user turn of results; the no-call finish; `:max_tokens` left visible; `:run_started`, `:step_started`, `:step_finished`, `:finished`; observer errors cannot change the run. | Happy path against a fixture server, the exact event sequence, and a replay test per bundled codec. |
| 4 | **Dispatch edges.** Invalid arguments, tool error, raise/exit, hallucinated name, a spec with no runner, empty and oversized results, duplicate names; `:tool_call_started` / `:tool_result` around each dispatch. | One test per row of design §12, each asserting the exact `ToolResult` the model would see, plus start-before-side-effect ordering. |
| 5 | **Budget.** Entry and pre-dispatch guards; a turn at the budget answers but runs no tool; `{:exhausted, _}` carries the transcript and `halt_reason: :budget`; nothing reaches `max_steps + 1`. | Termination tests, including a model that calls tools forever. |
| 6 | **Context policy.** `context:` option and `AgentCall.Context` types; `{:cont, messages}` pass-through and compaction; `{:stop, reason}` before a request; `:context_updated`; `halt_reason: {:context, reason}`; malformed returns and raises as `:configuration`. | Fixture server asserts the compacted messages; a stop at step 1 has `response: nil` and `steps: 0`; a stop after a turn keeps the last response; resume re-supplies the policy. |
| 7 | **Pending and resume.** Resuming from a serialized `Pending`; a multi-call pause; one user turn in call order; denial; approval/head mismatch; a re-pause; counters reported once; `:approval_required` and `:run_started(resumed?: true)` with continued step numbers; `context:` re-supplied. | `term_to_binary` round trip, and the three-call pause test, including its event sequence. |
| 8 | **Streaming.** Accumulator for text, thinking with signatures, and raw parts; assembler built with the client's JSON decoder; `finish/1`; `HTTP.Error` mapped to `:llm`; `id`/`model` nil; stream failures not synthesized; `:text_delta` / `:thinking_delta` only here. | Stream/complete parity from the same fixture content, delta gating and ordering, plus the replay tests in stream mode. |
| 9 | **Release.** README example, Hex metadata, CHANGELOG, docs, including the event and context contracts. | `mix ci` green at zero clones; `mix hex.build` clean. |

All nine slices are delivered; the table stays as the delivery record.

Slices 3–8 are the library; slices 1 and 9 are the packaging around it. Nothing
in a later slice changes a public type introduced earlier, so a slice can ship as
a pre-release if that becomes useful.

## 3. Deferred by choice

- **Parallel tool execution (`max_concurrency:`).** 0.2. Serial order is the
  transcript contract; parallelism changes result ordering and pause semantics, so
  it comes after those are pinned. Trigger: a caller with several slow,
  independent tools.
- **Cancellation.** Not in 0.1. The observer cannot halt; a UI stop button needs
  an explicit control option checked at step or tool boundaries, designed
  separately. Trigger: a product needs to stop a run without killing its task.
- **A public `step/2`.** Not scheduled. Reopen only if a second pause type
  (deferred execution, an external tool) appears; approval alone does not justify
  it.
- **Retry, backoff and rate limiting.** Never in core. `Error.cause` carries
  `retryable?` and `retry_after_ms`; the policy stays with the caller.
- **Persistence and resumable sessions.** `Pending` is serializable, but storage,
  expiry and rehydration are the caller's. No ETS table, database or process is
  planned.
- **Provider catalog, model routing and auth lookup.** `llm_call`'s non-goals
  too.
- **Memory, RAG, planning, sub-agents, multi-agent orchestration.** Framework
  territory.
- **Prompt templates and tool schema authoring.** `llm_call` and `tool_call` own
  them.
- **Non-text tool results.** Blocked on `llm_call`'s `ToolResult` type; revisit
  only if it widens.
- **Built-in token counting, window lookup, trimming or summarization.** Never
  in core. The `context:` policy is the seam; a reusable policy belongs in an
  application or a separate package.
- **Automatic retry after a provider context error.** Not in 0.1. The policy is
  the prevention; the provider error is the fallback. A retry action would change
  the policy decision union and needs its own bound.

## 4. What would change this plan

- **`StreamAssembler` grows a full-response fold.** Delete our accumulator. It is
  the largest bespoke piece and the one most likely to drift from the codecs.
- **`llm_call` changes the canonical transcript shape.** The replay tests and
  slices 3–8 move before any new feature; a broken transcript is not a bug to
  work around.
- **`ToolCall.Approval.Request` stops being serializable.** `Pending` is no
  longer data, the A1 escape hatch is gone, and the design reopens.
- **A second pause type appears.** The data-only escape hatch stops being
  sufficient and a `step/2` surface returns.
- **A caller needs parallel tools before 0.1 ships.** `max_concurrency:` moves
  into 0.1 — after pause semantics are pinned, not before.
- **Fixture-server replay fails for any dialect.** Stop feature work; the loop's
  transcript is wrong.
- **Event volume or blocking observers hurt throughput.** A per-run queue or
  process becomes the design; the observer contract does not promise isolation.
- **A product needs a stop button.** Cancellation gets its own explicit control
  option; it is never folded into the observer's return value.
- **A context policy needs a retry after the provider rejects a request.** The
  `decision` union gains a retry action with an explicit bound; that is a new
  design, not a context-policy tweak.
- **Callers keep reimplementing the same compaction policy.** A reference
  implementation belongs in a separate package, not in the core.

## 5. Criteria for a new capability

A capability enters the core only when all three hold:

1. It is expressible as data plus the existing outcome union, not as a new
   execution mode or a new return shape.
2. It adds no provider-specific branch, and `llm_call`/`tool_call` keep their
   jobs.
3. Its failure modes are testable against fixtures, and the tests assert what the
   model sees — not just what `run/3` returns.

Anything that fails the first is a different library, not a feature here.

## 6. Definition of done for 0.1

- `run/3` and `resume/3` implemented per design §9–§12.
- Every row of design §12 has a test asserting the exact tool result.
- Replay tests pass for the four bundled codecs.
- Termination, honesty and `Pending`-serialization tests pass.
- Event sequence tests pass for all four outcomes; an observer that raises cannot
  change an outcome; `:tool_call_started` precedes the tool's side effect.
- Context-policy tests pass: pass-through, compaction, stop at step 1, stop after
  a turn, malformed return/raise, resume, and `:context_updated` ordering.
- `mix ci` green with `ex_dna` at zero clones.
- README example compiles, Hex docs build, CHANGELOG records 0.1.0.
- No anti-goal from design §18 is present.
