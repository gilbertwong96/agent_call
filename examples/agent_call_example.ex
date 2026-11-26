defmodule AgentCall.Example do
  @moduledoc """
  The README's example, compiled in `:dev` and `:test` so it cannot rot.

  `ask/1` builds the request and calls `AgentCall.run/3` with a `prompt:`
  policy, a wave size and a cancellation policy; `resume/2` finishes a paused
  run with the caller's approval or input and re-supplies both policies. The
  module is compiled, never invoked, so it makes no call on its own.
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

  defmodule AskUser do
    @moduledoc """
    The README's marked input module: every tool it declares pauses inside
    `AgentCall` instead of running.
    """

    use AgentCall.Input

    @doc """
    Ask the user to choose an environment.

    ## Parameters
      * `question` - the question to show
    """
    @spec choose(question :: String.t()) :: {:ok, String.t()}
    def choose(question), do: {:ok, question}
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
      tools: [Weather, AskUser]
    }

    AgentCall.run(client, request,
      max_steps: 6,
      max_concurrency: 2,
      cancel_when: &cancel/1,
      prompt: &prompt/1,
      on_event: &report/1,
      context: &fit/2
    )
  end

  @doc """
  Finishes a pause with the caller's decision: approval or input.
  """
  @spec resume(
          AgentCall.Pending.t(),
          :granted | :denied | {:answer, term()} | {:cancel, term()}
        ) :: AgentCall.outcome()
  def resume(%AgentCall.Pending{} = pending, :granted),
    do: resume_with(pending, approval: :granted)

  def resume(%AgentCall.Pending{} = pending, :denied),
    do: resume_with(pending, approval: :denied)

  def resume(%AgentCall.Pending{} = pending, {:answer, value}),
    do: resume_with(pending, input: {:answer, value})

  def resume(%AgentCall.Pending{} = pending, {:cancel, reason}),
    do: resume_with(pending, input: {:cancel, reason})

  defp resume_with(pending, decision) do
    client = OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

    AgentCall.resume(
      client,
      pending,
      [on_event: &report/1, context: &fit/2, max_concurrency: 2, cancel_when: &cancel/1] ++
        decision
    )
  end

  # The observer runs in the loop's process; its return value is ignored.
  defp report(%AgentCall.Event{type: type}), do: IO.inspect(type)

  # The cancel policy runs before a model turn and before a tool batch. This
  # example never cancels; `{:cancel, reason}` would end with
  # `halt_reason: {:cancelled, reason}`.
  defp cancel(_info), do: :cont

  # The policy runs before each model turn and each tool call. `:cont`
  # continues; `{:ask, payload}` pauses for input, and the answer is re-supplied
  # on resume.
  defp prompt(info) do
    case info.phase do
      {:tool, %LlmCall.ToolCall{name: "get_weather"}} -> {:ask, %{question: "Which city?"}}
      _phase -> :cont
    end
  end

  # The context policy runs before every request and may pass through, compact or
  # stop.
  defp fit(messages, _info) do
    if length(messages) > 20 do
      {:stop, :too_many_messages}
    else
      {:cont, messages}
    end
  end
end
