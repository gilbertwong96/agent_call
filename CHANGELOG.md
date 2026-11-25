# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
- `on_event:`: observe-only events for run, step, tool, approval and delta
  boundaries. `:run_started` is first and `:finished` is last, and an observer
  that raises cannot change the outcome.
- `stream: true`: each turn is read through `LlmCall.stream/3` and assembled
  internally — text, thinking with the signature that follows its block,
  `Content.Raw` parts and tool calls — with `:text_delta` and
  `:thinking_delta` events. The outcome shape is unchanged, but streamed
  responses do not fully match `complete/3`: `response.id` and `response.model`
  stay `nil`, `response.raw` is not captured, and a thinking signature that
  arrives after another content part is not reattached in 0.1.
- `tool_opts:`, `max_result_bytes:` and `format_result:` for dispatch and result
  rendering, plus `codec:` and `headers:` forwarded to `llm_call`.
- `AgentCall.Result`, `AgentCall.Pending`, `AgentCall.Error`, `AgentCall.Event`
  and `AgentCall.Context` as the public data surface.
