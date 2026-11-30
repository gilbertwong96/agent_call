defmodule AgentCall.Cancel do
  @moduledoc """
  The caller-owned cancellation policy types.

  A `cancel_when:` option is a 1-arity function called at two safe boundaries:
  before a model request (`phase: :turn`, after the step budget and context
  policy, before the turn prompt) and after an assistant response but before any
  tool of that turn starts (`phase: :tools`). It returns `:cont` to continue or
  `{:cancel, reason}` to stop the run.

  A cancellation is terminal: the run returns `{:exhausted, result}` with
  `halt_reason: {:cancelled, reason}` and there is no `resume/3` for it. A
  `:turn` cancel sends no request; a `:tools` cancel runs no tool. A cancel set
  while tools are already running is observed at the next turn, because the
  library never kills a running call or fabricates a partial result.

  A policy that raises, throws or exits, or returns anything but a decision, is
  a configuration error, not a crash of the run.
  """

  alias AgentCall.Error

  @typedoc """
  What a policy knows at a safe boundary.

  `step` is the turn about to start (`:turn`) or the turn that produced the
  calls (`:tools`); `max_steps` is the budget. `usage` is the last response's
  own usage, `nil` before the first request. `request` and `messages` describe
  the context the request would carry. `calls` is `nil` at a turn boundary and
  the whole batch at a tools boundary.
  """
  @type info :: %{
          phase: :turn | :tools,
          step: pos_integer(),
          max_steps: pos_integer() | :infinity,
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t(),
          messages: [LlmCall.Message.t()],
          calls: [LlmCall.ToolCall.t()] | nil
        }

  @typedoc """
  What a `cancel_when:` function answers: continue the run, or stop it.
  """
  @type decision :: :cont | {:cancel, term()}

  @doc false
  @spec decide((info() -> decision()) | nil, info()) ::
          decision() | {:error, Error.t()}
  def decide(nil, _info), do: :cont

  def decide(policy, info) when is_function(policy, 1) do
    policy.(info)
    |> validate_decision()
  rescue
    exception ->
      {:error,
       configuration("cancel_when: policy raised: #{Exception.message(exception)}", exception)}
  catch
    kind, value -> {:error, configuration("cancel_when: policy #{kind}: #{inspect(value)}")}
  end

  def decide(policy, _info) do
    {:error,
     configuration("cancel_when: must be a 1-arity function or nil, got: #{inspect(policy)}")}
  end

  defp validate_decision(:cont), do: :cont
  defp validate_decision({:cancel, reason}), do: {:cancel, reason}

  defp validate_decision(other) do
    {:error,
     configuration(
       "cancel_when: policy must return :cont or {:cancel, reason}, got: #{inspect(other)}"
     )}
  end

  defp configuration(message, cause \\ nil) do
    %Error{kind: :configuration, message: message, cause: cause}
  end
end
