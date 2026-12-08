defmodule AgentCall.AgentToolIntegrationTest do
  @moduledoc """
  The agent-as-tool helper inside the outer loop: design §24.5–§24.7.

  A normal `ToolCall` module calls `AgentCall.AgentTool.run/4`, and the outer
  `AgentCall.run/3` dispatches it like any other tool. The fixture server
  scripts the outer call, the inner run and the outer final answer, so these
  tests prove the outer model receives the inner final text, the outer
  transcript and telemetry describe one tool call, and an inner pause never
  becomes an outer `Pending`.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Event, Fixtures, Pending, Result, TestHTTPServer, TestProvider, TestTools}
  alias LlmCall.{Content, Message, Request, StreamEvent, ToolResult}

  @events [
    [:agent_call, :run, :start],
    [:agent_call, :run, :stop],
    [:agent_call, :tool, :start],
    [:agent_call, :tool, :stop]
  ]

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "an outer call runs the inner agent and its text is the outer tool result" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "inner tool"}, "inner_1")),
      response(Fixtures.openai_chat_text("inner answer")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    attach_handler()

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), outer_request([TestTools.ResearchAgent]),
               run_id: "outer-run"
             )

    assert LlmCall.Response.text(result.response) == "outer final"
    assert result.run_id == "outer-run"

    # The inner tool ran once; the outer transcript carries one tool result
    # whose text is the inner final answer, and the outer model's next request
    # reads that text.
    assert TestTools.Counter.calls() == 1
    assert [_, _, %Message{role: :user, content: [tool_result]}, _] = result.transcript

    assert %ToolResult{name: "research", content: "inner answer", is_error: false} = tool_result

    assert [_, inner_call, inner_final, outer_final] = TestHTTPServer.requests()

    assert %{"messages" => inner_messages} = JSON.decode!(inner_call.body)
    assert Enum.map(inner_messages, &wire_text/1) == ["Research: elixir"]

    assert %{"messages" => final_messages} = JSON.decode!(inner_final.body)
    assert %{"role" => "tool", "content" => "inner tool"} = List.last(final_messages)

    assert %{"messages" => outer_messages} = JSON.decode!(outer_final.body)
    assert %{"role" => "tool", "content" => "inner answer"} = List.last(outer_messages)

    # The outer `:tool` span is the outer run's; the inner spans are the inner
    # run's supplied id, so the two never share a run id.
    messages = telemetry_messages()

    assert Enum.map(spans(messages, :run, :start), fn {_measurements, metadata} ->
             metadata.run_id
           end) == ["outer-run", "inner-run"]

    assert Enum.sort(
             for {_measurements, metadata} <- spans(messages, :tool, :start),
                 do: {metadata.run_id, metadata.tool}
           ) == [{"inner-run", "count"}, {"outer-run", "research"}]

    assert [%{run_id: "outer-run", module: TestTools.ResearchAgent, outcome: :ok}] =
             for(
               {_measurements, metadata} <- spans(messages, :tool, :stop),
               metadata.run_id == "outer-run",
               do: metadata
             )
  end

  test "an inner streamed run forwards provider_on_event and the outer observer sees the outer loop only" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      stream(Fixtures.openai_chat_text_stream(["inner ", "answer"])),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               outer_request([TestTools.StreamingResearchAgent]),
               run_id: "outer-run",
               on_event: on_event
             )

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [tool_result]}, _] = result.transcript
    assert %ToolResult{name: "research", content: "inner answer", is_error: false} = tool_result

    # The inner run streamed, so the inner turn's raw provider events reached the
    # forwarded observer in order.
    assert Enum.map(raw_events(), & &1.type) == [
             :text_delta,
             :text_delta,
             :message_delta,
             :message_delta,
             :message_stop
           ]

    # The outer observer is untouched: it reports the outer loop, whose tool
    # phase is one call.
    outer_events = events()
    outer_types = Enum.map(outer_events, & &1.type)

    assert hd(outer_types) == :run_started
    assert List.last(outer_types) == :finished
    assert Enum.count(outer_types, &(&1 == :tool_result)) == 1
    refute Enum.any?(outer_events, &(&1.type in [:text_delta, :thinking_delta]))
  end

  test "an outer gated agent tool pauses and runs the inner agent only after resume" do
    TestHTTPServer.put_responses([outer_call("research", %{"topic" => "elixir"})])

    request = outer_request([TestTools.GatedResearchAgent])

    assert {:pending, %Pending{kind: :approval, remaining: [head]} = pending} =
             AgentCall.run(TestProvider.for_test(), request, run_id: "outer-run")

    assert head.name == "research"
    assert TestTools.Counter.calls() == 0
    assert [_outer_request] = TestHTTPServer.requests()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_text("inner answer")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [%ToolResult{content: "inner answer"}]}, _] =
             result.transcript

    # Request one was the outer call; the inner run's request only exists after
    # the resume, and the outer final request follows it.
    assert [_, _inner_request, _outer_final] = TestHTTPServer.requests()
  end

  test "an inner approval is resolved by on_pending and never becomes an outer Pending" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "gated"}, "inner_1")),
      response(Fixtures.openai_chat_text("inner approved")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end
    attach_handler()

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), outer_request([TestTools.ResearchAgent]),
               run_id: "outer-run",
               on_event: on_event
             )

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [%ToolResult{content: "inner approved"}]}, _] =
             result.transcript

    # The outer observer sees the outer tool only: the inner approval pause is
    # the helper's callback, not the outer loop's event.
    refute Enum.any?(events(), &(&1.type == :approval_required))

    # The inner gated call paused and then ran on the helper's resume; the
    # outer tool stays one successful call, so the inner pause never surfaces.
    messages = telemetry_messages()

    assert [%{tool: "gated", outcome: :pending}, %{tool: "gated", outcome: :ok}] =
             for(
               {_measurements, metadata} <- spans(messages, :tool, :stop),
               metadata.run_id == "inner-run",
               do: metadata
             )

    assert [%{run_id: "outer-run", tool: "research", outcome: :ok}] =
             for(
               {_measurements, metadata} <- spans(messages, :tool, :stop),
               metadata.run_id == "outer-run",
               do: metadata
             )

    assert [_, _, inner_final, _outer_final] = TestHTTPServer.requests()
    assert %{"messages" => inner_messages} = JSON.decode!(inner_final.body)
    assert %{"role" => "tool", "content" => "gated"} = List.last(inner_messages)
  end

  test "an inner run with no supplied run_id gets a generated id distinct from the outer run" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_text("inner answer")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    attach_handler()

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               outer_request([TestTools.GeneratedRunResearchAgent]),
               run_id: "outer-run"
             )

    assert LlmCall.Response.text(result.response) == "outer final"

    run_starts =
      for {_measurements, metadata} <- spans(telemetry_messages(), :run, :start),
          do: metadata

    assert [%{run_id: "outer-run"}, %{run_id: inner_id}] = run_starts

    assert is_binary(inner_id)
    assert inner_id != "outer-run"
  end

  test "an unresolved inner approval is an outer error result and the inner tool does not run" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "gated"}, "inner_1")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               outer_request([TestTools.UnresolvedResearchAgent]),
               run_id: "outer-run"
             )

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [tool_result]}, _] = result.transcript

    assert %ToolResult{name: "research", content: content, is_error: true} = tool_result
    assert content == inspect({:pending, :approval})
    assert TestTools.Counter.calls() == 0

    assert [_, _, outer_final] = TestHTTPServer.requests()
    assert %{"messages" => outer_messages} = JSON.decode!(outer_final.body)
    assert %{"role" => "tool", "content" => ^content} = List.last(outer_messages)
  end

  test "an empty inner final text is the outer (no output) tool result" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_text("")),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), outer_request([TestTools.ResearchAgent]), [])

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [tool_result]}, _] = result.transcript

    assert %ToolResult{name: "research", content: "(no output)", is_error: false} = tool_result
  end

  test "an inner turn-target input cancel is an error tool result naming the exhausted reason" do
    TestHTTPServer.put_responses([
      outer_call("research", %{"topic" => "elixir"}),
      response(Fixtures.openai_chat_text("outer final"))
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               outer_request([TestTools.CancellingResearchAgent]),
               run_id: "outer-run",
               on_event: on_event
             )

    assert LlmCall.Response.text(result.response) == "outer final"

    assert [_, _, %Message{role: :user, content: [tool_result]}, _] = result.transcript

    assert %ToolResult{name: "research", content: content, is_error: true} = tool_result

    assert content == inspect({:exhausted, {:input, :sub_agent_cancelled}, ""})

    # The inner turn paused before its first request and the cancel ended it:
    # only the outer call and the outer final answer were sent.
    assert [_, outer_final] = TestHTTPServer.requests()
    assert %{"messages" => outer_messages} = JSON.decode!(outer_final.body)
    assert %{"role" => "tool", "content" => ^content} = List.last(outer_messages)

    refute Enum.any?(events(), &(&1.type == :input_required))
  end

  @doc false
  def handle_event(event, measurements, metadata, parent) do
    send(parent, {:telemetry, event, measurements, metadata})
  end

  defp attach_handler do
    parent = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach_many(handler_id, @events, &__MODULE__.handle_event/4, parent)
    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp telemetry_messages do
    receive do
      {:telemetry, event, measurements, metadata} ->
        [{event, measurements, metadata} | telemetry_messages()]
    after
      0 -> []
    end
  end

  defp spans(messages, kind, phase) do
    for {[:agent_call, ^kind, ^phase], measurements, metadata} <- messages do
      {measurements, metadata}
    end
  end

  defp events do
    receive do
      {:event, %Event{} = event} -> [event | events()]
    after
      0 -> []
    end
  end

  defp raw_events do
    receive do
      {:raw, %StreamEvent{} = event} -> [event | raw_events()]
    after
      0 -> []
    end
  end

  defp outer_request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "Research elixir"}]}],
      tools: tools
    }
  end

  defp outer_call(name, arguments) do
    response(Fixtures.openai_chat_tool_call(name, arguments, "outer_1"))
  end

  defp wire_text(%{"content" => [%{"text" => text} | _rest]}), do: text

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end
end
