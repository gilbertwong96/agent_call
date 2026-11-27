defmodule AgentCall.ThreadStore do
  @moduledoc """
  A test-only, caller-owned thread store.

  This is the caller's adapter, not library code: a plain `Agent` the test
  starts and the caller's `on_event:` writes through. The library never starts,
  owns, loads or appends a thread.

  `load/1` derives the snapshot from the records `append/2` has stored: the
  latest checkpoint, pending or result supplies the messages and replaces its
  own field. `seed/2` sets the model-visible messages of a thread with no
  records yet.

  Events are kept in append order. The `:checkpoint`, `:approval_required` and
  `:input_required` events project the record they carry into the snapshot, so
  a caller whose `on_event:` writes every event keeps the snapshot current. A
  checkpoint or terminal result clears the pending it answered; the event
  stream still holds the pause. `fail_next/1` makes the next append raise and
  `reject_next/1` makes it return the behaviour's `{:error, term}` shape, as a
  caller's store may on a failed write; the caller catches either in its
  observer and sets its own flag.
  """

  @behaviour AgentCall.Thread

  alias AgentCall.{Checkpoint, Event, Pending, Result}

  @type state :: %{
          messages: [LlmCall.Message.t()],
          checkpoint: Checkpoint.t() | nil,
          pending: Pending.t() | nil,
          result: Result.t() | nil,
          events: [Event.t()],
          fail_next?: boolean(),
          reject_next?: boolean()
        }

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
        fail_next?: false,
        reject_next?: false
      }
    end)
  end

  @impl AgentCall.Thread
  @spec load(Agent.agent()) :: {:ok, AgentCall.Thread.snapshot()}
  def load(store) do
    {:ok, Agent.get(store, &snapshot/1)}
  end

  @impl AgentCall.Thread
  @spec append(Agent.agent(), AgentCall.Thread.thread_record()) :: :ok | {:error, term()}
  def append(store, record) do
    case Agent.get_and_update(store, &take(&1, record)) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      :failed -> raise "thread store rejected the append"
    end
  end

  @doc "Seeds the thread's model-visible messages."
  @spec seed(Agent.agent(), [LlmCall.Message.t()]) :: :ok
  def seed(store, messages) when is_list(messages) do
    Agent.update(store, &%{&1 | messages: messages})
  end

  @doc "Returns the event records appended to the thread, in order."
  @spec events(Agent.agent()) :: [Event.t()]
  def events(store), do: Agent.get(store, & &1.events)

  @doc "Makes the next append raise."
  @spec fail_next(Agent.agent()) :: :ok
  def fail_next(store), do: Agent.update(store, &%{&1 | fail_next?: true})

  @doc "Makes the next append return `{:error, :store_rejected}`."
  @spec reject_next(Agent.agent()) :: :ok
  def reject_next(store), do: Agent.update(store, &%{&1 | reject_next?: true})

  @spec snapshot(state()) :: AgentCall.Thread.snapshot()
  defp snapshot(state) do
    %{
      messages: state.messages,
      checkpoint: state.checkpoint,
      pending: state.pending,
      result: state.result
    }
  end

  defp take(%{reject_next?: true} = state, _record) do
    {{:error, :store_rejected}, %{state | reject_next?: false}}
  end

  defp take(%{fail_next?: true} = state, _record) do
    {:failed, %{state | fail_next?: false}}
  end

  defp take(state, record), do: {:ok, put_record(state, record)}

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
    %{state | events: state.events ++ [event]}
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
