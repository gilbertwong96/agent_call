defmodule AgentCall.SequencePropertyTest.Log do
  @moduledoc false

  use Agent

  # Unlinked on purpose: ExUnit ends the test process with a non-normal reason,
  # which takes a linked agent down while `on_exit` is still running, so the
  # stop below raced it and failed with `no process`. `on_exit` is then the only
  # thing that ends the agent, which is what the stop expects.
  def start do
    Agent.start(fn -> fresh() end, name: __MODULE__)
  end

  def stop, do: Agent.stop(__MODULE__)

  def reset, do: Agent.update(__MODULE__, fn _state -> fresh() end)

  def begin_call do
    Agent.update(__MODULE__, fn state ->
      in_flight = state.in_flight + 1

      %{state | in_flight: in_flight, max_in_flight: max(in_flight, state.max_in_flight)}
    end)
  end

  def end_call,
    do: Agent.update(__MODULE__, fn state -> %{state | in_flight: state.in_flight - 1} end)

  def record(label),
    do: Agent.update(__MODULE__, fn state -> %{state | entries: [label | state.entries]} end)

  def entries, do: Agent.get(__MODULE__, &Enum.reverse(&1.entries))

  def max_in_flight, do: Agent.get(__MODULE__, & &1.max_in_flight)

  defp fresh, do: %{entries: [], in_flight: 0, max_in_flight: 0}
end

defmodule AgentCall.SequencePropertyTest.Recorder do
  @moduledoc false

  use ToolCall

  @doc """
  Record the label, staying "in flight" long enough for a parallel wave to overlap.

  ## Parameters
    * `label` - the label this call carries
  """
  @spec record(label :: String.t()) :: {:ok, String.t()}
  def record(label) do
    AgentCall.SequencePropertyTest.Log.begin_call()
    Process.sleep(2)
    AgentCall.SequencePropertyTest.Log.record(label)
    AgentCall.SequencePropertyTest.Log.end_call()
    {:ok, label}
  end
end

defmodule AgentCall.SequencePropertyTest do
  @moduledoc """
  Generated run/resume sequences, and the invariants that must hold across them.

  Every other test in this suite fixes one shape of interaction. This one
  generates the shape — how many turns, which tools, how many calls per turn,
  whether they run in parallel, whether the run is streamed, bounded, cancelled,
  and how the caller answers a pause — and then checks the properties that no
  single shape can establish:

    * **At most once.** No side effect runs twice for the same call, however
      many pauses and resumes the sequence takes. A re-dispatched head, a
      replayed transcript and a re-supplied tool set must not re-run a call.
    * **Only what was asked.** No call runs that the model never requested, and
      a denied approval never runs its tool.
    * **Bounded concurrency.** The number of calls in flight at one moment never
      passes `max_concurrency:`.
    * **Answered turns.** Every assistant turn that calls tools is answered by
      the next user turn with one result per call, in call order; only the last
      turn may dangle, which is how a budget stop and a truncated stream leave
      the transcript.
    * **Counted once.** For a finished run, `tool_calls` equals the number of
      tool results in the transcript — the counter describes executions, not
      pauses or denials.
    * **Slots stay put.** A pause's `results` is positional: one slot per call of
      the paused assistant turn, holding that call's own result or `nil`, and
      `remaining` lists exactly the `nil` slots in call order.
    * **The decision decides.** The head call a pause is resumed for answers
      `is_error: true` under a denial and runs under a grant, so a decision can
      neither execute a refused call nor silently refuse a granted one.
    * **Replayed, not restarted.** The first request after a resume carries the
      tool results the pause already had, in order, so the model sees the work
      that was done rather than an empty context.

  Scenarios come from a seeded `:rand` state; a failure prints the seed and the
  scenario hash, and `PROP_SEED=<seed>` rebuilds it. `PROP_CASES` overrides the
  scenario count.
  """

  use ExUnit.Case, async: false

  # A scenario may run `TestTools.Boom`, which raises on purpose; the raise is
  # the behaviour under test, not noise to print.
  @moduletag capture_log: true

  alias AgentCall.{Error, Fixtures, Pending, Result, TestHTTPServer, TestProvider, TestTools}
  alias AgentCall.SequencePropertyTest.{Log, Recorder}
  alias LlmCall.{Content, Message, Request, ToolCall, ToolResult}

  @default_scenarios 120
  @max_resumes 3

  setup do
    server = TestHTTPServer.start()
    on_exit(fn -> TestHTTPServer.stop(server) end)

    {:ok, _pid} = Log.start()
    on_exit(fn -> if Process.whereis(Log), do: Log.stop() end)

    :ok
  end

  test "no side effect runs twice, and the transcript always answers its calls" do
    for_each_scenario(fn seed, scenario ->
      TestHTTPServer.reset()
      Log.reset()
      TestHTTPServer.put_responses(bodies(scenario))

      {outcome, pauses} = drive(scenario)

      check_outcome(outcome, scenario, pauses, seed)
    end)
  end

  defp drive(scenario) do
    scenario
    |> run()
    |> resumes(scenario, [], 0)
  end

  defp run(scenario) do
    AgentCall.run(TestProvider.for_test(), request(scenario), options(scenario))
  end

  defp resumes({:pending, %Pending{} = pending}, scenario, pauses, count)
       when count < @max_resumes do
    check_pause(pending, pauses)
    before = length(TestHTTPServer.requests())

    outcome =
      AgentCall.resume(
        TestProvider.for_test(),
        pending,
        options(scenario) |> Keyword.delete(:run_id) |> Keyword.put(:approval, scenario.decision)
      )

    check_replay(pending, Enum.drop(TestHTTPServer.requests(), before))
    resumes(outcome, scenario, [pending | pauses], count + 1)
  end

  defp resumes(other, _scenario, pauses, _count), do: {other, Enum.reverse(pauses)}

  defp check_outcome({:ok, %Result{} = result}, scenario, pauses, seed) do
    check_result(result, scenario, pauses, seed)
  end

  defp check_outcome({:exhausted, %Result{} = result}, scenario, pauses, seed) do
    check_result(result, scenario, pauses, seed)
  end

  defp check_outcome({:pending, %Pending{} = pending}, scenario, _pauses, seed) do
    check_ran_once(scenario, seed)
    assert pending.kind == :approval, "seed #{seed}: a pause of an unexpected kind"
    assert {:ok, ^pending} = AgentCall.Checkpoint.load(AgentCall.Checkpoint.dump(pending))
  end

  defp check_outcome({:error, %Error{} = error}, scenario, _pauses, seed) do
    check_ran_once(scenario, seed)

    assert error.kind in [:configuration, :llm, :tool],
           "seed #{seed}: error kind #{inspect(error.kind)}"
  end

  defp check_result(result, scenario, pauses, seed) do
    check_ran_once(scenario, seed)

    assert result.run_id == scenario.run_id,
           "seed #{seed}: the run id changed across the sequence"

    assert result.tool_calls == count_results(result.transcript),
           "seed #{seed}: tool_calls #{result.tool_calls} does not match " <>
             "#{count_results(result.transcript)} results in the transcript"

    assert_paired(result.transcript, seed)

    for pending <- pauses do
      assert pending.run_id == scenario.run_id, "seed #{seed}: a pause lost the run id"
    end

    check_decisions(result, pauses, scenario.decision, seed)

    assert Log.max_in_flight() <= scenario.max_concurrency,
           "seed #{seed}: #{Log.max_in_flight()} calls in flight with " <>
             "max_concurrency: #{scenario.max_concurrency}"

    if scenario.stream do
      assert is_boolean(result.truncated?), "seed #{seed}: truncated? is not a boolean"
    else
      refute result.truncated?, "seed #{seed}: a non-streamed run claims truncation"
    end
  end

  defp check_pause(pending, earlier) do
    assert pending.kind == :approval
    assert pending.remaining != [], "a pause with no remaining calls"
    check_slots(pending)

    assert {:ok, ^pending} = AgentCall.Checkpoint.load(AgentCall.Checkpoint.dump(pending)),
           "a pause is not portable"

    for other <- earlier do
      refute other == pending, "the same pause came back twice"
    end

    assert length(earlier) < @max_resumes, "more pauses than the scenario allows"
  end

  # The first request after a resume must carry the results the pause already
  # had; losing them would re-run work or drop it from the model's view. A resume
  # that issues no request (the budget was already spent) has nothing to replay.
  defp check_replay(_pending, []), do: :ok

  defp check_replay(pending, [request | _rest]) do
    body = JSON.decode!(request.body)
    sent = for %{"role" => "tool", "tool_call_id" => id} <- body["messages"], do: id
    expected = transcript_result_ids(pending.transcript)

    assert Enum.take(sent, length(expected)) == expected,
           "the resumed request replays #{inspect(sent)}, expected #{inspect(expected)}"
  end

  # `results` is positional: one slot per call of the paused assistant turn, in
  # call order, holding that call's result or nil. A slot holding another call's
  # result would answer the model with the wrong tool output.
  defp check_slots(%Pending{} = pending) do
    calls = last_assistant_calls(pending.transcript)

    assert length(pending.results) == length(calls),
           "results has #{length(pending.results)} slots for #{length(calls)} calls"

    for {%ToolCall{id: id}, slot} <- Enum.zip(calls, pending.results), slot != nil do
      assert %ToolResult{call_id: ^id} = slot,
             "a results slot holds #{inspect(slot.call_id)} where #{inspect(id)} belongs"
    end

    assert Enum.map(pending.remaining, & &1.id) ==
             for({%ToolCall{id: id}, nil} <- Enum.zip(calls, pending.results), do: id)
  end

  defp last_assistant_calls(transcript) do
    transcript
    |> Enum.reverse()
    |> Enum.find_value([], fn
      %Message{role: :assistant, content: content} ->
        Enum.filter(content, &is_struct(&1, ToolCall))

      _other ->
        nil
    end)
  end

  # The head of a resumed batch runs under the caller's decision: a denial is an
  # error result and never a side effect, a grant runs the tool.
  defp check_decisions(result, pauses, decision, seed) do
    results =
      for %Message{role: :user, content: content} <- result.transcript,
          %ToolResult{} = result <- content,
          into: %{},
          do: {result.call_id, result}

    for pending <- pauses, %ToolCall{id: id} <- [hd(pending.remaining)] do
      case Map.fetch(results, id) do
        {:ok, %ToolResult{is_error: is_error}} ->
          assert is_error == (decision == :denied),
                 "seed #{seed}: #{inspect(id)} answered is_error: #{is_error} " <>
                   "under a #{decision} decision"

        :error ->
          :ok
      end
    end
  end

  defp transcript_result_ids(transcript) do
    for %Message{role: :user, content: content} <- transcript,
        %ToolResult{} = result <- content,
        do: result.call_id
  end

  defp count_results(transcript) do
    transcript
    |> Enum.flat_map(fn
      %Message{role: :user, content: content} -> Enum.filter(content, &is_struct(&1, ToolResult))
      _other -> []
    end)
    |> length()
  end

  defp check_ran_once(scenario, seed) do
    entries = Log.entries()
    asked = MapSet.new(scenario.asked)

    assert entries == Enum.uniq(entries),
           "seed #{seed}: a call ran twice: #{inspect(entries -- Enum.uniq(entries))}"

    for entry <- entries do
      assert MapSet.member?(asked, entry),
             "seed #{seed}: #{inspect(entry)} ran but the model never asked for it"
    end
  end

  defp assert_paired(transcript, seed) do
    state = Enum.reduce(transcript, :idle, &pair_step(&1, &2, seed))

    case state do
      :idle ->
        :ok

      {:awaiting, ids} ->
        assert match?(%Message{role: :assistant}, List.last(transcript)),
               "seed #{seed}: dangling calls #{inspect(ids)} are not the last turn"
    end
  end

  defp pair_step(%Message{role: :assistant, content: content}, _state, _seed) do
    case Enum.filter(content, &is_struct(&1, ToolCall)) do
      [] -> :idle
      calls -> {:awaiting, Enum.map(calls, & &1.id)}
    end
  end

  defp pair_step(%Message{role: :user, content: content}, state, seed) do
    case state do
      {:awaiting, ids} ->
        answered = for %ToolResult{} = result <- content, do: result.call_id

        assert answered == ids,
               "seed #{seed}: results #{inspect(answered)} do not answer calls #{inspect(ids)}"

        :idle

      :idle ->
        :idle
    end
  end

  defp scenario do
    stream = Enum.random([true, false])
    turns = Enum.map(1..:rand.uniform(2), fn _ -> turn(stream) end)

    %{
      turns: turns,
      stream: stream,
      decision: Enum.random([:granted, :denied]),
      max_steps: pick([2, 3, :infinity, :infinity, 1]),
      max_concurrency: pick([2, 2, 2, 1]),
      cancel: pick([nil, nil, nil, :turn, :stream]),
      run_id: "run_seq",
      asked: asked_labels(turns),
      gated?: gated?(turns),
      boom?: boom?(turns)
    }
  end

  # A streamed turn carries one call: the fixture's stream is single-call, so a
  # parallel batch is only generated for a non-streamed run.
  defp turn(true) do
    case :rand.uniform(4) do
      1 -> {:text, "done"}
      2 -> {:calls, [recorder()]}
      3 -> {:calls, [gated()]}
      4 -> {:calls, [recorder(), boom()]}
    end
  end

  defp turn(false) do
    case :rand.uniform(7) do
      1 -> {:text, "done"}
      2 -> {:calls, [recorder()]}
      3 -> {:calls, [recorder(), recorder()]}
      4 -> {:calls, [recorder(), recorder()]}
      5 -> {:calls, [recorder(), gated()]}
      6 -> {:calls, [gated()]}
      7 -> {:calls, [recorder(), boom()]}
    end
  end

  defp boom, do: :boom

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)

  defp recorder, do: {:rec, label()}
  defp gated, do: {:gated, label()}
  defp label, do: "c#{:erlang.unique_integer([:positive])}"

  defp asked_labels(turns) do
    for {:calls, calls} <- turns,
        {kind, label} <- calls,
        kind == :rec,
        do: label
  end

  defp gated?(turns) do
    Enum.any?(turns, fn
      {:calls, calls} -> Enum.any?(calls, &match?({:gated, _}, &1))
      {:text, _text} -> false
    end)
  end

  defp boom?(turns) do
    Enum.any?(turns, fn
      {:calls, calls} -> Enum.any?(calls, &(&1 == :boom))
      {:text, _text} -> false
    end)
  end

  defp bodies(scenario) do
    turns =
      scenario.turns
      |> Enum.with_index(1)
      |> Enum.map(fn {turn, index} -> turn_body(turn, index, scenario.stream) end)

    turns ++ [text_body(scenario.stream, "finished")]
  end

  defp turn_body({:text, text}, _index, stream), do: text_body(stream, text)

  defp turn_body({:calls, calls}, index, stream) do
    wire =
      calls
      |> Enum.with_index(1)
      |> Enum.map(fn {call, position} -> wire_call(call, "call_#{index}_#{position}") end)

    case {stream, wire} do
      {false, calls} -> response(Fixtures.openai_chat_tool_calls(calls))
      {true, [{name, args, id}]} -> stream(Fixtures.openai_chat_tool_call_stream(name, args, id))
      {true, _calls} -> stream(Fixtures.openai_chat_text_stream(["partial"]))
    end
  end

  defp wire_call({:rec, label}, id), do: {"record", %{"label" => label}, id}
  defp wire_call({:gated, label}, id), do: {"gated", %{"text" => label}, id}
  defp wire_call(:boom, id), do: {"boom", %{}, id}

  defp text_body(false, text), do: response(Fixtures.openai_chat_text(text))
  defp text_body(true, text), do: stream(Fixtures.openai_chat_text_stream([text]))

  defp options(scenario) do
    [
      run_id: scenario.run_id,
      stream: scenario.stream,
      max_steps: scenario.max_steps,
      max_concurrency: scenario.max_concurrency
    ]
    |> put_cancel(scenario.cancel)
  end

  defp put_cancel(options, nil), do: options

  defp put_cancel(options, :turn) do
    [
      {:cancel_when,
       fn
         %{phase: :turn} -> {:cancel, :matrix}
         _info -> :cont
       end}
      | options
    ]
  end

  defp put_cancel(options, :stream) do
    cancel = fn
      %{phase: :stream, stream: %{text_bytes: bytes}} when bytes > 0 -> {:cancel, :mid_stream}
      _info -> :cont
    end

    [{:cancel_when, cancel} | options]
  end

  defp request(scenario) do
    %Request{
      model: "test",
      messages: [%Message{role: :user, content: [%Content.Text{text: "go"}]}],
      tools: tools(scenario)
    }
  end

  defp tools(scenario) do
    [Recorder]
    |> maybe_tool(scenario.gated?, TestTools.Gated)
    |> maybe_tool(scenario.boom?, TestTools.Boom)
  end

  defp maybe_tool(tools, true, module), do: tools ++ [module]
  defp maybe_tool(tools, false, _module), do: tools

  defp stream(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "text/event-stream"}], body: body}}

  defp response(body),
    do: {:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}

  defp for_each_scenario(fun) do
    seed =
      case System.get_env("PROP_SEED") do
        nil -> :rand.uniform(1_000_000)
        text -> String.to_integer(text)
      end

    :rand.seed(:exsss, {seed, seed + 1, seed + 2})

    for _ <- 1..scenarios() do
      try do
        fun.(seed, scenario())
      rescue
        error ->
          IO.puts(
            "\nscenario failed with seed #{seed}; rerun with:\n" <>
              "  PROP_SEED=#{seed} mix test #{__ENV__.file}\n"
          )

          reraise error, __STACKTRACE__
      end
    end
  end

  defp scenarios do
    case System.get_env("PROP_CASES") do
      nil -> @default_scenarios
      text -> String.to_integer(text)
    end
  end
end
