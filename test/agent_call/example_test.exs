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
