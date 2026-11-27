defmodule AgentCall.ThreadStore do
  @moduledoc """
  A test-only, caller-owned thread store.

  This is the caller's adapter, not library code: a plain `Agent` the test
  starts and the caller's `on_event:` writes through. The library never starts,
  owns, loads or appends a thread.

  `load/1` derives the snapshot from the records `append/2` has stored: the
  latest checkpoint, pending or result supplies the messages and replaces its
  own field. Events are kept in append order and do not change the snapshot.
  `fail_next/1` makes the next append raise, as a caller's store would when its
  write fails; the caller catches it in its observer and sets its own flag.
  """

  @behaviour AgentCall.Thread

  alias AgentCall.{Checkpoint, Event, Pending, Result}

  @type state :: %{
          messages: [LlmCall.Message.t()],
          checkpoint: Checkpoint.t() | nil,
          pending: Pending.t() | nil,
          result: Result.t() | nil,
          events: [Event.t()],
          fail_next?: boolean()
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
        fail_next?: false
      }
    end)
  end

  @impl AgentCall.Thread
  @spec load(Agent.agent()) :: {:ok, AgentCall.Thread.snapshot()}
  def load(store) do
    {:ok, Agent.get(store, &snapshot/1)}
  end

  @impl AgentCall.Thread
  @spec append(Agent.agent(), AgentCall.Thread.thread_record()) :: :ok
  def append(store, record) do
    case Agent.get_and_update(store, &take(&1, record)) do
      :ok -> :ok
      :failed -> raise "thread store rejected the append"
    end
  end

  @doc "Returns the event records appended to the thread, in order."
  @spec events(Agent.agent()) :: [Event.t()]
  def events(store), do: Agent.get(store, & &1.events)

  @doc "Makes the next append raise."
  @spec fail_next(Agent.agent()) :: :ok
  def fail_next(store), do: Agent.update(store, &%{&1 | fail_next?: true})

  defp snapshot(state) do
    %{
      messages: state.messages,
      checkpoint: state.checkpoint,
      pending: state.pending,
      result: state.result
    }
  end

  defp take(%{fail_next?: true} = state, _record) do
    {:failed, %{state | fail_next?: false}}
  end

  defp take(state, record), do: {:ok, put_record(state, record)}

  defp put_record(state, %Checkpoint{transcript: messages} = checkpoint) do
    %{state | checkpoint: checkpoint, messages: messages}
  end

  defp put_record(state, %Pending{transcript: messages} = pending) do
    %{state | pending: pending, messages: messages}
  end

  defp put_record(state, %Result{transcript: messages} = result) do
    %{state | result: result, messages: messages}
  end

  defp put_record(state, %Event{} = event) do
    %{state | events: state.events ++ [event]}
  end
end
