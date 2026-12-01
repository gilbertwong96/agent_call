defmodule AgentCall.Dispatch do
  @moduledoc """
  Builds the dispatch map and runs tool calls with call-order result slots.

  The map and the entries a request carries come from one lowering pass over the
  same list, so they cannot drift from what the model was offered. A module or
  `{module, opts}` is forwarded as it is, a `%LlmCall.ToolSpec{}` is carried
  through, and a `%AgentCall.RuntimeTool{}` becomes its spec in the request
  while its runner stays in the map. A duplicate name would make the transcript
  unreplayable, so it is refused before the first request.

  Every failure a tool can produce becomes a `%LlmCall.ToolResult{}` the model
  can read: a bad argument payload, a raising tool, a raising runtime runner and
  a hallucinated name do not abort the loop. Only a broken dispatcher — invalid
  `tool_opts:`, a `resolve/4` raise, a renderer that returns a non-binary — is
  an `AgentCall.Error`, because no text the model reads can repair it.

  A call to a tool whose module uses `AgentCall.Input` never runs: it pauses the
  turn with an `%AgentCall.Input{}` for the caller to answer.

  `run_calls/6` runs the calls of one turn. `max_concurrency: 1` walks them in
  call order and stops at the first pause; a larger value runs waves of at most
  `max_concurrency` calls through `Task.async_stream/3` with `ordered: true` and
  `timeout: :infinity`, and stops after a wave that paused. A wave's started
  tasks are all collected and none is killed. The returned results are
  positional: one slot per call, `nil` for a call that paused or was never
  started. The first pause in call order is returned with the calls whose slots
  are `nil`, and a parallel wave keeps the results it completed after an
  earlier pause.

  Within a run, `run_calls/6` also consults the `prompt:` policy for every
  other dispatchable call, after `:tool_call_started` and before
  `ToolCall.run/4`; an ask pauses the turn the same way with `source: :policy`.
  The input marker is checked first, so a marked call never reaches the policy.
  The dispatch-only `run_calls/4` and `run_calls/5` carry no run context, so
  they do not consult the policy.
  """

  defmodule Tool do
    @moduledoc """
    One declared tool: the spec the model was offered, the module that runs it,
    the function that runs a runtime tool, and whether the module is a marked
    `AgentCall.Input` module.

    A tool runs through `module` or through `runner`, never both: `module` is
    the `ToolCall` module, and `runner` is the 3-arity function a
    `%AgentCall.RuntimeTool{}` carries. A bare `%LlmCall.ToolSpec{}` has
    neither, which is why calling it answers a missing-runner result. A runtime
    tool's `module` is its owner identifier, not a dispatcher. `marked?` is true
    only for a module that exports `__agent_call_input__/0`, so a runtime tool is
    never an input tool.
    """

    defstruct [:module, :spec, :runner, marked?: false]

    @type t :: %__MODULE__{
            module: module() | nil,
            spec: LlmCall.ToolSpec.t(),
            runner: AgentCall.RuntimeTool.run() | nil,
            marked?: boolean()
          }
  end

  alias __MODULE__.Tool
  alias AgentCall.{Error, Event, Input, Options, RuntimeTool, Telemetry}
  alias LlmCall.{ToolResult, ToolSpec}

  @typedoc """
  The dispatch map: every declared tool name to its `AgentCall.Dispatch.Tool`.
  """
  @type tools :: %{String.t() => Tool.t()}

  # The entry options `llm_call` threads into its codecs (design §9.1). Anything
  # else has no meaning on the wire, so `Dispatch.map/1` refuses it.
  @codec_tool_options [:strict]

  @truncation_marker "\n[truncated]"
  @no_output "(no output)"

  @typedoc """
  A pause on one call: an approval request or an input request. The first pause
  in call order becomes the `%AgentCall.Pending{}` payload.
  """
  @type pause :: ToolCall.Approval.Request.t() | Input.t()

  @typedoc """
  The run fields a tool-phase `prompt:` sees before the call's own fields.

  `AgentCall.Loop` supplies the step, budget, last response's usage, the current
  request and its messages; `Dispatch` adds `phase`, `module` and `spec` for the
  call being dispatched. The dispatch-only forms pass `nil`: they have no run
  context, so they do not consult a `prompt:` policy.
  """
  @type prompt_context :: %{
          step: pos_integer(),
          max_steps: pos_integer() | :infinity,
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t(),
          messages: [LlmCall.Message.t()]
        }

  @typedoc """
  What `render/3` renders.

  `{:ok, value}` and `{:error, reason}` are what `ToolCall.run/4` answered;
  `:not_invoked` is the `arguments_error` path, where there is no outcome
  because the tool never ran.
  """
  @type outcome :: {:ok, term()} | {:error, term()} | :not_invoked

  @doc """
  Maps each declared tool name to a `AgentCall.Dispatch.Tool`, and lowers the
  entries a request can carry.

  Accepts the same tool entries as `LlmCall.Request.tools`, plus
  `%AgentCall.RuntimeTool{}`. A bare `%LlmCall.ToolSpec{}` declares a tool with
  no runner, so its module is `nil`; a name absent from the map is a call no
  declaration provides. A malformed entry, an improper list, a spec with no
  name, a module that is not a `ToolCall` module, a runtime tool whose runner is
  not a 3-arity function, a `describe/2` raise and a duplicate name are
  `:configuration` errors. Nothing here crashes: `map/1` either returns a
  dispatch map with the lowered entries or names what is wrong with the list it
  was given.

  The returned entries are the list the request must carry, in declaration
  order: every entry unchanged except a `%AgentCall.RuntimeTool{}`, which becomes
  its `%LlmCall.ToolSpec{}`. Lowering is what keeps `request.tools` sendable —
  `llm_call` validates and expands it — and what keeps a `Pending` or a
  `Checkpoint` serializable, since the runner stays in the dispatch map and never
  reaches a stored request.

  `{module, opts}` opts are the codec options `llm_call` threads, exactly
  `strict:` with a boolean or `nil` value. Another key, or another value (for
  instance `tool_call`'s own `strict: :fine_tuned` render mode), is a
  `:configuration` error: the entry is forwarded to the codec verbatim, so
  accepting it here would make the failure an `:llm` error attributed to the
  provider instead.

  That is where this stops. A `%LlmCall.ToolSpec{}`'s field types are checked,
  but its values are the dialect's: `kind: :builtin` is legal on Anthropic and
  Gemini and refused by OpenAI Chat, so a spec only some dialects accept is
  reported by the chosen codec as an `:llm` error, not here.
  """
  @spec map([LlmCall.Request.tool_entry() | RuntimeTool.t()]) ::
          {:ok, tools(), [LlmCall.Request.tool_entry()]} | {:error, Error.t()}
  def map(tools) when is_list(tools) do
    # `is_list/1` accepts an improper list, and the reduce would then walk into
    # a `FunctionClauseError` inside `Enumerable`. Every other malformed `tools`
    # is a `:configuration` error, and this one is reachable before the first
    # request, so it reports the same kind instead of crashing.
    if proper_list?(tools) do
      collect(tools)
    else
      {:error, configuration("tools must be a proper list, got: #{inspect(tools)}")}
    end
  end

  def map(tools) do
    {:error, configuration("tools must be a list, got: #{inspect(tools)}")}
  end

  defp collect(tools) do
    entries = Enum.map(tools, &lower/1)

    Enum.reduce_while(tools, {:ok, %{}, entries}, fn entry, {:ok, map, entries} ->
      with {:ok, described} <- describe(entry),
           {:ok, map} <- add(map, described) do
        {:cont, {:ok, map, entries}}
      else
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  # Only the runtime entry form needs lowering: a module or `{module, opts}` is
  # forwarded verbatim so `llm_call` keeps expanding it per dialect, `strict:`
  # included, and a bare spec is already what the request carries.
  defp lower(%RuntimeTool{spec: spec}), do: spec
  defp lower(entry), do: entry

  defp proper_list?([]), do: true
  defp proper_list?([_entry | rest]), do: proper_list?(rest)
  defp proper_list?(_improper), do: false

  @doc """
  Returns the sorted names of the marked input tools in `tools`.

  These are the tools whose module uses `AgentCall.Input`, reported in
  `:run_started` as `input_tools:`.
  """
  @spec input_tools(tools()) :: [String.t()]
  def input_tools(tools) when is_map(tools) do
    Enum.sort(for {name, %Tool{marked?: true}} <- tools, do: name)
  end

  @doc """
  Carries a runtime tool's runner over to a rebuilt map.

  A `context:` policy replaces the entries the model may see, and an entry that
  is a `%LlmCall.ToolSpec{}` carries no runner: the policy cannot supply one,
  because the runner is not part of what it was given. `rebind/2` copies the
  runner, and with it the owner `module`, from `previous` for every name in both
  maps whose narrowed entry dispatches by nothing, so narrowing a tool set does
  not turn a runtime tool into a bare spec.

  Only a runner travels, and only into an empty slot. A name whose previous entry
  was a module tool stays runner-less when the policy narrowed to its spec,
  because a spec does not declare a module and resurrecting one would make a tool
  the policy did not name dispatchable; and a narrowed entry that does declare a
  module keeps it, so the two forms can never swap which code runs a tool.
  """
  @spec rebind(tools(), tools()) :: tools()
  def rebind(narrowed, previous) when is_map(narrowed) and is_map(previous) do
    Map.new(narrowed, fn {name, %Tool{} = tool} ->
      {name, carry(tool, Map.get(previous, name))}
    end)
  end

  # A name the entry already dispatches by module keeps that module: a runtime
  # runner may only fill a slot that has none, so the two forms can never swap
  # which code runs a tool.
  defp carry(%Tool{module: nil} = tool, %Tool{runner: runner, module: module})
       when is_function(runner),
       do: %{tool | runner: runner, module: module}

  defp carry(%Tool{} = tool, _previous), do: tool

  @doc """
  Returns the runner module declared for `name`, or `nil`.

  A name no declaration provides and a bare `%LlmCall.ToolSpec{}` answer `nil`.
  A `%AgentCall.RuntimeTool{}` answers the owner identifier it was built with,
  which is what `:tool_call_started` and the `[:agent_call, :tool]` telemetry
  metadata report; the library never dispatches on it, and a runtime tool with
  no owner answers `nil` like a bare spec.
  """
  @spec module(tools(), String.t()) :: module() | nil
  def module(tools, name) when is_map(tools) do
    case Map.fetch(tools, name) do
      {:ok, %Tool{module: module}} -> module
      :error -> nil
    end
  end

  @doc """
  Runs `calls` through the modules in `tools` with call-order result slots.

  A missing runner and a hallucinated name become error results the model can
  read rather than an abort. A call that pauses has `nil` in its slot; with
  `max_concurrency: 1` the walk stops there and `remaining` starts with that
  call, while a larger value runs a wave of up to `max_concurrency` calls and
  keeps the results completed after a pause in their slots. Calls after that
  paused wave were not started and also have `nil` slots. The first pause in
  call order is returned.

  Every call is announced with `:tool_call_started` before it is dispatched and
  answered with `:tool_result` after rendering. A paused call and a dispatcher
  error produce no `:tool_result`.

  A call to a marked input tool returns `{:pending, %AgentCall.Input{}, ...}`
  after the `arguments_error` check, so a call whose payload did not decode is
  still the normal `is_error` result and the model can repair it. Every other
  call is offered to the `prompt:` policy after the marker check and before
  `ToolCall.run/4`: `:cont` dispatches it, while `{:ask, payload}` returns the
  same input pause for a policy-initiated request. A policy raise, throw, exit
  or malformed return is a `:configuration` error.

  This form carries no run context, so it never consults the policy;
  `AgentCall.Loop` uses `run_calls/6` for a run with `prompt:`.
  """
  @spec run_calls(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer()
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, pause(), [ToolResult.t() | nil], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_calls(calls, tools, %Options{} = config, step) when is_integer(step) do
    run_calls(calls, tools, config, step, nil, nil)
  end

  @doc """
  Runs the calls of a resumed turn.

  `head_approval` overrides `tool_opts[:approval]` for the first call only: it is
  the caller's decision on the call a previous run paused on. The rest of the
  calls keep `tool_opts:` unchanged. This dispatch-only form carries no run
  context, so it does not consult the `prompt:` policy; `AgentCall.Loop` uses
  `run_calls/6` for a run with `prompt:`.
  """
  @spec run_calls(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer(),
          Options.approval() | nil
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, pause(), [ToolResult.t() | nil], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_calls(calls, tools, %Options{} = config, step, head_approval)
      when is_integer(step) do
    run_calls(calls, tools, config, step, nil, head_approval)
  end

  @doc """
  Runs the calls of a turn whose `prompt:` policy may ask before a call.

  `prompt_context` is the run fields the policy sees; `Dispatch` adds the
  call's `phase`, `module` and `spec`. `head_approval` overrides the first
  call's approval decision, as in `run_calls/5`. `max_concurrency: 1` uses the
  serial walk; a larger value uses the ordered parallel batch.
  """
  @spec run_calls(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer(),
          prompt_context() | nil,
          Options.approval() | nil
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, pause(), [ToolResult.t() | nil], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_calls(calls, tools, %Options{} = config, step, prompt_context, head_approval)
      when is_integer(step) do
    if config.max_concurrency > 1 do
      collect_parallel(calls, tools, config, step, prompt_context, head_approval)
    else
      collect(calls, tools, config, step, prompt_context, [], tool_opts(config, head_approval))
    end
  end

  # The head of a resumed turn runs under the decision it was paused for; every
  # later call in the same turn keeps the run's own `tool_opts:`.
  defp tool_opts(config, nil), do: config.tool_opts
  defp tool_opts(config, approval), do: Keyword.put(config.tool_opts, :approval, approval)

  @doc """
  Renders one call and its outcome as the `%LlmCall.ToolResult{}` the model sees.

  `arguments_error` short-circuits: there is no outcome, because a call whose
  payload did not decode is not invoked. Rendered content is never empty —
  whitespace-only output becomes `"(no output)"`, which some protocols require —
  and never longer than `max_result_bytes:` without a marker saying it was cut.

  A renderer that does not return a binary, or returns bytes that are not valid
  UTF-8, is a `:tool` error: the call ran, but
  there is no text the model can read, and repairing it would silently change
  what the caller asked the model to see. The same is true of a renderer that
  raises, throws or exits; a caller's renderer bug must not kill the run after
  the tool's side effect. The UTF-8 check covers the text that is sent, so a
  value under `max_result_bytes:` is walked once, and a longer one only as far
  as the cap.
  """
  @spec render(LlmCall.ToolCall.t(), outcome(), Options.t()) ::
          {:ok, ToolResult.t()} | {:error, Error.t()}
  def render(%LlmCall.ToolCall{arguments_error: error} = call, _outcome, %Options{} = config)
      when not is_nil(error) do
    content = renderable("invalid arguments: " <> inspect(error), config.max_result_bytes)
    {:ok, result(call, content, true)}
  end

  def render(%LlmCall.ToolCall{} = call, {:ok, value}, %Options{} = config) do
    case formatted(config.format_result, call, value, config.max_result_bytes) do
      {:ok, content} ->
        with_renderable(call, content, false, config)

      {:invalid_utf8} ->
        {:error, invalid_utf8_error(inspect(call.name))}

      {:error, message} ->
        {:error, %Error{kind: :tool, message: message}}
    end
  end

  def render(%LlmCall.ToolCall{} = call, {:error, reason}, %Options{} = config) do
    with_renderable(call, inspect(reason), true, config)
  end

  @doc """
  Renders a caller-supplied value as the model-visible text of a turn answer.

  The value is formatted with `format_result:`, then blank content becomes
  `"(no output)"` and oversized content is truncated and marked, exactly like a
  tool result. There is no call to name, so a renderer that returns a
  non-binary, raises, throws or exits is a `:tool` error naming the input
  answer.
  """
  @spec render_value(term(), Options.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def render_value(value, %Options{} = config) do
    case format(config.format_result, value, "the input answer", config.max_result_bytes) do
      {:ok, content} ->
        case renderable(content, config.max_result_bytes) do
          :invalid_utf8 -> {:error, invalid_utf8_error("the input answer")}
          content -> {:ok, content}
        end

      {:invalid_utf8} ->
        {:error, invalid_utf8_error("the input answer")}

      {:error, message} ->
        {:error, %Error{kind: :tool, message: message}}
    end
  end

  @doc """
  Renders the caller's cancellation of an input pause as the model-visible result.

  A cancellation carries no tool return value to format: the content is
  `inspect({:input_cancelled, reason})`, capped like any other result, and the
  result is an error so the model reads the refusal. The call never ran.
  """
  @spec render_cancel(LlmCall.ToolCall.t(), term(), Options.t()) :: ToolResult.t()
  def render_cancel(%LlmCall.ToolCall{} = call, reason, %Options{} = config) do
    content = renderable(inspect({:input_cancelled, reason}), config.max_result_bytes)
    result(call, content, true)
  end

  defp formatted(format_result, %LlmCall.ToolCall{name: name}, value, max_result_bytes) do
    format(format_result, value, inspect(name), max_result_bytes)
  end

  # `format_result/2` is given one byte more than the cap so a renderer that
  # stops at its budget still reports whether the value fit: the extra byte is
  # what `truncate/2` sees before it cuts and marks. A 1-arity renderer keeps
  # rendering the whole value, and the result is truncated afterwards as before.
  defp format(format_result, value, subject, max_result_bytes) do
    name = "format_result/#{format_arity(format_result)}"

    result = call_format(format_result, value, max_result_bytes + 1)

    # Only the library's own bounded renderer may signal invalid text. A
    # caller's renderer returning the same atom is returning a non-binary, which
    # is a different bug with a different fix, so the two are told apart by who
    # the renderer is rather than by the value alone.
    case result do
      content when is_binary(content) ->
        {:ok, content}

      :invalid_utf8 ->
        if library_renderer?(format_result) do
          {:invalid_utf8}
        else
          {:error, "#{name} must return a binary for #{subject}, got: :invalid_utf8"}
        end

      other ->
        {:error, "#{name} must return a binary for #{subject}, got: #{inspect(other)}"}
    end
  rescue
    exception ->
      {:error,
       "format_result/#{format_arity(format_result)} raised for #{subject}: " <>
         Exception.message(exception)}
  catch
    kind, value ->
      {:error,
       "format_result/#{format_arity(format_result)} #{kind} for #{subject}: #{inspect(value)}"}
  end

  # A capture compares by identity, so this recognises the function this library
  # installed rather than any renderer that happens to behave the same.
  defp library_renderer?(renderer), do: renderer == (&AgentCall.default_format/2)

  defp format_arity(format_result) when is_function(format_result, 2), do: 2
  defp format_arity(_format_result), do: 1

  defp call_format(format_result, value, max_result_bytes) do
    if format_arity(format_result) == 2 do
      format_result.(value, max_result_bytes)
    else
      format_result.(value)
    end
  end

  defp collect([], _tools, _config, _step, _prompt_context, results, _tool_opts),
    do: {:ok, Enum.reverse(results)}

  defp collect([call | rest] = remaining, tools, config, step, prompt_context, results, tool_opts) do
    module = module(tools, call.name)
    notify(config, :tool_call_started, step, %{call: call, module: module})

    case Telemetry.tool(config, step, call, module, fn ->
           run_one(call, tools, config, tool_opts, prompt_context)
         end) do
      {:ok, result} ->
        notify(config, :tool_result, step, %{call: call, result: result})
        collect(rest, tools, config, step, prompt_context, [result | results], config.tool_opts)

      {:pending, pause} ->
        results = Enum.reverse(results) ++ List.duplicate(nil, length(remaining))
        {:pending, pause, results, remaining}

      {:error, %Error{}} = error ->
        error
    end
  end

  # A wave is at most `max_concurrency` calls, run through
  # `Task.async_stream/3` with `ordered: true` and `timeout: :infinity`. Every
  # call in the wave is announced before the tasks start and every outcome is
  # collected, so a pause never kills a running task. The waves stop at the
  # first pause: the calls in later waves were never started and stay in
  # `remaining` with `nil` slots. A dispatcher error aborts the run after the
  # wave, so no result is fabricated for it.
  defp collect_parallel(calls, tools, config, step, prompt_context, head_approval) do
    collect_waves(calls, tools, config, step, prompt_context, head_approval, 0, [])
  end

  defp collect_waves([], _tools, _config, _step, _prompt_context, _head_approval, _offset, slots),
    do: {:ok, Enum.reverse(slots)}

  defp collect_waves(calls, tools, config, step, prompt_context, head_approval, offset, slots) do
    {wave, rest} = Enum.split(calls, config.max_concurrency)
    announce_calls(wave, tools, config, step)
    outcomes = run_parallel(wave, tools, config, step, prompt_context, head_approval, offset)
    {reversed, pause, error} = collect_outcomes(wave, outcomes, config, step)
    wave_slots = Enum.reverse(reversed)

    cond do
      error ->
        {:error, error}

      pause ->
        slots = Enum.reverse(slots) ++ wave_slots ++ List.duplicate(nil, length(rest))
        remaining = remaining_calls(wave, wave_slots) ++ rest
        {:pending, pause, slots, remaining}

      true ->
        slots = Enum.reverse(wave_slots) ++ slots

        collect_waves(
          rest,
          tools,
          config,
          step,
          prompt_context,
          head_approval,
          offset + length(wave),
          slots
        )
    end
  end

  defp announce_calls(calls, tools, config, step) do
    Enum.each(calls, fn call ->
      notify(config, :tool_call_started, step, %{call: call, module: module(tools, call.name)})
    end)
  end

  defp run_parallel(calls, tools, config, step, prompt_context, head_approval, offset) do
    calls
    |> Enum.with_index(offset)
    |> Task.async_stream(
      fn {call, index} ->
        Telemetry.tool(config, step, call, module(tools, call.name), fn ->
          run_one(
            call,
            tools,
            config,
            call_tool_opts(config, head_approval, index),
            prompt_context
          )
        end)
      end,
      ordered: true,
      max_concurrency: config.max_concurrency,
      timeout: :infinity
    )
  end

  defp collect_outcomes(calls, outcomes, config, step) do
    Stream.zip(calls, outcomes)
    |> Enum.reduce({[], nil, nil}, fn pair, acc -> collect_outcome(pair, acc, config, step) end)
  end

  defp collect_outcome({call, {:ok, {:ok, result}}}, {slots, pause, error}, config, step) do
    notify(config, :tool_result, step, %{call: call, result: result})
    {[result | slots], pause, error}
  end

  defp collect_outcome({_call, {:ok, {:pending, paused}}}, {slots, pause, error}, _config, _step) do
    {[nil | slots], pause || paused, error}
  end

  defp collect_outcome(
         {_call, {:ok, {:error, %Error{} = failure}}},
         {slots, pause, error},
         _config,
         _step
       ) do
    {[nil | slots], pause, error || failure}
  end

  defp collect_outcome({call, {:exit, reason}}, {slots, pause, error}, _config, _step) do
    failure = tool_error(call.name, "tool task exited: #{inspect(reason)}")
    {[nil | slots], pause, error || failure}
  end

  defp remaining_calls(calls, slots) do
    for {call, nil} <- Enum.zip(calls, slots), do: call
  end

  defp call_tool_opts(config, head_approval, 0), do: tool_opts(config, head_approval)
  defp call_tool_opts(config, _head_approval, _index), do: config.tool_opts

  defp notify(config, type, step, data) do
    Event.notify(config.on_event, %Event{
      type: type,
      step: step,
      run_id: config.run_id,
      data: data
    })
  end

  defp run_one(
         %LlmCall.ToolCall{arguments_error: error} = call,
         _tools,
         config,
         _tool_opts,
         _prompt_context
       )
       when not is_nil(error) do
    render(call, :not_invoked, config)
  end

  defp run_one(%LlmCall.ToolCall{name: name} = call, tools, config, tool_opts, prompt_context) do
    case Map.fetch(tools, name) do
      # The marker is the contract: a marked call never reaches the policy.
      {:ok, %Tool{marked?: true, spec: spec}} ->
        {:pending, input(:model, call, spec, nil)}

      entry ->
        {module, spec} = entry_parts(entry)

        case prompt(call, module, spec, config, prompt_context) do
          :cont -> dispatch(entry, call, tools, config, tool_opts)
          {:ask, payload} -> {:pending, input(:policy, call, spec, payload)}
          {:error, %Error{}} = error -> error
        end
    end
  end

  defp entry_parts({:ok, %Tool{module: module, spec: spec}}), do: {module, spec}
  defp entry_parts(:error), do: {nil, nil}

  defp prompt(_call, _module, _spec, _config, nil), do: :cont

  defp prompt(call, module, spec, config, prompt_context) do
    Input.decide(
      config.prompt,
      Map.merge(prompt_context, %{phase: {:tool, call}, module: module, spec: spec})
    )
  end

  defp dispatch({:ok, %Tool{runner: run}}, call, _tools, config, tool_opts)
       when is_function(run) do
    invoke_runner(run, call, config, tool_opts)
  end

  defp dispatch({:ok, %Tool{module: nil}}, call, _tools, config, _tool_opts) do
    {:ok, result(call, renderable(missing_runner(call.name), config.max_result_bytes), true)}
  end

  defp dispatch({:ok, %Tool{module: module}}, call, _tools, config, tool_opts) do
    invoke(module, call, config, tool_opts)
  end

  defp dispatch(:error, call, tools, config, _tool_opts) do
    {:ok, result(call, renderable(unknown_tool(call.name, tools), config.max_result_bytes), true)}
  end

  # The function is never invoked: the marker makes the pause the whole answer,
  # and the spec lets a UI render the question without describing it again.
  defp input(source, call, spec, prompt) do
    %Input{
      source: source,
      target: {:tool, call},
      call: call,
      spec: spec,
      prompt: prompt,
      inserted_at: DateTime.utc_now()
    }
  end

  defp invoke(module, call, config, tool_opts) do
    settle(dispatch_tool(module, call, tool_opts), call, config)
  end

  defp invoke_runner(run, call, config, tool_opts) do
    settle(call_runner(run, call, tool_opts), call, config)
  end

  # Whichever kind of runner produced the answer, it means the same thing: a
  # pause is passed up untouched, a value is rendered for the model, and a
  # broken dispatcher is the caller's to see.
  defp settle({:ok, {:pending, _request} = pending}, _call, _config), do: pending
  defp settle({:ok, outcome}, call, config), do: render(call, outcome, config)
  defp settle({:error, %Error{}} = error, _call, _config), do: error

  # Only `ToolCall.run/4` is guarded: invalid `tool_opts:`, a `resolve/4` raise or
  # any other exception escaping it is a broken dispatcher, not a tool result.
  defp dispatch_tool(module, %LlmCall.ToolCall{name: name, arguments: arguments}, tool_opts) do
    {:ok, ToolCall.run(module, name, arguments, tool_opts)}
  rescue
    exception -> {:error, tool_error(name, Exception.message(exception))}
  catch
    kind, value -> {:error, tool_error(name, "#{kind} #{inspect(value)}")}
  end

  # A caller-supplied function is not a broken dispatcher: a raise or throw is
  # the tool failing, so it becomes an `is_error` result the model can read,
  # the same shape `tool_call` gives a raising tool function.
  #
  # A pause is the exception. Only an `%ToolCall.Approval.Request{}` describes a
  # pause this library can persist and resume; anything else is a broken
  # dispatcher, and passing it on would raise inside the loop.
  defp call_runner(run, %LlmCall.ToolCall{name: name, arguments: arguments}, tool_opts) do
    case run.(name, arguments, tool_opts) do
      {:pending, %ToolCall.Approval.Request{}} = pending -> {:ok, pending}
      {:pending, other} -> {:error, malformed_pause(name, other)}
      outcome -> {:ok, outcome}
    end
  rescue
    exception -> {:ok, {:error, {:exception, Exception.message(exception)}}}
  catch
    kind, value -> {:ok, {:error, {kind, value}}}
  end

  defp malformed_pause(name, value) do
    %Error{
      kind: :tool,
      message:
        "the runtime tool declared for #{inspect(name)} answered " <>
          "{:pending, #{inspect(value)}}; a pause must be a %ToolCall.Approval.Request{}"
    }
  end

  defp with_renderable(%LlmCall.ToolCall{name: name} = call, content, is_error, config) do
    case renderable(content, config.max_result_bytes) do
      :invalid_utf8 -> {:error, invalid_utf8_error(inspect(name))}
      content -> {:ok, result(call, content, is_error)}
    end
  end

  # The subject is the same one the other renderer errors name, so a message
  # points at the call or the answer that produced it rather than at a generic
  # "a tool".
  defp invalid_utf8_error(subject) do
    %Error{
      kind: :tool,
      message:
        "text rendered for #{subject} is not valid UTF-8; a codec cannot encode " <>
          "it and the model cannot read it"
    }
  end

  defp renderable(content, max_result_bytes) do
    case blank_to_no_output(content) do
      # The placeholder stands in for output that does not exist, so there is
      # nothing past it to cut. Truncating it would attach a marker to a
      # substitution and, below its own length, claim the model is reading a
      # cut-down result. It is emitted whole.
      @no_output -> @no_output
      text -> text |> truncate(max_result_bytes) |> validate_sent_text()
    end
  end

  # A bounded formatter that cannot produce valid text from the bytes it was
  # given says so with `:invalid_utf8`, the same sentinel the post-truncation
  # check uses.

  # Everything a caller's renderer returned reaches the model as text, so the
  # text that is actually sent has to be valid UTF-8: every codec's JSON encoder
  # refuses an invalid byte, which would surface as an `:llm` error on the next
  # request instead of the `:tool` error it is. Repairing it would silently
  # change what the caller asked the model to read, so it is a `:tool` error.
  #
  # The check runs after truncation, so its cost follows the result that is sent
  # and not the renderer's return value: a value under the cap is walked once,
  # and a longer one only as far as the cap.
  defp validate_sent_text(content) do
    if String.valid?(content), do: content, else: :invalid_utf8
  end

  defp blank_to_no_output(content) do
    if String.trim(content) == "", do: @no_output, else: content
  end

  defp truncate(content, max_result_bytes) when byte_size(content) <= max_result_bytes,
    do: content

  defp truncate(content, max_result_bytes) do
    valid_prefix(content, max_result_bytes) <> @truncation_marker
  end

  # Cutting at a byte offset can split a multi-byte code point; back off until
  # the prefix is valid UTF-8. Only the bytes at the cut decide that — the text
  # before them is validated once, after this returns — and a sequence is at
  # most four bytes, so at most three bytes are dropped. Validating the whole
  # prefix here instead is O(cap) per attempt, which is measurable once
  # `max_result_bytes:` is in the megabytes.
  defp valid_prefix(content, max_result_bytes) do
    binary_part(content, 0, whole_code_points(content, max_result_bytes))
  end

  defp whole_code_points(_content, length) when length <= 0, do: 0

  # The prefix ends on a whole code point when the byte after it starts one. A
  # sequence is at most four bytes, so at most three are dropped.
  defp whole_code_points(content, length) do
    if continue_byte?(:binary.at(content, length)) do
      whole_code_points(content, length - 1)
    else
      length
    end
  end

  defp continue_byte?(byte), do: Bitwise.band(byte, 0xC0) == 0x80

  defp missing_runner(name) do
    "#{inspect(name)} is declared as a %LlmCall.ToolSpec{} with no runner module; " <>
      "it cannot be called"
  end

  defp unknown_tool(name, tools) do
    "no tool named #{inspect(name)} is declared; available tools: " <>
      inspect(tools |> Map.keys() |> Enum.sort())
  end

  defp result(call, content, is_error) do
    %ToolResult{call_id: call.id, name: call.name, content: content, is_error: is_error}
  end

  defp describe(%RuntimeTool{} = tool) do
    with {:ok, spec} <- runtime_spec(tool),
         :ok <- runtime_runner(tool),
         :ok <- runtime_owner(tool) do
      {:ok, [{spec.name, %Tool{spec: spec, runner: tool.run, module: tool.module}}]}
    end
  end

  defp describe(%ToolSpec{name: name} = spec) when is_binary(name) do
    {:ok, [{name, %Tool{spec: spec}}]}
  end

  defp describe(%ToolSpec{} = spec) do
    {:error, configuration("a %LlmCall.ToolSpec{} must have a name, got: #{inspect(spec)}")}
  end

  defp describe({module, opts}) when is_atom(module) and is_list(opts),
    do: describe_module(module, opts)

  defp describe(module) when is_atom(module), do: describe_module(module, [])

  defp describe(entry) do
    {:error,
     configuration(
       "a tool entry must be a module, {module, opts}, %LlmCall.ToolSpec{} or " <>
         "%AgentCall.RuntimeTool{}, got: #{inspect(entry)}"
     )}
  end

  defp runtime_spec(%RuntimeTool{spec: %ToolSpec{name: name} = spec}) when is_binary(name),
    do: {:ok, spec}

  defp runtime_spec(%RuntimeTool{spec: spec}) do
    {:error,
     configuration(
       "a %AgentCall.RuntimeTool{} must carry a named %LlmCall.ToolSpec{}, " <>
         "got: #{inspect(spec)}"
     )}
  end

  defp runtime_runner(%RuntimeTool{run: run}) when is_function(run, 3), do: :ok

  defp runtime_runner(%RuntimeTool{run: run}) do
    {:error,
     configuration("a %AgentCall.RuntimeTool{} needs a 3-arity runner, got: #{inspect(run)}")}
  end

  defp runtime_owner(%RuntimeTool{module: nil}), do: :ok
  defp runtime_owner(%RuntimeTool{module: module}) when is_atom(module), do: :ok

  defp runtime_owner(%RuntimeTool{module: module}) do
    {:error,
     configuration(
       "a %AgentCall.RuntimeTool{} module must be an atom or nil, " <>
         "got: #{inspect(module)}"
     )}
  end

  defp describe_module(module, opts) do
    with :ok <- validate_entry_opts(module, opts) do
      {:ok, Enum.map(ToolCall.describe(module, opts), &{&1.name, tool(module, &1, opts)})}
    end
  rescue
    error ->
      {:error, configuration("cannot describe #{inspect(module)}: #{Exception.message(error)}")}
  end

  # design.md §9.1: `{module, opts}` reuses the codec options `llm_call` already
  # threads, which today is `strict:` as a boolean — not `tool_call` run options
  # and not `tool_call`'s own `strict: :fine_tuned` render mode. Anything else
  # has to be refused here: the entry is forwarded to the codec verbatim, so it
  # would otherwise surface as an `:llm` error attributed to the provider, after
  # `:run_started`, instead of a `:configuration` error naming the entry.
  defp validate_entry_opts(module, opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error,
         configuration("#{inspect(module)} options must be a keyword list, got: #{inspect(opts)}")}

      (unknown = Keyword.keys(opts) -- @codec_tool_options) != [] ->
        {:error,
         configuration(
           "#{inspect(module)} has an unknown tool option #{inspect(hd(unknown))}; " <>
             "accepted: #{inspect(@codec_tool_options)}"
         )}

      not valid_strict?(Keyword.get(opts, :strict)) ->
        {:error,
         configuration(
           "#{inspect(module)} strict: must be a boolean or nil, got: " <>
             inspect(Keyword.get(opts, :strict))
         )}

      true ->
        :ok
    end
  end

  defp valid_strict?(value), do: is_nil(value) or is_boolean(value)

  # The marker is a presence check, not a call: `__agent_call_input__/0` is never
  # invoked. A module that does not export it is a normal tool module.
  defp tool(module, %{name: name, description: description, parameters: parameters}, opts) do
    %Tool{
      module: module,
      spec: %ToolSpec{
        name: name,
        description: description,
        parameters: parameters,
        strict: strict(Keyword.get(opts, :strict))
      },
      marked?: function_exported?(module, :__agent_call_input__, 0)
    }
  end

  # The spec's `strict` mirrors the entry's, which `validate_entry_opts/2` has
  # already narrowed to `nil` or a boolean.
  defp strict(nil), do: nil
  defp strict(value), do: value != false

  defp add(map, described) do
    Enum.reduce_while(described, {:ok, map}, fn {name, module}, {:ok, map} ->
      case Map.fetch(map, name) do
        :error ->
          {:cont, {:ok, Map.put(map, name, module)}}

        {:ok, existing} ->
          {:halt,
           {:error,
            configuration(
              "duplicate tool name #{inspect(name)} declared by " <>
                "#{declarer(existing)} and #{declarer(module)}"
            )}}
      end
    end)
  end

  defp declarer(%Tool{runner: runner}) when is_function(runner), do: "a %AgentCall.RuntimeTool{}"
  defp declarer(%Tool{module: nil}), do: "a bare %LlmCall.ToolSpec{}"
  defp declarer(%Tool{module: module}), do: inspect(module)

  defp tool_error(name, message) do
    %Error{kind: :tool, message: "ToolCall.run/4 failed for #{inspect(name)}: #{message}"}
  end

  defp configuration(message), do: %Error{kind: :configuration, message: message}
end
