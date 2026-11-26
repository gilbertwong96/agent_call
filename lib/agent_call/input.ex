defmodule AgentCall.Input do
  @moduledoc """
  An input pause, and the marker for input-tool modules.

  `%AgentCall.Input{}` is the payload of a `%AgentCall.Pending{kind: :input}`.
  `source` says who asked — the model through a marked input-tool module, or
  the caller's `prompt:` policy — and `target` what the pause replaced: the
  next model turn or a specific tool call.

  A model-initiated pause carries the `call` and its derived `spec`, so a UI can
  render the question without a second description; the caller's answer becomes
  that call's result. A policy pause carries the caller's `prompt` payload
  instead: the call and spec on a tool target, neither on a turn target.
  `inserted_at` records when the pause was built.

  `use AgentCall.Input` performs `use ToolCall`, so the module's `@doc` and
  `@spec` still describe its tools for the codec, and adds the
  `__agent_call_input__/0` marker: inside `AgentCall` every tool the module
  declares pauses instead of running. The marker is not a tool, so it carries
  no `@spec` and is hidden from the docs. Using a marked module outside
  `AgentCall` calls its functions normally.
  """

  defstruct [:source, :target, :call, :spec, :prompt, :inserted_at]

  @typedoc """
  Who initiated the pause: the model's tool call or the caller's prompt policy.
  """
  @type source :: :model | :policy

  @typedoc """
  What the pause replaced: the next model turn or a specific tool call.
  """
  @type target :: :turn | {:tool, LlmCall.ToolCall.t()}

  @typedoc """
  What `prompt:` knows at a turn or tool boundary.

  `step` is the turn about to start, `max_steps:` the budget, and `usage` the
  last response's own usage, `nil` before the first request. `messages` is the
  transcript the request will carry. A tool phase names the `module` and its
  `spec`; a turn phase has neither.
  """
  @type info :: %{
          phase: :turn | {:tool, LlmCall.ToolCall.t()},
          step: pos_integer(),
          max_steps: pos_integer(),
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t(),
          messages: [LlmCall.Message.t()],
          module: module() | nil,
          spec: LlmCall.ToolSpec.t() | nil
        }

  @typedoc """
  What a `prompt:` function answers: continue the run, or ask and pause.
  """
  @type decision :: :cont | {:ask, term()}

  @type t :: %__MODULE__{
          source: source(),
          target: target(),
          call: LlmCall.ToolCall.t() | nil,
          spec: LlmCall.ToolSpec.t() | nil,
          prompt: term(),
          inserted_at: DateTime.t()
        }

  @doc """
  Makes a `ToolCall` module an input-tool module.

  `opts` are passed to `use ToolCall`. Inside `AgentCall`, a call to any tool the
  module declares pauses for input instead of invoking the function.
  """
  defmacro __using__(opts) do
    quote do
      use ToolCall, unquote(opts)

      @doc false
      def __agent_call_input__, do: true
    end
  end
end
