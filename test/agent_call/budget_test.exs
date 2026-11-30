defmodule AgentCall.BudgetTest do
  use ExUnit.Case, async: false

  alias AgentCall.{Fixtures, TestHTTPServer, TestProvider, TestTools}
  alias LlmCall.{Content, Message, Request}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a model that always calls a tool stops at max_steps without running the last call" do
    put_count_turns(3)
    request = request([TestTools.Counting])

    assert {:exhausted, result} =
             AgentCall.run(TestProvider.for_test(), request, max_steps: 3)

    # A fourth request would be step `max_steps + 1`; there is none.
    assert [_, _, _] = TestHTTPServer.requests()

    assert result.steps == 3
    assert result.tool_calls == 2
    assert result.halt_reason == :budget
    assert TestTools.Counter.calls() == 2

    assert Enum.map(result.transcript, & &1.role) ==
             [:user, :assistant, :user, :assistant, :user, :assistant]

    assert %Message{
             role: :assistant,
             content: [
               %LlmCall.ToolCall{
                 id: "call_3",
                 name: "count",
                 arguments: %{"text" => "step 3"}
               }
             ]
           } = List.last(result.transcript)

    # The last response is kept even though its call never ran, and its usage
    # counts: three turns were billed.
    assert result.response.content == List.last(result.transcript).content
    assert result.stop_reason == :tool_calls
    assert result.usage.input_tokens == 30
  end

  test "an :infinity budget runs past the default cap" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "a"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "b"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    request = request([TestTools.Counting])

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request, max_steps: :infinity)

    assert result.steps == 3
    assert result.tool_calls == 2
    assert result.halt_reason == nil
    assert TestTools.Counter.calls() == 2
    assert [_, _, _] = TestHTTPServer.requests()
  end

  test "max_steps: 1 answers once and runs no tool" do
    put_count_turns(1)
    request = request([TestTools.Counting])

    assert {:exhausted, result} =
             AgentCall.run(TestProvider.for_test(), request, max_steps: 1)

    assert [_] = TestHTTPServer.requests()
    assert result.steps == 1
    assert result.tool_calls == 0
    assert result.halt_reason == :budget
    assert TestTools.Counter.calls() == 0

    assert [
             %Message{role: :user},
             %Message{role: :assistant, content: [%LlmCall.ToolCall{name: "count"}]}
           ] = result.transcript
  end

  test "an answer without tool calls at max_steps is still a normal finish" do
    respond(Fixtures.openai_chat_text("pong"))
    request = request([])

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request, max_steps: 1)

    assert [_] = TestHTTPServer.requests()
    assert result.steps == 1
    assert result.halt_reason == nil
    assert result.stop_reason == :end_turn
    assert LlmCall.Response.text(result.response) == "pong"
  end

  defp put_count_turns(count) do
    responses =
      for step <- 1..count do
        Fixtures.openai_chat_tool_call("count", %{"text" => "step #{step}"}, "call_#{step}")
        |> response()
      end

    TestHTTPServer.put_responses(responses)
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

  defp respond(body), do: TestHTTPServer.put_response(response(body))

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
