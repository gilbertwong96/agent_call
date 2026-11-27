defmodule AgentCall.ThreadIntegrationTest do
  @moduledoc """
  The caller flow of design §26.3 and the caller-owned adapter of §26.4.

  The caller loads its thread, chooses the run path from the snapshot, appends
  every event and the terminal result, and catches a store failure so its
  `cancel_when:` policy can stop at the next safe boundary. The library never
  loads, appends, stores or trims a thread.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Checkpoint,
    Event,
    Fixtures,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools,
    ThreadStore
  }

  alias LlmCall.{Content, Message, Request}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    {:ok, store} = ThreadStore.start_link()
    {:ok, store: store, failures: :atomics.new(1, [])}
  end

  test "a fresh run starts from the loaded messages and appends events and the result", %{
    store: store,
    failures: failures
  } do
    seed = [user("ping")]
    :ok = ThreadStore.seed(store, seed)

    assert ThreadStore.load(store) ==
             {:ok, %{messages: seed, checkpoint: nil, pending: nil, result: nil}}

    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    assert {:ok, %Result{} = result} =
             run_thread(store, failures, run_id: "run_thread_fresh", tools: [])

    assert :atomics.get(failures, 1) == 0
    assert event_types(store) == [:run_started, :step_started, :step_finished, :finished]

    assert [http_request] = TestHTTPServer.requests()

    assert %{
             "messages" => [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "ping"}]}
             ]
           } = JSON.decode!(http_request.body)

    assert result.transcript ==
             seed ++ [%Message{role: :assistant, content: result.response.content}]

    assert ThreadStore.load(store) ==
             {:ok,
              %{
                messages: result.transcript,
                checkpoint: nil,
                pending: nil,
                result: result
              }}
  end

  test "a pending wins over a checkpoint, resumes and does not re-run a completed tool", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "wait"}, "call_2"))
    ])

    assert {:pending, %Pending{kind: :approval} = pending} =
             run_thread(store, failures,
               run_id: "run_thread_pending",
               tools: [TestTools.Counting, TestTools.Gated]
             )

    assert :atomics.get(failures, 1) == 0
    assert TestTools.Counter.calls() == 1
    assert [_, _] = TestHTTPServer.requests()

    # The completed step emits a checkpoint, then the next turn pauses: the
    # adapter projects both records into the snapshot.
    assert {:ok, snapshot} = ThreadStore.load(store)
    assert %Checkpoint{steps: 1, tool_calls: 1} = snapshot.checkpoint
    assert snapshot.pending == pending
    assert snapshot.messages == pending.transcript
    assert snapshot.result == nil

    assert [
             %Event{type: :checkpoint, step: 1, data: %{checkpoint: checkpoint}},
             %Event{type: :approval_required, step: 2, data: %{pending: event_pending}}
           ] = journal_events(store)

    assert checkpoint == snapshot.checkpoint
    assert event_pending == pending

    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    # Both records are in the snapshot; the caller resumes the live pause.
    assert {:ok, %{pending: %Pending{}, checkpoint: %Checkpoint{}}} = ThreadStore.load(store)

    assert {:ok, %Result{} = result} = run_thread(store, failures, approval: :granted)

    assert result.run_id == "run_thread_pending"
    assert result.steps == 3
    assert result.tool_calls == 2
    assert tool_results(result.transcript) == [{"call_1", "one"}, {"call_2", "wait"}]

    # The step-1 call completed before the pause; it is not dispatched again.
    assert TestTools.Counter.calls() == 1
    assert [_request] = TestHTTPServer.requests()

    assert {:ok, resumed} = ThreadStore.load(store)
    assert resumed.pending == nil
    assert %Checkpoint{steps: 2, tool_calls: 2} = resumed.checkpoint
    assert resumed.result == result

    assert [
             %Event{type: :checkpoint, step: 1},
             %Event{type: :approval_required, step: 2},
             %Event{type: :checkpoint, step: 2}
           ] = journal_events(store)
  end

  test "a checkpoint resumes the next turn without re-running the completed tool", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{steps: 2, tool_calls: 1}} =
             run_thread(store, failures,
               run_id: "run_thread_checkpoint",
               tools: [TestTools.Counting]
             )

    assert TestTools.Counter.calls() == 1
    assert [_, _] = TestHTTPServer.requests()

    assert {:ok, %{checkpoint: %Checkpoint{steps: 1}, pending: nil}} = ThreadStore.load(store)

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("again"))
    ])

    assert {:ok, %Result{} = result} = run_thread(store, failures, [])

    assert result.run_id == "run_thread_checkpoint"
    assert result.steps == 3
    assert result.tool_calls == 2

    # Only the step-2 call runs; the checkpoint's completed call does not.
    assert TestTools.Counter.calls() == 2

    assert [next_request, _final_request] = TestHTTPServer.requests()
    assert %{"messages" => wire} = JSON.decode!(next_request.body)

    assert List.last(wire) == %{
             "role" => "tool",
             "tool_call_id" => "call_1",
             "content" => "one"
           }

    assert {:ok, resumed} = ThreadStore.load(store)
    assert %Checkpoint{steps: 2, tool_calls: 2} = resumed.checkpoint
    assert resumed.result == result

    assert [%Event{type: :checkpoint, step: 1}, %Event{type: :checkpoint, step: 2}] =
             journal_events(store)
  end

  test "a thread-aware context policy sees the loaded messages and may replace them", %{
    store: store,
    failures: failures
  } do
    seed = [user("drop"), user("keep")]
    :ok = ThreadStore.seed(store, seed)
    parent = self()

    context = fn messages, info ->
      send(parent, {:context, messages, info})
      {:cont, [List.last(messages)]}
    end

    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{} = result} =
             run_thread(store, failures,
               run_id: "run_thread_context",
               tools: [],
               context: context
             )

    # The policy, not the library, decides; it sees the whole loaded thread.
    assert_received {:context, ^seed, %{step: 1, request: %Request{messages: ^seed}}}

    assert [http_request] = TestHTTPServer.requests()
    refute http_request.body =~ "drop"

    assert %{
             "messages" => [
               %{"role" => "user", "content" => [%{"type" => "text", "text" => "keep"}]}
             ]
           } = JSON.decode!(http_request.body)

    assert result.transcript ==
             [List.last(seed), %Message{role: :assistant, content: result.response.content}]

    assert event_types(store) == [
             :run_started,
             :context_updated,
             :step_started,
             :step_finished,
             :finished
           ]

    assert %Event{data: %{before: 2, after: 1}} = Enum.at(ThreadStore.events(store), 1)
  end

  test "a store exception is caught, cancel_when stops, and the last checkpoint resumes", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2"))
    ])

    # The step-1 checkpoint persists; the step-2 append is rejected. That makes
    # step 2 the turn whose checkpoint never reached the thread.
    before_append = fn
      %Event{type: :checkpoint, data: %{checkpoint: %Checkpoint{steps: 2}}} ->
        ThreadStore.fail_next(store)

      _event ->
        :ok
    end

    cancel_when = fn _info ->
      if :atomics.get(failures, 1) == 1,
        do: {:cancel, :thread_store_failed},
        else: :cont
    end

    assert {:exhausted, %Result{} = halted} =
             run_thread(store, failures,
               run_id: "run_thread_failure",
               tools: [TestTools.Counting],
               cancel_when: cancel_when,
               before_append: before_append
             )

    assert halted.run_id == "run_thread_failure"
    assert halted.halt_reason == {:cancelled, :thread_store_failed}
    assert halted.steps == 2
    assert halted.tool_calls == 2
    assert :atomics.get(failures, 1) == 1
    assert TestTools.Counter.calls() == 2
    assert [_, _] = TestHTTPServer.requests()

    # The terminal result was appended after the outcome; the failed append is
    # not a durable completed turn.
    assert {:ok, snapshot} = ThreadStore.load(store)
    assert %Checkpoint{steps: 1, tool_calls: 1} = snapshot.checkpoint
    assert snapshot.pending == nil
    assert snapshot.result == halted

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = resumed} = run_thread(store, failures, [])

    assert resumed.run_id == "run_thread_failure"
    assert resumed.steps == 3
    assert resumed.tool_calls == 2

    # The step-2 call runs again because its checkpoint never persisted; the
    # step-1 call does not.
    assert TestTools.Counter.calls() == 3
    assert [_, _] = TestHTTPServer.requests()

    assert {:ok, resumed_snapshot} = ThreadStore.load(store)
    assert %Checkpoint{steps: 2, tool_calls: 2} = resumed_snapshot.checkpoint
    assert resumed_snapshot.result == resumed
  end

  test "a store error tuple is caught, cancel_when stops, and the last checkpoint resumes", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2"))
    ])

    before_append = fn
      %Event{type: :checkpoint, data: %{checkpoint: %Checkpoint{steps: 2}}} ->
        ThreadStore.reject_next(store)

      _event ->
        :ok
    end

    cancel_when = fn _info ->
      if :atomics.get(failures, 1) == 1,
        do: {:cancel, :thread_store_failed},
        else: :cont
    end

    assert {:exhausted, %Result{} = halted} =
             run_thread(store, failures,
               run_id: "run_thread_error",
               tools: [TestTools.Counting],
               cancel_when: cancel_when,
               before_append: before_append
             )

    assert halted.halt_reason == {:cancelled, :thread_store_failed}
    assert :atomics.get(failures, 1) == 1
    assert TestTools.Counter.calls() == 2

    # The rejected step-2 checkpoint never persisted; step 1 is the resume point.
    assert {:ok, %{checkpoint: %Checkpoint{steps: 1, tool_calls: 1}, pending: nil}} =
             ThreadStore.load(store)

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = resumed} = run_thread(store, failures, [])
    assert resumed.steps == 3
    assert resumed.tool_calls == 2
    assert TestTools.Counter.calls() == 3

    assert {:ok, %{checkpoint: %Checkpoint{steps: 2, tool_calls: 2}, result: ^resumed}} =
             ThreadStore.load(store)
  end

  test "a dead store exits in on_event, is caught, and cancel_when stops at the next boundary", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])

    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1"))
    )

    # The thread loads; the store then dies before the first event of the turn.
    before_append = fn
      %Event{type: :step_started, step: 1} -> Agent.stop(store)
      _event -> :ok
    end

    cancel_when = fn _info ->
      if :atomics.get(failures, 1) == 1,
        do: {:cancel, :thread_store_failed},
        else: :cont
    end

    assert {:exhausted, %Result{} = result} =
             run_thread(store, failures,
               run_id: "run_thread_dead_store",
               tools: [TestTools.Counting],
               cancel_when: cancel_when,
               before_append: before_append
             )

    assert result.run_id == "run_thread_dead_store"
    assert result.halt_reason == {:cancelled, :thread_store_failed}
    assert result.steps == 1

    # The flag is set after the first step's event; the next safe boundary is
    # the tool batch, so the completed model turn's tool never runs.
    assert result.tool_calls == 0
    assert :atomics.get(failures, 1) == 1
    assert TestTools.Counter.calls() == 0
    assert [_] = TestHTTPServer.requests()
    refute Process.alive?(store)

    # A dead store holds no loadable snapshot, so this case cannot resume a last
    # checkpoint; the exception and error-tuple cases above assert that resume.
  end

  test "the adapter projects the checkpoint and pause events into the snapshot", %{store: store} do
    messages = [user("ping")]
    :ok = ThreadStore.seed(store, messages)

    approval = %Pending{kind: :approval, run_id: "run_thread_projection", transcript: messages}

    approval_event = %Event{
      type: :approval_required,
      step: 1,
      run_id: "run_thread_projection",
      data: %{pending: approval}
    }

    :ok = ThreadStore.append(store, approval_event)

    assert {:ok, %{messages: ^messages, pending: ^approval, checkpoint: nil, result: nil}} =
             ThreadStore.load(store)

    input = %Pending{kind: :input, run_id: "run_thread_projection", transcript: messages}

    input_event = %Event{
      type: :input_required,
      step: 1,
      run_id: "run_thread_projection",
      data: %{pending: input}
    }

    :ok = ThreadStore.append(store, input_event)
    assert {:ok, %{pending: ^input}} = ThreadStore.load(store)

    checkpoint = %Checkpoint{
      version: Checkpoint.version(),
      run_id: "run_thread_projection",
      request: request(messages),
      transcript: messages,
      steps: 1,
      tool_calls: 1
    }

    checkpoint_event = %Event{
      type: :checkpoint,
      step: 1,
      run_id: "run_thread_projection",
      data: %{checkpoint: checkpoint}
    }

    :ok = ThreadStore.append(store, checkpoint_event)

    # The completed turn answered the live pause: the snapshot keeps the
    # checkpoint and clears the pending, while the event stream keeps every
    # event.
    assert {:ok, %{messages: ^messages, pending: nil, checkpoint: ^checkpoint}} =
             ThreadStore.load(store)

    assert ThreadStore.events(store) == [approval_event, input_event, checkpoint_event]
  end

  test "the library starts no process or table and ships no thread implementation", %{
    store: store,
    failures: failures
  } do
    :ok = ThreadStore.seed(store, [user("ping")])
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    assert {:ok, %Result{} = result} =
             run_thread(store, failures, run_id: "run_thread_boundary", tools: [])

    assert Application.spec(:agent_call, :mod) == []
    assert Process.info(store, :links) == {:links, [self()]}
    assert library_thread_implementations() == []
    refute function_exported?(AgentCall.Thread, :load, 1)
    refute function_exported?(AgentCall.Thread, :append, 2)

    # The event stream and the terminal result are separate records.
    events = ThreadStore.events(store)
    assert Enum.all?(events, &match?(%Event{}, &1))
    assert List.last(events).type == :finished
    refute Enum.any?(events, &(&1 == result))
    assert {:ok, %{result: ^result}} = ThreadStore.load(store)
  end

  # The caller flow: load, choose the resume path, append every event through
  # the caller's store, then append the terminal result. `pending` wins over
  # `checkpoint`; only messages mean a fresh run.
  defp run_thread(store, failures, opts) do
    {before_append, opts} = Keyword.pop(opts, :before_append, fn _record -> :ok end)
    tools = Keyword.get(opts, :tools, [])
    opts = Keyword.delete(opts, :tools)

    {:ok, snapshot} = ThreadStore.load(store)

    on_event = fn event ->
      before_append.(event)
      append(store, failures, event)
    end

    outcome =
      case snapshot do
        %{pending: %Pending{} = pending} ->
          AgentCall.resume(client(), pending, Keyword.put(opts, :on_event, on_event))

        %{checkpoint: %Checkpoint{} = checkpoint} ->
          AgentCall.resume_checkpoint(
            client(),
            checkpoint,
            Keyword.put(opts, :on_event, on_event)
          )

        %{messages: messages} ->
          request = %Request{model: "test", messages: messages, tools: tools}
          AgentCall.run(client(), request, Keyword.put(opts, :on_event, on_event))
      end

    append_result(store, failures, outcome)
    outcome
  end

  defp append_result(store, failures, {:ok, result}), do: append(store, failures, result)
  defp append_result(store, failures, {:exhausted, result}), do: append(store, failures, result)
  defp append_result(_store, _failures, _outcome), do: :ok

  # A caller-owned store may fail; the caller handles the behaviour's
  # `{:error, term}` return and catches a raise, throw or exit from a store that
  # fails differently. It sets the flag its `cancel_when:` policy reads. If it
  # did not catch it, the library's observer guard would swallow the error and
  # the run could not react.
  defp append(store, failures, record) do
    case ThreadStore.append(store, record) do
      :ok -> :ok
      {:error, _reason} -> :atomics.put(failures, 1, 1)
    end
  rescue
    _exception -> :atomics.put(failures, 1, 1)
  catch
    :exit, _reason -> :atomics.put(failures, 1, 1)
    :throw, _value -> :atomics.put(failures, 1, 1)
  end

  defp client, do: TestProvider.for_test()

  defp event_types(store), do: Enum.map(ThreadStore.events(store), & &1.type)

  defp journal_events(store) do
    Enum.filter(
      ThreadStore.events(store),
      &(&1.type in [:checkpoint, :approval_required, :input_required])
    )
  end

  defp tool_results(transcript) do
    for %Message{content: content} <- transcript,
        %LlmCall.ToolResult{} = result <- content do
      {result.call_id, result.content}
    end
  end

  # The behaviour is a contract: no module compiled from `lib/` declares it.
  # The test adapter and the example are caller code.
  defp library_thread_implementations do
    for module <- Application.spec(:agent_call, :modules),
        String.contains?(source(module), "/lib/"),
        AgentCall.Thread in behaviours(module) do
      module
    end
  end

  defp source(module), do: to_string(module.module_info(:compile)[:source])

  defp behaviours(module) do
    module.__info__(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
  end

  defp request(messages) do
    %Request{model: "test", messages: messages, tools: []}
  end

  defp user(text) do
    %Message{role: :user, content: [%Content.Text{text: text}]}
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
