defmodule AgentCall.Example do
  @moduledoc """
  The README's example, compiled in `:dev` and `:test` so it cannot rot.

  `ask/1` builds the request and calls `AgentCall.run/3` with a `prompt:`
  policy, a wave size and a cancellation policy; `resume/2` finishes a paused
  run with the caller's approval or input and re-supplies both policies;
  `journal/2` writes checkpoints and pendings to a caller-owned `Journal` and
  stops safely when the store fails, while `journal/1` starts and stops its own
  store; `journal/3` takes that store and an injected client; `resume_journal/1`
  loads the latest checkpoint, resumes it with `AgentCall.resume_checkpoint/3`
  and re-supplies the journal observer; `resume_thread/3` loads a caller-owned
  `ThreadStore` snapshot, chooses
  `run/3`, `resume/3` or `resume_checkpoint/3`, forwards the caller's decision
  to `resume/3` and accepts an optional client; `thread/2` starts and stops the
  store it uses, takes the fresh thread's messages path and grants approval
  pauses until a non-approval outcome or its attempt limit; `thread/3` exposes
  that limit. `Research.research/1` is the README's agent tool, an ordinary
  `ToolCall` module that runs a complete inner agent with
  `AgentCall.AgentTool.run/4`; `Research.research/2` accepts an injected client
  and `Research.research/3` also takes extra inner options.
  The module is compiled, never invoked, so it makes no call on its own.
  """

  @thread_approval_limit 8

  defmodule DeepSeek do
    @moduledoc "The README's provider: DeepSeek over the OpenAI Chat codec."

    use LlmCall.Provider,
      base_url: "https://api.deepseek.com",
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
    the resume point after a completed tool turn; `latest_checkpoint/2` filters
    by `run_id`. Entries are capped at 1,000 in this example; a real adapter
    also owns retention, compaction and type queries.
    """

    @max_entries 1_000

    @type entry :: %{
            seq: pos_integer(),
            run_id: String.t(),
            type: :checkpoint | :pending | :result,
            payload: term()
          }

    @spec start_link() :: Agent.on_start()
    def start_link, do: Agent.start_link(fn -> %{seq: 0, entries: [], fail_next: :none} end)

    @doc """
    Makes the next append fail, optionally only for one record `type`.

    The example raises inside the store and the `rescue` in `run/3`'s observer
    sets the caller's flag, so a real store's failed write has a visible path.
    """
    @spec fail_next(pid(), atom()) :: :ok
    def fail_next(store, type \\ :any), do: Agent.update(store, &%{&1 | fail_next: type})

    @spec append(pid(), %{run_id: String.t(), type: atom(), payload: term()}) :: :ok
    def append(store, %{run_id: run_id, type: type, payload: payload}) do
      case Agent.get_and_update(store, &take(&1, type, %{run_id: run_id, payload: payload})) do
        :failed -> raise "journal store rejected the append"
        :ok -> :ok
      end
    end

    defp take(%{fail_next: fail_next} = state, type, record) do
      if fail_next in [:any, type] do
        {:failed, %{state | fail_next: :none}}
      else
        seq = state.seq + 1
        entry = %{seq: seq, run_id: record.run_id, type: type, payload: record.payload}
        {:ok, %{state | seq: seq, entries: Enum.take(state.entries ++ [entry], -@max_entries)}}
      end
    end

    @spec latest_checkpoint(pid(), String.t() | nil) :: entry() | nil
    def latest_checkpoint(store, run_id \\ nil) do
      store
      |> Agent.get(fn state -> state.entries end)
      |> Enum.reverse()
      |> Enum.find(fn entry ->
        entry.type == :checkpoint and (is_nil(run_id) or entry.run_id == run_id)
      end)
    end
  end

  defmodule ThreadStore do
    @moduledoc """
    The README's caller-owned thread store: a plain `Agent` implementing the
    `AgentCall.Thread` behaviour.

    This is caller code, not library code. `load/1` returns the snapshot and
    `append/2` stores the record; checkpoint and pause events project into the
    snapshot, so the next `load/1` can choose the resume path. A dead store
    returns `{:error, reason}` instead of exiting, and `fail_next/2` makes the
    next append fail so the caller's failure policy is visible. The example
    keeps at most 100 events; retention is otherwise the caller's job.
    """

    @behaviour AgentCall.Thread

    alias AgentCall.{Checkpoint, Event, Pending, Result}

    @max_events 100

    @doc "Starts the caller's thread store, empty."
    @spec start_link() :: Agent.on_start()
    def start_link do
      Agent.start_link(fn ->
        %{
          messages: [],
          checkpoint: nil,
          pending: nil,
          result: nil,
          events: [],
          fail_next: :none
        }
      end)
    end

    @doc """
    Makes the next append fail, optionally only for one record `kind`.

    `append/2` turns the store's raise into the behaviour's `{:error, reason}`
    shape, which is what `run/3`'s observer sees and flags.
    """
    @spec fail_next(Agent.agent(), :event | :checkpoint | :pending | :result | :any) :: :ok
    def fail_next(store, kind \\ :any), do: Agent.update(store, &%{&1 | fail_next: kind})

    @impl AgentCall.Thread
    @spec load(Agent.agent()) :: {:ok, AgentCall.Thread.snapshot()} | {:error, term()}
    def load(store) do
      {:ok, Agent.get(store, &snapshot/1)}
    rescue
      exception -> {:error, exception}
    catch
      :exit, reason -> {:error, reason}
    end

    @impl AgentCall.Thread
    @spec append(Agent.agent(), AgentCall.Thread.thread_record()) :: :ok | {:error, term()}
    def append(store, record) do
      case Agent.get_and_update(store, &take(&1, record)) do
        :failed -> raise "thread store rejected the append"
        :ok -> :ok
      end
    rescue
      exception -> {:error, exception}
    catch
      :exit, reason -> {:error, reason}
    end

    @doc "Seeds the thread's model-visible messages before its first run."
    @spec seed(Agent.agent(), [LlmCall.Message.t()]) :: :ok
    def seed(store, messages) when is_list(messages) do
      Agent.update(store, &%{&1 | messages: messages})
    end

    defp take(%{fail_next: kind} = state, record) do
      if kind in [:any, record_kind(record)] do
        {:failed, %{state | fail_next: :none}}
      else
        {:ok, put_record(state, record)}
      end
    end

    defp record_kind(%Checkpoint{}), do: :checkpoint
    defp record_kind(%Pending{}), do: :pending
    defp record_kind(%Result{}), do: :result
    defp record_kind(%Event{}), do: :event

    defp snapshot(state) do
      %{
        messages: state.messages,
        checkpoint: state.checkpoint,
        pending: state.pending,
        result: state.result
      }
    end

    defp put_record(state, %Checkpoint{transcript: messages} = checkpoint) do
      %{state | checkpoint: checkpoint, pending: nil, messages: messages}
    end

    defp put_record(state, %Pending{transcript: messages} = pending) do
      %{state | pending: pending, messages: messages}
    end

    defp put_record(state, %Result{transcript: messages} = result) do
      %{state | result: result, pending: nil, messages: messages}
    end

    defp put_record(state, %Event{} = event) do
      events = Enum.take(state.events ++ [event], -@max_events)

      %{state | events: events}
      |> project(event)
    end

    defp project(state, %Event{type: :checkpoint, data: %{checkpoint: checkpoint}}) do
      put_record(state, checkpoint)
    end

    defp project(state, %Event{type: type, data: %{pending: pending}})
         when type in [:approval_required, :input_required] do
      put_record(state, pending)
    end

    defp project(state, _event), do: state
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
    # The fixed `on_pending` callback returns decisions, not arbitrary errors,
    # so every reachable error is a tuple. `term()` would cover the helper's
    # callback-failure path but ToolCall's validator warns on it.
    @spec research(topic :: String.t()) :: {:ok, String.t()} | {:error, tuple()}
    def research(topic) when is_binary(topic) do
      client = DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY"))

      research(topic, client,
        on_event: &log_event/1,
        on_result: &AgentCall.Example.note_result/1
      )
    end

    @doc false
    @spec research(topic :: String.t(), client :: LlmCall.Client.t()) ::
            {:ok, String.t()} | {:error, tuple()}
    def research(topic, %LlmCall.Client{} = client) when is_binary(topic) do
      research(topic, client, [])
    end

    @doc false
    @spec research(topic :: String.t(), client :: LlmCall.Client.t(), keyword()) ::
            {:ok, String.t()} | {:error, tuple()}
    def research(topic, %LlmCall.Client{} = client, opts) when is_binary(topic) do
      request = %LlmCall.Request{
        model: "deepseek-chat",
        messages: [],
        tools: [AgentCall.Example.Weather]
      }

      AgentCall.AgentTool.run(
        client,
        request,
        "Research: " <> topic,
        opts
        |> Keyword.put_new(:max_steps, 4)
        |> Keyword.put_new(:on_pending, &AgentCall.Example.decide/1)
      )
    end

    defp log_event(event), do: IO.inspect(event.type)
  end

  @doc """
  Runs the loop for one question, as the README's complete example does.
  """
  @spec ask(String.t()) :: AgentCall.outcome()
  def ask(question) when is_binary(question) do
    client = DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY"))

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
    journal(question, store, DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY")))
  end

  @doc false
  @spec journal(String.t(), pid(), LlmCall.Client.t()) :: AgentCall.outcome()
  def journal(question, store, %LlmCall.Client{} = client) when is_binary(question) do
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
      DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY")),
      checkpoint,
      max_steps: 6,
      on_event: &journal_event(&1, store, failure),
      cancel_when: &journal_cancel(&1, failure)
    )
    |> journal_outcome(store)
  end

  @doc """
  Runs one question in a thread, starting and stopping the caller's store.

  `resume_thread/3` is the composable form: the caller keeps the store and
  passes it back with the decision when the thread pauses, or after another
  turn. The seeded request's `Weather` tool is approval-gated: the fresh
  thread's first run takes the messages path and pauses. This form grants
  approval pauses until the thread reaches a non-approval outcome or the
  example's approval-attempt limit (override it with the third argument).
  `thread/3` takes `(question, client, approval_limit)`; pass `nil` for the
  client to keep the default DeepSeek client.
  """
  @spec thread(String.t(), LlmCall.Client.t() | nil, non_neg_integer()) ::
          AgentCall.outcome() | {:error, {:thread_load, term()}}
  def thread(question, client \\ nil, approval_limit \\ @thread_approval_limit)
      when is_binary(question) do
    {:ok, store} = ThreadStore.start_link()

    try do
      :ok = ThreadStore.seed(store, [user(question)])

      resume_threads(store, client, approval_limit)
    after
      Agent.stop(store)
    end
  end

  defp resume_threads(store, client, remaining) do
    case resume_thread(store, [approval: :granted], client) do
      {:pending, %AgentCall.Pending{kind: :approval}} when remaining > 0 ->
        resume_threads(store, client, remaining - 1)

      outcome ->
        outcome
    end
  end

  @doc """
  Loads the caller's thread and runs the matching path.

  `decision` answers a pause and is forwarded only to `resume/3`: exactly one of
  `approval:` (`:granted` or `:denied`) for an `:approval` pause, or `input:`
  (`{:answer, term}` or `{:cancel, term}`) for an `:input` pause. It must match
  `Pending.kind`; `resume/3` refuses the wrong kind or no decision. A pending
  wins over a checkpoint: it is the live pause that must be answered, while the
  checkpoint is the last completed tool turn. Only messages means a fresh run.
  The observer writes every event to the caller's store and the terminal
  `Result` is appended after the outcome; the event stream and the result stay
  separate records.
  """
  @spec resume_thread(pid(), keyword(), LlmCall.Client.t() | nil) ::
          AgentCall.outcome() | {:error, {:thread_load, term()}}
  def resume_thread(store, decision \\ [], client \\ nil) do
    case ThreadStore.load(store) do
      {:ok, snapshot} -> run_thread(store, snapshot, decision, client)
      {:error, reason} -> {:error, {:thread_load, reason}}
    end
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
    client = DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY"))

    AgentCall.resume(
      client,
      pending,
      [on_event: &report/1, context: &fit/2, max_concurrency: 2, cancel_when: &cancel/1] ++
        decision
    )
  end

  # The observer runs in the loop's process; its return value is ignored.
  defp report(%AgentCall.Event{type: type}), do: IO.inspect(type)

  defp run_thread(store, snapshot, decision, client) do
    client = client || DeepSeek.client(api_key: System.fetch_env!("DEEPSEEK_API_KEY"))
    failure = :atomics.new(1, [])

    on_event = fn event -> thread_write(store, event, failure) end

    outcome =
      case snapshot do
        %{pending: %AgentCall.Pending{} = pending} ->
          AgentCall.resume(
            client,
            pending,
            [
              max_steps: 6,
              on_event: on_event,
              context: &thread_context/2,
              cancel_when: &thread_cancel(&1, failure)
            ] ++ decision
          )

        %{checkpoint: %AgentCall.Checkpoint{} = checkpoint} ->
          AgentCall.resume_checkpoint(client, checkpoint,
            max_steps: 6,
            on_event: on_event,
            context: &thread_context/2,
            cancel_when: &thread_cancel(&1, failure)
          )

        %{messages: messages} ->
          AgentCall.run(client, thread_request(messages),
            max_steps: 6,
            on_event: on_event,
            context: &thread_context/2,
            cancel_when: &thread_cancel(&1, failure)
          )
      end

    thread_outcome(outcome, store, failure)
  end

  # The event stream is appended as it happens; the store projects the
  # checkpoint and pending records into the snapshot. A failed write sets the
  # caller's flag, which `cancel_when:` turns into a safe stop at the next
  # boundary. The `{:error, reason}` branch is the behaviour's failure shape;
  # the catch also covers a store that raises, throws or exits.
  defp thread_write(store, record, failure) do
    case ThreadStore.append(store, record) do
      :ok -> :ok
      {:error, _reason} -> :atomics.put(failure, 1, 1)
    end
  rescue
    _exception -> :atomics.put(failure, 1, 1)
  catch
    :exit, _reason -> :atomics.put(failure, 1, 1)
    :throw, _value -> :atomics.put(failure, 1, 1)
  end

  defp thread_cancel(_info, failure) do
    if :atomics.get(failure, 1) == 1,
      do: {:cancel, :thread_store_failed},
      else: :cont
  end

  # A thread-aware context policy sees the loaded messages and decides what the
  # model sees; the library never trims or loads a thread implicitly.
  # Keep the recent tail only when it starts at a clean user turn. A tail that
  # begins with a tool result would omit the assistant call it answers.
  @doc false
  def thread_context(messages, _info), do: {:cont, safe_thread_tail(messages, 20)}

  defp safe_thread_tail(messages, limit) do
    tail = Enum.take(messages, -limit)

    case Enum.find_index(tail, &clean_user_turn?/1) do
      nil -> messages
      index -> Enum.drop(tail, index)
    end
  end

  defp clean_user_turn?(%LlmCall.Message{role: :user, content: content}) do
    not Enum.any?(content, &match?(%LlmCall.ToolResult{}, &1))
  end

  defp clean_user_turn?(_message), do: false

  # The terminal record is the caller's `Result`; the `:finished` event data is
  # not the full result. A failed result append cannot be cancelled: the run has
  # already finished. A pending arrives through its approval/input event, so the
  # observer above already persisted it.
  defp thread_outcome({status, %AgentCall.Result{} = result}, store, failure)
       when status in [:ok, :exhausted] do
    thread_write(store, result, failure)
    {status, result}
  end

  defp thread_outcome(outcome, _store, _failure), do: outcome

  defp thread_request(messages) do
    %LlmCall.Request{model: "deepseek-chat", messages: messages, tools: [Weather]}
  end

  defp user(text) do
    %LlmCall.Message{role: :user, content: [%LlmCall.Content.Text{text: text}]}
  end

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
  # stop. The length test is bounded: dropping the first 20 and asking whether
  # anything remains answers "more than 20" without walking the whole transcript.
  defp fit(messages, _info) do
    if Enum.drop(messages, 20) == [] do
      {:cont, messages}
    else
      {:stop, :too_many_messages}
    end
  end

  defp request(question, tools) do
    %LlmCall.Request{
      model: "deepseek-chat",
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
  # not the full result. It is wrapped in the versioned envelope like a
  # checkpoint or pending, so the journal reloads it as a `%Result{}`.
  defp journal_outcome({status, %AgentCall.Result{} = result}, store)
       when status in [:ok, :exhausted] do
    try do
      Journal.append(store, %{
        run_id: result.run_id,
        type: :result,
        payload: AgentCall.Checkpoint.dump(result)
      })

      {status, result}
    rescue
      _ -> {status, result}
    catch
      _, _ -> {status, result}
    end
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
