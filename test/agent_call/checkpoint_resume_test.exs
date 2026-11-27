defmodule AgentCall.CheckpointResumeTest do
  @moduledoc """
  The `:checkpoint` event and `resume_checkpoint/3`: design §25.4 and §25.5.

  A checkpoint is the state after a completed tool turn. The event is emitted
  exactly at that boundary, and `resume_checkpoint/3` starts the next model turn
  from the checkpoint without re-running a completed tool.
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

  alias LlmCall.{Content, Message, Request, ToolResult, Usage}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "a completed tool turn emits one :checkpoint after its results and before the next step" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               run_id: "run_checkpoint",
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [%Event{type: :checkpoint, step: 1, run_id: "run_checkpoint", data: data}] =
             Enum.filter(events, &(&1.type == :checkpoint))

    assert %{checkpoint: %Checkpoint{} = checkpoint} = data
    assert Map.keys(data) == [:checkpoint]

    assert checkpoint.version == 1
    assert checkpoint.run_id == "run_checkpoint"
    assert checkpoint.request == request([TestTools.Counting])
    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1
    assert checkpoint.usage == %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    assert checkpoint.last_usage == checkpoint.usage
    assert checkpoint.transcript == Enum.take(result.transcript, 3)

    assert [
             %Message{role: :user},
             %Message{role: :assistant},
             %Message{
               role: :user,
               content: [%ToolResult{call_id: "call_1", name: "count", content: "one"}]
             }
           ] = checkpoint.transcript

    # The checkpoint is the resume point, not the final answer.
    assert result.steps == 2
    assert result.tool_calls == 1
  end

  test "a run with two completed tool turns emits one checkpoint per turn" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               run_id: "run_two_turns",
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [
             %Event{type: :checkpoint, step: 1, data: %{checkpoint: %Checkpoint{} = first}},
             %Event{type: :checkpoint, step: 2, data: %{checkpoint: %Checkpoint{} = second}}
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    assert {first.steps, first.tool_calls} == {1, 1}
    assert {second.steps, second.tool_calls} == {2, 2}
    assert result.steps == 3
    assert result.tool_calls == 2
    assert TestTools.Counter.calls() == 2
  end

  test "a no-tool final answer emits no :checkpoint" do
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{}} =
             AgentCall.run(TestProvider.for_test(), request([]), on_event: observer())

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :finished
           ]

    refute Enum.any?(events, &(&1.type == :checkpoint))
  end

  test "an approval pause emits no :checkpoint" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "wait"}))
    )

    assert {:pending, %Pending{kind: :approval}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]),
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    refute Enum.any?(events, &(&1.type == :checkpoint))
  end

  test "a budget stop after a completed tool turn checkpoints before :finished" do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2"))
    ])

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               max_steps: 2,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [%Event{type: :checkpoint, step: 1, data: %{checkpoint: %Checkpoint{} = checkpoint}}] =
             Enum.filter(events, &(&1.type == :checkpoint))

    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1
    assert List.last(events).data.halt_reason == :budget
    assert result.tool_calls == 1
    assert TestTools.Counter.calls() == 1
  end

  test "a checkpoint before a next-turn cancel stop remains the last safe turn" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1"))
    )

    cancel_when = fn
      %{phase: :tools} -> :cont
      %{phase: :turn, step: 1} -> :cont
      %{phase: :turn, step: 2} -> {:cancel, :enough}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               cancel_when: cancel_when,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :finished
           ]

    assert [%Event{type: :checkpoint, step: 1, data: %{checkpoint: %Checkpoint{} = checkpoint}}] =
             Enum.filter(events, &(&1.type == :checkpoint))

    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1
    assert List.last(events).data.halt_reason == {:cancelled, :enough}
    assert result.steps == 1
    assert result.tool_calls == 1
    assert [_] = TestHTTPServer.requests()
  end

  test "a checkpoint before a next-turn prompt pause remains the last safe turn" do
    TestHTTPServer.put_response(
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1"))
    )

    prompt = fn
      %{phase: :turn, step: 2} -> {:ask, :question}
      _info -> :cont
    end

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               prompt: prompt,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :input_required,
             :finished
           ]

    assert [%Event{type: :checkpoint, step: 1, data: %{checkpoint: %Checkpoint{} = checkpoint}}] =
             Enum.filter(events, &(&1.type == :checkpoint))

    assert checkpoint.steps == 1
    assert checkpoint.tool_calls == 1
    assert pending.steps == 1
    assert pending.run_id == checkpoint.run_id
    assert [_] = TestHTTPServer.requests()
  end

  test "a stream failure emits no checkpoint for the failed turn and the last one retries it" do
    TestHTTPServer.put_responses([
      stream(Fixtures.openai_chat_tool_call_stream("count", %{"text" => "one"}, "call_1")),
      stream(
        Fixtures.openai_chat_stream([
          Fixtures.openai_chat_delta_chunk(%{"content" => "par"})
        ])
      )
    ])

    assert {:error, %Error{kind: :llm, cause: %LlmCall.Error{kind: :invalid_response}} = error} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               stream: true,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :text_delta,
             :finished
           ]

    assert [
             %Event{
               type: :checkpoint,
               step: 1,
               data: %{checkpoint: %Checkpoint{} = checkpoint}
             }
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    assert List.last(events).data.error == error
    assert TestTools.Counter.calls() == 1

    # The last checkpoint is the retry point; the completed tool is not re-run.
    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("done")))

    assert {:ok, %Result{} = retried} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint, [])

    assert retried.steps == 2
    assert retried.tool_calls == 1
    assert Enum.take(retried.transcript, 3) == checkpoint.transcript
    assert TestTools.Counter.calls() == 1
    assert [_] = TestHTTPServer.requests()
  end

  test "resume_checkpoint starts the next turn from the transcript without re-running tools" do
    {_result, checkpoint, initial_events} = run_one_tool_turn()
    assert Enum.any?(initial_events, &(&1.type == :checkpoint))
    assert TestTools.Counter.calls() == 1

    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [run_started | rest] = events
    assert run_started.step == nil
    assert run_started.run_id == "run_checkpoint_resume"
    assert run_started.data.resumed? == true
    assert run_started.data.tools == ["count", "gated"]
    assert Enum.all?(rest, &(&1.run_id == "run_checkpoint_resume"))
    assert Enum.map(events, & &1.step) == [nil, 2, 2, 2, 2, 2, 3, 3, nil]

    assert [
             %Event{
               type: :checkpoint,
               step: 2,
               data: %{checkpoint: %Checkpoint{} = next}
             }
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    assert next.run_id == "run_checkpoint_resume"
    assert next.steps == 2
    assert next.tool_calls == 2
    assert next.usage == %Usage{input_tokens: 20, output_tokens: 4, total_tokens: 24}
    assert next.last_usage == %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    assert next.transcript == Enum.take(result.transcript, 5)

    assert result.run_id == "run_checkpoint_resume"
    assert result.steps == 3
    assert result.tool_calls == 2
    assert result.usage == %Usage{input_tokens: 30, output_tokens: 6, total_tokens: 36}
    assert result.transcript == next.transcript ++ [List.last(result.transcript)]

    # Only the step-2 tool ran in the resumed run; the step-1 tool did not.
    assert TestTools.Counter.calls() == 2

    # The next request carries the checkpoint transcript, not a re-run turn.
    assert [first, _second] = TestHTTPServer.requests()
    assert %{"messages" => [user, assistant, tool_result]} = JSON.decode!(first.body)
    assert user["role"] == "user"
    assert assistant["role"] == "assistant"
    assert tool_result == %{"role" => "tool", "tool_call_id" => "call_1", "content" => "one"}
    assert [%{"id" => "call_1"}] = assistant["tool_calls"]
    refute String.contains?(first.body, "call_2")
  end

  test "a checkpoint already at the step budget returns exhausted without a request" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               max_steps: checkpoint.steps,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [:run_started, :finished]

    assert List.last(events).data == %{
             status: :exhausted,
             stop_reason: nil,
             steps: 1,
             tool_calls: 1,
             halt_reason: :budget
           }

    assert result.run_id == checkpoint.run_id
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.halt_reason == :budget
    assert result.steps == checkpoint.steps
    assert result.tool_calls == checkpoint.tool_calls
    assert result.usage == checkpoint.usage
    assert result.transcript == checkpoint.transcript
    assert TestHTTPServer.requests() == []
    assert TestTools.Counter.calls() == 1
  end

  test "a pause after a checkpoint is a normal Pending answered by resume/3" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "wait"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :approval_required,
             :finished
           ]

    refute Enum.any?(events, &(&1.type == :checkpoint))
    assert pending.kind == :approval
    assert pending.run_id == checkpoint.run_id
    assert pending.request == checkpoint.request
    assert pending.steps == 2
    assert pending.tool_calls == 1
    assert Enum.take(pending.transcript, 3) == checkpoint.transcript

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert [
             %Event{
               type: :checkpoint,
               step: 2,
               data: %{checkpoint: %Checkpoint{} = next}
             }
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    assert next.steps == 2
    assert next.tool_calls == 2
    assert result.steps == 3
    assert result.tool_calls == 2
    assert TestTools.Counter.calls() == 1
  end

  test "a re-supplied context policy runs at the checkpoint's next turn" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    context = fn messages, info ->
      send(self(), {:context, messages, info})
      {:stop, :context_stop}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               context: context,
               on_event: observer()
             )

    assert_receive {:context, messages, info}
    assert messages == checkpoint.transcript
    assert info.step == 2
    assert info.max_steps == 8
    assert info.request.messages == checkpoint.transcript

    assert Enum.map(events(), & &1.type) == [:run_started, :finished]
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.halt_reason == {:context, :context_stop}
    assert result.transcript == checkpoint.transcript
    assert result.usage == checkpoint.usage
    assert TestHTTPServer.requests() == []
    assert TestTools.Counter.calls() == 1
  end

  test "a re-supplied cancel_when policy stops at the checkpoint's next turn" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    cancel_when = fn info ->
      send(self(), {:cancel, info})
      {:cancel, :after_checkpoint}
    end

    assert {:exhausted, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               cancel_when: cancel_when,
               on_event: observer()
             )

    assert_receive {:cancel, info}
    assert info.phase == :turn
    assert info.step == 2
    assert info.usage == checkpoint.last_usage
    assert info.messages == checkpoint.transcript

    assert Enum.map(events(), & &1.type) == [:run_started, :finished]
    assert result.response == nil
    assert result.stop_reason == nil
    assert result.halt_reason == {:cancelled, :after_checkpoint}
    assert result.transcript == checkpoint.transcript
    assert TestHTTPServer.requests() == []
    assert TestTools.Counter.calls() == 1
  end

  test "a re-supplied prompt policy pauses normally after a checkpoint" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()
    TestHTTPServer.put_response(response(Fixtures.openai_chat_text("answered")))

    prompt = fn info ->
      send(self(), {:prompt, info})

      if info.step == 2, do: {:ask, :question}, else: :cont
    end

    assert {:pending, %Pending{kind: :input} = pending} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               prompt: prompt,
               on_event: observer()
             )

    assert_receive {:prompt, info}
    assert info.phase == :turn
    assert info.step == 2
    assert info.messages == checkpoint.transcript

    events = events()

    assert Enum.map(events, & &1.type) == [:run_started, :input_required, :finished]
    refute Enum.any?(events, &(&1.type == :checkpoint))
    assert pending.input.target == :turn
    assert pending.steps == 1
    assert pending.run_id == checkpoint.run_id
    assert pending.transcript == checkpoint.transcript
    assert TestHTTPServer.requests() == []

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending, input: {:answer, "yes"})

    assert result.steps == 2
    assert [request] = TestHTTPServer.requests()
    assert %{"messages" => wire} = JSON.decode!(request.body)
    assert Enum.map(wire, & &1["role"]) == ["user", "assistant", "tool", "user"]
    assert List.last(wire)["content"] == [%{"type" => "text", "text" => "yes"}]
  end

  test "a re-supplied stream mode checkpoints its completed streamed tool turn" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      stream(Fixtures.openai_chat_tool_call_stream("count", %{"text" => "two"}, "call_2")),
      stream(Fixtures.openai_chat_text_stream(["do", "ne"]))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               stream: true,
               on_event: observer()
             )

    events = events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :text_delta,
             :text_delta,
             :step_finished,
             :finished
           ]

    assert [
             %Event{
               type: :checkpoint,
               step: 2,
               data: %{checkpoint: %Checkpoint{} = next}
             }
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    assert next.steps == 2
    assert next.tool_calls == 2
    assert result.steps == 3
    assert result.tool_calls == 2
    assert TestTools.Counter.calls() == 2

    assert Enum.map(TestHTTPServer.requests(), &JSON.decode!(&1.body)["stream"]) == [true, true]
  end

  test "a re-supplied tool_opts governs the checkpoint's next tool turn" do
    {_result, checkpoint, _events} = run_one_tool_turn()
    TestHTTPServer.reset()

    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("gated", %{"text" => "two"}, "call_2")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.resume_checkpoint(TestProvider.for_test(), checkpoint,
               tool_opts: [approval: :granted]
             )

    assert result.steps == 3
    assert result.tool_calls == 2

    assert [
             _user,
             _assistant,
             _results,
             _second_assistant,
             %Message{
               role: :user,
               content: [%ToolResult{name: "gated", content: "two", is_error: false}]
             },
             _final
           ] = result.transcript

    assert TestHTTPServer.requests() |> length() == 2
  end

  test "Options.checkpoint accepts run options but not run_id or a decision" do
    format = fn value -> inspect(value) end

    assert {:ok, %Options{} = options} =
             Options.checkpoint(
               max_steps: 2,
               max_concurrency: 4,
               stream: true,
               tool_opts: [timeout: 50],
               max_result_bytes: 0,
               format_result: format,
               codec: :anthropic,
               headers: [{"x-api-key", "secret"}]
             )

    assert options.max_steps == 2
    assert options.max_concurrency == 4
    assert options.stream
    assert options.tool_opts == [timeout: 50]
    assert options.max_result_bytes == 0
    assert options.format_result == format
    assert options.codec == :anthropic
    assert options.headers == [{"x-api-key", "secret"}]
    assert options.run_id == nil
    assert options.approval == nil
    assert options.input == nil

    for opts <- [
          [run_id: "run_other"],
          [approval: :granted],
          [input: {:answer, "x"}],
          [unknown: true],
          [max_steps: 0]
        ] do
      assert {:error, %Error{kind: :configuration}} = Options.checkpoint(opts)
    end
  end

  test "a malformed checkpoint is refused before any event or request" do
    checkpoint = hand_built_checkpoint()

    invalid = [
      {"fake struct", %{__struct__: Checkpoint}},
      {"non-v1 version", %{checkpoint | version: 2}},
      {"nil version", %{checkpoint | version: nil}},
      {"empty run_id", %{checkpoint | run_id: ""}},
      {"nil run_id", %{checkpoint | run_id: nil}},
      {"bad request", %{checkpoint | request: :not_a_request}},
      {"nested fake request", %{checkpoint | request: %{__struct__: LlmCall.Request}}},
      {"incomplete nested request",
       %{checkpoint | request: %{__struct__: LlmCall.Request, messages: [], tools: []}}},
      {"non-list transcript", %{checkpoint | transcript: :not_a_list}},
      {"improper transcript",
       %{checkpoint | transcript: [%Message{role: :user, content: []} | :tail]}},
      {"bad transcript element", %{checkpoint | transcript: [%{role: :user}]}},
      {"negative steps", %{checkpoint | steps: -1}},
      {"non-integer steps", %{checkpoint | steps: 1.5}},
      {"negative tool_calls", %{checkpoint | tool_calls: -1}},
      {"bad usage", %{checkpoint | usage: :not_usage}},
      {"bad last_usage", %{checkpoint | last_usage: :not_usage}},
      {"non-list tools", %{checkpoint | request: %{request([]) | tools: :not_a_list}}},
      {"duplicate tools",
       %{checkpoint | request: request([TestTools.Weather, TestTools.Duplicate])}}
    ]

    for {label, bad} <- invalid do
      on_event = fn event -> send(self(), {:event, event}) end

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.resume_checkpoint(TestProvider.for_test(), bad, on_event: on_event),
             "expected #{label} to be refused"

      assert events() == []
      assert TestHTTPServer.requests() == []
    end

    assert TestTools.Counter.calls() == 0
  end

  test "resume_checkpoint rejects run_id, a decision and an unknown option before any event" do
    checkpoint = hand_built_checkpoint()

    for opts <- [
          [run_id: "run_other"],
          [approval: :granted],
          [input: {:answer, "x"}],
          [unknown: true]
        ] do
      on_event = fn event -> send(self(), {:event, event}) end

      assert {:error, %Error{kind: :configuration}} =
               AgentCall.resume_checkpoint(
                 TestProvider.for_test(),
                 checkpoint,
                 [on_event: on_event] ++ opts
               )

      assert events() == []
      assert TestHTTPServer.requests() == []
    end
  end

  defp run_one_tool_turn do
    TestHTTPServer.put_responses([
      response(Fixtures.openai_chat_tool_call("count", %{"text" => "one"}, "call_1")),
      response(Fixtures.openai_chat_text("done"))
    ])

    assert {:ok, %Result{} = result} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               run_id: "run_checkpoint_resume",
               on_event: observer()
             )

    events = events()

    assert [
             %Event{
               type: :checkpoint,
               step: 1,
               data: %{checkpoint: %Checkpoint{} = checkpoint}
             }
           ] = Enum.filter(events, &(&1.type == :checkpoint))

    {result, checkpoint, events}
  end

  defp hand_built_checkpoint do
    %Checkpoint{
      version: 1,
      run_id: "run_malformed",
      request: request([TestTools.Echo]),
      transcript: [
        %Message{role: :user, content: [%Content.Text{text: "ping"}]}
      ],
      steps: 1,
      tool_calls: 1,
      usage: %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12},
      last_usage: %Usage{input_tokens: 10, output_tokens: 2, total_tokens: 12}
    }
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

  defp observer, do: fn event -> send(self(), {:event, event}) end

  defp events do
    receive do
      {:event, %Event{} = event} -> [event | events()]
    after
      0 -> []
    end
  end

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp stream(body) do
    {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}
  end
end
