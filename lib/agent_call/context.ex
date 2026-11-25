defmodule AgentCall.Context do
  @moduledoc """
  The caller-owned context policy types.

  A `context:` option is a 2-arity function called before every model request,
  after the step-budget check. It receives the current messages and an `info`
  map, and returns a `decision/0`.

  The policy owns the decision the library cannot make: token counting, the
  model window, what to keep, whether to summarize, and whether to stop. The
  library does none of it, and a policy that raises is a configuration error,
  not a crash of the run.
  """

  @type info :: %{
          step: pos_integer(),
          max_steps: pos_integer(),
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t()
        }

  @type decision :: {:cont, [LlmCall.Message.t()]} | {:stop, term()}
end
