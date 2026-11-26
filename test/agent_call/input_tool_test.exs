defmodule AgentCall.InputToolTest do
  @moduledoc """
  Model-initiated input: a marked module pauses, and `resume/3` answers the call.

  Design §22.3, §22.5 and §22.7. The marked `AgentCall.TestTools.Ask` records
  every invocation in `TestTools.Counter`, so a test that expects a pause fails
  if the dispatch ran the function instead.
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

  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult, ToolSpec}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a marked module's call pauses with the call, its spec and the question" do
    TestHTTPServer.put_response(tool_calls([{"ask", ask_args(), "call_1"}]))
    request = request([TestTools.Ask])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, [])

    assert pending.kind == :input
    assert pending.request == request
    assert pending.approval == nil
    assert pending.results == [nil]
    assert pending.steps == 1
    assert pending.tool_calls == 0
    assert pending.usage.input_tokens == 10
    assert pending.last_usage == pending.usage

    assert %Input{source: :model, prompt: nil, spec: %ToolSpec{} = spec} = pending.input
    assert %ToolCall{id: "call_1", name: "ask"} = call = pending.input.call
    assert call.arguments == ask_args()
    assert pending.input.target == {:tool, call}
    assert %DateTime{} = pending.input.inserted_at

    assert spec.name == "ask"
    assert spec.parameters["properties"]["question"]["type"] == "string"
    assert Enum.sort(spec.parameters["required"]) == ["options", "question"]

    assert pending.remaining == [call]

    assert [%Message{role: :user} = initial, %Message{role: :assistant, content: content}] =
             pending.transcript

    assert initial == hd(request.messages)
    assert Enum.map(content, & &1.name) == ["ask"]

    # The pause stops the turn: the function never ran and the model is not
    # asked again until resume/3.
    assert TestTools.Counter.calls() == 0
    assert [_request] = TestHTTPServer.requests()
  end

  test "the answer becomes the call's result and the next turn continues from pending.steps + 1" do
    TestHTTPServer.put_responses([
      tool_calls([{"ask", ask_args(), "call_1"}]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

    assert pending.steps == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:answer, "staging"})

    assert TestTools.Counter.calls() == 0

    assert [initial, %Message{role: :assistant}, %Message{role: :user, content: results}, final] =
             result.transcript

    assert initial == hd(pending.transcript)

    assert results == [
             %ToolResult{
               call_id: "call_1",
               name: "ask",
               content: "staging",
               is_error: false
             }
           ]

    assert final.role == :assistant
    assert LlmCall.Response.text(result.response) == "done"
    assert result.steps == pending.steps + 1
    assert result.tool_calls == 1
    assert result.halt_reason == nil

    # The answer is the call's result on the wire: the next request carries it
    # as the `tool` message answering call_1.
    assert [_, second] = TestHTTPServer.requests()
    assert %{"messages" => [_initial, _assistant, wire_result]} = JSON.decode!(second.body)
    assert wire_result["role"] == "tool"
    assert wire_result["tool_call_id"] == "call_1"
    assert wire_result["content"] == "staging"
  end

  test "the input marker wins over an approval policy in tool_opts" do
    TestHTTPServer.put_response(tool_calls([{"ask", ask_args(), "call_1"}]))

    assert {:pending, %Pending{kind: :input}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]),
               tool_opts: [approval: :granted]
             )

    assert TestTools.Counter.calls() == 0
  end

  test "a marked call after a normal call pauses with the results so far" do
    TestHTTPServer.put_response(
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"ask", ask_args(), "call_2"}
      ])
    )

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Ask]),
               []
             )

    assert pending.kind == :input
    assert [%ToolResult{call_id: "call_1", content: "one"}, nil] = pending.results
    assert [%ToolCall{id: "call_2"}] = pending.remaining
    assert pending.tool_calls == 1
    assert TestTools.Counter.calls() == 1
  end

  test "a cancelled input is an is_error result naming the cancellation and the turn continues" do
    TestHTTPServer.put_responses([
      tool_calls([{"ask", ask_args(), "call_1"}]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:cancel, :closed})

    assert [_, _, %Message{role: :user, content: [cancelled]}, _] = result.transcript
    assert cancelled.is_error
    assert cancelled.call_id == "call_1"
    assert cancelled.name == "ask"
    assert cancelled.content =~ "input_cancelled"
    assert cancelled.content =~ ":closed"

    assert TestTools.Counter.calls() == 0
    assert [_, second] = TestHTTPServer.requests()

    assert %{"messages" => [_, _, %{"content" => content, "tool_call_id" => "call_1"}]} =
             JSON.decode!(second.body)

    assert content =~ "input_cancelled"
    assert result.steps == pending.steps + 1
  end

  test "the answer is rendered with format_result, capped, and blank becomes (no output)" do
    cases = [
      {[input: {:answer, "staging"}, format_result: fn value -> "[" <> value <> "]" end],
       "[staging]"},
      {[input: {:answer, %{choice: "a"}}], ~s(%{choice: "a"})},
      {[input: {:answer, " \n\t"}], "(no output)"},
      {[input: {:answer, "abcdefgh"}, max_result_bytes: 4], "abcd\n[truncated]"}
    ]

    for {opts, expected} <- cases do
      TestHTTPServer.put_responses([
        tool_calls([{"ask", ask_args(), "call_1"}]),
        text("done")
      ])

      assert {:pending, %Pending{} = pending} =
               AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

      assert {:ok, %Result{transcript: [_, _, %Message{content: [answered]}, _]}} =
               AgentCall.resume(TestProvider.for_test(), pending, opts)

      assert answered.content == expected
      refute answered.is_error
    end
  end

  test "a marked input call whose arguments did not parse is an error result, not a pause" do
    TestHTTPServer.put_responses([
      respond(Fixtures.openai_chat_invalid_arguments("ask")),
      text("done")
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

    assert [
             _,
             %Message{role: :assistant, content: [call]},
             %Message{role: :user, content: [failed]},
             _
           ] =
             result.transcript

    refute is_nil(call.arguments_error)
    assert failed.is_error
    assert failed.name == "ask"
    assert failed.content =~ "invalid arguments"

    # The pause was skipped, so the model could repair the call in the next turn.
    assert TestTools.Counter.calls() == 0
    assert [_, _] = TestHTTPServer.requests()
    assert result.steps == 2
  end

  test "a normal module is not intercepted" do
    TestHTTPServer.put_responses([
      tool_calls([{"count", %{"text" => "one"}, "call_1"}]),
      text("done")
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]), [])

    assert TestTools.Counter.calls() == 1

    assert [_, _, %Message{role: :user, content: [counted]}, _] = result.transcript

    assert counted == %ToolResult{
             call_id: "call_1",
             name: "count",
             content: "one",
             is_error: false
           }

    assert result.tool_calls == 1
  end

  test "an input pause announces the call, requires input and finishes pending" do
    TestHTTPServer.put_responses([
      tool_calls([{"ask", ask_args(), "call_1"}]),
      text("done")
    ])

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]),
               run_id: "run_input_tool",
               on_event: on_event
             )

    paused_events = events()

    assert Enum.map(paused_events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :input_required,
             :finished
           ]

    [run_started, _step_started, _step_finished, call_started, input_required, finished] =
      paused_events

    assert run_started.run_id == "run_input_tool"
    assert Enum.all?(paused_events, &(&1.run_id == "run_input_tool"))

    assert run_started.data == %{
             resumed?: false,
             stream?: false,
             max_steps: 8,
             max_concurrency: 1,
             tools: ["ask"],
             context?: false,
             prompt?: false,
             cancel?: false,
             input_tools: ["ask"]
           }

    assert %Event{step: 1, data: %{call: call, module: TestTools.Ask}} = call_started
    assert call == pending.input.call
    assert %Event{step: 1, data: %{pending: ^pending}} = input_required

    assert %Event{
             step: nil,
             data: %{
               status: :pending,
               stop_reason: nil,
               steps: 1,
               tool_calls: 0,
               halt_reason: nil
             }
           } = finished

    # A Pending is data: it survives serialization and the restored pause is
    # resumable.
    restored = :erlang.binary_to_term(:erlang.term_to_binary(pending))
    assert restored == pending

    assert {:ok, %Result{steps: 2}} =
             AgentCall.resume(TestProvider.for_test(), restored,
               input: {:answer, "staging"},
               on_event: on_event
             )

    assert [resumed_started | _] =
             Enum.drop_while(events(), &(&1.type != :run_started or &1.data.resumed? == false))

    assert resumed_started.data.input_tools == ["ask"]
    assert resumed_started.data.prompt? == false
  end

  test "a later input call in the same turn pauses again with the answers so far" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"ask", ask_args(), "call_1"},
        {"ask", %{"question" => "and again?", "options" => ["yes"]}, "call_2"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = first} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

    assert {:pending, %Pending{} = second} =
             AgentCall.resume(TestProvider.for_test(), first, input: {:answer, "staging"})

    assert second.kind == :input
    assert second.steps == first.steps
    assert second.transcript == first.transcript
    assert [%ToolResult{content: "staging"}, nil] = second.results
    assert [%ToolCall{id: "call_2"}] = second.remaining
    assert second.tool_calls == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), second, input: {:answer, "yes"})

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2"]
    assert Enum.map(results, & &1.content) == ["staging", "yes"]
    assert result.steps == 2
    assert result.tool_calls == 2
  end

  test "resume/3 refuses a decision that does not match the pause kind" do
    TestHTTPServer.put_response(tool_calls([{"ask", ask_args(), "call_1"}]))
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = input_pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), on_event: on_event)

    assert {:error, %Error{kind: :configuration, message: input_message}} =
             AgentCall.resume(TestProvider.for_test(), input_pending,
               approval: :granted,
               on_event: on_event
             )

    assert input_message =~ "input:"
    _ = events()

    TestHTTPServer.put_response(tool_calls([{"gated", %{"text" => "ok"}, "call_2"}]))

    assert {:pending, %Pending{kind: :approval} = approval_pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]), [])

    assert {:error, %Error{kind: :configuration, message: approval_message}} =
             AgentCall.resume(TestProvider.for_test(), approval_pending,
               input: {:answer, "x"},
               on_event: on_event
             )

    assert approval_message =~ "approval:"

    assert {:error, %Error{kind: :configuration, message: kind_message}} =
             AgentCall.resume(TestProvider.for_test(), %{input_pending | kind: :other},
               approval: :granted,
               on_event: on_event
             )

    assert kind_message =~ "Pending.kind"

    # Both refusals happened before anything ran: the two runs' own requests are
    # the only ones, and no event followed.
    assert [_, _] = TestHTTPServer.requests()
    assert events() == []
  end

  test "a head call that differs from the pause's call is refused before anything runs" do
    TestHTTPServer.put_response(tool_calls([{"ask", ask_args(), "call_1"}]))
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), on_event: on_event)

    [head] = pending.remaining
    _ = events()

    tampered = [
      %{pending | remaining: [%{head | id: "call_9"}]},
      %{pending | remaining: [%{head | name: "other"}]},
      %{pending | remaining: [%{head | arguments: %{"question" => "changed"}}]},
      %{pending | input: %{pending.input | call: %{head | id: "call_9"}}}
    ]

    for wrong <- tampered do
      assert {:error, %Error{kind: :configuration, message: message}} =
               AgentCall.resume(TestProvider.for_test(), wrong,
                 input: {:answer, "staging"},
                 on_event: on_event
               )

      assert message =~ "Pending.input.call"
    end

    assert [_request] = TestHTTPServer.requests()
    assert events() == []
  end

  test "a malformed input pause names the field that is wrong" do
    TestHTTPServer.put_response(tool_calls([{"ask", ask_args(), "call_1"}]))

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), [])

    cases = [
      {%{pending | input: :nope}, "Pending.input"},
      {%{pending | input: %{pending.input | target: :somewhere}}, "Pending.input.target"},
      {%{pending | input: %{pending.input | call: nil}}, "Pending.input.call"},
      {%{pending | remaining: []}, "no call left"},
      {%{pending | results: :nope}, "Pending.results is not a list"},
      {%{pending | results: []}, "0 slot(s) for 1 assistant tool call(s)"},
      {%{pending | results: [nil, nil]}, "2 slot(s) for 1 assistant tool call(s)"},
      {%{pending | remaining: [hd(pending.remaining), hd(pending.remaining)]},
       "1 nil slot(s) for 2 remaining call(s)"}
    ]

    for {wrong, expected} <- cases do
      assert {:error, %Error{kind: :configuration, message: message}} =
               AgentCall.resume(TestProvider.for_test(), wrong, input: {:answer, "x"})

      assert message =~ expected
    end

    assert [_request] = TestHTTPServer.requests()
  end

  test "a hand-built turn-target input pause resumes as one user message" do
    TestHTTPServer.put_response(text("done"))

    turn_pending = %Pending{
      kind: :input,
      request: request([]),
      input: %Input{
        source: :policy,
        target: :turn,
        prompt: :question,
        inserted_at: DateTime.utc_now()
      },
      transcript: [%Message{role: :user, content: [%Content.Text{text: "go"}]}]
    }

    assert {:ok, %Result{steps: 1, transcript: transcript}} =
             AgentCall.resume(TestProvider.for_test(), turn_pending, input: {:answer, "x"})

    assert [
             %Message{role: :user, content: [%Content.Text{text: "go"}]},
             %Message{role: :user, content: [%Content.Text{text: "x"}]},
             %Message{role: :assistant}
           ] = transcript

    assert [_] = TestHTTPServer.requests()
  end

  test "a marked module with several tools makes every tool an input pause" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"environment", %{"question" => "which env?"}, "call_1"},
        {"confirm", %{"answer" => "yes"}, "call_2"}
      ]),
      text("done")
    ])

    request = request([TestTools.Preferences])

    names =
      AgentCall.TestTools.Preferences
      |> Elixir.ToolCall.describe()
      |> Enum.map(& &1.name)
      |> Enum.sort()

    assert names == ["confirm", "environment"]

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:pending, %Pending{kind: :input} = first} =
             AgentCall.run(TestProvider.for_test(), request, on_event: on_event)

    assert %Input{
             source: :model,
             call: %ToolCall{id: "call_1", name: "environment"}
           } = first.input

    assert %ToolSpec{name: "environment"} = first.input.spec
    assert Enum.map(first.remaining, & &1.name) == ["environment", "confirm"]

    [run_started | _] = events()
    assert run_started.data.input_tools == ["confirm", "environment"]

    assert {:pending, %Pending{kind: :input} = second} =
             AgentCall.resume(TestProvider.for_test(), first,
               input: {:answer, "staging"},
               on_event: on_event
             )

    assert %Input{
             source: :model,
             call: %ToolCall{id: "call_2", name: "confirm"}
           } = second.input

    assert %ToolSpec{name: "confirm"} = second.input.spec
    assert [%ToolResult{content: "staging"}, nil] = second.results
    assert second.tool_calls == 1

    assert {:ok, %Result{transcript: transcript}} =
             AgentCall.resume(TestProvider.for_test(), second,
               input: {:answer, "yes"},
               on_event: on_event
             )

    assert [_, _, %Message{role: :user, content: results}, _] = transcript
    assert Enum.map(results, & &1.name) == ["environment", "confirm"]
    assert Enum.map(results, & &1.content) == ["staging", "yes"]
    assert TestTools.Counter.calls() == 0
  end

  defp ask_args, do: %{"question" => "which env?", "options" => ["staging", "prod"]}

  defp request(tools) do
    %Request{
      model: "test",
      messages: [
        %Message{role: :user, content: [%Content.Text{text: "ping"}]}
      ],
      tools: tools
    }
  end

  defp tool_calls(calls), do: respond(Fixtures.openai_chat_tool_calls(calls))

  defp text(text), do: respond(Fixtures.openai_chat_text(text))

  defp respond(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}

  defp events do
    for {:event, %Event{} = event} <- mailbox(), do: event
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end
end
