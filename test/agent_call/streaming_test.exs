defmodule AgentCall.StreamingTest do
  @moduledoc """
  Streamed turns: design §13 and the delta rows of §9.6.

  Every stream here is the provider's own `text/event-stream` body served by the
  fixture server, so the SSE protocol layer runs for real; no stream is mocked.
  A streamed turn returns the response `complete/3` would have returned, except
  for the fields a stream cannot recover (`id` and `model`).
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Error, Event, Fixtures, Result, TestHTTPServer, TestProvider, TestTools}

  alias LlmCall.{
    Content,
    EncodedRequest,
    Message,
    Request,
    Response,
    ToolCall,
    ToolResult,
    Usage
  }

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a streamed text answer reports its deltas in order and assembles the text" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))
    request = request([])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request,
               on_event: observer(),
               stream: true,
               run_id: "run_stream"
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :text_delta,
             :text_delta,
             :step_finished,
             :finished
           ]

    assert [run_started, step_started, first_delta, second_delta, step_finished, finished] =
             events

    assert run_started.step == nil
    assert run_started.data.stream? == true
    assert run_started.run_id == "run_stream"
    assert Enum.all?(events, &(&1.run_id == "run_stream"))
    assert %Event{step: 1, data: %{}} = step_started
    assert %Event{step: 1, data: %{text: "Hel"}} = first_delta
    assert %Event{step: 1, data: %{text: "lo"}} = second_delta
    assert %Event{step: 1, data: %{response: %Response{} = response}} = step_finished
    assert finished.step == nil
    assert finished.data.status == :ok

    assert response.content == [%Content.Text{text: "Hello"}]
    assert response.id == nil
    assert response.model == nil
    assert response.stop_reason == :end_turn
    assert %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12} = response.usage

    assert result.response == response
    assert result.stop_reason == :end_turn
    assert result.run_id == "run_stream"

    assert result.transcript == [
             hd(request.messages),
             %Message{role: :assistant, content: [%Content.Text{text: "Hello"}]}
           ]
  end

  test "a streamed tool call assembles its fragments, runs, and leaves the complete transcript" do
    request = request([TestTools.Echo])

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = complete} = AgentCall.run(TestProvider.for_test(), request, [])

    TestHTTPServer.put_responses([
      stream(Fixtures.openai_chat_tool_call_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.openai_chat_text_stream(["do", "ne"]))
    ])

    assert {:ok, %Result{} = streamed} =
             AgentCall.run(TestProvider.for_test(), request, stream: true)

    # Both turns ran over the stream: the assembled turn and the text turn that
    # follows the tool result.
    assert Enum.map(TestHTTPServer.requests(), &JSON.decode!(&1.body)["stream"]) ==
             [nil, nil, true, true]

    assert streamed.transcript == complete.transcript

    assert [_user, assistant, results, _final] = streamed.transcript

    assert [
             %ToolCall{
               id: "call_1",
               name: "echo",
               arguments: %{"text" => "hi"},
               arguments_error: nil
             }
           ] = assistant.content

    assert [%ToolResult{name: "echo", content: "hi", is_error: false}] = results.content
    assert streamed.steps == 2
    assert streamed.tool_calls == 1
  end

  test "a streamed thinking signature is joined to the text it signs" do
    TestHTTPServer.put_response(stream(Fixtures.anthropic_thinking_stream(["thi", "nk"], "sig")))

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), anthropic_request(),
               codec: :anthropic,
               on_event: observer(),
               stream: true
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :thinking_delta,
             :thinking_delta,
             :step_finished,
             :finished
           ]

    assert [_, _, first_delta, second_delta, step_finished, _] = events
    assert %Event{step: 1, data: %{text: "thi"}} = first_delta
    assert %Event{step: 1, data: %{text: "nk"}} = second_delta

    thinking = %Content.Thinking{text: "think", signature: "sig"}
    assert %Event{data: %{response: %Response{content: [^thinking]}}} = step_finished
    assert result.response.content == [thinking]
    assert result.stop_reason == :end_turn
    assert %Usage{input_tokens: 12, output_tokens: 5} = result.response.usage
  end

  test "a streamed Responses thinking block keeps the id its replay requires" do
    TestHTTPServer.put_response(
      stream(Fixtures.responses_reasoning_stream("think", "rs_1", "enc"))
    )

    client = TestProvider.for_test()
    request = request([])

    assert {:ok, %Result{} = result} =
             AgentCall.run(client, request, codec: :responses, stream: true)

    thinking = %Content.Thinking{text: "think", signature: "enc", id: "rs_1"}
    assert result.response.content == [thinking, %Content.Text{text: "done"}]

    assert {:ok, %EncodedRequest{}} =
             LlmCall.encode(
               LlmCall.Dialect.OpenAI.Responses,
               %{request | messages: result.transcript},
               client.config
             )
  end

  test "an unsigned thinking stream is not given a fabricated signature" do
    TestHTTPServer.put_response(stream(Fixtures.anthropic_thinking_stream(["think"])))

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), anthropic_request(),
               codec: :anthropic,
               stream: true
             )

    assert [%Content.Thinking{text: "think", signature: nil}] = result.response.content
  end

  test "a payload the codec cannot map is kept as Content.Raw" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([
          Fixtures.openai_chat_delta_chunk(%{"content" => "Hi"}),
          Fixtures.openai_chat_delta_chunk(%{"refusal" => "no"}),
          :done
        ])
      )
    )

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]), stream: true)

    assert [%Content.Text{text: "Hi"}, %Content.Raw{} = raw] = result.response.content
    assert raw.data == %{"data" => %{"refusal" => "no"}}
  end

  test "a provider block carried by its own event keeps its discriminator as Content.Raw" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.anthropic_stream([
          %{"type" => "message_start", "message" => %{"id" => "msg_1", "model" => "test"}},
          %{"type" => "tool_search_result", "results" => []},
          %{"type" => "message_stop"}
        ])
      )
    )

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), anthropic_request(),
               codec: :anthropic,
               stream: true
             )

    block = %{"type" => "tool_search_result", "results" => []}
    assert result.response.content == [%Content.Raw{type: "tool_search_result", data: block}]
  end

  test "a stream that cannot be started is an llm error, as a refused completion is" do
    assert {:error, %Error{kind: :llm, cause: %LlmCall.Error{}}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               codec: :missing,
               stream: true
             )

    assert TestHTTPServer.requests() == []
  end

  test "finish/1 closes the tool call a stream left open" do
    TestHTTPServer.put_responses([
      stream(
        Fixtures.openai_chat_stream([
          Fixtures.openai_chat_delta_chunk(%{
            "tool_calls" => [
              %{
                "index" => 0,
                "id" => "call_1",
                "function" => %{"name" => "echo", "arguments" => ~s({"text":"hi"})}
              }
            ]
          }),
          :done
        ])
      ),
      stream(Fixtures.openai_chat_text_stream(["done"]))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]), stream: true)

    assert result.tool_calls == 1
    assert [_user, assistant, _results, _final] = result.transcript
    assert [%ToolCall{name: "echo", arguments: %{"text" => "hi"}}] = assistant.content
  end

  test "a stream that ends without its terminator is an llm error with no step_finished" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([Fixtures.openai_chat_delta_chunk(%{"content" => "Hel"})])
      )
    )

    assert {:error, %Error{kind: :llm, cause: %LlmCall.Error{kind: :invalid_response}} = error} =
             AgentCall.run(TestProvider.for_test(), request([]),
               on_event: observer(),
               stream: true
             )

    events = events()

    assert Enum.map(events, & &1.type) == [:run_started, :step_started, :text_delta, :finished]
    refute Enum.any?(events, &(&1.type == :step_finished))

    assert List.last(events).data == %{
             status: :error,
             stop_reason: nil,
             steps: 0,
             tool_calls: 0,
             halt_reason: nil,
             error: error
           }
  end

  test "complete and stream return the same transcript for the same content" do
    request = request([])

    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("Hello")))

    assert {:ok, %Result{} = complete} = AgentCall.run(TestProvider.for_test(), request, [])

    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:ok, %Result{} = streamed} =
             AgentCall.run(TestProvider.for_test(), request, stream: true)

    assert streamed.transcript == complete.transcript
    assert streamed.response.content == complete.response.content
    assert streamed.response.stop_reason == complete.response.stop_reason
    assert streamed.usage == complete.usage

    # Only what the stream cannot recover differs.
    assert complete.response.id == "chatcmpl-test"
    assert complete.response.model == "test"
    assert streamed.response.id == nil
    assert streamed.response.model == nil
  end

  test "stream: false emits neither text nor thinking deltas" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: observer())

    events = events()

    refute Enum.any?(events, &(&1.type in [:text_delta, :thinking_delta]))
    assert %Event{step: nil, data: %{stream?: false}} = hd(events)

    assert %Event{data: %{response: %Response{content: [%Content.Text{text: "pong"}]}}} =
             Enum.at(events, 2)
  end

  test "a signature with no block to sign is dropped, not attached to an earlier one" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.anthropic_stream([
          %{
            "type" => "message_start",
            "message" => %{"id" => "msg_stream", "model" => "test"}
          },
          %{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "thinking", "thinking" => ""}
          },
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "thinking_delta", "thinking" => "first"}
          },
          %{"type" => "content_block_stop", "index" => 0},
          # The block is closed, so this signature has nothing to sign.
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "signature_delta", "signature" => "sig_late"}
          },
          %{
            "type" => "content_block_start",
            "index" => 1,
            "content_block" => %{"type" => "text", "text" => ""}
          },
          %{
            "type" => "content_block_delta",
            "index" => 1,
            "delta" => %{"type" => "text_delta", "text" => "answer"}
          },
          %{"type" => "content_block_stop", "index" => 1},
          %{
            "type" => "message_delta",
            "delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil}
          },
          %{"type" => "message_stop"}
        ])
      )
    )

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), anthropic_request(),
               codec: :anthropic,
               stream: true
             )

    # Attaching it to the earlier block would sign text the provider never
    # signed, and an unsigned block is what the provider rejects on replay.
    assert result.response.content == [
             %Content.Thinking{text: "first", signature: nil},
             %Content.Text{text: "answer"}
           ]
  end

  test "a streamed turn reports the response id and model the provider announced" do
    TestHTTPServer.put_response(stream(Fixtures.anthropic_text_stream(["done"])))

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               anthropic_request(),
               codec: :anthropic,
               stream: true
             )

    assert result.response.id == "msg_stream"
    assert result.response.model == "test"
    # A stream keeps no single provider payload to report as `raw`.
    assert result.response.raw == nil
  end

  test "a codec that announced no identity leaves both fields nil" do
    TestHTTPServer.put_response(stream(Fixtures.anthropic_stream([%{"type" => "message_stop"}])))

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               anthropic_request(),
               codec: :anthropic,
               stream: true
             )

    assert result.response.id == nil
    assert result.response.model == nil
  end

  test "two streamed thinking blocks around a tool call keep their own signatures" do
    TestHTTPServer.put_responses([
      stream(Fixtures.anthropic_thinking_tool_thinking_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.anthropic_text_stream(["done"]))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               anthropic_request([TestTools.Echo]),
               codec: :anthropic,
               stream: true
             )

    assert [_user, %Message{role: :assistant, content: content}, %Message{role: :user}, _final] =
             result.transcript

    # The second block has its own text and signature; it does not extend the
    # first block across the tool call, and the tool call follows both parts.
    assert [
             %Content.Thinking{text: "first thought", signature: "sig_first"},
             %Content.Thinking{text: "second thought", signature: "sig_second"},
             %ToolCall{name: "echo", arguments: %{"text" => "hi"}}
           ] = content
  end

  test "complete and stream reconstruct the same content around an interleaved tool call" do
    request = anthropic_request([TestTools.Echo])

    TestHTTPServer.put_responses([
      response(Fixtures.anthropic_thinking_tool_thinking("echo", %{"text" => "hi"})),
      response(Fixtures.anthropic_text("done"))
    ])

    assert {:ok, %Result{} = complete} =
             AgentCall.run(TestProvider.for_test(), request, codec: :anthropic)

    TestHTTPServer.put_responses([
      stream(Fixtures.anthropic_thinking_tool_thinking_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.anthropic_text_stream(["done"]))
    ])

    assert {:ok, %Result{} = streamed} =
             AgentCall.run(TestProvider.for_test(), request, codec: :anthropic, stream: true)

    first_turn = fn %Result{transcript: [_user, %Message{content: content} | _]} -> content end

    streamed_content = first_turn.(streamed)
    complete_content = first_turn.(complete)

    # Same signed blocks and same call; the streamed fold appends the call after
    # the thinking parts, which is the 0.1 ordering limit §13 documents.
    assert thinking_and_calls(streamed_content) == thinking_and_calls(complete_content)

    assert [
             %Content.Thinking{text: "first thought", signature: "sig_first"},
             %Content.Thinking{text: "second thought", signature: "sig_second"},
             %ToolCall{name: "echo"}
           ] = streamed_content

    assert [
             %Content.Thinking{text: "first thought", signature: "sig_first"},
             %ToolCall{name: "echo"},
             %Content.Thinking{text: "second thought", signature: "sig_second"}
           ] = complete_content
  end

  test "a transcript with two signed streamed thinking blocks replays through Anthropic" do
    client = TestProvider.for_test()
    request = anthropic_request([TestTools.Echo])

    TestHTTPServer.put_responses([
      stream(Fixtures.anthropic_thinking_tool_thinking_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.anthropic_text_stream(["done"]))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(client, request, codec: :anthropic, stream: true)

    assert {:ok, %EncodedRequest{body: body}} =
             LlmCall.encode(
               LlmCall.Dialect.Anthropic.Messages,
               %{request | messages: result.transcript},
               client.config
             )

    # Both signatures survive the encoding check: an unsigned or mis-signed
    # thinking block would fail validation before a provider ever saw it.
    assert %{"messages" => [_user, assistant | _]} = body

    assert [
             %{"type" => "thinking", "signature" => "sig_first"},
             %{"type" => "thinking", "signature" => "sig_second"},
             %{"type" => "tool_use", "name" => "echo"}
           ] = assistant["content"]
  end

  test "complete and stream agree on a signed thinking block" do
    request = anthropic_request()

    TestHTTPServer.put_response(response(Fixtures.anthropic_thinking("think", "sig")))

    assert {:ok, %Result{} = complete} =
             AgentCall.run(TestProvider.for_test(), request, codec: :anthropic)

    TestHTTPServer.put_response(stream(Fixtures.anthropic_thinking_stream(["thi", "nk"], "sig")))

    assert {:ok, %Result{} = streamed} =
             AgentCall.run(TestProvider.for_test(), request, codec: :anthropic, stream: true)

    assert streamed.transcript == complete.transcript
    assert streamed.response.content == complete.response.content
    assert [%Content.Thinking{text: "think", signature: "sig"}] = streamed.response.content
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp observer, do: fn event -> send(self(), {:event, event}) end

  defp events, do: collect_events([])

  defp collect_events(acc) do
    receive do
      {:event, %Event{} = event} -> collect_events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # `raw_arguments` is codec bookkeeping that differs between the two reading
  # modes; identity, name and parsed arguments are what the transcript carries.
  defp thinking_and_calls(content) do
    calls =
      content
      |> Enum.filter(&match?(%ToolCall{}, &1))
      |> Enum.map(&{&1.id, &1.name, &1.arguments})

    {Enum.filter(content, &match?(%Content.Thinking{}, &1)), calls}
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools
    }
  end

  # The Anthropic codec requires an explicit output budget.
  defp anthropic_request(tools \\ []) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "think"}]}],
      tools: tools,
      params: %{max_tokens: 1024}
    }
  end
end
