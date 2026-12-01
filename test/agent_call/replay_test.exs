defmodule AgentCall.ReplayTest do
  @moduledoc """
  The transcript `run/3` builds replays through every bundled codec — design §16.

  An application keeps `Result.transcript` and sends it back on the next call, so
  a transcript that only one dialect can encode is a broken transcript. Each codec
  below asks for a tool and then answers with text in its own wire shape; the
  canonical transcript is encoded again with the request that produced it, and the
  second captured request body proves the tool result went back in that codec's
  own shape.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Fixtures, Result, TestHTTPServer, TestProvider, TestTools}
  alias LlmCall.{Content, EncodedRequest, Message, Request}

  @codecs [
    chat: LlmCall.Dialect.OpenAI.Chat,
    anthropic: LlmCall.Dialect.Anthropic.Messages,
    gemini: LlmCall.Dialect.Gemini.GenerateContent,
    responses: LlmCall.Dialect.OpenAI.Responses
  ]

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  for {codec, module} <- @codecs do
    test "#{codec} replays a one-tool transcript and carries the result in its own shape" do
      codec = unquote(codec)
      module = unquote(module)
      request = request()
      client = TestProvider.for_test()

      put_tool_turn(codec)

      assert {:ok, %Result{} = result} = AgentCall.run(client, request, codec: codec)

      assert {:ok, %EncodedRequest{} = encoded} =
               LlmCall.encode(module, %{request | messages: result.transcript}, client.config)

      # The replay request keeps its tools, so `encode/3` expands the modules
      # instead of sending a transcript whose calls have no declarations.
      assert Map.has_key?(encoded.body, "tools")

      assert_tool_result_shape(codec, second_request_body())
    end
  end

  defp put_tool_turn(:chat) do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}, "call_1")),
      response(Fixtures.openai_chat_text("done"))
    ])
  end

  defp put_tool_turn(:anthropic) do
    TestHTTPServer.put_responses([
      response(Fixtures.anthropic_tool_use("echo", %{"text" => "hi"}, "toolu_1")),
      response(Fixtures.anthropic_text("done"))
    ])
  end

  defp put_tool_turn(:gemini) do
    TestHTTPServer.put_responses([
      response(Fixtures.gemini_function_call("echo", %{"text" => "hi"})),
      response(Fixtures.gemini_text("done"))
    ])
  end

  defp put_tool_turn(:responses) do
    TestHTTPServer.put_responses([
      response(Fixtures.responses_function_call("echo", %{"text" => "hi"}, "call_1")),
      response(Fixtures.responses_text("done"))
    ])
  end

  defp assert_tool_result_shape(:chat, body) do
    assert %{"messages" => [_user, assistant, result]} = body

    assert %{"role" => "assistant", "tool_calls" => [%{"id" => "call_1"}]} = assistant

    assert result == %{"role" => "tool", "tool_call_id" => "call_1", "content" => "hi"}
  end

  defp assert_tool_result_shape(:anthropic, body) do
    assert %{"messages" => [_user, assistant, result]} = body

    assert %{"role" => "assistant", "content" => [%{"type" => "tool_use", "id" => "toolu_1"}]} =
             assistant

    assert result == %{
             "role" => "user",
             "content" => [
               %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "hi"}
             ]
           }
  end

  defp assert_tool_result_shape(:gemini, body) do
    assert %{"contents" => [_user, model, result]} = body

    assert %{"role" => "model", "parts" => [%{"functionCall" => %{"name" => "echo"}}]} = model

    assert result == %{
             "role" => "user",
             "parts" => [
               %{"functionResponse" => %{"name" => "echo", "response" => %{"result" => "hi"}}}
             ]
           }
  end

  defp assert_tool_result_shape(:responses, body) do
    assert %{"input" => [_user, call, output]} = body

    assert %{"type" => "function_call", "call_id" => "call_1", "name" => "echo"} = call

    assert output == %{
             "type" => "function_call_output",
             "call_id" => "call_1",
             "output" => "hi"
           }
  end

  # A truncated turn is the one transcript no `stream: false` run can produce
  # (§13). It still has to encode: a caller keeps `Result.transcript` and sends it
  # back, so a partial assistant turn that no codec accepts would be a transcript
  # the library handed out and cannot take in.
  for {codec, {module, body}} <- [
        chat: {LlmCall.Dialect.OpenAI.Chat, &Fixtures.openai_chat_text_stream/1},
        anthropic: {LlmCall.Dialect.Anthropic.Messages, &Fixtures.anthropic_text_stream/1}
      ] do
    test "#{codec} replays a transcript whose last turn a cancel truncated" do
      codec = unquote(codec)
      module = unquote(module)
      request = request()
      client = TestProvider.for_test()

      TestHTTPServer.put_response(stream(unquote(body).(["Hel", "lo"])))

      cancel = fn
        %{phase: :stream, stream: %{text_bytes: bytes}} when bytes > 0 -> {:cancel, :esc}
        _info -> :cont
      end

      assert {:exhausted, %Result{} = result} =
               AgentCall.run(client, request, codec: codec, stream: true, cancel_when: cancel)

      assert result.truncated?
      assert LlmCall.Response.text(result.response) == "Hel"
      assert List.last(result.transcript).role == :assistant

      assert {:ok, %EncodedRequest{}} =
               LlmCall.encode(module, %{request | messages: result.transcript}, client.config)
    end
  end

  defp second_request_body do
    assert [_, second] = TestHTTPServer.requests()
    JSON.decode!(second.body)
  end

  # `max_tokens` is required by Anthropic and accepted by the other three, so one
  # request serves the whole matrix.
  defp request do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: [TestTools.Echo],
      params: %{max_tokens: 64}
    }
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end
end
