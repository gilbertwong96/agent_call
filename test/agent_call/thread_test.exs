defmodule AgentCall.ThreadTest do
  @moduledoc """
  The caller-owned thread contract of design §26.2.

  `AgentCall.Thread` is a behaviour only: two callbacks, the `snapshot` and
  `thread_record` types, and no implementation, store or process. The test
  adapter is the caller's store; it derives the snapshot from the records it was
  given.
  """

  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Event, Pending, Result, ThreadStore}
  alias LlmCall.{Content, Message}

  test "AgentCall.Thread is a behaviour with load/1 and append/2, not an implementation" do
    assert Code.ensure_loaded?(AgentCall.Thread)
    assert {:load, 1} in AgentCall.Thread.behaviour_info(:callbacks)
    assert {:append, 2} in AgentCall.Thread.behaviour_info(:callbacks)
    refute function_exported?(AgentCall.Thread, :load, 1)
    refute function_exported?(AgentCall.Thread, :append, 2)
  end

  test "AgentCall.Thread defines the thread_id, thread_record and snapshot types" do
    assert {:ok, types} = Code.Typespec.fetch_types(AgentCall.Thread)

    type_names = Enum.map(types, fn {kind, {name, _spec, _args}} -> {kind, name} end)
    assert {:type, :thread_id} in type_names
    assert {:type, :thread_record} in type_names
    assert {:type, :snapshot} in type_names
    refute {:type, :record} in type_names

    # `thread_record` is the four-record union, not a widening to `term()`.
    assert {:type, {:thread_record, {:type, _location, :union, members}, []}} =
             Enum.find(types, fn {_kind, {name, _spec, _args}} -> name == :thread_record end)

    assert Enum.map(members, fn {:remote_type, _, [{:atom, _, module}, {:atom, _, :t}, []]} ->
             module
           end) == [Checkpoint, Pending, Result, Event]
  end

  test "the test adapter implements both callbacks" do
    assert Code.ensure_loaded?(ThreadStore)
    assert ThreadStore.__info__(:attributes)[:behaviour] == [AgentCall.Thread]
    assert function_exported?(ThreadStore, :load, 1)
    assert function_exported?(ThreadStore, :append, 2)
  end

  test "load/1 returns the empty snapshot for an empty thread" do
    {:ok, store} = ThreadStore.start_link()

    assert ThreadStore.load(store) ==
             {:ok, %{messages: [], checkpoint: nil, pending: nil, result: nil}}
  end

  test "append/2 stores a checkpoint and load/1 returns it with its messages" do
    messages = [message("count one")]
    checkpoint = %Checkpoint{run_id: "run_checkpoint", transcript: messages, steps: 1}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.append(store, checkpoint)

    assert ThreadStore.load(store) ==
             {:ok, %{messages: messages, checkpoint: checkpoint, pending: nil, result: nil}}
  end

  test "append/2 stores a pending and load/1 returns it with its messages" do
    messages = [message("pause here")]
    pending = %Pending{kind: :approval, run_id: "run_pending", transcript: messages}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.append(store, pending)

    assert ThreadStore.load(store) ==
             {:ok, %{messages: messages, checkpoint: nil, pending: pending, result: nil}}
  end

  test "append/2 stores a result and load/1 returns it with its messages" do
    messages = [message("done", :assistant)]
    result = %Result{run_id: "run_result", transcript: messages}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.append(store, result)

    assert ThreadStore.load(store) ==
             {:ok, %{messages: messages, checkpoint: nil, pending: nil, result: result}}
  end

  test "append/2 stores an event the snapshot does not project" do
    messages = [message("count one")]
    checkpoint = %Checkpoint{run_id: "run_event", transcript: messages, steps: 1}
    event = %Event{type: :step_started, step: 2, run_id: "run_event"}

    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.append(store, checkpoint)
    assert :ok = ThreadStore.append(store, event)

    assert ThreadStore.events(store) == [event]

    assert ThreadStore.load(store) ==
             {:ok, %{messages: messages, checkpoint: checkpoint, pending: nil, result: nil}}
  end

  test "a completed turn and a live pause load together, and a result answers the pause" do
    messages = [message("hello"), message("hi", :assistant)]
    checkpoint = %Checkpoint{run_id: "run_populated", transcript: messages, steps: 2}
    pending = %Pending{kind: :input, run_id: "run_populated", transcript: messages}
    result = %Result{run_id: "run_populated", transcript: messages}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.append(store, checkpoint)
    assert :ok = ThreadStore.append(store, pending)

    assert ThreadStore.load(store) ==
             {:ok,
              %{
                messages: messages,
                checkpoint: checkpoint,
                pending: pending,
                result: nil
              }}

    # The terminal result answers the live pause; the checkpoint stays the last
    # completed turn.
    assert :ok = ThreadStore.append(store, result)

    assert ThreadStore.load(store) ==
             {:ok,
              %{
                messages: messages,
                checkpoint: checkpoint,
                pending: nil,
                result: result
              }}
  end

  test "fail_next/1 makes the next append raise, and only the next append" do
    event = %Event{type: :step_started, step: 1, run_id: "run_failure"}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.fail_next(store)

    assert_raise RuntimeError, "thread store rejected the append", fn ->
      ThreadStore.append(store, event)
    end

    assert :ok = ThreadStore.append(store, event)
    assert ThreadStore.events(store) == [event]
  end

  test "reject_next/1 returns the behaviour's error tuple, and only once" do
    event = %Event{type: :step_started, step: 1, run_id: "run_rejected"}
    {:ok, store} = ThreadStore.start_link()

    assert :ok = ThreadStore.reject_next(store)
    assert ThreadStore.append(store, event) == {:error, :store_rejected}

    assert :ok = ThreadStore.append(store, event)
    assert ThreadStore.events(store) == [event]
  end

  defp message(text, role \\ :user) do
    %Message{role: role, content: [%Content.Text{text: text}]}
  end
end
