defmodule AgentCall.RuntimeToolResumeTest do
  @moduledoc """
  A paused run with a runtime tool: the stored request keeps the specs, so the
  caller re-supplies the runners with `tools:`.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Checkpoint,
    Error,
    Fixtures,
    Pending,
    RuntimeTool,
    TestHTTPServer,
    TestProvider
  }

  alias LlmCall.{Message, Request, Response, ToolResult, ToolSpec}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    {:ok, counter} = Agent.start_link(fn -> 0 end)
    on_exit(fn -> if Process.alive?(counter), do: Agent.stop(counter) end)
    %{counter: counter}
  end

  test "an approved runtime call runs once after resume", %{counter: counter} do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = approvable(counter)

    assert {:pending, pending = %Pending{kind: :approval}} =
             AgentCall.run(TestProvider.for_test(), request([tool]), [])

    assert Agent.get(counter, & &1) == 0
    assert [%ToolSpec{name: "weather"}] = pending.request.tools

    assert {:ok, result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               tools: [tool],
               approval: :granted
             )

    assert result.tool_calls == 1
    assert Response.text(result.response) == "21.5"
    assert Agent.get(counter, & &1) == 1
    assert [%ToolResult{is_error: false, content: content}] = tool_results(result.transcript)
    assert content =~ "approved"
  end

  test "a runtime tool left out of resume degrades to the readable missing-runner result" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("sorry"))
    ])

    assert {:pending, pending} =
             AgentCall.run(TestProvider.for_test(), request([approvable()]), [])

    assert {:ok, result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    assert [%ToolResult{is_error: true, content: content}] = tool_results(result.transcript)
    assert content =~ "no runner module"
  end

  test "a supplied runtime tool the stored request never offered is ignored" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = approvable()
    stranger = RuntimeTool.new(%ToolSpec{name: "not_offered"}, fn _, _, _ -> {:ok, nil} end)

    assert {:pending, pending} = AgentCall.run(TestProvider.for_test(), request([tool]), [])

    # A caller passing its whole tool list must not have to filter it first: the
    # stored request decides what may be called.
    assert {:ok, result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               tools: [tool, stranger, AgentCall.TestTools.Echo],
               approval: :granted
             )

    assert result.tool_calls == 1
    assert [%ToolResult{is_error: false}] = tool_results(result.transcript)
  end

  test "a re-supplied spec that drifted from the stored one is a configuration error" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    assert {:pending, pending} =
             AgentCall.run(TestProvider.for_test(), request([approvable()]), [])

    drifted =
      RuntimeTool.new(
        %ToolSpec{name: "weather", description: "forecast", parameters: %{"type" => "object"}},
        fn _, _, _ -> {:ok, "other"} end
      )

    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               tools: [drifted],
               approval: :granted
             )

    assert message =~ "weather"
    assert [_first_request] = TestHTTPServer.requests()
  end

  test "resume_checkpoint takes the runners the checkpoint lost" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("first")),
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    tool = RuntimeTool.new(spec(), fn _, _, _ -> {:ok, "sunny"} end)

    assert {:ok, first} =
             AgentCall.run(TestProvider.for_test(), request([tool]),
               max_steps: 2,
               on_event: &send(self(), {:event, &1})
             )

    assert first.tool_calls == 1
    assert %Checkpoint{} = checkpoint = checkpoint_event()

    assert {:ok, result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               tools: [tool],
               max_steps: 4
             )

    # The resumed turn calls the same runtime tool again: the checkpoint carried
    # its spec, and `tools:` put the runner back.
    assert result.tool_calls == 2
    assert [_, %ToolResult{is_error: false}] = tool_results(result.transcript)
  end

  test "an inner agent's runtime tool still runs after an inner pause", %{counter: counter} do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("weather", %{"city" => "Oslo"})),
      response(Fixtures.openai_chat_text("21.5"))
    ])

    assert {:ok, "21.5"} =
             AgentCall.AgentTool.run(
               TestProvider.for_test(),
               request([approvable(counter)]),
               "go",
               on_pending: fn %Pending{kind: :approval} -> {:approval, :granted} end
             )

    # The helper re-supplies the inner runtime tools on the inner resume; without
    # that the approved call would answer the missing-runner result instead.
    assert Agent.get(counter, & &1) == 1
  end

  test "tools: is refused on run/3, where request.tools already carries them" do
    assert {:error, %Error{kind: :configuration, message: message}} =
             AgentCall.run(TestProvider.for_test(), request([]), tools: [])

    assert message =~ "unknown option: :tools"
  end

  # Runs the work only once it has been approved, and counts the work.
  defp approvable(counter \\ nil) do
    RuntimeTool.new(spec(), fn name, args, opts -> weather_runner(counter, name, args, opts) end)
  end

  defp weather_runner(counter, name, args, opts) do
    case Keyword.get(opts, :approval) do
      :granted -> grant(counter, args)
      nil -> request_approval(name, args)
      denied -> {:error, {:approval_denied, denied}}
    end
  end

  defp grant(counter, args) do
    if counter, do: Agent.update(counter, &(&1 + 1))
    {:ok, %{city: args["city"], verdict: "approved"}}
  end

  defp request_approval(name, args) do
    {:pending,
     ToolCall.Approval.request(
       __MODULE__,
       %ToolCall.IR.Tool{name: name},
       args,
       :needs_a_human,
       nil
     )}
  end

  defp spec do
    %ToolSpec{
      name: "weather",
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

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%LlmCall.Content.Text{text: "ping"}]}],
      tools: tools
    }
  end
end
