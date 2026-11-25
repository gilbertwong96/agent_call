defmodule AgentCall do
  @moduledoc """
  A stateless tool loop over `LlmCall`.

  See `docs/design.md` for the contract.
  """

  alias AgentCall.{Dispatch, Error, Event, Loop, Options, Pending, Result}

  @typedoc """
  What a run or a resumed run can return.

  `{:ok, result}` means the model asked for no more tools; `{:exhausted,
  result}` means the loop stopped before the model finished; `{:pending,
  pending}` means a tool call needs approval; `{:error, error}` means the inputs
  or a dependency refused the run.
  """
  @type outcome ::
          {:ok, Result.t()}
          | {:exhausted, Result.t()}
          | {:pending, Pending.t()}
          | {:error, Error.t()}

  @doc """
  Runs one tool loop over `request`.

  `request.tools` is the single source of truth: the tools the model may call
  are the tools this loop can run. Options are those of design §9.1.
  """
  @spec run(LlmCall.Client.t(), LlmCall.Request.t(), keyword()) :: outcome()
  def run(%LlmCall.Client{} = client, %LlmCall.Request{} = request, opts) when is_list(opts) do
    with {:ok, config} <- Options.run(opts),
         {:ok, tools} <- Dispatch.map(request.tools) do
      notify_started(config, tools)
      Loop.run(client, request, config, tools)
    end
  end

  def run(_client, _request, _opts) do
    {:error,
     %Error{
       kind: :configuration,
       message: "run/3 expects a %LlmCall.Client{}, a %LlmCall.Request{} and keyword options"
     }}
  end

  @doc """
  Renders a tool's return value as the text the model sees.

  A binary is rendered verbatim; everything else is inspected without printable
  or collection limits, because a truncated map is a different bug than a large
  one.
  """
  @spec default_format(term()) :: String.t()
  def default_format(value) when is_binary(value), do: value

  def default_format(value) do
    inspect(value, printable_limit: :infinity, limit: :infinity)
  end

  # Validation has already run, so this is the first event of every accepted
  # run. The loop neither streams nor consults a context policy yet, so the
  # payload reports neither.
  defp notify_started(config, tools) do
    Event.notify(config.on_event, %Event{
      type: :run_started,
      step: nil,
      data: %{
        resumed?: false,
        stream?: false,
        max_steps: config.max_steps,
        tools: tools |> Map.keys() |> Enum.sort(),
        context?: false
      }
    })
  end
end
