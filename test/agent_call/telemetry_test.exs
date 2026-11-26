defmodule AgentCall.TelemetryTest do
  @moduledoc """
  The `:telemetry` spans of design §23.3.

  Each test attaches one handler for every span event and detaches it on exit,
  so it observes the process-global events a run emits from its own process and
  from parallel tool tasks. Metadata is asserted exactly, apart from the
  library-provided `telemetry_span_context`, which is how these tests prove that
  no messages, tool arguments or results, headers or credentials leak into it.
  """

  use ExUnit.Case, async: false

  alias AgentCall.{Fixtures, Pending, Result, TestHTTPServer, TestProvider, TestTools}

  alias LlmCall.{Content, Message, Request, Response, ToolCall}

  @events [
    [:agent_call, :run, :start],
    [:agent_call, :run, :stop],
    [:agent_call, :run, :exception],
    [:agent_call, :turn, :start],
    [:agent_call, :turn, :stop],
    [:agent_call, :turn, :exception],
    [:agent_call, :tool, :start],
    [:agent_call, :tool, :stop],
    [:agent_call, :tool, :exception],
    [:agent_call, :stream, :start],
    [:agent_call, :stream, :stop],
    [:agent_call, :stream, :exception]
  ]

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    attach_handler()
    :ok
  end

  test "run, turn and tool spans bracket a completed run and carry no payloads" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "tool-argument-secret"})),
      response(Fixtures.openai_chat_text("final-answer-secret"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               run_id: "run_telemetry"
             )

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :tool, :start],
             [:agent_call, :tool, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert result.run_id == "run_telemetry"

    run_metadata = %{
      run_id: "run_telemetry",
      max_steps: 8,
      stream?: false,
      max_concurrency: 1,
      cancel?: false
    }

    assert [{_start_measurements, start_metadata}] = spans(messages, :run, :start)
    assert_metadata(start_metadata, run_metadata)

    assert [{stop_measurements, stop_metadata}] = spans(messages, :run, :stop)
    assert_metadata(stop_metadata, run_metadata)
    assert_duration(stop_measurements)

    turn_metadata = %{run_id: "run_telemetry", stream?: false}

    assert for(
             {_measurements, metadata} <- spans(messages, :turn, :start),
             do: Map.drop(metadata, [:telemetry_span_context])
           ) == [
             Map.put(turn_metadata, :step, 1),
             Map.put(turn_metadata, :step, 2)
           ]

    assert for(
             {_measurements, metadata} <- spans(messages, :turn, :stop),
             do: Map.drop(metadata, [:telemetry_span_context])
           ) == [
             Map.put(turn_metadata, :step, 1),
             Map.put(turn_metadata, :step, 2)
           ]

    assert [{_measurements, tool_start}] = spans(messages, :tool, :start)

    assert Map.drop(tool_start, [:telemetry_span_context]) == %{
             run_id: "run_telemetry",
             step: 1,
             tool: "echo",
             module: TestTools.Echo
           }

    assert [{tool_stop_measurements, tool_stop}] = spans(messages, :tool, :stop)

    assert Map.drop(tool_stop, [:telemetry_span_context]) == %{
             run_id: "run_telemetry",
             step: 1,
             tool: "echo",
             module: TestTools.Echo,
             outcome: :ok
           }

    assert_duration(tool_stop_measurements)
    assert spans(messages, :stream, :start) == []
    assert_stop_durations(messages)

    refute inspect(messages) =~ "tool-argument-secret"
    refute inspect(messages) =~ "final-answer-secret"
    refute inspect(messages) =~ "ping"
  end

  test "an approval pause stops its tool span :pending and a resume keeps the run id" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "approval-argument-secret"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:pending, %Pending{run_id: "run_pause"} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]),
               run_id: "run_pause"
             )

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :tool, :start],
             [:agent_call, :tool, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{_measurements, tool_start}] = spans(messages, :tool, :start)

    assert Map.drop(tool_start, [:telemetry_span_context]) == %{
             run_id: "run_pause",
             step: 1,
             tool: "gated",
             module: TestTools.Gated
           }

    assert [{measurements, tool_stop}] = spans(messages, :tool, :stop)

    assert Map.drop(tool_stop, [:telemetry_span_context]) == %{
             run_id: "run_pause",
             step: 1,
             tool: "gated",
             module: TestTools.Gated,
             outcome: :pending
           }

    assert_duration(measurements)
    assert_stop_durations(messages)
    refute inspect(messages) =~ "approval-argument-secret"

    assert {:ok, %Result{run_id: "run_pause"}} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    resumed = telemetry_messages()

    assert event_names(resumed) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :tool, :start],
             [:agent_call, :tool, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert Enum.all?(
             for({_event, _measurements, metadata} <- resumed, do: metadata),
             fn metadata ->
               metadata.run_id == "run_pause"
             end
           )

    assert [{_measurements, resumed_tool_stop}] = spans(resumed, :tool, :stop)
    assert resumed_tool_stop.outcome == :ok
    assert [run_start] = spans(resumed, :run, :start)

    assert Map.drop(elem(run_start, 1), [:telemetry_span_context]) == %{
             run_id: "run_pause",
             max_steps: 8,
             stream?: false,
             max_concurrency: 1,
             cancel?: false
           }

    assert_stop_durations(resumed)
  end

  test "a marked input call's tool span stops :pending without its question" do
    TestHTTPServer.put_response(
      response(
        Fixtures.openai_chat_tool_call("ask", %{
          "question" => "input-question-secret",
          "options" => ["yes", "no"]
        })
      )
    )

    assert {:pending, %Pending{kind: :input}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]), run_id: "run_input")

    messages = telemetry_messages()

    assert [{_measurements, tool_start}] = spans(messages, :tool, :start)

    assert Map.drop(tool_start, [:telemetry_span_context]) == %{
             run_id: "run_input",
             step: 1,
             tool: "ask",
             module: TestTools.Ask
           }

    assert [{measurements, tool_stop}] = spans(messages, :tool, :stop)

    assert Map.drop(tool_stop, [:telemetry_span_context]) == %{
             run_id: "run_input",
             step: 1,
             tool: "ask",
             module: TestTools.Ask,
             outcome: :pending
           }

    assert_duration(measurements)
    assert_stop_durations(messages)
    refute inspect(messages) =~ "input-question-secret"
  end

  test "the run span reports a configured cancellation policy" do
    assert {:exhausted, %Result{halt_reason: {:cancelled, :stop}}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               run_id: "run_cancel",
               cancel_when: fn _info -> {:cancel, :stop} end
             )

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{_measurements, run_start}] = spans(messages, :run, :start)

    assert Map.drop(run_start, [:telemetry_span_context]) == %{
             run_id: "run_cancel",
             max_steps: 8,
             stream?: false,
             max_concurrency: 1,
             cancel?: true
           }

    assert spans(messages, :tool, :start) == []
    assert_stop_durations(messages)
  end

  test "a dispatcher error stops its tool span :error and the run span normally" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("echo", %{"text" => "hi"}))
    )

    assert {:error, %AgentCall.Error{kind: :tool}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Echo]),
               run_id: "run_error",
               format_result: fn _value -> :not_a_binary end
             )

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :tool, :start],
             [:agent_call, :tool, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{measurements, tool_stop}] = spans(messages, :tool, :stop)

    assert Map.drop(tool_stop, [:telemetry_span_context]) == %{
             run_id: "run_error",
             step: 1,
             tool: "echo",
             module: TestTools.Echo,
             outcome: :error
           }

    assert_duration(measurements)
    assert spans(messages, :run, :exception) == []
    assert spans(messages, :turn, :exception) == []
    assert spans(messages, :tool, :exception) == []
    assert_stop_durations(messages)
  end

  test "a tool result with is_error reports the tool span :error" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("fail", %{})),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Fail]),
               run_id: "run_tool_error"
             )

    assert result.tool_calls == 1

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :tool, :start],
             [:agent_call, :tool, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{measurements, tool_stop}] = spans(messages, :tool, :stop)

    assert Map.drop(tool_stop, [:telemetry_span_context]) == %{
             run_id: "run_tool_error",
             step: 1,
             tool: "fail",
             module: TestTools.Fail,
             outcome: :error
           }

    assert_duration(measurements)
    assert_stop_durations(messages)
  end

  test "a streamed turn emits a stream span with its run id and step, but no text" do
    TestHTTPServer.put_response(stream(Fixtures.openai_chat_text_stream(["stream-", "secret"])))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]),
               run_id: "run_stream",
               stream: true
             )

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :stream, :start],
             [:agent_call, :stream, :stop],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{_measurements, stream_start}] = spans(messages, :stream, :start)

    assert Map.drop(stream_start, [:telemetry_span_context]) == %{
             run_id: "run_stream",
             step: 1
           }

    assert [{measurements, stream_stop}] = spans(messages, :stream, :stop)

    assert Map.drop(stream_stop, [:telemetry_span_context]) == %{
             run_id: "run_stream",
             step: 1
           }

    assert_duration(measurements)

    assert [run_start] = spans(messages, :run, :start)
    assert elem(run_start, 1).stream? == true

    assert [{_measurements, turn_start}] = spans(messages, :turn, :start)
    assert turn_start.stream? == true
    assert turn_start.step == 1
    assert_stop_durations(messages)
    refute inspect(messages) =~ "stream-"
    refute inspect(messages) =~ "secret"
  end

  @tag capture_log: true
  test "a failed stream emits a stream exception and keeps the llm error outcome" do
    TestHTTPServer.put_response(
      stream(
        Fixtures.openai_chat_stream([Fixtures.openai_chat_delta_chunk(%{"content" => "Hel"})])
      )
    )

    assert {:error, %AgentCall.Error{kind: :llm, cause: %LlmCall.Error{}} = error} =
             AgentCall.run(TestProvider.for_test(), request([]),
               run_id: "run_stream_error",
               stream: true
             )

    assert error.kind == :llm

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :stream, :start],
             [:agent_call, :stream, :exception],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{_measurements, stream_start}] = spans(messages, :stream, :start)

    assert Map.drop(stream_start, [:telemetry_span_context]) == %{
             run_id: "run_stream_error",
             step: 1
           }

    assert [{exception_measurements, exception_metadata}] =
             spans(messages, :stream, :exception)

    assert is_integer(exception_measurements.duration)
    assert exception_metadata.kind == :error
    assert exception_metadata.run_id == "run_stream_error"
    assert exception_metadata.step == 1
    assert spans(messages, :stream, :stop) == []
    assert_stop_durations(messages)
  end

  @tag capture_log: true
  test "a raising telemetry handler cannot change the outcome" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("pong")))

    parent = self()
    handler_id = {__MODULE__, :raising, make_ref()}

    :telemetry.attach_many(
      handler_id,
      @events,
      &__MODULE__.handle_raising_event/4,
      parent
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([]), run_id: "run_handler")

    assert Response.text(result.response) == "pong"
    assert result.run_id == "run_handler"

    messages = telemetry_messages()

    assert event_names(messages) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert_received :raising_handler_ran
    assert_stop_durations(messages)
  end

  test "a tool-target input answer reuses the pending span and resumes the turn at the paused step" do
    TestHTTPServer.put_responses([
      response(
        Fixtures.openai_chat_tool_call("ask", %{
          "question" => "which env?",
          "options" => ["staging", "prod"]
        })
      ),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Ask]),
               run_id: "run_input_resume"
             )

    initial = telemetry_messages()
    assert [{_measurements, tool_stop}] = spans(initial, :tool, :stop)
    assert tool_stop.outcome == :pending

    assert {:ok, %Result{run_id: "run_input_resume"}} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:answer, "staging"})

    resumed = telemetry_messages()

    assert event_names(resumed) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    # The answer is not a new `run_one`: no tool span is emitted on resume.
    assert spans(resumed, :tool, :start) == []
    assert spans(resumed, :tool, :stop) == []

    assert for(
             {_measurements, metadata} <- spans(resumed, :turn, :start),
             do: Map.drop(metadata, [:telemetry_span_context])
           ) == [
             %{run_id: "run_input_resume", step: 1, stream?: false},
             %{run_id: "run_input_resume", step: 2, stream?: false}
           ]

    assert_stop_durations(resumed)
  end

  test "a turn-target input answer resumes at the paused step, not as a tool call" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"})),
      response(Fixtures.openai_chat_text("done"))
    ])

    prompt = fn
      %{phase: :turn, step: 2} -> {:ask, :which_env}
      _info -> :cont
    end

    assert {:pending, %Pending{kind: :input, input: %{target: :turn}} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               prompt: prompt,
               run_id: "run_turn_resume"
             )

    assert pending.steps == 1
    assert pending.remaining == []
    _ = telemetry_messages()

    assert {:ok, %Result{run_id: "run_turn_resume", steps: 2}} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:answer, "staging"})

    resumed = telemetry_messages()

    assert event_names(resumed) == [
             [:agent_call, :run, :start],
             [:agent_call, :turn, :start],
             [:agent_call, :turn, :stop],
             [:agent_call, :run, :stop]
           ]

    assert [{_measurements, turn_start}] = spans(resumed, :turn, :start)
    assert turn_start.step == 2
    assert turn_start.run_id == "run_turn_resume"
    assert spans(resumed, :tool, :start) == []
    assert_stop_durations(resumed)
  end

  test "parallel tool spans carry the run id and each call's own outcome" do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    TestHTTPServer.put_response(
      response(
        Fixtures.openai_chat_tool_calls([
          {"count", %{"text" => "one"}, "call_1"},
          {"gated", %{"text" => "two"}, "call_2"},
          {"count", %{"text" => "three"}, "call_3"}
        ])
      )
    )

    assert {:pending, %Pending{}} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               run_id: "run_parallel",
               max_concurrency: 3
             )

    messages = telemetry_messages()

    assert [{_measurements, run_start}] = spans(messages, :run, :start)

    assert Map.drop(run_start, [:telemetry_span_context]) == %{
             run_id: "run_parallel",
             max_steps: 8,
             stream?: false,
             max_concurrency: 3,
             cancel?: false
           }

    assert [_, _, _] = tool_starts = spans(messages, :tool, :start)

    assert Enum.sort(
             for {_measurements, metadata} <- tool_starts,
                 do: Map.drop(metadata, [:telemetry_span_context])
           ) == [
             %{run_id: "run_parallel", step: 1, tool: "count", module: TestTools.Counting},
             %{run_id: "run_parallel", step: 1, tool: "count", module: TestTools.Counting},
             %{run_id: "run_parallel", step: 1, tool: "gated", module: TestTools.Gated}
           ]

    assert [_, _, _] = tool_stops = spans(messages, :tool, :stop)

    assert Enum.sort(
             for {_measurements, metadata} <- tool_stops,
                 do: {metadata.tool, metadata.outcome}
           ) == [{"count", :ok}, {"count", :ok}, {"gated", :pending}]

    assert Enum.all?(
             for({_measurements, metadata} <- tool_stops, do: metadata.run_id),
             &(&1 == "run_parallel")
           )

    assert_stop_durations(messages)
  end

  test "a parallel tool task that exits abnormally is a :tool error and leaves its span open" do
    TestHTTPServer.put_response(
      response(
        Fixtures.openai_chat_tool_calls([
          {"kill", %{}, "call_1"},
          {"echo", %{"text" => "survived"}, "call_2"}
        ])
      )
    )

    # `Task.async_stream/3` links its tasks to the caller, so trap the kill
    # signal here; the stream then yields `{:exit, :killed}` for that call.
    Process.flag(:trap_exit, true)

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:error, %AgentCall.Error{kind: :tool, message: message}} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Kill, TestTools.Echo]),
               run_id: "run_task_exit",
               max_concurrency: 2,
               on_event: on_event
             )

    assert message =~ "tool task exited: :killed"

    # The completed call is reported, but the run is still an error: the dead
    # call has no result and the finished event does not claim success.
    assert_received {:event,
                     %AgentCall.Event{
                       type: :tool_result,
                       data: %{call: %ToolCall{id: "call_2"}}
                     }}

    refute_received {:event,
                     %AgentCall.Event{
                       type: :tool_result,
                       data: %{call: %ToolCall{id: "call_1"}}
                     }}

    assert_received {:event,
                     %AgentCall.Event{
                       type: :finished,
                       data: %{status: :error, error: %AgentCall.Error{kind: :tool}}
                     }}

    messages = telemetry_messages()

    assert [{_measurements, echo_stop}] = spans(messages, :tool, :stop)
    assert echo_stop.tool == "echo"
    assert echo_stop.outcome == :ok

    starts = spans(messages, :tool, :start)

    assert Enum.sort(for {_measurements, metadata} <- starts, do: metadata.tool) == [
             "echo",
             "kill"
           ]

    assert [{_measurements, killed_start}] =
             Enum.filter(starts, fn {_measurements, metadata} -> metadata.tool == "kill" end)

    assert killed_start.run_id == "run_task_exit"

    refute Enum.any?(spans(messages, :tool, :stop), fn {_measurements, metadata} ->
             metadata.telemetry_span_context == killed_start.telemetry_span_context
           end)
  end

  @doc false
  def handle_event(event, measurements, metadata, parent) do
    send(parent, {:telemetry, event, measurements, metadata})
  end

  @doc false
  def handle_raising_event(_event, _measurements, _metadata, parent) do
    send(parent, :raising_handler_ran)
    raise "telemetry handler boom"
  end

  defp attach_handler do
    parent = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach_many(handler_id, @events, &__MODULE__.handle_event/4, parent)

    on_exit(fn -> :telemetry.detach(handler_id) end)
    handler_id
  end

  defp telemetry_messages do
    receive do
      {:telemetry, event, measurements, metadata} ->
        [{event, measurements, metadata} | telemetry_messages()]
    after
      0 -> []
    end
  end

  defp event_names(messages), do: Enum.map(messages, &elem(&1, 0))

  defp spans(messages, kind, phase) do
    for {[:agent_call, ^kind, ^phase], measurements, metadata} <- messages do
      {measurements, metadata}
    end
  end

  defp assert_metadata(metadata, expected) do
    assert Map.drop(metadata, [:telemetry_span_context]) == expected
  end

  defp assert_duration(%{duration: duration}) do
    assert is_integer(duration)
    assert duration >= 0
  end

  defp assert_stop_durations(messages) do
    messages
    |> Enum.filter(fn {event, _measurements, _metadata} -> List.last(event) == :stop end)
    |> Enum.each(fn {_event, measurements, _metadata} -> assert_duration(measurements) end)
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

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end
end
