# AgentCall

Run the tool loop `llm_call` leaves to the caller. `AgentCall` sends the request,
runs the tool calls the model asks for with `tool_call`, appends their results,
and repeats until the model asks for no more tools or `max_steps:` is spent. It is
two functions over data: no process, no store, no application config, no global
state.

## Installation

```elixir
def deps do
  [{:agent_call, "~> 0.1.0"}]
end
```

Requires Elixir 1.18+. Runtime dependencies are `llm_call` and `tool_call`.

## Usage

`run/3` takes an `LlmCall` client, a canonical request and options. `request.tools`
is the only tool list: the tools the model may call are the tools this loop runs.

```elixir
defmodule MyApp.Approval do
  @moduledoc false

  @behaviour ToolCall.Approval

  @impl true
  def check(_tool, _args, _context), do: {:required, :human}
end

defmodule MyApp.Weather do
  use ToolCall, approval: MyApp.Approval

  @doc """
  Get the forecast for a city.

  ## Parameters
    * `city` - city name
  """
  @spec get_weather(city :: String.t()) :: {:ok, %{city: String.t(), temp: float()}}
  def get_weather(city), do: {:ok, %{city: city, temp: 21.5}}
end

defmodule MyApp.OpenAI do
  use LlmCall.Provider,
    base_url: "https://api.openai.com",
    auth: :bearer,
    codecs: [chat: LlmCall.Dialect.OpenAI.Chat]
end

defmodule MyApp.Assistant do
  def ask(question) do
    client = MyApp.OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

    request = %LlmCall.Request{
      model: "gpt-4o",
      messages: [
        %LlmCall.Message{
          role: :user,
          content: [%LlmCall.Content.Text{text: question}]
        }
      ],
      tools: [MyApp.Weather]
    }

    AgentCall.run(client, request, max_steps: 6)
  end
end
```

The example is compiled in `:dev` and `:test` in
[`examples/agent_call_example.ex`](https://github.com/gilbertwong96/agent_call/blob/main/examples/agent_call_example.ex),
so it cannot rot; it makes no call on its own.

`run/3` and `resume/3` end in one of four outcomes:

| Outcome | Meaning |
| --- | --- |
| `{:ok, result}` | The model asked for no more tools. `result.stop_reason` still reports the provider's finish, for example `:max_tokens` or `:content_filter`. |
| `{:exhausted, result}` | The run did not finish normally: `result.halt_reason` is `:budget` or `{:context, reason}`, and `result.transcript` holds what the model asked for. |
| `{:pending, pending}` | A tool call needs approval. `pending` is data: store it and resume later. |
| `{:error, error}` | The run failed. `error.kind` is `:configuration`, `:llm` or `:tool`; an `:llm` error carries the `%LlmCall.Error{}` in `cause`. |

### Approval

Approval is `tool_call`'s policy. A tool that declares one
(`use ToolCall, approval: MyApp.Approval`) can pause the run: `run/3` returns a
`%AgentCall.Pending{}` before the call is invoked. `resume/3` re-dispatches that
call with the decision, runs the rest of the turn in call order, and sends one
user turn of results:

```elixir
client = MyApp.OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))
{:pending, pending} = MyApp.Assistant.ask("Weather in Oslo?")

# Persist `pending`, ask the human, then resume in a later request:
{:ok, result} = AgentCall.resume(client, pending, approval: :granted)
```

A denial (`approval: :denied`) becomes an `is_error` result the model reads, not
an abort. `Pending` is serializable, and `resume/3` takes the same options as
`run/3`.

### Events

`on_event:` observes a run without changing it. The function runs synchronously
in the loop's process, its return value is ignored, and a raise, throw or exit
in it is caught. Events cover run, context, step, tool, approval and delta
boundaries; `:run_started` is first and `:finished` is last.

```elixir
AgentCall.run(client, request, on_event: fn event -> IO.inspect(event.type) end)
```

With `stream: true`, each turn is read through `LlmCall.stream/3` and assembled
internally; `:text_delta` and `:thinking_delta` report text as it arrives. Text
and thinking keep provider order; tool calls are appended after them in index
order, so a turn that interleaves calls between those parts has a different part
order from `complete/3`. The outcome keeps its four shapes; `response.id`,
`response.model` and `response.raw` are `nil` because a stream does not carry
them.

### Context

`context:` runs before every request, after the step-budget check. It may pass the
transcript through, replace it with a compacted list, or stop the run:

```elixir
AgentCall.run(client, request,
  context: fn messages, info ->
    if length(messages) > 20 do
      {:stop, {:too_many_messages, info.step}}
    else
      {:cont, messages}
    end
  end
)
```

A stop returns `{:exhausted, result}` with `halt_reason: {:context, reason}` and
makes no request. `Result.transcript` is the context the model actually saw; the
event stream is the full history.

## Non-goals

Not a framework, an orchestration runtime, a conversation store, a provider layer,
a retry policy, a tool framework, a streaming API or an event bus. Approvals,
audits and timeouts stay in `tool_call`; protocol, transport, codecs and JSON stay
in `llm_call`; schema derivation stays in `tool_call`. Retry, persistence and
provider routing are caller policy.

## Documentation

[`docs/design.md`](docs/design.md) is the contract,
[`docs/roadmap.md`](docs/roadmap.md) is the plan, and
[`CHANGELOG.md`](CHANGELOG.md) records releases.

## License

MIT
