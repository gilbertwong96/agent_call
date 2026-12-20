defmodule AgentCall.StreamCancelTest do
  @moduledoc """
  A `cancel_when:` policy that stops a streamed turn mid-read: design §13.

  The bodies are provider SSE served by the fixture server, so the halt runs
  through the real transport: `LlmCall.Stream` closes the connection when the
  reducer halts, and its telemetry reports `outcome: :halted`.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Fixtures, Options, Stream, TestHTTPServer, TestProvider}
  alias LlmCall.{Content, Message, Request, Response}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a cancel mid-stream keeps the text that arrived and reports no stop reason" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:cancel, %Response{} = partial, :esc} = read(request(), after_text())

    assert Response.text(partial) == "Hel"
    assert partial.stop_reason == :unknown
    assert [%Content.Text{text: "Hel"}] = partial.content
  end

  test "the halting reducer closes the connection instead of draining the body" do
    ref = make_ref()
    attach_stream_stop(ref)
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:cancel, _partial, :esc} = read(request(), after_text())

    assert_receive {^ref, %{outcome: :halted}}, 1_000
    assert [_one_request] = TestHTTPServer.requests()
  end

  test "a truncated turn keeps signed thinking and drops a tool call the assembler closed" do
    TestHTTPServer.put_response(
      stream(Fixtures.anthropic_thinking_tool_thinking_stream("echo", %{"text" => "hi"}))
    )

    # The second thinking block starts after block 1's `content_block_stop` closed
    # the tool call, so this cancel point sees both a signed block and a finished
    # call. Only the block may survive: a `tool_use` without its result is a
    # transcript the provider rejects.
    keep = byte_size("first thought")

    cancel = fn info ->
      if info.stream.event == :thinking_delta and info.stream.thinking_bytes > keep do
        {:cancel, :esc}
      else
        :cont
      end
    end

    assert {:cancel, partial, :esc} = read(anthropic_request(), cancel, codec: :anthropic)

    assert [%Content.Thinking{text: "first thought", signature: "sig_first"}] = partial.content
    assert Response.tool_calls(partial) == []
  end

  test "a truncated turn drops a Raw provider block that arrived before the halt" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([
          # An unknown delta key becomes a `Content.Raw` part: a passthrough a
          # replay neither needs nor is promised. It carries no text, so no
          # policy call happens here; the cancel lands on the delta after it.
          Fixtures.openai_chat_delta_chunk(%{"mystery" => 1}),
          Fixtures.openai_chat_delta_chunk(%{"content" => "Hel"}),
          Fixtures.openai_chat_delta_chunk(%{"content" => "lo"})
        ])
      )
    )

    assert {:cancel, partial, :esc} = read(request(), after_text())

    assert partial.content == [%Content.Text{text: "Hel"}]
  end

  test "a truncated turn keeps an unsigned OpenAI Chat thinking block" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([
          Fixtures.openai_chat_delta_chunk(%{"reasoning_content" => "think"}),
          Fixtures.openai_chat_delta_chunk(%{"content" => "done"})
        ])
      )
    )

    assert {:cancel, partial, :esc} = read(request(), after_text())

    assert [
             %Content.Thinking{text: "think", signature: nil, id: nil},
             %Content.Text{text: "done"}
           ] = partial.content

    client = TestProvider.for_test()

    transcript = [
      %Message{role: :user, content: [%Content.Text{text: "ping"}]},
      %Message{role: :assistant, content: partial.content}
    ]

    assert {:ok, %LlmCall.EncodedRequest{}} =
             LlmCall.encode(
               LlmCall.Dialect.OpenAI.Chat,
               %{request() | messages: transcript},
               client.config
             )
  end

  test "a truncated turn keeps an unsigned Gemini thinking block" do
    TestHTTPServer.put_response(stream(Fixtures.gemini_thinking_stream("think", "done")))

    assert {:cancel, partial, :esc} = read(request(), after_text(), codec: :gemini)

    assert [
             %Content.Thinking{text: "think", signature: nil, id: nil},
             %Content.Text{text: "done"}
           ] = partial.content

    transcript = [
      %Message{role: :user, content: [%Content.Text{text: "ping"}]},
      %Message{role: :assistant, content: partial.content}
    ]

    assert {:ok, %LlmCall.EncodedRequest{}} =
             LlmCall.encode(
               LlmCall.Dialect.Gemini.GenerateContent,
               %{request() | messages: transcript},
               TestProvider.for_test().config
             )
  end

  test "a truncated turn keeps an unsigned Gemini Interactions thinking block" do
    TestHTTPServer.put_response(
      stream(Fixtures.gemini_interactions_thinking_stream("think", "done"))
    )

    client = TestProvider.for_test()

    client = %{
      client
      | codecs: Map.put(client.codecs, :gemini_interactions, LlmCall.Dialect.Gemini.Interactions)
    }

    {:ok, config} =
      Options.run(stream: true, cancel_when: after_text(), codec: :gemini_interactions)

    assert {:cancel, partial, :esc} = Stream.run(client, request(), config, 1)

    assert [
             %Content.Thinking{text: "think", signature: nil, id: nil},
             %Content.Text{text: "done"}
           ] = partial.content

    transcript = [
      %Message{role: :user, content: [%Content.Text{text: "ping"}]},
      %Message{role: :assistant, content: partial.content}
    ]

    assert {:ok, %LlmCall.EncodedRequest{}} =
             LlmCall.encode(
               LlmCall.Dialect.Gemini.Interactions,
               %{request() | messages: transcript},
               client.config
             )
  end

  test "a truncated turn drops a Bedrock Converse thinking block" do
    TestHTTPServer.put_response(
      bedrock_response(Fixtures.bedrock_reasoning_stream("think", "done"))
    )

    client = TestProvider.for_test()

    client = %{
      client
      | codecs: Map.put(client.codecs, :bedrock, LlmCall.Dialect.Bedrock.Converse)
    }

    {:ok, config} = Options.run(stream: true, cancel_when: after_text(), codec: :bedrock)

    assert {:cancel, partial, :esc} = Stream.run(client, request(), config, 1)
    assert partial.content == [%Content.Text{text: "done"}]
  end

  test "a truncated turn drops unsigned thinking for a custom codec" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([
          Fixtures.openai_chat_delta_chunk(%{"reasoning_content" => "think"}),
          Fixtures.openai_chat_delta_chunk(%{"content" => "done"})
        ])
      )
    )

    client = TestProvider.for_test()

    client = %{
      client
      | codecs: Map.put(client.codecs, :custom_chat, AgentCall.ChatAliasCodec)
    }

    {:ok, config} = Options.run(stream: true, cancel_when: after_text(), codec: :custom_chat)

    assert {:cancel, partial, :esc} = Stream.run(client, request(), config, 1)
    assert partial.content == [%Content.Text{text: "done"}]
  end

  test "a truncated turn keeps a Responses thinking block followed by its answer" do
    TestHTTPServer.put_response(stream(Fixtures.responses_reasoning_stream("think", "rs_1", nil)))

    cancel = fn
      %{phase: :stream, stream: %{event: :text_delta, text_bytes: bytes}} when bytes > 0 ->
        {:cancel, :esc}

      _info ->
        :cont
    end

    assert {:cancel, partial, :esc} = read(request(), cancel, codec: :responses)

    assert [
             %Content.Thinking{text: "think", signature: nil, id: "rs_1"},
             %Content.Text{text: "done"}
           ] = partial.content

    transcript = [
      %Message{role: :user, content: [%Content.Text{text: "ping"}]},
      %Message{role: :assistant, content: partial.content}
    ]

    assert {:ok, _encoded} =
             LlmCall.encode(
               LlmCall.Dialect.OpenAI.Responses,
               %{request() | messages: transcript},
               TestProvider.for_test().config
             )
  end

  test "a truncated turn drops a trailing Responses thinking block with no successor" do
    TestHTTPServer.put_response(stream(Fixtures.responses_reasoning_stream("think", "rs_1", nil)))

    cancel = fn
      %{phase: :stream, stream: %{event: :thinking_delta, thinking_bytes: bytes}}
      when bytes > 0 ->
        {:cancel, :esc}

      _info ->
        :cont
    end

    assert {:cancel, partial, :esc} = read(request(), cancel, codec: :responses)
    assert partial.content == []
  end

  test "a truncated turn drops a thinking block that never got its signature" do
    TestHTTPServer.put_response(
      stream(Fixtures.anthropic_thinking_stream(["Hmm", "mm"], "sig_1"))
    )

    assert {:cancel, partial, :esc} = read(anthropic_request(), always(), codec: :anthropic)

    assert partial.content == []
  end

  test "a truncated turn with nothing replayable does not touch the transcript" do
    TestHTTPServer.put_response(stream(Fixtures.anthropic_thinking_stream(["Hmm"], "sig_1")))

    # The block's signature arrives in its own delta and never does, so the only
    # content this turn produced is a thinking block a provider would reject.
    thinking_only = fn
      %{phase: :stream, stream: %{event: :thinking_delta}} -> {:cancel, :esc}
      _info -> :cont
    end

    assert {:exhausted, result} =
             AgentCall.run(TestProvider.for_test(), anthropic_request(),
               codec: :anthropic,
               stream: true,
               cancel_when: thinking_only
             )

    assert result.truncated?
    assert result.response.content == []
    assert result.steps == 0
    assert [%Message{role: :user}] = result.transcript
  end

  test "a policy can stop on a tool-call delta and sees its arguments fragment" do
    TestHTTPServer.put_response(
      stream(Fixtures.openai_chat_tool_call_stream("echo", %{"text" => "hi"}))
    )

    seen = fn info ->
      send(self(), {:info, info})
      {:cancel, :half_a_call}
    end

    assert {:cancel, partial, :half_a_call} = read(request(), seen)

    assert_received {:info, %{stream: stream}}
    assert stream.event == :tool_call_delta
    assert stream.tool_calls == 1
    assert is_binary(stream.delta) and stream.delta != ""
    assert stream.text_bytes == 0
    # A call that never closed is not content.
    assert partial.content == []
  end

  test "a cancel whose reason is nil still stops the read" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    # `nil` is a legal reason (`{:cancel, term()}`), so the halt cannot be judged
    # by whether the payload is nil.
    nil_reason = fn
      %{phase: :stream, stream: %{text_bytes: bytes}} when bytes > 0 -> {:cancel, nil}
      _info -> :cont
    end

    assert {:cancel, partial, nil} = read(request(), nil_reason)
    assert Response.text(partial) == "Hel"
  end

  test "a cancel whose reason is an AgentCall.Error is still a cancel" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    reason = %AgentCall.Error{kind: :configuration, message: "stop"}
    error_reason = fn _info -> {:cancel, reason} end

    assert {:cancel, partial, %AgentCall.Error{message: "stop"}} = read(request(), error_reason)
    assert Response.text(partial) == "Hel"
  end

  test "a policy that raises mid-read is a configuration error, not a crash" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    raising = fn _info -> raise "policy bug" end

    assert {:error, %AgentCall.Error{kind: :configuration, message: message}} =
             read(request(), raising)

    assert message =~ "cancel_when"
    assert message =~ "policy bug"
  end

  test "a policy sees the delta that stopped it and the counters that include it" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    seen = fn info ->
      send(self(), {:info, info})
      {:cancel, :first}
    end

    assert {:cancel, _partial, :first} = read(request(), seen)

    assert_received {:info, %{phase: :stream, step: 1, stream: stream}}
    assert %{event: :text_delta, delta: "Hel", text_bytes: 3} = stream
    assert %{thinking_bytes: 0, tool_calls: 0} = stream
  end

  describe "through the loop" do
    test "a mid-stream cancel returns :exhausted with a truncated result" do
      TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

      assert {:exhausted, result} =
               AgentCall.run(TestProvider.for_test(), request(),
                 stream: true,
                 on_event: &send(self(), {:event, &1}),
                 cancel_when: after_text()
               )

      assert result.truncated?
      assert result.halt_reason == {:cancelled, :esc}
      assert Response.text(result.response) == "Hel"
      assert result.response.stop_reason == :unknown
      assert result.steps == 0
      assert result.usage == nil

      assert [%Message{role: :user}, %Message{role: :assistant, content: content}] =
               result.transcript

      assert content == [%Content.Text{text: "Hel"}]

      finished = Enum.find(events(), &(&1.type == :finished))
      assert finished.data.halt_reason == {:cancelled, :esc}
      assert finished.data.status == :exhausted
    end

    test "a turn that is read to the end is not truncated" do
      TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

      assert {:ok, result} =
               AgentCall.run(TestProvider.for_test(), request(), stream: true)

      refute result.truncated?
      assert Response.text(result.response) == "Hello"
      assert result.steps == 1
    end

    test "a turn-phase cancel keeps its own outcome" do
      TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel"])))

      assert {:exhausted, result} =
               AgentCall.run(TestProvider.for_test(), request(),
                 stream: true,
                 cancel_when: fn %{phase: :turn} -> {:cancel, :before} end
               )

      refute result.truncated?
      assert result.halt_reason == {:cancelled, :before}
      assert result.response == nil
      assert [_transcript] = result.transcript
      assert TestHTTPServer.requests() == []
    end
  end

  defp read(request, cancel_when, opts \\ []) do
    {:ok, config} = Options.run([stream: true, cancel_when: cancel_when] ++ opts)
    Stream.run(TestProvider.for_test(), request, config, 1)
  end

  defp always, do: fn _info -> {:cancel, :esc} end

  defp events, do: collect_events([])

  defp collect_events(acc) do
    receive do
      {:event, event} -> collect_events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp after_text do
    fn
      %{phase: :stream, stream: %{event: :text_delta, text_bytes: bytes}} when bytes > 0 ->
        {:cancel, :esc}

      _info ->
        :cont
    end
  end

  defp attach_stream_stop(ref) do
    :telemetry.attach(
      {__MODULE__, ref},
      [:llm_call, :stream, :stop],
      &__MODULE__.handle_stream_stop/4,
      {self(), ref}
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
  end

  @doc false
  def handle_stream_stop(_event, _measurements, metadata, {pid, ref}) do
    send(pid, {ref, metadata})
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp bedrock_response(body) do
    {:ok,
     %{
       status: 200,
       headers: [{"content-type", "application/vnd.amazon.eventstream"}],
       body: body
     }}
  end

  defp request do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}]
    }
  end

  # The Anthropic codec requires an explicit output budget.
  defp anthropic_request do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "think"}]}],
      params: %{max_tokens: 1024}
    }
  end
end
