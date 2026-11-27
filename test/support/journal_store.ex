defmodule AgentCall.JournalStore do
  @moduledoc """
  A test-only, caller-owned journal store.

  This is the caller's adapter, not library code: a plain `Agent` the test
  starts, the `on_event:` callback writes through, and a caller flag records a
  failed write. The library never starts, owns or writes it.

  A record is `%{run_id: run_id, type: type, payload: payload}`; `append/2`
  assigns the journal's next sequence number. `latest/1` returns the last
  record, and `fail_next/1` makes the next append raise, as a caller's store
  would when its write fails.
  """

  @type journal_record :: %{
          run_id: String.t(),
          type: :checkpoint | :pending | :result,
          payload: term()
        }

  @type entry :: %{
          seq: pos_integer(),
          run_id: String.t(),
          type: :checkpoint | :pending | :result,
          payload: term()
        }

  @type state :: %{seq: non_neg_integer(), entries: [entry()], fail_next?: boolean()}

  @doc "Starts the caller's journal."
  @spec start_link() :: Agent.on_start()
  def start_link, do: Agent.start_link(fn -> %{seq: 0, entries: [], fail_next?: false} end)

  @doc "Appends a record, assigning the next sequence number."
  @spec append(pid(), journal_record()) :: :ok
  def append(store, %{run_id: _run_id, type: _type, payload: _payload} = record) do
    case Agent.get_and_update(store, &take(&1, record)) do
      :ok -> :ok
      :failed -> raise "journal store rejected the append"
    end
  end

  @doc "Returns the latest record, or nil when the journal is empty."
  @spec latest(pid()) :: entry() | nil
  def latest(store), do: Agent.get(store, fn state -> List.last(state.entries) end)

  @doc "Makes the next append fail."
  @spec fail_next(pid()) :: :ok
  def fail_next(store), do: Agent.update(store, &%{&1 | fail_next?: true})

  defp take(%{fail_next?: true} = state, _record) do
    {:failed, %{state | fail_next?: false}}
  end

  defp take(state, record) do
    seq = state.seq + 1
    {:ok, %{state | seq: seq, entries: state.entries ++ [Map.put(record, :seq, seq)]}}
  end
end
