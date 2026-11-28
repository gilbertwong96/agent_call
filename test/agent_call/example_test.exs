defmodule AgentCall.ExampleTest do
  use ExUnit.Case, async: true

  alias AgentCall.{Example, Fixtures, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Response, ToolResult}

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
