defmodule AgentCall.ContextTest do
  @moduledoc """
  The caller-owned context policy of design §9.7 and §10 rule 4.

  The policy is caller code: the loop calls it after the budget check and
  before `:step_started`, may replace the transcript, and turns a raise, throw,
  exit or malformed return into a `:configuration` error instead of crashing.
  Nothing in the library counts tokens, looks up a model window, trims or
  summarizes.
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

  alias LlmCall.{Content, Message, Request, Response, ToolResult}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a pass-through policy sees the messages and emits no :context_updated" do
    respond(Fixtures.openai_chat_text("pong"))

    parent = self()
    request = request([])

    context = fn messages, info ->
      send(parent, {:context, messages, info})
      {:cont, messages}
    end

    on_event = fn event -> send(parent, {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               context: context,
               on_event: on_event
             )

    expected = request.messages
    assert_received {:context, ^expected, info}

    assert info == %{
             step: 1,
             max_steps: 8,
             usage: nil,
             request: %{request | messages: expected}
           }

    assert [http_request] = TestHTTPServer.requests()
    assert %{"messages" => [wire]} = JSON.decode!(http_request.body)
    assert wire["role"] == "user"
    assert wire["content"] == [%{"type" => "text", "text" => "ping"}]

    events = event_messages()
    assert Enum.map(events, & &1.type) == [:run_started, :step_started, :step_finished, :finished]
    assert hd(events).data.context? == true
    refute Enum.any?(events, &(&1.type == :context_updated))

    assert result.transcript ==
             request.messages ++ [%Message{role: :assistant, content: result.response.content}]
  end

  test "a compaction is sent to the provider, announced and becomes the transcript" do
    respond(Fixtures.openai_chat_text("done"))

    dropped = %Message{role: :user, content: [%Content.Text{text: "drop"}]}
    kept = %Message{role: :user, content: [%Content.Text{text: "keep"}]}
    request = request([], [dropped, kept])

    context = fn messages, _info -> {:cont, [List.last(messages)]} end
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               context: context,
               on_event: on_event
             )

    assert [http_request] = TestHTTPServer.requests()
    assert %{"messages" => [wire]} = JSON.decode!(http_request.body)
    assert wire["role"] == "user"
    assert wire["content"] == [%{"type" => "text", "text" => "keep"}]
    refute http_request.body =~ "drop"

    events = event_messages()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :context_updated,
             :step_started,
             :step_finished,
             :finished
           ]

    assert %Event{step: 1, data: %{before: 2, after: 1}} = Enum.at(events, 1)

    assert result.transcript ==
             [kept, %Message{role: :assistant, content: result.response.content}]
  end

  test "a stop before the first request is an exhausted run with no response" do
    request = request([])
    context = fn _messages, _info -> {:stop, :too_long} end
    on_event = fn event -> send(self(), {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               context: context,
               on_event: on_event
             )

    assert TestHTTPServer.requests() == []
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.steps == 0
    assert result.tool_calls == 0
    assert result.usage == nil
    assert result.halt_reason == {:context, :too_long}
    assert result.transcript == request.messages

    events = event_messages()
    assert Enum.map(events, & &1.type) == [:run_started, :finished]

    assert List.last(events).data == %{
             status: :exhausted,
             stop_reason: nil,
             steps: 0,
             tool_calls: 0,
             halt_reason: {:context, :too_long}
           }
  end

  test "a stop after a turn keeps the last response and its stop reason" do
    respond(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))

    request = request([TestTools.Echo])

    context = fn messages, info ->
      if info.step == 1, do: {:cont, messages}, else: {:stop, :too_long}
    end

    on_event = fn event -> send(self(), {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               context: context,
               on_event: on_event
             )

    assert [_] = TestHTTPServer.requests()
    assert %Response{} = result.response
    assert result.stop_reason == :tool_calls
    assert result.steps == 1
    assert result.tool_calls == 1
    assert result.halt_reason == {:context, :too_long}
    assert Enum.map(result.transcript, & &1.role) == [:user, :assistant, :user]
    assert Enum.at(result.transcript, 1).content == result.response.content

    assert Enum.map(event_messages(), & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :finished
           ]
  end

  test "the policy sees the step, budget, last usage and request messages" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    parent = self()

    context = fn messages, info ->
      send(parent, {:context, messages, info})
      {:cont, messages}
    end

    request = request([TestTools.Echo])

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request,
               context: context,
               max_steps: 4
             )

    assert_received {:context, first_messages, first_info}
    assert first_messages == request.messages
    assert first_info.step == 1
    assert first_info.max_steps == 4
    assert first_info.usage == nil
    assert first_info.request == %{request | messages: first_messages}

    assert_received {:context, second_messages, second_info}
    assert second_info.step == 2
    assert second_info.max_steps == 4
    assert %LlmCall.Usage{input_tokens: 10, output_tokens: 2} = second_info.usage
    assert second_info.request.messages == second_messages
    assert length(second_messages) == length(first_messages) + 2
    refute_received {:context, _, _}
  end

  test "a policy that raises, throws or exits is a configuration error" do
    request = request([])
    on_event = fn event -> send(self(), {:event, event}) end

    policies = [
      fn _messages, _info -> raise "policy boom" end,
      fn _messages, _info -> throw(:policy_boom) end,
      fn _messages, _info -> exit(:policy_boom) end
    ]

    for policy <- policies do
      TestHTTPServer.reset()

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), request,
                 context: policy,
                 on_event: on_event
               )

      assert TestHTTPServer.requests() == []

      events = event_messages()
      assert Enum.map(events, & &1.type) == [:run_started, :finished]

      assert %Event{data: %{status: :error, steps: 0, error: %Error{kind: :configuration}}} =
               List.last(events)
    end
  end

  test "a cont that also carries a tool list is accepted" do
    respond(Fixtures.openai_chat_text("done"))

    policy = fn messages, _info -> {:cont, messages, [TestTools.Echo]} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo, TestTools.Weather]),
               context: policy
             )
  end

  test "a cont with an empty tool list is accepted" do
    respond(Fixtures.openai_chat_text("done"))

    policy = fn messages, _info -> {:cont, messages, []} end

    assert {:ok, _result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: policy)
  end

  test "a cont with a non-list tool list is a configuration error without a request" do
    for entries <- [:nope, %{}, 42] do
      TestHTTPServer.reset()
      policy = fn messages, _info -> {:cont, messages, entries} end

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: policy)

      assert TestHTTPServer.requests() == []
    end
  end

  test "a malformed policy return is a configuration error without a request" do
    request = request([])
    on_event = fn event -> send(self(), {:event, event}) end

    returns = [
      {:cont, :bad},
      {:cont, []},
      {:cont, [:not_a_message]},
      # The three-element form checks its entries and its messages: a bad
      # message must not slip through on an otherwise valid tool set.
      {:cont, [], [TestTools.Echo]},
      {:cont, [:not_a_message], [TestTools.Echo]},
      {:stop},
      :bad
    ]

    for value <- returns do
      TestHTTPServer.reset()
      policy = fn _messages, _info -> value end

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.run(TestProvider.for_test(), request,
                 context: policy,
                 on_event: on_event
               )

      assert TestHTTPServer.requests() == []
      events = event_messages()
      assert Enum.map(events, & &1.type) == [:run_started, :finished]

      assert %Event{data: %{status: :error, error: %Error{kind: :configuration}}} =
               List.last(events)
    end
  end

  test "a policy that drops a tool result is not repaired and the rejection is an llm error" do
    rejection =
      response(
        JSON.encode!(%{
          "error" => %{
            "message" =>
              "An assistant message with 'tool_calls' must be followed by " <>
                "tool messages responding to each 'tool_call_id'",
            "type" => "invalid_request_error"
          }
        }),
        400
      )

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      rejection
    ])

    context = fn messages, info ->
      # The assistant turn keeps its tool call, but the user turn that answers
      # it is dropped. `llm_call` validates result -> call; it leaves a call
      # with no result alone, so the provider is the one that rejects it.
      if info.step == 1, do: {:cont, messages}, else: {:cont, Enum.take(messages, 2)}
    end

    assert {:error, %Error{kind: :llm} = error} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), context: context)

    assert %LlmCall.Error{status: 400} = error.cause

    assert [_, second_request] = TestHTTPServer.requests()
    assert %{"messages" => wire_messages} = JSON.decode!(second_request.body)
    assert [%{"role" => "user"}, %{"role" => "assistant"}] = wire_messages

    assert [%{"id" => "call_1", "function" => %{"name" => "echo"}}] =
             Enum.at(wire_messages, 1)["tool_calls"]

    refute Enum.any?(wire_messages, &(&1["role"] == "tool"))
  end

  test "the policy is not called when the step budget is already spent" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "two"}, "call_2"))
    ])

    request = request([TestTools.Echo, TestTools.Gated])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, [])

    assert pending.steps == 2

    parent = self()

    context = fn messages, info ->
      send(parent, {:context, messages, info})
      {:cont, messages}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_steps: 1,
               context: context
             )

    refute_received {:context, _, _}
    assert [_, _] = TestHTTPServer.requests()
    assert result.halt_reason == :budget
    assert result.steps == 2
  end

  test "a resumed run runs the policy before the next request, not before the re-dispatched head" do
    respond(Fixtures.openai_chat_tool_call("gated", %{"text" => "approve?"}))

    request = request([TestTools.Gated])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(TestProvider.for_test(), request, [])

    parent = self()

    context = fn messages, info ->
      send(parent, {:context, messages, info})
      {:stop, :after_resume}
    end

    on_event = fn event -> send(parent, {:event, event}) end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               context: context,
               on_event: on_event
             )

    assert_received {:context, messages, info}
    assert [%Message{role: :user}, %Message{role: :assistant}, %Message{role: :user}] = messages

    assert [%Message{role: :user, content: [%ToolResult{name: "gated", content: "approve?"}]}] =
             Enum.drop(messages, length(pending.transcript))

    assert info.step == 2
    assert info.max_steps == 8
    assert info.usage == pending.last_usage
    assert info.request.messages == messages
    refute_received {:context, _, _}

    # The re-dispatched head ran and its result went to the policy; no model
    # request followed the stop.
    assert [_] = TestHTTPServer.requests()
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.steps == pending.steps
    assert result.tool_calls == 1
    assert result.usage == pending.usage
    assert result.halt_reason == {:context, :after_resume}
    assert result.transcript == messages

    assert Enum.map(event_messages(), & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :finished
           ]
  end

  defp request(tools), do: request(tools, prompt())

  defp request(tools, messages) do
    %Request{model: "test", messages: messages, tools: tools}
  end

  defp prompt do
    [%Message{role: :user, content: [%Content.Text{text: "ping"}]}]
  end

  defp respond(body), do: TestHTTPServer.put_response(response(body))

  defp response(body, status \\ 200) do
    {:ok, %{status: status, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp event_messages(acc \\ []) do
    receive do
      {:event, %Event{} = event} -> event_messages([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
