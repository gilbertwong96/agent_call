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

  test "a truncated turn drops a thinking block that never got its signature" do
    TestHTTPServer.put_response(
      stream(Fixtures.anthropic_thinking_stream(["Hmm", "mm"], "sig_1"))
    )

    assert {:cancel, partial, :esc} = read(anthropic_request(), always(), codec: :anthropic)

    assert partial.content == []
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

  defp read(request, cancel_when, opts \\ []) do
    {:ok, config} = Options.run([stream: true, cancel_when: cancel_when] ++ opts)
    Stream.run(TestProvider.for_test(), request, config, 1)
  end

  defp always, do: fn _info -> {:cancel, :esc} end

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
