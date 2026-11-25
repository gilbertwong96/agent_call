# AgentCall Design

Status: draft for implementation
Date: 2026-11-25
Project: `agent_call`
Module namespace: `AgentCall`

## 1. Summary

`AgentCall` runs the tool loop that `LlmCall` deliberately does not: one call
takes a client, a canonical request and options, sends the request, runs the
tools the model asks for with `ToolCall.run/4`, appends the results, and repeats
until the model stops asking or the budget runs out. It returns the final
response, the transcript the model was last given, and the counters that
describe what happened.

The loop itself is small. The value is getting its hard edges right once, in a
library that can be tested against fixtures: parallel and streamed call
fragments, arguments the model did not generate as valid JSON, a tool that wants
human approval, a tool that fails or raises, a result too large for the next
request, and a loop that must stop.

The whole surface is two functions over data:

```text
AgentCall.run/3   -> {:ok | :exhausted, Result} | {:pending, Pending} | {:error, Error}
AgentCall.resume/3 -> the same, after an approval decision
```

`run/3` is a complete tool loop in one call. `resume/3` continues a loop that
paused on an approval request. There is no process, no supervision tree, no
store, no application config and no global state.

While it runs, an `on_event:` observer reports step, token and tool boundaries so
a product can show the work as it happens. The observer is read-only: it cannot
change a call, a result or an outcome.

Before each request, a caller-supplied `context:` policy may pass the transcript
through, replace it with a compacted one, or stop the run. The library never
counts tokens or drops a message on its own.

## 2. Position

### 2.1 What problem this solves

`LlmCall` names the agent loop as an anti-goal, and says so at the point of use:

> Approvals, audits and timeouts stay in `tool_call`, and the follow-up request
> stays with you: the library does not run an agent loop.

So every caller writes the same glue: read `LlmCall.Response.tool_calls/1`, run
each call through `ToolCall.run/4`, build a `%LlmCall.ToolResult{}`, append an
assistant turn plus a user turn of results, send again, and decide when to stop.
Every line of that glue has a hard edge.

The gap is narrow and real. Elixir's agent layer is already built on `req_llm`:
LangChain and Jido AI both depend on it. Both are frameworks — chains,
workflows, durable actors. A thin, stateless, one-call loop over a canonical IR
is unoccupied. It is also distribution: without an agent story, an `llm_call`
user who wants one adopts a different substrate and takes their message shapes
with them.

### 2.2 What this is not

`AgentCall` is not:

- a framework: no chains, graphs, workflows, planning, memory or prompt templates
- an orchestration runtime: no process per conversation, no durable actor, no
  scheduler
- a conversation store: no ETS, database or file format; `Pending` is data the
  caller stores
- a provider layer: providers remain `LlmCall` client modules; there is no
  catalog, routing or auth here
- a retry policy: it reports `LlmCall.Error.retryable?` and `retry_after_ms` and
  leaves the decision to the caller
- a tool framework: schema derivation, dispatch, approval, audit and timeouts
  stay in `tool_call`
- a streaming API: `stream: true` changes how a turn is read and enables delta
  events; it does not change the outcome
- an event bus: `on_event:` calls the caller's function in the loop's process;
  there is no queue, topic, replay or delivery guarantee beyond "in order"
- a context manager: it exposes a `context:` policy before each request, but
  owns no tokenizer, model window, trimming or summary. The caller decides
  whether to pass through, compact or stop.

### 2.3 Relationship to `llm_call` and `tool_call`

`llm_call` owns the wire: canonical request/response/messages, the codecs, the
client and the transport. `AgentCall` never re-encodes a request, never parses a
provider payload, and never invents a canonical message shape. Its transcript is
`LlmCall.Message` — assistant turns carry the response content verbatim,
including `ToolCall` parts, and tool results are content parts in a **user**
turn, which is `llm_call`'s canonical form.

`tool_call` owns dispatch: a module declares its tools and their schemas from
`@spec`/`@doc`, and `ToolCall.run/4` applies the module's approval, audit and
timeout policies. `AgentCall` derives its dispatch map from
`ToolCall.describe/2`, calls `ToolCall.run/4`, and turns the result into a
`%LlmCall.ToolResult{}`. It does not derive a schema.

`tool_call` is a direct dependency, not an implementation detail:
`%ToolCall.Approval.Request{}` appears in this library's public `Pending` type.

### 2.4 Relationship to LangChain and Jido AI

| Project | Focus |
| --- | --- |
| LangChain Elixir | Chains, conversation flow, tool execution, callbacks |
| Jido AI | Durable agents, actions, workflows, multi-agent orchestration |
| `AgentCall` | One stateless tool loop over `llm_call`'s canonical IR |

`AgentCall` can sit underneath those systems. It deliberately has no answer for
what a framework answers: where state lives, how many agents exist, or how a
conversation is routed.

## 3. Goals

- `AgentCall.run/3` performs a complete tool loop in one call.
- Correct on the hard edges: streamed call assembly, invalid arguments, tool
  failure, pending approval, result size, termination.
- Pure data in, pure data out. No processes, no supervision tree, no store, no
  application config, no globals.
- Testable end to end against a local HTTP fixture server, the way `llm_call`
  tests codecs — no network, no mocking of the protocol layer.
- Honest outcomes. A run that the loop itself stopped short — budget reached,
  approval needed, or a context policy stopped it — never returns `{:ok, _}`. A
  provider-side truncation (`:max_tokens`, `:content_filter`) is a normal model
  outcome, so it is carried in `Result.stop_reason` rather than flattened into
  success or hidden.
- Observable while it runs: an observe-only callback reports step, token and
  tool boundaries as they happen, so a product can render the loop live without
  this library owning a process.
- Context is a caller policy: before each request, a `context:` function may
  pass the transcript through, replace it, or stop the run. The library never
  trims silently and owns no tokenizer.
- No provider-specific branch anywhere in this library.

## 4. Non-goals for 0.1

- Memory, RAG, prompt templates, planning, sub-agents, multi-agent orchestration.
- Persistence of any kind, including resumable sessions across BEAM restarts.
  `{:pending, _}` carries serializable data, but nothing here stores it.
- A provider catalog or model routing. Providers remain caller modules.
- HTTP retry, backoff, or rate limiting. The loop surfaces
  `LlmCall.Error.retryable?` and `retry_after_ms`; the policy stays with the
  caller, as in `llm_call`.
- Control through the observer. `on_event:` is read-only: it cannot halt, skip
  or alter a call, and a callback error cannot change the run. Stopping a run
  early is the `context:` policy's decision, not an observer return value.
- Built-in context management: token counting, model-window lookup, trimming,
  summarization, or a default compaction policy. The `context:` seam is the
  library's whole contribution; the caller implements the policy.
- A durable event log or trace. The library emits events; recording them is the
  caller's job.
- Parallel tool execution. 0.1 runs calls serially; `max_concurrency:` is the
  0.2 opt-in.
- A public step machine. `run/3` is the only execution surface; approval is
  expressed as data, not as an insertion point.
- Tool schema authoring. `tool_call` derives schemas from `@spec`/`@doc`;
  `llm_call` projects them per dialect. Neither job moves here.

## 5. Design principles

1. **One call, one outcome.** The caller gets a finished state, not a machine to
   drive. Escape hatches are data (`Pending`) plus one resume function, not a
   second API.
2. **Honest outcomes.** `{:ok, _}` means the model asked for no more tools; it
   does not claim the answer was complete. A loop-stopped run is never `:ok`.
3. **Data, not processes.** Everything a paused run needs is in a struct, so the
   caller can persist it, hand it to a job, or drop it.
4. **Reuse the canonical form.** Transcripts are `LlmCall.Message`; tool results
   are `LlmCall.ToolResult`; failures are `LlmCall.Error` when `llm_call`
   produced them. No parallel types.
5. **Fail visibly, continue when the model can repair.** A broken tool result is
   sent back as an error result the model can read. A broken dispatcher or a
   broken approval is a tagged error to the caller.
6. **The budget guards side effects.** The step limit is checked before a model
   turn and again before any tool runs; a turn that has reached the budget still
   gets its answer, its tools do not run.
7. **Streaming is a reading mode.** `stream: true` and `stream: false` produce the
   same transcript and the same outcome shape from the same provider content.
8. **Observation is not control.** The observer sees step, token and tool
   boundaries in order; its return value is ignored and its errors never change
   the outcome. The library keeps no event history.
9. **Context is a policy, not a default.** Before each request the caller may
   pass the transcript through, replace it, or stop; the library never counts
   tokens, looks up a model window, or drops a message on its own. The transcript
   is what the model saw, and the event stream is the full history.
10. **One error type at the boundary.** `kind` says who is at fault;
    `cause` keeps the original `LlmCall.Error` for a caller that wants
    retryability.

## 6. Constraints

Hard facts this design lives with, each verified against the dependency:

| Constraint | Source |
| --- | --- |
| `ToolCall.run/4` returns `{:ok, term} \| {:pending, %ToolCall.Approval.Request{}} \| {:error, term}` | `deps/tool_call/lib/tool_call.ex` (`run/4`) |
| `%ToolCall.Approval.Request{}` holds `id, module, tool, args, reason, context, inserted_at` and contains no pids or closures | `deps/tool_call/lib/tool_call/approval.ex` |
| A resumed call must re-supply `validate_result:`, `timeout:`, `audit:`, `task_supervisor:`; the request stores no one-off options | `deps/tool_call/lib/tool_call/approval.ex` moduledoc |
| The pause happens before invocation; `{:required, reason}` does not run the tool | `deps/tool_call/lib/tool_call.ex` (`run/4` docs) |
| `LlmCall.Message.role` is `:user \| :assistant`; **tool results are content parts in a user turn**, not a `:tool` role | `deps/llm_call/lib/llm_call/message.ex` |
| `%LlmCall.ToolResult{}.content` is text-only (`[Content.Text.t()] \| String.t()`) | `deps/llm_call/lib/llm_call/tool_result.ex` |
| OpenAI Chat and Responses drop `is_error` on a tool result; the failure must be in the content text | `deps/llm_call/lib/llm_call/tool_result.ex` |
| A `ToolCall` with `arguments_error` set is replayable, and the repair is to send it back with a tool result saying the arguments were invalid | `llm_call` design §8.3 |
| `LlmCall.StreamAssembler.new/1` takes a `json_decoder:`; `feed/2` → `{:ok, asm, [ToolCall.t()]}`, and `finish/1` | `deps/llm_call/lib/llm_call/stream_assembler.ex` |
| `StreamAssembler` handles tool-call and stop events and ignores every other event | `deps/llm_call/lib/llm_call/stream_assembler.ex` |
| `%LlmCall.Response{}.usage` is `%LlmCall.Usage{} \| nil`, with `nil` meaning "not reported" per field | `deps/llm_call/lib/llm_call/usage.ex` |
| `LlmCall.Response.tool_calls/1` returns tool call parts in order | `deps/llm_call/lib/llm_call/response.ex` |
| `ToolCall.describe/2` returns `%{module:, name:, description:, parameters:}` per tool, so the dispatch map is derivable | `deps/tool_call/lib/tool_call.ex` |
| `LlmCall.complete/3` accepts only `codec:` and `headers:`; an unknown option is a `:validation` error attributed to the provider | `deps/llm_call/lib/llm_call.ex` (`@call_options`) |
| `LlmCall.stream/3` accepts `on_event:`, an observe-only 1-arity function whose return is ignored; a failure while reading raises `LlmCall.HTTP.Error` carrying an `%LlmCall.Error{}` | `deps/llm_call/lib/llm_call/stream.ex`, `http/error.ex` |
| `LlmCall.Tools.expand/2` turns modules, `{module, opts}` and specs into `%LlmCall.ToolSpec{}`; a module that does not `use ToolCall` is a `:validation` error | `deps/llm_call/lib/llm_call/tools.ex` |
| A stream that ends without its protocol terminator is an error, not a synthesized stop | `llm_call` design §12 |
| Capabilities are protocol-level; a model's context limit surfaces as a provider error, never a local fact | `deps/llm_call/lib/llm_call/capabilities.ex` |

Dependencies: `llm_call ~> 0.2` and `tool_call ~> 0.4`, both direct. Elixir
`~> 1.18`, matching `llm_call`.

Quality gate: the same VibeKit `mix ci` `llm_call` runs — `credo`, `dialyzer`,
`spec_lint` with warnings as errors, `ex_dna` at a zero clone budget, and
`reach`. That gate shapes the code: the tool-result failure paths share one
builder rather than a clause each.

## 7. Approaches considered

Three shapes were weighed.

**A1 — one-shot `run/3` that executes tools.** One call does everything and
returns a result. The 90% case writes nothing. Cost: no insertion point between
"the model asked" and "the tool ran".

**A2 — only a pure `step/2` machine.** `{:tool_calls, calls, cont}` or
`{:done, response}`. Fully inspectable, human-in-the-loop for free. Cost: the
caller writes the glue again, so the library earns nothing; without a `run/3`
nobody reaches for it.

**A3 — `run/3` implemented on top of `step/2`.** Both surfaces, one
implementation, so the step API cannot rot. Cost: two public APIs to specify and
defend.

**Chosen: A1.** The escape hatches that actually matter are expressible as data
rather than as an extra API. Pending approval is the only one, and it needs a
serializable struct and one `resume/3` — not a step machine. A3 was rejected as
scope the project did not want; A2 as a library with no reason to exist. A
second pause type would be the signal to reopen this.

### Observation

Three ways to expose the loop were weighed once live display became a
requirement rather than an afterthought.

**O1 — typed, observe-only events on `run/3` and `resume/3` (chosen).** An
`on_event:` 1-arity function receives an `%AgentCall.Event{}` at step, token,
tool and approval boundaries. Its return is ignored and its errors are rescued,
so it cannot alter the run. It fits A1: observation is data flowing out, not an
insertion point. Cost: a new public event vocabulary, and the caller must run the
loop off the UI process.

**O2 — forward `LlmCall.StreamEvent` and add tool events.** Full provider
fidelity and less new vocabulary, but a UI must handle two event types, raw
events carry no step or tool boundary, and `llm_call`'s event shape becomes part
of this library's public contract. Rejected.

**O3 — return an `Enumerable` of events, or subscribe to a run process.** The
most idiomatic streaming surface, with natural backpressure, but it replaces the
one-shot outcome model: errors and pauses become awkward inside an `Enumerable`,
and a caller that wants only the result must reduce. That is A3 in a different
dress. Rejected for 0.1.

### Context

Three ways to keep a growing transcript inside a model window were weighed.

**C1 — no seam; the caller pre-trims and restarts.** Smallest API, but the loop
grows the transcript after the caller has handed it over. When the window fills
mid-run there is no place to intervene; the provider fails the run after tools
have already run. Rejected.

**C2 — a caller-supplied policy before every request (chosen).** A `context:`
function receives the current transcript plus the step, the step budget, the
last turn's usage and the request; it returns the messages to send or a stop.
The caller owns token counting, window lookup, trimming and summarization. The
loop owns only the call site and the transcript replacement.

**C3 — library-owned context management.** Built-in tokenizers, model windows,
trimming or summarizing. Rejected: tokenizers and windows are model data
`llm_call` deliberately does not own, summarization is another model call with
its own cost and failure modes, and a default would silently change what the
model sees. Automatic retry on a provider context error is rejected for the same
reason plus provider-specific error detection.

## 8. Architecture

```text
                    caller (application, job, LiveView, CLI)
                                   |
                     AgentCall.run/3  |  resume/3
                                   |
                 +-----------------v------------------+
                 |            AgentCall loop          |
                 |  transcript, budget, tool results  |
                 +---------+----------------+---------+
                           |                |
            LlmCall.complete/3,       ToolCall.run/4
              LlmCall.stream/3               |
                           |                |
                 +---------v--------+   +---v------------------+
                 | LlmCall codecs   |   | tool_call modules    |
                 | OpenAI, Anthropic|   | (declared schemas,   |
                 | Gemini, ...      |   |  policies, dispatch) |
                 +---------+--------+   +----------------------+
                           |
                     provider HTTP
```

### Layers

1. **Loop** — sends a turn, reads tool calls, enforces the budget, builds the
   transcript, counts usage.
2. **Dispatch** — derives `name -> module` from `request.tools`, runs calls
   serially through `ToolCall.run/4`, renders results.
3. **Stream fold** — when enabled, folds events into the same response content
   the non-streaming path decodes.
4. **Observer** — emits `%AgentCall.Event{}` at step, token, tool and approval
   boundaries; the caller's function runs in the same process and its return is
   ignored.
5. **Context policy** — a caller function called before every request; it may
   replace the messages or stop the run, and the transcript follows what it
   returns.
6. **Types** — `Result`, `Pending`, `Error`, `Event`; plain structs, no behaviour.

Events leave the loop through the observer; they are not a return value and not
a stored log. The context policy sits between the budget check and the request,
not between the model and a tool call.

`LlmCall` keeps the transport, the codecs and the JSON seam. `ToolCall` keeps
schema derivation and execution policy. Neither is wrapped.

## 9. Public API

```elixir
@type outcome ::
        {:ok, AgentCall.Result.t()}
        | {:exhausted, AgentCall.Result.t()}
        | {:pending, AgentCall.Pending.t()}
        | {:error, AgentCall.Error.t()}

@spec run(LlmCall.Client.t(), LlmCall.Request.t(), keyword()) :: outcome()
@spec resume(LlmCall.Client.t(), AgentCall.Pending.t(), keyword()) :: outcome()
```

### 9.1 `run/3`

`run(client, request, opts)` — `request.tools` is the single source of truth: the
tools the model may call are the tools this loop can run. There is no second
`tools:` list to keep in sync.

| Option | Default | Meaning |
| --- | --- | --- |
| `max_steps:` | `8` | Model turns allowed. Must be a positive integer. |
| `stream:` | `false` | Run each turn over `LlmCall.stream/3` and assemble internally. |
| `tool_opts:` | `[]` | Passed to `ToolCall.run/4`: `timeout:`, `audit:`, `task_supervisor:`, `validate_result:`, `context:`, `approval:`. |
| `max_result_bytes:` | `8_192` | Cap on a rendered tool result before truncation is marked. |
| `format_result:` | `&__MODULE__.default_format/1` | `(term() -> String.t())` for a tool's return value. |
| `on_event:` | `nil` | `(AgentCall.Event.t() -> any())`, observe-only; see §9.6. |
| `context:` | `nil` | `(messages, AgentCall.Context.info() -> AgentCall.Context.decision())`, called before each request; see §9.7. |
| `codec:` / `headers:` | — | Forwarded. These are the only two options `LlmCall.complete/3` accepts. |

An unknown key is a `:configuration` error, never forwarded: `llm_call` would
reject it as a `:validation` error attributed to the provider, which reads as the
wrong thing. `max_steps:` must be a positive integer, `max_result_bytes:` a
non-negative one, `format_result:` a 1-arity function, `on_event:` a 1-arity
function or `nil`, and `stream:` a boolean; anything else is a `:configuration`
error. `context:` must be a 2-arity function or `nil`. `timeout:` is not a call
option — it is `%LlmCall.Client{timeout:}` for reads and
`http_opts: [request_timeout: …]` for the request.

`tool_opts:` is forwarded verbatim, so a caller may pass `approval: :granted` to
auto-approve every call and never see a `Pending`. `resume/3` overrides
`approval:` for the head call it was paused on; the rest of the turn uses
`tool_opts:` unchanged.

`format_result:` must return a binary. A renderer that returns anything else is a
broken dispatcher, so it is a `:tool` error rather than a silently inspected
value. `default_format/1` renders a binary verbatim and inspects everything else
without printable limits — a truncated map is a different bug than a large one.

### 9.2 `Result`

```elixir
defstruct [:response, :transcript, :usage, :steps, :tool_calls, :stop_reason, :halt_reason]

@type t :: %__MODULE__{
        response: LlmCall.Response.t() | nil,
        transcript: [LlmCall.Message.t()],
        usage: LlmCall.Usage.t() | nil,
        steps: non_neg_integer(),
        tool_calls: non_neg_integer(),
        stop_reason: LlmCall.stop_reason() | nil,
        halt_reason: nil | :budget | {:context, term()}
      }
```

`Result` carries the final `%LlmCall.Response{}`, the `transcript` the model was
last given, summed `usage`, `steps` taken (model turns), how many tool results
the loop produced (`tool_calls`), `stop_reason`, which is the final response's own
`LlmCall.stop_reason()` (`:end_turn | :max_tokens | :content_filter | :error | …`)
rather than a value of our own, and `halt_reason`, which is `nil` for a normal
finish, `:budget` when the step budget stopped dispatch, and `{:context, reason}`
when the context policy stopped the run.

`response` and `stop_reason` are `nil` when there is no response to report: a
context policy stopped before the first request, or a resumed run had no new
model turn — its next step was already beyond `max_steps:`, or the context policy
stopped before it. `resume/3` does not receive the paused turn's response in
`Pending`, so a resumed run reports none rather than an invented one.

`{:ok, _}` means "the model asked for no more tools"; it does not claim the
answer was complete. A `:max_tokens` finish therefore stays visible in
`stop_reason` instead of being flattened into success.

A context policy may replace the transcript (§9.7). `Result.transcript` is the
model-visible context, not an audit log: the event stream is the full history.

`{:exhausted, result}` carries the transcript so far, including the assistant turn
whose tool calls did not run, so the caller can see what the model asked for and
decide whether to raise the budget. `halt_reason` says why the loop stopped.

### 9.3 `Pending`

```elixir
defstruct [:request, :approval, :transcript, :results, :remaining, :steps, :tool_calls, :usage, :last_usage]

@type t :: %__MODULE__{
        request: LlmCall.Request.t(),
        approval: ToolCall.Approval.Request.t(),
        transcript: [LlmCall.Message.t()],
        results: [LlmCall.ToolResult.t()],
        remaining: [LlmCall.ToolCall.t()],
        steps: non_neg_integer(),
        tool_calls: non_neg_integer(),
        usage: LlmCall.Usage.t() | nil,
        last_usage: LlmCall.Usage.t() | nil
      }
```

`Pending` carries the serializable `%ToolCall.Approval.Request{}`, the request
being run, the transcript up to the pause (assistant turn included), the results
already produced in this turn, the calls still to dispatch — the paused one first
— and the counters so a resumed run reports totals once. `usage` is the
accumulated total; `last_usage` is the paused turn's own usage, kept so the
context policy sees the last prompt size after a resume. `request` is required,
not optional: `resume/3` receives no request, and needs it to rebuild the
dispatch map and continue the conversation. `request.messages` is the request as
the turn began; a context policy may already have compacted the transcript, and
`resume/3` overrides `request.messages` with `Pending.transcript` when it
continues, so those original messages are not sent again after a policy has run.

### 9.4 `Error`

```elixir
defstruct [:kind, :message, :cause]

@type kind :: :configuration | :llm | :tool
```

One error type at the boundary:

- `:configuration` — the caller's inputs cannot be run (unknown option, duplicate
  tool name, a `Pending` that no longer matches its approval).
- `:llm` — `llm_call` refused or failed the call; `cause` holds the
  `%LlmCall.Error{}`, so retryability is `cause.retryable?`.
- `:tool` — the dispatcher itself is broken (a `tool_opts:` value
  `ToolCall.run/4` rejects, a `resolve` that raises, a renderer that raises,
  throws, exits or returns a non-binary).

### 9.5 `resume/3`

`resume(client, pending, opts)` takes `approval:` (`:granted | :denied`,
required) plus whichever of `max_steps:`, `stream:`, `tool_opts:`,
`max_result_bytes:`, `format_result:`, `on_event:`, `context:`, `codec:` and
`headers:` the continued run needs.

`context:` is re-supplied, not stored in `Pending`: a policy is code, and the
resumed run is a new call. It runs before the next request, not before the
re-dispatched head call; `pending.transcript` is the context at the pause,
already compacted if the policy compacted it.

It re-dispatches the head of `pending.remaining` with the approval decision, then
runs the rest of `remaining` in order and sends **one** user turn of results in
call order. A denial becomes a normal `is_error` result — the model asked, was
refused, and is told. Re-dispatch is safe because the pause happened before
invocation; the paused call never ran.

The budget follows the run, not the call. The paused turn already passed both
budget guards, so `resume/3` finishes it; the next turn's entry checks the budget
against `pending.steps`. Lowering `max_steps:` below the steps already taken
therefore stops the loop before the next model turn, not in the middle of the
paused one.

A resumed run can pause again on a later call in the same turn: it returns a new
`Pending` with the updated `results`, `remaining` and counters.

Before any call runs, `resume/3` checks that `pending.approval` still describes
the head call: `approval.tool` must equal the call's name and `approval.args` must
equal its parsed arguments. The approval request stores no `call_id`, so that is
the strongest check the data allows. A mismatch is a `:configuration` error, not
a best-effort dispatch.

### 9.6 Events

```elixir
defstruct [:type, :step, :data]

@type type ::
        :run_started
        | :context_updated
        | :step_started
        | :text_delta
        | :thinking_delta
        | :tool_call_started
        | :tool_result
        | :step_finished
        | :approval_required
        | :finished

@type t :: %__MODULE__{type: type(), step: pos_integer() | nil, data: map()}
```

`on_event:` is an observe-only 1-arity function. It runs synchronously in the
loop's process, in order; its return value is ignored; an exception, throw or
exit from it is caught and does not change the run. It must return quickly — a UI
process is reached by `send/2` or PubSub, not by a blocking call. The library
adds no queue, no process and no backpressure, so a slow observer slows the loop.
`run/3` is synchronous; a product that must stay responsive runs it in a `Task`
or a job and lets the observer hand events to the UI process.

`step` is the model turn the event belongs to; it is `nil` on `:run_started` and
`:finished`.

| Event | When | Payload |
| --- | --- | --- |
| `:run_started` | once, before the first request | `%{resumed?: boolean, stream?: boolean, max_steps: pos_integer, tools: [String.t()], context?: boolean}` |
| `:context_updated` | when the policy returns a different message list | `%{before: non_neg_integer, after: non_neg_integer}` |
| `:step_started` | before each model request | `%{}`; the step is on the event |
| `:text_delta` | as text arrives, only with `stream: true` | `%{text: String.t()}` |
| `:thinking_delta` | as thinking text arrives, only with `stream: true` | `%{text: String.t()}` |
| `:tool_call_started` | before a call is dispatched | `%{call: LlmCall.ToolCall.t(), module: module() \| nil}` |
| `:tool_result` | after a call is rendered | `%{call: LlmCall.ToolCall.t(), result: LlmCall.ToolResult.t()}` |
| `:step_finished` | after the response is complete, before dispatch | `%{response: LlmCall.Response.t()}` |
| `:approval_required` | when a call pauses | `%{pending: AgentCall.Pending.t()}` |
| `:finished` | once, last | `%{status: :ok \| :exhausted \| :pending \| :error, stop_reason: LlmCall.stop_reason() \| nil, steps: non_neg_integer(), tool_calls: non_neg_integer(), halt_reason: nil \| :budget \| {:context, term()}}`, plus `error: AgentCall.Error.t()` when `status` is `:error` |

Guarantees:

- `:run_started` is first and `:finished` is last, exactly once. `status` mirrors
  the outcome union, so a UI renders the same four endings the caller receives.
- Validation happens before `:run_started`: a run rejected for options, a bad
  tool map or a bad `Pending` emits no events.
- `:step_started` precedes the request for that step; `:step_finished` follows
  the assembled response and carries it whole, so a non-streaming UI is complete
  without delta events. A turn that errors before a response exists emits no
  `:step_finished`; `:finished(:error)` is the ending.
- A model turn is one `:step_started` / `:step_finished` pair; `:context_updated`
  may immediately precede `:step_started`, and the tool events for the turn's
  calls fall between `:step_finished` and the next `:context_updated` /
  `:step_started`.
- The context policy runs after the budget check and before `:step_started`.
  When it returns a different message list, `:context_updated` is emitted first;
  when it returns `{:stop, reason}`, no `:step_started` follows and
  `:finished(:exhausted, halt_reason: {:context, reason})` ends the run.
  `halt_reason` is `:budget` or `{:context, reason}` on `:exhausted`, and `nil`
  on the other endings.
- Every dispatched call is announced before it runs. A call that pauses is
  announced, then `:approval_required` follows and no `:tool_result` exists yet;
  `resume/3` announces the same head call again before producing the result. A UI
  that keeps both the transcript and the live events dedupes by `call_id`, not by
  event count.
- Arguments that failed to parse, a name with no runner, a tool error and a
  raised tool all get the same start/result pair; the failure is in
  `result.is_error`, exactly as the model sees it.
- A dispatcher-level `:tool` error can end a run after `:tool_call_started`;
  `:finished(:error)` is the terminal signal and the UI clears the running call.
- Thinking signatures, provider `Raw` parts and response `raw` are not events of
  their own; they ride in the transcript and in `:step_finished`'s response. No
  event carries a `client`, header, credential or provider payload.
- A UI that appended delta events uses `:step_finished` to settle the step, not
  to render the same text again.
- Events are not stored. A caller that wants a full history records them; the
  transcript is the model-visible context, which a policy may have replaced.

`resume/3` emits `:run_started` with `resumed?: true` and continues step
numbering from `pending.steps`; the resumed head call keeps the step it was
announced under before the pause.

### 9.7 Context policy

```elixir
@type info :: %{
        step: pos_integer(),
        max_steps: pos_integer(),
        usage: LlmCall.Usage.t() | nil,
        request: LlmCall.Request.t()
      }

@type decision ::
        {:cont, [LlmCall.Message.t()]}
        | {:stop, term()}
```

`context:` is a 2-arity function called **before every model request**, after
the step-budget check and before `:step_started`. A module works too: pass
`&MyContext.fit/2`. It receives the current
messages; `info` carries the turn number, the step budget, the last response's
`LlmCall.Usage` (nil on the first request; `pending.last_usage` after a resume)
and the request being run, with `info.request.messages` equal to the first
argument. It decides:

- `{:cont, messages}` — send these messages. Returning the input unchanged is
  the no-op policy; returning a shorter list with old turns dropped, or a
  summarized one, is compaction. The returned list becomes the loop's messages
  and therefore the transcript.
- `{:stop, reason}` — stop before the request. The run returns
  `{:exhausted, %Result{halt_reason: {:context, reason}}}`; no model call is
  made. If the policy stops before the first turn, `response` and `stop_reason`
  are `nil` and `steps` is `0`.

The policy owns the decision the library cannot make: token counting, the model
window, what to keep, whether to summarize, and whether to stop. The library
does none of it. `info.usage` is the provider's own count for the last request,
which a policy can use instead of tokenizing everything; the current tool
results are not in it yet.

The returned list must be a non-empty list of `%LlmCall.Message{}`. Tool-call and
tool-result pairing is the policy's responsibility: `llm_call` validates the
next request, and a broken pairing is an `:llm` error, not something the loop
repairs. A policy that raises or returns anything else is a `:configuration`
error; the loop does not crash on caller code.

```elixir
context: fn messages, info ->
  if MyTokens.count(messages) > MyWindow.for(info.request.model) do
    {:cont, MyCompactor.compact(messages)}
  else
    {:cont, messages}
  end
end
```

A compaction replaces the transcript. `Result.transcript` and
`Pending.transcript` are the context the model actually saw; the event stream
is the full history. `resume/3` re-supplies `context:` because a function is
not serializable and the resumed run is a new call.

If the policy lets a request through and the provider still rejects it as too
long, the run returns `{:error, %Error{kind: :llm}}`; there is no automatic
retry. The policy is the prevention; the provider error is the fallback.

## 10. The loop

```
run(client, request, opts):
  tools = dispatch_map(request.tools)           # name -> module, via ToolCall.describe/2
  turn(1, request.messages, counters, tools, opts, request)

turn(step, messages, counters, tools, opts, request):
  # The budget is checked before the request, and again before any tool runs.
  # A turn at the budget still gets its answer; its tools do not run.
  step > max_steps -> {:exhausted, result(transcript: messages, halt_reason: :budget)}

  info = %{
    step: step,
    max_steps: max_steps,
    usage: counters.last_usage,
    request: %{request | messages: messages}
  }

  case fit(messages, info) do
    {:stop, reason} ->
      {:exhausted, result(transcript: messages, halt_reason: {:context, reason})}

    {:cont, messages} ->
      response  = complete(client, %{request | messages: messages}, opts)
      assistant = %Message{role: :assistant, content: response.content}
      calls     = LlmCall.Response.tool_calls(response)

      []    -> {:ok, result(transcript: messages ++ [assistant], stop_reason: response.stop_reason)}
      calls ->
          if step == max_steps,
            do: {:exhausted, result(transcript: messages ++ [assistant], stop_reason: response.stop_reason, halt_reason: :budget)},
            else: dispatch(step, messages, assistant, calls, tools, opts, counters, request)
  end

dispatch(step, messages, assistant, calls, tools, opts, counters, request):
  case run_serial(calls, tools, opts) do
    {:ok, results} ->
      turn(step + 1,
           messages ++ [assistant, %Message{role: :user, content: results}],
           count(counters, results), tools, opts, request)

    {:pending, approval, results, remaining} ->
      {:pending, %Pending{approval: approval,
                          transcript: messages ++ [assistant],
                          results: results,
                          remaining: remaining}}
  end
```

`fit/2` is the caller's `context:` policy, or a pass-through when none is
configured.

Four rules the pseudocode pins, each of which a naive loop gets wrong:

1. **The guard is at entry and before dispatch.** Only checking it on the
   no-calls branch lets a model call tools forever.
2. **A turn at `max_steps` still receives its answer; its tool calls do not
   run.** Running them would mean spending side effects after the budget is gone.
3. **`{:exhausted, _}` carries the transcript so far and a `halt_reason`**, so the
   caller can see what the model asked for and why the loop stopped.
4. **The context policy runs after the budget check and before the request.**
   `{:cont, messages}` replaces the transcript; `{:stop, reason}` is an
   `:exhausted` run with `halt_reason: {:context, reason}`, never `:ok` and never
   an `:llm` error. Nothing else in the loop drops a message.

Two shapes matter and are not interchangeable: the assistant turn carries the
response's content verbatim (including `ToolCall` parts), and the tool results go
into a **user** turn. That is `llm_call`'s canonical form; the four bundled codecs
each translate it into their own wire shape, and they accept it back.

`run_serial/3` runs calls in order and stops at the first `{:pending, _}`. A
paused call cannot be skipped: the model asked for it and no result exists yet.
`llm_call`'s pairing check validates result → call and leaves a call with no
result alone, so a turn sent with three calls and one result encodes cleanly here
and is rejected by the provider. That is the bug the `results`/`remaining` split
exists to prevent: `resume/3` re-dispatches the head of `remaining` with the
approval decision, continues the rest in order, then sends one user turn of
results in call order.

## 11. Tool dispatch

`request.tools` accepts `module`, `{module, opts}`, and `%LlmCall.ToolSpec{}`
(`llm_call` normalizes them per codec). Dispatch is built from the modules only:
`ToolCall.describe(module, codec_opts)` yields `%{module:, name:, ...}` per tool,
so `name -> module` needs no extra declaration and cannot drift from the schema
actually sent. `{module, opts}` reuses the codec options `llm_call` already
threads (`strict:`), not `tool_call` run options; run options live in
`tool_opts:`.

- A `%LlmCall.ToolSpec{}` entry declares a tool with no runner. If the model
  calls it, the loop does **not** abort: the call becomes a `ToolResult` with
  `is_error: true` and content naming the missing runner, and the model sees why.
- The same tool name declared by two modules is a `:configuration` error before
  the first request. Silently picking one would make the transcript unreplayable.
- A module that does not `use ToolCall`, a malformed entry, or a `describe/2`
  raise is a `:configuration` error before the first request, not a `:validation`
  error attributed to a codec.

## 12. Tool results and failure handling

| Situation | Behaviour |
| --- | --- |
| Context policy returns `{:cont, messages}` with a different list | Send the new list; emit `:context_updated`; the transcript becomes the model-visible context. |
| Context policy returns `{:stop, reason}` | `{:exhausted, %Result{halt_reason: {:context, reason}}}`; no request is made. `response` is `nil` if no turn ran. |
| Context policy raises or returns a bad shape | `{:error, %Error{kind: :configuration}}`; the loop does not crash on caller code. |
| Context policy returns messages that break tool pairing | The next `llm_call` request returns `:llm`; the loop does not repair it. |
| The provider rejects a request the policy allowed | `{:error, %Error{kind: :llm}}`; no retry; the policy is the prevention. |
| `call.arguments_error` is set | Do not call the tool. Send a `ToolResult` (`is_error: true`) naming the reason, so the model can repair. |
| Tool returns `{:ok, value}` | `ToolResult` with `format_result(value)`, capped at `max_result_bytes:`. |
| Rendered result is empty or whitespace-only | Substitute `"(no output)"`. Anthropic rejects a `tool_result` whose text block is empty *or* whitespace-only, so passing an empty string through would fail one codec and pass three. |
| Tool returns `{:error, reason}` | `ToolResult` with `is_error: true` and `inspect(reason)`; the turn continues. |
| Tool returns `{:pending, req}` | Stop. Return `{:pending, %Pending{}}` with `results` and `remaining`; `resume/3` continues. |
| Tool raises or exits | Rescued (or caught on exit), recorded as an `is_error` result naming the exception. A loop that dies on one bad tool is not worth its API. |
| The model calls a name no declared module provides | `is_error` result naming the name and the names that exist. The model hallucinated a tool; the loop tells it so. |
| A declared `%LlmCall.ToolSpec{}` has no runner | `is_error` result naming the tool and the missing runner. |
| `tool_opts:` is not a keyword list | `{:error, %Error{kind: :configuration}}` at the option layer; it is a caller input, not a tool result. |
| A `tool_opts:` value `ToolCall.run/4` rejects, a renderer raises, throws or exits, or `resolve` itself raises | `{:error, %Error{kind: :tool}}`. The dispatcher is broken, not the tool. |
| `resume/3` given a `Pending` whose head call no longer matches its approval | `:configuration` error before any call runs. |
| `LlmCall.complete/3` returns `{:error, err}` | `{:error, %Error{kind: :llm, cause: err}}`. No retry. |
| Streaming raises `LlmCall.HTTP.Error` | Rescued and mapped to `{:error, %Error{kind: :llm, cause: err}}`; stream mode and complete mode report the same outcome type. |
| `max_steps` reached with calls pending | `{:exhausted, _}` with `halt_reason: :budget`; the calls do not run. The caller's budget is not a normal finish. |
| Rendered result exceeds the cap | Truncate and say so in the content — the marker is part of the text the model sees. |

Truncation and `is_error` both land in the content text because OpenAI has no
error flag and no other channel; that is `llm_call`'s documented drop. The exact
wording of the truncation marker, the missing-runner text and the invalid-argument
reason is the builder's.

## 13. Streaming

With `stream: true`, each turn is `LlmCall.stream/3` folded by the loop itself.
The context policy runs before the stream is started, so it sees and may replace
the messages that are streamed. `%LlmCall.StreamAssembler{}` supplies **only**
the tool calls — `feed/2` handles tool-call and stop events and ignores
everything else — so text, thinking, `Raw` parts, usage and the stop reason are
this library's accumulator. The contract has to be written down or the two
reading modes disagree:

| Part | Folded from |
| --- | --- |
| `Content.Text` | `:text_delta`, in provider order; consecutive deltas form one block and a delta after another text or thinking part opens a new one |
| `Content.Thinking` | `:thinking_delta` text + signature, **paired**. A delta joins the block it opened only while that block is open: any other stream event (a content or tool-call boundary, a text delta, a terminal delta) closes it. A later thinking block therefore appends a new `Content.Thinking{}`, and its signature signs that block; a signature with no open block is dropped rather than attached to an earlier block. An unsigned thinking block is rejected by Anthropic and OpenAI. |
| `Content.Raw` | provider events the codec did not map; `data` is the stream event, not the complete-mode block |
| `ToolCall` | `StreamAssembler.feed/2` + `finish/1`, in `index` order, **appended after** every text, thinking and `Raw` part |
| `usage`, `stop_reason` | the terminal event; never synthesized |
| `response.id`, `response.model`, `response.raw` | **not recoverable** — `nil` in stream mode, documented rather than faked |

Text and thinking keep the order the provider emitted them in. Tool calls keep
`index` order among themselves, but a stream does not place them at their
provider position: in 0.1 they follow the text and thinking parts, so a turn
that interleaves calls between those parts has a different part order from
`complete/3`. `finish/1` closes any call still open when the stream ends.

A `Content.Raw` part is the event the codec could not map, so its `data` can
differ between the two reading modes for the same provider content; it is a
passthrough, not a parity guarantee.

The assembler is built with the client's resolved JSON module
(`client.config.json`) as its `json_decoder:`. Without it, every streamed call
would arrive with `arguments_error: :no_json_decoder` and be reported as invalid
arguments the model never produced. With it, streamed arguments decode exactly as
they do over `complete/3`, and a genuinely malformed fragment still reaches the
repair path.

`finish/1` is mandatory: a stream that ends without it is how truncated arguments
get reported as complete. A stream that ends without its protocol terminator is a
`:llm` error, not a synthesized stop — `llm_call` raises `LlmCall.HTTP.Error` for
it, and the loop maps that exception rather than inventing a terminal event.
`finish/1` also closes the step: no `:step_finished` is emitted before it.

The loop returns `{:ok, _}` or `{:exhausted, _}` with the same shape either way;
only the response fields the stream cannot recover (`id`, `model`, `raw`) are
`nil`. A caller can switch `stream:` on without changing anything else it does.
With `stream: true` the fold reports text and thinking as `:text_delta` /
`:thinking_delta` events (§9.6); with `stream: false` those events do not exist
and `:step_finished` carries the whole response. There is still no second return
type.

## 14. Usage accounting

`%LlmCall.Usage{}` uses `nil` per field to mean "not reported". Summing must
therefore skip `nil` rather than coerce it to `0`: a run where one step reported
no cache reads and another reported 40 has 40, not 40-by-assumption. A field that
is `nil` in every step stays `nil` in the total, and a run where no step reported
usage has `usage: nil`, not a zeroed struct.

## 15. Module layout

`lib/agent_call.ex` holds `run/3`, `resume/3` and the outcome types.
`lib/agent_call/result.ex`, `pending.ex`, `error.ex` and `event.ex` hold the four
public structs; `context.ex` holds the `AgentCall.Context` policy types. The
loop, the dispatch map, the result renderer and the stream accumulator are
internal modules; their names and boundaries are the builder's, and nothing
outside the package may depend on them.

`test/support/` holds the fixture HTTP server and the stub tool modules; they are
test support, not part of the design. There is no configuration file, no
application callback module, and no supervision tree.

## 16. Testing

The suite must not need a live API. A local fixture server per codec, as
`llm_call` does with `test/support/test_http_server.ex`, answers
`complete/3` and `stream/3`; the protocol layer is never mocked.

- **One test per row of §12**, each asserting the exact `ToolResult` the model
  would see — not just the return value.
- **Event sequences:** one test per outcome (`:ok`, `:exhausted`, `:pending`,
  `:error`) asserting the exact ordered event list, that `:run_started` is first,
  and that `:finished` appears once and last.
- **Observer safety:** an `on_event:` function that raises does not change the
  outcome, and a stub tool records its invocation to prove
  `:tool_call_started` arrives before the side effect.
- **Delta gating:** no `:text_delta` or `:thinking_delta` with `stream: false`;
  deltas arrive in order with `stream: true`.
- **Resume events:** `:run_started` carries `resumed?: true`, step numbering
  continues from `pending.steps`, and the paused head is announced again.
- **Context policy:** a pass-through returns the same list and emits no
  `:context_updated`; a compaction sends the compacted messages to the fixture
  server, emits `:context_updated`, and replaces `Result.transcript`; a stop at
  step 1 returns `{:exhausted, %Result{response: nil, steps: 0, halt_reason: ...}}`;
  a stop after a turn keeps the last response; a raise or bad return is a
  `:configuration` error; a pairing-breaking return is an `:llm` error.
- **Context inputs and resume:** `info.step`, `info.max_steps` and `info.usage`
  follow §9.7 (usage is nil on the first request), the policy is not called when
  the step budget is already exhausted, and `resume/3` re-supplies `context:`
  before the resumed request.
- **Honesty tests:** `{:exhausted, _}` is never `{:ok, _}`; `{:pending, _}` is
  never `{:ok, _}`; a truncated result says so; a `:max_tokens` finish surfaces in
  `stop_reason` rather than as a plain success; a stream without `finish/1` cannot
  report complete.
- **A replay test per codec:** the transcript `run/3` builds must encode again
  through `LlmCall.encode(codec, %{request | messages: transcript}, config)` for
  the four bundled dialects. `Codec.Conformance.assert_replays/3` builds its own
  assistant fixtures and cannot consume a transcript, so it is the wrong tool
  here.
- **A multi-call pause test:** three calls, the second needs approval — the
  resumed run sends one user turn with three results in call order, and the first
  result is not re-executed.
- **A serialization test:** `Pending` survives `:erlang.term_to_binary/1` and
  `binary_to_term/1` and resumes with the same counters.
- **A streaming parity test:** the same provider content read through
  `complete/3` and `stream/3` produces the same transcript, including thinking
  signatures.
- **Termination:** no input reaches step `max_steps + 1`, and a turn at the budget
  runs no tool.
- **Usage:** nil fields are skipped, not zeroed.

`mix ci` must be green with `ex_dna` at zero clones — a duplicated stop clause is a
gate failure, by design.

## 17. Compatibility and release policy

- The project is 0.x. This design is the contract; internals may change in a
  minor release without a shim. No compatibility layer is added for code this
  package just wrote.
- `Result`, `Pending`, `Error` and `Event` are the public structs. Adding a field
  to `Result` or `Error` is additive; adding one to `Pending` crosses a
  serialization boundary and is noted in the changelog.
- A `Pending` is data, not a session. It is guaranteed to resume with the release
  that produced it; cross-version resumption is not promised while 0.x.
- `AgentCall.Event` is public. A new event type can appear in a minor release, so
  a consumer needs a catch-all clause; removing or renaming an event type is
  breaking.
- `AgentCall.Context` is a public type. A new `decision` variant is breaking;
  `Result.halt_reason` and the nilable `response` are additive, but a consumer
  must handle a policy stop.
- A context policy is code, not data: it is not stored in `Pending`, so a resumed
  run must supply it again.
- The transcript is `llm_call`'s canonical message form. An `llm_call` breaking
  change to that form is a breaking dependency bump here.
- An unknown option is rejected, so a new option is additive. A new outcome
  variant would be breaking.
- `%ToolCall.Approval.Request{}` is part of the public `Pending` type; a change to
  its serializable fields is breaking here too.
- Retry, persistence and provider routing are caller policy. Nothing in this
  library stores or retries anything.

## 18. Anti-goals

If any of these appear, the design has drifted:

- a process per conversation, a supervision tree, or a GenServer
- a conversation store, ETS table, or Ecto schema
- re-implementing protocol, transport, JSON, or schema logic
- swallowing `{:pending, _}`, `arguments_error`, a tool error, or truncation
- inventing a canonical type that `llm_call` already owns
- provider-specific branches anywhere in this library
- a second `tools:` option that can disagree with `request.tools`
- a retry loop or a backoff policy
- an observer callback that can change control flow; the only control callback
  is the explicit `context:` policy
- an implicit or default context policy: the loop never trims on its own
- in-library token counting, window lookup, trimming or summarization
- a transcript that drops messages without a context policy
- events that carry client credentials, headers or provider payloads
- an event history kept by the library
- a fifth outcome variant

## 19. Decisions

Settled:

1. **A1, one-shot `run/3`.** A step machine is not public; approval is data plus
   `resume/3`. Reopen only if a second pause type appears.
2. **`Pending` carries the request.** `resume/3` has no request argument, and
   needs the model, params and tools to continue; this is a requirement, not a
   convenience.
3. **Serial tool execution in 0.1.** Order is the transcript contract; parallel
   execution is an opt-in for later.
4. **Streaming is assembled internally.** The accumulator lives here because
   `StreamAssembler` only owns tool calls; its JSON decoder comes from the
   client's config.
5. **Stream failures are `:llm` errors.** `LlmCall.HTTP.Error` is rescued so both
   reading modes return the same outcome type.
6. **The budget guards side effects.** Entry and pre-dispatch checks; a turn at
   the budget answers but does not run tools.
7. **Tool results are a user turn.** That is `llm_call`'s canonical form, not a
   choice.
8. **`tool_call` is a direct dependency.** Its approval request is in the public
   type.
9. **Only `codec:` and `headers:` are forwarded.** Everything else is either this
   library's option or an error.
10. **Live observation is a 0.1 feature.** `on_event:` is typed and observe-only;
    token deltas exist only with `stream: true`; a run cannot be stopped by an
    observer return.
11. **Context is a caller policy.** `context:` runs after the budget check and
    before each request; it may pass through, compact or stop. A stop is
    `:exhausted` with `halt_reason: {:context, reason}`. The transcript is
    model-visible, the event stream is the full history, and the library owns no
    tokenizer, model window, trimming or summary.

## 20. Design success criteria

This design is working if:

- A caller can run a complete tool loop with one function call, without writing
  the transcript, result and stop logic by hand.
- Every hard edge has a test that asserts the exact tool result the model would
  see, not just a return value.
- `{:ok, _}` never hides a budget stop, an approval pause, or a provider
  truncation.
- A transcript built by `run/3` replays through all four bundled codecs without
  repair.
- Streamed and non-streamed runs reconstruct the same text, thinking blocks with
  their signatures, and tool calls from the same provider content. In 0.1,
  `response.raw` is not captured in stream mode, and a tool call the provider
  interleaved between text or thinking parts is assembled after them, so the
  transcript's part order can differ.
- A product can render a run live — step, token, tool and approval boundaries —
  without the library owning a process or a store.
- A bug in the observer cannot change the run's outcome.
- A caller can compact, pass through or stop a run before a request without the
  library owning a tokenizer or a model window.
- No message is dropped without a context policy, and a policy stop is never
  `:ok`; `halt_reason` says whether the budget or the policy stopped the run.
- A `Pending` can be persisted as a binary and resumed without re-running a
  completed call.
- Adding a tool module requires no `AgentCall` change, and adding a provider
  requires no branch here.
- The package has no process, no store, no application config and no global state.
- The core has no retry, routing, memory or orchestration layer.

## 21. Builder's latitude

Naming and defaults are settled above only where a wrong guess changes the API.
The rest is the builder's:

- Internal module names and boundaries: loop, dispatch, renderer, accumulator.
- The exact wording of truncation, missing-runner, invalid-argument and
  hallucinated-name content.
- `default_format/1` beyond its two pinned rules: binaries verbatim (empty and
  whitespace-only handled per §12), everything else inspected without printable
  limits.
- Test strategy details beyond the required cases: the fixture server shape, the
  stub tool modules (ok, error, raise, pending, invalid arguments, empty,
  oversized), and fixture layout.
- Where inside each step the delta events are emitted, provided §9.6's order and
  the start/result pairing hold.
- A reference compaction policy or example (not shipped); the `decision` union
  and the `info` map are pinned.
- Project scaffolding, `mix ci` wiring, CI workflow, README and Hex metadata.
