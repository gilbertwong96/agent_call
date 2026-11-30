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
  instead: the call and spec on a tool target, neither on a turn target. A
  model-source tool input therefore requires a spec and a nil prompt; a
  policy-source input may omit the spec (an undeclared tool) and carries the
  prompt payload.
  `inserted_at` records when the pause was built.

  A `prompt:` policy returns `:cont` to continue the turn, or `{:ask, payload}`
  to pause with the caller's payload. The policy runs again after a resume, so
  it must inspect `info.messages` and return `:cont` once it has asked; the
  library keeps no already-asked state.

  `use AgentCall.Input` performs `use ToolCall`, so the module's `@doc` and
  `@spec` still describe its tools for the codec, and adds the
  `__agent_call_input__/0` marker: inside `AgentCall` every tool the module
  declares pauses instead of running. The marker is not a tool, so it carries
  no `@spec` and is hidden from the docs. Using a marked module outside
  `AgentCall` calls its functions normally.
  """

  defstruct [:source, :target, :call, :spec, :prompt, :inserted_at]

  alias AgentCall.Error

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

  `step` is the turn the phase belongs to: the turn about to start for a turn
  phase, the turn that produced the call for a tool phase. `max_steps:` is the
  budget, and `usage` the last response's own usage, `nil` before the first
  request. `messages` is the transcript the request will carry. A tool phase
  names the call's `module` and its `spec` when the name is declared; a
  hallucinated name has neither, and a turn phase has neither.
  """
  @type info :: %{
          phase: :turn | {:tool, LlmCall.ToolCall.t()},
          step: pos_integer(),
          max_steps: pos_integer() | :infinity,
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

  @doc false
  @spec decide((info() -> decision()) | nil, info()) ::
          :cont | {:ask, term()} | {:error, Error.t()}
  def decide(nil, _info), do: :cont

  def decide(policy, info) when is_function(policy, 1) do
    policy.(info)
    |> validate_decision()
  rescue
    exception ->
      {:error, configuration("prompt: policy raised: #{Exception.message(exception)}", exception)}
  catch
    kind, value -> {:error, configuration("prompt: policy #{kind}: #{inspect(value)}")}
  end

  def decide(policy, _info) do
    {:error, configuration("prompt: must be a 1-arity function or nil, got: #{inspect(policy)}")}
  end

  defp validate_decision(:cont), do: :cont
  defp validate_decision({:ask, payload}), do: {:ask, payload}

  defp validate_decision(other) do
    {:error,
     configuration("prompt: policy must return :cont or {:ask, payload}, got: #{inspect(other)}")}
  end

  defp configuration(message, cause \\ nil) do
    %Error{kind: :configuration, message: message, cause: cause}
  end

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
