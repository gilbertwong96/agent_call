defmodule AgentCall.Cancel do
  @moduledoc """
  The caller-owned cancellation policy types.

  A `cancel_when:` option is a 1-arity function called at three safe
  boundaries: before a model request (`phase: :turn`, after the step budget and
  context policy, before the turn prompt), after an assistant response but
  before any tool of that turn starts (`phase: :tools`), and while a streamed
  turn is being read (`phase: :stream`, on every text, thinking and tool-call
  delta). It returns `:cont` to continue or `{:cancel, reason}` to stop the run.

  A cancellation is terminal: the run returns `{:exhausted, result}` with
  `halt_reason: {:cancelled, reason}` and there is no `resume/3` for it. A
  `:turn` cancel sends no request; a `:tools` cancel runs no tool. A cancel set
  while tools are already running is observed at the next turn, because the
  library never kills a running call or fabricates a partial result.

  A `:stream` cancel is the one cancellation that leaves something behind. It
  halts the read, which closes the connection, and the run ends with the turn's
  partial content: `result.truncated?` is true, `response` holds the text and the
  thinking blocks its codec can replay that arrived, and `transcript` ends with
  that partial assistant turn with every tool call and unreplayable thinking
  block removed. A `stream: false` run has no such outcome, because there is no
  boundary inside it to stop at.

  The `:stream` phase runs once per token, so a policy there must not block: it
  reads a flag the caller already set (`:atomics`, `:counters`, `:persistent_term`
  or the process dictionary), not a `GenServer.call/2` into a process that may be
  the one running the loop. `stream` carries the deltas' shape without their
  text: `delta` is the fragment that triggered the call, and the three counters
  are of the content kept so far.

  A policy that raises, throws or exits, or returns anything but a decision, is
  a configuration error, not a crash of the run.
  """

  alias AgentCall.Error

  @typedoc """
  What a policy knows at a safe boundary.

  `step` is the turn about to start (`:turn`), the turn that produced the calls
  (`:tools`), or the turn being read (`:stream`); `max_steps` is the budget.
  `usage` is the last response's own usage, `nil` before the first request. During
  a stream it is what the turn being read has reported so far, which is usually
  nothing: a provider reports counters at the end of a turn, after the point a
  halt can reach. `request` and `messages` describe the context the request would
  carry. `calls` is `nil` at a turn boundary and the whole batch at a tools
  boundary.

  `stream` is `nil` outside `:stream`. Inside it, `event` names the delta that
  triggered the call, `delta` is that delta's own fragment (text, thinking text,
  or the tool-call arguments fragment), `text_bytes` and `thinking_bytes` count
  the content the turn has kept so far, and `tool_calls` counts the calls it has
  started.
  """
  @type info :: %{
          phase: :turn | :tools | :stream,
          step: pos_integer(),
          max_steps: pos_integer() | :infinity,
          usage: LlmCall.Usage.t() | nil,
          request: LlmCall.Request.t(),
          messages: [LlmCall.Message.t()],
          calls: [LlmCall.ToolCall.t()] | nil,
          stream: stream_info() | nil
        }

  @typedoc """
  The reading progress a `:stream` policy sees.
  """
  @type stream_info :: %{
          event: :text_delta | :thinking_delta | :tool_call_delta,
          delta: String.t() | nil,
          text_bytes: non_neg_integer(),
          thinking_bytes: non_neg_integer(),
          tool_calls: non_neg_integer()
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
