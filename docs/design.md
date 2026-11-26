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

The loop can also pause for user input: a marked input-tool module or a
`prompt:` policy can ask a question, and `resume/3` carries the answer as a tool
result or a user message. Approval and input are two `Pending.kind`s, not two
APIs.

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
- User input is a pause: a marked input-tool module or a `prompt:` policy can
  ask the user a question; `resume/3` carries the answer as a tool result or a
  user message, and the four outcomes do not change.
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
rather than as an extra API. Pending approval was the first; 0.2 adds user input
as a second `Pending.kind`, also a serializable struct plus `resume/3`. Both fit
A1: a pause is data, not a step machine. A3 was rejected as scope the project did
not want; A2 as a library with no reason to exist. A pause that needs to inspect
a running computation between steps — not just carry a value — would be the
signal to reopen a step API; the 0.1 input pause does not.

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
2. **Dispatch** — derives `name -> %AgentCall.Dispatch.Tool{}` (runner, spec,
   input marker) from `request.tools`, runs calls serially through
   `ToolCall.run/4`, renders results.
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
| `prompt:` | `nil` | `(AgentCall.Input.info() -> :cont \| {:ask, term()})`, caller/policy prompts at the turn or tool boundary; see §22. |
| `codec:` / `headers:` | — | Forwarded. These are the only two options `LlmCall.complete/3` accepts. |

An unknown key is a `:configuration` error, never forwarded: `llm_call` would
reject it as a `:validation` error attributed to the provider, which reads as the
wrong thing. `max_steps:` must be a positive integer, `max_result_bytes:` a
non-negative one, `format_result:` a 1-arity function, `on_event:` a 1-arity
function or `nil`, and `stream:` a boolean; anything else is a `:configuration`
error. `context:` must be a 2-arity function or `nil`; `prompt:` must be a
1-arity function or `nil`. `timeout:` is not a call option — it is
`%LlmCall.Client{timeout:}` for reads and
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
        halt_reason: nil | :budget | {:context, term()} | {:input, term()}
      }
```

`Result` carries the final `%LlmCall.Response{}`, the `transcript` the model was
last given, summed `usage`, `steps` taken (model turns), how many tool results
the loop produced (`tool_calls`), `stop_reason`, which is the final response's own
`LlmCall.stop_reason()` (`:end_turn | :max_tokens | :content_filter | :error | …`)
rather than a value of our own, and `halt_reason`, which is `nil` for a normal
finish, `:budget` when the step budget stopped dispatch, `{:context, reason}`
when the context policy stopped the run, and `{:input, reason}` when a turn-phase
input prompt was cancelled.

`response` and `stop_reason` are `nil` when there is no response to report: a
context policy stopped before the first request, a resumed run had no new model
turn — its next step was already beyond `max_steps:`, or the context policy
stopped before it — or a turn-phase input prompt was cancelled before the
request. `resume/3` does not receive the paused turn's response in `Pending`, so
a resumed run reports none rather than an invented one.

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
defstruct [:kind, :request, :approval, :input, :transcript, :results, :remaining, :steps, :tool_calls, :usage, :last_usage]

@type t :: %__MODULE__{
        kind: :approval | :input,
        request: LlmCall.Request.t(),
        approval: ToolCall.Approval.Request.t() | nil,
        input: AgentCall.Input.t() | nil,
        transcript: [LlmCall.Message.t()],
        results: [LlmCall.ToolResult.t()],
        remaining: [LlmCall.ToolCall.t()],
        steps: non_neg_integer(),
        tool_calls: non_neg_integer(),
        usage: LlmCall.Usage.t() | nil,
        last_usage: LlmCall.Usage.t() | nil
      }
```

`kind` is `:approval` for an approval pause and `:input` for the 0.1 input pause;
the irrelevant payload is `nil`. The rest of the struct keeps the §9.3 meaning.
`AgentCall.Input` and the resume rules are in §22.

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

`resume(client, pending, opts)` takes exactly one of `approval:`
(`:granted | :denied`) or `input:` (`{:answer, term} | {:cancel, term}`),
matching `pending.kind`, plus whichever of `max_steps:`, `stream:`, `tool_opts:`,
`max_result_bytes:`, `format_result:`, `on_event:`, `context:`, `prompt:`,
`codec:` and `headers:` the continued run needs. A missing, duplicated or
wrong-kind decision is a `:configuration` error before anything runs.

`context:` and `prompt:` are re-supplied, not stored in `Pending`: both are code,
and the resumed run is a new call. `context:` runs before the next request, not
before the re-dispatched head call; `pending.transcript` is the context at the
pause, already compacted if the policy compacted it.

It re-dispatches the head of `pending.remaining` with the approval decision, then
runs the rest of `remaining` in order and sends **one** user turn of results in
call order. A denial becomes a normal `is_error` result — the model asked, was
refused, and is told. Re-dispatch is safe because the pause happened before
invocation; the paused call never ran.

For `kind: :input`, §22.5 defines the continuation: a tool-target answer is a
`ToolResult` in the same user turn; a turn-target answer is a user message and
the next request; a cancel is an `is_error` result for a tool and
`{:exhausted, halt_reason: {:input, reason}}` for a turn.

The budget follows the run, not the call. A resumed tool-target pause already
passed both budget guards, so `resume/3` finishes it and the next model turn
checks the budget against `pending.steps`. A turn-target pause happened before
the request, so its answer's model turn is checked against `pending.steps` first.
Lowering `max_steps:` below the steps already taken therefore stops the loop
before a model turn, not in the middle of a paused tool target.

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
        | :input_required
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
| `:run_started` | once, before the first request | `%{resumed?: boolean, stream?: boolean, max_steps: pos_integer, tools: [String.t()], context?: boolean, prompt?: boolean, input_tools: [String.t()]}` |
| `:context_updated` | when the policy returns a different message list | `%{before: non_neg_integer, after: non_neg_integer}` |
| `:step_started` | before each model request | `%{}`; the step is on the event |
| `:text_delta` | as text arrives, only with `stream: true` | `%{text: String.t()}` |
| `:thinking_delta` | as thinking text arrives, only with `stream: true` | `%{text: String.t()}` |
| `:tool_call_started` | before a call is dispatched | `%{call: LlmCall.ToolCall.t(), module: module() \| nil}` |
| `:tool_result` | after a call is rendered | `%{call: LlmCall.ToolCall.t(), result: LlmCall.ToolResult.t()}` |
| `:step_finished` | after the response is complete, before dispatch | `%{response: LlmCall.Response.t()}` |
| `:approval_required` | when a call pauses | `%{pending: AgentCall.Pending.t()}` |
| `:input_required` | when an input pause is built | `%{pending: AgentCall.Pending.t()}` |
| `:finished` | once, last | `%{status: :ok \| :exhausted \| :pending \| :error, stop_reason: LlmCall.stop_reason() \| nil, steps: non_neg_integer(), tool_calls: non_neg_integer(), halt_reason: nil \| :budget \| {:context, term()} \| {:input, term()}}`, plus `error: AgentCall.Error.t()` when `status` is `:error` |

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
  `halt_reason` is `:budget`, `{:context, reason}` or `{:input, reason}` on
  `:exhausted`, and `nil` on the other endings.
- Approval and input are both `:pending`; `Pending.kind` and `Input.source`
  discriminate. `:input_required` precedes `:finished(:pending)`, and a
  turn-phase cancel ends with `:finished(:exhausted, halt_reason: {:input,
  reason})`. The input contract is §22.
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
  tools = dispatch_map(request.tools)           # name -> Tool, via ToolCall.describe/2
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

The 0.1 input surface adds call sites without changing this turn shape: a
turn-phase `prompt:` runs after the context policy and before `:step_started`; a
tool-phase `prompt:` or a marked input tool runs before `ToolCall.run/4`. §22.6
is the ordering. The pseudocode above is the 0.1 subset; an input answer is a
user message (turn target) or a tool result (tool target), never a new outcome.

## 11. Tool dispatch

`request.tools` accepts `module`, `{module, opts}`, and `%LlmCall.ToolSpec{}`
(`llm_call` normalizes them per codec). Dispatch is built from the modules only:
`ToolCall.describe(module, codec_opts)` yields `%{module:, name:, ...}` per tool,
so `name -> %AgentCall.Dispatch.Tool{}` (the runner, the derived spec and the
input marker) needs no extra declaration and cannot drift from the schema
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
| A marked input-tool call has `arguments_error` | No pause; `is_error` result naming the invalid arguments. |
| `prompt:` raises, throws, exits or returns a bad shape | `{:error, %Error{kind: :configuration}}`; the loop does not crash on caller code. |
| An input `{:cancel, reason}` | Tool target: `is_error` result; turn target: `{:exhausted, halt_reason: {:input, reason}}`. |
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
`lib/agent_call/result.ex`, `pending.ex`, `error.ex`, `event.ex` and `input.ex`
hold the public structs; `context.ex` holds the `AgentCall.Context` policy types;
`input.ex` also holds the `use AgentCall.Input` macro and the prompt-policy types.
The loop, the dispatch map, the result renderer and the stream accumulator are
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
- **Input and prompts:** a marked input module pauses with `source: :model` and
  its answer/cancel; a turn prompt answer is a user message and a cancel is
  `{:exhausted, halt_reason: {:input, _}}`; a tool prompt answer is a result and
  a cancel is `is_error`; the input-tool check wins over the prompt policy;
  ordering with approval; `Pending` serialization for both kinds; no schema
  validation beyond rendering. §22.10 is the full matrix.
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
- 0.2 adds `AgentCall.Input`, `Pending.kind`/`input`, `resume input:`, the
  `prompt:` option, `:input_required`, and `halt_reason {:input, _}`. A `Pending`
  serialized by 0.1 is not promised to resume under 0.2.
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
- an observer callback that can change control flow; the only control callbacks
  are the explicit `context:` and `prompt:` policies
- an input pause that runs the tool; an input is a result, not an execution
- a JSON Schema validator or a prompt UI in the library
- a blocking callback that waits for the user inside the loop
- an implicit or default context policy: the loop never trims on its own
- in-library token counting, window lookup, trimming or summarization
- a transcript that drops messages without a context policy
- events that carry client credentials, headers or provider payloads
- an event history kept by the library
- a fifth outcome variant

## 19. Decisions

Settled:

1. **A1, one-shot `run/3`.** A step machine is not public; approval and input
   are data plus `resume/3`. The second pause type did not change that; reopen
   only if a pause needs to inspect a running computation between steps.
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
12. **Input is a second pause kind.** `Pending.kind` is `:approval | :input`;
    `resume/3` takes exactly one of `approval:`/`input:`; the four outcomes stay.
13. **Two input sources, one payload.** A `use AgentCall.Input` module
    (model-initiated) or a `prompt:` policy (caller/policy-initiated) produces
    `AgentCall.Input`; tool targets answer with a tool result, turn targets with
    a user message; cancels are `is_error` (tool) or `:exhausted` with
    `{:input, reason}` (turn). 0.1.0.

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
- A model can ask through a marked input module and a caller can ask through
  `prompt:`; both resume with one `input:` option and keep the four outcomes.
- A tool input answer is a result and a turn input answer is a user message; a
  cancel is honest (`is_error` for a tool, `{:input, _}` for a turn).
- The input surface adds no process, store, schema dependency or application
  config.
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
- The prompt payload shape, the UI, and a reference input module or prompt
  policy example (not shipped); the `Input` fields and the prompt `info` keys are
  pinned.
- Project scaffolding, `mix ci` wiring, CI workflow, README and Hex metadata.

## 22. Input and prompt control surface (0.2)

Status: 0.2 extension, approved 2026-11-25. This section extends §9.1, §9.2,
§9.3, §9.5, §9.6, §10, §12, §15, §16, §17, §18, §19, §20 and §21. Where they
conflict, this section wins for 0.2.

### 22.1 Why

Approval is a binary decision about a tool the model already asked for, and the
tool runs with the model's arguments. It cannot express "choose one of these" or
"supply the missing value". Both are common product requirements, so 0.2 adds an
input pause with two sources:

- **model-initiated** through a marked input-tool module;
- **caller/policy-initiated** through a `prompt:` policy at a turn or tool
  boundary.

Both are still data plus one `resume/3`: the four outcomes do not change, and no
step machine is introduced.

### 22.2 Types

`AgentCall.Input` is the public pause payload and the `use` macro for input-tool
modules:

```elixir
defmodule AgentCall.Input do
  defstruct [:source, :target, :call, :spec, :prompt, :inserted_at]

  @type source :: :model | :policy
  @type target :: :turn | {:tool, LlmCall.ToolCall.t()}

  @type t :: %__MODULE__{
          source: source(),
          target: target(),
          call: LlmCall.ToolCall.t() | nil,
          spec: LlmCall.ToolSpec.t() | nil,
          prompt: term(),
          inserted_at: DateTime.t()
        }

  defmacro __using__(opts) do
    quote do
      use ToolCall, unquote(opts)
      def __agent_call_input__, do: true
    end
  end
end
```

`Pending` gains two fields:

```elixir
defstruct [:kind, :request, :approval, :input, :transcript, :results, :remaining, :steps, :tool_calls, :usage, :last_usage]

# kind: :approval | :input
# approval: ToolCall.Approval.Request.t() | nil
# input: AgentCall.Input.t() | nil
```

An approval pause is `kind: :approval`, `input: nil`; an input pause is
`kind: :input`, `approval: nil`. `request`, `transcript`, `results`, `remaining`,
the counters and `last_usage` keep their §9.3 meaning. The pause kind is data; a
consumer that switches on `Pending.kind` sees both.

`resume/3` takes exactly one of:

```elixir
approval: :granted | :denied
input: {:answer, term()} | {:cancel, term()}
```

The option must match `pending.kind`; missing, both, or the wrong kind is a
`:configuration` error before anything runs. `prompt:`, `context:`, `on_event:`,
`tool_opts:`, the step/result/stream options and `codec:`/`headers:` are
re-supplied as in §9.5. There is no `input_tool:` option: the marked module in
`request.tools` is the identity.

`Result.halt_reason` gains `{:input, term()}`:

```elixir
@type halt_reason :: nil | :budget | {:context, term()} | {:input, term()}
```

`{:exhausted, _}` with `halt_reason: {:input, reason}` is a turn-phase prompt the
user cancelled. It is not an `:ok` run and not an `:llm` error.

### 22.3 Model-initiated input tools

An input tool is a module that uses `AgentCall.Input`:

```elixir
defmodule MyApp.AskUser do
  use AgentCall.Input

  @doc """
  Ask the user to choose.

  ## Parameters
    * `question` - the question
    * `options` - the choices
  """
  @spec ask(question :: String.t(), options :: [String.t()]) :: term()
  def ask(_question, _options), do: :ok
end
```

`use AgentCall.Input` performs `use ToolCall`, so `request.tools` accepts the
module as usual and `llm_call` projects the `@doc`/`@spec` schema for the codec.
The marker `__agent_call_input__/0` makes `Dispatch` treat every tool in that
module as an input tool: the function is never invoked, and a call to it pauses.
A dedicated module is expected; every tool it declares is an input tool.

A call to an input tool pauses with:

```elixir
%Pending{
  kind: :input,
  input: %Input{
    source: :model,
    target: {:tool, call},
    call: call,
    spec: spec,
    prompt: nil,
    inserted_at: DateTime.utc_now()
  },
  transcript: messages ++ [assistant],
  results: results_so_far,
  remaining: [call | rest],
  ...
}
```

The question and options are `call.arguments`; `Input.spec` is the
`%LlmCall.ToolSpec{}` derived for that tool, so a UI can render both without a
second description. If the call has `arguments_error`, the loop does **not**
pause: it sends the normal `is_error` tool result naming the invalid arguments so
the model can repair it.

A module that uses `AgentCall.Input` but is never called is inert. Using one
outside `AgentCall` calls its function normally; the marker only changes this
library's dispatch.

### 22.4 Caller and policy initiated prompts

`prompt:` is a 1-arity function or `nil`. It is called with the `info` map as
its only argument at two phases:

```elixir
%{
  phase: :turn | {:tool, LlmCall.ToolCall.t()},
  step: pos_integer(),
  max_steps: pos_integer(),
  usage: LlmCall.Usage.t() | nil,
  request: LlmCall.Request.t(),
  messages: [LlmCall.Message.t()],
  module: module() | nil,
  spec: LlmCall.ToolSpec.t() | nil
}
```

It returns `:cont` or `{:ask, payload}`. `payload` is caller data for the UI
(question, options, a form description, anything serializable). The policy does
not deny or stop; approval and `context:` already cover those. A raise, throw,
exit or malformed return is a `:configuration` error; the loop does not crash.

- `phase: :turn` runs after the budget check and the context policy, before
  `:step_started`. `{:ask, payload}` pauses with `target: :turn`,
  `source: :policy`, `call: nil`, `spec: nil`, `prompt: payload`.
- `phase: {:tool, call}` runs immediately before that call is dispatched, after
  the input-tool check and before `ToolCall.run/4`/approval. `{:ask, payload}`
  pauses with `target: {:tool, call}`, `source: :policy`, the call and its spec,
  and `prompt: payload`.

The policy runs again after a resume (the answer is a user message for `:turn`
and a result for `{:tool, _}`); it must inspect `info.messages` or the results and
return `:cont` once it has asked. The library keeps no "already asked" state.

### 22.5 Pending and resume

**Tool target** (`source: :model | :policy`, `target: {:tool, call}`):

- The paused call is the head of `remaining`; the tool never ran. The answer is
  rendered with `format_result`, capped by `max_result_bytes`, and substituted
  with `"(no output)"` when empty, exactly like a normal result. It becomes a
  `%LlmCall.ToolResult{call_id: call.id, name: call.name, is_error: false}`.
- `{:cancel, reason}` becomes an `is_error` result naming the cancellation; the
  turn continues. The model sees the refusal.
- `resume/3` checks the head call against `pending.input.call` by `call_id`, name
  and arguments before any call runs; a mismatch is `:configuration`.
- The rest of `remaining` runs serially, then one user turn of
  `pending.results ++ new_results`; the next model turn is `pending.steps + 1`.
  A later input or approval can pause again with a new `Pending`.

**Turn target** (`source: :policy`, `target: :turn`):

- The pause happens before the request; `transcript` is the current messages,
  `results: []`, `remaining: []`, `steps` is the completed turns.
- `{:answer, value}` is rendered and appended as
  `%LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: rendered}]}`;
  the loop continues the same model turn (`pending.steps + 1`). The context and
  prompt policies run again before the request; the prompt policy is responsible
  for not asking twice.
- `{:cancel, reason}` returns
  `{:exhausted, %Result{halt_reason: {:input, reason}, transcript: messages,
  steps: pending.steps, response: nil, stop_reason: nil}}` and sends no request.

A turn prompt can occur after N turns; its `Pending` does not store the paused
turn's response, so a cancel reports `response: nil`/`stop_reason: nil` rather
than an invented one. The transcript still carries the prior turns.

### 22.6 Ordering

```text
turn: budget -> context -> prompt(:turn) -> :step_started -> request -> :step_finished -> tools

tools, per call in order:
  marked input module?  -> :input_required (source :model)
  prompt({:tool, call}) -> {:ask, _} -> :input_required (source :policy)
  otherwise             -> ToolCall.run/4 (approval) -> run/result
```

The input-tool check precedes the prompt policy, so one call cannot be both. A
tool-phase prompt precedes approval; an ask there never reaches approval. Multiple
pauses in one turn are serial and the first one wins; `resume/3` continues from
it and may pause again. An approval-resumed head is re-dispatched, so the
tool-phase prompt policy runs for it again; an input answer consumes its head
without dispatching it, so that call is not re-offered to the policy.

### 22.7 Events

- `:input_required` is added to the event type union. It is emitted when an input
  pause is built, after `:run_started` and before `:finished(:pending)`, with
  `%{pending: %AgentCall.Pending{}}`.
- `:run_started` adds `prompt?: boolean` and `input_tools: [String.t()]` (the
  names of the marked input tools in `request.tools`).
- `:finished` keeps `status: :pending` for both pause kinds; `halt_reason` can be
  `{:input, reason}` for a turn-phase cancel.
- `Pending.kind` and `Input.source` are the UI's discriminator. No event carries
  a client, header, credential or provider payload.

### 22.8 Rendering, cap and validation

The input answer is rendered with `format_result`, capped by
`max_result_bytes`, and uses `"(no output)"` for empty/whitespace content. A
renderer that raises/throws/exits on an input answer is a `:tool` error, matching
§9.4. The library does **not** validate the answer against a JSON Schema: it has
no schema validator and does not add one; the caller's prompt UI validates. The
`Input` struct contains only serializable data; the caller's `prompt` payload and
answer must be serializable when the caller persists a `Pending` or an answer.

### 22.9 Failure handling

| Situation | Behaviour |
| --- | --- |
| A marked input module is not in `request.tools` | It cannot be called; no pause. |
| A call to a marked input tool has `arguments_error` | No pause; `is_error` result naming the invalid arguments. |
| `prompt:` raises, throws, exits or returns malformed | `{:error, %Error{kind: :configuration}}`; `:finished(:error)` if `:run_started` was emitted. |
| `resume/3` gives neither or both of `approval:`/`input:` | `:configuration` before anything runs. |
| `resume/3` kind does not match `Pending.kind` | `:configuration` before anything runs. |
| Tool-target head call differs from `Pending.input.call` | `:configuration`; no call runs. |
| `{:cancel, reason}` on a turn target | `{:exhausted, halt_reason: {:input, reason}}`; no request. |
| `{:cancel, reason}` on a tool target | `is_error` tool result; the turn continues. |
| Empty/whitespace input answer | `"(no output)"`. |
| Oversized input answer | Truncate and mark. |
| Renderer raises on the answer | `{:error, %Error{kind: :tool}}`. |
| Answer does not match the caller's UI schema | The library accepts it; the caller's UI validates before `resume/3`. |

### 22.10 Testing

- A marked input module's schema appears through `ToolCall.describe/2`; its function is never called; a call pauses with `source: :model`; the answer becomes its result; cancel is `is_error`; invalid arguments do not pause.
- A turn `prompt:` asks, the answer is a user message, the request follows; cancel is `:exhausted` with `{:input, _}`; the policy is not asked twice when it inspects the transcript.
- A tool `prompt:` asks before approval, the answer is the call's result, the tool does not run; a `:cont` decision still reaches approval; the input-tool check wins over the policy.
- `Pending` serialization with both kinds; resume mismatch; head match; counters/`last_usage`; multiple pauses; budget and context interaction; events and ordering; streaming turns that call an input tool; replay of an input result through all four codecs.
- No schema validation test beyond "any term is accepted and rendered".

### 22.11 Compatibility

- 0.2 is additive to the 0.1 approval flow. `Pending` gains `kind` and `input`;
  `approval` becomes nilable. A `Pending` serialized by 0.1 is not promised to
  resume under 0.2 (already the 0.x policy).
- `resume/3` gains `input:`; the event union gains `:input_required`;
  `halt_reason` gains `{:input, term}`; consumers need a catch-all for the event.
- `AgentCall.Input` and `use AgentCall.Input` are public. A marked module is not
  a normal runnable tool inside `AgentCall`; the marker is the contract.
- No new runtime dependency, process, store or application config.

### 22.12 Decisions

1. **Both sources.** Model-initiated through a marked module; caller/policy-initiated through `prompt:`.
2. **No name string.** `use AgentCall.Input` marks the module; no `input_tool:`, no reserved name.
3. **One pause kind.** `Pending.kind` is `:approval | :input`; the outcome union stays four values.
4. **Turn answers are user messages; tool answers are tool results.** The model-visible shape follows what the pause replaced.
5. **Cancel is honest.** A tool cancel is an `is_error` result; a turn cancel is `:exhausted` with `{:input, reason}`.
6. **No schema validation in the library.** The caller's UI validates the answer; the library renders and caps it.
7. **0.1.0.** 0.1.0 is prepared but unpublished; this is a new public control surface.

### 22.13 Builder's latitude

- Internal module names and boundaries for the input dispatch and prompt call sites.
- The exact `Input.spec` derivation for a marked module (the `%LlmCall.ToolSpec{}` shape from `ToolCall.describe/2`).
- The exact prompt `info` map beyond the pinned keys, the rendering of cancellation text and the prompt payload shape.
- A reference input module or prompt policy example (not shipped) and the UI.
