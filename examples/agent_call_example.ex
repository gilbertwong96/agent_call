defmodule AgentCall.Example do
  @moduledoc """
  The README's example, compiled in `:dev` and `:test` so it cannot rot.

  `ask/1` builds the request and calls `AgentCall.run/3` with a `prompt:`
  policy, a wave size and a cancellation policy; `resume/2` finishes a paused
  run with the caller's approval or input and re-supplies both policies;
  `journal/2` writes checkpoints and pendings to a caller-owned `Journal` and
  stops safely when the store fails, while `journal/1` starts and stops its own
  store; `resume_journal/1` loads the latest checkpoint, resumes it with
  `AgentCall.resume_checkpoint/3` and re-supplies the journal observer;
  `Research.research/1` is the README's agent tool, an ordinary `ToolCall`
  module that runs a complete inner agent with `AgentCall.AgentTool.run/4`.
  The module is compiled, never invoked, so it makes no call on its own.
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

  defmodule Journal do
    @moduledoc """
    The README's caller-owned journal: a plain `Agent` the caller starts and
    writes from `on_event:`.

    The library never starts, owns or writes it. `latest_checkpoint/1` returns
    the resume point after a completed tool turn; a real adapter also queries by
    `run_id`, type and retention policy.
    """

    @type entry :: %{
            seq: pos_integer(),
            run_id: String.t(),
            type: :checkpoint | :pending | :result,
            payload: term()
          }

    @spec start_link() :: Agent.on_start()
    def start_link, do: Agent.start_link(fn -> %{seq: 0, entries: []} end)

    @spec append(pid(), %{run_id: String.t(), type: atom(), payload: term()}) :: :ok
    def append(store, %{run_id: run_id, type: type, payload: payload}) do
      Agent.update(store, fn state ->
        seq = state.seq + 1

        %{
          state
          | seq: seq,
            entries: state.entries ++ [%{seq: seq, run_id: run_id, type: type, payload: payload}]
        }
      end)
    end

    @spec latest_checkpoint(pid()) :: entry() | nil
    def latest_checkpoint(store) do
      store
      |> Agent.get(fn state -> state.entries end)
      |> Enum.reverse()
      |> Enum.find(&(&1.type == :checkpoint))
    end
  end

  defmodule Research do
    @moduledoc """
    The README's agent tool: an ordinary `ToolCall` module whose function runs a
    complete inner agent with `AgentCall.AgentTool.run/4`.

    The inner request keeps `Weather` and its approval policy; `decide/1`
    grants the inner pause, so the outer model receives only the inner final
    text.
    """

    use ToolCall

    @doc """
    Research a topic with a sub-agent.

    ## Parameters
      * `topic` - the topic to research
    """
    @spec research(topic :: String.t()) :: {:ok, String.t()} | {:error, tuple()}
    def research(topic) when is_binary(topic) do
      client = AgentCall.Example.OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

      request = %LlmCall.Request{
        model: "gpt-4o",
        messages: [],
        tools: [AgentCall.Example.Weather]
      }

      AgentCall.AgentTool.run(client, request, "Research: " <> topic,
        max_steps: 4,
        on_pending: &AgentCall.Example.decide/1,
        on_event: fn event -> IO.inspect(event.type) end,
        on_result: &AgentCall.Example.note_result/1
      )
    end
  end

  @doc """
  Runs the loop for one question, as the README's complete example does.
  """
  @spec ask(String.t()) :: AgentCall.outcome()
  def ask(question) when is_binary(question) do
    client = OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))

    AgentCall.run(client, request(question, [Weather, AskUser]),
      max_steps: 6,
      max_concurrency: 2,
      cancel_when: &cancel/1,
      prompt: &prompt/1,
      on_event: &report/1,
      context: &fit/2
    )
  end

  @doc """
  Runs one question with a journal the example starts and stops.

  `journal/2` is the composable form: the caller keeps the store and passes it
  to `resume_journal/1`.
  """
  @spec journal(String.t()) :: AgentCall.outcome()
  def journal(question) when is_binary(question) do
    {:ok, store} = Journal.start_link()

    try do
      journal(question, store)
    after
      Agent.stop(store)
    end
  end

  @doc """
  Runs one question with the caller's journal.

  The observer appends checkpoints and pendings; a failed append sets a caller
  flag that `cancel_when:` turns into a safe stop. The terminal `Result` is the
  caller's record, not the `:finished` event data. A failed pending append has
  no next boundary to cancel at: the run already returns that `Pending`, so the
  caller must persist or retry it before dropping it.
  """
  @spec journal(String.t(), pid()) :: AgentCall.outcome()
  def journal(question, store) when is_binary(question) do
    client = OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY"))
    failure = :atomics.new(1, [])

    AgentCall.run(client, request(question, [Weather]),
      max_steps: 6,
      tool_opts: [approval: :granted],
      on_event: &journal_event(&1, store, failure),
      cancel_when: &journal_cancel(&1, failure)
    )
    |> journal_outcome(store)
  end

  @doc """
  Loads the latest checkpoint from the caller's journal and resumes it.

  The resumed run re-supplies the journal observer, so its completed tool turns
  are appended to the same store.
  """
  @spec resume_journal(pid()) :: AgentCall.outcome()
  def resume_journal(store) do
    %{payload: binary} = Journal.latest_checkpoint(store)
    {:ok, checkpoint} = AgentCall.Checkpoint.load(binary)
    failure = :atomics.new(1, [])

    AgentCall.resume_checkpoint(
      OpenAI.client(api_key: System.fetch_env!("OPENAI_API_KEY")),
      checkpoint,
      max_steps: 6,
      on_event: &journal_event(&1, store, failure),
      cancel_when: &journal_cancel(&1, failure)
    )
    |> journal_outcome(store)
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

  defp request(question, tools) do
    %LlmCall.Request{
      model: "gpt-4o",
      messages: [
        %LlmCall.Message{
          role: :user,
          content: [%LlmCall.Content.Text{text: question}]
        }
      ],
      tools: tools
    }
  end

  # A checkpoint or pending store write, appended by the caller's observer. A
  # raise, throw or exit is caught here so the caller's flag can stop the run;
  # the library's observer guard would otherwise swallow it. A failed pending
  # append cannot be cancelled: the run already returns that Pending.
  defp journal_event(
         %AgentCall.Event{type: :checkpoint, data: %{checkpoint: checkpoint}},
         store,
         failure
       ) do
    journal_write(store, :checkpoint, checkpoint, failure)
  end

  defp journal_event(
         %AgentCall.Event{type: type, data: %{pending: pending}},
         store,
         failure
       )
       when type in [:approval_required, :input_required] do
    journal_write(store, :pending, pending, failure)
  end

  defp journal_event(_event, _store, _failure), do: :ok

  defp journal_write(store, type, record, failure) do
    try do
      Journal.append(store, %{
        run_id: record.run_id,
        type: type,
        payload: AgentCall.Checkpoint.dump(record)
      })
    rescue
      _exception -> :atomics.put(failure, 1, 1)
    catch
      :exit, _reason -> :atomics.put(failure, 1, 1)
      :throw, _value -> :atomics.put(failure, 1, 1)
    end
  end

  defp journal_cancel(_info, failure) do
    if :atomics.get(failure, 1) == 1,
      do: {:cancel, :checkpoint_store_failed},
      else: :cont
  end

  # The terminal record is the caller's `Result`; the `:finished` event data is
  # not the full result.
  defp journal_outcome({status, %AgentCall.Result{} = result}, store)
       when status in [:ok, :exhausted] do
    Journal.append(store, %{run_id: result.run_id, type: :result, payload: result})
    {status, result}
  end

  defp journal_outcome(outcome, _store), do: outcome

  @doc false
  @spec decide(AgentCall.Pending.t()) :: AgentCall.AgentTool.pending_decision()
  def decide(%AgentCall.Pending{kind: :approval}), do: {:approval, :granted}
  def decide(%AgentCall.Pending{kind: :input}), do: {:input, {:cancel, :not_supported}}

  @doc false
  @spec note_result(AgentCall.Result.t()) :: :ok
  def note_result(%AgentCall.Result{run_id: run_id}) do
    IO.inspect(run_id)
    :ok
  end
end
