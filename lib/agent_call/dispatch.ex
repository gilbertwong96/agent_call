defmodule AgentCall.Dispatch do
  @moduledoc """
  Builds the dispatch map and runs tool calls in the model's order.

  The map comes from the same modules `llm_call` expands into schemas, so it
  cannot drift from what the model was offered. A duplicate name would make the
  transcript unreplayable, so it is refused before the first request.

  Every failure a tool can produce becomes a `%LlmCall.ToolResult{}` the model
  can read: a bad argument payload, a raising tool and a hallucinated name do
  not abort the loop. Only a broken dispatcher — invalid `tool_opts:`, a
  `resolve/4` raise, a renderer that returns a non-binary — is an
  `AgentCall.Error`, because no text the model reads can repair it.

  A call to a tool whose module uses `AgentCall.Input` never runs: it pauses the
  turn with an `%AgentCall.Input{}` for the caller to answer.

  Within a run, `run_serial/6` also consults the `prompt:` policy for every
  other dispatchable call, after `:tool_call_started` and before
  `ToolCall.run/4`; an ask pauses the turn the same way with `source: :policy`.
  The input marker is checked first, so a marked call never reaches the policy.
  The dispatch-only `run_serial/4` and `run_serial/5` carry no run context, so
  they do not consult the policy.
  """

  defmodule Tool do
    @moduledoc """
    One declared tool: the spec the model was offered, the module that runs it,
    and whether that module is a marked `AgentCall.Input` module.

    `module` is `nil` for a bare `%LlmCall.ToolSpec{}`, which declares a tool
    with no runner. `marked?` is true only for a module that exports
    `__agent_call_input__/0`; every tool such a module declares is an input
    tool.
    """

    defstruct [:module, :spec, marked?: false]

    @type t :: %__MODULE__{
            module: module() | nil,
            spec: LlmCall.ToolSpec.t(),
            marked?: boolean()
          }
  end

  alias __MODULE__.Tool
  alias AgentCall.{Error, Event, Input, Options}
  alias LlmCall.{ToolResult, ToolSpec}

  @typedoc """
  The dispatch map: every declared tool name to its `AgentCall.Dispatch.Tool`.
  """
  @type tools :: %{String.t() => Tool.t()}

  @truncation_marker "\n[truncated]"

  @typedoc """
  The run fields a tool-phase `prompt:` sees before the call's own fields.

  `AgentCall.Loop` supplies the step, budget, last response's usage, the current
  request and its messages; `Dispatch` adds `phase`, `module` and `spec` for the
  call being dispatched. The dispatch-only forms pass `nil`: they have no run
  context, so they do not consult a `prompt:` policy.
  """
  @type prompt_context :: %{
          step: pos_integer(),
          max_steps: pos_integer(),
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
  Maps each declared tool name to a `AgentCall.Dispatch.Tool`.

  Accepts the same tool entries as `LlmCall.Request.tools`. A bare
  `%LlmCall.ToolSpec{}` declares a tool with no runner, so its module is `nil`;
  a name absent from the map is a call no declaration provides. A malformed
  entry, a spec with no name, a module that is not a `ToolCall` module, a
  `describe/2` raise and a duplicate name are `:configuration` errors.
  """
  @spec map([LlmCall.Request.tool_entry()]) :: {:ok, tools()} | {:error, Error.t()}
  def map(tools) when is_list(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn entry, {:ok, map} ->
      with {:ok, described} <- describe(entry),
           {:ok, map} <- add(map, described) do
        {:cont, {:ok, map}}
      else
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  def map(tools) do
    {:error, configuration("tools must be a list, got: #{inspect(tools)}")}
  end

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
  Returns the runner module declared for `name`, or `nil`.

  A name no declaration provides and a bare `%LlmCall.ToolSpec{}` both have no
  runner.
  """
  @spec module(tools(), String.t()) :: module() | nil
  def module(tools, name) when is_map(tools) do
    case Map.fetch(tools, name) do
      {:ok, %Tool{module: module}} -> module
      :error -> nil
    end
  end

  @doc """
  Runs `calls` in order through the modules in `tools`.

  A missing runner and a hallucinated name become error results the model can
  read rather than an abort. The first `{:pending, request}` stops the walk and
  returns the results produced so far with the calls still to dispatch, the
  paused one first; a paused call has not run, so it cannot be skipped.

  Every call is announced with `:tool_call_started` before it is dispatched and
  answered with `:tool_result` after rendering. A paused call and a dispatcher
  error produce no `:tool_result`.

  A call to a marked input tool returns `{:input, input, results, remaining}`
  after the `arguments_error` check, so a call whose payload did not decode is
  still the normal `is_error` result and the model can repair it. Every other
  call is offered to the `prompt:` policy after the marker check and before
  `ToolCall.run/4`: `:cont` dispatches it, while `{:ask, payload}` returns the
  same input tuple for a policy-initiated pause. A policy raise, throw, exit or
  malformed return is a `:configuration` error.

  This form carries no run context, so it never consults the policy;
  `AgentCall.Loop` uses `run_serial/6` for a run with `prompt:`.
  """
  @spec run_serial(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer()
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, ToolCall.Approval.Request.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:input, Input.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_serial(calls, tools, %Options{} = config, step) when is_integer(step) do
    run_serial(calls, tools, config, step, nil, nil)
  end

  @doc """
  Runs the calls of a resumed turn.

  `head_approval` overrides `tool_opts[:approval]` for the first call only: it is
  the caller's decision on the call a previous run paused on. The rest of the
  calls keep `tool_opts:` unchanged. This dispatch-only form carries no run
  context, so it does not consult the `prompt:` policy; `AgentCall.Loop` uses
  `run_serial/6` for a run with `prompt:`.
  """
  @spec run_serial(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer(),
          Options.approval() | nil
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, ToolCall.Approval.Request.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:input, Input.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_serial(calls, tools, %Options{} = config, step, head_approval)
      when is_integer(step) do
    run_serial(calls, tools, config, step, nil, head_approval)
  end

  @doc """
  Runs the calls of a turn whose `prompt:` policy may ask before a call.

  `prompt_context` is the run fields the policy sees; `Dispatch` adds the
  call's `phase`, `module` and `spec`. `head_approval` overrides the first
  call's approval decision, as in `run_serial/5`.
  """
  @spec run_serial(
          [LlmCall.ToolCall.t()],
          tools(),
          Options.t(),
          pos_integer(),
          prompt_context() | nil,
          Options.approval() | nil
        ) ::
          {:ok, [ToolResult.t()]}
          | {:pending, ToolCall.Approval.Request.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:input, Input.t(), [ToolResult.t()], [LlmCall.ToolCall.t()]}
          | {:error, Error.t()}
  def run_serial(calls, tools, %Options{} = config, step, prompt_context, head_approval)
      when is_integer(step) do
    collect(calls, tools, config, step, prompt_context, [], tool_opts(config, head_approval))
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

  A renderer that does not return a binary is a `:tool` error: the call ran, but
  there is no text to send back, and inventing one would hide the bug. The same
  is true of a renderer that raises, throws or exits; a caller's renderer bug
  must not kill the run after the tool's side effect.
  """
  @spec render(LlmCall.ToolCall.t(), outcome(), Options.t()) ::
          {:ok, ToolResult.t()} | {:error, Error.t()}
  def render(%LlmCall.ToolCall{arguments_error: error} = call, _outcome, %Options{} = config)
      when not is_nil(error) do
    content = renderable("invalid arguments: " <> inspect(error), config.max_result_bytes)
    {:ok, result(call, content, true)}
  end

  def render(%LlmCall.ToolCall{} = call, {:ok, value}, %Options{} = config) do
    case formatted(config.format_result, call, value) do
      {:ok, content} ->
        {:ok, result(call, renderable(content, config.max_result_bytes), false)}

      {:error, message} ->
        {:error, %Error{kind: :tool, message: message}}
    end
  end

  def render(%LlmCall.ToolCall{} = call, {:error, reason}, %Options{} = config) do
    {:ok, result(call, renderable(inspect(reason), config.max_result_bytes), true)}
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
    case format(config.format_result, value, "the input answer") do
      {:ok, content} ->
        {:ok, renderable(content, config.max_result_bytes)}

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

  defp formatted(format_result, %LlmCall.ToolCall{name: name}, value) do
    format(format_result, value, inspect(name))
  end

  defp format(format_result, value, subject) do
    case format_result.(value) do
      content when is_binary(content) ->
        {:ok, content}

      other ->
        {:error, "format_result/1 must return a binary for #{subject}, got: #{inspect(other)}"}
    end
  rescue
    exception ->
      {:error, "format_result/1 raised for #{subject}: #{Exception.message(exception)}"}
  catch
    kind, value ->
      {:error, "format_result/1 #{kind} for #{subject}: #{inspect(value)}"}
  end

  defp collect([], _tools, _config, _step, _prompt_context, results, _tool_opts),
    do: {:ok, Enum.reverse(results)}

  defp collect([call | rest] = remaining, tools, config, step, prompt_context, results, tool_opts) do
    notify(config, :tool_call_started, step, %{call: call, module: module(tools, call.name)})

    case run_one(call, tools, config, tool_opts, prompt_context) do
      {:ok, result} ->
        notify(config, :tool_result, step, %{call: call, result: result})
        collect(rest, tools, config, step, prompt_context, [result | results], config.tool_opts)

      {:pending, request} ->
        {:pending, request, Enum.reverse(results), remaining}

      {:input, input} ->
        {:input, input, Enum.reverse(results), remaining}

      {:error, %Error{}} = error ->
        error
    end
  end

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
        {:input, input(:model, call, spec, nil)}

      entry ->
        {module, spec} = entry_parts(entry)

        case prompt(call, module, spec, config, prompt_context) do
          :cont -> dispatch(entry, call, tools, config, tool_opts)
          {:ask, payload} -> {:input, input(:policy, call, spec, payload)}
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
    case dispatch_tool(module, call, tool_opts) do
      {:ok, {:pending, _request} = pending} -> pending
      {:ok, outcome} -> render(call, outcome, config)
      {:error, %Error{}} = error -> error
    end
  end

  # Only `ToolCall.run/4` is guarded: invalid `tool_opts:`, a `resolve/4` raise or
  # any other exception escaping it is a broken dispatcher, not a tool result.
  defp dispatch_tool(module, %LlmCall.ToolCall{name: name, arguments: arguments}, tool_opts) do
    {:ok, ToolCall.run(module, name, arguments, tool_opts)}
  rescue
    exception -> {:error, tool_error(name, Exception.message(exception))}
  catch
    kind, value -> {:error, tool_error(name, "#{kind} #{inspect(value)}")}
  end

  defp renderable(content, max_result_bytes) do
    content
    |> blank_to_no_output()
    |> truncate(max_result_bytes)
  end

  defp blank_to_no_output(content) do
    if String.trim(content) == "", do: "(no output)", else: content
  end

  defp truncate(content, max_result_bytes) when byte_size(content) <= max_result_bytes,
    do: content

  defp truncate(content, max_result_bytes) do
    valid_prefix(content, max_result_bytes) <> @truncation_marker
  end

  # Cutting at a byte offset can split a multi-byte code point; back off until
  # the prefix is valid UTF-8, which every codec's JSON encoder requires.
  defp valid_prefix(content, max_result_bytes) do
    prefix = binary_part(content, 0, max_result_bytes)

    if String.valid?(prefix) do
      prefix
    else
      valid_prefix(content, max_result_bytes - 1)
    end
  end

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
       "a tool entry must be a module, {module, opts} or %LlmCall.ToolSpec{}, " <>
         "got: #{inspect(entry)}"
     )}
  end

  defp describe_module(module, opts) do
    {:ok, Enum.map(ToolCall.describe(module, opts), &{&1.name, tool(module, &1, opts)})}
  rescue
    error ->
      {:error, configuration("cannot describe #{inspect(module)}: #{Exception.message(error)}")}
  end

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

  # `:fine_tuned` renders the strict subset, so the public spec reports it as
  # strict; `nil` stays `nil` (the option was not given) and `false` stays false.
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

  defp declarer(%Tool{module: nil}), do: "a bare %LlmCall.ToolSpec{}"
  defp declarer(%Tool{module: module}), do: inspect(module)

  defp tool_error(name, message) do
    %Error{kind: :tool, message: "ToolCall.run/4 failed for #{inspect(name)}: #{message}"}
  end

  defp configuration(message), do: %Error{kind: :configuration, message: message}
end
