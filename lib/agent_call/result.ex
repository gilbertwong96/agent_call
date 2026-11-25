defmodule AgentCall.Result do
  @moduledoc """
  What a run produced.

  `{:ok, result}` means the model asked for no more tools; it does not claim the
  answer was complete. `stop_reason` is the final response's own
  `LlmCall.stop_reason()`, and `response` is `nil` only when a context policy
  stopped the run before the first request.

  `halt_reason` is `nil` for a normal finish, `:budget` when the step budget
  stopped dispatch, and `{:context, reason}` when the context policy stopped the
  run. `transcript` is the model-visible context, which a policy may have
  replaced; the event stream is the full history.
  """

  defstruct [
    :response,
    transcript: [],
    usage: nil,
    steps: 0,
    tool_calls: 0,
    stop_reason: nil,
    halt_reason: nil
  ]

  @type t :: %__MODULE__{
          response: LlmCall.Response.t() | nil,
          transcript: [LlmCall.Message.t()],
          usage: LlmCall.Usage.t() | nil,
          steps: non_neg_integer(),
          tool_calls: non_neg_integer(),
          stop_reason: LlmCall.stop_reason() | nil,
          halt_reason: nil | :budget | {:context, term()}
        }
end
