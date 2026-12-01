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

  test "a throwing runner becomes a result the model can read" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("sorry"))
    ])

    tool = weather(fn _, _, _ -> throw(:nope) end)

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert [%ToolResult{is_error: true, content: content}] = tool_results(result.transcript)
    assert content =~ "nope"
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

  test "a runner that answers a malformed pause is a broken dispatcher, not a crash" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"}))
    ])

    tool = weather(fn _, _, _ -> {:pending, :not_a_request} end)

    assert {:error, %Error{kind: :tool, message: message}} =
             AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert message =~ "weather"
    assert message =~ "ToolCall.Approval.Request"
  end

  test "a policy may narrow to the runtime entry itself and the request still holds a spec" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    tool = weather(fn _, _, _ -> {:ok, "sunny"} end)
    context = fn messages, _info -> {:cont, messages, [tool]} end
    prompt = fn %{phase: :turn} -> {:ask, :who_goes_there} end

    assert {:pending, pending} =
             AgentCall.run(TestProvider.for_test(), request([]),
               context: context,
               prompt: prompt,
               on_event: &send(self(), {:event, &1})
             )

    # What the policy handed back is a struct with a closure: the request must
    # carry its lowered spec, or the pause cannot be stored at all.
    assert [%ToolSpec{name: "weather"}] = pending.request.tools
    assert is_binary(AgentCall.Checkpoint.dump(pending))
  end

  test "a runtime tool narrowed away and granted again still runs" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn _, _, _ -> {:ok, "sunny"} end)

    # Turn 1 offers the module tool alone, so the runtime tool leaves the set;
    # turn 2 grants it back. Its runner has to survive the turn it was absent.
    context = fn messages, %{step: step} ->
      entries =
        case step do
          1 -> [AgentCall.TestTools.Echo]
          _granted -> [AgentCall.TestTools.Echo, spec()]
        end

      {:cont, messages, entries}
    end

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([AgentCall.TestTools.Echo, tool]),
               context: context
             )

    assert result.tool_calls == 2

    assert [%ToolResult{is_error: false}, %ToolResult{is_error: false, content: content}] =
             tool_results(result.transcript)

    assert content =~ "sunny"
  end

  test "two calls to a runtime tool run in one parallel wave" do
    TestHTTPServer.put_responses([
      response(
        Fixtures.openai_chat_tool_calls([
          {"weather", %{"city" => "Oslo"}, "call_1"},
          {"weather", %{"city" => "Rome"}, "call_2"}
        ])
      ),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = weather(fn "weather", %{"city" => city}, _opts -> {:ok, city} end)

    assert {:ok, result} =
             AgentCall.run(TestProvider.for_test(), request([tool]), max_concurrency: 2)

    assert result.tool_calls == 2
    assert Enum.sort(Enum.map(tool_results(result.transcript), & &1.content)) == ["Oslo", "Rome"]
  end

  test "a streamed turn calls a runtime tool" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call_stream("weather", %{"city" => "Oslo"})),
      stream(Fixtures.openai_chat_text_stream(["21.5"]))
    ])

    tool = weather(fn "weather", %{"city" => city}, _opts -> {:ok, city} end)

    assert {:ok, result} = AgentCall.run(TestProvider.for_test(), request([tool]), stream: true)

    assert result.tool_calls == 1
    assert Response.text(result.response) == "21.5"
    assert Enum.map(tool_results(result.transcript), & &1.content) == ["Oslo"]
  end

  test "new/3 refuses an option it does not read" do
    assert_raise ArgumentError, fn ->
      RuntimeTool.new(spec(), fn _, _, _ -> {:ok, nil} end, owner: MyApp)
    end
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

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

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
