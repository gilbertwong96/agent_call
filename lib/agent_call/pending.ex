defmodule AgentCall.Pending do
  @moduledoc """
  A run paused on a tool call that needs approval or on an input request.

  `kind` discriminates the pause: `:approval` carries the serializable
  `ToolCall.Approval.Request{}` in `approval`, and `:input` carries the
  `AgentCall.Input` in `input`. The payload the kind does not use is `nil`.

  `request` is the request being run and `transcript` is the context up to the
  pause, assistant turn included. `results` is positional: one slot per
  assistant tool call, in call order, holding its `%LlmCall.ToolResult{}` or
  `nil` when the call paused or has not run. `remaining` holds the calls with a
  `nil` slot in call order, the paused one first; it is empty for a turn-phase
  input pause. `tool_calls` is the run's completed tool-result total: previous
  turns plus the non-`nil` slots of this pause, so a parallel batch's completed
  calls are counted even when an earlier call paused.

  `usage` is the accumulated total; `last_usage` is the paused turn's own usage,
  kept so a context policy sees the last prompt size after a resume. `request` is
  required, not optional: `resume/3` receives no request and needs it to continue
  the conversation. A `context:` redirect stores the request it chose here and
  not its client, which is why `resume/3` still takes one. `run_id` is the id of
  the run that paused; `resume/3` keeps
  it, so the resumed run's result and events carry the same correlation id.
  """

  defstruct [
    :kind,
    :request,
    :approval,
    :input,
    :run_id,
    transcript: [],
    results: [],
    remaining: [],
    steps: 0,
    tool_calls: 0,
    usage: nil,
    last_usage: nil
  ]

  @type t :: %__MODULE__{
          kind: :approval | :input,
          request: LlmCall.Request.t(),
          approval: ToolCall.Approval.Request.t() | nil,
          input: AgentCall.Input.t() | nil,
          run_id: String.t() | nil,
          transcript: [LlmCall.Message.t()],
          results: [LlmCall.ToolResult.t() | nil],
          remaining: [LlmCall.ToolCall.t()],
          steps: non_neg_integer(),
          tool_calls: non_neg_integer(),
          usage: LlmCall.Usage.t() | nil,
          last_usage: LlmCall.Usage.t() | nil
        }
end
