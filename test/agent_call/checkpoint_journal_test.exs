defmodule AgentCall.CheckpointJournalTest do
  @moduledoc """
  The caller-owned journal of design §25.6.

  The journal is the caller's append-only log: `on_event:` writes
  `AgentCall.Checkpoint.dump/1` records, the caller appends the terminal
  `%AgentCall.Result{}` it receives wrapped by `AgentCall.Checkpoint.dump/1`,
  and a failed store write sets the caller's flag so its `cancel_when:` policy
  stops the run at the next safe boundary. The library owns no store and adds
  no journal callback.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Checkpoint,
    Event,
    Fixtures,
    JournalStore,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Content, Message, Request}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a completed tool turn is journaled and the latest checkpoint resumes without a re-run" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_text("done"))
    ])

    failures = :atomics.new(1, [])
    {:ok, store} = JournalStore.start_link()

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               run_id: "run_journal",
               on_event: journal_observer(store, failures)
             )

    assert TestTools.Counter.calls() == 1
    assert :atomics.get(failures, 1) == 0

    assert %{seq: 1, run_id: "run_journal", type: :checkpoint, payload: binary} =
             JournalStore.latest(store)

    assert {:ok, %Checkpoint{} = checkpoint} = Checkpoint.load(binary)
    assert checkpoint.run_id == "run_journal"
    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1

    # The terminal record is the caller's `Result`, not the `:finished` event
    # data, wrapped in the versioned envelope.
    :ok =
      JournalStore.append(store, %{
        run_id: result.run_id,
        type: :result,
        payload: Checkpoint.dump(result)
      })

    assert %{seq: 2, type: :result, payload: binary} = JournalStore.latest(store)
    assert {:ok, %Result{} = loaded} = Checkpoint.load(binary)
    assert loaded == result

    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{} = resumed} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, [])

    assert resumed.run_id == "run_journal"
    assert resumed.steps == 2
    assert resumed.tool_calls == 1
    assert TestTools.Counter.calls() == 1
    assert [_request] = TestHTTPServer.requests()
  end

  test "a pause is journaled as a Pending and the latest loads to resume/3" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "wait"}, "call_1"))
    )

    failures = :atomics.new(1, [])
    {:ok, store} = JournalStore.start_link()

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]),
               run_id: "run_journal_pause",
               on_event: journal_observer(store, failures)
             )

    assert %{seq: 1, run_id: "run_journal_pause", type: :pending, payload: binary} =
             JournalStore.latest(store)

    assert {:ok, %Pending{} = loaded} = Checkpoint.load(binary)
    assert loaded == pending

    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), loaded,
               approval: :granted,
               on_event: journal_observer(store, failures)
             )

    assert result.steps == 2
    assert result.tool_calls == 1

    assert %{seq: 2, type: :checkpoint, payload: binary} = JournalStore.latest(store)
    assert {:ok, %Checkpoint{} = checkpoint} = Checkpoint.load(binary)
    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1

    :ok =
      JournalStore.append(store, %{
        run_id: result.run_id,
        type: :result,
        payload: Checkpoint.dump(result)
      })

    assert %{seq: 3, type: :result, payload: binary} = JournalStore.latest(store)
    assert {:ok, %Result{} = loaded} = Checkpoint.load(binary)
    assert loaded == result
  end

  test "a store failure is caught by on_event and cancel_when stops at the next safe boundary" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2"))
    ])

    failures = :atomics.new(1, [])
    {:ok, store} = JournalStore.start_link()

    # The first checkpoint persists; the next append is rejected. That makes the
    # step-2 turn the one whose checkpoint never reached the journal.
    on_checkpoint = fn
      %Checkpoint{steps: 1} -> JournalStore.fail_next(store)
      %Checkpoint{} -> :ok
    end

    cancel_when = fn _info ->
      if :atomics.get(failures, 1) == 1,
        do: {:cancel, :checkpoint_store_failed},
        else: :cont
    end

    assert {:exhausted, %Result{} = halted} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               run_id: "run_journal_failure",
               on_event: journal_observer(store, failures, on_checkpoint),
               cancel_when: cancel_when
             )

    assert halted.run_id == "run_journal_failure"
    assert halted.halt_reason == {:cancelled, :checkpoint_store_failed}
    assert halted.steps == 2
    assert halted.tool_calls == 2
    assert :atomics.get(failures, 1) == 1
    assert TestTools.Counter.calls() == 2
    assert [_, _] = TestHTTPServer.requests()

    # Only the step-1 checkpoint persisted; the failed step-2 append is not a
    # durable completed turn.
    assert %{seq: 1, type: :checkpoint, payload: binary} = JournalStore.latest(store)
    assert {:ok, %Checkpoint{} = checkpoint} = Checkpoint.load(binary)
    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = resumed} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, [])

    assert resumed.run_id == "run_journal_failure"
    assert resumed.steps == 3
    assert resumed.tool_calls == 2

    # The step-2 tool runs again because its checkpoint never persisted; the
    # step-1 tool does not re-run.
    assert TestTools.Counter.calls() == 3
    assert [_, _] = TestHTTPServer.requests()
  end

  test "an input pause is journaled as a Pending and resumes with the answer" do
    TestHTTPServer.put_response(
      response(
        Fixtures.openai_chat_tool_call(
          "ask",
          %{"question" => "which env?", "options" => ["staging", "prod"]},
          "call_1"
        )
      )
    )

    failures = :atomics.new(1, [])
    {:ok, store} = JournalStore.start_link()

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]),
               run_id: "run_journal_input",
               on_event: journal_observer(store, failures)
             )

    assert %{seq: 1, run_id: "run_journal_input", type: :pending, payload: binary} =
             JournalStore.latest(store)

    assert {:ok, %Pending{} = loaded} = Checkpoint.load(binary)
    assert loaded == pending

    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), loaded,
               input: {:answer, "staging"},
               on_event: journal_observer(store, failures)
             )

    assert result.steps == 2
    assert result.tool_calls == 1
    assert :atomics.get(failures, 1) == 0

    assert %{seq: 2, type: :checkpoint, payload: binary} = JournalStore.latest(store)
    assert {:ok, %Checkpoint{steps: 1, tool_calls: 1}} = Checkpoint.load(binary)
  end

  test "a dead store exits in on_event and cancel_when stops at the next boundary" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1"))
    )

    failures = :atomics.new(1, [])
    {:ok, store} = JournalStore.start_link()
    :ok = Agent.stop(store)

    cancel_when = fn _info ->
      if :atomics.get(failures, 1) == 1,
        do: {:cancel, :checkpoint_store_failed},
        else: :cont
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               run_id: "run_dead_store",
               on_event: journal_observer(store, failures),
               cancel_when: cancel_when
             )

    assert result.run_id == "run_dead_store"
    assert result.halt_reason == {:cancelled, :checkpoint_store_failed}
    assert result.steps == 1
    assert result.tool_calls == 1
    assert :atomics.get(failures, 1) == 1
    assert TestTools.Counter.calls() == 1
    assert [_] = TestHTTPServer.requests()
    refute Process.alive?(store)
  end

  test "the journal is the caller's Agent; the library adds no store or process" do
    {:ok, store} = JournalStore.start_link()
    assert {:links, [owner]} = Process.info(store, :links)
    assert owner == self()

    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               on_event: journal_observer(store, :atomics.new(1, []))
             )

    # A no-tool final emits no checkpoint: the library never wrote the journal.
    assert JournalStore.latest(store) == nil
    assert Process.info(store, :links) == {:links, [self()]}
    assert Application.spec(:agent_call, :mod) == []

    modules = Application.spec(:agent_call, :modules)
    assert is_list(modules)
    refute AgentCall.Journal in modules
  end

  defp journal_observer(store, failures, on_checkpoint \\ fn _checkpoint -> :ok end) do
    fn
      %Event{type: :checkpoint, data: %{checkpoint: checkpoint}} ->
        journal_append(store, failures, :checkpoint, checkpoint)
        on_checkpoint.(checkpoint)

      %Event{type: type, data: %{pending: pending}}
      when type in [:approval_required, :input_required] ->
        journal_append(store, failures, :pending, pending)

      _event ->
        :ok
    end
  end

  # A caller-owned store may fail; the observer catches it and sets the flag the
  # `cancel_when:` policy reads. If it did not catch it, the library's observer
  # guard would swallow the error and the run could not react.
  defp journal_append(store, failures, type, record) do
    JournalStore.append(store, %{
      run_id: record.run_id,
      type: type,
      payload: Checkpoint.dump(record)
    })
  rescue
    _exception -> :atomics.put(failures, 1, 1)
  catch
    :exit, _reason -> :atomics.put(failures, 1, 1)
    :throw, _value -> :atomics.put(failures, 1, 1)
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [
        %Message{role: :user, content: [%Content.Text{text: "ping"}]}
      ],
      tools: tools
    }
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
