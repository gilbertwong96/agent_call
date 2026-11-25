defmodule AgentCall.Event do
  @moduledoc """
  An observe-only event emitted during a run.

  `on_event:` receives these synchronously in the loop's process, in order; its
  return value is ignored and an exception from it does not change the run.
  `step` is the model turn the event belongs to, and is `nil` on `:run_started`
  and `:finished`. Events are not stored: a caller that wants a full history
  records them, because `AgentCall.Result.transcript` is the model-visible
  context a policy may have replaced.
  """

  defstruct [:type, :step, :data]

  @type type ::
          :run_started
          | :context_updated
          | :step_started
          | :text_delta
          | :thinking_delta
          | :tool_call_started
          | :tool_result
          | :step_finished
          | :approval_required
          | :finished

  @type t :: %__MODULE__{type: type(), step: pos_integer() | nil, data: map()}
end
