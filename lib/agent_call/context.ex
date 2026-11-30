defmodule AgentCall.Context do
  @moduledoc """
  The caller-owned context policy types.

  A `context:` option is a 2-arity function called before every model request,
  after the step-budget check. It receives the current messages and an `info`
  map, and returns a `decision/0`.

  The policy owns the decision the library cannot make: token counting, the
  model window, what to keep, whether to summarize, and whether to stop. The
  library does none of it. A policy that raises, throws or exits, or returns
  anything but a decision, is a configuration error, not a crash of the run.

  Tool-call and tool-result pairing is the policy's responsibility too: the
  loop sends the returned list as-is, and `LlmCall.complete/3` reports a broken
  pairing as an `:llm` error.
  """

  alias AgentCall.Error

  @typedoc """
  What a policy knows before a request.

  `usage` is the last response's own usage, `nil` on the first request and
  `pending.last_usage` after a resume. `request.messages` is the first argument.
  """
  @type info :: %{
          step: pos_integer(),
          max_steps: pos_integer() | :infinity,
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t()
        }

  @typedoc """
  Replace the messages sent to the model, or stop before the request.

  A policy may also replace the tool entries for this turn and every later one.
  The entries are the same shape as `LlmCall.Request.tools`; an empty list is
  legal and means the model is offered no tools. `nil` leaves the run's current
  set alone.
  """
  @type decision ::
          {:cont, [LlmCall.Message.t()]}
          | {:cont, [LlmCall.Message.t()], [LlmCall.Request.tool_entry()] | nil}
          | {:stop, term()}

  @doc false
  @spec fit(
          ([LlmCall.Message.t()], info() -> decision()) | nil,
          [LlmCall.Message.t()],
          info()
        ) ::
          {:ok, [LlmCall.Message.t()]}
          | {:ok, [LlmCall.Message.t()], [LlmCall.Request.tool_entry()] | nil}
          | {:stop, term()}
          | {:error, Error.t()}
  def fit(nil, messages, _info), do: {:ok, messages}

  def fit(policy, messages, info) when is_function(policy, 2) do
    policy.(messages, info)
    |> validate_decision()
  rescue
    exception ->
      {:error,
       configuration("context: policy raised: #{Exception.message(exception)}", exception)}
  catch
    kind, value -> {:error, configuration("context: policy #{kind}: #{inspect(value)}")}
  end

  defp validate_decision({:cont, messages}) when is_list(messages) and messages != [] do
    if Enum.all?(messages, &match?(%LlmCall.Message{}, &1)) do
      {:ok, messages}
    else
      {:error,
       configuration("context: policy must return a non-empty list of %LlmCall.Message{}")}
    end
  end

  defp validate_decision({:stop, reason}), do: {:stop, reason}

  # The tool entries ride with the messages so the two decisions a policy makes
  # about a turn cannot drift apart. The shape is checked here; building the
  # dispatch map is the loop's job, because `Context` must not depend on
  # `Dispatch`.
  defp validate_decision({:cont, messages, entries}) when is_list(entries) or is_nil(entries) do
    case validate_decision({:cont, messages}) do
      {:ok, messages} -> {:ok, messages, entries}
      {:error, _error} = error -> error
    end
  end

  defp validate_decision(other) do
    {:error,
     configuration(
       "context: policy must return {:cont, messages}, {:cont, messages, tools}, " <>
         "or {:stop, reason}, got: #{inspect(other)}"
     )}
  end

  defp configuration(message, cause \\ nil) do
    %Error{kind: :configuration, message: message, cause: cause}
  end
end
