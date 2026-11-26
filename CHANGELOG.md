# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## 0.1.0 - 2026-11-25

### Added

- `AgentCall.Input`: the input-pause payload (`source`, `target`, `call`,
  `spec`, `prompt`, `inserted_at`) and the `use AgentCall.Input` marker. Every
  tool a marked module declares is an input tool: its schema still reaches the
  model through `ToolCall.describe/2`, but inside `AgentCall` the function is
  never invoked and a call pauses with the assembled call and its spec.
- `resume/3` takes exactly one of `approval:` or `input:` (`{:answer, term}` or
  `{:cancel, term}`), matching `Pending.kind`. A tool-target answer is that
  call's rendered result and the rest of the turn runs; a cancel is an
  `is_error` result. A turn-target answer is one user message and the same model
  turn continues; a cancel returns `{:exhausted, _}` with
  `halt_reason: {:input, reason}` and sends no request.
- `Pending.kind` (`:approval | :input`), `Pending.input`, and `approval`
  nilable. Both pause kinds serialize with `:erlang.term_to_binary/1`, carry
  the results, remaining calls, counters and `last_usage`, and can pause again
  after a resume.
- `prompt:`: a one-arity caller policy at `:turn` and `{:tool, call}`
  boundaries. It returns `:cont` or `{:ask, payload}`; an ask pauses as an
  input pause with `source: :policy`. It runs again after a resume and must
  inspect the transcript or results. A raise, throw, exit or malformed return is
  a `:configuration` error.
- `:input_required` in the event union; `:run_started` reports `prompt?:` and
  `input_tools:`. Approval and input both finish as `:pending`, discriminated by
  `Pending.kind`.
- A marked input tool's call is checked before the `prompt:` policy, and the
  tool-phase policy before approval; an `arguments_error` still becomes an
  `is_error` result instead of a pause.

### Changed

- `Pending` is not compatible with 0.1: `kind` and `input` are new and
  `approval` is nilable. The four outcomes and the approval flow are unchanged;
  a consumer of the event union needs a catch-all for `:input_required`, and a
  `halt_reason` consumer needs `{:input, term}`.
- No new runtime dependency, process, store or application config. The library
  does not validate an input answer against a JSON schema; the caller's UI owns
  that.

## 0.1.0 - 2026-11-25

### Added

- `AgentCall.run/3`: one call runs the tool loop over `llm_call`.
  `request.tools` is the only tool list, and each call it produces goes through
  `ToolCall.run/4`.
- Four outcomes: `{:ok, Result.t()}`, `{:exhausted, Result.t()}`,
  `{:pending, Pending.t()}` and `{:error, Error.t()}`. `{:ok, _}` means the model
  asked for no more tools; a `:max_tokens` finish stays visible in
  `Result.stop_reason` instead of being flattened into success.
- `AgentCall.resume/3`: finishes a turn paused on approval by re-dispatching the
  paused call with the decision, running the rest of the turn in call order, and
  sending one user turn of results. A denial is an `is_error` result the model
  reads.
- `AgentCall.Pending`: serializable pause data carrying the request, the
  `ToolCall.Approval.Request`, the transcript, the results so far, the remaining
  calls and the counters. It survives `:erlang.term_to_binary/1` and resumes
  with its counters and last usage.
- `max_steps:`: budget guards at turn entry and before dispatch. A turn at the
  budget still receives its answer; its tools do not run, and `{:exhausted, _}`
  reports `halt_reason: :budget`.
- `context:`: a caller policy before every request that may pass the transcript
  through, replace it with a compacted one, or stop the run. A stop returns
  `{:exhausted, _}` with `halt_reason: {:context, reason}`; the library owns no
  tokenizer, model window, trimming or summary.
- `on_event:`: observe-only events for run, context, step, tool, approval and
  delta boundaries. `:run_started` is first and `:finished` is last, and an
  observer that raises cannot change the outcome.
- `stream: true`: each turn is read through `LlmCall.stream/3` and assembled
  internally — text, thinking with the signature that follows its block,
  `Content.Raw` parts and tool calls — with `:text_delta` and
  `:thinking_delta` events. The outcome shape is unchanged, but streamed
  responses do not fully match `complete/3`: `response.id`, `response.model`
  and `response.raw` stay `nil`, and tool calls are appended after text and
  thinking instead of at their provider position.
- `tool_opts:`, `max_result_bytes:` and `format_result:` for dispatch and result
  rendering, plus `codec:` and `headers:` forwarded to `llm_call`.
- `AgentCall.Result`, `AgentCall.Pending`, `AgentCall.Error`, `AgentCall.Event`
  and `AgentCall.Context` as the public data surface.
