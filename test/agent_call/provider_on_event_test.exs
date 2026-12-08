defmodule AgentCall.ProviderOnEventTest do
  @moduledoc """
  `provider_on_event:` observes `LlmCall.stream/3`'s own events: issue #3 and
  design §9.6.

  The option is the raw provider stream, one layer below the loop's `on_event:`.
  It observes before `llm_call`'s reducer, its return value is ignored, and it
  cannot change the request, the transcript, the outcome or the step budget.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{
    Checkpoint,
    Error,
    Event,
    Fixtures,
    Options,
    Pending,
    Result,
    TestHTTPServer,
    TestProvider,
    TestTools
  }

  alias LlmCall.{Content, Message, Request, StreamDelta, StreamEvent}

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a run sees every raw provider event in order, beside the loop's own events" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               stream: true,
               on_event: fn event -> send(self(), {:event, event}) end,
               provider_on_event: fn event -> send(self(), {:raw, event}) end
             )

    raw = raw_events()

    assert Enum.map(raw, & &1.type) == [
             :text_delta,
             :text_delta,
             :message_delta,
             :message_delta,
             :message_stop
           ]

    assert [
             %StreamEvent{delta: %StreamDelta.Text{text: "Hel"}},
             %StreamEvent{delta: %StreamDelta.Text{text: "lo"}}
             | _
           ] = raw

    assert Enum.map(events(), & &1.type) == [
             :run_started,
             :step_started,
             :text_delta,
             :text_delta,
             :step_finished,
             :finished
           ]
  end

  test "nil is the default and forwards no hook to llm_call" do
    assert {:ok, %Options{provider_on_event: nil}} = Options.run([])
    refute Keyword.has_key?(Options.call_options(%Options{}), :on_event)
    refute Keyword.has_key?(Options.stream_options(%Options{}), :on_event)

    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["ok"])))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               stream: true,
               provider_on_event: nil
             )
  end

  test "the non-streaming path is never handed a key complete/3 refuses" do
    config = %Options{provider_on_event: fn _event -> :ok end}

    refute Keyword.has_key?(Options.call_options(config), :on_event)
    assert [on_event: observer] = Keyword.take(Options.stream_options(config), [:on_event])
    assert is_function(observer, 1)

    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("Hello")))

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]),
               stream: false,
               provider_on_event: fn event -> send(self(), {:raw, event}) end
             )

    assert result.response.content == [%Content.Text{text: "Hello"}]
    assert [_one_request] = TestHTTPServer.requests()
    assert raw_events() == []
  end

  test "the callback's return value is ignored: it cannot filter or replace an event" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))
    assert {:ok, expected} = AgentCall.run(TestProvider.for_test(), request([]), stream: true)

    TestHTTPServer.reset()
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]),
               stream: true,
               provider_on_event: fn _event -> {:halt, :not_a_decision} end
             )

    assert result.response == expected.response
    assert result.transcript == expected.transcript
  end

  test "no raw event is observed after a cancel_when policy halts the read" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    cancel = fn
      %{phase: :stream, stream: %{event: :text_delta, text_bytes: bytes}} when bytes > 0 ->
        {:cancel, :esc}

      _info ->
        :cont
    end

    assert {:exhausted, %Result{halt_reason: {:cancelled, :esc}}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               stream: true,
               cancel_when: cancel,
               provider_on_event: fn event -> send(self(), {:raw, event}) end
             )

    assert [%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: "Hel"}}] =
             raw_events()
  end

  test "a non-function is a configuration error before the request" do
    for value <- [:nope, fn _event, _step -> :ok end, 1] do
      assert {:error, %Error{kind: :configuration, message: message}} =
               AgentCall.run(TestProvider.for_test(), request([]),
                 stream: true,
                 provider_on_event: value
               )

      assert message =~ "provider_on_event:"
    end

    assert TestHTTPServer.requests() == []
  end

  test "a raise or throw in the callback does not change the outcome or the transcript" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

    assert {:ok, expected} =
             AgentCall.run(TestProvider.for_test(), request([]), stream: true)

    for callback <- [
          fn _event -> raise "observer bug" end,
          fn _event -> throw(:observer_bug) end,
          fn _event -> exit(:observer_bug) end
        ] do
      TestHTTPServer.reset()
      TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["Hel", "lo"])))

      assert {:ok, %Result{} = result} =
               AgentCall.run(TestProvider.for_test(), request([]),
                 stream: true,
                 provider_on_event: callback
               )

      assert result.transcript == expected.transcript
      assert result.response == expected.response
      assert result.steps == expected.steps
      assert result.stop_reason == expected.stop_reason
    end
  end

  test "resume/3 accepts the option and keeps observing" do
    TestHTTPServer.put_response(
      stream(Fixtures.openai_chat_tool_call_stream("gated", %{"text" => "wait"}))
    )

    assert {:pending, %Pending{kind: :approval} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]), stream: true)

    TestHTTPServer.reset()
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["do", "ne"])))

    assert {:ok, %Result{}} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               stream: true,
               provider_on_event: fn event -> send(self(), {:raw, event}) end
             )

    assert [%StreamEvent{type: :text_delta}, %StreamEvent{type: :text_delta} | _] =
             raw_events()
  end

  test "resume_checkpoint/3 accepts the option and keeps observing" do
    TestHTTPServer.put_responses([
      stream(Fixtures.openai_chat_tool_call_stream("echo", %{"text" => "hi"})),
      stream(Fixtures.openai_chat_text_stream(["done"]))
    ])

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               stream: true,
               on_event: fn event -> send(self(), {:event, event}) end
             )

    assert [%Event{type: :checkpoint, data: %{checkpoint: %Checkpoint{} = checkpoint}}] =
             Enum.filter(events(), &(&1.type == :checkpoint))

    TestHTTPServer.reset()
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["again"])))

    assert {:ok, %Result{}} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               stream: true,
               provider_on_event: fn event -> send(self(), {:raw, event}) end
             )

    assert [%StreamEvent{type: :text_delta, delta: %StreamDelta.Text{text: "again"}} | _] =
             raw_events()
  end

  defp request(tools) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "ping"}]}],
      tools: tools
    }
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp events do
    receive do
      {:event, %Event{} = event} -> [event | events()]
    after
      0 -> []
    end
  end

  defp raw_events do
    receive do
      {:raw, %StreamEvent{} = event} -> [event | raw_events()]
    after
      0 -> []
    end
  end
end
