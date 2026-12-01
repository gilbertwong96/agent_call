defmodule AgentCall.InputIntegrationTest do
  @moduledoc """
  The 0.1 input paths end to end: design §22.5–§22.7 and §22.10.

  These tests put the pieces together rather than pinning one seam: a turn with
  several calls that pauses on a marked input tool and then finishes the turn,
  both re-pause orders with their counters and `last_usage`, serialization of
  both pause kinds, a streamed turn that calls an input tool, and the input
  result replayed through the four bundled codecs.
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

  alias LlmCall.{
    Content,
    EncodedRequest,
    Message,
    Request,
    Response,
    ToolCall,
    ToolResult,
    ToolSpec
  }

  @codecs [
    chat: LlmCall.Dialect.OpenAI.Chat,
    anthropic: LlmCall.Dialect.Anthropic.Messages,
    gemini: LlmCall.Dialect.Gemini.GenerateContent,
    responses: LlmCall.Dialect.OpenAI.Responses
  ]

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "an answer whose renderer fails is a :tool error and runs none of the rest" do
    TestHTTPServer.put_responses([
      tool_calls([{"ask", ask_args(), "call_1"}, {"count", %{"text" => "two"}, "call_2"}]),
      text("done")
    ])

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Ask, TestTools.Counting]),
               []
             )

    # A renderer that returns a non-binary is a broken dispatcher: the answer
    # cannot become text, so the resumed turn stops rather than sending half of
    # it. `Input`'s own docs say the answer is rendered like a tool result.
    assert {:error, %Error{kind: :tool, message: message}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "staging"},
               format_result: fn _value -> :not_a_binary end
             )

    assert message =~ "must return a binary"
    assert TestTools.Counter.calls() == 0
    assert [_one_request] = TestHTTPServer.requests()
  end

  test "a three-call turn answers the marked call and finishes one user turn in call order" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"ask", ask_args(), "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    request = request([TestTools.Counting, TestTools.Ask])
    on_event = observer()

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(TestProvider.for_test(), request, on_event: on_event)

    # The normal call before the pause ran once; the marked call did not run.
    assert TestTools.Counter.calls() == 1
    assert pending.steps == 1
    assert pending.tool_calls == 1
    assert pending.usage.input_tokens == 10
    assert pending.last_usage == pending.usage

    assert [
             %ToolResult{call_id: "call_1", name: "count", content: "one"},
             nil,
             nil
           ] = pending.results

    assert [%ToolCall{id: "call_2", name: "ask"}, %ToolCall{id: "call_3", name: "count"}] =
             pending.remaining

    assert %Input{source: :model, target: {:tool, %ToolCall{id: "call_2"}}} = pending.input

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :input_required,
             :finished
           ]

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "staging"},
               on_event: on_event
             )

    # The answer replaces the marked call and the remaining call runs; neither
    # earlier call is run twice (count would be 3).
    assert TestTools.Counter.calls() == 2

    assert [
             %Message{role: :user},
             %Message{role: :assistant},
             %Message{role: :user, content: results},
             %Message{role: :assistant}
           ] = result.transcript

    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.name) == ["count", "ask", "count"]
    assert Enum.map(results, & &1.content) == ["one", "staging", "three"]
    assert Enum.map(results, & &1.is_error) == [false, false, false]

    assert result.steps == 2
    assert result.tool_calls == 3
    assert result.usage.input_tokens == 20
    assert result.usage.output_tokens == 4
    assert [_, _] = TestHTTPServer.requests()

    assert Enum.map(events(), & &1.type) == [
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
  end

  test "approval then input re-pauses with counters and last_usage, and both kinds serialize" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "gated"}, "call_1"},
        {"environment", %{"question" => "which env?"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    request = request([TestTools.Gated, TestTools.Preferences, TestTools.Counting])
    on_event = observer()

    assert {:pending, %Pending{kind: :approval} = approval} =
             AgentCall.run(TestProvider.for_test(), request, on_event: on_event)

    assert approval.tool_calls == 0
    assert approval.usage.input_tokens == 10
    assert approval.last_usage == approval.usage
    assert approval.input == nil

    assert [%ToolCall{id: "call_1"}, %ToolCall{id: "call_2"}, %ToolCall{id: "call_3"}] =
             approval.remaining

    assert TestTools.Counter.calls() == 0

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    restored_approval = roundtrip(approval)

    assert {:pending, %Pending{kind: :input} = input} =
             AgentCall.resume(TestProvider.for_test(), restored_approval,
               approval: :granted,
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 0
    assert input.steps == 1
    assert input.tool_calls == 1
    assert input.usage.input_tokens == 10
    assert input.last_usage.input_tokens == 10
    assert input.last_usage == input.usage
    assert [%ToolResult{call_id: "call_1", content: "gated"}, nil, nil] = input.results
    assert [%ToolCall{id: "call_2"}, %ToolCall{id: "call_3"}] = input.remaining

    assert %Input{
             source: :model,
             target: {:tool, %ToolCall{id: "call_2"}},
             call: %ToolCall{id: "call_2", name: "environment"}
           } = input.input

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :input_required,
             :finished
           ]

    restored_input = roundtrip(input)

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), restored_input,
               input: {:answer, "staging"},
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 1
    assert result.steps == 2
    assert result.tool_calls == 3
    assert result.usage.input_tokens == 20
    assert result.usage.output_tokens == 4

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["gated", "staging", "three"]

    assert Enum.map(events(), & &1.type) == [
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
  end

  test "input then approval re-pauses with counters and last_usage" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"environment", %{"question" => "which env?"}, "call_1"},
        {"gated", %{"text" => "gated"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    request = request([TestTools.Preferences, TestTools.Gated, TestTools.Counting])
    on_event = observer()

    assert {:pending, %Pending{kind: :input} = input} =
             AgentCall.run(TestProvider.for_test(), request, on_event: on_event)

    assert input.tool_calls == 0
    assert input.last_usage == input.usage

    assert [%ToolCall{id: "call_1"}, %ToolCall{id: "call_2"}, %ToolCall{id: "call_3"}] =
             input.remaining

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :input_required,
             :finished
           ]

    assert {:pending, %Pending{kind: :approval} = approval} =
             AgentCall.resume(TestProvider.for_test(), input,
               input: {:answer, "staging"},
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 0
    assert approval.steps == 1
    assert approval.tool_calls == 1
    assert approval.usage.input_tokens == 10
    assert approval.last_usage.input_tokens == 10
    assert approval.last_usage == approval.usage
    assert [%ToolResult{call_id: "call_1", content: "staging"}, nil, nil] = approval.results
    assert [%ToolCall{id: "call_2"}, %ToolCall{id: "call_3"}] = approval.remaining
    assert approval.approval.tool == "gated"

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), approval,
               approval: :granted,
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 1
    assert result.steps == 2
    assert result.tool_calls == 3

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["staging", "gated", "three"]

    assert Enum.map(events(), & &1.type) == [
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
  end

  test "a streamed turn that calls a marked input tool pauses with the assembled call" do
    TestHTTPServer.put_responses([
      stream(Fixtures.openai_chat_tool_call_stream("ask", ask_args(), "call_1")),
      stream(Fixtures.openai_chat_text_stream(["do", "ne"]))
    ])

    request = request([TestTools.Ask])
    on_event = observer()

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(TestProvider.for_test(), request,
               stream: true,
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 0
    assert %ToolCall{id: "call_1", name: "ask", arguments_error: nil} = pending.input.call
    assert pending.input.call.arguments == ask_args()
    assert %ToolSpec{name: "ask"} = pending.input.spec

    assert [%Message{role: :user}, %Message{role: :assistant, content: [assembled]}] =
             pending.transcript

    assert assembled == pending.input.call
    assert [%Event{data: %{stream?: true}} | _] = events()

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               input: {:answer, "staging"},
               stream: true,
               on_event: on_event
             )

    assert TestTools.Counter.calls() == 0
    assert result.response.id == nil
    assert result.response.model == nil
    assert Response.text(result.response) == "done"
    assert result.steps == 2
    assert result.tool_calls == 1

    assert [_, _, %Message{role: :user, content: [answered]}, _] = result.transcript
    assert %ToolResult{call_id: "call_1", content: "staging", is_error: false} = answered

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :text_delta,
             :text_delta,
             :step_finished,
             :finished
           ]
  end

  for {codec, module} <- @codecs do
    test "#{codec} replays an input-result transcript in its own result shape" do
      codec = unquote(codec)
      module = unquote(module)
      client = TestProvider.for_test()
      request = request([TestTools.Ask])

      TestHTTPServer.put_responses([input_call(codec), codec_text(codec)])

      assert {:pending, %Pending{} = pending} =
               AgentCall.run(client, request, codec: codec)

      assert {:ok, %Result{} = result} =
               AgentCall.resume(client, pending,
                 input: {:answer, "staging"},
                 codec: codec
               )

      assert {:ok, %EncodedRequest{body: body}} =
               LlmCall.encode(module, %{request | messages: result.transcript}, client.config)

      # The replay keeps its tools, so the transcript's calls still have a
      # declaration in the dialect that encodes them.
      assert Map.has_key?(body, "tools")
      assert_input_result_shape(codec, second_request_body())
    end
  end

  defp roundtrip(%Pending{} = pending) do
    restored = :erlang.binary_to_term(:erlang.term_to_binary(pending))
    assert restored == pending
    restored
  end

  defp ask_args, do: %{"question" => "which env?", "options" => ["staging", "prod"]}

  defp input_call(:chat),
    do: respond(Fixtures.openai_chat_tool_call("ask", ask_args(), "call_1"))

  defp input_call(:anthropic),
    do: respond(Fixtures.anthropic_tool_use("ask", ask_args(), "toolu_1"))

  defp input_call(:gemini), do: respond(Fixtures.gemini_function_call("ask", ask_args()))
  defp input_call(:responses), do: respond(Fixtures.responses_function_call("ask", ask_args()))

  defp codec_text(:chat), do: respond(Fixtures.openai_chat_text("done"))
  defp codec_text(:anthropic), do: respond(Fixtures.anthropic_text("done"))
  defp codec_text(:gemini), do: respond(Fixtures.gemini_text("done"))
  defp codec_text(:responses), do: respond(Fixtures.responses_text("done"))

  defp assert_input_result_shape(:chat, body) do
    assert %{"messages" => [_user, assistant, result]} = body
    assert %{"role" => "assistant", "tool_calls" => [%{"id" => "call_1"}]} = assistant

    assert result == %{"role" => "tool", "tool_call_id" => "call_1", "content" => "staging"}
  end

  defp assert_input_result_shape(:anthropic, body) do
    assert %{"messages" => [_user, assistant, result]} = body

    assert %{"role" => "assistant", "content" => [%{"type" => "tool_use", "id" => "toolu_1"}]} =
             assistant

    assert result == %{
             "role" => "user",
             "content" => [
               %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "staging"}
             ]
           }
  end

  defp assert_input_result_shape(:gemini, body) do
    assert %{"contents" => [_user, model, result]} = body
    assert %{"role" => "model", "parts" => [%{"functionCall" => %{"name" => "ask"}}]} = model

    assert result == %{
             "role" => "user",
             "parts" => [
               %{"functionResponse" => %{"name" => "ask", "response" => %{"result" => "staging"}}}
             ]
           }
  end

  defp assert_input_result_shape(:responses, body) do
    assert %{"input" => [_user, call, output]} = body
    assert %{"type" => "function_call", "call_id" => "call_1", "name" => "ask"} = call

    assert output == %{
             "type" => "function_call_output",
             "call_id" => "call_1",
             "output" => "staging"
           }
  end

  defp second_request_body do
    assert [_, second] = TestHTTPServer.requests()
    JSON.decode!(second.body)
  end

  # `max_tokens` is required by Anthropic and accepted by the other three, so
  # one request serves the whole matrix.
  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools,
      params: %{max_tokens: 64}
    }
  end

  defp tool_calls(calls), do: respond(Fixtures.openai_chat_tool_calls(calls))
  defp text(text), do: respond(Fixtures.openai_chat_text(text))

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp respond(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}

  defp observer, do: fn event -> send(self(), {:event, event}) end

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
