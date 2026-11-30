defmodule AgentCall.RuntimeToolTest do
  @moduledoc """
  Tools whose schema exists only at runtime: an MCP server's `inputSchema` or an
  extension manifest, with a function instead of a `ToolCall` module.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Checkpoint, Error, Fixtures, RuntimeTool, TestHTTPServer, TestProvider}
  alias LlmCall.{Message, Request, Response, ToolResult, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a tool with a runtime schema runs and its result reaches the transcript" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn "weather", %{"city" => city}, _opts -> {:ok, %{city: city, temp: 21.5}} end)

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert result.tool_calls == 1
    assert Response.text(result.response) == "21.5"
    assert [%ToolResult{is_error: false, content: content}] = tool_results(result.transcript)
    assert content =~ "Oslo"
  end

  test "the request carries the lowered spec, not the runtime entry" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn _, _, _ -> {:ok, "ok"} end)

    assert {:ok, _result} = AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert [first | _] = TestHTTPServer.requests()

    assert %{"tools" => [%{"type" => "function", "function" => function}]} =
             JSON.decode!(first.body)

    assert function["name"] == "weather"
  end

  test "a raising runner becomes a result the model can read" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("sorry"))
    ])

    tool = weather(fn _, _, _ -> raise "boom" end)

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert [%ToolResult{is_error: true, content: content}] = tool_results(result.transcript)
    assert content =~ "boom"
  end

  test "a runtime tool and a ToolCall module cannot declare the same name" do
    tool = RuntimeTool.new(spec("echo"), fn _, _, _ -> {:ok, nil} end)

    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.run(
               TestProvider.for_test(),
               request([AgentCall.TestTools.Echo, tool]),
               []
             )

    assert message =~ "duplicate tool name \"echo\""
  end

  test "a malformed entry names the runtime tool and its fault" do
    for {entry, fragment} <- [
          {%RuntimeTool{spec: %ToolSpec{}, run: fn _, _, _ -> {:ok, nil} end}, "named"},
          {%RuntimeTool{spec: spec(), run: fn _, _ -> {:ok, nil} end}, "3-arity"},
          {%RuntimeTool{spec: spec(), run: fn _, _, _ -> {:ok, nil} end, module: "pie"},
           "atom or nil"}
        ] do
      assert {:error, %Error{kind: :configuration, message: message}} =
               AgentCall.run(TestProvider.for_test(), request([entry]), [])

      assert message =~ fragment
    end
  end

  test "a context policy that narrows to the spec keeps the runtime runner" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn _, _, _ -> {:ok, "sunny"} end)

    # The policy may only return entries: the specs it was offered, not the
    # runner it cannot see. Narrowing must therefore carry the runner over by
    # name rather than rebuild a map without one.
    context = fn messages, _info -> {:cont, messages, [spec()]} end

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([tool]), context: context)

    assert result.tool_calls == 1
    assert [%ToolResult{is_error: false}] = tool_results(result.transcript)
  end

  test "a checkpoint from a runtime-tool run stores specs only and reloads" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn _, _, _ -> {:ok, "sunny"} end)

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([tool]),
               on_event: &send(self(), {:event, &1})
             )

    assert %AgentCall.Checkpoint{} = checkpoint = checkpoint_event()
    assert [%ToolSpec{name: "weather"}] = checkpoint.request.tools
    assert {:ok, %Checkpoint{}} = checkpoint |> Checkpoint.dump() |> Checkpoint.load()
  end

  defp weather(run), do: RuntimeTool.new(spec(), run)

  defp response(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}

  defp spec(name \\ "weather") do
    %ToolSpec{
      name: name,
      description: "forecast",
      parameters: %{
        "type" => "object",
        "properties" => %{"city" => %{"type" => "string"}},
        "required" => ["city"]
      }
    }
  end

  defp checkpoint_event do
    receive do
      {:event, %AgentCall.Event{type: :checkpoint, data: %{checkpoint: checkpoint}}} -> checkpoint
    after
      0 -> flunk("no :checkpoint event was emitted")
    end
  end

  defp tool_results(transcript) do
    for %Message{content: content} <- transcript,
        %ToolResult{} = result <- content,
        do: result
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%LlmCall.Content.Text{text: "ping"}]}],
      tools: tools
    }
  end
end
