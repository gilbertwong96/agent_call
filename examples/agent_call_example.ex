defmodule AgentCall.Example do
  @moduledoc """
  The README's example, compiled in `:dev` and `:test` so it cannot rot.

  `ask/1` builds the request and calls `AgentCall.run/3`; `resume/2` finishes a
  paused run. The module is compiled, never invoked, so it makes no call on its
  own.
  """

  defmodule OpenAI do
    @moduledoc "The README's provider: OpenAI Chat over the canonical IR."

    use LlmCall.Provider,
      base_url: "https://api.openai.com",
      auth: :bearer,
      codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
  end

  defmodule Approval do
    @moduledoc "The README's approval policy: every call needs a human."

    @behaviour ToolCall.Approval

    @impl true
    def check(_tool, _args, _context), do: {:required, :human}
  end

  defmodule Weather do
    @moduledoc "The README's tool: `@doc` and `@spec` are the schema, and approval pauses it."

    use ToolCall, approval: AgentCall.Example.Approval

    @doc """
    Get the forecast for a city.

    ## Parameters
      * `city` - city name
    """
    @spec get_weather(city :: String.t()) :: {:ok, %{city: String.t(), temp: float()}}
    def get_weather(city), do: {:ok, %{city: city, temp: 21.5}}
  end

  @doc """
  Runs the loop for one question, as the README's complete example does.
  """
  @spec ask(String.t()) :: AgentCall.outcome()
  def ask(question) when is_binary(question) do
    client = OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

    request = %LlmCall.Request{
      model: "gpt-4o",
      messages: [
        %LlmCall.Message{
          role: :user,
          content: [%LlmCall.Content.Text{text: question}]
        }
      ],
      tools: [Weather]
    }

    AgentCall.run(client, request,
      max_steps: 6,
      on_event: &report/1,
      context: &fit/2
    )
  end

  @doc """
  Re-dispatches a paused call with the caller's decision.
  """
  @spec resume(AgentCall.Pending.t(), :granted | :denied) :: AgentCall.outcome()
  def resume(%AgentCall.Pending{} = pending, decision) when decision in [:granted, :denied] do
    client = OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

    AgentCall.resume(client, pending,
      approval: decision,
      on_event: &report/1,
      context: &fit/2
    )
  end

  # The observer runs in the loop's process; its return value is ignored.
  defp report(%AgentCall.Event{type: type}), do: IO.inspect(type)

  # The policy runs before every request and may pass through, compact or stop.
  defp fit(messages, _info) do
    if length(messages) > 20 do
      {:stop, :too_many_messages}
    else
      {:cont, messages}
    end
  end
end
