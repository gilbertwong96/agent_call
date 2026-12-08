defmodule AgentCall.AgentTool do
  @moduledoc """
  Runs a complete inner agent and returns its final text as a tool result.

  The caller writes an ordinary `ToolCall` module whose function calls
  `run/4`. The helper appends `input` to the caller's request, runs
  `AgentCall.run/3`, and maps the inner outcome to a text result or a tagged
  error. It is a synchronous function: it creates no process, stores no state
  and derives no tool schema. It runs wherever the outer dispatcher runs the
  tool: inline in the outer loop's process at the default `max_concurrency: 1`,
  and in a `Task.async_stream/3` worker above it, so it may block that process;
  the outer `tool_opts[:timeout]` bounds it.

  `input` is a string, which becomes one user `LlmCall.Message`, or a list of
  messages appended to `request.messages`. Any other input is
  `{:error, {:input, :invalid}}`. The request is copied; the caller's struct is
  not changed.

  The options are the inner `AgentCall.run/3` options plus `on_pending:` and
  `on_result:`. The helper-only keys are not forwarded to the inner run.
  `on_pending:` is a control callback invoked with an inner
  `%AgentCall.Pending{}`: it returns the decision to resume with or
  `{:error, reason}` to stop. It must not call `AgentCall.resume/3` on that
  pending itself, which would resume the pending twice. A callback failure or
  malformed return becomes `{:error, {:on_pending, reason}}`; without the
  callback, an inner pause is `{:error, {:pending, kind}}`. `on_result:`
  observes an inner terminal `%AgentCall.Result{}`; a failure in that observer
  is ignored. `on_event:` is forwarded to every inner run and resume, and the
  inner `run_id:` is supplied only to the first run. `provider_on_event:` is
  forwarded the same way, so an inner streamed turn keeps observing the
  provider's raw events. Both observers run in the process the inner loop runs
  in, which is the outer loop's process at the default `max_concurrency: 1` and
  a worker task above it, so a callback that relies on process-local state is
  the caller's responsibility.

  An inner request may declare `%AgentCall.RuntimeTool{}` entries. The helper
  re-supplies them on every inner resume, because a stored inner request carries
  their specs only; without that, an inner runtime tool would run before a pause
  and answer a missing-runner result after one.
  """

  alias AgentCall.{Error, Pending, Result, RuntimeTool}
  alias LlmCall.{Content, Message}

  @helper_options [:on_pending, :on_result]

  @typedoc """
  The inner agent's input: one user message from a string, or messages to
  append to the request.
  """
  @type input :: String.t() | [LlmCall.Message.t()]

  @typedoc """
  The decision an `on_pending:` callback will return for an inner pause.
  """
  @type pending_decision ::
          {:approval, :granted | :denied}
          | {:input, {:answer, term()} | {:cancel, term()}}
          | {:error, term()}

  @typedoc """
  The nested-pause control callback or `nil`.
  """
  @type on_pending :: (Pending.t() -> pending_decision()) | nil

  @typedoc """
  The inner-result observation callback or `nil`.
  """
  @type on_result :: (Result.t() -> any()) | nil

  @doc """
  Runs `request` with `input` appended and maps the inner outcome.

  `{:ok, result}` becomes `{:ok, text}`; `{:exhausted, result}` becomes
  `{:error, {:exhausted, halt_reason, text}}`; an inner pause without
  `on_pending:` becomes `{:error, {:pending, kind}}`; and an
  `%AgentCall.Error{}` becomes `{:error, {:inner, kind, message}}`. Text is
  `LlmCall.Response.text(result.response)`, or `""` when there is no response.
  An inner pause with `on_pending:` is resumed until the inner run reaches a
  terminal outcome; the callback's `{:error, reason}` and a callback failure are
  terminal too.
  """
  @spec run(LlmCall.Client.t(), LlmCall.Request.t(), input(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def run(client, request, input, opts) do
    with {:ok, messages} <- input_messages(input),
         {:ok, helper_opts, inner_opts} <- split_options(opts),
         :ok <- validate_helper_options(helper_opts),
         {:ok, request} <- append_input(request, messages) do
      on_pending = Keyword.get(helper_opts, :on_pending)
      on_result = Keyword.get(helper_opts, :on_result)
      resume_opts = inner_opts |> Keyword.delete(:run_id) |> runtime_tools(request.tools)

      client
      |> AgentCall.run(request, inner_opts)
      |> handle_outcome(client, resume_opts, on_pending, on_result)
    end
  end

  # `run/3` reads the tools from the request, so only `resume/3` needs them
  # handed back. The whole list goes, not just the runtime entries: `resume/3`
  # lowers it the same way `run/3` did, so the non-runtime entries are inert.
  defp runtime_tools(opts, tools) do
    if Enum.any?(tools, &is_struct(&1, RuntimeTool)) do
      Keyword.put(opts, :tools, tools)
    else
      opts
    end
  end

  defp input_messages(input) when is_binary(input) do
    {:ok, [%Message{role: :user, content: [%Content.Text{text: input}]}]}
  end

  defp input_messages(input) when is_list(input) do
    if messages?(input), do: {:ok, input}, else: {:error, {:input, :invalid}}
  end

  defp input_messages(_input), do: {:error, {:input, :invalid}}

  defp messages?([]), do: true
  defp messages?([%Message{} | rest]), do: messages?(rest)
  defp messages?(_other), do: false

  defp split_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {helper_opts, inner_opts} = Keyword.split(opts, @helper_options)
      {:ok, helper_opts, inner_opts}
    else
      {:error, configuration("options must be a keyword list, got: #{inspect(opts)}")}
    end
  end

  defp split_options(opts) do
    {:error, configuration("options must be a keyword list, got: #{inspect(opts)}")}
  end

  defp validate_helper_options(helper_opts) do
    with :ok <- validate_callback(:on_pending, Keyword.get(helper_opts, :on_pending)) do
      validate_callback(:on_result, Keyword.get(helper_opts, :on_result))
    end
  end

  defp validate_callback(_key, nil), do: :ok
  defp validate_callback(_key, callback) when is_function(callback, 1), do: :ok

  defp validate_callback(key, value) do
    {:error, configuration("#{key}: must be a 1-arity function or nil, got: #{inspect(value)}")}
  end

  defp append_input(%LlmCall.Request{messages: messages} = request, input) do
    if messages?(messages) do
      {:ok, %{request | messages: messages ++ input}}
    else
      {:error, configuration("request.messages must be a list of %LlmCall.Message{}")}
    end
  end

  defp append_input(_request, _input) do
    {:error, configuration("run/4 expects a %LlmCall.Request{}")}
  end

  defp handle_outcome(
         {:pending, %Pending{}} = outcome,
         _client,
         _resume_opts,
         on_pending,
         on_result
       )
       when is_nil(on_pending) do
    map_outcome(outcome, on_result)
  end

  defp handle_outcome(
         {:pending, %Pending{} = pending},
         client,
         resume_opts,
         on_pending,
         on_result
       ) do
    with {:ok, decision_opts} <- pending_decision(on_pending, pending) do
      client
      |> AgentCall.resume(pending, decision_opts ++ resume_opts)
      |> handle_outcome(client, resume_opts, on_pending, on_result)
    end
  end

  defp handle_outcome(outcome, _client, _resume_opts, _on_pending, on_result) do
    map_outcome(outcome, on_result)
  end

  defp pending_decision(callback, %Pending{kind: kind} = pending) do
    case invoke(callback, pending) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, decision} -> decision_options(kind, decision)
      {:error, reason} -> {:error, {:on_pending, reason}}
    end
  end

  defp invoke(callback, pending) do
    {:ok, callback.(pending)}
  rescue
    exception -> {:error, {:raise, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp decision_options(pending_kind, decision) do
    with {:ok, decision_kind, opts} <- normalize_decision(decision) do
      if decision_kind == pending_kind do
        {:ok, opts}
      else
        {:error, {:on_pending, :kind_mismatch}}
      end
    end
  end

  defp normalize_decision({:approval, approval}) when approval in [:granted, :denied] do
    {:ok, :approval, [approval: approval]}
  end

  defp normalize_decision({:input, {:answer, _answer} = input}) do
    {:ok, :input, [input: input]}
  end

  defp normalize_decision({:input, {:cancel, _reason} = input}) do
    {:ok, :input, [input: input]}
  end

  defp normalize_decision(return), do: {:error, {:on_pending, {:invalid_return, return}}}

  defp map_outcome({:ok, %Result{} = result}, on_result) do
    observe(on_result, result)
    {:ok, response_text(result.response)}
  end

  defp map_outcome({:exhausted, %Result{} = result}, on_result) do
    observe(on_result, result)
    {:error, {:exhausted, result.halt_reason, response_text(result.response)}}
  end

  defp map_outcome({:pending, %Pending{kind: kind}}, _on_result) do
    {:error, {:pending, kind}}
  end

  defp map_outcome({:error, %Error{kind: kind, message: message}}, _on_result) do
    {:error, {:inner, kind, message}}
  end

  defp response_text(nil), do: ""
  defp response_text(%LlmCall.Response{} = response), do: LlmCall.Response.text(response)

  defp observe(nil, _result), do: :ok

  defp observe(on_result, result) do
    on_result.(result)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp configuration(message), do: {:inner, :configuration, message}
end
