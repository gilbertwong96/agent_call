defmodule AgentCall.ParallelTest.Coordination do
  @moduledoc false

  @table :agent_call_parallel_coordination

  def start do
    if :ets.info(@table) != :undefined, do: :ets.delete(@table)
    :ets.new(@table, [:named_table, :public, :set])
    :ok
  end

  def stop do
    if :ets.info(@table) != :undefined, do: :ets.delete(@table)
    :ok
  end

  def arrive, do: :ets.update_counter(@table, :arrived, 1, {:arrived, 0})
  def arrived, do: :ets.lookup_element(@table, :arrived, 2)
end

defmodule AgentCall.ParallelTest.Barrier do
  @moduledoc false

  use ToolCall

  @doc """
  Wait until two barrier calls are running, then answer the label.

  A serial dispatch runs one barrier at a time, so the first returns
  `{:error, :barrier_timeout}`; a parallel dispatch releases both.

  ## Parameters
    * `label` - the result text
  """
  @spec barrier(label :: String.t()) :: {:ok, String.t()} | {:error, :barrier_timeout}
  def barrier(label) do
    AgentCall.ParallelTest.Coordination.arrive()

    case wait_until(fn -> AgentCall.ParallelTest.Coordination.arrived() >= 2 end, 1_000) do
      :ok -> {:ok, label}
      {:error, _reason} = error -> error
    end
  end

  defp wait_until(fun, timeout) do
    wait_until(fun, timeout, System.monotonic_time(:millisecond))
  end

  defp wait_until(fun, timeout, started) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) - started > timeout ->
        {:error, :barrier_timeout}

      true ->
        Process.sleep(5)
        wait_until(fun, timeout, started)
    end
  end
end

defmodule AgentCall.ParallelTest do
  @moduledoc """
  Parallel tool execution with positional result slots: design §23.2.

  A turn's calls keep their call-order slots whether they run serially or
  through `Task.async_stream/3`. A pause leaves its own slot and every unrun
  slot `nil`; results produced by a parallel batch keep their slots even after
  an earlier call paused. The final user turn is only sent when every slot is
  filled, and it is always in call order.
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

  alias AgentCall.ParallelTest.{Barrier, Coordination}
  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult}

  setup do
    {:ok, counter} = TestTools.Counter.start()
    on_exit(fn -> Agent.stop(counter) end)

    Coordination.start()
    on_exit(&Coordination.stop/0)

    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)
    :ok
  end

  test "max_concurrency 1 keeps a serial pause's slots, remaining and call order" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               max_concurrency: 1
             )

    assert pending.results == [
             %ToolResult{call_id: "call_1", name: "count", content: "one", is_error: false},
             nil,
             nil
           ]

    assert Enum.map(pending.remaining, & &1.id) == ["call_2", "call_3"]
    assert Enum.map(pending.remaining, & &1.name) == ["gated", "count"]
    assert pending.tool_calls == 1
    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_concurrency: 1
             )

    # Only the not-yet-run call after the pause executes on resume.
    assert TestTools.Counter.calls() == 2

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["one", "two", "three"]
    assert result.steps == 2
    assert result.tool_calls == 3
  end

  test "the default max_concurrency is 1 and keeps each start before its result" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"count", %{"text" => "two"}, "call_2"}
      ]),
      text("done")
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               on_event: on_event
             )

    events = mailbox_events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert hd(events).data.max_concurrency == 1

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2"]
    assert result.tool_calls == 2
  end

  test "a pause stops later waves and resume fills the empty slots in call order" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "gated"}, "call_1"},
        {"count", %{"text" => "two"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Gated, TestTools.Counting]),
               max_concurrency: 2
             )

    # The first wave starts calls 1 and 2. Call 1 pauses, call 2 finishes, and
    # call 3 was never started: its slot stays nil and it remains to resume.
    assert [nil, counted, nil] = pending.results
    assert %ToolResult{call_id: "call_2", content: "two", is_error: false} = counted
    assert Enum.map(pending.remaining, & &1.id) == ["call_1", "call_3"]
    assert pending.tool_calls == 1
    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_concurrency: 2
             )

    assert TestTools.Counter.calls() == 2

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["gated", "two", "three"]
    assert result.tool_calls == 3
  end

  test "a first pause at index 1 in the first wave keeps the earlier result and resumes in order" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               max_concurrency: 2
             )

    # Calls 1 and 2 are the first wave. Call 1 finishes, call 2 pauses, and call
    # 3 was never started because a pause stops later waves.
    assert [
             %ToolResult{call_id: "call_1", name: "count", content: "one", is_error: false},
             nil,
             nil
           ] = pending.results

    assert Enum.map(pending.remaining, & &1.id) == ["call_2", "call_3"]
    assert pending.tool_calls == 1
    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_concurrency: 2
             )

    assert TestTools.Counter.calls() == 2

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["one", "two", "three"]
    assert result.tool_calls == 3
  end

  test "parallel calls run concurrently while a gated call pauses, keeping later results" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "gated"}, "call_1"},
        {"barrier", %{"label" => "first"}, "call_2"},
        {"barrier", %{"label" => "second"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{kind: :approval} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Gated, Barrier]),
               max_concurrency: 3
             )

    # The two barriers only answer if they run at the same time. Their results
    # keep their call-order slots after the earlier gated call paused.
    assert [nil, first, second] = pending.results
    assert %ToolResult{call_id: "call_2", content: "first", is_error: false} = first
    assert %ToolResult{call_id: "call_3", content: "second", is_error: false} = second
    assert Enum.map(pending.remaining, & &1.id) == ["call_1"]
    assert pending.tool_calls == 2

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_concurrency: 3
             )

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["gated", "first", "second"]
    assert result.tool_calls == 3
  end

  test "two gated calls in a parallel batch pause twice with carried counters" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "one"}, "call_1"},
        {"count", %{"text" => "two"}, "call_2"},
        {"gated", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{kind: :approval} = first} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Gated, TestTools.Counting]),
               max_concurrency: 3
             )

    assert [nil, counted, nil] = first.results
    assert %ToolResult{call_id: "call_2", content: "two", is_error: false} = counted
    assert Enum.map(first.remaining, & &1.id) == ["call_1", "call_3"]
    assert first.approval.args == %{"text" => "one"}
    assert first.tool_calls == 1
    assert first.last_usage.input_tokens == 10
    assert TestTools.Counter.calls() == 1

    assert {:pending, %Pending{kind: :approval} = second} =
             AgentCall.resume(TestProvider.for_test(), first,
               approval: :granted,
               max_concurrency: 3
             )

    assert [ran, kept, nil] = second.results
    assert %ToolResult{call_id: "call_1", content: "one", is_error: false} = ran
    assert kept == counted
    assert Enum.map(second.remaining, & &1.id) == ["call_3"]
    assert second.approval.args == %{"text" => "three"}
    assert second.tool_calls == 2
    assert second.usage == first.usage
    assert second.last_usage == first.last_usage
    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), second,
               approval: :granted,
               max_concurrency: 3
             )

    assert TestTools.Counter.calls() == 1
    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["one", "two", "three"]
    assert result.steps == 2
    assert result.tool_calls == 3
    assert result.usage.input_tokens == 20
    assert result.usage.output_tokens == 4
  end

  test "an input pause then an approval pause keep the slots and never run the input tool" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"ask", ask_args(), "call_1"},
        {"gated", %{"text" => "gated"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"}
      ]),
      text("done")
    ])

    request = request([TestTools.Ask, TestTools.Gated, TestTools.Counting])

    assert {:pending, %Pending{kind: :input} = input} =
             AgentCall.run(TestProvider.for_test(), request, max_concurrency: 3)

    assert [nil, nil, counted] = input.results
    assert %ToolResult{call_id: "call_3", content: "three", is_error: false} = counted
    assert Enum.map(input.remaining, & &1.id) == ["call_1", "call_2"]
    assert input.tool_calls == 1
    assert TestTools.Counter.calls() == 1

    assert {:pending, %Pending{kind: :approval} = approval} =
             AgentCall.resume(TestProvider.for_test(), input,
               input: {:answer, "staging"},
               max_concurrency: 3
             )

    assert [answered, nil, kept] = approval.results
    assert %ToolResult{call_id: "call_1", content: "staging", is_error: false} = answered
    assert kept == counted
    assert Enum.map(approval.remaining, & &1.id) == ["call_2"]
    assert approval.tool_calls == 2
    assert TestTools.Counter.calls() == 1

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), approval,
               approval: :granted,
               max_concurrency: 3
             )

    # The marked input function never ran; only the normal call did.
    assert TestTools.Counter.calls() == 1

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3"]
    assert Enum.map(results, & &1.content) == ["staging", "gated", "three"]
    assert result.tool_calls == 3
  end

  test "a tool prompt asks fresh on resume, and a :cont still reaches approval" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "gated"}, "call_1"},
        {"count", %{"text" => "counted"}, "call_2"}
      ]),
      text("done")
    ])

    parent = self()

    prompt = fn info ->
      send(parent, {:prompt, info.phase})

      case info.phase do
        {:tool, %ToolCall{name: "count"}} -> {:ask, :which_text}
        _ -> :cont
      end
    end

    assert {:pending, %Pending{kind: :approval} = first} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Gated, TestTools.Counting]),
               prompt: prompt,
               max_concurrency: 2
             )

    assert [nil, nil] = first.results
    assert Enum.map(first.remaining, & &1.id) == ["call_1", "call_2"]

    assert {:pending, %Pending{kind: :input} = second} =
             AgentCall.resume(TestProvider.for_test(), first,
               approval: :granted,
               prompt: prompt,
               max_concurrency: 2
             )

    # The re-dispatched gated call is offered to the prompt policy again and its
    # :cont reaches approval, which is granted; the count call then asks.
    assert [ran, nil] = second.results
    assert %ToolResult{call_id: "call_1", content: "gated", is_error: false} = ran
    assert Enum.map(second.remaining, & &1.id) == ["call_2"]
    assert second.tool_calls == 1
    assert TestTools.Counter.calls() == 0

    phases = prompt_phases()
    assert Enum.any?(phases, &match?({:tool, %ToolCall{name: "gated"}}, &1))
    assert Enum.any?(phases, &match?({:tool, %ToolCall{name: "count"}}, &1))

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), second,
               input: {:answer, "answered"},
               prompt: prompt,
               max_concurrency: 2
             )

    # The answer replaces the prompted call; it did not run.
    assert TestTools.Counter.calls() == 0

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2"]
    assert Enum.map(results, & &1.content) == ["gated", "answered"]
    assert result.tool_calls == 2
  end

  test "invalid UTF-8 in a parallel batch aborts instead of reaching the codec" do
    TestHTTPServer.put_response(
      tool_calls(for i <- 1..4, do: {"count", %{"text" => "x"}, "call_#{i}"})
    )

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:error, %Error{kind: :tool, message: message}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               format_result: fn _value -> <<0xFF>> end,
               max_concurrency: 4,
               on_event: on_event
             )

    assert message =~ "not valid UTF-8"
    # The batch stops at the first failed render rather than fabricating a
    # result the codec could not encode on the next request.
    types = Enum.map(mailbox_events(), & &1.type)

    # The assistant response lands before the wave starts, so `:step_finished`
    # precedes the four announcements; every call is announced before any is
    # collected, so all four are present.
    assert Enum.take(types, 3) == [:run_started, :step_started, :step_finished]
    assert Enum.count(types, &(&1 == :tool_call_started)) == 4
    refute :tool_result in types
    assert List.last(types) == :finished
  end

  test "a failed render does not stop the caller from retrying the pause" do
    # A gated call pauses before it runs, so the pause is produced without a
    # first model turn; the renderer is what fails on the resume.
    TestHTTPServer.put_response(tool_calls([{"gated", %{"text" => "x"}, "call_1"}]))

    {:pending, pending} =
      AgentCall.run(TestProvider.for_test(), request([TestTools.Gated]), [])

    {:error, %Error{kind: :tool}} =
      AgentCall.resume(TestProvider.for_test(), pending,
        approval: :granted,
        format_result: fn _value -> <<0xFF>> end
      )

    # The pending is data, so a resume whose renderer failed can be retried; the
    # record itself was not mutated by the failed attempt.
    TestHTTPServer.put_response(text("done"))

    assert {:ok, result} =
             AgentCall.resume(TestProvider.for_test(), pending, approval: :granted)

    assert result.tool_calls == 1
  end

  test "a dispatcher :tool error in a parallel batch aborts without a fabricated result" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "ok"}, "call_1"},
        {"count", %{"text" => "boom"}, "call_2"}
      ])
    ])

    format_result = fn
      "boom" -> raise "render failed"
      value -> value
    end

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:error, %Error{kind: :tool, message: message}} =
             AgentCall.run(TestProvider.for_test(), request([TestTools.Counting]),
               format_result: format_result,
               max_concurrency: 2,
               on_event: on_event
             )

    assert message =~ "format_result/1 raised"

    # Both calls ran, but no result was invented for the failed renderer.
    assert TestTools.Counter.calls() == 2
    assert [_request] = TestHTTPServer.requests()

    events = mailbox_events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_call_started,
             :tool_result,
             :finished
           ]

    assert %Event{data: %{call: %ToolCall{id: "call_1"}, result: %ToolResult{call_id: "call_1"}}} =
             Enum.at(events, 5)

    assert %Event{data: %{status: :error, error: %Error{kind: :tool}, tool_calls: 0}} =
             List.last(events)
  end

  test "parallel events announce every call, omit a paused result, and follow the batch" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"gated", %{"text" => "gated"}, "call_1"},
        {"count", %{"text" => "counted"}, "call_2"}
      ]),
      text("done")
    ])

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Gated, TestTools.Counting]),
               max_concurrency: 2,
               on_event: on_event
             )

    assert [nil, result] = pending.results
    assert %ToolResult{call_id: "call_2"} = result

    events = mailbox_events()

    assert Enum.map(events, & &1.type) == [
             :run_started,
             :step_started,
             :step_finished,
             :tool_call_started,
             :tool_call_started,
             :tool_result,
             :approval_required,
             :finished
           ]

    assert [run_started, _step_started, _step_finished, first_start, second_start, call_result] =
             Enum.take(events, 6)

    assert run_started.data.max_concurrency == 2
    assert %Event{data: %{call: %ToolCall{id: "call_1"}}} = first_start
    assert %Event{data: %{call: %ToolCall{id: "call_2"}}} = second_start
    assert %Event{data: %{call: %ToolCall{id: "call_2"}, result: ^result}} = call_result

    # The paused call has no result of its own, and approval follows the batch.
    refute Enum.any?(events, fn
             %Event{type: :tool_result, data: %{call: %ToolCall{id: "call_1"}}} -> true
             _event -> false
           end)

    assert Enum.find_index(events, &(&1.type == :approval_required)) >
             Enum.find_index(events, &(&1.type == :tool_result))

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               max_concurrency: 2
             )

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2"]
  end

  test "a parallel pause resumed without max_concurrency runs its remaining calls serially" do
    TestHTTPServer.put_responses([
      tool_calls([
        {"count", %{"text" => "one"}, "call_1"},
        {"gated", %{"text" => "two"}, "call_2"},
        {"count", %{"text" => "three"}, "call_3"},
        {"count", %{"text" => "four"}, "call_4"}
      ]),
      text("done")
    ])

    assert {:pending, %Pending{} = pending} =
             AgentCall.run(
               TestProvider.for_test(),
               request([TestTools.Counting, TestTools.Gated]),
               max_concurrency: 2
             )

    assert [%ToolResult{call_id: "call_1"}, nil, nil, nil] = pending.results
    assert Enum.map(pending.remaining, & &1.id) == ["call_2", "call_3", "call_4"]

    parent = self()
    on_event = fn event -> send(parent, {:event, event}) end

    assert {:ok, %Result{} = result} =
             AgentCall.resume(TestProvider.for_test(), pending,
               approval: :granted,
               on_event: on_event
             )

    resumed_events = mailbox_events()

    # The default batch size is 1: each remaining call starts and finishes
    # before the next starts, unlike a parallel wave that announces every call
    # before its results.
    assert Enum.map(resumed_events, & &1.type) == [
             :run_started,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :tool_result,
             :tool_call_started,
             :tool_result,
             :checkpoint,
             :step_started,
             :step_finished,
             :finished
           ]

    assert hd(resumed_events).data.max_concurrency == 1

    assert [_, _, %Message{role: :user, content: results}, _] = result.transcript
    assert Enum.map(results, & &1.call_id) == ["call_1", "call_2", "call_3", "call_4"]
    assert Enum.map(results, & &1.content) == ["one", "two", "three", "four"]
    assert result.tool_calls == 4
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

  defp ask_args, do: %{"question" => "which env?", "options" => ["staging", "prod"]}

  defp tool_calls(calls), do: response(Fixtures.openai_chat_tool_calls(calls))

  defp text(text), do: response(Fixtures.openai_chat_text(text))

  defp response(body) do
    {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  defp mailbox_events do
    for {:event, %Event{} = event} <- mailbox(), do: event
  end

  defp prompt_phases do
    for {:prompt, phase} <- mailbox(), do: phase
  end
end
