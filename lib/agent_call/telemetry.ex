defmodule AgentCall.Telemetry do
  @moduledoc """
  The process-global `:telemetry` spans of design §23.3.

  A run and a resumed run emit `[:agent_call, :run, :start | :stop | :exception]`;
  each model turn emits `[:agent_call, :turn, ...]`, each tool call
  `[:agent_call, :tool, ...]`, and each streamed turn
  `[:agent_call, :stream, ...]`.

  Metadata is correlation and shape only: `run_id`, the step, the reading mode
  and the other run options, and for a tool its `tool` name and runner `module`.
  It never carries messages, tool arguments or results, client headers or
  credentials. A tool's stop metadata adds its dispatch `outcome`: `:ok` for a
  non-error result, `:error` for a result the model sees as an error or a
  dispatcher failure, and `:pending` for an input or approval pause.

  A tool-target input answer does not call the tool again, so its only tool span
  is the `:pending` span from the pause. A tool task that exits abnormally can
  leave a started span without a stop, because the process that would emit it is
  gone; the run reports the exit as a `:tool` error. `:telemetry` invokes
  handlers in the process that emits the span and catches their failures, so an
  observer cannot change a run's outcome. Attaching a handler is optional;
  `on_event:` remains the per-run UI surface.
  """

  alias AgentCall.Options
  alias LlmCall.{ToolCall, ToolResult}

  @typedoc """
  What one call's `run_one` answered, as reported by its stop event.

  `:ok` is a non-error `%LlmCall.ToolResult{}`; `:error` is an `is_error`
  result or a dispatcher error; `:pending` is an input or approval pause.
  """
  @type tool_outcome :: :ok | :error | :pending

  @doc """
  Wraps a whole run or resumed run in a `:run` span.
  """
  @spec run(Options.t(), (-> result)) :: result when result: var
  def run(%Options{} = config, fun) when is_function(fun, 0) do
    span([:agent_call, :run], run_metadata(config), fun)
  end

  @doc """
  Wraps one model turn in a `:turn` span.
  """
  @spec turn(Options.t(), pos_integer(), (-> result)) :: result when result: var
  def turn(%Options{} = config, step, fun) when is_integer(step) and is_function(fun, 0) do
    span([:agent_call, :turn], turn_metadata(config, step), fun)
  end

  @doc """
  Wraps the read and fold of one streamed turn in a `:stream` span.
  """
  @spec stream(Options.t(), pos_integer(), (-> result)) :: result when result: var
  def stream(%Options{} = config, step, fun) when is_integer(step) and is_function(fun, 0) do
    span([:agent_call, :stream], %{run_id: config.run_id, step: step}, fun)
  end

  @doc """
  Wraps one call's `run_one` in a `:tool` span and reports its outcome on stop.

  The span covers the whole call, including an input or approval pause: a
  paused call has no result yet, so its outcome is `:pending`. A result the
  model sees as an error (`is_error: true`) is `:error`, as is a dispatcher
  failure; only a non-error result is `:ok`.
  """
  @spec tool(Options.t(), pos_integer(), ToolCall.t(), module() | nil, (-> result)) ::
          result
        when result: var
  def tool(%Options{} = config, step, %ToolCall{name: name}, module, fun)
      when is_integer(step) and is_function(fun, 0) do
    metadata = %{run_id: config.run_id, step: step, tool: name, module: module}

    :telemetry.span([:agent_call, :tool], metadata, fn ->
      result = fun.()
      {result, Map.put(metadata, :outcome, outcome(result))}
    end)
  end

  defp run_metadata(config) do
    %{
      run_id: config.run_id,
      max_steps: config.max_steps,
      stream?: config.stream,
      max_concurrency: config.max_concurrency,
      cancel?: not is_nil(config.cancel_when)
    }
  end

  defp turn_metadata(config, step) do
    %{run_id: config.run_id, step: step, stream?: config.stream}
  end

  # The stop metadata repeats the start metadata: telemetry handlers that only
  # consume the stop event still have the whole span context, as `span/3`
  # recommends.
  defp span(prefix, metadata, fun) do
    :telemetry.span(prefix, metadata, fn -> {fun.(), metadata} end)
  end

  @spec outcome(term()) :: tool_outcome()
  defp outcome({:ok, %ToolResult{is_error: true}}), do: :error
  defp outcome({:ok, %ToolResult{}}), do: :ok
  defp outcome({:pending, _pause}), do: :pending
  defp outcome({:error, _error}), do: :error
  defp outcome(_other), do: :error
end
