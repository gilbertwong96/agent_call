defmodule AgentCall.ExampleTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Checkpoint, Example, Fixtures, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request, Response, ToolResult}

  defp user(text), do: %Message{role: :user, content: [%Content.Text{text: text}]}

  defp assistant, do: %Message{role: :assistant, content: []}

  defp tool_result do
    %Message{
      role: :user,
      content: [
        %ToolResult{call_id: "call_1", name: "echo", content: "one", is_error: false}
      ]
    }
  end

  defp response(body), do: {:ok, %{status: 200, headers: [], body: body}}

  defp error_response(body), do: {:ok, %{status: 500, headers: [], body: body}}

  test "thread/2 runs the full thread flow with an injected client" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %AgentCall.Result{response: %Response{} = response}} =
             Example.thread("What is the weather?", TestProvider.for_test())

    assert Response.text(response) == "done"
    assert [_, _] = TestHTTPServer.requests()
  end

  test "thread/3 stops after the configured approval attempt limit" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    tool_call = response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"}))
    TestHTTPServer.put_responses([tool_call, tool_call])

    assert {:pending, %AgentCall.Pending{kind: :approval}} =
             Example.thread("Compare the weather", TestProvider.for_test(), 1)

    assert [_, _] = TestHTTPServer.requests()
  end

  test "ThreadStore returns errors for a dead or invalid store" do
    assert {:error, _reason} = Example.ThreadStore.load(:not_a_store)
    assert {:error, %FunctionClauseError{}} = Example.ThreadStore.load(123)

    record = %AgentCall.Event{type: :run_started}

    assert {:error, _reason} = Example.ThreadStore.append(:not_a_store, record)
    assert {:error, %FunctionClauseError{}} = Example.ThreadStore.append(123, record)
  end

  test "ThreadStore keeps the event history bounded" do
    {:ok, store} = Example.ThreadStore.start_link()
    on_exit(fn -> if Process.alive?(store), do: Agent.stop(store) end)

    for _ <- 1..101 do
      :ok = Example.ThreadStore.append(store, %AgentCall.Event{type: :run_started})
    end

    assert Enum.count_until(:sys.get_state(store).events, 101) == 100
  end

  test "Journal latest_checkpoint filters by run_id" do
    {:ok, store} = Example.Journal.start_link()
    on_exit(fn -> if Process.alive?(store), do: Agent.stop(store) end)

    :ok = Example.Journal.append(store, %{run_id: "run-a", type: :checkpoint, payload: :a})
    :ok = Example.Journal.append(store, %{run_id: "run-b", type: :checkpoint, payload: :b})

    assert %{run_id: "run-a"} = Example.Journal.latest_checkpoint(store, "run-a")
    assert %{run_id: "run-b"} = Example.Journal.latest_checkpoint(store)
    assert nil == Example.Journal.latest_checkpoint(store, "missing")
  end

  test "Journal keeps the entry history bounded" do
    {:ok, store} = Example.Journal.start_link()
    on_exit(fn -> if Process.alive?(store), do: Agent.stop(store) end)

    for index <- 1..1001 do
      :ok =
        Example.Journal.append(store, %{
          run_id: "run-#{index}",
          type: :result,
          payload: index
        })
    end

    assert Enum.count_until(:sys.get_state(store).entries, 1001) == 1000
  end

  test "thread/2 resumes multiple approval pauses" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Sydney"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %AgentCall.Result{response: %Response{} = response}} =
             Example.thread("Compare the weather", TestProvider.for_test())

    assert Response.text(response) == "done"
    assert [_, _, _] = TestHTTPServer.requests()
  end

  test "resume_thread/3 runs the checkpoint branch" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.ThreadStore.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    request = %Request{model: "deepseek-chat", messages: [user("checkpoint question")], tools: []}

    checkpoint = %Checkpoint{
      version: 1,
      run_id: "run-checkpoint",
      request: request,
      transcript: [user("checkpoint question")],
      steps: 0,
      tool_calls: 0,
      usage: nil,
      last_usage: nil
    }

    :ok = Example.ThreadStore.append(store, checkpoint)
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("checkpoint answer")))

    assert {:ok, %AgentCall.Result{} = result} =
             Example.resume_thread(store, [], TestProvider.for_test())

    assert Response.text(result.response) == "checkpoint answer"

    assert %{pending: nil, result: %AgentCall.Result{}} =
             Example.ThreadStore.load(store) |> elem(1)

    assert [_] = TestHTTPServer.requests()
  end

  test "resume_thread/3 returns a load error for a dead store" do
    {:ok, store} = Example.ThreadStore.start_link()
    Agent.stop(store)

    assert {:error, {:thread_load, _reason}} =
             Example.resume_thread(store, [], %LlmCall.Client{})
  end

  test "resume_thread/3 forwards a caller decision to the pending" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.ThreadStore.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    :ok = Example.ThreadStore.seed(store, [user("What is the weather?")])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    client = TestProvider.for_test()

    assert {:pending, %AgentCall.Pending{kind: :approval}} =
             Example.resume_thread(store, [], client)

    assert {:ok, %AgentCall.Result{}} = Example.resume_thread(store, [approval: :granted], client)

    assert %{pending: nil, result: %AgentCall.Result{}} =
             Example.ThreadStore.load(store) |> elem(1)

    assert [_, _] = TestHTTPServer.requests()
  end

  test "resume_thread/3 stops when the thread store rejects an event" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.ThreadStore.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    :ok = Example.ThreadStore.seed(store, [user("What is the weather?")])
    :ok = Example.ThreadStore.fail_next(store, :event)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:exhausted, %AgentCall.Result{halt_reason: {:cancelled, :thread_store_failed}}} =
             Example.resume_thread(store, [], TestProvider.for_test())

    assert [] = TestHTTPServer.requests()

    assert %{result: %AgentCall.Result{}, pending: nil} =
             Example.ThreadStore.load(store) |> elem(1)
  end

  test "resume_thread/3 returns the outcome when the terminal append fails" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.ThreadStore.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    :ok = Example.ThreadStore.seed(store, [user("What is the weather?")])
    :ok = Example.ThreadStore.fail_next(store, :result)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:pending, %AgentCall.Pending{kind: :approval}} =
             Example.resume_thread(store, [], TestProvider.for_test())

    assert {:ok, %AgentCall.Result{} = result} =
             Example.resume_thread(store, [approval: :granted], TestProvider.for_test())

    assert Response.text(result.response) == "done"

    # The terminal append failed, so the store keeps the last checkpoint and no
    # result; the outcome is still returned to the caller.
    assert %{result: nil, checkpoint: %Checkpoint{}, pending: nil} =
             Example.ThreadStore.load(store) |> elem(1)
  end

  test "journal/3 stops when the journal store rejects a checkpoint" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.Journal.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    :ok = Example.Journal.fail_next(store)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:exhausted, %AgentCall.Result{halt_reason: {:cancelled, :checkpoint_store_failed}}} =
             Example.journal("What is the weather?", store, TestProvider.for_test())

    # The checkpoint fails after the tool turn; `cancel_when:` stops before the
    # next model request.
    assert [_] = TestHTTPServer.requests()
    refute Enum.any?(:sys.get_state(store).entries, &(&1.type == :checkpoint))
  end

  test "journal/3 returns the outcome when the terminal append fails" do
    server = TestHTTPServer.start()
    {:ok, store} = Example.Journal.start_link()

    on_exit(fn ->
      TestHTTPServer.stop(server)
      if Process.alive?(store), do: Agent.stop(store)
    end)

    :ok = Example.Journal.fail_next(store, :result)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %AgentCall.Result{} = result} =
             Example.journal("What is the weather?", store, TestProvider.for_test())

    assert Response.text(result.response) == "done"
    refute Enum.any?(:sys.get_state(store).entries, &(&1.type == :result))
  end

  test "Research.research/3 maps an inner turn input cancel" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    assert {:error, {:exhausted, {:input, :not_supported}, ""}} =
             Example.Research.research("weather", TestProvider.for_test(),
               prompt: fn _info -> {:ask, %{question: "Which city?"}} end
             )

    assert [] = TestHTTPServer.requests()
  end

  test "Research.research/2 maps an inner provider error" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    TestHTTPServer.put_response(error_response("{}"))

    assert {:error, {:inner, :llm, message}} =
             Example.Research.research("weather", TestProvider.for_test())

    assert is_binary(message)
    assert [_] = TestHTTPServer.requests()
  end

  test "Research.research/2 maps an inner budget exhaustion" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    tool_call = response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"}))
    TestHTTPServer.put_responses(List.duplicate(tool_call, 4))

    assert {:error, {:exhausted, :budget, text}} =
             Example.Research.research("weather", TestProvider.for_test())

    assert is_binary(text)
    assert [_, _, _, _] = TestHTTPServer.requests()
  end

  test "Research.research/2 runs its inner agent with an injected client" do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("get_weather", %{"city" => "Melbourne"})),
      response(Fixtures.openai_chat_text("inner answer"))
    ])

    assert {:ok, "inner answer"} =
             Example.Research.research("weather", TestProvider.for_test())

    assert [_, _] = TestHTTPServer.requests()
  end

  test "thread context keeps the old transcript when the recent tail has no clean user turn" do
    messages = [user("old") | List.duplicate(tool_result(), 20)]

    assert {:cont, ^messages} = Example.thread_context(messages, %{})
  end

  test "thread context drops to a clean user turn inside the recent tail" do
    messages = [user("old")] ++ List.duplicate(tool_result(), 20) ++ [user("recent")]

    assert {:cont, [%Message{role: :user, content: [%Content.Text{text: "recent"}]}]} =
             Example.thread_context(messages, %{})
  end

  test "thread context keeps a safe suffix with assistant/tool pairing" do
    tail = [user("recent"), assistant(), tool_result()]
    messages = [user("old")] ++ List.duplicate(tool_result(), 19) ++ tail

    assert {:cont, ^tail} = Example.thread_context(messages, %{})
  end
end
