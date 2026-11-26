defmodule AgentCall.AgentToolTest do
  @moduledoc """
  The agent-as-tool helper: input, request copying and outcome mapping.

  These tests drive an inner `AgentCall.run/3` through the helper with the
  fixture provider. They never hit the network, and the counter proves an inner
  pause does not run the paused tool.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{AgentTool, Fixtures, Result, TestHTTPServer, TestProvider, TestTools}
  alias LlmCall.{Content, Message, Request}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "an inner text run returns its final text, appends the input and observes the result" do
    respond(Fixtures.openai_chat_text("inner answer"))
    parent = self()

    assert {:ok, "inner answer"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")]),
               "sub question",
               run_id: "inner-run",
               on_pending: fn _pending -> {:error, :unexpected_pause} end,
               on_result: fn result -> send(parent, {:inner_result, result}) end
             )

    assert_received {:inner_result, %Result{run_id: "inner-run", response: response}}
    assert LlmCall.Response.text(response) == "inner answer"

    assert [wire_request] = TestHTTPServer.requests()

    assert %{"messages" => [first, second]} = JSON.decode!(wire_request.body)
    assert wire_text(first) == "ping"
    assert wire_text(second) == "sub question"
  end

  test "an inner one-tool run returns the final text after the inner tool ran" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "inner"}, "call_1")),
      response(Fixtures.openai_chat_text("inner done"))
    ])

    assert {:ok, "inner done"} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               []
             )

    assert TestTools.Counter.calls() == 1
    assert [_, second_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(second_request.body)
    assert %{"role" => "tool", "content" => "inner"} = List.last(messages)
  end

  test "an exhausted inner run is an error with its halt reason and final text" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "not run"}, "call_1"))
    parent = self()

    assert {:error, {:exhausted, :budget, ""}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               max_steps: 1,
               on_result: fn result -> send(parent, {:inner_result, result}) end
             )

    assert_received {:inner_result, %Result{halt_reason: :budget, response: response}}
    assert LlmCall.Response.text(response) == ""
    assert TestTools.Counter.calls() == 0
  end

  test "an inner provider error is a tagged inner error" do
    body =
      JSON.encode!(%{
        "error" => %{"message" => "bad request", "type" => "invalid_request_error"}
      })

    respond(body, 400)

    assert {:error, {:inner, :llm, message}} =
             AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", [])

    assert is_binary(message)
    assert message =~ "bad request"
  end

  test "an unresolved inner approval is a pending error and the gated tool does not run" do
    respond(Fixtures.openai_chat_tool_call("count", %{"text" => "gated"}, "call_1"))

    assert {:error, {:pending, :approval}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Counting]),
               "go",
               tool_opts: [approval: TestTools.GatedApproval]
             )

    assert TestTools.Counter.calls() == 0
    assert [_inner_request] = TestHTTPServer.requests()
  end

  test "an unresolved inner input is a pending error and the input tool does not run" do
    respond(
      Fixtures.openai_chat_tool_call(
        "ask",
        %{"question" => "Which one?", "options" => ["a", "b"]},
        "call_1"
      )
    )

    assert {:error, {:pending, :input}} =
             AgentTool.run(
               TestProvider.for_test(),
               request([user("ping")], [TestTools.Ask]),
               "go",
               []
             )

    assert TestTools.Counter.calls() == 0
  end

  test "a string input becomes one user message and the caller's request is unchanged" do
    respond(Fixtures.openai_chat_text("answer"))
    request = request([user("ping")])

    assert {:ok, "answer"} = AgentTool.run(TestProvider.for_test(), request, "sub question", [])

    assert request.messages == [user("ping")]
    assert [wire_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(wire_request.body)
    assert Enum.map(messages, &wire_text/1) == ["ping", "sub question"]
  end

  test "a message-list input is appended once and the caller's request is unchanged" do
    respond(Fixtures.openai_chat_text("answer"))
    request = request([user("ping")])
    input = [user("first"), user("second")]

    assert {:ok, "answer"} = AgentTool.run(TestProvider.for_test(), request, input, [])

    assert request.messages == [user("ping")]
    assert [wire_request] = TestHTTPServer.requests()
    assert %{"messages" => messages} = JSON.decode!(wire_request.body)
    assert Enum.map(messages, &wire_text/1) == ["ping", "first", "second"]
  end

  test "a bad input is an input error and sends no request" do
    inputs = [
      :not_an_input,
      123,
      [user("ok"), :bad],
      [user("ok") | :bad]
    ]

    for input <- inputs do
      assert {:error, {:input, _reason}} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), input, [])
    end

    assert TestHTTPServer.requests() == []
  end

  test "an empty final text is the empty string" do
    respond(Fixtures.openai_chat_text(""))

    assert {:ok, ""} = AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go", [])
  end

  test "a raising, throwing or exiting on_result is ignored" do
    callbacks = [
      fn _result -> raise "observer failed" end,
      fn _result -> throw(:observer_failed) end,
      fn _result -> exit(:observer_failed) end
    ]

    TestHTTPServer.put_responses(
      for _ <- callbacks, do: response(Fixtures.openai_chat_text("answer"))
    )

    for callback <- callbacks do
      assert {:ok, "answer"} =
               AgentTool.run(TestProvider.for_test(), request([user("ping")]), "go",
                 on_result: callback
               )
    end
  end

  defp request(messages, tools \\ []) do
    %Request{model: "test", messages: messages, tools: tools}
  end

  defp user(text) do
    %Message{role: :user, content: [%Content.Text{text: text}]}
  end

  defp wire_text(%{"content" => [%{"text" => text} | _rest]}), do: text

  defp respond(body, status \\ 200), do: TestHTTPServer.put_response(response(body, status))

  defp response(body, status \\ 200) do
    {:ok, %{status: status, headers: [{"content-type", "application/json"}], body: body}}
  end
end
