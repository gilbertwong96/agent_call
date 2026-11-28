defmodule AgentCall.PendingTest do
  @moduledoc """
  Pausing on approval and resuming the turn: design §9.3, §9.5 and §16.

  A pause is data, so these tests treat `%Pending{}` as the caller would: store
  it, serialize it, and hand it back to `AgentCall.resume/3` with a decision.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Error,
    Event,
    Fixtures,
    Input,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias Elixir.ToolCall.Approval
  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a Pending survives serialization and resumes with its counters and last usage" do
    TestHTTPServer.put_responses([
      tool_calls([{"count", %{"text" => "one"}, "call_1"}]),
      tool_calls([{"gated", %{"text" => "two"}, "call_2"}]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               []
             )

    assert pending.kind == :approval
    assert is_nil(pending.input)
    assert pending.steps == 2
    assert pending.tool_calls == 1
    assert pending.usage.input_tokens == 20
    assert pending.last_usage.input_tokens == 10

    restored = :erlang.binary_to_term(:erlang.term_to_binary(pending))

    assert restored == pending
    assert restored.last_usage == pending.last_usage

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), restored, approval: :granted)

    assert result.steps == 3
    assert result.tool_calls == 2
    assert result.usage.input_tokens == 30
    assert result.usage.output_tokens == 6
  end

  test "three calls, the second gated, resume into one user turn of results in call order" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"echo", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated, TestTools.Echo]),
               []
             )

    assert pending.steps == 1

    assert [
             %ToolResult{call_id: "call_1", name: "count", content: "one"},
             nil,
             nil
           ] = pending.results

    assert [%ToolCall{id: "call_2", name: "gated"}, %ToolCall{id: "call_3", name: "echo"}] =
             pending.remaining

    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    # The first call in the turn ran once, before the pause; re-dispatch starts
    # at the paused call.
    assert TestTools.Counter.calls() == 1

    assert [_, %Message{role: :assistant}, %Message{role: :user, content: results}, _] =
             result.transcript

    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.name) == ["count", "gated", "echo"]
    assert Enum.map(results, & &1.content) == ["one", "two", "three"]

    # The canonical user turn is the only one; the Chat codec turns it into its
    # own one-wire-message-per-result shape, in the same order.
    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => [_initial, wire_assistant | wire_results]} = JSON.decode!(second.body)
    assert wire_assistant["role"] == "assistant"

    assert Enum.map(wire_results, & &1["role"]) == ["tool", "tool", "tool"]
    assert Enum.map(wire_results, & &1["tool_call_id"]) == ["call_1", "call_2", "call_3"]
    assert Enum.map(wire_results, & &1["content"]) == ["one", "two", "three"]

    assert result.steps == 2
    assert result.tool_calls == 3
  end

  test "a denied head is an is_error result naming the refusal and the turn continues" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"echo", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Echo, TestTools.Gated, TestTools.Counting]),
               []
             )

    assert TestTools.Counter.calls() == 0

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :denied)

    # The denied call never runs; the call after it still does.
    assert TestTools.Counter.calls() == 1

    assert [_, _, %Message{role: :user, content: [echo, denied, counted]}, _] = result.transcript

    refute echo.is_error
    assert denied.is_error
    assert denied.name == "gated"
    assert denied.content =~ "approval_denied"
    refute counted.is_error
    assert counted.name == "count"
    assert counted.content == "three"

    assert [_, second] = TestHTTPServer.requests()

    assert %{"messages" => [_initial, _assistant, _echo, wire_denied | _]} =
             JSON.decode!(second.body)

    assert wire_denied["tool_call_id"] == "call_2"
    assert wire_denied["content"] =~ "approval_denied"

    assert result.steps == 2
    assert result.tool_calls == 3
  end

  test "the resume decision overrides tool_opts for the head call only" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"echo", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"gated", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Echo, TestTools.Gated]),
               []
             )

    assert {:ok, %Result{transcript: transcript}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               tool_opts: [approval: :denied]
             )

    assert [_, _, %Message{role: :user, content: [echo, head, rest]}, _] = transcript

    refute echo.is_error
    refute head.is_error
    assert head.content == "two"

    # The rest of the turn keeps `tool_opts:` unchanged, denial included.
    assert rest.is_error
    assert rest.content =~ "approval_denied"
  end

  test "resume/3 rejects a missing approval decision without emitting events" do
    on_event = fn _event -> send(self(), :event) end

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(TestProvider.for_test(), %Pending{request: request([])},
               on_event: on_event
             )

    assert mailbox() == []
  end

  test "a Pending whose approval does not match the head call is refused before any call" do
    TestHTTPServer.put_response(tool_calls([{"gated", %{"text" => "two"}, "call_2"}]))

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]), [])

    on_event = fn event -> send(self(), {:event, event}) end

    wrong_tool = %{pending | approval: %{pending.approval | tool: "echo"}}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(TestProvider.for_test(), wrong_tool,
               approval: :granted,
               on_event: on_event
             )

    wrong_args = %{pending | approval: %{pending.approval | args: %{"text" => "other"}}}

    assert {:error, %Error{kind: :configuration}} =
             AgentCall.resume(TestProvider.for_test(), wrong_args,
               approval: :granted,
               on_event: on_event
             )

    assert [_] = TestHTTPServer.requests()
    assert mailbox() == []
  end

  test "a malformed Pending names the field that is wrong" do
    call = %ToolCall{id: "call_1", name: "echo", arguments: %{}}

    approval = %Approval.Request{
      id: "approval_1",
      module: TestTools.Echo,
      tool: "echo",
      args: %{},
      inserted_at: DateTime.utc_now()
    }

    valid = %Pending{
      kind: :approval,
      request: request([]),
      approval: approval,
      transcript: [%Message{role: :assistant, content: [call]}],
      results: [nil],
      remaining: [call]
    }

    assert {:error, %Error{kind: :configuration, message: request_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | request: nil},
               approval: :granted
             )

    assert request_message =~ "Pending.request"

    assert {:error, %Error{kind: :configuration, message: fake_request_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{valid | request: %{__struct__: Request}},
               approval: :granted
             )

    assert fake_request_message =~ "Pending.request"

    assert {:error, %Error{kind: :configuration, message: approval_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | approval: :nope},
               approval: :granted
             )

    assert approval_message =~ "Pending.approval"

    assert {:error, %Error{kind: :configuration, message: remaining_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | remaining: :nope},
               approval: :granted
             )

    assert remaining_message =~ "Pending.remaining"

    assert {:error, %Error{kind: :configuration, message: remaining_element_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{valid | remaining: [call, :bad]},
               approval: :granted
             )

    assert remaining_element_message =~
             "Pending.remaining contains a non-%LlmCall.ToolCall{} element: :bad"

    assert {:error, %Error{kind: :configuration, message: input_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{valid | input: %Input{source: :model, prompt: :stale}},
               approval: :granted
             )

    assert input_message =~ "an approval pause must have input: nil"

    assert {:error, %Error{kind: :configuration, message: results_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | results: :nope},
               approval: :granted
             )

    assert results_message =~ "Pending.results is not a list"

    assert {:error, %Error{kind: :configuration, message: result_slot_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{
                 valid
                 | transcript: [%Message{role: :assistant, content: [call, call]}],
                   results: [:bad, nil]
               },
               approval: :granted
             )

    assert result_slot_message =~
             "Pending.results contains a non-%LlmCall.ToolResult{} slot: :bad"

    assert {:error, %Error{kind: :configuration, message: length_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | results: []}, approval: :granted)

    assert length_message =~ "0 slot(s) for 1 assistant tool call(s)"

    assert {:error, %Error{kind: :configuration, message: nil_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{
                 valid
                 | transcript: [%Message{role: :assistant, content: [call, call]}],
                   results: [nil, nil]
               },
               approval: :granted
             )

    assert nil_message =~ "2 nil slot(s) for 1 remaining call(s)"

    assert {:error, %Error{kind: :configuration, message: transcript_message}} =
             AgentCall.resume(
               TestProvider.for_test(),
               %{valid | transcript: [%Message{role: :user, content: []}]},
               approval: :granted
             )

    assert transcript_message =~ "Pending.transcript must end with the paused assistant turn"

    assert {:error, %Error{kind: :configuration, message: run_id_message}} =
             AgentCall.resume(TestProvider.for_test(), %{valid | run_id: 123}, approval: :granted)

    assert run_id_message =~ "Pending.run_id"
  end

  test "a later gated call in the same turn pauses again with the transcript unchanged" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"echo", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"gated", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Echo, TestTools.Gated]),
               []
             )

    assert {:pending, %Pending{} = again} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    assert again.transcript == pending.transcript

    assert [
             %ToolResult{call_id: "call_1"},
             %ToolResult{call_id: "call_2"},
             nil
           ] = again.results

    assert [%ToolCall{id: "call_3", name: "gated"}] = again.remaining
    assert again.steps == pending.steps
    assert again.tool_calls == 2
    assert again.usage == pending.usage
    assert again.last_usage == pending.last_usage
    assert again.approval.tool == "gated"
    assert again.approval.args == %{"text" => "three"}

    # The new Pending is itself resumable.
    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), again, approval: :granted)

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]

    assert result.steps == 2
    assert result.tool_calls == 3
  end

  test "lowering max_steps below pending.steps finishes the turn, then stops before the next request" do
    TestHTTPServer.put_responses([
      tool_calls([{"count", %{"text" => "one"}, "call_1"}]),
      tool_calls([{"gated", %{"text" => "two"}, "call_2"}])
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               []
             )

    assert pending.steps == 2
    assert [_, _] = TestHTTPServer.requests()

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_steps: 1
             )

    # The paused turn finishes; the over-budget model turn never starts.
    assert [_, _] = TestHTTPServer.requests()
    assert result.halt_reason == :budget
    assert result.steps == 2
    assert result.tool_calls == 2
    assert result.response == nil
    assert result.stop_reason == nil

    assert [_, _, _, _, %Message{role: :user, content: [%ToolResult{name: "gated"}]}] =
             result.transcript
  end

  test "a resumed run is announced, re-announces the paused call, and finishes exactly once" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"echo", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated, TestTools.Echo]),
               run_id: "run_resumed",
               on_event: on_event
             )

    assert pending.run_id == "run_resumed"

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               on_event: on_event
             )

    assert result.run_id == "run_resumed"

    {paused_events, resumed_events} =
      Enum.split_while(mailbox_events(), fn event ->
        event.type != :run_started or event.data.resumed? == false
      end)

    assert Enum.map(paused_events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    assert Enum.map(resumed_events, & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [
             run_started,
             head_started,
             head_result,
             rest_started,
             rest_result,
             checkpoint,
             step_started,
             step_finished,
             finished
           ] =
             resumed_events

    assert run_started.step == nil
    assert run_started.run_id == "run_resumed"
    assert Enum.all?(paused_events ++ resumed_events, &(&1.run_id == "run_resumed"))

    assert run_started.data == %{
             resumed?: true,
             stream?: false,
             max_steps: 8,
             max_concurrency: 1,
             tools: ["count", "echo", "gated"],
             context?: false,
             prompt?: false,
             cancel?: false,
             input_tools: []
           }

    assert %Event{step: 1, data: %{call: %ToolCall{id: "call_2", name: "gated"}}} = head_started

    assert %Event{step: 1, data: %{call: %ToolCall{id: "call_2"}, result: %ToolResult{}}} =
             head_result

    assert %Event{step: 1, data: %{call: %ToolCall{id: "call_3", name: "echo"}}} = rest_started

    assert %Event{step: 1, data: %{call: %ToolCall{id: "call_3"}, result: %ToolResult{}}} =
             rest_result

    # The head was announced under the paused turn's step before the pause, and
    # announced again under the same step by the resumed run.
    assert %Event{step: 1, data: %{call: paused_call}} = Enum.at(paused_events, 5)
    assert paused_call == head_started.data.call

    assert %Event{
             step: 1,
             data: %{checkpoint: %AgentCall.Checkpoint{steps: 1, tool_calls: 3}}
           } = checkpoint

    assert %Event{step: 2, data: %{}} = step_started
    assert %Event{step: 2, data: %{response: %LlmCall.Response{}}} = step_finished

    assert finished == List.last(resumed_events)

    assert finished.data == %{
             status: :ok,
             stop_reason: :end_turn,
             steps: 2,
             tool_calls: 3,
             halt_reason: nil
           }

    assert Enum.count(resumed_events, &(&1.type == :finished)) == 1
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

  defp tool_calls(calls), do: response(Fixtures.openai_chat_tool_calls(calls))

  defp text(text), do: response(Fixtures.openai_chat_text(text))

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  defp mailbox_events do
    for {:event, %Event{} = event} <- mailbox(), do: event
  end
end
