defmodule AgentCall do
  @moduledoc """
  A stateless tool loop over `LlmCall`.

  See `docs/design.md` for the contract.
  """

  alias AgentCall.{Dispatch, Error, Event, Loop, Options, Pending, Result}

  @typedoc """
  What a run or a resumed run can return.

  `{:ok, result}` means the model asked for no more tools; `{:exhausted,
  result}` means the loop stopped before the model finished; `{:pending,
  pending}` means a tool call needs approval; `{:error, error}` means the inputs
  or a dependency refused the run.
  """
  @type outcome ::
          {:ok, Result.t()}
          | {:exhausted, Result.t()}
          | {:pending, Pending.t()}
          | {:error, Error.t()}

  @doc """
  Runs one tool loop over `request`.

  `request.tools` is the single source of truth: the tools the model may call
  are the tools this loop can run. Options are those of design §9.1.
  """
  @spec run(LlmCall.Client.t(), LlmCall.Request.t(), keyword()) :: outcome()
  def run(%LlmCall.Client{} = client, %LlmCall.Request{} = request, opts) when is_list(opts) do
    with {:ok, config} <- Options.run(opts),
         {:ok, tools} <- Dispatch.map(request.tools) do
      notify_started(config, tools, false)
      Loop.run(client, request, config, tools)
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
  Continues a run that paused on a tool approval.

  `pending` is the value `run/3` returned as `{:pending, pending}`. `approval:`
  is required and is `:granted` or `:denied`; it applies to the head of
  `pending.remaining`, the call the pause was about. That call is re-dispatched
  with the decision, the rest of the turn runs under `tool_opts:` unchanged, and
  the whole turn's results go back to the model in one user turn, in call
  order. A denial is an `is_error` result the model reads, not an abort.

  Before any call runs, `pending.approval` is checked against the head call's
  name and parsed arguments; a mismatch is a `:configuration` error, because
  the approval request stores no call id.

  The paused turn already passed the step-budget guards, so it finishes even if
  `max_steps:` is now lower. The next model turn checks the budget against the
  steps already taken. When that check stops the resumed run,
  `{:exhausted, result}` carries `response: nil` and `stop_reason: nil`, because
  the paused turn's response is not stored in `Pending`; `halt_reason: :budget`,
  the counters and the transcript describe the ending. A `context:` policy
  supplied to `resume/3` runs before the next model request, not before the
  re-dispatched head call; a policy stop there has the same nil `response` and
  `stop_reason`, with `halt_reason: {:context, reason}`.

  Options are those of `run/3` plus the required decision; `on_event:` observes
  the resumed run, which starts with `:run_started(resumed?: true)`.
  """
  @spec resume(LlmCall.Client.t(), Pending.t(), keyword()) :: outcome()
  def resume(%LlmCall.Client{} = client, %Pending{} = pending, opts) when is_list(opts) do
    with {:ok, config} <- Options.resume(opts),
         {:ok, tools} <- Dispatch.map(pending.request.tools),
         :ok <- check_approval(pending) do
      notify_started(config, tools, true)
      Loop.resume(client, pending, config, tools)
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
  Renders a tool's return value as the text the model sees.

  A binary is rendered verbatim; everything else is inspected without printable
  or collection limits, because a truncated map is a different bug than a large
  one.
  """
  @spec default_format(term()) :: String.t()
  def default_format(value) when is_binary(value), do: value

  def default_format(value) do
    inspect(value, printable_limit: :infinity, limit: :infinity)
  end

  # Validation has already run, so this is the first event of every accepted
  # run. `stream?` reports the reading mode the run will use; a context policy
  # is configured or not, and `context?:` reports which.
  defp notify_started(config, tools, resumed?) do
    Event.notify(config.on_event, %Event{
      type: :run_started,
      step: nil,
      data: %{
        resumed?: resumed?,
        stream?: config.stream,
        max_steps: config.max_steps,
        tools: tools |> Map.keys() |> Enum.sort(),
        context?: not is_nil(config.context)
      }
    })
  end

  # The approval request stores no call id, so the head call's name and parsed
  # arguments are the strongest check the data allows. A mismatch means the
  # Pending no longer describes the call it paused on.
  defp check_approval(%Pending{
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

  defp check_approval(%Pending{remaining: []}) do
    {:error, %Error{kind: :configuration, message: "Pending has no call left to resume"}}
  end

  defp check_approval(%Pending{}) do
    {:error,
     %Error{
       kind: :configuration,
       message: "Pending.approval is not a %ToolCall.Approval.Request{}"
     }}
  end
end
