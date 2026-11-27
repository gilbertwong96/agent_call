defmodule AgentCall.EventsTest.Touch do
  @moduledoc false

  use ToolCall

  @doc """
  Leave a mailbox marker, then echo the text.

  ## Parameters
    * `text` - text
  """
  @spec touch(text :: String.t()) :: {:ok, String.t()}
  def touch(text) do
    send(self(), {:tool_effect, text})
    {:ok, text}
  end
end

defmodule AgentCall.EventsTest do
  @moduledoc """
  The live event stream of design §9.6.

  `on_event:` runs synchronously in the loop's process. It must return
  quickly: a blocking observer blocks the run, so these tests never measure
  observer timing, only order, payloads and outcome independence.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Error,
    Event,
    Fixtures,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias AgentCall.EventsTest.Touch
  alias LlmCall.{Content, Message, Request, Response, ToolCall, ToolResult}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a one-tool run emits the boundary events in order around the side effect" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("touch", %{"text" => "hi"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([Touch]),
               run_id: "run_events",
               on_event: on_event
             )

    messages = mailbox()

    assert tags(messages) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_effect,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    events = event_messages(messages)

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [
             run_started,
             first_started,
             first_finished,
             call_started,
             tool_result,
             checkpoint,
             second_started,
             second_finished,
             finished
           ] = events

    assert run_started.step == nil
    assert run_started.run_id == "run_events"
    assert Enum.all?(events, &(&1.run_id == "run_events"))

    assert run_started.data == %{
             resumed?: false,
             stream?: false,
             max_steps: 8,
             max_concurrency: 1,
             tools: ["touch"],
             context?: false,
             prompt?: false,
             cancel?: false,
             input_tools: []
           }

    assert result.run_id == "run_events"

    assert %Event{step: 1, data: %{}} = first_started

    assert %Event{step: 1, data: %{response: %Response{} = first_response}} = first_finished

    assert [%ToolCall{} = call] = Response.tool_calls(first_response)
    assert call.id == "call_1"
    assert call.name == "touch"
    assert call.arguments == %{"text" => "hi"}

    assert call_started.step == 1

    assert call_started.data == %{call: call, module: Touch}

    assert tool_result.step == 1

    assert tool_result.data == %{
             call: call,
             result: %ToolResult{
               call_id: "call_1",
               name: "touch",
               content: "hi",
               is_error: false
             }
           }

    assert %Event{step: 1, data: %{checkpoint: %AgentCall.Checkpoint{} = state}} = checkpoint
    assert state.run_id == "run_events"
    assert state.steps == 1
    assert state.tool_calls == 1

    assert %Event{step: 2, data: %{}} = second_started

    assert %Event{step: 2, data: %{response: %Response{} = second_response}} = second_finished
    assert Response.text(second_response) == "done"

    assert finished.step == nil

    assert finished.data == %{
             status: :ok,
             stop_reason: :end_turn,
             steps: 2,
             tool_calls: 1,
             halt_reason: nil
           }

    assert result.steps == 2
    assert result.tool_calls == 1
  end

  test "a run stopped by the budget emits no tool events and ends :exhausted" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("touch", %{"text" => "hi"}))
    )

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([Touch]),
               on_event: on_event,
               max_steps: 1
             )

    messages = mailbox()

    assert tags(messages) == [:run_started, :step_started, :step_finished, :finished]
    refute Enum.any?(messages, &match?({:tool_effect, _text}, &1))

    events = event_messages(messages)
    assert %Event{data: %{max_steps: 1}} = hd(events)

    assert List.last(events).data == %{
             status: :exhausted,
             stop_reason: :tool_calls,
             steps: 1,
             tool_calls: 0,
             halt_reason: :budget
           }

    assert result.halt_reason == :budget
  end

  test "a pause announces the call, then :approval_required, then :finished(:pending)" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "approve?"}))
    )

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]),
               on_event: on_event
             )

    events = event_messages(mailbox())

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    assert [
             _run_started,
             _step_started,
             _step_finished,
             call_started,
             approval_required,
             finished
           ] = events

    assert %Event{step: 1, data: %{call: %ToolCall{name: "gated"}, module: TestTools.Gated}} =
             call_started

    assert %Event{step: 1, data: %{pending: ^pending}} = approval_required

    assert finished.data == %{
             status: :pending,
             stop_reason: nil,
             steps: 1,
             tool_calls: 0,
             halt_reason: nil
           }

    refute Enum.any?(events, &(&1.type == :tool_result))
  end

  test "a provider failure ends :error after the started step without a :step_finished" do
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:error, %Error{kind: :llm} = error} =
             AgentCall.run(TestProvider.for_test(), request([]),
               on_event: on_event,
               codec: :missing
             )

    events = event_messages(mailbox())

    assert Enum.map(events, & &1.type) == [:run_started, :step_started, :finished]

    assert List.last(events).data == %{
             status: :error,
             stop_reason: nil,
             steps: 0,
             tool_calls: 0,
             halt_reason: nil,
             error: error
           }
  end

  test "a dispatcher failure ends :error after :tool_call_started without a :tool_result" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("touch", %{"text" => "hi"}))
    )

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:error, %Error{kind: :tool} = error} =
             AgentCall.run(TestProvider.for_test(), request([Touch]),
               on_event: on_event,
               format_result: fn _value -> :not_a_binary end
             )

    messages = mailbox()

    assert tags(messages) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_effect,
             :finished
           ]

    assert List.last(event_messages(messages)).data == %{
             status: :error,
             stop_reason: nil,
             steps: 1,
             tool_calls: 0,
             halt_reason: nil,
             error: error
           }
  end

  test "an observer that raises does not change the outcome" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    on_event = fn _event -> raise "observer boom" end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: on_event)

    assert Response.text(result.response) == "pong"
  end

  test "an observer that throws is caught" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    on_event = fn _event -> throw(:observer_threw) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: on_event)

    assert Response.text(result.response) == "pong"
  end

  test "an observer that exits is caught" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    on_event = fn _event -> exit(:observer_exited) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: on_event)

    assert Response.text(result.response) == "pong"
  end

  test "validation failures emit no events" do
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(TestProvider.for_test(), request([Touch]),
               on_event: on_event,
               max_steps: 0
             )

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Weather, TestTools.Duplicate]),
               on_event: on_event
             )

    assert mailbox() == []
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

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  defp event_messages(messages) do
    for {:event, %Event{} = event} <- messages, do: event
  end

  defp tags(messages) do
    Enum.map(messages, fn
      {:event, %Event{type: type}} -> type
      {:tool_effect, _text} -> :tool_effect
    end)
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end
end
