defmodule AgentCall.LoopTest do
  use ExUnit.Case, async: false

  alias AgentCall.{Dispatch, Error, Fixtures, Options, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "answers without keeping a tool call when the model asks for none" do
    respond(Fixtures.openai_chat_text("pong"))
    request = request([])

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request, format_result: &inspect/1)

    assert LlmCall.Response.text(result.response) == "pong"

    assert result.transcript ==
             request.messages ++
               [%Message{role: :assistant, content: result.response.content}]

    assert result.steps == 1
    assert result.tool_calls == 0
    assert result.stop_reason == :end_turn
    assert result.halt_reason == nil
    assert result.usage.input_tokens == 10
  end

  test "a max_tokens finish stays a normal outcome and is visible in stop_reason" do
    respond(Fixtures.openai_chat_text("cut short", "length"))

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request([]), [])

    assert result.stop_reason == :max_tokens
  end

  test "runs a tool turn and keeps the result in a canonical user turn" do
    put_echo_turn()
    request = request([AgentCall.TestTools.Echo])

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request, [])

    assert Enum.map(result.transcript, & &1.role) == [:user, :assistant, :user, :assistant]

    assert [initial, assistant, results, final] = result.transcript
    assert initial == hd(request.messages)

    assert [%LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}] =
             assistant.content

    # The Chat codec turns this user turn into its own `tool` wire message; the
    # canonical transcript has no `:tool` role.
    assert results.role == :user

    assert [
             %LlmCall.ToolResult{
               call_id: "call_1",
               name: "echo",
               content: "hi",
               is_error: false
             }
           ] = results.content

    assert final == %Message{role: :assistant, content: result.response.content}

    assert result.steps == 2
    assert result.tool_calls == 1
    assert result.stop_reason == :end_turn
    assert result.usage.input_tokens == 20
    assert result.usage.output_tokens == 4
    assert result.usage.total_tokens == 24

    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => [_, wire_assistant, wire_result]} = JSON.decode!(second.body)
    assert wire_assistant["role"] == "assistant"

    assert [
             %{
               "id" => "call_1",
               "function" => %{"name" => "echo", "arguments" => "{\"text\":\"hi\"}"}
             }
           ] = wire_assistant["tool_calls"]

    assert wire_result["tool_call_id"] == "call_1"
    assert wire_result["content"] == "hi"
  end

  test "replays the finished transcript through the Chat codec" do
    put_echo_turn()
    request = request([AgentCall.TestTools.Echo])
    client = TestProvider.for_test()

    assert {:ok, result} = AgentCall.run(client, request, [])

    assert {:ok, encoded} =
             LlmCall.encode(
               LlmCall.Dialect.OpenAI.Chat,
               %{request | messages: result.transcript},
               client.config
             )

    assert %{"messages" => messages} = encoded.body
    assert Enum.map(messages, & &1["role"]) == ["user", "assistant", "tool", "assistant"]
  end

  describe "Dispatch" do
    test "maps modules and module options and leaves a runner-less spec out" do
      assert {:ok, tools} =
               Dispatch.map([
                 AgentCall.TestTools.Echo,
                 {AgentCall.TestTools.Weather, strict: true},
                 %LlmCall.ToolSpec{name: "search"}
               ])

      assert tools == %{
               "echo" => AgentCall.TestTools.Echo,
               "forecast" => AgentCall.TestTools.Weather
             }
    end

    test "refuses duplicates and entries that cannot be described" do
      assert {:error, %Error{kind: :configuration, message: duplicate}} =
               Dispatch.map([AgentCall.TestTools.Weather, AgentCall.TestTools.Duplicate])

      assert duplicate =~ "forecast"

      assert {:error, %Error{kind: :configuration}} = Dispatch.map(["not a tool entry"])
      assert {:error, %Error{kind: :configuration}} = Dispatch.map([String])
      assert {:error, %Error{kind: :configuration}} = Dispatch.map(:not_a_list)
    end

    test "runs calls in order and renders success and failure" do
      calls = [
        %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}},
        %LlmCall.ToolCall{id: "call_2", name: "fail", arguments: %{}}
      ]

      tools = %{
        "echo" => AgentCall.TestTools.Echo,
        "fail" => AgentCall.TestTools.Fail
      }

      assert {:ok, results} = Dispatch.run_serial(calls, tools, options([]))

      assert results == [
               %LlmCall.ToolResult{call_id: "call_1", name: "echo", content: "hi"},
               %LlmCall.ToolResult{
                 call_id: "call_2",
                 name: "fail",
                 content: ":nope",
                 is_error: true
               }
             ]
    end

    test "names a missing runner in an error result" do
      call = %LlmCall.ToolCall{id: "call_1", name: "missing", arguments: %{}}

      assert {:ok, [%LlmCall.ToolResult{call_id: "call_1", is_error: true, content: content}]} =
               Dispatch.run_serial([call], %{}, options([]))

      assert content =~ "missing"
    end

    test "a renderer that returns a non-binary is a tool error" do
      call = %LlmCall.ToolCall{id: "call_1", name: "echo", arguments: %{"text" => "hi"}}
      config = options(format_result: fn _value -> :not_a_binary end)

      assert {:error, %Error{kind: :tool, message: message}} =
               Dispatch.run_serial([call], %{"echo" => AgentCall.TestTools.Echo}, config)

      assert message =~ "format_result"
    end
  end

  test "a broken renderer ends the run as a tool error" do
    put_echo_turn()
    request = request([AgentCall.TestTools.Echo])

    assert {:error, %Error{kind: :tool}} =
             AgentCall.run(TestProvider.for_test(), request,
               format_result: fn _value -> :nope end
             )
  end

  test "a provider refusal becomes an llm error with the cause" do
    assert {:error, %Error{kind: :llm, cause: %LlmCall.Error{}}} =
             AgentCall.run(TestProvider.for_test(), request([]), codec: :missing)
  end

  test "run/3 refuses invalid arguments as configuration errors" do
    assert {:error, %Error{kind: :configuration}} = AgentCall.run(nil, nil, [])

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(TestProvider.for_test(), request([]), :not_options)
  end

  defp put_echo_turn do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      response(Fixtures.openai_chat_text("done"))
    ])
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

  defp options(opts) do
    {:ok, config} = Options.run(opts)
    config
  end
end
