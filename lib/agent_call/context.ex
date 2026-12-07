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

  A policy may also **redirect** the run: `{:redirect, client, request}` sends
  this turn and every later one with that client and that request, without
  ending the run. The request's `messages` become the transcript, its `model`
  names the model, and its `tools` are the entries the model is offered. It is
  validated like `run/3`'s arguments: a malformed client, request, message list
  or tool entry is a `:configuration` error before the request.

  Tool-call and tool-result pairing is the policy's responsibility too: the
  loop sends the returned list as-is, and `LlmCall.complete/3` reports a broken
  pairing as an `:llm` error.
  """

  alias AgentCall.{Checkpoint, Error}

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
  Replace the messages sent to the model, redirect the run, or stop before the
  request.

  A policy may also replace the tool entries for this turn and every later one.
  The entries are the same shape as `LlmCall.Request.tools`; an empty list is
  legal and means the model is offered no tools. `nil` leaves the run's current
  set alone.

  `{:redirect, client, request}` replaces the client and the request the run was
  called with, from the request being prepared onward. Its `request.messages`
  are the transcript, and the loop keeps the run's `run_id` and counters.
  """
  @type decision ::
          {:cont, [LlmCall.Message.t()]}
          | {:cont, [LlmCall.Message.t()], [LlmCall.Request.tool_entry()] | nil}
          | {:redirect, LlmCall.Client.t(), LlmCall.Request.t()}
          | {:stop, term()}

  @doc false
  @spec fit(
          ([LlmCall.Message.t()], info() -> decision()) | nil,
          [LlmCall.Message.t()],
          info()
        ) ::
          {:ok, [LlmCall.Message.t()]}
          | {:ok, [LlmCall.Message.t()], [LlmCall.Request.tool_entry()] | nil}
          | {:redirect, LlmCall.Client.t(), LlmCall.Request.t()}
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

  # A redirect replaces the two arguments the run was called with, so it is
  # checked the way `run/3` checks them: the exact record shapes, the message
  # list, and every nested value. The tool entries are lowered and re-checked by
  # the loop, which owns the dispatch map; refusing them here would need a
  # dependency `Context` does not have.
  defp validate_decision({:redirect, client, request}) do
    with :ok <- check_redirect_client(client),
         :ok <- check_redirect_request(request) do
      {:redirect, client, request}
    end
  end

  defp validate_decision(other) do
    {:error,
     configuration(
       "context: policy must return {:cont, messages}, {:cont, messages, tools}, " <>
         "{:redirect, client, request} or {:stop, reason}, got: #{inspect(other)}"
     )}
  end

  defp check_redirect_client(%LlmCall.Client{} = client) do
    case Checkpoint.validate_live(client) do
      :ok ->
        :ok

      {:error, _reason} ->
        {:error, configuration("context: redirect client is not a valid %LlmCall.Client{}")}
    end
  end

  defp check_redirect_client(other) do
    {:error,
     configuration("context: redirect client must be a %LlmCall.Client{}, got: #{inspect(other)}")}
  end

  defp check_redirect_request(%LlmCall.Request{} = request) do
    with :ok <- check_redirect_shape(request),
         :ok <- check_redirect_messages(request.messages) do
      check_redirect_tools(request.tools)
    end
  end

  defp check_redirect_request(other) do
    {:error,
     configuration(
       "context: redirect request must be a %LlmCall.Request{}, got: #{inspect(other)}"
     )}
  end

  # `Checkpoint.validate_live/1` is the same shape check `run/3` runs, so a
  # hand-built record is refused here instead of raising when the loop reads a
  # field it does not have.
  defp check_redirect_shape(request) do
    case Checkpoint.validate_live(request) do
      :ok ->
        :ok

      {:error, _reason} ->
        {:error, configuration("context: redirect request is not a valid %LlmCall.Request{}")}
    end
  end

  defp check_redirect_messages([%LlmCall.Message{} | _rest] = messages) do
    if Enum.all?(messages, &match?(%LlmCall.Message{}, &1)) do
      :ok
    else
      {:error,
       configuration("context: redirect request.messages must be a list of %LlmCall.Message{}")}
    end
  end

  defp check_redirect_messages(_messages) do
    {:error,
     configuration(
       "context: redirect request.messages must be a non-empty list of %LlmCall.Message{}"
     )}
  end

  defp check_redirect_tools(tools) when is_list(tools), do: :ok

  defp check_redirect_tools(tools) do
    {:error,
     configuration("context: redirect request.tools must be a list, got: #{inspect(tools)}")}
  end

  defp configuration(message, cause \\ nil) do
    %Error{kind: :configuration, message: message, cause: cause}
  end
end
