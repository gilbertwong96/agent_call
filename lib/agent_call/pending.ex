defmodule AgentCall.Pending do
  @moduledoc """
  A run paused on a tool call that needs approval or on an input request.

  `kind` discriminates the pause: `:approval` carries the serializable
  `ToolCall.Approval.Request{}` in `approval`, and `:input` carries the
  `AgentCall.Input` in `input`. The payload the kind does not use is `nil`.

  `request` is the request being run and `transcript` is the context up to the
  pause, assistant turn included. `remaining` holds the calls still to dispatch,
  the paused one first; it is empty for a turn-phase input pause.

  `usage` is the accumulated total; `last_usage` is the paused turn's own usage,
  kept so a context policy sees the last prompt size after a resume. `request` is
  required, not optional: `resume/3` receives no request and needs it to continue
  the conversation.
  """

  defstruct [
    :kind,
    :request,
    :approval,
    :input,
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
          transcript: [LlmCall.Message.t()],
          results: [LlmCall.ToolResult.t()],
          remaining: [LlmCall.ToolCall.t()],
          steps: non_neg_integer(),
          tool_calls: non_neg_integer(),
          usage: LlmCall.Usage.t() | nil,
          last_usage: LlmCall.Usage.t() | nil
        }
end
