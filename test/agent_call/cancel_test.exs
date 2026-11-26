defmodule AgentCall.CancelTest do
  @moduledoc """
  Cancellation at the safe boundaries and the run id, design §23.1 and §23.3.

  `cancel_when:` is a caller policy checked after the budget/context and before
  the request (`:turn`), and after the assistant response and before any tool
  starts (`:tools`). These tests prove the boundary: no request on a turn
  cancel, no tool on a tools cancel, and a cancel set while tools run is only
  seen at the next turn.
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

  alias LlmCall.{Content, Message, Request, Response, ToolCall, ToolResult}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "cancel_when at :turn before the first request stops with no request" do
    parent = self()
    request = request([])
    on_event = fn event -> send(parent, {:event, event}) end

    cancel_when = fn info ->
      send(parent, {:cancel_info, info})
      {:cancel, :stop_now}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               cancel_when: cancel_when,
               run_id: "run_turn",
               on_event: on_event
             )

    assert TestHTTPServer.requests() == []

    assert result.run_id == "run_turn"
    assert result.halt_reason == {:cancelled, :stop_now}
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.steps == 0
    assert result.tool_calls == 0
    assert result.transcript == request.messages

    assert_received {:cancel_info, info}
    assert info.phase == :turn
    assert info.step == 1
    assert info.max_steps == 8
    assert info.usage == nil
    assert info.request.messages == request.messages
    assert info.messages == request.messages
    assert info.calls == nil
    refute_received {:cancel_info, _}

    events = mailbox_events()

    assert Enum.map(events, & &1.type) == [:run_started, :finished]
    assert Enum.all?(events, &(&1.run_id == "run_turn"))

    assert %Event{run_id: "run_turn", data: %{cancel?: true}} = hd(events)

    assert %Event{
             run_id: "run_turn",
             data: %{status: :exhausted, halt_reason: {:cancelled, :stop_now}}
           } = List.last(events)
  end

  test "cancel_when at :turn after one completed turn reports that response and sends no new request" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    request = request([TestTools.Counting])

    cancel_when = fn
      %{phase: :tools} -> :cont
      %{phase: :turn, step: 1} -> :cont
      %{phase: :turn, step: 2} -> {:cancel, :enough}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               cancel_when: cancel_when,
               run_id: "run_after_turn"
             )

    assert [_first_request] = TestHTTPServer.requests()
    assert TestTools.Counter.calls() == 1

    assert result.run_id == "run_after_turn"
    assert result.halt_reason == {:cancelled, :enough}
    assert [%ToolCall{name: "count"}] = Response.tool_calls(result.response)
    assert result.stop_reason == :tool_calls
    assert result.steps == 1
    assert result.tool_calls == 1

    assert [initial, assistant, results] = result.transcript
    assert initial == hd(request.messages)
    assert %Message{role: :assistant} = assistant

    assert %Message{role: :user, content: [%ToolResult{name: "count", content: "one"}]} =
             results
  end

  test "cancel_when at :tools stops before any call with the assistant turn in the transcript" do
    parent = self()

    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}))
    )

    cancel_when = fn
      %{phase: :turn} ->
        :cont

      %{phase: :tools} = info ->
        send(parent, {:tools_info, info})
        {:cancel, :no_tools}
    end

    on_event = fn event -> send(parent, {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               cancel_when: cancel_when,
               on_event: on_event
             )

    assert [_first_request] = TestHTTPServer.requests()
    assert TestTools.Counter.calls() == 0

    assert result.halt_reason == {:cancelled, :no_tools}
    assert [%ToolCall{name: "count"}] = Response.tool_calls(result.response)
    assert result.stop_reason == :tool_calls
    assert result.steps == 1
    assert result.tool_calls == 0

    assert [_, %Message{role: :assistant, content: [%ToolCall{} = assistant_call]}] =
             result.transcript

    refute Enum.any?(result.transcript, &match?(%Message{content: [%ToolResult{}]}, &1))

    assert_received {:tools_info, info}
    assert info.phase == :tools
    assert info.step == 1
    assert info.max_steps == 8
    assert info.usage == result.response.usage
    assert info.messages == result.transcript
    assert info.request.messages == result.transcript
    assert info.calls == [assistant_call]
    refute_received {:tools_info, _}

    events = mailbox_events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :finished
           ]

    refute Enum.any?(events, &(&1.type in [:tool_call_started, :tool_result]))
  end

  test "a cancel set while tools run waits for the next turn" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    cancel_when = fn
      %{phase: :tools} ->
        :cont

      %{phase: :turn, step: 1} ->
        :cont

      %{phase: :turn} ->
        if TestTools.Counter.calls() > 0,
          do: {:cancel, :seen_after_tools},
          else: :cont
    end

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               cancel_when: cancel_when,
               on_event: on_event
             )

    assert [_first_request] = TestHTTPServer.requests()
    assert TestTools.Counter.calls() == 1

    assert result.halt_reason == {:cancelled, :seen_after_tools}
    assert result.steps == 1
    assert result.tool_calls == 1

    assert [_, _, %Message{role: :user, content: [%ToolResult{content: "one"}]}] =
             result.transcript

    event_types = Enum.map(mailbox_events(), & &1.type)
    assert :tool_result in event_types
    assert List.last(event_types) == :finished
  end

  test "the turn check runs after the context policy and sees its messages" do
    compacted = [%Message{role: :user, content: [%Content.Text{text: "compacted"}]}]

    context = fn _messages, _info -> {:cont, compacted} end

    cancel_when = fn info ->
      send(self(), {:cancel_info, info})
      {:cancel, :after_context}
    end

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]),
               context: context,
               cancel_when: cancel_when,
               on_event: on_event
             )

    assert_received {:cancel_info, info}
    assert info.messages == compacted
    assert info.request.messages == compacted
    assert result.transcript == compacted

    assert Enum.map(mailbox_events(), & &1.type) == [
             :run_started,
             :context_updated,
             :finished
           ]
  end

  test "a cancel policy that raises, throws, exits or answers malformed is a configuration error" do
    policies = [
      {"raises", fn _info -> raise "cancel boom" end},
      {"throws", fn _info -> throw(:cancel_boom) end},
      {"exits", fn _info -> exit(:cancel_boom) end},
      {"malformed", fn _info -> :stop end}
    ]

    for {_label, policy} <- policies do
      on_event = fn event -> send(self(), {:event, event}) end

      assert {:error, %Error{kind: :configuration} = error} =
               AgentCall.run(TestProvider.for_test(), request([]),
                 cancel_when: policy,
                 on_event: on_event
               )

      assert error.message =~ "cancel_when"

      events = mailbox_events()
      assert Enum.map(events, & &1.type) == [:run_started, :finished]
      assert %{status: :error, error: ^error} = List.last(events).data
    end

    assert TestHTTPServer.requests() == []
  end

  test "a supplied run_id is carried by the result and every event" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]),
               run_id: "run_supplied",
               on_event: on_event
             )

    assert result.run_id == "run_supplied"

    events = mailbox_events()
    refute events == []
    assert Enum.all?(events, &(&1.run_id == "run_supplied"))
    assert %Event{run_id: "run_supplied", data: %{cancel?: false}} = hd(events)
  end

  test "a generated run_id is a non-empty binary, unique per run and on every event" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:ok, %Result{} = first} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: on_event)

    assert is_binary(first.run_id)
    assert first.run_id != ""
    assert Enum.all?(mailbox_events(), &(&1.run_id == first.run_id))

    assert {:ok, %Result{} = second} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: on_event)

    assert is_binary(second.run_id)
    assert second.run_id != first.run_id
    assert Enum.all?(mailbox_events(), &(&1.run_id == second.run_id))
  end

  test "a Pending carries the run_id through term_to_binary and resume" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "approve"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]),
               run_id: "run_pending",
               on_event: on_event
             )

    assert pending.run_id == "run_pending"
    assert Enum.all?(mailbox_events(), &(&1.run_id == "run_pending"))

    restored = :erlang.binary_to_term(:erlang.term_to_binary(pending))
    assert restored == pending
    assert restored.run_id == "run_pending"

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), restored,
               approval: :granted,
               on_event: on_event
             )

    assert result.run_id == "run_pending"

    resumed_events = mailbox_events()
    refute resumed_events == []
    assert Enum.all?(resumed_events, &(&1.run_id == "run_pending"))
    assert %Event{run_id: "run_pending", data: %{resumed?: true}} = hd(resumed_events)
  end

  test "resume/3 accepts and re-supplies cancel_when at the turn boundary" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "approve"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    request = request([TestTools.Gated])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, run_id: "run_resume_cancel")

    cancel_when = fn
      %{phase: :tools} -> :cont
      %{phase: :turn} -> {:cancel, :resume_cancel}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               cancel_when: cancel_when
             )

    assert [_only_initial_request] = TestHTTPServer.requests()
    assert result.run_id == "run_resume_cancel"
    assert result.halt_reason == {:cancelled, :resume_cancel}
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.steps == 1
    assert result.tool_calls == 1

    assert [
             _,
             _,
             %Message{role: :user, content: [%ToolResult{name: "gated", content: "approve"}]}
           ] =
             result.transcript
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

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp mailbox_events do
    receive do
      {:event, %Event{} = event} -> [event | mailbox_events()]
    after
      0 -> []
    end
  end
end
