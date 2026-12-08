defmodule AgentCall do
  @moduledoc """
  A stateless tool loop over `LlmCall`.

  See `docs/design.md` for the contract.
  """

  alias AgentCall.Dispatch.Tool

  alias AgentCall.{
    Checkpoint,
    Dispatch,
    Error,
    Event,
    Input,
    Loop,
    Options,
    Pending,
    Result,
    Telemetry
  }

  # A caller can hand-build a Pending or Checkpoint whose fields do not match
  # the struct type. Dialyzer sees only the type, so these defensive branches
  # are unreachable to it even though they turn a malformed record into a
  # configuration error.
  @dialyzer {:nowarn_function,
             [
               check_checkpoint_usage_field: 2,
               proper_list?: 1,
               check_remaining_list: 1,
               assistant_calls: 1,
               check_results_list: 1
             ]}

  @typedoc """
  What a run or a resumed run can return.

  `{:ok, result}` means the model asked for no more tools; `{:exhausted,
  result}` means the loop stopped before the model finished; `{:pending,
  pending}` means the run paused for approval or input, discriminated by
  `Pending.kind`; `{:error, error}` means the inputs or a dependency refused the
  run.
  """
  @type outcome ::
          {:ok, Result.t()}
          | {:exhausted, Result.t()}
          | {:pending, Pending.t()}
          | {:error, Error.t()}

  @doc """
  Runs one tool loop over `request`.

  `request.tools` is the single source of truth: the tools the model may call
  are the tools this loop can run. Options are those of design §9.1, §23.1 and
  §23.2.

  `context:` may also return `{:cont, messages, tools}` to replace the tool
  entries for that turn and later ones, which is how a run grants tools
  progressively; `Pending` and `Checkpoint` carry the narrowed set.

  `context:` may also return `{:redirect, client, request}` to send that turn and
  every later one with another client and request — a smaller window for one
  request, a fallback provider — without ending the run: the `run_id`, the
  counters and the transcript continuity are kept. The redirected request is
  what `Pending` and `Checkpoint` store; the client is the caller's argument to
  `resume/3` and `resume_checkpoint/3`.

  `cancel_when:` is checked at the three safe boundaries: before a request, before
  a turn's tools, and inside a streamed read. `max_concurrency:` runs
  a turn's calls in ordered waves of at most that many (default `1`); a later
  wave waits for the previous one, and a pause stops later waves. With a value
  greater than `1`, a tool-phase `prompt:` and `format_result:` run in worker
  tasks, so a policy or renderer that relies on process-local state is the
  caller's responsibility; `on_event:` stays in the loop's process. `run_id:`
  is the run's correlation id, generated when omitted.

  `provider_on_event:` observes the provider's own stream: a 1-arity function
  over `%LlmCall.StreamEvent{}`, forwarded to `LlmCall.stream/3` as `on_event:`,
  so it fires only with `stream: true` and is inert otherwise — the non-streaming
  read is handed `codec:` and `headers:` only. It is observe-only
  in the strictest sense: it runs before the stream's reducer, its return value
  is ignored, it cannot filter or replace an event, and a raise, throw or exit
  from it is caught and ignored, so it cannot change the request, the transcript,
  the outcome or the step budget. Each event is caught on its own, so a callback
  that always fails keeps being called and keeps failing silently.
  `on_event:` is the loop's decoded event stream; this is the raw one below it.

  The request's exact fields, its nested `messages`/`tools` shapes and every
  `Message`/content part are checked before the first event; an improper list, a
  non-`Message` entry, a fake nested struct or another malformed request is a
  `:configuration` error. This is a live-request check, so it does not require
  the request to be portable; checkpoint records still do.
  """
  @spec run(LlmCall.Client.t(), LlmCall.Request.t(), keyword()) :: outcome()
  def run(%LlmCall.Client{} = client, %LlmCall.Request{} = request, opts) when is_list(opts) do
    with :ok <- check_request_fields("request", request),
         {:ok, tools, entries} <- Dispatch.map(request.tools),
         request = %{request | tools: entries},
         :ok <- validate_request(request),
         {:ok, config} <- Options.run(opts) do
      Telemetry.run(config, fn ->
        notify_started(config, tools, false)
        Loop.run(client, request, config, tools)
      end)
    end
  end

  def run(_client, _request, _opts) do
    {:error,
     %Error{
       kind: :configuration,
       message: "run/3 expects a %LlmCall.Client{}, a %LlmCall.Request{} and keyword options"
     }}
  end

  @doc """
  Continues a run that paused.

  `pending` is the value `run/3` returned as `{:pending, pending}`. It takes
  exactly one decision for the pause: `approval:` (`:granted` or `:denied`) for
  a `kind: :approval` pause, or `input:` (`{:answer, term}` or `{:cancel, term}`)
  for a `kind: :input` pause. A decision that does not match the pause kind is a
  `:configuration` error before anything runs.

  An approval applies to the head of `pending.remaining`, the call the pause was
  about. That call is re-dispatched with the decision, the rest of the turn runs
  under `tool_opts:` unchanged, and the whole turn's results go back to the
  model in one user turn, in call order. A denial is an `is_error` result the
  model reads, not an abort.

  A tool-target input pause never ran its head call: `{:answer, value}` is
  rendered with `format_result:` and becomes that call's result, and
  `{:cancel, reason}` becomes an `is_error` result naming the cancellation. The
  rest of the turn then runs as above.

  A turn-target input pause happened before a model request: `{:answer, value}`
  is rendered with `format_result:` and capped by `max_result_bytes:`, appended
  as exactly one user message, and the same model turn continues at
  `pending.steps + 1`, running the context and prompt policies again.
  `{:cancel, reason}` is `{:exhausted, result}` with
  `halt_reason: {:input, reason}` and sends no request; `response` and
  `stop_reason` are `nil`, and the transcript is the one the pause carried.

  For a tool-target pause, before any call runs, the pause is checked against
  the head call: `pending.approval` by the head's name and parsed arguments (the
  approval request stores no call id), and `pending.input.call` by the head's
  call id, name and arguments. A mismatch is a `:configuration` error.

  A resumed tool-target pause already passed the step-budget guards, so it
  finishes even if `max_steps:` is now lower. A turn-target pause's answer
  starts the model turn it paused before, so the budget is checked against the
  steps already taken before that request. When that check stops the resumed
  run, `{:exhausted, result}` carries `response: nil` and `stop_reason: nil`,
  because the paused turn's response is not stored in `Pending`;
  `halt_reason: :budget`, the counters and the transcript describe the ending.
  A `context:` policy supplied to `resume/3` runs before the next model request,
  not before the re-dispatched head call; a policy stop there has the same nil
  `response` and `stop_reason`, with `halt_reason: {:context, reason}`.

  Because of that ordering, the policy cannot change the tool set the
  re-dispatched batch runs under: it may narrow from the next turn onward, but
  `pending.remaining` is dispatched with the set the `Pending` carried. To
  dispatch under a different set, narrow before the pause.

  A resumed run keeps the `Pending`'s `run_id` and accepts the run options of
  `run/3` except `run_id:`. A re-supplied `max_concurrency:` is a wave size and
  controls the resumed batch (default `1`): a parallel pause resumed without it
  runs serially. As in `run/3`, a value greater than `1` runs the tool-phase
  `prompt:` and `format_result:` in worker tasks. A re-supplied `cancel_when:`
  is checked at each new turn entry and before a new tool batch; it is not
  checked before the paused batch this function re-dispatches, because that
  batch runs under the explicit approval/input decision and was already
  admitted by the original run.

  Options are those of `run/3` plus the required decision; `on_event:` observes
  the resumed run, which starts with `:run_started(resumed?: true)`.
  `provider_on_event:` keeps observing the provider's raw stream on every
  streamed turn the resume reads.

  `tools:` re-supplies the `%AgentCall.RuntimeTool{}` entries the paused run
  declared. The stored request carries their specs only, so a resume without it
  answers those calls with the readable missing-runner result, and a runner whose
  spec differs from the stored one is a `:configuration` error before anything is
  dispatched. A name the stored request does not offer is ignored, and an entry
  that is not a runtime tool is inert rather than refused: a caller may pass the
  list it already holds.

  A `context:` redirect stores the request it chose in the `Pending`, not the
  client, so the `client` passed here is the one the next request goes to: pass
  the client the redirect picked, or the resumed run falls back to the one
  `run/3` was called with. A redirect may also name a runtime tool the run never
  declared, and a record stores its spec only, so `tools:` has to carry that
  runner again or those calls answer with the missing-runner result.
  """
  @spec resume(LlmCall.Client.t(), Pending.t(), keyword()) :: outcome()
  def resume(%LlmCall.Client{} = client, %Pending{} = pending, opts) when is_list(opts) do
    with :ok <- check_pending_fields(pending),
         {:ok, config} <- Options.resume(opts),
         :ok <- check_decision(pending, config),
         {:ok, stored, _entries} <- Dispatch.map(pending.request.tools),
         {:ok, tools} <- re_supply(stored, config.tools) do
      config = %{config | run_id: pending.run_id || Options.generated_run_id()}

      Telemetry.run(config, fn ->
        notify_started(config, tools, true)
        Loop.resume(client, pending, config, tools)
      end)
    end
  end

  def resume(_client, _pending, _opts) do
    {:error,
     %Error{
       kind: :configuration,
       message: "resume/3 expects a %LlmCall.Client{}, a %AgentCall.Pending{} and keyword options"
     }}
  end

  @doc """
  Continues a run from a completed tool turn.

  `checkpoint` is the value a `:checkpoint` event carried after a completed
  tool turn. It accepts the run options of `run/3` except `run_id:` and takes no
  approval/input decision: a checkpoint never paused. The checkpoint's
  `run_id` is kept, and the resumed run starts at `checkpoint.steps + 1`.

  The completed tools are not re-run. The next request uses
  `checkpoint.transcript`, and `steps`, `tool_calls`, `usage` and `last_usage`
  carry forward. The checkpoint is validated before any event or request: a
  malformed shape, request, transcript, counter or tool map is a
  `:configuration` error. A supplied `run_id:` or a decision is also a
  `:configuration` error.

  The budget is checked against `checkpoint.steps`. When the next turn would be
  beyond `max_steps:`, the run returns `{:exhausted, result}` with
  `response: nil`, `stop_reason: nil`, `halt_reason: :budget`, the checkpoint's
  transcript and counters, and sends no request.

  `context:`, `prompt:`, `cancel_when:`, `max_steps:`, `stream:`, `tool_opts:`,
  `max_result_bytes:`, `format_result:`, `max_concurrency:`, `codec:`, `headers:`,
  `on_event:`, `provider_on_event:` and `tools:` are re-supplied; none is stored
  in the checkpoint.
  `tools:` carries the runtime tools' runners, which a checkpoint cannot hold
  (see `resume/3`). A pause
  after a resume is a normal `%AgentCall.Pending{}`, answered with `resume/3`;
  the next completed tool turn emits a new `:checkpoint`. A streamed completed
  turn checkpoints; a stream failure discards its partial content, emits no
  checkpoint and returns the existing `:llm` error, so the last checkpoint is
  the retry point.

  A `context:` redirect stores its request in the checkpoint and not its client,
  so pass the client the redirect chose: this function's `client` is what the
  next request goes to. A redirect that named a runtime tool the run never
  declared needs that runner in `tools:` for the same reason `resume/3` does.
  """
  @spec resume_checkpoint(LlmCall.Client.t(), Checkpoint.t(), keyword()) :: outcome()
  def resume_checkpoint(%LlmCall.Client{} = client, %Checkpoint{} = checkpoint, opts)
      when is_list(opts) do
    with {:ok, config} <- Options.checkpoint(opts),
         :ok <- check_checkpoint(checkpoint),
         {:ok, stored, _entries} <- Dispatch.map(checkpoint.request.tools),
         {:ok, tools} <- re_supply(stored, config.tools) do
      config = %{config | run_id: checkpoint.run_id}

      Telemetry.run(config, fn ->
        notify_started(config, tools, true)
        Loop.resume_checkpoint(client, checkpoint, config, tools)
      end)
    end
  end

  def resume_checkpoint(_client, _checkpoint, _opts) do
    {:error,
     %Error{
       kind: :configuration,
       message:
         "resume_checkpoint/3 expects a %LlmCall.Client{}, a %AgentCall.Checkpoint{} " <>
           "and keyword options"
     }}
  end

  @doc """
  Renders a tool's return value as the text the model sees.

  A binary is rendered verbatim; everything else is inspected without printable
  or collection limits, because a truncated map is a different bug than a large
  one.

  `max_bytes` bounds the rendering instead of building a string that would be
  immediately truncated. A collection is rendered with at most `max_bytes`
  entries, and a rendering that elided any is necessarily over the budget —
  every entry renders to at least one byte — so a value that fits is never
  elided. The bound is approximate in the other direction: `inspect/2` counts
  entries, not bytes, so one large entry can overrun it, and the returned text
  is cut to `max_bytes` on a code-point boundary.

  `:infinity` keeps the unbounded rendering.
  """
  @spec default_format(term(), non_neg_integer() | :infinity) :: String.t()
  def default_format(value, :infinity) when is_binary(value), do: value
  def default_format(value, :infinity), do: uninspect(value)

  # A binary is already rendered text; bounding it is the caller's truncation
  # step, which owns the code-point boundary and the marker. Cutting here as
  # well let this function meet a value that was never text: there is no
  # `String.t()` to return then, and returning `""` reported a large malformed
  # result as no output.
  def default_format(value, _max_bytes) when is_binary(value), do: value

  def default_format(value, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    # `limit` counts *entries*, not bytes, so a container of large entries can
    # still overrun the budget in one element; the caller cuts the text to it.
    # The entry limit is the budget itself and no smaller: every entry renders
    # to at least one byte, so a rendering that elided anything is necessarily
    # over budget, and a smaller limit would elide a value that fits.
    uninspect(value, limit: max_bytes, printable_limit: max_bytes)
  end

  @doc """
  Renders a tool's return value without a byte budget.

  Equivalent to `default_format(value, :infinity)`.
  """
  @spec default_format(term()) :: String.t()
  def default_format(value), do: default_format(value, :infinity)

  defp uninspect(value, opts \\ []) do
    inspect(value, [printable_limit: :infinity, limit: :infinity] ++ opts)
  end

  # Validation has already run, so this is the first event of every accepted
  # run. `stream?` reports the reading mode the run will use; a context, prompt
  # or cancellation policy is configured or not, and `context?`/`prompt?`/
  # `cancel?` report which. `input_tools:` names the marked modules the model
  # may call for input.
  defp notify_started(config, tools, resumed?) do
    Event.notify(config.on_event, %Event{
      type: :run_started,
      step: nil,
      run_id: config.run_id,
      data: %{
        resumed?: resumed?,
        stream?: config.stream,
        max_steps: config.max_steps,
        max_concurrency: config.max_concurrency,
        tools: tools |> Map.keys() |> Enum.sort(),
        context?: not is_nil(config.context),
        prompt?: not is_nil(config.prompt),
        cancel?: not is_nil(config.cancel_when),
        input_tools: Dispatch.input_tools(tools)
      }
    })
  end

  # The decision must match the pause kind, and the pause must describe the head
  # call before anything runs. Each malformed field is named before the
  # comparison runs, so a bad `Pending` reports its actual shape instead of a
  # downstream `KeyError` or a misleading decision message.
  defp check_decision(%Pending{kind: :approval}, %Options{approval: nil}) do
    {:error,
     configuration(
       "a pending approval is resumed with approval: (:granted or :denied), not input:"
     )}
  end

  defp check_decision(%Pending{kind: :approval} = pending, %Options{}) do
    with :ok <- check_request(pending),
         :ok <- check_pending_transcript(pending),
         :ok <- validate_record(pending),
         :ok <- check_pending_scalars(pending),
         :ok <- check_pending_usage(pending),
         :ok <- check_run_id(pending),
         :ok <- check_approval(pending),
         :ok <- check_approval_input(pending),
         :ok <- check_remaining(pending),
         :ok <- check_results(pending) do
      check_approval_head(pending)
    end
  end

  defp check_decision(%Pending{kind: :input}, %Options{input: nil}) do
    {:error,
     configuration(
       "a pending input is resumed with input: ({:answer, term} or {:cancel, term}), " <>
         "not approval:"
     )}
  end

  defp check_decision(%Pending{kind: :input, input: %Input{target: :turn}} = pending, %Options{}) do
    with :ok <- check_request(pending),
         :ok <- check_pending_transcript(pending),
         :ok <- validate_record(pending),
         :ok <- check_pending_scalars(pending),
         :ok <- check_pending_usage(pending),
         :ok <- check_run_id(pending),
         :ok <- check_input_approval(pending) do
      check_turn_input(pending)
    end
  end

  defp check_decision(%Pending{kind: :input} = pending, %Options{}) do
    with :ok <- check_request(pending),
         :ok <- check_pending_transcript(pending),
         :ok <- validate_record(pending),
         :ok <- check_pending_scalars(pending),
         :ok <- check_pending_usage(pending),
         :ok <- check_run_id(pending),
         :ok <- check_input_approval(pending),
         :ok <- check_remaining(pending),
         :ok <- check_input(pending) do
      check_results(pending)
    end
  end

  defp check_decision(%Pending{kind: kind}, %Options{}) do
    {:error, configuration("Pending.kind must be :approval or :input, got: #{inspect(kind)}")}
  end

  # A stored request carries specs, not runners: `Dispatch.map/1` lowered them
  # before the request was written. `tools:` is how a caller puts the runners
  # back, and `Dispatch.rebind/2` only copies a runner whose name the stored
  # request already offered.
  defp re_supply(stored, nil), do: {:ok, stored}

  defp re_supply(stored, supplied) do
    with {:ok, tools, _entries} <- Dispatch.map(supplied),
         :ok <- check_supplied_specs(tools, stored) do
      {:ok, Dispatch.rebind(stored, tools)}
    end
  end

  # A runner whose spec no longer matches the one the model was offered would
  # execute a different tool than the caller approved, so the mismatch is named
  # rather than dispatched. A name the stored request never offered is ignored:
  # it cannot be called, and refusing it would force a caller to filter its own
  # tool list before every resume.
  defp check_supplied_specs(supplied, stored) do
    Enum.reduce_while(supplied, :ok, fn
      {name, %Tool{runner: runner, spec: spec}}, :ok when is_function(runner) ->
        case Map.fetch(stored, name) do
          {:ok, %Tool{spec: ^spec}} ->
            {:cont, :ok}

          {:ok, %Tool{}} ->
            {:halt, {:error, drifted(name)}}

          :error ->
            {:cont, :ok}
        end

      _entry, :ok ->
        {:cont, :ok}
    end)
  end

  defp drifted(name) do
    %Error{
      kind: :configuration,
      message:
        "tools: supplies a runner for #{inspect(name)} whose spec differs from the one " <>
          "the paused run offered; a resumed call must run the tool the caller saw"
    }
  end

  # A checkpoint is a struct a caller may have received from `load/1` or built
  # itself, so every field the loop reads is checked before the first event or
  # request. A bad shape must not be misreported later as a provider or loop
  # crash. The field check mirrors `Checkpoint.load/1`: a map carrying the struct
  # tag but not the record's fields is refused before a field read can raise.
  defp check_checkpoint(%Checkpoint{} = checkpoint) do
    with :ok <- check_checkpoint_fields(checkpoint),
         :ok <- check_checkpoint_request(checkpoint),
         :ok <- validate_record(checkpoint),
         :ok <- check_checkpoint_version(checkpoint),
         :ok <- check_checkpoint_run_id(checkpoint),
         :ok <- check_checkpoint_transcript(checkpoint),
         :ok <- check_checkpoint_steps(checkpoint),
         :ok <- check_checkpoint_tool_calls(checkpoint) do
      check_checkpoint_usage(checkpoint)
    end
  end

  defp check_checkpoint_fields(checkpoint) do
    fields = Map.keys(%Checkpoint{}) |> Enum.sort()

    if Enum.sort(Map.keys(checkpoint)) == fields do
      :ok
    else
      {:error,
       configuration("Checkpoint has an unexpected shape: #{inspect(Map.keys(checkpoint))}")}
    end
  end

  defp check_checkpoint_version(%Checkpoint{version: version}) do
    if version == Checkpoint.version() do
      :ok
    else
      {:error,
       configuration(
         "Checkpoint.version must be #{Checkpoint.version()}, got: #{inspect(version)}"
       )}
    end
  end

  defp check_checkpoint_run_id(%Checkpoint{run_id: run_id})
       when is_binary(run_id) and run_id != "",
       do: :ok

  defp check_checkpoint_run_id(%Checkpoint{run_id: run_id}) do
    {:error,
     configuration("Checkpoint.run_id must be a non-empty string, got: #{inspect(run_id)}")}
  end

  defp check_checkpoint_request(%Checkpoint{request: request}) do
    check_request_fields("Checkpoint.request", request)
  end

  defp check_checkpoint_transcript(%Checkpoint{transcript: transcript}),
    do: check_message_list("Checkpoint.transcript", transcript)

  defp check_pending_transcript(%Pending{transcript: transcript}),
    do: check_message_list("Pending.transcript", transcript)

  defp check_message_list(name, messages) when is_list(messages) do
    if proper_list?(messages) do
      case Enum.split_with(messages, &valid_message?/1) do
        {_valid, []} ->
          :ok

        {_valid, [invalid | _]} ->
          {:error,
           configuration("#{name} contains an invalid %LlmCall.Message{}: #{inspect(invalid)}")}
      end
    else
      {:error, configuration("#{name} is not a proper list of %LlmCall.Message{}")}
    end
  end

  defp check_message_list(name, _messages) do
    {:error, configuration("#{name} is not a list of %LlmCall.Message{}")}
  end

  defp valid_message?(%LlmCall.Message{} = message), do: Checkpoint.validate_live(message) == :ok
  defp valid_message?(_message), do: false

  defp check_checkpoint_steps(%Checkpoint{steps: steps})
       when is_integer(steps) and steps >= 0,
       do: :ok

  defp check_checkpoint_steps(%Checkpoint{steps: steps}) do
    {:error,
     configuration("Checkpoint.steps must be a non-negative integer, got: #{inspect(steps)}")}
  end

  defp check_checkpoint_tool_calls(%Checkpoint{tool_calls: tool_calls})
       when is_integer(tool_calls) and tool_calls >= 0,
       do: :ok

  defp check_checkpoint_tool_calls(%Checkpoint{tool_calls: tool_calls}) do
    {:error,
     configuration(
       "Checkpoint.tool_calls must be a non-negative integer, got: #{inspect(tool_calls)}"
     )}
  end

  defp check_checkpoint_usage(%Checkpoint{usage: usage, last_usage: last_usage}) do
    with :ok <- check_checkpoint_usage_field("Checkpoint.usage", usage) do
      check_checkpoint_usage_field("Checkpoint.last_usage", last_usage)
    end
  end

  defp check_pending_usage(%Pending{usage: usage, last_usage: last_usage}) do
    with :ok <- check_checkpoint_usage_field("Pending.usage", usage) do
      check_checkpoint_usage_field("Pending.last_usage", last_usage)
    end
  end

  defp check_pending_fields(pending) do
    fields = Map.keys(%Pending{}) |> Enum.sort()

    if Enum.sort(Map.keys(pending)) == fields do
      :ok
    else
      {:error, configuration("Pending has an unexpected shape: #{inspect(Map.keys(pending))}")}
    end
  end

  @spec check_checkpoint_usage_field(String.t(), term()) :: :ok | {:error, term()}
  defp check_checkpoint_usage_field(_name, nil), do: :ok
  defp check_checkpoint_usage_field(_name, %LlmCall.Usage{}), do: :ok

  defp check_checkpoint_usage_field(name, value) do
    {:error, configuration("#{name} must be a %LlmCall.Usage{} or nil, got: #{inspect(value)}")}
  end

  defp check_request(%Pending{request: request}) do
    check_request_fields("Pending.request", request)
  end

  defp validate_request(request) do
    case Checkpoint.validate_live(request) do
      :ok -> :ok
      {:error, reason} -> {:error, configuration("request shape is invalid: #{inspect(reason)}")}
    end
  end

  # A struct tag alone is not a request: a decoded or hand-built map can carry
  # `__struct__` without the fields the loop reads. Require the request's exact
  # fields and the two lists the loop uses, so `request.tools` and
  # `request.messages` cannot raise after the event stream started.
  defp check_request_fields(name, request) do
    fields = Map.keys(%LlmCall.Request{}) |> Enum.sort()

    if is_struct(request, LlmCall.Request) and
         Enum.sort(Map.keys(request)) == fields and
         proper_list?(request.messages) and proper_list?(request.tools) do
      check_message_list("#{name}.messages", request.messages)
    else
      {:error, configuration("#{name} is not a %LlmCall.Request{} with messages and tools lists")}
    end
  end

  @spec proper_list?(term()) :: boolean()
  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_other), do: false

  # A library-built run always has an id. A hand-built Pending may leave it nil;
  # `resume/3` generates one for it, and any other malformed value is refused
  # here so events cannot carry a non-string id.
  defp check_run_id(%Pending{run_id: nil}), do: :ok

  defp check_run_id(%Pending{run_id: run_id}) when is_binary(run_id) and run_id != "", do: :ok

  defp check_run_id(%Pending{run_id: run_id}) do
    {:error,
     configuration("Pending.run_id must be a non-empty string or nil, got: #{inspect(run_id)}")}
  end

  defp check_remaining(%Pending{remaining: remaining}), do: check_remaining_list(remaining)

  @spec check_remaining_list(term()) :: :ok | {:error, term()}
  defp check_remaining_list(remaining) when not is_list(remaining) do
    {:error, configuration("Pending.remaining is not a list of %LlmCall.ToolCall{}")}
  end

  defp check_remaining_list([]) do
    {:error, configuration("Pending has no call left to resume")}
  end

  defp check_remaining_list(remaining) do
    case Enum.split_with(remaining, &is_struct(&1, LlmCall.ToolCall)) do
      {_valid, []} ->
        :ok

      {_valid, [invalid | _]} ->
        {:error,
         configuration(
           "Pending.remaining contains a non-%LlmCall.ToolCall{} element: #{inspect(invalid)}"
         )}
    end
  end

  # The paused turn's slots must describe the assistant calls and the calls left
  # to dispatch: a malformed Pending would otherwise crash in the slot merge
  # instead of being refused as a configuration error.
  defp check_results(%Pending{transcript: transcript, results: results, remaining: remaining}) do
    with {:ok, calls} <- assistant_calls(transcript),
         :ok <- check_results_list(results),
         :ok <- check_results_length(results, length(calls)),
         :ok <- check_result_slots(results, calls) do
      check_nil_slots(results, remaining, calls)
    end
  end

  @spec assistant_calls(term()) :: {:ok, [LlmCall.ToolCall.t()]} | {:error, term()}
  defp assistant_calls(transcript) when is_list(transcript) do
    case List.last(transcript) do
      %LlmCall.Message{role: :assistant, content: content} when is_list(content) ->
        {:ok, Enum.filter(content, &is_struct(&1, LlmCall.ToolCall))}

      _other ->
        {:error, configuration("Pending.transcript must end with the paused assistant turn")}
    end
  end

  # `check_pending_transcript/1` refuses a non-list transcript before this runs,
  # so this clause is a guarantee rather than a path: it keeps a reordering of the
  # checks from crashing in `List.last/1` on a caller's record.
  defp assistant_calls(_transcript) do
    {:error, configuration("Pending.transcript is not a list of %LlmCall.Message{}")}
  end

  @spec check_results_list(term()) :: :ok | {:error, term()}
  defp check_results_list(results) when is_list(results), do: :ok

  defp check_results_list(results) do
    {:error,
     configuration("Pending.results is not a list of result slots, got: #{inspect(results)}")}
  end

  defp check_results_length(results, call_count) when length(results) == call_count, do: :ok

  defp check_results_length(results, call_count) do
    {:error,
     configuration(
       "Pending.results has #{length(results)} slot(s) for #{call_count} assistant tool call(s)"
     )}
  end

  defp check_result_slots(results, calls) do
    results
    |> Enum.zip(calls)
    |> Enum.find(fn {slot, call} ->
      cond do
        is_nil(slot) -> false
        not is_struct(slot, LlmCall.ToolResult) -> true
        true -> not same_call?(slot, call)
      end
    end)
    |> case do
      nil ->
        :ok

      {invalid, _call} when not is_struct(invalid, LlmCall.ToolResult) ->
        {:error,
         configuration(
           "Pending.results contains a non-%LlmCall.ToolResult{} slot: #{inspect(invalid)}"
         )}

      {slot, call} ->
        {:error,
         configuration(
           "Pending.results slot does not match the assistant call: result " <>
             "#{inspect({slot.call_id, slot.name})}, call #{inspect({call.id, call.name})}"
         )}
    end
  end

  defp same_call?(%LlmCall.ToolResult{} = result, %LlmCall.ToolCall{} = call) do
    matches?(result.call_id, call.id) and
      matches?(result.name, call.name) and
      (present?(result.call_id, call.id) or present?(result.name, call.name))
  end

  defp matches?(nil, _right), do: true
  defp matches?(_left, nil), do: true
  defp matches?(left, right), do: left == right

  defp present?(nil, _right), do: false
  defp present?(_left, nil), do: false
  defp present?(_left, _right), do: true

  defp check_nil_slots(results, remaining, calls) do
    expected = for {call, nil} <- Enum.zip(calls, results), do: call
    nils = length(expected)

    cond do
      nils != length(remaining) ->
        {:error,
         configuration(
           "Pending.results has #{nils} nil slot(s) for #{length(remaining)} remaining call(s)"
         )}

      expected != remaining ->
        {:error,
         configuration("Pending.remaining does not match the nil result slots in call order")}

      true ->
        :ok
    end
  end

  defp validate_record(record) do
    case Checkpoint.validate(record) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, configuration("record shape is invalid: #{inspect(reason)}")}
    end
  end

  defp check_pending_scalars(%Pending{steps: steps, tool_calls: calls})
       when is_integer(steps) and steps >= 0 and is_integer(calls) and calls >= 0,
       do: :ok

  defp check_pending_scalars(%Pending{}) do
    {:error, configuration("Pending.steps and Pending.tool_calls must be non-negative integers")}
  end

  defp check_input_approval(%Pending{approval: nil}), do: :ok

  defp check_input_approval(%Pending{}) do
    {:error, configuration("an input pause must have approval: nil")}
  end

  # The approval request stores no call id, so the head call's name and parsed
  # arguments are the strongest check the data allows.
  defp check_approval(%Pending{approval: approval})
       when not is_struct(approval, ToolCall.Approval.Request) do
    {:error, configuration("Pending.approval is not a %ToolCall.Approval.Request{}")}
  end

  defp check_approval(%Pending{}), do: :ok

  defp check_approval_input(%Pending{input: nil}), do: :ok

  defp check_approval_input(%Pending{input: input}) do
    {:error, configuration("an approval pause must have input: nil, got: #{inspect(input)}")}
  end

  defp check_approval_head(%Pending{
         approval: %ToolCall.Approval.Request{tool: tool, args: args},
         remaining: [%LlmCall.ToolCall{name: name, arguments: arguments} | _]
       }) do
    if tool == name and args == arguments do
      :ok
    else
      {:error,
       %Error{
         kind: :configuration,
         message:
           "Pending.approval does not describe the paused call: approval is for " <>
             "#{inspect(tool)} with #{inspect(args)}, the head call is " <>
             "#{inspect(name)} with #{inspect(arguments)}"
       }}
    end
  end

  # `check_remaining/1` has already refused an empty or non-`ToolCall` head, so
  # this clause is the same guarantee `assistant_calls/1`'s catch-all is: a
  # reordering of the checks cannot crash on a caller's record.
  defp check_approval_head(%Pending{remaining: remaining}) do
    {:error,
     configuration(
       "the approval pause must have a %LlmCall.ToolCall{} remaining head, got: " <>
         inspect(remaining)
     )}
  end

  # A turn-target pause waits before the request, so it has no call left to
  # dispatch, no result of this turn, and nothing to name: a non-empty tail or
  # result, a model source, or a call/spec would be silently dropped or
  # misreported by the resume.
  defp check_turn_input(%Pending{input: input} = pending) do
    with :ok <- check_input_time(input.inserted_at),
         :ok <- check_turn_remaining(pending),
         :ok <- check_turn_results(pending),
         :ok <- check_turn_source(pending) do
      check_turn_call(pending)
    end
  end

  defp check_turn_remaining(%Pending{remaining: []}), do: :ok

  defp check_turn_remaining(%Pending{remaining: remaining}) do
    {:error,
     configuration(
       "a turn-target input pause must have no remaining calls, got: #{inspect(remaining)}"
     )}
  end

  defp check_turn_results(%Pending{results: []}), do: :ok

  defp check_turn_results(%Pending{results: results}) do
    {:error,
     configuration("a turn-target input pause must have no results, got: #{inspect(results)}")}
  end

  defp check_turn_source(%Pending{input: %Input{source: :policy}}), do: :ok

  defp check_turn_source(%Pending{input: %Input{source: source}}) do
    {:error,
     configuration("a turn-target input pause must have source :policy, got: #{inspect(source)}")}
  end

  defp check_turn_call(%Pending{input: %Input{call: nil, spec: nil}}), do: :ok

  defp check_turn_call(%Pending{input: %Input{call: call, spec: spec}}) do
    {:error,
     configuration(
       "a turn-target input pause must have call: nil and spec: nil, got: " <>
         "call #{inspect(call)} and spec #{inspect(spec)}"
     )}
  end

  # The input pause stores the call it is about, so the head must be that call by
  # its three identity fields; the arguments are parsed, not raw.
  defp check_input(%Pending{input: input}) when not is_struct(input, Input) do
    {:error, configuration("Pending.input is not an %AgentCall.Input{}")}
  end

  defp check_input(%Pending{
         input: %Input{
           source: source,
           target: {:tool, _call},
           call: paused,
           spec: spec,
           prompt: prompt,
           inserted_at: inserted_at
         },
         remaining: [head | _]
       }) do
    with :ok <- check_input_source(source),
         :ok <- check_head(paused, head),
         :ok <- check_input_spec(spec, paused),
         :ok <- check_input_source_consistency(source, spec, prompt) do
      check_input_time(inserted_at)
    end
  end

  defp check_input(%Pending{input: %Input{target: target}}) do
    {:error,
     configuration(
       "Pending.input.target must be {:tool, %LlmCall.ToolCall{}} or :turn, " <>
         "got: #{inspect(target)}"
     )}
  end

  defp check_input_source_consistency(:model, nil, _prompt) do
    {:error, configuration("Pending.input.spec is required for a model input pause")}
  end

  defp check_input_source_consistency(:model, _spec, prompt) when not is_nil(prompt) do
    {:error, configuration("Pending.input.prompt must be nil for a model input pause")}
  end

  defp check_input_source_consistency(:model, _spec, _prompt), do: :ok
  defp check_input_source_consistency(:policy, _spec, _prompt), do: :ok

  defp check_input_spec(nil, _call), do: :ok

  defp check_input_spec(
         %LlmCall.ToolSpec{name: spec_name},
         %LlmCall.ToolCall{name: call_name}
       ) do
    if spec_name == call_name do
      :ok
    else
      {:error,
       configuration(
         "Pending.input.spec must describe the paused call name, got: " <>
           "#{inspect(spec_name)} for #{inspect(call_name)}"
       )}
    end
  end

  defp check_input_spec(spec, _call) do
    {:error,
     configuration(
       "Pending.input.spec must be a %LlmCall.ToolSpec{} or nil, got: #{inspect(spec)}"
     )}
  end

  defp check_input_time(%DateTime{}), do: :ok

  defp check_input_time(inserted_at) do
    {:error,
     configuration(
       "Pending.input.inserted_at must be a %DateTime{}, got: #{inspect(inserted_at)}"
     )}
  end

  defp check_input_source(source) when source in [:model, :policy], do: :ok

  defp check_input_source(source) do
    {:error,
     configuration("Pending.input.source must be :model or :policy, got: #{inspect(source)}")}
  end

  defp check_head(%LlmCall.ToolCall{} = paused, %LlmCall.ToolCall{} = head) do
    if {paused.id, paused.name, paused.arguments} == {head.id, head.name, head.arguments} do
      :ok
    else
      {:error,
       %Error{
         kind: :configuration,
         message:
           "Pending.input.call does not describe the paused call: input.call is " <>
             "#{describe_call(paused)}, the head call is #{describe_call(head)}"
       }}
    end
  end

  defp check_head(paused, _head) do
    {:error,
     configuration("Pending.input.call is not a %LlmCall.ToolCall{}, got: #{inspect(paused)}")}
  end

  defp describe_call(%LlmCall.ToolCall{id: id, name: name, arguments: arguments}) do
    "#{inspect(id)} named #{inspect(name)} with #{inspect(arguments)}"
  end

  defp configuration(message), do: %Error{kind: :configuration, message: message}
end
